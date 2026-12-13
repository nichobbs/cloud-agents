# Spec: Secret redaction on the capture path (redact, then chain)

Status: **Proposed (revision 2, after an adversarial review).** Tracks testamur#368.
Platform-side contract: testamur ADR-0040.

**What this is and is not.** Best-effort scrubbing of credentials that appear in an agent's
output by accident (a `cat .env`, a pasted token, an env dump). It is **not** a boundary
against a hostile agent: spacing, splitting, encoding or paraphrasing defeat any detector.
It limits the blast radius of the ordinary case and tells the operator to rotate.

## 1. Problem

The runner's container log is NDJSON from `claude -p --output-format stream-json`. Lines are
stored and handed off verbatim. Exactly which fields carry text (this decides what to test):

| Surface | Where | Verbatim today |
|---|---|---|
| `session_events.payload` | `appendSessionEvents`, served by `GET /api/sessions/{id}/events`, also read by `handlers/observer.l`, `ledger/observer.l`, `ledger/service.l` | the whole raw line |
| Graph handoff body | `emitRunnerCheckpoint` -> `emitFromRunnerCapture` -> `objectsToIngestJson` -> `graph_ingest_outbox` -> `POST /api/ingest` | the vendored mapper hashes tool input, tool output and response text, so the body carries mainly: the **prompt** (`PromptBody`), note texts (`label`, block types, `toolUseId`, tool name) and diff **paths** |
| Read-back and live display | `renderLogDelta` / `renderFullLog` (poll loop, final flush, `getRunOutput`, `getRunOutputFrom`, `handlers/sessions.l` ~1821, ~1832, ~2126) | assistant text, terminal `result` text |
| Checkpoint prompt | `prompt` = `nextRunPromptPrefix(...) + promptWithAttachments(...)` (`handlers/sessions.l` ~1459): ledger text, feedback, attachment manifest, the user's text | verbatim |

A secret that reaches the platform graph sits in a second, longer-lived, append-only,
content-addressed store. So the scrub must happen before hashing.

**Out of scope here, listed so they are not forgotten (follow-up tickets):** the user's text in
`messages` (`addMessage`), `recordRunStart`, the search index, `session_highlights`, ledger
entries and observer output derived from historic rows; the raw container log on the Docker host
until the container is removed (the runner container is removed at run end,
`cleanupRunnerContainer`); and rows written before this change (section 8).

## 2. Design: redact, then chain

Redaction runs per NDJSON line, inside the parse, **before** `eventTypeOf` and `chainHash`.
The chain is computed over the redacted payload, so `verifyChain` passes on both sides with no
special case, and the stored events, served events, handed-off objects and read-back text all
derive from the same redacted line.

### 2.1 One structure-aware pass (`CloudAgents.Capture.Redact`, pure)

The first draft ran `redactText` over the raw JSON text and again over decoded strings. That is
wrong: `Ledger.Redact`'s unquoted-value rule stops only at whitespace and `,;}&)`, so
`"content":"MY_TOKEN=abcd1234"` redacts through the closing quote and yields invalid JSON, the
event is typed `malformed`, its display text vanishes, and the vendored mapper loses the
tool_use/tool_result pairing. The word-boundary rule also fails after a JSON escape
(`\nAKIA...`: the `n` is a run character). **`redactText` is never run over raw JSON text.**

```
pub record RedactedLine {
  pub line: String          // what to chain; equals the input when nothing matched
  pub kinds: slice[String]  // one entry per hit, the Ledger.Redact marker kind ("github-token")
  pub failed: Bool          // true when the fail-closed placeholder was substituted
}
pub func redactLine(line: in String): RedactedLine
```

Algorithm:

1. A small tokenizer finds string-literal spans in the line, honouring `\"` and `\\`, and
   tracks key versus value position and the JSON path.
2. Each string span is **decoded**, `Ledger.Redact` is applied to the decoded text, and only if
   the text changed is it **re-encoded and spliced into the original bytes**. Every unchanged
   byte stays as written, so a clean line is byte-identical (no `<` versus `<`, `\/`, hex
   case, or surrogate-pair changes). A re-encoded string escapes `"`, `\`, control characters
   and U+0000 (`\u0000`, so no NUL ever reaches Postgres text).
3. **Key awareness.** When an object key satisfies `isSecretKeyName`, the whole sibling string
   value is redacted (kind `secret`). The `{"name":"DB_PASSWORD","value":"..."}` pair shape is
   covered the same way (a `name`/`key` value that is a secret name redacts its `value`).
   Keys themselves are never rewritten unless the key text matches a secret-token rule, so
   distinct keys cannot collapse into duplicates.
4. **Entropy exemptions, by JSON path, for the entropy rule only** (every other rule still
   applies): `signature` (thinking blocks), `data` of `redacted_thinking`, `source.data` of
   image blocks, and `uuid`, `session_id`, `tool_use_id`, `id`. The checked-in fixtures
   (`live-edit-turn.ndjson`, `tool-use-turn.ndjson`) carry hundreds of characters of mixed-case
   base64 in `signature`; without this, every run with extended thinking would raise a false
   `secret_detected` and change content addresses.
5. A line that is not valid JSON (truncated by the log cap, or a stderr line such as a git
   clone error) is redacted as raw text with `redactText`; an unterminated PEM block (BEGIN with
   no END) is redacted to the end of the line.
6. **Fail closed.** Any failure (a lone surrogate that makes `getString` throw, a throw in a
   rule, a line over the size cap) never stores the raw line. The line is replaced by the fixed
   payload `{"type":"redaction_failed"}`, the chain continues, `failed = true`, and a
   detection of kind `redaction-failed` is recorded.
7. **Size and cost.** A line over 1 MiB is not scanned: it becomes the fail-closed placeholder.
   `Ledger.Redact` is made linear: `lowerAscii` is hoisted out of `authScheme` (today it
   lowercases the whole string at every word start, O(n squared)) and output is built with a
   builder, not per-character concatenation. The poll loop is single-threaded (SSE and the run
   heartbeat share it), so this is an availability requirement, not an optimisation.

`redactLine` is total, pure and idempotent. The marker placeholder check in `Ledger.Redact`
(`isPlaceholderValue`) is tightened to the exact form `[redacted:<kind>]` including the closing
bracket; today any value starting `[redacted:` is skipped, so `PASSWORD=[redacted:x]realvalue`
leaks.

`Ledger.Redact` gains `redactTextHits(s): RedactResult{text, kinds}` (the existing `redactText`
becomes a wrapper), because a marker scan would miscount input that already contains literal
markers (an agent quoting `[redacted:x]`).

### 2.2 Where it slots in

`parseStreamJson(ndjson, startSeq, prevHash)` keeps its signature, applies `redactLine` to each
line before typing and hashing, and returns `detections` in `CaptureBatch` (seq plus kind and
count). The verbatim parse survives only as `parseStreamJsonVerbatim`, `pub` solely so
`tests/capture_tests.l` can pin the parse's own fidelity; a test fails if anything outside
`src/capture/` and `tests/` references it.

| Consumer | Change |
|---|---|
| `renderLogDelta` / `renderFullLog` | `RenderedDelta` carries `detections`. Offsets are over the RAW log and redaction is per line after the split, so `consumed` is unchanged |
| The three other `renderLogDelta` sites in `handlers/sessions.l` | detections are dropped explicitly (read-back must not record signals) |
| `runOutputDeltaJson` (`sessions.l` ~2100, pub, returns an unrendered log chunk) | removed if unused, otherwise routed through the redactor, with a test |
| Poll loop and final flush (`docker_manager.l`) | persist events with the sidecar (section 3), record signals (section 4) |
| `emitRunnerCheckpoint` | uses the redacting parse. It still re-parses from seq 0, so for a session's second and later runs its hashes differ from the stored (resumed-cursor) chain; that is existing behaviour and is not changed here. Preferred follow-up: emit from the events already redacted and stored this run |
| `runnerContext(prompt)` | `redactText` on the prompt, which includes ledger and feedback text and the attachment manifest |
| Diff paths | `redactPath` applied after `parseUnifiedDiff`, before the mapper (a hook in `emitFromCaptureWithDiff`). A redacted path no longer joins to a PR hunk's real path, so Q4 does not answer for that file; this is the intended cost of not storing a token-bearing path |
| `last_error` on `graph_ingest_outbox` and `WARNING:` printlns | checked by test to never include payload text |

## 3. Persistence

Migration `0015_capture_redaction` (after `0014_spaces`; `latestVersion()` and any test that
pins it change):

```
ALTER TABLE session_events
  ADD COLUMN redacted boolean NOT NULL DEFAULT false,
  ADD COLUMN redacted_kinds text NOT NULL DEFAULT '',     -- "github-token:1,bearer:2"
  ADD COLUMN redaction_version integer NOT NULL DEFAULT 0; -- 0 = written before redaction
```

- **No hash of the original is stored.** The first draft stored `original_sha256` (the description of the pull request that introduced this spec still lists "original hash"; this section and the migration are authoritative, and no column for it exists). The
  redacted payload sits beside it, so the whole line is known except the secret, and a
  low-entropy secret (the secret-named-assignment rule's main target) falls to offline
  SHA-256 guessing in seconds. Its stated use needed the raw log, which is deleted at run end.
  If an original-line fingerprint is ever needed it is an HMAC under a deployment key with a
  key id and an entry in `docs/secret-rotation.md`, as a separate change.
- **API.** `CaptureEvent` is shared with the vendored bridge, `eventCols` and the endpoint, so it
  gains no fields. `appendSessionEventsRedacted(sessionId, scope, events, detections)` is added next
  to `appendSessionEvents` (which stays for existing callers and writes version 0); the store derives
  each event's `redacted` and `redacted_kinds` from the detections. **The `redacted` field on
  `GET /api/sessions/{id}/events` is deferred** (a follow-up): the marker is visible in the payload,
  and no consumer needs the flag yet. `redacted_kinds` and `redaction_version` are never returned.
- **Idempotent re-append.** Unchanged: `ON CONFLICT DO NOTHING` plus the payload/hash comparison, so
  a retry of the same redacted batch is a no-op and a divergent payload rejects the batch (#965).
  `redactionVersion()` is a constant bumped with any rule change (2 since the escaped-ASCII, reverse-order `name`/`value` and plural-name rules); it is recorded per row so a later
  tool can tell which ruleset produced a payload. A re-append across a ruleset change (a deploy in
  the middle of a run) can only happen for already-consumed lines, which the poll loop does not
  re-parse, so no special policy is needed.
- **Deploy order:** migrate first, then deploy. An old binary writing during the window inserts
  rows with the defaults (`redacted=false`, version 0), which is accurate. No new grant is
  needed (the app role has table-level DML on `session_events`).

## 4. `secret_detected` signals

`Audit.Action` gains `SecretDetected` (`secret_detected`, in `allActions`). Detail: session id,
the seq range, and aggregated `kind:count` pairs. **Never the value, the line, or any
fingerprint of either.**

- **Aggregated and capped:** one event per consumed batch (a poll tick, or the final flush), not
  one per event, and at most 20 per run; past that the run logs one warning and counts silently.
  The target is `session:<id>;seq:<lo>-<hi>;kinds:<kind>:<count>,...`.
- **Recorded when the batch is consumed**, which is when the poll loop stops re-parsing it, so a
  retried stream write cannot record it twice, and a failed `appendSessionEventsRedacted` still
  records it (the credential was present even if the event was lost).
- Best-effort, own unit, never changes a run (the `CloudAgents.SecurityEvents` contract);
  `redaction-failed` detections use the same path.
- The signal is the point: a hit means a credential was in the agent's output. The scrub only
  limits the damage; the operator rotates.

## 5. Platform side (testamur ADR-0040)

- The producer redacts before it chains, so data from a redacting producer never reaches the
  platform unredacted. The platform cannot tell a redacting producer from another one, and
  historic data is not redacted (ADR-0040 records both).
- For a transcript with no hit the bytes are identical, so content addresses and the
  cross-repo drift guard do not move. **This is asserted on all three checked-in fixtures**,
  not assumed; if a pinned id moves it is a finding, fixed in the detector or re-pinned
  deliberately in both repos.
- `[redacted:<kind>]` is a producer convention, not a schema field.
- Attestations and checkpoint ids over redacted content differ from ids over the same session's
  historic, unredacted content. Re-ingesting a session therefore creates new addresses.

## 6. Detector fixes (cloud-agents#1335 and review findings)

All in `Ledger.Redact`; ledger callers get them too, which is intended. Each item has a test that
fails before the change.

1. **The #1335 input.** The first test is the exact reproduction from cloud-agents#1335 (a
   slash-containing base64 secret that today escapes via the path heuristics). It must be
   written and shown failing before any heuristic is changed. The earlier draft's claim about a
   sentence-ending period is dropped: `extensionAt` already requires an alphanumeric after the
   dot, so `secret. Next` is not exempted today.
2. **The run is judged without its path or host framing.** A run containing `/` first sheds
   leading and trailing components that are plainly path or host (three or more lower-case
   letters, fewer than three characters, or a number); only the remainder is judged and only
   it is replaced, so `https://example.com/api/webhooks/123/<token>` becomes
   `.../123/[redacted:high-entropy]` and `docs/<secret>` becomes `docs/[redacted:high-entropy]`.
   A run that ends in `/`, has an empty segment, is followed by a file extension, or sheds to
   nothing is a path and is left alone. One accidental lower-case segment inside a base64
   secret no longer exempts it (it is interior, not shed).
3. **No blanket "starts right after `/`" skip.** Inner segments of a judged run are not judged
   again (the scan resumes after the run for the entropy rule only; every other rule still
   applies inside it).
4. **Accepted consequences, pinned in tests:** a long mixed-case-and-digit segment inside a
   path (`docs/<38 chars>/notes`) is judged on its own and redacted; a secret that is the first
   segment of a directory listing (`<secret>/`) is not.
5. **Small additions:** `sk_live_` / `sk_test_` prefixes, `Authorization: token <value>`
   (not only Bearer/Basic), and a command-line rule for `curl -u user:pass` and
   `--password <value>`.
6. The three-class gate, pure-hex skip and `session_`/`cse_` skips are unchanged.

## 7. Known limits (stated, not hidden)

- A secret split across two events (streamed text deltas) is not seen by a per-event detector.
  The runner does not request partial messages today.
- Pure-hex secrets and lower-case-only tokens outside a secret-named key remain accepted gaps.
- A `{"name":"X","value":"..."}` pair is covered in either order. A `value` seen first looks ahead to the end of its own object for a secret-named `name`/`key`/`variable` (a name in a nested or sibling object does not count). The lookahead reads at most twice the line length in total; past that budget every further `value` is redacted whole, so an adversarial line over-redacts rather than going quadratic.
- A secret-named key redacts every string in an array or object value (a number or boolean under such a key is not a string and is kept). Plural names (`secrets`, `passwords`, `api_keys`) count; a bare `tokens` does not, because counters such as `max_tokens` end that way.
- `\u00XX` escapes of printable ASCII (U+0020 to U+007E) are decoded, except `\u0022` and `\u005c` (the quote and the backslash), which stay escaped so the structure and round trip are exact. Control characters, non-ASCII `\uXXXX` escapes and lone surrogates stay as written and are not matched, so a token spelled with those is not seen.
- `-u` / `--user` with a numeric `uid:gid` value (`docker run -u 1000:1000`) is not a credential and is kept. Named `user:group` forms (`--user www-data:www-data`) are still redacted: no command context is consulted, so evidence there is over-redacted rather than a `curl -u user:pass` ever being missed.
- A slash-containing base64 secret is judged with its leading and trailing path or host components shed. A secret whose own first or last `/`-separated piece is three or more lower-case letters has that piece shed with the path, and is missed only if the rest is then shorter than 32 characters or loses a character class. That is a small chance for a random secret, and is accepted rather than redacting every mixed-case path.
- Not a boundary against a hostile agent (see the top).

## 8. Existing data

Rows written before the migration (version 0) are **not** rewritten here. An in-place re-chain
of an append-only table would need a per-session lock against a live run's cursor, cannot
rebuild outbox bodies (the prompt, diff and tree hash are not retained), and does not reach
`messages`, the search index, ledger entries, observer output or rows already in the graph.
Those readers (`handlers/observer.l`, `ledger/observer.l`, `ledger/service.l`) keep reading
historic payloads, and the observer sends payload windows to a model. A separate ticket
specifies a delete-by-session purge (here and in the graph, ADR-0040) for sessions an
operator decides to remove; until then historic rows are the known exposure.

## 9. Acceptance

1. A planted-token fixture (a GitHub token as an env-dump line, a PEM block inside a tool
   result, a `Bearer` header, `MY_TOKEN=...` ending a string, a `\n`-prefixed `AKIA` key id,
   a `\"` inside a secret-named value, a lone surrogate, a `\u0000`) is run through the real
   calls: `renderLogDelta` per tick plus the final flush, then `emitFromRunnerCapture`, then
   `objectsToIngestJson`.
2. The persisted events, the handed-off body, the read-back text, the security event, its
   stdout line, `last_error` and the `WARNING:` lines contain none of the planted values or
   fragments of them.
3. Every redacted line still parses as JSON with an **unchanged `type`**, and renders the same
   display text apart from the marker. The stored events verify from their stored genesis
   (`verifyChain`), fetch through `GET /events` into testamur's `CaptureFetch`, and re-verify
   there; the objects built from the same redacted lines have equal ids on both sides. (The
   handed-off body is the objects form, so there is no events re-derivation from it.)
4. **All three checked-in fixtures** (including the two with `signature` strings) produce
   byte-identical events, chains and content addresses, and zero detections.
5. One aggregated `secret_detected` per tick with kinds and counts; a retried write does not
   record it twice; a failed write still records it at final flush.
6. Idempotence: `redactLine(redactLine(x).line).line == redactLine(x).line`.
7. Fail closed: a lone surrogate, an over-cap line and a thrown rule each yield
   `{"type":"redaction_failed"}`, a continuing chain and a `redaction-failed` detection, never
   the raw line.
8. Section 6 items 1 to 5 redact; the existing false-positive tests (paths, hashes,
   `session_` ids) still pass.
9. No caller of `parseStreamJsonVerbatim` outside `src/capture/` and `tests/`.
10. A 4 MiB tool_result line redacts in bounded time (a timing guard, not a benchmark).

Live behaviour with a real container and harness stays the documented manual step.
