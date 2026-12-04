# Spec: Secret redaction on the capture path (redact, then chain)

Status: **Proposed.** Tracks testamur#368. Platform-side contract: testamur ADR-0040.

## 1. Problem

The runner's container log is NDJSON from `claude -p --output-format stream-json`. Every
line is stored and handed off **verbatim**:

| Surface | Where | What leaks today |
|---|---|---|
| `session_events.payload` | `appendSessionEvents` (migration 0030), served by `GET /api/sessions/{id}/events` | the raw line, including tool results (env dumps, `cat .env`, pasted tokens) |
| Graph handoff body | `emitRunnerCheckpoint` re-parses the RAW log from seq 0, `objectsToIngestJson` builds the body, `graph_ingest_outbox` stores it, `POST /api/ingest` ships it | transcript text in session and step objects, the CLI prompt |
| Read-back | `getRunOutput` / `getRunOutputFrom` render the log | assistant text that quotes a secret |
| Checkpoint prompt | `runnerContext(..., prompt, ...)` | the user's prompt, verbatim |
| Workspace diff | `emitFromCaptureWithDiff` | paths only (hunk ranges, no content); a path can still carry a token |

A secret that reaches the platform graph is stored in a second, longer-lived system, in an
append-only, content-addressed form that cannot be edited afterwards without breaking the
chain. So the scrub has to happen **before** hashing.

`CloudAgents.Ledger.Redact` already detects secrets for ledger text (PEM blocks, URL
credentials, prefixed tokens, `Bearer`/`Basic`, secret-named assignments, high-entropy runs).
It has one known gap (cloud-agents#1335, section 6).

## 2. Design: redact, then chain

Redaction happens per NDJSON line, inside the parse, **before** `eventTypeOf` and
`chainHash`. The hash chain is therefore computed over the redacted payload. Consequences:

- `verifyChain` passes on both sides (runner store and platform) with no special case: the
  chain never saw the secret.
- The stored event, the served event, the handed-off object and the read-back text are all
  derived from the same redacted line, so they cannot disagree.
- Nothing downstream needs a "was this redacted" branch to be safe. Redaction is the default
  of the parse, not an opt-in at a call site.

### 2.1 New package `CloudAgents.Capture.Redact` (pure)

```
pub record Detection {
  pub seq: Long          // the event the hit is in
  pub kind: String       // the Ledger.Redact marker kind
  pub count: Int         // hits of this kind in this event
}

pub record RedactedLine {
  pub line: String             // the line to chain (equals the input when nothing matched)
  pub kinds: slice[String]     // one entry per hit, e.g. "github_token" (the caller folds to kind:count)
  pub originalSha256: String   // "" when nothing was redacted
}

pub func redactLine(line: in String): RedactedLine
```

`redactLine` is total, pure and idempotent (redacting its own output changes nothing, same as
`Ledger.Redact`). It reuses the `Ledger.Redact` detectors; it does not fork them.

**JSON awareness.** A line is first redacted as raw text with `redactText` (this keeps
`"password": "..."` and `API_KEY=...` working, because key and value are both visible). Then
every JSON string literal is decoded, redacted and re-encoded, because a secret can span
what the raw text hides behind escapes (a PEM block is one string with `\n` escapes, so the
multi-line pre-pass cannot see it on the raw line). Structure is never altered: the marker
`[redacted:<kind>]` contains no quote, backslash or control character, so a redacted line
that parsed before still parses, and `type` is read from the redacted line. A line that is
not valid JSON is redacted as raw text and still captured (the existing malformed-line rule).

**Marker and original hash.** A redacted line is not byte-for-byte what the harness wrote, and
the platform must be able to tell. Each redacted event records `redacted = true` and
`original_sha256` (SHA-256 of the line before redaction) in a sidecar, not in the chained
fields (section 3). The hash lets an operator who still has the raw container log prove which
original a stored event came from, without the platform holding it. Caveat, accepted: a hash
of a line that is almost all one short secret is a guessing oracle for that secret. Lines carry
surrounding JSON and other content, so this is a weak oracle in practice; it is stated here
and in the ADR rather than hidden. If this proves unacceptable the field becomes an HMAC under
a deployment key (a column-compatible change).

### 2.2 Where it slots in

`parseStreamJson(ndjson, startSeq, prevHash)` keeps its signature and now applies `redactLine`
to each line before typing and hashing. It returns the detections in `CaptureBatch`
(`detections: slice[Detection]`). The earlier verbatim behaviour survives only as
`parseStreamJsonVerbatim`, `pub` solely so `tests/capture_tests.l` can keep pinning the
fidelity of the parse itself; a test greps `src/` and fails if anything outside `src/capture/`
calls it.

| Consumer | Change |
|---|---|
| `Render.renderLogDelta` / `renderFullLog` | none beyond the new `CaptureBatch` field (offsets are over the RAW log, redaction is per line after the split, so `consumed` is unchanged); `RenderedDelta` carries `detections` |
| `docker_manager.l` poll tick and final flush | persist detections (section 3) next to the events |
| `emitRunnerCheckpoint` -> `emitFromRunnerCapture` | calls the redacting `parseStreamJson`, so the re-parse from seq 0 yields exactly the stored chain |
| `runnerContext(prompt)` | prompt passes through `redactText` first |
| diff file paths | `redactPath` on each path |
| `getRunOutput` / `getRunOutputFrom` | through `renderFullLog`, so redacted |
| `objectsToIngestJson` / outbox | built from redacted objects, so the queued body is clean; rows queued before this change are cleaned by the one-off in section 7 |

## 3. Persistence

Migration `0015_capture_redaction`:

```
ALTER TABLE session_events
  ADD COLUMN redacted boolean NOT NULL DEFAULT false,
  ADD COLUMN redacted_kinds text NOT NULL DEFAULT '',   -- "github_token:1,bearer:2"
  ADD COLUMN original_sha256 text NOT NULL DEFAULT '';
```

`payload`, `event_type`, `prev_hash` and `hash` keep their meaning and stay the chained
fields. `GET /api/sessions/{id}/events` adds `redacted` (a boolean) to each event and returns
neither `redacted_kinds` nor `original_sha256`; both stay in the database for the owner's
audit. The sidecar is outside the hash on
purpose: the platform's capture re-verification (`CaptureFetch`) recomputes the chain from
`seq`, `eventType` and `payload` only, so the envelope shape it verifies does not change and
older clients keep working.

## 4. `secret_detected` signals

Each event with a hit records one security event (`docs/security-events.md`):
`Audit.Action` gains `SecretDetected` (name `secret_detected`, added to `allActions`).
The detail carries the session id, event `seq`, and `kind:count` pairs. **Never the value,
never the line, never `original_sha256`.** Recording is best-effort, in its own unit, and
never changes a run (the `CloudAgents.SecurityEvents` contract). A hit also puts a one-line
`AUDIT security_event ...` copy on stdout like the other actions.

Why a signal and not only a scrub: a redaction means a credential was present in the agent's
workspace or output. The operator should rotate it, and the owner should see which session.
The signal is the trigger for that; the scrub only limits the blast radius.

## 5. Platform side (testamur ADR-0040)

- The producer redacts before it chains. The platform never receives pre-redaction bytes, so
  the content addresses it computes (steps, checkpoints) are over redacted text. For a clean
  transcript nothing changes: the bytes are identical, so the vendored contract's content
  addresses and the cross-repo drift guard are untouched.
- `[redacted:<kind>]` is a producer convention, not a schema field. The checkpoint format
  carries no redaction flag; the marker is visible in the verbatim text.
- Attestations bind redacted content. They say nothing about the original, by design.

## 6. Detector fix: cloud-agents#1335

`looksLikePath`/`isPathWord`/`extensionAt` let slash-containing base64 secrets through. Three
cases, each with a test:

1. **Sentence-ending period.** A secret followed by `.` and a space is not a file extension;
   `extensionAt` must require an alphanumeric after the dot AND that the alphanumeric tail is a
   short extension-shaped token (1 to 5 characters) ending at a boundary, not just any letter.
2. **Short lower-case segment.** `isPathWord` treats any 3+ lower-case segment as a path word,
   so one accidental `abc` between slashes in a base64 secret exempts the whole run. A run is a
   path only when path-word segments make up the majority of its segments, or it also has a
   leading `/`, `./`, `../` or a known root (`src`, `docs`, `tests`, `node_modules`, `usr`,
   `home`).
3. **`docs/<secret>`.** The "starts right after `/`" skip must not apply when the run is the
   whole remainder of a token, only when the character before the `/` is itself part of a
   path-shaped prefix (same test as 2).

The change stays inside `highEntropy`'s path decision; the three character-class gate, the pure-hex
skip and the `session_`/`cse_` skips are unchanged. Ledger callers get the same fix, which
is intended.

## 7. Existing data

Rows written before the migration are not rewritten in place (the chain is over their
payload, so editing one breaks verification for every later event). Instead:
`dotnet bin/CloudAgents.dll --scrub-capture [--dry-run]` re-chains each session from seq 0
through the redacting parse, in one transaction per session, and rebuilds the affected
`graph_ingest_outbox` bodies; platform-side copies are the operator's to purge (ADR-0040
describes the graph side). Only sessions with at least one detection are touched.

## 8. Known limits (stated, not hidden)

- A secret split across two events (streamed text deltas) is not seen by a per-event
  detector. The runner does not request partial messages today; if it starts to, this needs a
  windowed pass.
- Detection is the `Ledger.Redact` rule set: prefixed tokens, structured credentials,
  secret-named assignments and high-entropy runs. Pure-hex secrets and lower-case-only
  tokens outside a secret-named key remain accepted gaps.
- The raw container log still exists on the Docker host until the container is removed;
  this spec covers what the platform stores and hands off, not host-side logs.

## 9. Acceptance

1. A fixture transcript (`tests/fixtures/stream-json/`) with a planted GitHub token, a
   PEM block inside a tool result, and a `Bearer` header is run through the runner's real
   calls: `renderLogDelta` per tick plus the final flush, then `emitFromRunnerCapture`,
   then `objectsToIngestJson`.
2. The persisted events, the handed-off body and the read-back text contain no planted value
   (asserted by searching for the value and for fragments of it).
3. `verifyChain` passes on the stored events AND on the events the platform re-derives from
   the handed-off body; the two chains are equal hash for hash.
4. A clean fixture's chain, content addresses and the drift-guard ids are byte-identical to
   before.
5. One `secret_detected` per hit event with kind and count, and no value anywhere in the
   security event, its stdout line, or the logs.
6. Idempotence: `redactLine(redactLine(x).line)` equals `redactLine(x)`.
7. The three #1335 cases redact; the existing false-positive tests (paths, hashes,
   `session_` ids) still pass.
8. The grep test: no caller of `parseStreamJsonVerbatim` outside `src/capture/` and tests.

Live behaviour with a real container and harness stays the documented manual step.
