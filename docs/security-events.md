# Security events (audit trail)

An append-only record of who authenticated, who changed what, and who was
refused, with a one-line structured copy on stdout and three first detections
over it. It exists so that "a new source starts authenticating, then probes
permissions" leaves a trace that can be queried and shipped.

Code: `src/audit/audit.l` (`CloudAgents.Audit`, pure), `src/pgstore/security_events.l`
(`CloudAgents.PgStore.SecurityEvents`, storage and reads),
`src/handlers/security_events.l` (`CloudAgents.SecurityEvents`, recording and
the read routes). Migration `0007_security_events`. Tests:
`tests/audit_tests.l` (pure), `tests/security_events_store_tests.l` and
`tests/security_events_paths_tests.l` (live Postgres).

## 1. Schema

`public.security_events`, one row per event:

| Column | Meaning |
|---|---|
| `id` | identity (`bigint`), also the pagination cursor |
| `occurred_at` | database `now()` at insert |
| `tenant_id` | the tenant the event belongs to; `NULL` when it has none |
| `actor` | the user id; `operator` (operator identity), `maintenance` (maintenance token), or `anonymous` (identity unknown, e.g. a failed authentication) |
| `action` | one of the closed set in section 4 |
| `target` | an identifier: `credential:NAME`, `org:ID`, `user:ID role:admin`, `token:ID`, `invitation:ID`, `session:ID`, a route path for failed authentication. Never a value |
| `outcome` | `success` or `failure` |
| `reason` | for a failure, a class: `missing` (no Authorization header), `malformed` (a header with no usable bearer), `invalid` (credential rejected), `not_allowed` (credential fine, access refused), and for hand-off tokens `frozen`, `throttled` (the daily session cap) and `minter_inactive`; empty for a success |
| `mechanism` | how the request authenticated, or tried to: `operator_token`, `github_oauth`, `import_token`, `handoff_token`, `maintenance_token`, `callback_token`, `model_proxy_token`, `open_mode`, or empty (no credential presented / not tied to one) |
| `source_xff_unverified` | the `X-Forwarded-For` header text, sanitised. **Unverified**, see section 6 |
| `user_agent` | the `User-Agent` header, sanitised |

Every free-form field is passed through `CloudAgents.Audit.sanitize`: only
printable ASCII (32 to 126) survives, everything else (CR, LF, tabs, NUL, DEL,
any non-ASCII) becomes `_`, and so do `"`, `\` and `=`, the characters the log
line's `key="value"` form depends on. Values are cut to a cap (actor and tenant
128, target 200, source 120, user agent 200) before anything else happens.

## 2. Append-only by privilege

The service role `cloudagents_app` is granted `SELECT` and `INSERT` on the table
and nothing else. It cannot `UPDATE`, `DELETE` or `TRUNCATE` a row, and the
owner role (`cloudagents_owner`, used only by `--migrate`) is the only role that
could. The startup self-check (`CloudAgents.Pg.SelfCheck`) refuses to serve if
the service role ever holds `UPDATE`, `DELETE` or `TRUNCATE` on the table, so a
later migration or manual grant cannot silently undo it. The live suite connects
as the service role and shows `UPDATE`, `DELETE` and `TRUNCATE` fail with
`permission denied`. `id` is an identity column, so `INSERT` needs no sequence
grant.

## 3. Tenancy

One design: a **global table** with code-level filtering, the way
`CloudAgents.PgStore.Orgs` authorises its global tables. Row-level security keyed
on one tenant cannot express "events with no tenant" (a failed authentication
happens before any identity is known) or "the operator reads every tenant". So:

- every read takes a `CloudAgents.Audit.Visibility`: `VisOperator(tenantFilter)`
  or `VisOrg(tenantId)`;
- `VisOrg` renders a hard `tenant_id = <that org>` predicate, in the main query
  and in every sub-query of a detection; an empty id renders `FALSE`;
- the org is taken from the caller's validated request scope
  (`CloudAgents.Auth.requestScope()`, which the auth middleware set only after
  checking an active membership), never from a request parameter. A `tenant`
  parameter naming a different org is refused with 403, not honoured.

Events with no tenant (failed authentication, operator-token and maintenance
use, membership syncs that span organisations) are visible to the operator only.
An event about an organisation carries that organisation's id, so its owners and
admins see it; an event about a user's own data (credentials, secrets) carries
that user's personal tenant.

A refused `X-CloudAgents-Org` header is recorded **without** the named
organisation's tenant, so a stranger cannot write rows into another
organisation's trail; the organisation appears in `target`. The same holds for
organisation operations: a refusal is recorded in the organisation's tenant only
when the caller is one of its active members (`Forbidden`, a right they lack);
a non-member's refusal (`NotFound`) has no tenant, the attempted organisation in
`target`, and is read by the operator only.

## 4. Actions and where each is written

The set is closed (`CloudAgents.Audit.Action`; `parseAction` is the only way to
turn text into one). A write names an action by constant, never by string.

| Action | Written by | Notes |
|---|---|---|
| `auth_success` | `admitRequest` (`src/main.l`) for OAuth, import-token and maintenance-token requests and open mode; `exchangeCode` (`src/handlers/oauth.l`) at sign-in | de-duplicated, section 5 |
| `operator_token_use` | `admitRequest` | operator static token, also on maintenance routes where it is allowed; no tenant. During a rotation the actor says which configured value matched: `operator` or `operator:previous` (and `maintenance` / `maintenance:previous` for the maintenance token), never the value (`docs/secret-rotation.md`) |
| `auth_failure` | `admitRequest` (missing, malformed, invalid, not allowed; import token on a non-import route; non-member `X-CloudAgents-Org`); `exchangeCode` (rejected code, whitelist refusal); `authorizeCallbackToken` (`src/handlers/callbacks.l`, container callback bearer) | capped, section 5. Never the credential |
| `auth_throttled` | `failedAuthRefusal` (`src/main.l`) | a failed authentication answered 429 because the source is over its failed-attempt budget (`docs/auth-throttle.md`); `reason = throttled`; once per source per minute. Never the credential |
| `auth_failure` (expired import token) | `admitRequestFull` | mechanism `import_token`, reason `not_allowed`, actor `token:<id>:expired`; a genuine credential whose lifetime ended, so it is NOT charged to the source's failed-authentication budget (`docs/secret-rotation.md`) |
| `auth_failure` / `auth_success` (hand-off token) | `admitRequestFull` | mechanism `handoff_token`; actor `handoff:<token id>` (the synthetic owner) on success and on a route refusal (`not_allowed`, `frozen`), `token:<id>:expired` / `token:<id>:revoked` for an ended token (not charged), `token:<id>:minter_inactive` with reason `minter_inactive` when the person who minted a live token is no longer an owner or admin of its organisation (not charged), reason `throttled` when a token passes its daily session-creation cap, anonymous with reason `invalid` for an unknown one (charged). See `docs/handoff-token.md` |
| `handoff_token_create`, `handoff_token_revoke` | `createHandoffTokenHandler`, `revokeHandoffTokenHandler` (`src/handlers/handoff.l`) | target is the token id (and label on create, and ` model:org_proxy` when the token is minted with `useOrgModelCredentials`), never the secret; a refused or capped mint is a failure |
| `import_token_create`, `import_token_revoke` | `createImportTokenHandler`, `revokeImportTokenHandler` (`src/handlers/imports.l`) | target is the token id and label, never the secret |
| `credential_create`, `credential_update`, `credential_delete` | `putCredentialHandler`, `deleteCredentialHandler` (`src/handlers/credentials.l`) | target is the credential name. A write to an existing name is an update |
| `secret_delivery` | `getSecretRequestHandler` (`src/handlers/callbacks.l`) | when the container is handed the value, once; failure if the credential is gone |
| `secret_decision` | `answerSecretRequestHandler` | the human's approve or deny |
| `org_create` | `createOrgHandler` (`src/handlers/orgs.l`) | |
| `org_github_connect` | `connectGitHubOrgHandler` (`src/handlers/org_sync.l`) | success and refusals |
| `org_member_role_change`, `org_member_remove` | `setRoleHandler`, `removeMemberHandler` | refusals for permission reasons are recorded as failures |
| `org_membership_sync` | `syncAtSignIn`, `syncUser`, `suspend` (`src/handlers/org_sync.l`) | only when a sync changed or suspended something; no tenant (one sync can touch several organisations) |
| `org_invitation_create`, `org_invitation_revoke`, `org_invitation_accept` | `createInvitationHandler`, `revokeInvitationHandler`, `acceptInvitationHandler` | target carries ids and roles, never the invitation token |
| `graph_ingest_token_set`, `graph_ingest_token_clear` | `setGraphIngestTokenHandler`, `clearGraphIngestTokenHandler` | the token value is never recorded; a refused attempt is a failure row |
| `platform_mint_key_set`, `platform_mint_key_clear` | `setPlatformMintKeyHandler`, `clearPlatformMintKeyHandler` | the key value is never recorded; a refused attempt is a failure row |
| `ingress_key_set`, `ingress_key_clear` | `setIngressKeyHandler`, `clearIngressKeyHandler` | the key value is never recorded; a refused attempt is a failure row |
| `web_session_create`, `web_session_logout`, `web_session_revoke` | `startSession`, `logout`, `revokeOwnHandler`, `revokeUserHandler`, and the revocation when GitHub rejects a session's token (`src/handlers/web_session.l`) | target `public:<handle>` (never the session id, the CSRF token or a GitHub token), with `reason:` for a revocation by the server; refused revocations are failures. Failed session authentication is an `auth_failure` of mechanism `web_session` (`invalid` for an unknown id, `not_allowed` for an ended one or a CSRF refusal). See `docs/browser-sessions.md` |
| `runner_credentials` | `CloudAgents.RunnerBroker.recordRunGrant`, once per run, after the grant row is written and before the container is created (`src/runner_credentials/broker.l`) | target `session:<id>;run:<n>;mode:<mode>;source:<app_token\|vault\|none>;digest:<16 hex>[;model:org_proxy];names:<comma-separated credential names>`: names only, never a value, a token or a key. The full record, with the repositories and token expiry, is `run_credential_grants` (`docs/runner-credentials.md`). A run whose model access came through the organisation model proxy adds `;model:org_proxy` (`docs/org-model-credentials.md` 2.5; a run of a hand-off token minted with `useOrgModelCredentials` does), and its `names` are the names really delivered plus the proxy token's scope (the model key itself was not delivered to the container). A run of such a token refused at start is a failure row with target `session:<id>;model:org_proxy;refused:<code>` (`no_model_credential`, `model_proxy_not_configured`, `model_harness_unsupported`, `model_harness_gated` or `throttled`) |
| `repo_mcp_trust_change` | `setRepoMcpTrustHandler` (`src/handlers/profiles.l`) | target `profile:<id>;trust:<on\|off>`; names only. Turning trust on lets a cloned repository's own `.mcp.json` run commands (`docs/runner-isolation.md`) |
| `github_app_set`, `github_app_clear` | `setGithubAppHandler`, `clearGithubAppHandler` | the organisation's own GitHub App (docs/tenant-github-apps.md); neither the key nor the App id is recorded; a refused attempt is a failure row |
| `org_model_credential_set`, `org_model_credential_revoke` | `putModelCredentialHandler`, `revokeModelCredentialHandler` (`src/handlers/org_model_credentials.l`) | an organisation's stored model key (`docs/org-model-credentials.md`); target `org:<id> name:<NAME>`, with the name only when it is on the allowlist (`ANTHROPIC_API_KEY`, `GEMINI_API_KEY`), never a value, a prefix, a hash or a name the caller typed. A refused permission attempt (a member, a stranger, a suspended member, the operator token) is a failure row with reason `not_allowed`; a refused name or value is a failure row with reason `invalid` naming only the organisation. A revoke of a name with nothing stored is a 404 and writes no row. Written during a freeze too: set and revoke are not blocked by the kill switch |
| `model_proxy_first_use` | `CloudAgents.ModelAuth.decideWith` (`src/handlers/model_auth.l`, the `--model-auth` mode) | success, once per run token, on the first request the proxy ACCEPTED (the one that claimed the token's first use, after the key was read and the caps passed); mechanism `model_proxy_token`; target `session:<id> run:<n> provider:<anthropic\|google> org:<tenant id> name:<ANTHROPIC_API_KEY\|GEMINI_API_KEY>`. The audit proof that the organisation's key was used by that run. Never the key, the token or its hash (`docs/org-model-credentials.md` 2.11) |
| `model_proxy_refused` | the same | failure, mechanism `model_proxy_token`; target `provider:<p> reason:<r>`, with `session:<id> run:<n>` first when the token resolved. Reason `invalid` (unknown token), `malformed`, `missing`, `revoked`, `expired`, `frozen`, `minter_inactive`, `throttled` (over a cap, including the per-run request cap), `no_model_credential` (no key stored), `model_credential_unreadable` (a stored key that does not decrypt), `not_allowed` (route, header, provider or scope). An unknown or malformed token is charged to the source's failed-authentication budget (`docs/auth-throttle.md`) and, past it, recorded as `auth_throttled` instead; a genuine token whose run is over is not charged. A refused front secret, and `unavailable` (the database is the thing that failed), write no row, only the `AUDIT model_proxy` log line. Failure rows are capped like every failure row |
| `secret_detected` | `recordCaptureSignals` (`src/docker_manager.l`) | target `session:<id>;seq:<lo>-<hi>;kinds:<kind>:<count>,...`; kinds and counts only, never a value or a fingerprint. One per consumed capture batch, at most 20 per run (`docs/capture-redaction.md` §4) |
| `freeze`, `unfreeze` | `freezeHandler`, `unfreezeHandler` (`src/handlers/freeze.l`) | every freeze, every lift that changed something, and every refused attempt as a failure (`not_allowed`, or `invalid` for a caller with no membership, filed under no tenant). Target `global`, `tenant:<id>` or `user:<id>[@<tenant>]`, never the reason text. See `docs/kill-switch.md` |
| `secret_delivery` (failure, reason `frozen`) | `createSecretRequestHandler`, `getSecretRequestHandler` | a secret request or delivery refused because the kill switch applies; target names the credential and session, never a value |

Recording never changes a response. The write uses its own unit
(`PgStore.SecurityEvents.insertEvent`, committed at once), so a request that
later fails or rolls back still leaves its event; any store failure is logged
and swallowed.

### Coverage

Each action is tested from its real code path (`tests/security_events_paths_tests.l`)
except:

- `org_github_connect`, and the `exchangeCode` events: the handlers call GitHub.
  Covered by the writer API only (`org_github_connect`); the sign-in events are
  one-line calls in `exchangeCode`, not exercised offline.
- `freeze`, `unfreeze`: covered from the real handlers (`tests/freeze_handlers_tests.l`).
- `org_membership_sync`: covered through `syncUser`'s suspend path, not the
  reconcile path (which needs a GitHub token).

Not recorded, on purpose: successful container-callback authentication (a
container polls constantly; the actions that matter record themselves), reads of
the trail, and every request of an already-seen (mechanism, actor, source).

## 5. Volume control

- **Successful authentication is de-duplicated** by (mechanism, actor, tenant)
  for 10 minutes per process. The source is **not** in the key: it is
  client-controlled, so keying on it would let one valid identity write a row per
  spoofed header. The row carries the first source of the window. The key is
  reserved before the write and given back unless the row was stored, so a failed
  or capped write never suppresses later rows. The table holds at most 4096 keys
  in two generations; when the current generation is full new keys are
  **refused** (their events go to stdout only, `store="dedupe_full"`), and live
  keys are never cleared or evicted early.
- **Two separate per-minute budgets, database-side**, both in the `INSERT`
  statement: **600 failure rows** and **600 non-failure rows** per rolling minute
  (`failureEventsPerMinute`, `successEventsPerMinute`), each with a partial index
  on `occurred_at`. Beyond a budget the event is logged to stdout only
  (`store="rate_capped"`) and one summary line (`AUDIT security_event_cap ...`)
  is printed per budget per minute. Under a race a budget can be overshot by the
  number of concurrent writers, never unboundedly. Tested with small budgets in
  `tests/security_events_store_tests.l`.
- **One source cannot exhaust the failure budget, and a client cannot choose
  whose budget it spends.** Inside the 600-row failure budget each source may
  write at most **60 failure rows** a minute (`failureEventsPerSourcePerMinute`),
  checked in the same `INSERT`, so a single flooding source stops at 60 and the
  other sources' failed authentications are still recorded. A "source" here is
  the **trusted-hop** `X-Forwarded-For` entry: the `CLOUD_AGENTS_TRUSTED_PROXY_HOPS`-th
  entry from the right (default 1, the one our own proxy appended), only when it
  is shaped like an address, case-folded. It is the same key the failed-authentication
  throttle uses (`CloudAgents.Throttle.sourceKey`, `docs/auth-throttle.md`), derived
  in SQL from the stored text, never the whole client-supplied header. So an attacker
  who forges a victim's address in the front of its own header spends the attacker's
  budget (its real address is the entry the proxy appended), cannot fill the victim's
  60 rows, and cannot mint a fresh budget by varying the forged prefix. A header
  longer than 120 characters keeps its last 120 (`sourceFromForwarded`), so padding the
  front cannot push the trusted entry out of the stored text. An event whose trusted-hop
  entry is absent, malformed or beyond the chain, or any event when
  `CLOUD_AGENTS_TRUSTED_PROXY_HOPS=0`, has no source and is charged to the global
  budget only (so with `0`, or with no trusted proxy in front, there is no per-source
  fairness; see below). Tested in `tests/security_events_store_tests.l` ("a forged
  X-Forwarded-For cannot spend another source's failure budget").
- **Cost of the per-source count.** The two failure counts in the `INSERT` read only
  failure rows of the last minute, through the partial index `security_events_failures`
  (`occurred_at WHERE outcome = 'failure'`), which the global cap bounds at about 600
  rows (plus the race overshoot). The per-source predicate is evaluated as a filter on
  those rows, so the cost does not grow with the table. A measured plan on 616 recent
  failure rows against a larger table: one index-only scan for the global count and
  one index scan with a filter for the source count, about 9 ms in total. The wider
  `security_events_actor_source (actor, source_xff_unverified, occurred_at)` index is
  for the detections, not this path, and no new index or migration is needed.
- **The failure budget can still be exhausted by many sources.** A flood spread
  over 10 or more distinct sources (or a deployment where the source header is
  forgeable, section 6, or `CLOUD_AGENTS_TRUSTED_PROXY_HOPS` is wrong for the deployment: with no trusted hop the source is not identified and only this global budget applies) can fill the global budget, after which failure rows are
  **not guaranteed** for the rest of that minute. The stdout line is written for
  every event regardless and is the complete copy; ship it. No `rate_capped` row
  is written (that would be another insert an attacker could trigger).

## 6. Source address honesty

`Lyric.Web`'s request has no peer address. The only source information is the
`X-Forwarded-For` header, which the Caddy proxy in `deploy/` sets (Caddy does
not trust an incoming one by default) but which any client can set when nothing
trusted sits in front, and which, when Caddy is itself behind another proxy,
carries that proxy's address unless that proxy is declared trusted (Caddy
`trusted_proxies`). It is therefore stored as given, sanitised, in a column
named `source_xff_unverified` and rendered under the same name on stdout and in
the API. It is evidence for investigation and detection, never an access
decision. "First-seen source" and "new source" below mean first-seen *header text*:
they are advisory, since a client that can reach the service directly can
present any value, and a spoofer can also pre-seed a source it later reuses.

One use of the source is deliberately NOT advisory: the per-source failure-row cap
(section 5) keys on the trusted-hop entry (`CLOUD_AGENTS_TRUSTED_PROXY_HOPS`), not on
the whole header, because the header text is client-controlled while the entry our own
proxy appended is not. That is as sound as the proxy: if the entry at that position is
not really the proxy-observed client address (hops set too high or too low, or a client
that can reach the API without the proxy), an attacker can choose a key and spend that
key's 60 rows, and the failure rows of the genuine holder of that address are then
suppressed for the rest of the minute. The stdout copy still carries every event. The
detections in section 9 are still keyed on the stored header text and stay advisory.

## 7. Stdout copy

One line per event, written whether or not the row was stored:

```
AUDIT security_event action="credential_create" outcome="success" reason="" mechanism="github_oauth" actor="gh-123" tenant="personal:gh-123" target="credential:GITHUB_TOKEN" source_xff_unverified="203.0.113.9" user_agent="curl/8" store="stored"
```

Every value is double-quoted and cannot contain `"`, `\`, `=` or a line break.
`store` is `stored`, `rate_capped` or `store_failed`. The line is a function of
the same sanitised fields as the row, so whatever the row cannot contain, the
line cannot.

## 8. Read API

Both routes are ordinary authenticated routes.

`GET /api/security-events` : newest first. Query parameters: `limit` (default
50, hard maximum 200), `before` (an event id, exclusive: pass the previous
response's `next`), `action`, `outcome`, `actor` (exact match), and, for the
operator only, `tenant`. The response is `{"events":[...],"next":"<id>"}`;
`next` is present when a full page came back.

`GET /api/security-events/detections` : the three detections, section 9.

Who may read:

| Caller | Result |
|---|---|
| operator token (`mechanism = operator_token`) | every tenant and tenant-less rows; `tenant` narrows |
| owner or admin of the active organisation (`X-CloudAgents-Org`, default personal) | that organisation's rows only |
| member of the active organisation | 403 |
| not an active member | 404 (`organisation not found`, as the organisation routes) |
| `tenant` naming another organisation (non-operator) | 403 |
| open mode (`CLOUD_AGENTS_ALLOW_UNAUTHENTICATED=1`) | treated as an ordinary user of the operator identity's personal tenant, **not** as the operator |
| import token or unauthenticated | refused by the auth middleware (403 / 401) |

Reads are not themselves recorded (the operator-token use that authorised one
is, once per source per window).

## 9. Detections

Pure SQL, computed only from rows the caller may see. Defaults and ranges are in
`CloudAgents.Audit.defaultDetectionParams` / `clampDetectionParams`; every
parameter is a query parameter of the detections route and is clamped, not
rejected.

1. **First-seen source for an identity** (`firstSeenSources`): `auth_success`
   events in the last `windowHours` (24) whose (actor, source) pair has no
   `auth_success` in the `lookbackHours` (720) before that window, for an actor
   that had at least `minPriorSources` (1) other sources then. A brand-new
   identity is not flagged at the default; pass `minPriorSources=0` to flag it.
2. **Burst of failed authentication** (`failedAuthBursts`): over the last
   `horizonHours` (24), `auth_failure` events counted in a sliding frame of
   `burstMinutes` (5), per source and per known actor; a key is reported when a
   frame held more than `burstThreshold` (10). Failures before an identity is
   known share the actor `anonymous`, which is not counted as one identity, and
   an absent or forged source is not counted as one source; a third **global**
   bucket counts every visible failure in the frame so rotating, absent or forged
   sources cannot spread a flood below the per-key thresholds.
3. **Operator token from a new source** (`operatorNewSources`):
   `operator_token_use` events in the last `windowHours` whose source has no
   `operator_token_use` in the `lookbackHours` before that window. These rows
   have no tenant, so only the operator sees this detection populated. An
   operator narrowing with `tenant` does not hide them.

No alerting or delivery: the routes return rows, and the stdout lines are what a
log shipper alerts on.

Cost bounds: the lookback is clamped to at most 720 hours, the window and
horizon to 720, and every query is index-supported; there is no statement
timeout beyond the connection's default, so a very large table makes the
detections slow, not wrong (reviewed, accepted).

## 10. Retention

The service role still cannot `UPDATE`, `DELETE` or `TRUNCATE` the table, and the
startup self-check still refuses to serve if it can (section 2). Pruning goes
through one narrow door instead (migration `0017_security_events_retention`):

- **`public.prune_security_events(p_retention_days, p_limit)`**, `SECURITY DEFINER`,
  owned by the owner role (the table has no row-level security, so the owner
  needs no extra grant), fixed `search_path`, `EXECUTE` revoked from `PUBLIC` and
  granted to the service role only. It deletes the **oldest** rows older than the
  window and nothing else. Two limits are inside the function, so even a
  compromised service role cannot push past them: a window below **30 days** is
  treated as 30 (recent evidence can never be deleted), and one call removes at
  most **10000** rows.
- **`POST /api/maintenance/prune-security-events`** (operator or maintenance
  token, like every `/api/maintenance/*` route; polled hourly by
  `deploy/maintenance.sh`) reads the window from
  `CLOUD_AGENTS_SECURITY_EVENTS_RETENTION_DAYS` and calls the function up to 10
  times a request (at most 100000 rows), answering `{"retention_days":N,"pruned":P}`
  and printing `AUDIT security_events_pruned ...` when it deleted anything.
- **Cost.** The function finds its batch with `WHERE occurred_at < <cutoff> ORDER BY id
  LIMIT <n>`. While old rows exist this walks the primary key from the oldest id and
  stops at the limit (measured 6 ms for a 10000-row batch over 2 million rows). When
  nothing is old enough, the usual state of an hourly poll, it is one sequential scan
  (measured about 150 ms over 2 million rows, parallel). That is cheap enough for an
  hourly job on a table bounded by the retention window, so there is no `occurred_at`
  index for it: a full index would add a write to every event insert for a job that
  runs once an hour. Revisit if the table grows into the hundreds of millions of rows.
- **Tests.** The function and handler are covered over live Postgres in
  `tests/security_events_store_tests.l`, including the maintenance-token admission
  of the route; `tests/main_tests.l` pins that the route is registered once, as a
  `POST`, to the prune handler, and that anonymous, wrong, operator-token and
  OAuth-shaped credentials are refused on it (the router is built inline in `main()`,
  so registration is checked against the source text).
- **The window**: pruning is **opt-in**. Unset or blank means off (nothing is
  deleted, so a deploy never destroys audit data); `0` is off too. To turn it on
  set a whole number of at least 30 (400 days is a sensible start). Text, a sign,
  a decimal, a number below 30 or an absurdly large one is invalid and **deletes
  nothing** (a note is logged), so a typo can never shorten the window.

The startup self-check needs no change: it asserts the service role holds no
table-level `UPDATE`/`DELETE`/`TRUNCATE`, which stays true; a function the role
may execute is not a table privilege. (Do not "fix" the check to forbid the
function: it is the supported prune path. A new function that deletes from this
table must keep the same floor and batch limits.) To archive before deleting,
copy rows out as the owner role first; the job does not archive. The pruning
itself is not an event row (it would be an insert an attacker could provoke by
nothing, but a deletion record in the table it prunes protects little); the
stdout `AUDIT` line is the record, and the maintenance token's own
authentication is an ordinary success event.

## 11. Not covered

- Per-request success, successful container-callback authentication, and reads.
- A verified peer address (section 6).
- Cross-instance de-duplication: the key table is per process, so with several
  API instances an identity can be recorded once per instance per window.
- Alerting, archiving, tamper-evidence beyond privileges (no hash chain: the
  owner role can still change history).
- The kill switch itself (`freeze`/`unfreeze`).
