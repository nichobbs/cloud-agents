# Hand-off service token (`rf_`)

A narrow server-to-server credential so a separate product (Rangefinder's **Hand to agent** step,
`docs/rangefinder-handoff.md` decision 2) can start and read cloud-agents sessions without a browser session or the
operator token. It is modelled on the import tokens (`docs/claude-session-import.md`): minted by a person, shown
once, stored only as a SHA-256, expired on the database clock, revoked, restricted to its own routes, audited and
accepted by the auth middleware.

## What it is

- An organisation credential. An organisation owner or admin (or the operator token) mints it under
  `/api/orgs/{id}/handoff-tokens`. It acts in that organisation's tenant and nowhere else: the
  `X-CloudAgents-Org` header is ignored for it.
- It acts as **no user**. Its sessions belong to a synthetic owner `handoff:<token id>`
  (`CloudAgents.Handoff.userIdFor`), so the ordinary session ownership rule ("a session is visible to the user
  that created it, inside its tenant") gives "only sessions it created" with no new table or join. A second token of
  the same organisation, an organisation member and another organisation all see 404 for those sessions.
- Table `handoff_tokens` (migration `0021`): `id`, `tenant_id`, `created_by` (an actor label), `token_hash`
  (SHA-256 of `handoff:` + the token), `label`, `created_at`, `last_used_at`, `revoked_at`, `expires_at`. Like
  `import_tokens` it is a global table without forced RLS, because the lookup runs before any tenant is known; the
  handlers authorise each call themselves and every listing is filtered by the caller's organisation.
  The app role holds `SELECT`, `INSERT` and `UPDATE` only. `created_by` is the minter's actor label: the minting
  person's user id, or `operator` when the operator token minted it. Resolution reads it (see "When the minter
  leaves").

## Routes it may call

Exactly these eight (`CloudAgents.Handoff.classifyRoute`: exact method and path, case-sensitive, no trailing slash, a
session id of 1 to 64 of `A-Za-z0-9_-`):

| Method and path | Notes |
|---|---|
| `POST /api/sessions` | the branch must match `rf/<ticket-key>-<number>-<slug>` (400 otherwise); no feature space or area; the session is owned by the token |
| `POST /api/sessions/{id}/messages` | starts a run; attachments are refused (400) |
| `GET /api/sessions/{id}` | new route, also available to ordinary users for their own sessions (repo, branch, harness, model, status, archived) |
| `GET /api/sessions/{id}/events` | the hash-chained capture events |
| `GET /api/sessions/{id}/credential-grants` | what the run was given |
| `GET /api/sessions/{id}/handoff-summary` | one bounded response about the run (below), also available to ordinary users for their own sessions |
| `GET /api/sessions/{id}/ledger` and `GET /api/sessions/{id}/ledger/entries/{entryId}` | the ledger read routes |

Everything else answers **403** (`not_allowed`, recorded), including listing sessions, cancel, delete, profile,
ledger writes, the inbox, spaces, `/api/orgs/*` (a token cannot mint tokens), credentials and the vault, `/api/admin/*`
(freeze) and imports. `/api/maintenance/*` answers 401 to it (that prefix accepts only the maintenance token). A
session id that is not the token's own, or belongs to another organisation, answers 404.

The branch rule: key starts with a letter, letters and digits, at most 16 characters; ticket number 1 to 9 digits;
slug lower-case words joined by single hyphens, 1 to 60 characters (`rf/PROJ-123-add-login`).

## The hand-off summary (`GET /api/sessions/{id}/handoff-summary`)

Build step 3 of `docs/rangefinder-handoff.md`: one bounded, read-only response Rangefinder reads once a run has
ended, in place of five calls and its own reconstruction. It is for the session's owner: the `rf_` token that created
it, or the ordinary user who owns it. Another token, another user and another organisation all get the same 404 as a
session that does not exist. It writes nothing and mints nothing, so a freeze does not stop it (reads never are).

```json
{
  "sessionId": "...", "repoUrl": "https://github.com/acme/web",
  "proof": { "status": "captured_by_runner", "label": "captured by the runner", "verified": false,
             "countsTowardReady": false, "note": "..." },
  "run": { "status": "IDLE", "running": false },
  "branch": { "name": "rf/PROJ-12-add-login", "pushed": true, "commitsAhead": 2, "sha": "<40 hex>" },
  "pullRequest": { "number": 7, "url": "https://github.com/acme/web/pull/7", "draft": true },
  "push": { "recorded": true, "runSeq": 3, "status": "draft_opened", "code": "ok", "message": "", "recordedAt": "2026-..Z" },
  "ledger": { "...": "CloudAgents.Ledger.Summary.LedgerSummary, the same counts the ledger route shows" },
  "capture": { "chain": "verified", "eventsChecked": 214, "truncated": false, "maxEvents": 10000 },
  "credentialGrants": { "rows": 2, "listed": 2, "truncated": false,
    "grants": [ { "runSeq": 3, "source": "app_token", "mode": "default", "harness": "claude",
                  "credentialNames": ["ANTHROPIC_API_KEY"], "repos": ["acme/web"], "expiresAt": "2026-..Z" } ] }
}
```

- **`proof` is the third proof status**, "captured by the runner", beside "stand-in" and "real"
  (`docs/rangefinder-handoff.md` decision 4). The response says so explicitly on every call, with `verified: false`
  and `countsTowardReady: false`. Both are constants in `CloudAgents.HandoffSummary`, not derived from the data: a clean
  chain, a pushed branch and an opened draft pull request still count for nothing in a ready condition. Only a person's
  answers to the tester's two questions do, and the review of the pull request is still the check. Rangefinder must
  not treat any field here as proof.
- **`push` is scoped to the session's current run** (#1443). The stored row carries the run number
  (`handoff_push_outcomes.run_seq`) and `latestOutcome` returns only the row whose run is the session's `run_seq`, read
  in the same statement. An earlier run's `pushed` or `draft_opened` is therefore never shown beside a later run's
  status. When the current run has no outcome the push is, in order: `{"recorded":false,"state":"pending","attempts":N,"maxAttempts":4,"lastCode":"..."}`
  when the run's push is queued or being made (migration `0024`, `handoff_push_queue`; `lastCode` is empty before a
  first failure and is the last retryable code, such as `app_token_failed`, after one); `{"recorded":false,"state":"in_progress"}`
  while the run is `RUNNING`; `{"recorded":false,"state":"not_recorded"}` for an `IDLE` or `WARM` session (the run did not succeed or
  was never queued); and `{"recorded":false,"state":"unknown"}` for any other status, so that a status this code does
  not know is never claimed as "not recorded" (#1447). A queued push that gives up ends as a recorded `failed` or
  `refused` outcome (code `attempts_exhausted` or `interrupted`). `pending`, `not_recorded` and `unknown` mean unknown, never "pushed": a
  consumer must treat each as not pushed, `branch.pushed` is false and `pullRequest` is null. A recorded outcome has no
  `state` field. A refused push (a bad branch, a freeze, no run in progress) is stored against its run too: the run in progress, or the session's last run when none is, and only an unreadable run number stores -1, which matches no run. No migration was needed. A reader that wants the earlier run's outcome can read the run's own summary at the time;
  the table keeps every row.
- **`branch.pushed`** is true when the end-of-run push reached GitHub (`push.status` `draft_opened`, `draft_exists` or
  `pushed_no_pr`); it is false before the run ends, for a run that did not succeed, and for a refused, failed or
  empty push (`push.status` `refused`, `failed`, `nothing_to_push`, with `push.code` saying why). `commitsAhead` is
  null when unknown (not pushed, or the script could not count; in the latter case no pull request is opened, code
  `ahead_unknown`). `pullRequest` is null unless the step opened or found one; it is always a draft that
  cloud-agents opened, never marked ready, approved or merged by cloud-agents.
- **The push outcome is stored**, because the step only logged and audited it before. Table
  `handoff_push_outcomes` (migration `0023`): a tenant table with forced row-level security (like the tables beside it), append-only for the service role
  (INSERT and SELECT; the startup self-check enforces it), written by `CloudAgents.HandoffPushFlow.pushAndOpenDraftPr`
  when the step ends, whatever the outcome, and never failing the run if the write fails. `skipped` (not a hand-off
  session) and the refusal of a second push in the same run (`already_pushed`) are not stored, so they cannot replace
  the first outcome. The summary reads the newest row of the current run. Only `status`, `code`, a message cut to 300 characters, the pull
  request number and address, the commit id and the commit count are kept: no token, no installation id.
- **`ledger`** is `CloudAgents.Ledger.Summary.LedgerSummary` computed in SQL over every row, fixed in size.
- **`capture.chain`** is `CloudAgents.Capture.verifyChain` over the stored `session_events` (the same events
  `GET /api/sessions/{id}/events` serves, `docs/session-events-endpoint.md`), checked 500 at a time with the
  previous page's last hash as the next page's genesis, so one page is in memory at once. `none`: nothing captured.
  `verified`: every event checked and the chain holds. `broken`: a hash or link does not match (an altered,
  reordered or missing event, or a capture that does not start at genesis). `partial`: the first `eventsChecked`
  events hold but more exist than one request checks (`maxEvents`, 10000); `truncated` is true only then.
- **`credentialGrants`** lists, for the session's own runs, names, source (`app_token`, `app_token_renewal`,
  `handoff_push`, `vault`, `none`, `request_secret`), repositories and expiry, from the same rows as
  `GET /api/sessions/{id}/credential-grants`, with fewer fields: no digest, no installation id,
  no permission set, and never a value or a token (none is an input to the code that builds the response).
  At most 50 rows (the newest; `rows` counts all), at most 20 names each, names cut at 100 characters.
- **Bounds.** Every variable part is capped (events checked, grant rows, names per row, message length), and the body
  has a hard limit of 64 KiB: if it would exceed it the grants are dropped and `credentialGrants.truncated` says so.

Tests: `tests/handoff_summary_tests.l` (offline: the proof label, the chain check and its cap, what each push outcome
says, the bounds, the JSON), `tests/handoff_summary_store_tests.l` (live Postgres: the migration and its isolation, the
append-only table, the handler for the owner and for an `rf_` token through `admitRequest`, a verified, holed, altered and
over-cap chain, 404s), `tests/handoff_push_flow_tests.l` (the outcome is kept by the push step) and the route
allowlist tests in `tests/handoff_tests.l` and `tests/handoff_admission_tests.l`.

## What is not loosened

Every run a token starts goes through the same gates as any other run, with nothing added to bypass them:

- `Freezes.gate(tenant, user)` is asked on create and send; a frozen tenant (or global freeze) refuses the token
  (403, recorded as `frozen`). Reads still work during a freeze. The container start path asks the gate again.
  The gate is asked twice at admission: for the token's synthetic owner and, unless the operator minted the token,
  for the **minter** too, so a user-scope freeze on the person who minted a token stops that token's new sessions and
  runs (#1436). The container start path and the freeze sweep know only the synthetic owner, so a user freeze does not
  stop a run the token already started (the minter's own sessions are swept; the token's are not): freeze the
  organisation or revoke the token for that.
- `RunnerCredentials.selectCredentials` decides what the run receives and `run_credential_grants` records it.
  The repository credential still comes from the per-run GitHub App installation token (the organisation's own App
  or the platform App), minted after the freeze gate.

## When the minter leaves

A token is its minter's delegated access, so it ends with their authority (#1436). On every request the token
is resolved in one read on the database clock, in this order: revoked, expired, then **the minter is no longer an
active owner or admin of the token's organisation** (`memberships`: no row, suspended, or role `member`).

- The rule is **refuse, not revoke**. A token whose minter has lost the role answers 401 and nothing is written to
  it; if the person is restored as owner or admin it works again. Revoking on resolve would be irreversible and would
  make a read path write, and a refusal is already fail-closed. A token that must never come back is revoked by hand.
- The refusal is recorded as `auth_failure`, mechanism `handoff_token`, reason `minter_inactive`
  (`CloudAgents.Audit.RsMinterInactive`), actor `token:<id>:minter_inactive`. It is **not** charged to the source's
  failed-authentication budget: it is a genuine credential, not a guess. Revoked and expired keep their own
  reasons and win over it when both apply.
- A token the operator minted (`created_by = 'operator'`, including open mode) has no minter, so it has no membership
  to check and no user freeze to honour; the organisation and global freezes still apply, and it lives until expiry or
  revocation. Tokens minted before this check carry the same `created_by` and are covered with no migration.
- The check is on the organisation named by the token. The same person being an owner elsewhere does not count.
- A user-scope freeze on the minter refuses new sessions and runs at admission (see "What is not loosened").
- Offboarding: removing or demoting someone now stops their tokens at the next request, but their tokens still occupy
  a slot of the organisation's live-token cap until they expire or are revoked; revoke them to free the slot.

## Limits

- Lifetime: 30 days by default, `ttlDays` 1 to 90 on the mint request; more than 90 is refused (400), never
  shortened. Expiry is judged on the database clock in the statement that records the use.
- At most **5 live tokens per organisation** (`CLOUDAGENTS_HANDOFF_MAX_TOKENS_PER_ORG`, 1 to 50, anything else is
  5). Live means not revoked and not expired. A mint over the cap answers 409 and writes nothing. Mints for one
  organisation are serialised by a row lock, so concurrent requests cannot exceed the cap.
- Label 1 to 100 printable characters.
- At most **100 sessions created per token in any 24 hours**
  (`CLOUDAGENTS_HANDOFF_MAX_SESSIONS_PER_TOKEN_PER_DAY`, 1 to 1000, anything else is 100). Past it `POST /api/sessions`
  answers 429 and records `auth_failure`, reason `throttled`, mechanism `handoff_token`. Counted from the token's own
  sessions (`created_at` within 24 hours), so it needs no new table; a token cannot delete or archive sessions, so there is no way to
  shrink the count. It counts creations only: sending messages and reads are not capped. It is a **soft** cap:
  the count and the creation are separate statements, so a burst of simultaneous creates can overshoot it by the
  number in flight. The freeze switch and revocation remain the hard brakes.
- `last_used_at` is refreshed at most once a minute (#1437): resolution is a plain read, and a second statement
  (`UPDATE ... WHERE last_used_at IS NULL OR last_used_at < now() - 1 minute`) writes only when the stamp is older, so
  polling does not write the row or contend on it, and a refused request writes nothing. The listing's `lastUsedAt`
  is therefore accurate to a minute.

## Failed use

- An **unknown** `rf_` token is a credential guess: charged to the request source's failed-authentication budget
  (`docs/auth-throttle.md`), answered 401, then 429 with `Retry-After` once the source is over budget, and recorded
  (`auth_failure`, mechanism `handoff_token`, reason `invalid`, `auth_throttled`).
- An **expired** or **revoked** token is refused 401 and recorded (reason `not_allowed`, actor
  `token:<id>:expired` or `token:<id>:revoked`) but is not charged: it is a genuine credential that ended, not a guess.
  A token whose **minter left** is refused the same way with reason `minter_inactive` (see above).
- A valid token on a route off the list is 403 and recorded (reason `not_allowed`, actor the synthetic owner),
  so a misconfigured integration is attributable.
- A valid token is never throttled by another credential's failures; the throttle charges failures only.

## Audit

`handoff_token_create` and `handoff_token_revoke` (target `token:<id>` plus the label on create; refusals and a cap
hit are recorded as failures), plus `auth_success` / `auth_failure` with mechanism `handoff_token`
(`docs/security-events.md`). No token value, prefix or hash is ever recorded; tests assert the raw value and its
first 12 characters appear in no stored row.

## Minting, listing and rotating

```sh
# Mint (owner or admin of the organisation, or the operator token). The secret is in the response once.
curl -sS -X POST "$API/api/orgs/$ORG/handoff-tokens" -H "Authorization: Bearer $CALLER" \
  -H 'Content-Type: application/json' -d '{"label":"rangefinder prod","ttlDays":30}'
# {"token":{"id":"...","label":"...","expiresAt":"...","useOrgModelCredentials":false},"secret":"rf_..."}

# Mint a token whose runs use the organisation's stored model key through the model proxy (docs/org-model-credentials.md).
# The flag is fixed at mint: to change it, mint a new token and revoke this one.
curl -sS -X POST "$API/api/orgs/$ORG/handoff-tokens" -H "Authorization: Bearer $CALLER" \
  -H 'Content-Type: application/json' -d '{"label":"rangefinder prod","ttlDays":30,"useOrgModelCredentials":true}'

# List (no values) and revoke
curl -sS "$API/api/orgs/$ORG/handoff-tokens" -H "Authorization: Bearer $CALLER"
curl -sS -X DELETE "$API/api/orgs/$ORG/handoff-tokens/$TOKEN_ID" -H "Authorization: Bearer $CALLER"
```

Rotate (`docs/secret-rotation.md` runbook I): mint a new token, give it to Rangefinder, wait for sessions in flight
under the old token to finish, then revoke the old one. Because sessions belong to the token that created them, the
new token cannot read the old token's sessions; overlap the two for as long as runs take.

## Residuals

- **No vault model credentials (a token without the opt-in).** Vault credentials are per user and a token is no user, so a run it starts receives
  no vault model API key (the repository credential can still come from the organisation's GitHub App). Until
  organisation-level model credentials exist, such a run needs another source for its harness credentials. This is
  the main follow-up before the token is useful end to end. The answer is `docs/org-model-credentials.md` (built; mint the token with `"useOrgModelCredentials": true`, or tick "Use the organisation's model keys" under Hand-off tokens on the Organisations page):
  an organisation owner or admin stores the key, a token is minted with an immutable opt-in flag, and a **model proxy**
  injects the key per request so the agent never holds it (decided: the first harnesses are `claude` and
  `antigravity`). Revoking such a token also stops the model access of a run already in flight, at its next
  model request. A send for such a token with no stored key for the session's harness is refused at once, 409 with
  `"code":"no_model_credential"` (also `model_proxy_not_configured`, `model_harness_unsupported`, `model_harness_gated`), and a send
  over the daily run caps is 429 `"code":"throttled"`; a token without the flag behaves as it always did.
- A token cannot set a session profile, so a run gets the default egress policy and no profile grants.
- Organisation owners do not see a token's sessions in the UI; they are readable only through the token.
- The per-token cap counts session creations only. There is no cap on messages sent (each starts a run, behind the
  freeze gate and the one-run-at-a-time rule of a session) or on reads; the freeze switch and revocation are the brakes.
- A token the operator minted does not end with anyone's membership.
- A user-scope freeze on a token's minter does not stop a run the token already started (see "What is not loosened").
- A minter restored to owner or admin revives their tokens that have not expired or been revoked.
- Branch restriction is enforced by cloud-agents at session creation. A hand-off run's own installation token is
  read-only, so the agent cannot push at all; cloud-agents pushes the `rf/` branch itself at the end of the run
  (`docs/runner-credentials.md`, "Hand-off runs"). A ruleset limiting the App to `rf/*` is still worthwhile
  defence in depth (`docs/rangefinder-handoff.md` decision 1).
- `GET /api/sessions/{id}` is new and visible to ordinary users for their own sessions too.
