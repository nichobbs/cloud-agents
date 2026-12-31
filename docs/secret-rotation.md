# Secret rotation and expiry

Every static secret this repository holds, who owns it, where it lives, how long it lives, how to
rotate it on a **running** stack, what a leak costs, and what is automated. The runbooks are at the
end. Companion to the platform half (`testamur` admin token and signing key), which has its own page.

Principles:

- A rotation has an **overlap**: the old and the new value are both accepted for a while, so no
  client has to be switched in the same instant. Where the credential has two slots by design (GitHub
  App keys, OAuth client secrets, import tokens) the overlap is the vendor's or the data model's; for
  the operator token, the maintenance token and the vault key it is `..._PREVIOUS`.
- The previous value is the **same credential**, never a wider one: it is honoured exactly where and
  how the current value is, it is ignored (with a startup warning) when unusable, and it never opens
  a deployment that has no current value.
- The overlap is **observable**: the security events record which value was used
  (`actor operator:previous`, `maintenance:previous`), so you can see when the old one is no longer
  used. Values are never logged or recorded; key ids (a one-way hash prefix) may be.
- Rotation is routine, not an incident: nothing here needs downtime beyond an ordinary rolling
  restart of the API. A single-container compose stack answers `502` for the seconds a restart takes;
  with two replicas, or a health-gated rollout in front, no request fails.

## Inventory

TTL is the lifetime the secret has on its own. "Automated" says what the code does for you.

| Secret | Owner | Where it lives | TTL | Rotation (running stack) | Blast radius if leaked | Automated / manual |
|---|---|---|---|---|---|---|
| `CLOUD_AGENTS_API_TOKEN` (operator token) | operator | deploy env (`.env`, Coolify) of the API; operators' shells for `scripts/kill-switch.sh`, `upload-credentials.sh` | none (static) | `CLOUD_AGENTS_API_TOKEN_PREVIOUS` overlap, runbook A | everything: operator identity on every route, freeze/unfreeze, all tenants' admin surfaces; not user vault values in the clear, but it can create runs that use them | accepts both, labels which matched, startup banner: **automated**; generating and distributing the new value: manual |
| `CLOUD_AGENTS_MAINTENANCE_TOKEN` | operator | env of the API and of the `maintenance` poller container | none | `CLOUD_AGENTS_MAINTENANCE_TOKEN_PREVIOUS` overlap, runbook B | `/api/maintenance/*` only: run the sweeps (reap, scheduled jobs, observer, graph-ingest drain). No read of sessions or vault. Not accepted on any other route | same as above |
| `ENCRYPTION_KEY` (vault master key) | operator | env of the API (and of `--reencrypt`) | none | `ENCRYPTION_KEY_PREVIOUS` + `--reencrypt`, runbook C | with database access: every vault credential, GitHub refresh tokens, tenant graph-ingest tokens, browser-session GitHub tokens. Without database access: nothing | key ids on every blob, decrypt by id, legacy fallback, `--reencrypt` (resumable, idempotent), banner: **automated**; backups: manual (see C) |
| Postgres `cloudagents_app` password (service role) | operator | `LYRIC_CONFIG_DB_CONNECTION_URL`, `CLOUD_AGENTS_PG_APP_PASSWORD` | none | `ALTER ROLE` then rolling restart, runbook D | the service's own access: all rows, subject to RLS only through the app's discipline. Cannot change schema | **manual**: Postgres has one password per role, so there is no overlap; running connections stay valid until the pool recycles |
| Postgres `cloudagents_owner` password | operator | `CLOUD_AGENTS_MIGRATE_DATABASE_URL`, `CLOUD_AGENTS_PG_OWNER_PASSWORD`; used only by `--migrate` and the `migrate` container | none | `ALTER ROLE`, update the env; no running process holds it | schema changes, grants, RLS policies (it is subject to RLS for data, but it can alter policies) | manual; nothing running depends on it |
| Postgres `cloudagents_claimer`, `cloudagents_migrator` | n/a | roles are `NOLOGIN`; the migrator's password is random at init and never used (`deploy/postgres/init.sh`) | n/a | nothing to rotate; the startup self-check refuses to serve if either can log in | n/a | automated check |
| Postgres superuser password (`CLOUD_AGENTS_PG_SUPERUSER_PASSWORD` / `POSTGRES_PASSWORD`) | operator | the `postgres` container only; never in the API's environment | none | `ALTER ROLE postgres PASSWORD`; update `.env` for the next container creation | everything in the database | manual |
| `CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY(_B64)` + `CLOUD_AGENTS_GITHUB_APP_ID` | operator (GitHub App owner) | env of the API | none | GitHub allows two private keys per App: add, deploy, delete the old, runbook E | mint installation tokens for every installation of the App (contents/PR scopes the App holds) | **manual** with a native overlap; per-run tokens it mints expire in an hour |
| GitHub OAuth client secret (`CLOUD_AGENTS_GITHUB_CLIENT_SECRET`, `LYRIC_CONFIG_CLOUDAGENTS_OAUTH_GITHUB_CLIENTSECRET`) | operator (OAuth App owner) | env of the API | none | GitHub allows two client secrets per OAuth App: add, deploy, delete the old, runbook F | with a user's authorisation code, exchange it for that user's token; cannot act without a code | manual with a native overlap |
| `CLOUDAGENTS_GRAPH_INGEST_TOKEN` (global fallback bearer to the platform) | operator | env of the API | per platform key (platform side) | mint a platform key, swap the env, revoke the old, runbook G | post provenance objects to the platform graph under the key's tenant; ingest scope only | env read fresh at each delivery attempt (no persisted copy); mint and revoke are the platform's: manual |
| Tenant GitHub App keys (`tenant_github_apps`) | org owner / admin | database, encrypted under `ENCRYPTION_KEY`; set with `POST /api/orgs/{id}/github-app` (docs/tenant-github-apps.md) | until the owner rotates it | generate a new key in the App's settings, `POST` it (replaces the old atomically), then delete the old key at GitHub | revoke the key at GitHub, then `DELETE` the App | covered by `--reencrypt` for the at-rest key; the App key itself is rotated by the owner |
| Tenant graph-ingest tokens (`tenant_graph_ingest_tokens`) | org owner / admin | database, encrypted under `ENCRYPTION_KEY`; set with `POST /api/orgs/{id}/graph-ingest-token` | per platform key | set the new token (replaces the old atomically), then revoke the old at the platform, runbook G | as above, for that tenant | covered by `--reencrypt` for the at-rest key; the token itself is rotated by the owner |
| Tenant platform mint keys (`tenant_platform_mint_keys`) | org owner / admin | database, encrypted under `ENCRYPTION_KEY`; set with `POST /api/orgs/{id}/platform-mint-key`; sent only as the bearer of one request to `CLOUD_AGENTS_PLATFORM_URL` per run start | per platform key (`mint` scope) | mint a new `mint`-scope key at the platform, set it (replaces the old atomically), then revoke the old; a run already started keeps its token until it expires | one repository token per run for that tenant's mapped installations, nothing else on the platform | covered by `--reencrypt` for the at-rest key; the key itself is rotated by the owner |
| Tenant ingress keys (`tenant_ingress_keys`) | org owner / admin | database, encrypted under `ENCRYPTION_KEY`; set with `POST /api/orgs/{id}/ingress-key`; delivered to that tenant's runners as `~/.npmrc` (mode 600) | per platform key (`ingress` scope) | mint a new `ingress`-scope key at the platform, set it (replaces the old atomically), then revoke the old; runs already started keep the old key until they end | package fetches through the registry proxy for that tenant; no graph route | covered by `--reencrypt` for the at-rest key; the key itself is rotated by the owner |
| Organisation model credentials (`tenant_model_credentials`) | org owner / admin (never the operator token) | database, encrypted under `ENCRYPTION_KEY`; set with `PUT /api/orgs/{id}/model-credentials/{name}`, listed (names only) with `GET`, revoked with `DELETE` (`docs/org-model-credentials.md`); no route returns a value and no API handler decrypts the table (a test pins it) | until the owner rotates it | `PUT` the new value (replaces the old atomically), then revoke the old key at the provider; `DELETE` stops any future use at once | the provider account's quota for that key; a leak needs a database plus `ENCRYPTION_KEY` compromise. Set and revoke still work during a freeze | at-rest key covered by `--reencrypt` (a `Reencrypt.targets` entry); the key itself is rotated by the owner: manual |
| Egress log collector token (`CLOUD_AGENTS_EGRESS_COLLECTOR_TOKEN`) | operator | `.env` / Coolify variable, read by the API and `egress-collector` | until the operator rotates it | set a new value and recreate the API and `egress-collector` together; the collector keeps its place in the log and resends | whoever holds it and can reach the API directly can write what any run connected to (the public listener never serves the route) | manual rotation; unset stops collection |
| Egress proxy credential secret (`CLOUD_AGENTS_EGRESS_AUTH_SECRET`) | operator | `.env` / Coolify variable, read by the API and `egress-proxy`; runners get only a per-run HMAC of it | until the operator rotates it | set a new value and recreate the API and `egress-proxy` together; runs already going are refused by the proxy from then on | whoever holds it can write egress log lines as any run | manual rotation; unset turns attribution off |
| Model proxy front secret (`CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET`) | operator | `.env` / Coolify variable, read by `model-proxy` (Caddy) and `model-auth`; not given to the API | until the operator rotates it | set a new value (at least 32 characters, `openssl rand -hex 32`) and recreate `model-proxy` and `model-auth` together (`docker compose up -d model-auth model-proxy`); requests fail with 403 for the few seconds between, and the harness retries. Unset, `model-auth` refuses everything and the proxy is off | whoever can reach `model-auth` (it is on no agent network) could ask it for a key | a mismatch is refused in constant time and logged as `front_secret` by `model-auth`: manual rotation |
| Import tokens (`cai_...`, `import_tokens`) | each user, per tenant | the importer (a claude.ai scheduled task's network secret); hash in the database | **30 days** by default (`CLOUDAGENTS_IMPORT_TOKEN_TTL_DAYS`, 1 to 365) | create a new token, give it to the importer, revoke the old, runbook H | import routes only (`/api/imports/claude/*`) for one user in one tenant: can add findings to that user's inbox, cannot read sessions or start runs | expiry judged on the database clock, refusal recorded, the page lists the expiry: **automated**; swapping the importer's secret: manual |
| Hand-off tokens (`rf_...`, `handoff_tokens`) | each organisation | the integrating product (Rangefinder's network secret); hash in the database | **30 days** by default (`ttlDays` 1 to 90 on mint), at most 5 live per organisation (`CLOUDAGENTS_HANDOFF_MAX_TOKENS_PER_ORG`) | mint a new token, give it to the integrator, revoke the old, runbook I | the listed session routes for one organisation, as no user, own sessions only (`docs/handoff-token.md`) | expiry judged on the database clock, refusal recorded, the listing shows the expiry: **automated**; swapping the integrator's secret: manual |
| `CLOUDAGENTS_IMPORT_TOKEN` | the importer's copy of an import token | the importer's environment | same as the token | same as H | same as above | manual |
| Browser session ids (`web_sessions`) | each user | an HttpOnly cookie; the database holds only the SHA-256 | 12 hours absolute, 2 hours idle (`docs/browser-sessions.md`) | not rotated: sign out, or the user/operator revokes; a changed `ENCRYPTION_KEY` with no previous key makes sessions unreadable and ends them | one user's session until it ends | automated expiry; their stored GitHub token is covered by `--reencrypt` |
| MCP callback tokens | each run | random per run, only the hash is stored, cleared at run end, cancel and freeze | the run | nothing to rotate | one session's callback routes, until the run ends | automated |
| Per-run GitHub installation tokens | each run | the runner's environment, never stored | 1 hour (GitHub) | nothing to rotate | the run's repositories, for an hour | automated (`docs/runner-credentials.md`) |
| User vault credentials (GitHub tokens, model API keys) | each user | database, encrypted under `ENCRYPTION_KEY` | set by the user | the user stores a new value (`POST /api/credentials`), runner credentials are scoped per run | that user's upstream account | the user's; at-rest key covered by `--reencrypt` |
| `CLOUD_AGENTS_SUMMARIZER_KEY` | operator | env of the API | per the provider | swap the env and restart; the provider usually allows two keys | the summariser account's quota | manual |
| `CLOUD_AGENTS_DOCKER_GID`, `CLOUD_AGENTS_DOCKER_TCP_HOST` | n/a | env | n/a | not secrets: the proxy holds the socket and the API holds no Docker credential (`docs/runner-isolation.md`) | n/a | n/a |

Not secrets, so not listed: key ids, public handles (`web_sessions.public_id`), OAuth client ids.

## What the code guarantees

- **Operator and maintenance tokens** (`CloudAgents.Auth`): `matchGeneration` compares the presented
  bearer with BOTH configured values on every request (no early exit), constant time, and reports
  which one matched. An empty configured value never matches. The previous operator value is dropped
  unless a current one is set and the two differ. The previous maintenance value must meet the
  maintenance rules itself (at least 32 characters, different from the operator token and its previous
  value) and differ from the current maintenance token, and only counts when the current maintenance
  token is usable. The maintenance values are accepted on `/api/maintenance/*` only; on any other
  route they are unknown bearers. The previous operator value is accepted wherever the current one is,
  including on the maintenance routes exactly when the current one is
  (`CLOUD_AGENTS_MAINTENANCE_ALLOW_OPERATOR_TOKEN` and the legacy single-token case).
- **Which value was used** is the audit actor: `operator`, `operator:previous`, `maintenance`,
  `maintenance:previous` (`docs/security-events.md`). Query the events for the `:previous` actors; when
  there are none over a period longer than your longest client cycle, remove the previous value.
- **Startup banner** says whether a previous value is set and honoured, or set and ignored (and why),
  never the value. Same for `ENCRYPTION_KEY_PREVIOUS`, with key ids.
- **Vault ciphertext** is `k1:<key id>:<base64 body>`. The key id is the first 8 hex characters of
  SHA-256(`cloud-agents-key-id` || key): one-way and safe to log. Encryption always uses
  `ENCRYPTION_KEY`. Decryption picks the key by id; a legacy blob (no prefix, written before this
  change) is tried with the current key, then the previous one, so there is no flag day. A blob under
  an unknown id fails with that id in the message, never with garbage; a relabelled blob fails the
  MAC.
- **`--reencrypt`** (below) rewrites every encrypted column under the current key.
- **Import tokens** carry `expires_at`, judged by the database clock in the statement that records the
  use. An expired token is refused with a security event (actor `token:<id>:expired`, mechanism
  `import_token`, reason `not_allowed`) and is **not** charged to the source's failed-authentication
  budget: it is a genuine credential that ended, like an ended browser session, not a guess.

- **Hand-off tokens** carry `expires_at` (30 days by default, 90 at most) judged the same way. An expired or
  revoked token is refused 401 with a security event (mechanism `handoff_token`, actor `token:<id>:expired` or
  `:revoked`) and is not charged to the source's budget; an unknown `rf_` token is a charged guess.

## `--reencrypt`

```sh
dotnet bin/CloudAgents.dll --reencrypt --dry-run   # count by key id, change nothing
dotnet bin/CloudAgents.dll --reencrypt             # rewrite under the current key
dotnet bin/CloudAgents.dll --reencrypt --limit 500 # stop after 500 rewrites (resume by running again)
```

- **Role.** The service role (`LYRIC_CONFIG_DB_CONNECTION_URL`), not the owner. Row-level security is
  forced on every tenant- and user-owned table and binds every role, the owner included, so no role
  can read all tenants at once. The service role already reads and writes exactly these rows, can list
  `users` and `tenants`, and needs no new grant. The command visits each user and each tenant in its
  own scoped transaction, so the isolation is exactly the running service's. Run it with the same
  environment as the API (compose: `docker compose run --rm api --reencrypt`, the image entrypoint already runs the dll).
- **What it covers**, and only this (a test fails if a new `*_encrypted` column is not listed):
  `credentials.value_encrypted`, `github_oauth_refresh.refresh_token`,
  `tenant_graph_ingest_tokens.value_encrypted`, `tenant_ingress_keys.value_encrypted`, `tenant_platform_mint_keys.value_encrypted`, `tenant_github_apps.key_encrypted`,
  `tenant_model_credentials.value_encrypted` (the table exists from migration `0025`, empty until the management route ships;
  its inventory row and runbook come with that route, docs/org-model-credentials.md section 2.9),
  `web_sessions.github_token_encrypted`.
- **Idempotent, resumable.** A value already under the current key is left alone, so an interrupted
  run is finished by running it again. A rewrite is `UPDATE ... WHERE value = <the old blob>`, so a
  value the running service changed meanwhile is not overwritten with stale plaintext. Each user,
  each tenant and each batch of 200 web sessions is one transaction.
- **Refuses to run** (exit 2, changes nothing) when `ENCRYPTION_KEY_PREVIOUS` is not set and values
  exist under a key id that is not the current one; it prints the counts by key id, never a value.
- **Whom it visits.** Every row of `users` and of `tenants`, because RLS hides everything else. The
  service provisions a user's and a tenant's row before it stores anything for them, so none is
  missed in practice; a value owned by an id with no `users`/`tenants` row would not be seen, and the
  after-count would not include it.
- **`--limit N`** takes a whole number (at most 9 digits); anything else exits 2 rather than meaning
  "no limit".
- **Report**: counts by key id before and after, rewritten, failed. **Exit code**: 0 when every value
  is under the current key and nothing is unreadable (the previous key can go); 1 when something is
  left or unreadable (keep the previous key and look at the counts); 2 when refused or
  misconfigured. A value under a third key (neither current nor previous) is reported as stuck and
  left byte-for-byte unchanged.

## Upgrading to the keyed format, and rolling back

From this release every new or changed vault value is written as `k1:<key id>:<body>`, with no flag. A
build from before this release cannot read it (it fails to decode, and the runner then starts without
that credential, with a warning). So: **deploy the new build to every API instance before anything
can write** (a mixed fleet makes old instances unable to read what new ones write), and treat a
rollback after the new build has run as unsafe for every value written since: restore those values or
roll forward. A two-release rollout (read the new format first, write it later) is not implemented.

## Runbooks

Do each on the running stack. "Redeploy" means an ordinary rolling restart of the API.

### A. Operator token

1. Generate the new value: `openssl rand -hex 32`.
2. Set `CLOUD_AGENTS_API_TOKEN_PREVIOUS=<the old value>` and `CLOUD_AGENTS_API_TOKEN=<the new value>`;
   redeploy. The log says `rotation: CLOUD_AGENTS_API_TOKEN_PREVIOUS is set`.
3. Move every client to the new value (`scripts/kill-switch.sh`, `scripts/upload-credentials.sh`,
   monitoring, your own tooling). Both values work meanwhile.
4. Watch `GET /api/security-events` for actor `operator:previous`. When it has been quiet for longer
   than your slowest client's cycle, continue.
5. Remove `CLOUD_AGENTS_API_TOKEN_PREVIOUS`; redeploy. Verify the old value now returns 401.

If the old value leaked, skip the wait: do steps 1 and 2 without `_PREVIOUS` (an outage for clients
still on the old value, which is the point), or run step 5 straight after step 3.

### B. Maintenance token

1. Generate a value of at least 32 characters: `openssl rand -hex 32` (64 characters).
2. API: `CLOUD_AGENTS_MAINTENANCE_TOKEN_PREVIOUS=<old>`, `CLOUD_AGENTS_MAINTENANCE_TOKEN=<new>`;
   redeploy the API. The poller still presents the old value, which the API accepts as
   `maintenance:previous`.
3. Restart the `maintenance` poller with the new `CLOUD_AGENTS_MAINTENANCE_TOKEN` (compose passes it
   through; the poller needs no `_PREVIOUS`).
4. Watch the events for `maintenance:previous`; when there are none, remove the previous value from
   the API; redeploy. Verify the old value returns 401 on `/api/maintenance/*`.

### C. Vault master key

1. Generate: `openssl rand -base64 32`. Store it in your secret manager.
2. Set `ENCRYPTION_KEY_PREVIOUS=<old key>` and `ENCRYPTION_KEY=<new key>`; redeploy **every** API
   instance, and `model-auth` (it decrypts organisation model keys per request and takes both variables), before step 3, so none still writes under the old key. The banner prints both key ids.
   From here, new and changed values are written under the new key and every old value still reads.
3. `--reencrypt --dry-run`: the counts show how many values are under the previous key and how many are
   legacy. Then run `--reencrypt`. Repeat until it exits 0 (it is safe to interrupt and to repeat).
4. Verify: `--reencrypt --dry-run` exits 0 (it exits 1 while anything would be rewritten or is stuck)
   and shows every value under the current key id, none under the previous one or `legacy`. Then run
   the **orphan check** as the table owner, because RLS hides these rows from the service role and
   `--reencrypt` cannot count them (the credential tables have no foreign keys to `users`/`tenants`):
   `SELECT count(*) FROM credentials c WHERE NOT EXISTS (SELECT 1 FROM users u WHERE u.id = c.user_id)`
   and the same shape for `github_oauth_refresh` (user) and `tenant_graph_ingest_tokens` / `tenant_ingress_keys` / `tenant_platform_mint_keys` / `tenant_github_apps` / `tenant_model_credentials` (tenant). Any
   non-zero count is a value still under the old key that removing the previous key would strand.
5. Remove `ENCRYPTION_KEY_PREVIOUS`; redeploy.
6. **Backups.** A database backup taken before step 3 holds ciphertext under the old key: it is
   readable only with the old key. Keep the old key (in the secret manager, not in the stack's env)
   for as long as you keep such a backup, or accept that restoring it loses the vault.

If the old key was exposed, the order is the same, then treat every vault credential as exposed and
ask users to rotate the upstream tokens: re-encryption protects the database from now on, not what
was already copied.

### D. Postgres role passwords

`cloudagents_app` (the service role): Postgres has one password per role, so there is no overlap.
Existing connections stay authenticated until the pool recycles them, which is what makes a rolling
restart seamless.

1. `ALTER ROLE cloudagents_app PASSWORD '<new>'` (as the superuser).
2. Update `LYRIC_CONFIG_DB_CONNECTION_URL` / `CLOUD_AGENTS_PG_APP_PASSWORD`; redeploy instance by
   instance. An instance still on the old password keeps its open connections but cannot open new
   ones, so finish the rollout promptly. With one instance, expect the usual restart gap.

`cloudagents_owner`: `ALTER ROLE cloudagents_owner PASSWORD '<new>'`; update
`CLOUD_AGENTS_MIGRATE_DATABASE_URL` and `CLOUD_AGENTS_PG_OWNER_PASSWORD`. Nothing running holds it.
The superuser password: `ALTER ROLE postgres PASSWORD '<new>'` and update `.env` for the next
container creation.

### E. GitHub App private key

1. In the App settings, generate a **second** private key (GitHub allows two).
2. Set `CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY_B64` (or `..._PRIVATE_KEY`) to the new key; redeploy.
3. Check a run still mints its token (`GET /api/sessions/{id}/credential-grants`, source `app_token`).
4. Delete the old key in the App settings. Tokens already minted expire within the hour.

### F. GitHub OAuth client secret

1. In the OAuth App settings, generate a **second** client secret.
2. Set `CLOUD_AGENTS_GITHUB_CLIENT_SECRET` to the new one; redeploy. Sign in to confirm.
3. Delete the old secret.

### G. Graph-ingest bearers

Per tenant: mint a new `ingest`-scope key at the platform, `POST /api/orgs/{id}/graph-ingest-token`
with it (it replaces the stored token atomically), confirm a delivery succeeds
(`docs/capture-ingest-outbox.md`), then revoke the old key at the platform. For the global fallback:
set the new `CLOUDAGENTS_GRAPH_INGEST_TOKEN`, redeploy (the value is read fresh at each attempt,
nothing persisted), revoke the old key.

### H. Import tokens

1. `/imports` page (or `POST /api/imports/tokens`): create a new token; copy it once.
2. Put it in the importer's network secret (`CLOUDAGENTS_IMPORT_TOKEN`).
3. Revoke the old token on the same page once the importer has run with the new one.

A token that is not rotated stops working at its expiry (30 days by default; the page shows it).
`CLOUDAGENTS_IMPORT_TOKEN_TTL_DAYS` sets the lifetime for new tokens (1 to 365; anything else is 30).
Tokens that existed when migration `0013` ran were given 90 days from that moment, so nothing is
immortal and nothing broke on upgrade day.

### I. Hand-off tokens

1. `POST /api/orgs/{id}/handoff-tokens` (owner or admin, or the operator token): mint a new token; copy it once.
2. Give it to the integrator (Rangefinder's network secret).
3. Wait for sessions in flight under the old token to finish (a token reads only the sessions it created), then
   `DELETE /api/orgs/{id}/handoff-tokens/{tokenId}` the old one.

At most 5 tokens are live per organisation, so an overlap needs a free slot. A token not rotated stops working at its
expiry (30 days by default). A token also stops working (401, reason `minter_inactive`) when the person who minted it is no longer an owner or admin of the
organisation, so remove or demote offboarded admins and revoke their tokens to free the slots; a token the operator minted has no such link. See `docs/handoff-token.md`.

## Testing a rotation end to end

`scripts/test-rotation.sh` builds the API and exercises a rotation against a scratch Postgres
database, without Docker:

- operator token: start with token A, switch to B with A as previous, both work, A is recorded as
  `operator:previous`, drop the previous, A is refused;
- maintenance token: the same on `/api/maintenance/*`;
- vault: encrypt under key A, rotate to B with A as previous, values still read, `--reencrypt` rewrites
  them, the previous key is removed and they still read.

CI runs the offline unit suites (`token_rotation_tests`, `reencrypt_plan_tests`, `crypto_tests`) and
the live-Postgres suites (`reencrypt_live_tests`, `claude_import_store_tests`, `handoff_store_tests`,
`handoff_admission_tests`).

## Decisions taken

- Import tokens: default lifetime **30 days** (the ADR-0032 precedent for tenant keys), maximum 365,
  deployment-wide setting, no per-token choice yet (the request body carries only a label, so
  existing clients are unaffected). Existing tokens: backfilled to 90 days from the migration.
- `--reencrypt` runs as the service role, not the owner (RLS binds the owner too).
- Key id: 8 hex characters of a domain-separated SHA-256; `k1:` is the format marker, so a future
  format change can use `k2:`.
- A previous value that is unusable is ignored with a startup warning, never an error that stops the
  service: a typo in a rotation variable must not take the API down.
