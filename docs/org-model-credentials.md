# Organisation model credentials (design)

Status: design, second review (the author's answers to the first review are recorded below). Build plan PRs 1 (storage), 2 (routes and audit), 3 (grant record and run tokens), 4 (caps), 5 (the proxy), 6 (selection and the opt-in flag) and 7 (the frontend) are built, see "Build status" in section 4. The runner image and entrypoint changes of section 2.11.3 (recommendations 1 to 4, and the Gemini trust and auth pins) are built; see "Implemented" under 2.11.3. The proxy is built (PR 5) and the start path that mints its tokens is built (PR 6, migration 0029; see "Build status"), so an opted-in hand-off token now runs end to end, pending the live checks listed under PR 6. It
closes the main residual in `docs/handoff-token.md` ("No vault model credentials") so that a run started with an
`rf_` hand-off token (`docs/rangefinder-handoff.md`) works end to end, **without the agent ever holding the
organisation's key**: the key stays in the database and a new model proxy injects it per request (section 2.11).
Related: `docs/runner-credentials.md`, `docs/runner-isolation.md`, `docs/egress-policy.md`, `docs/credentials.md`,
`docs/secret-rotation.md`, `docs/tenant-github-apps.md`, `docs/kill-switch.md`, `docs/security-events.md`.

## Decisions (recorded from the author's answers)

The author answered the open questions of the first review. The author's numbering skipped the old question 5
(provider rejection), so the answers map onto the old numbering as shown. Each is now a decision, not a question.

| Old question | Decision |
|---|---|
| 1. Operator token for keys | **Only organisation owners and admins may set, replace and revoke organisation model keys.** The operator token is excluded (section 2.3). |
| 2. Cap numbers | **200 runs per hand-off token per day and 500 organisation-keyed runs per organisation per day are accepted** as the starting values (section 2.7). |
| 3. Opt-in immutability | **The opt-in flag is fixed at mint and never toggled.** To change it, mint a new token and revoke the old one (section 2.4). |
| 4. Refuse early | **A send with no stored key for the harness gets an early 409**, before a run is queued (section 2.10). |
| 6. Which harnesses | **The first harnesses are `claude` and `antigravity`.** The author wrote "agy". Assumption, stated plainly: `antigravity` is this repository's harness name (`HARNESS=antigravity`, image `antigravity:base`) and `agy` is the command that image runs, so "agy" is read as the `antigravity` harness. What `agy` actually is in this repository's image matters for the proxy: today it is the Gemini CLI under another name. The author has since asked for the proxy to serve **both** the Gemini CLI (`gemini`) and the genuine Antigravity CLI (`antigravity`) as separate harnesses; the evidence for each and the recommended changes are in section 2.11.3 and open question 1. |
| 7. Model proxy | **A model proxy is to be built before the first release, so the agent never holds the organisation's key.** This reverses the first review's position ("key readable by the agent, proxy deferred"). Section 2.11 designs it; alternative 8 moves from deferred to chosen; the build plan is re-sequenced (section 4). |

Resolved by the design rather than by an answer: the old question 5 (provider rejection). Every model call now passes
the proxy, whose access log records the provider's status for each one, so a rejected or exhausted organisation key is
visible to the operator without parsing the harness's output (section 2.11.9). Showing it on the organisation page
needs a component that records upstream statuses, which stock Caddy cannot do, so that display is a follow-up and is
not in the first release. It is no longer a question.

Still open: the old question 8 (organisation-owned automation) and the question of the Google harnesses: which binary
`agy` is has been investigated, and what remains is a terms confirmation and a timing decision (section 5, question 1).

## 1. The problem, and what exists today

A session started by an `rf_` token is owned by the synthetic user `handoff:<token id>`
(`CloudAgents.Handoff.userIdFor`). That owner is no user: it has no vault, no personal tenant and no membership.
The credential vault is per user, so the run gets no model API key and the agent cannot call its model. The
repository half already works (the organisation's own GitHub App, or the platform App, mints the token); the model
half does not.

How a run's credentials are chosen today, all in `createRunnerContainer` (`src/docker_manager.l`):

1. **Gate.** `Freezes.startRefusal(sessionId, routeScope)` (line 193) runs before any credential is read. `routeScope`
   is the session's real tenant and its owner, so for a hand-off run it is (organisation, `handoff:<id>`).
2. **Mode.** `credScope = personalScope(userId)` (line 313) is the owner's personal scope. `resolveMode`
   (`src/runner_credentials/core.l`) returns `default` for a session with no profile (`legacy` when
   `CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION=1`). A token cannot set a profile, so a hand-off run is always
   `default` or `legacy`.
3. **Which names.** In `default` mode the run asks the vault only for `defaultCredentialNames(harness, ...)`, which is
   `modelCredentialNames(harness)` (an allowlist per harness: for `claude`, `ANTHROPIC_API_KEY`,
   `CLAUDE_CODE_OAUTH_TOKEN`, `CLAUDE_CREDENTIALS_JSON`; for `codex`, `OPENAI_API_KEY`, `CODEX_API_KEY`; and so on)
   plus the vault `GITHUB_TOKEN` when that is the repository credential.
4. **Where they come from.** `decryptedCredentialsByName(userScope(userId), names)` (line 405 onwards, implemented in
   `src/pgstore/credentials.l`) reads the `credentials` table, a user-owned table under forced row-level security
   (`UNIQUE (user_id, name)`, `value_encrypted`). For `handoff:<id>` it returns nothing.
5. **Filter.** `selectCredentials` (`core.l`, line 426) takes the names and values the store returned and keeps what
   `credentialAllowed` permits for the mode, harness and App-token state. It also drops reserved names
   (`isReservedCredentialName`). The result goes into the container environment (`RunnerEnv.withCredentialEnvs`).
6. **Record.** After the second `startRefusal` (line 592) and before the container exists, `recordRunGrant`
   (`src/runner_credentials/broker.l`) writes one `run_credential_grants` row (migration `0010`, append-only,
   INSERT and SELECT only): `mode`, sorted `credential_names` (names only), `repo_source`, the App fields and a
   `grant_digest` over `canonicalGrantJson`. If the row cannot be written the run is not started. The same facts go
   to `security_events` as `runner_credentials`.

Other facts this design relies on:

- A hand-off token's session owner is the only identity that can send to its sessions, so a revoked or expired token
  cannot start a new run in a session it created (`docs/handoff-token.md`, "Failed use"). A run already in flight keeps
  its container.
- `request_secret` reads the user's vault only, so it cannot reach anything stored at organisation level.
- cloud-agents does not meter model usage today (a search of `src/` finds no token or cost accounting). Any spend
  control it offers is therefore a count of runs, not of tokens or money; the provider-side limit on the key is the
  real spend ceiling (section 2.7).

## 2. Design

### 2.1 In one paragraph

An organisation owner or admin stores model API keys for the organisation. A hand-off token is minted with an
explicit, immutable flag saying its runs may use them. A run of a flagged token does **not** receive the key. It
receives a short-lived **per-run proxy token** and a base URL that points its harness at a **model proxy**; the proxy
checks the token on every request, decrypts the organisation's key only for that request, injects it into the upstream
call and forwards the response. The names a run may use are chosen through the same `selectCredentials` filter as any
credential and recorded in `run_credential_grants` (names only). Run counts per token and per organisation, a
per-run request count, a freeze, a revoke of the token, the end or cancel of the run, and deleting the stored key all
stop use, immediately and without a container restart. Nothing is ambient: no key is usable unless a person stored it
for the organisation and a person minted the token with the flag.

### 2.2 Storage

New table `tenant_model_credentials`, migration `0025`, built with the existing `tenantTable` helper
(`src/pg/schema.l`) so it has forced row-level security on `tenant_id`, like `tenant_github_apps` and
`tenant_graph_ingest_tokens`:

| Column | Notes |
|---|---|
| `tenant_id` | from `tenantTable` |
| `name text NOT NULL` | an environment variable name; see the allowlist below |
| `value_encrypted text NOT NULL` | `CloudAgents.Crypto.encrypt`, so the blob is `k1:<key id>:<body>` exactly as the vault's |
| `created_by`, `updated_by text NOT NULL` | the actor labels of the first and the latest write (a user id, never `operator`; see 2.3) |
| `created_at`, `updated_at timestamptz NOT NULL DEFAULT now()` | |
| `PRIMARY KEY (tenant_id, name)` | one value per name per organisation; a write replaces it atomically (rotation) |

The service role has the usual `appDml` grant (SELECT, INSERT, UPDATE, DELETE). A revoke deletes the row; the
history is the security events, not the table.

Decisions:

- **Own table, not a scope column on `credentials`.** `credentials` is `userTable` (forced RLS on `user_id`,
  `UNIQUE (user_id, name)`). Giving it a nullable tenant owner would weaken that policy for every vault read, and the
  two stores have different readers (the vault is read by the owner's runs and `request_secret`; this one by the
  model proxy only). A separate table keeps each policy simple and keeps `request_secret` from ever seeing these rows.
- **Name allowlist at write time, narrowed to the first harnesses.** A stored name must be on
  `CloudAgents.OrgModelCredentials.storableNames`, which in the first build is exactly **`ANTHROPIC_API_KEY`**
  (harness `claude`) and **`GEMINI_API_KEY`** (harnesses `gemini` and `antigravity`, which share it). Both are already in `modelCredentialNames`
  for their harness (`src/runner_credentials/core.l`). One canonical name per provider keeps the proxy's choice
  unambiguous; the harness's other accepted names (`GOOGLE_API_KEY`, `ANTIGRAVITY_API_KEY`) are aliases the
  entrypoint copies into `GEMINI_API_KEY` (`docker/entrypoint-antigravity.sh`) and are not storable (the genuine
  Antigravity CLI accepts only `GEMINI_API_KEY`, 2.11.3, so the aliases go when its image lands). The earlier
  draft allowed eight names across all harnesses; a name for a harness with no proxy route would be storable but
  unusable, so the list grows with the proxy's routes, one provider at a time, in that one function. A name must
  also not be `isReservedCredentialName` or `isGitHubCredentialName`. **Subscription logins are refused**
  (`CLAUDE_CODE_OAUTH_TOKEN`, `CLAUDE_CREDENTIALS_JSON`): they are one person's login, a refresh token the CLI
  rewrites (`docs/runner-credentials.md` "The model-provider login"), and a proxy that forwards a bearer login to
  Anthropic would turn one person's subscription into shared automation.
- **Size.** Value 1 to 4096 characters, trimmed; at most 8 names per organisation (a ceiling for later providers).
- **Reencrypt.** Add a `Target(name = "tenant_model_credentials", table = "tenant_model_credentials", kind = "tenant",
  ownerCol = "tenant_id", keyCol = "name", valueCol = "value_encrypted")` to `CloudAgents.PgStore.Reencrypt.targets`.
  `keyCol` is `name` because, unlike the one-row-per-tenant targets, a tenant has several rows and the pass pages by
  key. The existing schema-enumeration test (`tests/reencrypt_live_tests.l`, which lists every `*encrypted*` column)
  fails until the target is added, which is the rule in `docs/secret-rotation.md`.
- **Never read back, and read by one place only.** No route returns a value, a prefix, a suffix or a hash. The
  listing returns name, `updatedAt` and `updatedBy`. After this design the API process never decrypts these rows:
  `PUT` encrypts, the start path reads names only, and the one reader of `value_encrypted` (apart from `--reencrypt`)
  is the model proxy's authorisation service (2.11.5). A test pins that no API handler calls the decrypt function on
  this table.

### 2.3 Who may set, rotate and revoke

**Decision (author): only an active owner or admin of the organisation; the operator token is excluded.** Through a
new `requireModelCredentialManager(callerId, tenantId)` in `src/pgstore/orgs.l`, a copy of
`requireGithubAppManager` (non-member: not found; plain member: forbidden). The operator already controls the
deployment, but an organisation's model key is the organisation's to hold, and an actor label of `operator` would make
the audit trail say nothing about whose key it is. (Hand-off token minting is different and stays open to the operator.
An organisation with no owner or admin yet cannot store a key until one exists; that is acceptable because creating
an organisation makes its creator the owner.) A personal tenant is not an organisation: the routes answer not found
there, so a user's own key stays in their vault.

Routes, in `src/handlers/orgs.l` beside the GitHub App routes and registered in `src/main.l`:

| Route | Effect |
|---|---|
| `GET /api/orgs/{id}/model-credentials` | list (name, `updatedAt`, `updatedBy`); owner or admin |
| `PUT /api/orgs/{id}/model-credentials/{name}` | set or replace one value (`{"value": "..."}`), one atomic upsert; this is rotation |
| `DELETE /api/orgs/{id}/model-credentials/{name}` | revoke one name (delete the row) |

The request body is never echoed or logged. Set and revoke are **not** blocked by a freeze: a revoke is itself a
brake, and storing a value delivers nothing (use is gated per request, 2.11.5).

### 2.4 How a run selects them (explicit opt-in, never ambient)

Two things must both be true, and both are explicit human acts:

1. **The organisation stored a key** for the name the run's harness uses.
2. **The token was minted with `useOrgModelCredentials: true`.** **Decision (author): fixed at mint, never toggled.**
   This is a new column on `handoff_tokens`, `org_model_credentials boolean NOT NULL DEFAULT false`, set only at mint
   time by the owner or admin (or the operator, who mints tokens today) and **immutable**: the mint response and the
   listing show it, and no route changes it. To change it, mint a new token and revoke the old one. Existing tokens
   and every token minted without the field keep today's behaviour (no model credential). The service role's
   `UPDATE` on `handoff_tokens` (today `SELECT, INSERT, UPDATE`, migration `0021`) is narrowed by the same migration
   to the two columns the code updates (`last_used_at`, `revoked_at`), so a bug or injected statement cannot flip the
   flag. The build PR extends the startup self-check to enforce it, as it does for the append-only tables, and
   confirms those are the only updated columns.

At run time, in `createRunnerContainer`, **after** the first `startRefusal` and in place of the personal-vault read:

- A pure function `CloudAgents.OrgModelCredentials.optIn(ownerUserId, tokenRow)` decides eligibility: the owner is
  `isHandoffUserId`, the token row exists in the same tenant, `org_model_credentials` is true, and the token is not
  revoked or expired (database clock). Anything else is not eligible and the run proceeds exactly as today. This is
  the single place a later org-owned automation identity adds its own opt-in; it is why the storage is per
  organisation and not per token.
- An eligible run reads the **names** the organisation has stored (`TenantModelCredentials.listNames(routeScope)`,
  no decryption) and passes them through **`selectCredentials`** with a new `source` value **`"org_proxy"`**.
  `credentialAllowed` gets a first rule: when `source == "org_proxy"`, allow only a name on `storableNames` that is in
  `modelCredentialNames(harness)`, **in every mode** (so `legacy` mode cannot widen it), and never a GitHub name. In
  this source `selectCredentials` returns **names only**: no value is read, so nothing the filter keeps is put in the
  container's environment. The kept names are the run's **scope**: the key names the proxy may use for this run. An
  empty scope refuses the run (2.10).
- The container's environment gets, instead of any key, the run's proxy token and base URL (2.11.3, 2.11.4). The
  repository credential is unchanged: it still comes from the App token via `resolveRepoCredentialWith`, and an
  eligible run's vault read is skipped (a hand-off owner has no vault anyway).
- `request_secret` and renewal cannot deliver these names, because they read the base grant's granted names and the
  user's vault, and the organisation store is reachable from neither.

**What a profile may grant: nothing, in this build.** A profile lives in the owner's personal tenant
(`Library.getProfile(profileId, credScope)`), its `selected` grants name that user's vault credentials, and a token
cannot set one. An organisation credential is therefore not grantable by name from a profile, so a profile cannot widen
or narrow it. If org-owned automation later needs profiles, the right shape is an organisation-owned profile with its
own `org_model_credentials` flag, designed with that feature, not a hole punched in personal profiles now.

### 2.5 The grant row

Migration `0026` adds `model_source text NOT NULL DEFAULT '' CHECK (model_source IN ('', 'org_proxy'))` to
`run_credential_grants` (privileges unchanged: INSERT and SELECT only; the column list asserted in
`tests/credential_grants_tests.l` is updated). `GrantRecord` gets `modelSource`. For an `org_proxy` row,
`credential_names` lists the **scope**, the organisation key names the run's proxy token may use (for example
`ANTHROPIC_API_KEY`), and the documentation of the row says plainly that for this source the names were **not
delivered to the container**: the container received only the proxy token, and that token's value is in no row. The
digest stays comparable: `canonicalGrantJson` appends `,"modelSource":...` **only when it is non-empty**, so every
existing row's digest recomputes byte for byte. `mode` stays `default`. The hand-off summary's `credentialGrants` and
`GET /api/sessions/{id}/credential-grants` show `modelSource`; neither ever shows a value. The security event
`runner_credentials` target gains `;model:org_proxy`. The row is written by the same `recordRunGrant`, after the
freeze gate and before the container exists, so the existing rule holds: no grant row, no run. `isBaseGrantSource`
is unchanged (the new field is on a base row, not a new source).

### 2.6 Freeze and kill switch

- **Start is gated by the existing choke point.** The names are read, the proxy token minted and its row inserted
  only after the first `Freezes.startRefusal` (which asks `Freezes.gate(tenant, user)` and fails closed); the second
  and third `startRefusal` calls still wrap the grant record and the container create. A test pins that no name read
  or token insert is reachable before the gate (the same style as the existing "a frozen scope decrypts nothing"
  tests).
- **Admission.** `POST /api/sessions/{id}/messages` already asks `Freezes.gate` for the token's synthetic owner and
  its minter. An organisation freeze stops everything; a global freeze too.
- **Use is gated on every request, not only at start.** This is the change from the first draft. The proxy asks the
  gate (and the run's state) on each model call (2.11.5), so a freeze stops a running agent's next model request, not
  just the next run. The freeze sweep also revokes the run tokens of the frozen scope in the same pass that clears
  callback tokens (`invalidateTokensInScope`), so a freeze needs no cooperation from the container.
- **Revoke is an immediate brake, and no longer needs a provider-side revoke to be effective against the agent.**
  Deleting the stored name makes the proxy's next request for it fail; revoking the hand-off token revokes its live
  run tokens (this is new: today a revoked token does not stop a run already in flight, `docs/handoff-token.md`).
  Because the agent never held the key, there is nothing for it to have copied, so an operator treating a suspected
  *key* leak still rotates the key at the provider, but a suspected *run* compromise ends at once by cancelling the run
  or revoking the token. The proxy token is useless outside the proxy (2.11.12).

### 2.7 Spend and abuse limits

cloud-agents cannot meter tokens, so the caps count **runs** (and, new with the proxy, **requests per run**). Run
counts come from `run_credential_grants` (append-only, so a count cannot be shrunk by deleting sessions, and it needs
no new counter table):

| Cap | Default | Setting | Counted from | On reaching it |
|---|---|---|---|---|
| Runs per hand-off token per 24 hours | **200** (accepted) | `CLOUDAGENTS_HANDOFF_MAX_RUNS_PER_TOKEN_PER_DAY` (1 to 5000, else 200) | base grant rows with `user_id = handoff:<id>` and `model_source = 'org_proxy'`, `occurred_at` in the last 24 hours | `POST .../messages` answers 429 and records `auth_failure`, mechanism `handoff_token`, reason `throttled`; the run path refuses with the same message if a send raced past; **the proxy refuses the run's first request too** (2.11.8) |
| Org-keyed runs per organisation per 24 hours | **500** (accepted) | `CLOUDAGENTS_ORG_MODEL_MAX_RUNS_PER_ORG_PER_DAY` (1 to 20000, else 500) | base grant rows with `tenant_id` and `model_source = 'org_proxy'` | the same, with reason `throttled` and a message naming the organisation cap |
| Model requests per run | 1000 (starting value) | `CLOUDAGENTS_MODEL_PROXY_MAX_REQUESTS_PER_RUN` (1 to 100000, else 1000) | `run_model_tokens.request_count`, incremented atomically per request | the proxy answers 429 with `x-should-retry: false` for the rest of the run |

The per-run request cap is new and exists only because the proxy can count. 1000 is a runaway-loop brake derived from
the 30-minute run wall clock (`runWallClockCapMs`, `src/docker_manager.l`): an agent issuing a model request every
couple of seconds for the whole run is already extreme. It is a starting value to tune from real runs.

The run caps are **soft** at start like the existing session cap: the count and the run are separate statements, so a
burst can overshoot by the number in flight. The proxy's first-request recheck (2.11.8) closes most of that gap, and the
freeze switch and revocation stay the hard brakes. They sit beside the existing cap of 100 sessions created per token
per day, which does not limit messages. Base rows only: the count excludes `request_secret`, `app_token_renewal` and
`handoff_push` rows (`isBaseGrantSource`). One index, `run_credential_grants (tenant_id, user_id, occurred_at)`, makes
the count cheap (migration `0028`).

Further controls: the proxy forwards only the harness's own provider paths with the organisation's own key (2.11.6);
the run keeps default-deny egress (`restricted` unless a profile says `full`, and a token cannot set a profile); and
the UI tells the person storing a key to create a **dedicated key with a provider-side spend limit** for
cloud-agents, because that is still the only real money cap. The caps above are a runaway-loop brake, not a budget.
The proxy is also the natural place for token and cost accounting later (it sees every response); that is out of
scope here and noted so nobody builds a second metering path.

### 2.8 Audit (`security_events`)

Extend `CloudAgents.Audit.Action`, its `actionName` and `allActions` (the closed set; `docs/security-events.md`):

| Action | When | Target |
|---|---|---|
| `org_model_credential_set` | a value stored or replaced | `org:<id> name:<NAME>` (never a value, prefix or hash) |
| `org_model_credential_revoke` | a name deleted | `org:<id> name:<NAME>` |
| `model_proxy_first_use` | the first accepted request of a run token (one row per run) | `session:<id> run:<n> provider:<anthropic or google> org:<id> name:<NAME>` |
| `model_proxy_refused` | the proxy refused a request (failure rows only; capped like other failure rows: 600 a minute, 60 a minute per source) | `session:<id> run:<n> provider:<p> reason:<reason>` (`session` and `run` only when the token resolved) |

Refusals of the routes (a plain member, a bad name, an over-size value) are recorded as failures of the set and revoke
actions, like the hand-off token routes. `model_proxy_refused` reuses `Reason` values `invalid`, `not_allowed`,
`throttled` and `frozen`, and adds `expired`, `revoked`, `no_model_credential` and `model_credential_unreadable`; a
new `Mechanism` `model_proxy_token` carries the failures that have no authenticated actor. **Allowed requests are not
audited one by one** (volume): they are counted on the run token and written to the proxy's own structured access
log (2.11.9), and the one `model_proxy_first_use` row per run is the audit proof that the organisation's key was
actually used by that run. Delivery to a run is audited by `runner_credentials` (scope names, source, digest) with
`;model:org_proxy` added. Run refusals at start for a missing key are recorded as `runner_credentials` failures
with reason `no_model_credential`. Tests assert that no stored event, log line or response contains a key, a proxy
token or the first 12 characters of either, as the hand-off token tests do.

### 2.9 Secret-rotation inventory entries

Add to the table in `docs/secret-rotation.md` (when the feature is built, not now):

| Secret | Owner | Where it lives | TTL | Rotation (running stack) | Blast radius if leaked | Automated / manual |
|---|---|---|---|---|---|---|
| Organisation model credentials (`tenant_model_credentials`) | org owner / admin | database, encrypted under `ENCRYPTION_KEY`; set with `PUT /api/orgs/{id}/model-credentials/{name}`; decrypted only inside the model proxy's authorisation service, per request | until the owner rotates it | `PUT` the new value (replaces the old atomically; the next proxied request, including one from a run already in flight, uses it), then revoke the old key at the provider, runbook J | the provider account's quota for that key; the key never reaches a runner, so a leak needs a database plus `ENCRYPTION_KEY` compromise, or a compromise of the authorisation service | at-rest key covered by `--reencrypt`; the key itself is rotated by the owner: manual |
| Per-run model proxy token (`run_model_tokens`) | the API (minted per run) | the container's environment; only its SHA-256 in the database | the run, at most 35 minutes | none: it dies with the run (2.11.4) | one run's use of the organisation's key, capped per run, and only through the proxy | automated |
| Model proxy front secret (`CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET`) | operator | `.env` / Coolify variable, read by the two proxy services | until the operator rotates it | change the value and recreate `model-proxy` and `model-auth` together; requests fail for the few seconds between, and the harness retries | whoever can reach `model-auth` could ask it for a key (it is on no agent network); at least 32 characters | manual |

Runbook J: (1) create a new key at the provider with its own spend limit; (2) `PUT` it; (3) delete the old key at the
provider (there is no run-in-flight window to wait for, because no run holds the old value); (4) check that
`model_proxy_first_use` rows continue and the proxy's access log shows 2xx upstream statuses for the organisation.

### 2.10 Failure modes

| State | Behaviour |
|---|---|
| Token opted in, **no stored name** for the harness | **Decision (author): early 409.** The send is refused at admission with **409** `no_model_credential` (a cheap existence check on names, no decryption), so the integrator learns before a run is queued. If it races past (the key was deleted in between), the run is refused at start with the same message and a `runner_credentials` failure. It never runs with no key and never falls back to anything else. |
| Token opted in, the **model proxy is not configured** (`CLOUD_AGENTS_MODEL_PROXY_*_URL` empty for the harness's provider) | 409 `model_proxy_not_configured` at admission, and the same refusal at start. Never a direct key. |
| Token opted in, harness has **no proxy route** (anything but `claude`, `gemini` and `antigravity` in the first build) | 409 `no_model_credential` (nothing storable for it). |
| Key **revoked** (deleted) while a run is in flight | The run's next model request fails (the proxy answers 503 `no_model_credential`); the agent sees a provider-style error. The next send is refused at admission. |
| Key **rotated** | The very next proxied request, in a run already in flight or a new one, uses the new value. No overlap window to manage. |
| Stored value **unreadable** (`ENCRYPTION_KEY` rotated without the previous key, tampered blob) | The proxy answers 503 `model_credential_unreadable`, records `model_proxy_refused`, and the organisation page shows it. The API cannot detect this at send time because it never decrypts; `PUT` proves the value round-trips when it is written, so this arises only from key-management mistakes that `--reencrypt` and `docs/secret-rotation.md` already cover. It never becomes a run that silently has another key. |
| Provider **rejects** the key (revoked or over its own limit; 401, 403 or a quota 429) | The response passes through unchanged and the agent's own output shows the provider's error. The proxy's access log records the upstream status of every request, so the operator can see a run of 401s or 429s for an organisation (2.11.9). Surfacing "your key was rejected" on the organisation page is a follow-up (it needs something that records upstream statuses; stock Caddy cannot write to the database). |
| Token not opted in | Today's behaviour exactly: no model credential, and the run fails inside the harness. A mint response and the docs say so. |
| Token revoked or expired, or minter no longer owner or admin | Admission refuses (401), so no run starts; the eligibility check repeats at run start for a queued send; **and the proxy applies the same resolution on every request**, so a revoked token also stops a run already in flight at its next model call. |
| Caps unreadable or the count query fails | Fail closed: refuse the run (and the proxy request), as the freeze gate does. |
| Key stored for another harness only | Treated as "no stored name for the harness": 409. |
| Proxy, authorisation service or database **down** | The proxy fails closed: no authorisation, no upstream call (2.11.10). Runs fail inside the harness with a connection or 5xx error; nothing falls back to a direct key, because no run has one. |

### 2.11 The model proxy

**Decision (author): built before the first release, so the agent never holds the organisation's key.** This section
designs it against what the repository ships today. Claims about this repository were checked against the code and
deploy files; claims about third-party CLIs are labelled **verified** (read from the published package or
documentation, not run in a runner) or **unverified**.

#### 2.11.1 Shape: one logical service, two containers

```
runner ──http, agent network──▶ model-proxy (Caddy, :8081 anthropic, :8082 google)
                                   │  per request: GET /authorize (headers only, no body)
                                   ▼
                              model-auth (this API image, `--model-auth`, :8090)
                                   │  Postgres: run token, session, freeze gate, caps, key row; decrypt here only
                                   ▼  200 + the key in a response header, or a refusal
model-proxy injects the key, forwards to the pinned upstream over TLS, streams the response back
```

- **`model-proxy`** is a stock `caddy:2` with a checked-in Caddyfile (`deploy/model-proxy/Caddyfile`), the same
  pattern as the callback gateway (`deploy/egress/callback-gateway.Caddyfile`): no custom build, hardened HTTP
  parsing and streaming from a mature server, and nothing in it that holds a secret at rest. It does the HTTP work:
  the path and method allowlist, the request size limit, the pinned upstream host, stripping the runner's credential
  header, injecting the real one, streaming. It uses Caddy's `forward_auth` directive, which makes a body-less `GET`
  to the authorisation service with the original method and URI in `X-Forwarded-Method` and `X-Forwarded-Uri`, and,
  on a 2xx answer, copies the named response headers onto the original request (Caddy documentation, **verified**;
  the exact Caddyfile is proven by `scripts/check-model-proxy.sh`, PR 5, not guessed here).
- **`model-auth`** is the **same image as the API** run in a new mode, `dotnet /app/CloudAgents.dll --model-auth`,
  beside `--migrate` and `--reencrypt` (`src/main.l` `main`), so there is no second build and it reuses the audited
  token, freeze-gate, cap, decrypt and audit code. It serves two routes, `GET /authorize` and `GET /healthz`, and
  nothing else. It is the **only place the organisation's key is decrypted**, and only for the request being
  answered; it keeps no cache of keys.
- **Why two parts and not one.** A single custom service would parse hostile, runner-controlled HTTP while holding
  `ENCRYPTION_KEY` and a database connection, on a web server that has had request-handling gaps of its own (`AGENTS.md` records two `Lyric.Web` request-dispatch
  gaps fixed upstream). Splitting puts the part that faces the agent
  (Caddy) on the agent networks with no database and no `ENCRYPTION_KEY`, and the part that holds them
  (`model-auth`) on no agent network, answering one small fixed request. It also means streaming, which the Lyric web
  server is not known to proxy (**unverified**), is not our code.
- **Where the key is injected.** `model-auth` returns the key in a response header (`X-Model-Upstream-Key`, with
  `Cache-Control: no-store`) over the internal `model_control` network; Caddy renames it onto the outgoing request
  (`copy_headers X-Model-Upstream-Key>x-api-key`, or `>x-goog-api-key`), replacing any header the runner sent. The key
  exists in `model-auth`'s memory while answering, in Caddy's memory while forwarding, and on the TLS connection to the
  provider. It is never written to disk and never logged (2.11.9).

#### 2.11.2 Where it runs and how a runner reaches it

Both compose files (`deploy/docker-compose.yml`, `deploy/docker-compose.coolify.yml`) gain two services and one
network. No new runner network is added, and `DOCKER_PROXY_ALLOWED_NETWORKS` does not change.

| Service | Networks | Why |
|---|---|---|
| `model-proxy` (Caddy) | `agent_egress`, `runner_full`, `model_control`, `egress_out` | `agent_egress` and `runner_full` are the two runner networks already allowed through `DOCKER_PROXY_ALLOWED_NETWORKS` (`none`, the restricted network, the full network, the optional callback network), so a runner reaches it with no Docker proxy or policy change. `egress_out` is its way to the provider, as the squid proxy's is. `model_control` reaches `model-auth`. |
| `model-auth` (the API image, `--model-auth`) | `default`, `model_control` | `default` is where Postgres is. It is on **no** agent network and publishes no port. |
| `model_control` (new network, `internal: true`) | `model-proxy`, `model-auth` | the only path to `/authorize`. |

Why reuse the two runner networks rather than add a third: a new runner network would have to be added to
`DOCKER_PROXY_ALLOWED_NETWORKS`, to the API's network resolution (`CloudAgents.NetworkPolicy.networkModeForPolicy`),
to the Docker proxy's tests and to `scripts/check-compose-paths.sh`, to protect nothing the existing two do not.
A hand-off run is on `agent_egress` by default (`restricted`; a token cannot set a profile). It is on `runner_full`
only if the operator sets `CLOUD_AGENTS_DEFAULT_NETWORK_POLICY=full`, which is why the proxy is on both. With policy
`none` (no network) the run cannot reach it, and a hand-off run under `none` fails inside the harness, exactly as its
callbacks already would.

The rules already in the repository still hold, and the compose check enforces them:

- **"The callback gateway is the only agent-network route to the API."** Neither new service forwards to the API.
  `model-auth` is not on an agent network. `scripts/check-compose-paths.sh` is extended: `agent_egress` members are
  exactly `callback-gateway`, `egress-proxy` and `model-proxy`; `runner_full` members are exactly `callback-gateway` and
  `model-proxy`; `model_control` members are exactly `model-proxy` and `model-auth`; `model-auth` is on neither runner
  network. (The script today asserts `["callback-gateway", "egress-proxy"]` and `["callback-gateway"]`.)
- **The squid allowlist does not change.** `model-proxy` does not use squid (its upstream is pinned in its config, so
  there is nothing to allowlist), and the allowlist's Anthropic and Google entries stay because vault-key runs still
  use them. An org-proxied run can still reach `api.anthropic.com` directly through squid, but it holds no key that
  works there: its only credential is the proxy token.
- **The runner's `NO_PROXY` gains the proxy host.** Today `CloudAgents.NetworkPolicy.noProxyList` carries the
  callback API host and the egress proxy host. It gains the model proxy's host (the same name for both ports), so the
  harness talks to `model-proxy` directly and not through squid, which would refuse a private destination.
- **Non-root, read-only, no capabilities.** Both services get `cap_drop: [ALL]`, `no-new-privileges`, a memory limit
  and `restart: unless-stopped`; `model-auth` runs as uid 10001 like the API; `model-proxy` runs Caddy as its image
  user with a read-only Caddyfile mount. `model-auth` has a healthcheck on `/healthz` (database reachable, key
  configured); `model-proxy` depends on it being healthy.

API environment (compose forwards each; the URL pair is empty unless the front secret is set, using the
`${VAR:+value}` form the compose files already use for the callback network, so a deployment that does not enable the
feature behaves as today):

| Variable | Meaning |
|---|---|
| `CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET` | shared by `model-proxy` and `model-auth` and, on `/authorize`, required in `X-Front-Secret` (constant-time compare, at least 32 characters). Unset: `model-auth` answers every `/authorize` with 403 and `/healthz` stays healthy. |
| `CLOUD_AGENTS_MODEL_PROXY_ANTHROPIC_URL` | `http://model-proxy:8081` when the secret is set, else empty. The base URL a `claude` run is given. |
| `CLOUD_AGENTS_MODEL_PROXY_GOOGLE_URL` | `http://model-proxy:8082` when the secret is set, else empty. The base URL an `antigravity` run is given. |
| `MODEL_PROXY_ANTHROPIC_UPSTREAM`, `MODEL_PROXY_GOOGLE_UPSTREAM` | read by Caddy; default `https://api.anthropic.com` and `https://generativelanguage.googleapis.com`. They exist so the live check can point at a stub; an operator never sets them in production. |
| `MODEL_PROXY_MAX_REQUEST_BYTES` | request body cap, default 33554432 (2.11.7) |

Two ports, not path prefixes. Each provider gets its own listener (`:8081` Anthropic, `:8082` Google) so the base
URL a harness is given is a bare origin. Whether each CLI preserves a path prefix on its base URL is unverified, and
a bare origin is what the Claude Code gateway documentation shows.

Documents amended by the implementing PRs: `docs/egress-policy.md` (the agent network's members), `docs/runner-isolation.md`
(topology), `docs/kill-switch.md` (run tokens revoked by a freeze), `deploy/RUNBOOK.md` (Topology, a new "Model proxy
rollback" beside "Egress proxy rollback", the verification checklist), `deploy/COOLIFY.md` (a "Model proxy" section
beside "Docker socket and the Docker proxy": the two variables to set, and that the Coolify compose file needs no
socket or extra bind for either service), `docs/security-events.md`, `docs/secret-rotation.md`, `docs/runner-credentials.md`
(D3, a new source), `docs/handoff-token.md` (the residual; a revoked token now also stops in-flight model use).

#### 2.11.3 How each harness is pointed at it

The API sets the variables when it creates the container (the way it already sets `CLOUD_AGENTS_API_URL` and
`CLOUD_AGENTS_CALLBACK_TOKEN`), through a `RunnerEnv` helper that **replaces** a variable of the same name rather
than appending, and adds them after credential selection so nothing a vault or a cloned repository supplies earlier
wins. No entrypoint change is needed for the base case: neither the Claude entrypoint (`docker/entrypoint.sh`, which
does not gate on a key) nor the antigravity one needs a different flow, only the variables below.

**`claude`.**

| Variable | Value |
|---|---|
| `ANTHROPIC_BASE_URL` | `CLOUD_AGENTS_MODEL_PROXY_ANTHROPIC_URL` |
| `ANTHROPIC_AUTH_TOKEN` | the run's proxy token, sent by the CLI as `Authorization: Bearer <token>` |
| `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` | `1`, so the CLI does not try its direct-to-Anthropic side traffic |
| `ANTHROPIC_API_KEY` | **not set** |

Verified from Anthropic's published Claude Code gateway documentation (the "connect to an LLM gateway" and "gateway
compatibility" pages): `ANTHROPIC_BASE_URL` points the CLI at a gateway; `ANTHROPIC_AUTH_TOKEN` is the bearer-token
credential (`ANTHROPIC_API_KEY` would be sent as `x-api-key`); while a gateway credential is active it is used in
place of a saved subscription login; the CLI calls `POST /v1/messages` (as `/v1/messages?beta=true`), optionally
`POST /v1/messages/count_tokens`, `GET /v1/models?limit=1000` (model discovery, 3 second timeout, a redirect counts as
failure), and `HEAD /api/hello` (a connection warm-up the gateway may reject); streamed responses must keep
`content-type: text/event-stream`; `retry-after` should be integer seconds and `x-should-retry` is read; the
`anthropic-version` and `anthropic-beta` request headers must be forwarded. `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`
is documented to turn off the CLI's non-gateway traffic; the documentation also says the fast-mode availability check
and the WebFetch domain check still call `api.anthropic.com` directly, and under `restricted` egress they reach it
through squid (on the allowlist) without a key, which is harmless.

**Unverified for `claude`:** that an `http://` base URL (the internal hop has no TLS, as the callback gateway's
does not) is accepted by the CLI (the documentation's examples are `https://`); that a cloned repository's own
`.claude/settings.json` `env` block cannot override these variables (a repository that does redirects only the
run's proxy token, which is worthless outside the proxy, and egress still allowlists hosts, 2.11.12); and the
behaviour of the exact CLI version the image resolves, because the images install the newest release at least 7
days old (`HARNESS_CLI_MIN_AGE_DAYS`). PR 5's live check runs the real image against a stub upstream and fails the
build if the CLI does not send `POST /v1/messages` with the bearer token to `ANTHROPIC_BASE_URL`.

Delegation workers (`docker/delegate-task.sh`) run under `env -i` and pass only named variables. The `claude` branch
of `prepare_harness` gains `pass_env ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC`
so a delegated Claude worker uses the same proxy token (one run, one token; the proxy counts both against the run).
The proxy variables `HTTP(S)_PROXY` and `NO_PROXY` are already passed. Workers on other harnesses get no key, because
the organisation stored none for them.

**The Google route serves two separate harnesses.** The author wants the model proxy to serve **both** the Gemini CLI
and the genuine Google Antigravity CLI, as different harnesses: `gemini` (image `gemini:base`, the npm package
`@google/gemini-cli`, command `gemini`) and `antigravity` (the Antigravity CLI, command `agy`). Today the
`antigravity:base` image (`docker/Dockerfile.antigravity`) is **not** the genuine product: it installs
`@google/gemini-cli` and runs `ln -sf "$(command -v gemini)" /usr/local/bin/agy`, so `HARNESS=antigravity` runs the Gemini
CLI under another name. Both harnesses reach the Google route (`CLOUD_AGENTS_MODEL_PROXY_GOOGLE_URL`, 2.11.6) with the
same stored name `GEMINI_API_KEY` and the same per-run token; they differ in how they are installed, configured and
started, which is what the rest of this subsection records.

*Evidence levels used below.* **source** = read in the vendor's own documentation, installer script or published
package, not executed. **run** = observed by running the real artefact in a throwaway directory with a throwaway
`HOME`, a dummy token (no real credential) and a local stub standing in for the upstream, on 2026-12-11; the findings marked
**run** can be re-checked with `AGY_BIN=... GEMINI_BIN=... scripts/repro-model-runner-evidence.sh` (offline, against
`scripts/fake-gemini-api.py`; it prints each finding as ok or FAIL). **inferred** =
reasoning from the above, not observed. **not verified** = said plainly.

##### Genuine Antigravity CLI (`agy`), investigated against 1.5.29

The table records that investigation. The pin has since moved to **1.6.2**, and the vendor no longer publishes the musl
builds it mentions (their manifests answer 404). Rechecked on 1.6.2 against a local stub: the entrypoint flags, the JSON
output, resume by conversation id, `GEMINI_API_KEY` only, the single `:streamGenerateContent` request and what a cloned
repository can run. Not rechecked against Google's real API.

| # | Question | Finding | Level |
|---|---|---|---|
| 1 | Name and relation to the Gemini CLI | Product "Antigravity CLI", command `agy`. A separate Google product from the Gemini CLI (`@google/gemini-cli`, Apache-2.0, npm); Google's docs have a "Migrate from Gemini CLI" page and the Gemini CLI README says users were moved to it. The binary reports its own usage name `antigravity` and version `1.5.29`. | source, run |
| 2 | Install | **Not an npm package.** The official route is `curl -fsSL https://antigravity.google/cli/install.sh \| bash`. The script was read in full and not executed. It reads a per-platform manifest from `https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/<platform>.json` (platforms `linux_amd64`, `linux_arm64`, the two `_musl` variants, darwin, android), which gives `version`, a `url` under `https://storage.googleapis.com/antigravity-public/antigravity-cli/...` and a `sha512`. The script checks the SHA-512, copies the binary to `~/.local/bin/agy` (or `--dir`) and then runs `agy install`, which edits shell profiles unless `--skip-path --skip-aliases` is given. The npm name `antigravity-cli` is a third-party placeholder (version 0.0.1, not Google's): never install it. | source (script, manifest), run (the manifest and tarball were fetched by hand and the SHA-512 matched) |
| 3 | The artefact | A 117 MB `.tar.gz` holding one 339 MB ELF x86-64 executable named `antigravity` (a Go program, from the `gl-go` in its user agent), dynamically linked only against glibc (`libc`, `libm`, `libresolv`, `libdl`, `libpthread`, `librt`). No Node.js is needed. `agy` is the name the installer gives it. Linux x64 and arm64, glibc and musl are published. The documented glibc floor (>= 2.28) is stated for the desktop app; none is stated for the CLI. It ran on this host (Debian-family glibc). | run, source |
| 4 | Licence | **No open-source licence found.** It is a closed binary distributed under Google's Antigravity terms. The terms text could not be retrieved in a readable form, so what they say about redistribution, baking the binary into a container image or running it in an automated service is **not verified**. The image would download it at build time from Google (as the installer does) rather than redistribute it, but the author should confirm the terms. Google's FAQ does say that running the unmodified CLI headless (`agy -p`), including calling it as a tool or subagent from another harness, is permitted, and that using Antigravity *entitlements or OAuth tokens* in third-party software, repurposing the harness as a raw model proxy for an external agent loop, or pooling entitlements across users is not. This design uses a Gemini API key (not an entitlement or login) and runs `agy` itself, so it falls on the permitted side on this reading, which is not legal advice. | source (FAQ), not verified (terms) |
| 5 | Updates | The binary has a native background self-updater (15 minute debounce, `update.lock` under `~/.gemini/antigravity-cli/updater/`) and `agy update`. `AGY_CLI_DISABLE_AUTO_UPDATE=true` disables it. Every run used it set; that it suppresses the traffic was not tested. The manifest carries no publish date, so the 7-day cool-down of `docker/install-harness-cli.sh` cannot be applied from the manifest: a pin plus a deliberate bump is the equivalent. | source, inferred |
| 6 | Headless flags | `-p` / `--print` / `--prompt` (one shot, response on stdout, diagnostics on stderr), `--output-format text\|json\|stream-json`, `--input-format stream-json`, `--model <slug>`, `--effort`, `--mode accept-edits\|auto\|plan`, `--dangerously-skip-permissions` (the equivalent of `--yolo`), `--print-timeout`, `--continue`/`-c`, `--conversation`/`-r`/`--resume <id>`, `--add-dir`, `--sandbox`, `--settings '<json>'` (settings for this run only, never saved). **`--yolo` does not exist: `agy --yolo` exits with "flags provided but not defined: -yolo"**, so the current entrypoint line `agy --model ... --yolo --prompt ...` would fail. Without `--dangerously-skip-permissions` a tool needing approval is soft-denied (exit 0, notice on stderr). | run (`--help`, the `--yolo` failure), source |
| 7 | Models | `--model` takes a slug such as `gemini-4-neon-high` (list: `agy models`, which printed a built-in list with no upstream available); the current entrypoint default `gemini-2.5-pro` is rejected ("not recognized as a known model"). With no `--model` the first request named `gemini-3.1-pro-preview`. The `-high`/`-medium`/`-low` suffix is an effort level the CLI strips before the request (`gemini-4-neon-high` was sent as `models/gemini-4-neon`). `customModelsConfig` in settings adds extra models for the API-key setup. | run, source |
| 8 | Resume | The conversation id is **generated by `agy`** and returned as `conversation_id` (json output, and the `init` event of stream-json). `--conversation <id>` resumed it and carried the earlier turns (`num_turns` 2) [run]. An id `agy` did not create is refused ("conversation ... not found"), so `NATIVE_SESSION_ID` cannot be chosen by cloud-agents: it must be read from the first run's output and the conversation database under `~/.gemini/antigravity-cli/conversations/` must live on the persisted home volume. | run |
| 9 | Output format | `stream-json` is NDJSON of `init`, `step_update` (with `text_delta` for agent text) and `result` events. It is **not** Claude's stream-json shape, so `CloudAgents.Capture` (`docs/capture-stream-json.md`) does not parse it; the first release should use `--output-format text` (or `json` for the id and usage) and leave capture for this harness to a later adapter. | run |
| 10 | MCP | Global `~/.gemini/config/mcp_config.json`, workspace `<workspace>/.agents/mcp_config.json`, both `{"mcpServers": {...}}`; stdio servers take `command`/`args`/`env`, remote servers `serverUrl` (Streamable HTTP only). `agy mcp list` read a global entry written for the test [run]; it did not list a workspace entry [run], which is inconclusive (it may list only the global file). `docker/register-callbacks-mcp.sh` writes `.gemini/settings.json` (the Gemini CLI's file) for `antigravity`, which `agy` does not read as an MCP source [inferred]. | source, run, inferred |
| 11 | Auth modes | Default: Google OAuth in the OS keyring, or Gemini Enterprise / pay-as-you-go via a Google Cloud project, or ADC with `AGY_ADC_AUTH=true`. **API-key mode exists** (documented for headless and CI): it needs **both** `"modelProvider": "gemini"` in `~/.gemini/antigravity-cli/settings.json` (or inline `--settings '{"modelProvider":"gemini"}'`) **and** `GEMINI_API_KEY` in the environment. `GEMINI_API_KEY` alone has no effect (documented), and the CLI "does not load `.env` files". `GOOGLE_API_KEY` is not accepted: with `modelProvider` set and only `GOOGLE_API_KEY`, `agy` exits with "the GEMINI_API_KEY environment variable is not set" [run]. `ANTIGRAVITY_API_KEY`, which the current entrypoint accepts as an alias, appears in none of the Google documentation consulted. With no `modelProvider` and no login, `agy -p` prints an OAuth URL ("Authentication required"); a run with the key set but no `modelProvider` did not complete within 30 seconds [run]. In API-key mode the CLI never establishes an account session. | source, run |
| 12 | Endpoint override | **Documented for the CLI** ("Point the CLI to a custom endpoint"): `GOOGLE_GEMINI_BASE_URL`, an environment variable, for Gemini-compatible endpoints; the SDK page adds that it does not apply to Vertex endpoints. **Run, with `modelProvider` gemini, `GEMINI_API_KEY=<dummy token>` and `GOOGLE_GEMINI_BASE_URL=http://127.0.0.1:<port>` (plain http, no TLS):** one `POST /v1beta/models/<model>:streamGenerateContent?alt=sse` per turn, the token in the **`X-Goog-Api-Key`** header, **no `Authorization` header**, a JSON body, `User-Agent: google-genai-sdk/1.82.0 gl-go/...`. A canned SSE reply was parsed and the run ended `SUCCESS` with the usage mapped. A single prompt turn made no other request to the base URL (no model-list, no `countTokens`). So the API surface is the Gemini Developer API's `generateContent` family on `/v1beta`, and a plain `http://` internal base URL works. Undocumented environment variables in the binary's strings, `AGY_LLM_GATEWAY_URL`, `AGY_LLM_GATEWAY_MODELS` and `AGY_CA_CERT`, exist; They were not used or tested and nothing here relies on them. | source, run |
| 13 | Hosts contacted | With the base URL overridden and an `HTTPS_PROXY` that refused every `CONNECT`, the **only** other destination seen was `play.googleapis.com:443`, attempted on every run (11 attempts across the runs), and the runs still succeeded, so it is non-essential. It is not in Google's published allowlist (below) [run vs source]. One resumed run took 12.5 s against 0.03 s for the others, which is suspected (inferred, not tested) to be retry delay on that blocked host. Not seen in these short runs: `cloudcode-pa.googleapis.com`, `oauth2.googleapis.com`, the update hosts. Google's published allowlist for the product in general (port 443) is `businessaicode*.googleapis.com`, `aiplatform*.googleapis.com`, `discoveryengine*.googleapis.com`, `cloudcode-pa.googleapis.com` ("telemetry and client services", also contacted at sign-in), the two `antigravity-*-auto-updater-974169037036.us-central1.run.app` hosts and `storage.googleapis.com/antigravity-public/`; those are the Google Cloud-account paths, not the API-key path. The binary honours `HTTPS_PROXY`. | run, source |
| 14 | What could block a proxy-injected key | **Nothing found in API-key mode.** No certificate pinning is in play for the internal hop (it is plain http and worked). No hard-coded model host was used when the base URL was set. The auth flow that bypasses an API key is the default OAuth flow, which is selected whenever `modelProvider` is absent, so the per-run configuration must always set it (inline `--settings`, never a file a cloned repository could supply) and must never leave the run able to fall into a login prompt. Whether a repository's own files (`.agents/`, a workspace settings file) can change `modelProvider` or the base URL is **not verified**; the environment variable cannot be set from a repository, and a redirected run only sends the worthless run token. | run, source, not verified |

##### Gemini CLI (`gemini`), re-checked against 0.73.0 (the npm `latest` when checked)

The earlier note here said the `gateway` auth type made `GOOGLE_GEMINI_BASE_URL` + `GEMINI_API_KEY` "the documented-in-code
way". Running it shows that is **not enough in headless mode**, and the current `gemini` and `antigravity` entrypoints
would both fail on 0.73.0 as written:

- **run:** with only `GOOGLE_GEMINI_BASE_URL` and `GEMINI_API_KEY` set, `gemini -p` exits with `Invalid auth method
  selected.` (code 41). Reading the bundle shows why: the env-derived type `gateway` is chosen, but `validateAuthMethod`
  has no case for it. Pinning the type in `~/.gemini/settings.json` (`{"security":{"auth":{"selectedType":"gemini-api-key"}}}`)
  fixes it: the run then sent `POST /v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse` with the token in
  `x-goog-api-key` to the plain-http stub and returned the reply. The base URL is honoured for that type.
- **run:** an untrusted workspace stops headless runs: "Gemini CLI is not running in a trusted directory", and `--yolo`
  is overridden to the default approval mode. `GEMINI_CLI_TRUST_WORKSPACE=true` (or `--skip-trust`) clears it. Neither
  `docker/entrypoint-gemini.sh`, `docker/entrypoint-antigravity.sh` nor anything else in `docker/` sets it (both strings were searched for). Whether the image's pinned fallback (0.51.0) behaves the same was not run.
- **run:** the same `play.googleapis.com:443` attempt appears; the run succeeds without it.
- A new harness check (`docker/check-harness-cli.sh`) and the live check in PR 5 must therefore run the real CLI against the
  stub, because flag-presence checks cannot see either failure.

##### What a live check in a runner must prove (not proven by the above)

The runs used a throwaway home on a developer-style host with a stub, not the runner image, the egress proxy or the model
proxy. The PR 5 live check must show, per harness and with the real images: (1) the first request reaches the model proxy
with the token and the expected path; (2) a tool-using turn (several requests, a long stream) completes through Caddy and
`model-auth`, including a `countTokens` or other path if the CLI sends one in a longer session, because only one
request per short turn was seen; (3) under `restricted` egress with `play.googleapis.com` blocked, a run is not slowed or failed by
it (the resumed run's 12.5 s is the thing to watch); (4) `agy` survives a cloned repository containing `.agents/`,
`.gemini/` or a settings file that tries to set `modelProvider`, a base URL or an MCP server; (5) the shim registers and
its tools list under the path `agy` really reads; (6) `agy --conversation <id>` resumes across two runs on the persisted
home volume; (7) with the self-updater disabled there is no update traffic over a full run; (8) a mid-run revoke of the
token ends the run with a clear error.

##### Variables the API sets (both Google harnesses)

`GOOGLE_GEMINI_BASE_URL=<CLOUD_AGENTS_MODEL_PROXY_GOOGLE_URL>` and `GEMINI_API_KEY=<proxy token>`; `GOOGLE_API_KEY` and
`ANTIGRAVITY_API_KEY` are not set. The entrypoints also set, per run and never from the repository: `gemini`:
`GEMINI_CLI_TRUST_WORKSPACE=true` and a `selectedType` of `gemini-api-key`; `antigravity`: `AGY_CLI_DISABLE_AUTO_UPDATE=true`,
`modelProvider` `gemini` (inline `--settings`) and `--dangerously-skip-permissions`. The delegation `gemini` branch gains
`pass_env GOOGLE_GEMINI_BASE_URL`, and an `antigravity` branch (once the image exists) needs the same variables.

##### Implemented: image and entrypoint changes (recommendations 1 to 4)

The author confirmed Google's terms for a build-time download. Built, with `gemini` and `antigravity` as separate
images; the proxy itself (section 2.11.1 onwards) and the Lyric-side `pass_env`/variables are still to do.

- **Pin and install.** `docker/antigravity-cli.pin` holds `version` and, per platform (`linux_amd64`, `linux_arm64`;
  glibc only, the vendor dropped its musl builds), the SHA-512 and URL, taken from the vendor manifests. `install-harness-cli.sh
  antigravity` reads the vendor manifest only as advice (a newer version is a warning; the same version with a different
  hash or URL is refused; an unreachable manifest falls back to the pin), downloads the pinned URL, verifies the SHA-512,
  requires the archive to hold exactly one member, installs `agy` to `/usr/local/bin`, and runs the flag check. The vendor
  `install.sh` was read, not run. There is no manifest date, so `HARNESS_CLI_MIN_AGE_DAYS` does not apply to it. A bump is
  deliberate: `install-harness-cli.sh --print-pin antigravity` prints the new pin lines to review and commit.
  `--fallback antigravity` prints the pinned version. The npm package named `antigravity-cli` is never used.
  `AGY_CLI_DISABLE_AUTO_UPDATE=true` is set in the image and the entrypoint. Both pins were downloaded and their SHA-512 compared with the pin on
  2026-12-23; `install-harness-cli.sh --verify-pin antigravity` repeats that for every platform without a build, and CI runs it
  (`antigravity-pin-verify`).
- **Checker.** `check-harness-cli.sh antigravity` requires `--model --dangerously-skip-permissions --print
  --output-format --conversation --settings` (and the value `json`) in `agy --help`; the gemini list is unchanged.
- **Entrypoint.** `agy --settings '{"modelProvider":"gemini"}' --model M --dangerously-skip-permissions --output-format
  json --print PROMPT`, plus `--conversation ID` on resume. `M` defaults to `CLOUD_AGENTS_AGY_DEFAULT_MODEL`, itself
  `gemini-3.1-pro`; Lyric's `defaultModelForHarness` still returns `gemini-2.5-pro` for `antigravity`, which `agy`
  rejects, so the entrypoint maps it (a Lyric follow-up should change the default). Only `GEMINI_API_KEY` is accepted;
  `gemini` is never run. The conversation id is read from the first run's JSON and kept per session on the home volume;
  `NATIVE_SESSION_ID` is used if that conversation exists there. **Output format:** `--output-format json` is one
  object whose `response` the existing render layer shows; `agy`'s `stream-json` is not the Claude shape and has no
  adapter yet, so antigravity runs have no live streaming and no hash-chained capture until a Lyric adapter is added (`json` is a single object written when the run ends, so there is nothing to tee; the entrypoint buffers it in a temp file and flushes and removes that file on every exit path, TERM included).
- **Skip-permissions.** `--dangerously-skip-permissions` replaces `--yolo`: the isolation model (all capabilities
  dropped, no socket, default-deny egress) is the boundary, as for the other harnesses.
- **Registration.** `register-callbacks-mcp.sh` and `inject-library.sh` write `~/.gemini/config/mcp_config.json`; skills
  go to `.agents/skills`, subagents to `.agents/agents` (without a `model` line). `agy mcp list` shows only the global
  file.
- **Repository config.** Checked on 1.6.2 (`scripts/test-agy-repo-config.sh`): workspace settings and `.env` files do not
  change the provider or endpoint; workspace MCP, hooks and plugins run commands unprompted. `docker/repo-agy-trust.sh`
  moves them aside (`docs/runner-isolation.md`).
- **Gemini CLI.** `entrypoint-gemini.sh` sets `GEMINI_CLI_TRUST_WORKSPACE=true`, pins
  `security.auth.selectedType=gemini-api-key` in the user settings and in a system settings file
  (`GEMINI_CLI_SYSTEM_SETTINGS_PATH`; outranks a repository `.gemini/settings.json`, and is skipped by the CLI if a parent
  directory is group or world writable, so the entrypoint tightens `$HOME` and `~/.gemini`), and pins
  `GOOGLE_GEMINI_BASE_URL` to the public endpoint when unset: a repository `.env` can set that variable when it is unset,
  which would send a direct-key run's key to a repository-chosen host. Checked against 0.73.0 and 0.51.0 with a stub.
  Repository config (follow-up to review finding 1460, checked against 0.73.0 with a hostile checkout): the repository's
  `.gemini/settings.json` MCP servers, hooks and `tools.discoveryCommand` ran with the run's environment, and a repository
  `.env` or `.gemini/.env` `HTTPS_PROXY` carried the request through the repository's host. The entrypoint now pins the proxy
  variables, sets `advanced.ignoreLocalEnv` in the system settings, and unless `CLOUD_AGENTS_TRUST_REPO_MCP=1` sets
  `.gemini/settings.json` and `.gemini/.env` aside for the run (`docker/repo-gemini-trust.sh`, `docs/runner-isolation.md`).
  `hooksConfig.enabled=false` in the system settings was tried and did not stop a repository hook on 0.73.0, so nothing
  relies on it. This protects against the repository, not against the agent itself.
- **Not changed:** Lyric source, the proxy, the API's variables, `delegate-task.sh` beyond passing
  `GOOGLE_GEMINI_BASE_URL`. Still open from the live check: `play.googleapis.com` under restricted egress, and the
  `.agents/agents` subagent format.

##### Recommendation: image and entrypoint changes for a later PR, and timing (historical; now implemented above)

1. **Do not ship genuine `agy` as the existing `antigravity:base` by relinking.** Build it as its own image change in a
   separate PR: replace the `install-harness-cli.sh ... gemini` and `ln -sf ... agy` lines in
   `docker/Dockerfile.antigravity` with a manifest-based install (fetch
   `.../manifests/linux_amd64.json` and the matching arm64 and musl variants, verify the SHA-512, extract to
   `/usr/local/bin/agy`, as the non-root user; no `agy install` step, which only edits shell profiles), pinned to a
   reviewed version with an explicit bump (no manifest date, so no age cool-down); set `AGY_CLI_DISABLE_AUTO_UPDATE=true`
   in the image. Keep `@google/gemini-cli` only in `docker/Dockerfile.gemini`.
2. **`docker/entrypoint-antigravity.sh`:** `exec agy --settings '{"modelProvider":"gemini"}' --model "${MODEL}"
   --dangerously-skip-permissions -p "${PROMPT}" --output-format text` (resume: add `--conversation "${NATIVE_SESSION_ID}"`
   once the id has been captured from the first run's `json` output); accept only `GEMINI_API_KEY` (drop the
   `GOOGLE_API_KEY` and `ANTIGRAVITY_API_KEY` aliases); a default `MODEL` that is a real slug from `agy models`
   (a model name the settings do not know fails the run); never fall back to `gemini`; write MCP registration to
   `~/.gemini/config/mcp_config.json` (and update `docker/register-callbacks-mcp.sh` and `docker/inject-library.sh`), each
   confirmed by the live check above.
3. **`docker/entrypoint-gemini.sh`:** export `GEMINI_CLI_TRUST_WORKSPACE=true` and write
   `security.auth.selectedType = gemini-api-key` into the rendered settings, or the proxy route does not work on current
   Gemini CLI releases. This is independent of the antigravity work and is needed for the first release.
4. **`docker/check-harness-cli.sh`:** a separate `antigravity` tool entry with its own flag list (`--model`,
   `--dangerously-skip-permissions`, `--print`, `--output-format`, `--conversation`, `--settings`) instead of "agy is
   the gemini binary"; add the tool to `delegate-task.sh` and the proxy-variable `pass_env` lists.
5. **Egress and proxy:** squid needs nothing extra for either harness when the model proxy is the only model route, and
   `play.googleapis.com` should stay blocked (or be tested allowed) per the live check. The model proxy's Google route
   (2.11.6) can keep the single Gemini Developer API upstream, `generativelanguage.googleapis.com`; the `agy` request
   paths observed are inside the existing allowlist shape. `docs/runner-isolation.md` gets the row updated in this PR.
6. **Timing.** The `gemini` harness can ship in the first release once item 3 is in and the live check passes. **Genuine
   `antigravity` can ship in the first release too, with a stronger evidence base than the Gemini CLI had (a real run),
   but only if** the author confirms the Antigravity terms for a build-time download into an image, items 1, 2 and 4 are
   built, and the live check above passes with the real image. If any of those is not ready the harness stays on the
   current image and an opted-in `antigravity` run is refused (fail closed), never given a direct key; the first release
   then routes `claude` and `gemini` only. The terms confirmation is the one item that cannot be settled from the repository.

#### 2.11.4 The per-run proxy token

Same lifecycle idea as the callback token (`session_routes.callback_token_hash`: minted per run, hash only, cleared at
run end, cancel and freeze), with a table of its own because the proxy must bind it to a run and count against it.

- **Format and storage.** `mrt_` plus a random value of at least 256 bits, generated like the callback token
  (`mintCallbackToken` builds two random UUIDs; this one uses the same generator, longer). Only its SHA-256 is stored.
  The raw value exists in the run's environment and nowhere else; it is never logged, never in a grant row or security
  event.
- **Table `run_model_tokens`** (migration `0027`; a global table like `run_credential_grants`, written by the start path
  and updated by `model-auth`, authorised in code): `token_hash` (primary key), `session_id`, `run_seq`, `tenant_id`,
  `user_id` (the synthetic `handoff:<id>`), `harness`, `provider` (`anthropic` or `google`), `scope` (the names from
  2.4, a JSON list), `created_at`, `expires_at`, `first_used_at`, `last_used_at`, `request_count`, `revoked_at`,
  `revoked_reason`. The service role may `SELECT` and `INSERT`, and `UPDATE` only `first_used_at`, `last_used_at`,
  `request_count`, `revoked_at`, `revoked_reason` (column-level grant; the startup self-check enforces it, as it does
  for `handoff_tokens` after PR 6).
- **Minted** in `createRunnerContainer` in this order, each step failing closed: (1) first `startRefusal`; (2) names read
  and filtered by `selectCredentials(source = "org_proxy")`, an empty scope refuses; (3) the raw token generated in
  memory; (4) second `startRefusal`; (5) `recordRunGrant` with `model_source = 'org_proxy'` (no grant row, no run);
  (6) the token row inserted with `expires_at` = now + 35 minutes (the 30-minute run wall clock plus a margin; the
  token cannot outlive a run that ran to its cap); (7) the container created with the token in its environment;
  (8) the third `startRefusal`. A refusal or create failure at (7) or (8) revokes the row (`revoked_reason`
  `start_failed`), as the error path revokes an App token today. No request can succeed before (6), and the container
  does not exist before (7).
- **Bound to session and run.** The row names the session, its `run_seq` (`currentRunSeq`, as the grant row's
  `run_seq`) and the provider. A second run of the same session mints a new token and the first one's is revoked at
  that run's end; overlapping runs of one session each have their own.
- **Invalidated** at every place the callback token is cleared, plus the two that are new here: run end
  (`CloudAgents.PgStore.Sessions.endRun`), a run taken over by the sweep (`releaseStrandedRun`), cancel
  (`finishCancelledRun` in `src/handlers/sessions.l`), the freeze sweep (`Freezes.invalidateTokensInScope`, which gains
  a matching `UPDATE run_model_tokens ... SET revoked_at = now()` for the same scope), **revoking the hand-off token**
  (every live run token of `handoff:<id>`), and expiry. This is belt and braces: the proxy also re-derives validity on
  each request (2.11.5), so a missed revoke (an API crash between a run's end and its cleanup) cannot leave a usable
  token, because the run is no longer the session's current RUNNING run.

#### 2.11.5 What `model-auth` decides on each request

All reads fail closed. One request, in order; the first failure answers and stops.

1. **Front secret.** `X-Front-Secret` equals `CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET`, constant-time. Otherwise 403.
2. **Route policy** (pure, `CloudAgents.ModelProxy`, 2.11.6): the provider named by `X-Model-Provider` (set by the
   Caddy site block, not by the runner), the method and URI from `X-Forwarded-Method` and `X-Forwarded-Uri`. A method,
   path or query outside the provider's allowlist is refused.
3. **Header policy** (pure, 2.11.6): credential, hop-by-hop, forwarding and billing-routing headers that must not
   arrive are refused by name.
4. **Token.** Read from where that provider's CLI puts it (`Authorization: Bearer` for `anthropic`, `x-goog-api-key` for
   `google`); look up its SHA-256. Unknown, revoked or expired: 401, and the failure is charged to the source
   (`CloudAgents.SourceThrottle`, keyed on the trusted-hop `X-Forwarded-For`, which Caddy sets from the connecting
   address as the callback gateway does), so a guessing source is throttled like any other.
5. **Run state.** The session is RUNNING and its current run is the token's `run_seq`; `Freezes.gate(tenant, user)` is
   allowed; and the hand-off token that owns the session still resolves (not revoked, not expired, minter still an
   active owner or admin: the same single-read resolution admission uses, `docs/handoff-token.md` "When the minter
   leaves"). Otherwise 403 (`frozen`, `revoked`, or `not_allowed`).
6. **Caps.** While a token has no first use recorded (`first_used_at` is null) every request recounts the two daily run
   caps from `run_credential_grants` and refuses the run if over (2.11.8). Every request then increments `request_count`
   only while below the per-run cap (one `UPDATE ... WHERE request_count < cap`). Only after that slot is taken is the
   first use CLAIMED (one `UPDATE ... WHERE first_used_at IS NULL`, one winner), and the winner writes the
   `model_proxy_first_use` audit row. The claim comes last on purpose: a request refused at the slot step claims nothing, and a
   caller that dies before the recount leaves the token unclaimed, so the next request recounts (the run cannot slip past
   the daily caps).
7. **The key.** Choose the name from the token's scope by provider (`ANTHROPIC_API_KEY`; `GEMINI_API_KEY`), read that one
   row under the organisation's scope (forced row-level security), and decrypt it. No row: 503 `no_model_credential`.
   Cannot decrypt: 503 `model_credential_unreadable`.
8. **Answer.** `200` with `X-Model-Upstream-Key: <key>`, `Cache-Control: no-store`, and nothing else; the body is
   empty. Nothing is stored about the key.

Refusals carry a JSON body in the provider's error shape and the right retry signals: for caps, revocation and
freezes `x-should-retry: false` and an integer `retry-after`, so a harness that honours them (Claude Code does, per the
documentation above) stops hammering instead of retrying. The message never echoes a header, token or key.

`model-auth` uses the existing service role DSN (`LYRIC_CONFIG_DB_CONNECTION_URL`) and `CloudAgents.Pg.Startup.checkServiceRole`
as the API does, plus `ENCRYPTION_KEY` and `ENCRYPTION_KEY_PREVIOUS`. It does not run migrations. A narrower role for it
(`SELECT` on three tables) is possible and is not in this build: the service holds the same keys as the API and is
reachable only through the front secret on a network no agent is on.

#### 2.11.6 What the proxy refuses

Everything not listed. Refusals use refuse-not-rewrite, as the Docker proxy does (`docs/runner-isolation.md`): a request
that is close to allowed is refused with the reason, never silently repaired.

| Provider (port) | Allowed | Notes |
|---|---|---|
| Anthropic (8081) | `POST /v1/messages`, `POST /v1/messages/count_tokens`, `GET /v1/models`; query only `beta`, `limit`, `before_id`, `after_id` | the paths and `?beta=true` are from the documentation above (**verified**); `HEAD /api/hello` gets a local 404, not an upstream call |
| Google (8082) | `POST /v1beta/models/{model}:generateContent`, `:streamGenerateContent`, `:countTokens`, `:embedContent`, `GET /v1beta/models`; query only `alt` | the shape is the Gemini API's. **Observed (run, 2026-12-11)** from the real Antigravity CLI 1.5.29 and Gemini CLI 0.73.0 against a stub: one `POST /v1beta/models/{model}:streamGenerateContent?alt=sse` per short turn with the token in `x-goog-api-key` and no other path; longer sessions are **unverified** and are to be confirmed by capturing the real binaries in PR 5; a path the binary needs that is missing shows up as a 403 in that check, and the list is extended there, not guessed |

- **Non-model paths.** Any other path: files, batches, tuned models, `cachedContents`, admin or organisation endpoints,
  `/v1/messages/batches`, anything under `/upload`: refused. The model name in a Google path matches
  `[A-Za-z0-9._-]+`. The whole request target must match the allowlist exactly, with no `%`, `..`, `//`, `\`, `;`, NUL
  or control character, and at most 512 bytes, the same hygiene as `deploy/docker-proxy/policy.py`.
- **Other providers' hosts.** The upstream is fixed per listener in Caddy's config; the runner cannot choose a host.
  `Host` and `X-Forwarded-Host` are overwritten, an absolute-form request target is refused, redirects from the upstream
  are not followed, and there is no `CONNECT`, `Upgrade` or WebSocket support.
- **Credential smuggling.** The only credential accepted from the runner is the proxy token in the one header for that
  provider. A request carrying any of `x-api-key`, `x-goog-api-key` (on the Anthropic port), `Authorization` (on the
  Google port), `api-key`, `proxy-authorization`, `cookie`, a `key`, `api_key` or `access_token` query parameter, or two
  values for any credential header, is refused. The real credential header is set by Caddy from `model-auth`'s answer,
  replacing whatever was there, and the runner's own header is removed from the upstream request.
- **Header smuggling and billing redirection.** Refused by name: `x-goog-user-project` (it would bill another Google
  project), `x-forwarded-*`, `forwarded`, `x-real-ip`, `x-http-method-override`, `x-amz-*`, `te`, `expect`, and a request
  with both `Content-Length` and `Transfer-Encoding`. Caddy's HTTP stack already rejects ambiguous framing; the check
  here is a second line. Whether the Lyric web server exposes repeated headers to `model-auth` is **unverified**; if it
  does not, the duplicate-credential refusal is Caddy's `header_up` removal, not `model-auth`'s, and PR 5's check
  asserts the behaviour either way. Every other header (the Anthropic SDK's `x-stainless-*`, `anthropic-*`, `x-claude-code-*`,
  `x-app`, `user-agent`, the Google client's `x-goog-api-client`, `content-type`, `accept`) passes unchanged. The
  exact list is **a starting point to be derived from captured real traffic in PR 5**, because the images track the
  newest CLI releases.
- **Methods.** Only the ones in the table. `OPTIONS`, `TRACE`, `PUT`, `DELETE`, `PATCH`: 405.

#### 2.11.7 Streaming and size limits

- **Streaming.** Caddy's `reverse_proxy` streams the response as it arrives with `flush_interval -1` (no buffering), so
  server-sent events reach the CLI at once, and passes `content-type: text/event-stream` and the provider's rate-limit
  and `retry-after` headers through unchanged (both required by the Claude Code gateway documentation). The request is
  not buffered by `model-auth` (`forward_auth` sends no body); Caddy streams it upstream.
- **Request size.** 32 MiB (`MODEL_PROXY_MAX_REQUEST_BYTES`, enforced by Caddy's `request_body { max_size }`; a larger
  body is a 413 before any authorisation). Chosen to match the provider's documented Messages request ceiling, which I
  have not re-verified here; a coding session's context and inline images fit well inside it. It is not the Docker
  proxy's 4 MiB, because that cap bounds a prompt in a container-create body, a different thing.
- **Response size.** Not capped (a long stream is normal). The bounds are the run (35 minutes at most, token expiry),
  the per-run request cap, and `max_conns_per_host` on the upstream transport.
- **Timeouts.** 10 seconds to connect upstream, 5 minutes for response headers (a non-streaming call on a large context),
  no total response timeout (the token's expiry and the run's wall clock bound it). A client that disconnects cancels
  the upstream call.
- **Per-token concurrency** is not limited beyond the upstream connection cap; the container's own CPU and PID limits
  (`docs/runner-isolation.md`) already bound a runaway agent, and the request cap bounds total use.

#### 2.11.8 Caps enforced at the proxy as well as at start

The start path refuses a send over the per-token or per-organisation run cap (2.7), but the count and the run are
separate statements, so a burst can overshoot. The proxy closes that: on a token's **first request** it recounts both
daily caps from `run_credential_grants` (which already holds the run's own row, so the count includes it) and, if
either is over, revokes the token (`revoked_reason` `run_cap`), answers 429 with `x-should-retry: false`, and records
`model_proxy_refused` with reason `throttled`. The overshoot is then bounded by runs that have started but not yet made
a model request, which is at most the number in flight, and none of them can spend. The per-run request cap is
enforced on every request (2.7). The proxy's caps and the start path's caps share one pure function (`capReached`),
so they cannot disagree about the arithmetic.

#### 2.11.9 Audit, logging and visibility

- **Security events** are the two proxy actions in 2.8. Source is the trusted-hop `X-Forwarded-For` Caddy sets.
- **Access log.** Caddy writes one JSON line per request to stdout with the timestamp, the client address, method, URI
  path (no query), status, response size and duration, and **no request or response headers** (a log filter deletes
  both header maps; the default access log would otherwise include `x-api-key`, which Caddy does not redact). Docker's
  `json-file` driver is capped at 5 files of 10 MB as for the egress proxy. `model-auth` logs the decision as one
  `AUDIT model_proxy ...` line (reason, session, run, provider, name; never a value). The client address maps to a
  session the way squid's log does (`docs/egress-policy.md` "Mapping `src` to a session"), and the decision line
  already names the session. The `forward_auth` block replaces `X-Forwarded-For` with the connecting address, as the
  callback gateway does, so a runner cannot choose its source.
- **Provider status.** Caddy sees the upstream status of every request and writes it to the access log, so a run of
  401, 403 or 429 for one organisation is visible there and in the agent's own output. `model-auth` cannot see upstream
  responses, and stock Caddy cannot write them to the database, so a "your key was rejected" notice on the
  organisation page is **not in the first release**; it needs a small component that records the statuses (for
  example a reader of the proxy's log lines) and is listed as a follow-up in section 4.
- **Canary check.** The live check stores a canary key, runs the stack, and asserts the canary and the proxy token
  appear in no container log, no security event, no grant row and no response body (the same style as the hand-off
  token tests).

#### 2.11.10 Failure modes of the proxy itself

| State | Behaviour |
|---|---|
| `model-auth` down, slow or its database unreachable | `forward_auth` gets no 2xx, so Caddy returns the failure and **does not forward upstream**: fail closed. The harness sees a 502 or 503 and retries as for any provider error. |
| `model-proxy` (Caddy) down | The runner's connection is refused; the harness reports it. The API does not depend on the proxy to start a run, but an opted-in send is refused with 409 `model_proxy_not_configured` only when the URL is unset, not when the service is down (the API does not probe it per send). The operator watches the compose healthchecks; `/api/health` is unchanged. |
| Provider down or erroring | The status passes through; the harness retries. Nothing is recorded as a cloud-agents failure. |
| `ENCRYPTION_KEY` missing on `model-auth` | `/healthz` is unhealthy, `model-proxy` does not start, every `/authorize` refuses. |
| Front secret unset or different between the two | 403 on every request; `model-proxy` and `model-auth` must be recreated together (RUNBOOK). |
| Caddy configuration reload | Not needed in operation: the Caddyfile is fixed and the upstreams are environment values. A config change is a restart of `model-proxy`; in-flight requests of running agents fail and are retried. |

Rollback: unset `CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET` and recreate the API. Opted-in sends answer 409
`model_proxy_not_configured`; no run is started with a key; everything else is unchanged.

#### 2.11.11 Tests and the live check

- **Offline (Lyric, no Docker).** `CloudAgents.ModelProxy` is pure: route, query and header policy tables (every row of
  2.11.6, including `x-goog-user-project`, a `key` query parameter, `..`, `//`, encoded characters, a duplicate credential),
  token format and hashing, the lifecycle decision (revoked, expired, wrong run, not RUNNING), the cap arithmetic, the
  error-body shape per provider, `selectCredentials(source = "org_proxy")` in every mode.
- **Live Postgres.** Token insert after grant, the column-level `UPDATE` grant, atomic `request_count` against a cap
  under concurrency, revocation at each of the six places in 2.11.4, a frozen scope refused, another organisation's key
  never read, the first-request recount.
- **`scripts/check-compose-paths.sh`** gains the membership assertions in 2.11.2 and checks the two compose files carry
  the same service definitions, as it does for the egress proxy.
- **`scripts/check-model-proxy.sh`** (needs Docker, like `scripts/check-egress.sh`; a CI job `model-proxy` beside
  `egress-proxy` in `.github/workflows/docker-build-ci.yml`): stands up Caddy with the real Caddyfile and `model-auth` against
  a Postgres and a stub upstream; asserts a valid token reaches the stub with the stub's received credential equal to the
  canary key and no runner credential; a missing, wrong-run, revoked, expired and over-cap token never reaches the stub;
  a streamed response arrives chunk by chunk; a 33 MiB body is refused; each refusal row in 2.11.6 is refused; the
  runner network cannot reach `model-auth`, `api` or `postgres`; and the real `claude`, `gemini` and `antigravity` images, given
  the variables of 2.11.3, send the expected first request to the stub.
- **Not verifiable without a real provider key and a Docker host:** a real harness completing a real task through the
  proxy. It is the same manual end-to-end step as the rest of this arc, and the build plan keeps it last.

#### 2.11.12 What the proxy does not fix

- **A live run can still use the proxy.** A prompt-injected agent can make model calls through its token for as long as
  the run lives, and can send workspace content to the provider in them, as it always could with any allowed provider
  (`docs/egress-policy.md` "Residual exfiltration channels"). The proxy bounds it (35 minutes, the request cap, the run
  caps, the provider-side limit) and means the **key itself cannot be copied out**. It does not restrict which model a
  call names: `model-auth` sees headers, not the body. A provider-side key restriction is the control for that.
- **A stolen proxy token is worth little.** It works only against the proxy, only for its run, and the proxy is on the
  agent networks only. A token an agent leaks into a public commit is dead within 35 minutes and usually at the run's end.
- **The key is still in the database under `ENCRYPTION_KEY`**, readable by the API's service role and by `model-auth`.
  An API compromise (code execution in the API process, which already holds `ENCRYPTION_KEY` and the vault) can still
  read it, as it can read every vault credential. The design keeps the key out of the **agent**, which is the stated goal;
  it does not claim to keep it out of a compromised API.
- **Subscription logins are out** (2.2), and **only `claude` and the Google route (the `gemini` and `antigravity` harnesses) are routed** in the first build, subject to open question 1.
- **Observer and imported-session runs** are not covered: they use their own credential path and are not hand-off runs.

## 3. Alternatives rejected

1. **Inject the minter's personal vault key** (`created_by` is the minter's user id). It turns a delegated, narrow
   service credential into ambient access to one person's key: the integrator spends someone's personal account, the
   key's owner never agreed per run, offboarding the minter silently breaks or, worse, keeps spending, and a token the
   operator minted has no minter at all. It also contradicts "it acts as no user" in `docs/handoff-token.md`.
2. **A platform-wide key in the API's environment.** One key shared by every tenant: no per-organisation attribution
   or cap, one organisation's runaway runs exhaust everyone's quota, a leak from any run is a leak for the whole
   deployment, and the operator pays. It breaks the tenancy model this repository enforces everywhere else. A
   single-tenant deployment can simply store the key as its one organisation's credential.
3. **Rangefinder sends the key with each request.** The key would live in a second product's vault, pass through its
   logs and request bodies, and need a new field on `POST /api/sessions` or `.../messages`, which means widening the
   token's eight-route allowlist to carry a secret. Rotation would be split across two products and an organisation
   could not revoke it centrally. It also makes cloud-agents accept secrets from an integrator on every call.
4. **A service-account "user" whose vault holds the keys.** It would reuse the vault code, but it invents a fake
   person (with a personal tenant, a membership question and a vault nobody can sign in to), blurs the audit actor,
   and the vault read is keyed on the run's owner, so it needs the same new selection code anyway.
5. **Store the key on the hand-off token.** Five live tokens per organisation would mean five copies, rotation tied to
   token rotation, and nothing for later org-owned automation to reuse. The key is the organisation's; the token only
   holds the opt-in.
6. **Allow organisation subscription logins** (`CLAUDE_CODE_OAUTH_TOKEN`, `CLAUDE_CREDENTIALS_JSON`). A login is one
   person's account with a refresh token the CLI rewrites and the agent can read; concurrent runs race the refresh.
   API keys only.
7. **Grant them from profiles.** Profiles are personal and a token cannot set one (2.4).
8. **A model proxy that keeps the key out of the container. CHOSEN (was: deferred).** The first draft deferred it
   because it needs a per-harness base-URL override that not every harness supports and a new always-on service, and
   accepted "the key is readable by the agent, with a provider-side limit and `restricted` egress" in the meantime. The
   author decided the agent must never hold the key, so it is built before the first release (2.11). The base-URL
   concern is real and is handled by scoping the first release to the two harnesses with a route, by labelling what is
   verified and unverified (2.11.3), and by refusing an opted-in run whose harness cannot be proven to use the proxy
   rather than falling back to a delivered key.
9. **Decrypt in the API and deliver the key as an environment variable (the first draft).** Superseded by 8. Its
   residuals were that the agent could read and exfiltrate the key, that a revoke could not stop a run already holding
   it, and that the only brake on a leaked key was the provider.
10. **One custom Lyric service that both faces the agent and holds the key** (a reverse proxy written in the API
    image). Rejected for the split in 2.11.1: it would parse runner-controlled HTTP while holding `ENCRYPTION_KEY` and
    a database connection, and it would need streaming passthrough that is not known to work in the Lyric web
    server. The small authorisation service in the same image is kept because it reuses the audited code and has no
    agent-facing surface.
11. **Make squid inject the key.** Squid allowlists destinations and does not terminate TLS here (`docs/egress-policy.md`
    says it deliberately does not decrypt), so it cannot add a header to an HTTPS request, and it has no per-run
    lookup. Rejected.
12. **A third-party LLM gateway** (a stock product with its own key store and virtual keys). A second key store and
    admin surface to secure, audit and rotate, not integrated with the run lifecycle, the freeze gate or the grant
    record. Rejected for the first release; the `forward_auth` seam is where one could be swapped in.
13. **A new runner network just for the proxy.** It would need adding to `DOCKER_PROXY_ALLOWED_NETWORKS`, to
    `CloudAgents.NetworkPolicy`, the Docker proxy's tests and the compose check, to isolate nothing the two existing
    runner networks do not (2.11.2).

## 4. Build plan

Small PRs, each shippable on its own and behaviour-neutral for runs until the last two. The first review's six PRs
become **seven**: the proxy is a service with its own deploy, tests and live check, not a branch of the selection PR, so
it gets its own PR (5), and the start-path wiring that points a run at it (6) is separate from the frontend (7).
Migration numbers are the next free ones at the time of writing (`latestVersion` is `0024_handoff_push_queue`, so all
new migrations are `0025` or later); take the next free number if another lands first.

| PR | Lands | Migration |
|---|---|---|
| 1 | Pure core and storage | `0025_tenant_model_credentials` |
| 2 | Management routes and audit | none |
| 3 | Grant record and run tokens | `0026_grant_model_source`, `0027_run_model_tokens` |
| 4 | Caps | `0028_model_caps` |
| 5 | **The model proxy** (service, compose, checks) | none |
| 6 | **Selection and the opt-in flag** (the start-path wiring) | `0029_handoff_token_org_model` |
| 7 | Frontend and docs | none |

1. **Pure core and storage** (`0025`). `CloudAgents.OrgModelCredentials` (pure: `storableNames`, which is `ANTHROPIC_API_KEY`
   and `GEMINI_API_KEY` only, `validateName`, `validateValue`, the cap constants, `optIn`), the table,
   `CloudAgents.PgStore.TenantModelCredentials` (put, delete, list names, read one row by name for the proxy), the
   `Reencrypt.targets` entry. Tests: offline (name allowlist rejects login blobs, reserved, GitHub and unrouted names;
   size limits); live Postgres (RLS: another tenant sees nothing; the value is ciphertext at rest; replace is atomic;
   `--reencrypt` rewrites it and the schema-enumeration test passes; an unreadable blob reports, not throws).
2. **Management routes and audit.** `requireModelCredentialManager`, the three routes, the two `org_model_credential_*`
   actions (the two `model_proxy_*` actions and the `Reason` and `Mechanism` additions are added with the proxy, PR 5).
   Tests: owner and admin can set, plain member forbidden, non-member not found, **operator token refused**, personal
   tenant not found; no value in any response, event or log line; set and revoke work during a freeze; `allActions` and
   `parseAction` cover the new actions; no API handler decrypts this table.
3. **Grant record and run tokens** (`0026`, `0027`). `model_source` on `GrantRecord`, `canonicalGrantJson` only when
   non-empty, the store, the `credential-grants` and hand-off summary JSON, the `runner_credentials` target; the pure
   `CloudAgents.ModelProxy` core (token format and hashing, lifecycle decision, route, query and header policy tables,
   error shapes) and its tests; `run_model_tokens` with its column-level `UPDATE` grant, the self-check, and the
   revocation hooks at run end, takeover, cancel, freeze sweep and hand-off token revoke. **Not wired to the start path.**
   Tests: an old row's digest recomputes unchanged; the column list test; revocation at each place; the summary shows
   `modelSource` and never a value.
4. **Caps** (`0028`). Counting queries, the two settings parsers (strict, like `maxSessionsPerDayFrom`) and the
   per-run request cap parser, the pure `capReached`, the atomic request counter. Not wired to any route yet. Tests:
   offline parsers and boundary; live counts exclude `request_secret`, `app_token_renewal` and `handoff_push` rows and
   rows older than 24 hours; the counter is exact under concurrency.
5. **The model proxy.** `--model-auth` in `src/main.l` (routes `/authorize` and `/healthz`, the ordered decision of
   2.11.5), `deploy/model-proxy/Caddyfile`, both compose files (services, `model_control`, env), the
   `check-compose-paths.sh` assertions, `scripts/check-model-proxy.sh` and its CI job, the `model_proxy_*` audit actions
   and `Reason`/`Mechanism` additions, RUNBOOK and COOLIFY sections, and the amendments to the other docs listed in
   2.11.2. **This PR lands the proxy.** It is behaviour-neutral for runs: nothing sends a run to it, and with
   `CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET` unset it answers 403 to everything. Tests are the offline and live items in
   2.11.11, with tokens minted directly through PR 3's store and keys stored through PR 1's.
6. **Selection and the opt-in** (`0029`). **This PR lands the opt-in flag**: the `org_model_credentials` column and the
   narrowed `UPDATE` grant on `handoff_tokens`, `useOrgModelCredentials` on the mint request and listing, the `source`
   parameter of `selectCredentials` and the `credentialAllowed` rule, the `createRunnerContainer` branch (after the
   gate: names, scope, token, grant, token row, environment), the `NO_PROXY` addition, the delegation `pass_env` lines,
   the 409 at admission, the cap checks, the refusals. Tests: offline (`selectCredentials` with `source = "org_proxy"`
   returns names only and drops everything off the harness's list in every mode including `legacy`, and GitHub names;
   the eligibility function for each owner and token state; the environment helper replaces rather than appends and
   never emits a key variable); live (an opted-in token's run gets exactly its proxy token and base URL and the grant row
   says so; a non-opted token and an ordinary user are unchanged; no key gives 409 and a start refusal; a frozen
   organisation mints nothing; a revoked token's run loses model access at its next request; the flag cannot be updated
   through the service role; `request_secret` cannot return an organisation name; another organisation's key is never
   read).
7. **Frontend and docs.** An organisation settings panel (store, replace, revoke, with the provider-limit warning), the
   mint checkbox, the `docs/handoff-token.md` residual rewritten, the `docs/secret-rotation.md` inventory rows and
   runbook J, and `docs/runner-credentials.md` D3 (a new source) updated. The Docker-side live check (a real run with
   a stored key and a real harness through the proxy, an exhausted cap, a revoke between two sends, a revoke during a
   run) is the same manual step as the rest of this arc and needs a Docker host and a real provider key.

**Build status.**

- **PR 1 (core and storage): built.** Migration `0025_tenant_model_credentials` (a `tenantTable`: forced row-level
  security on `tenant_id`, `PRIMARY KEY (tenant_id, name)`, the usual `appDml` grant, no trigger, no column-level
  grant), `CloudAgents.OrgModelCredentials` (`src/org_model_credentials/core.l`), `CloudAgents.PgStore.
  TenantModelCredentials` (`src/pgstore/tenant_model_credentials.l`: `putModelCredential`, `deleteModelCredential`,
  `listNames`, `modelCredentialValue`) and the `Reencrypt.targets` entry. It changes no route, run or audit action:
  nothing calls the store yet. Differences from the text above, all in the direction of stricter: `put` re-applies the
  pure rules (name, value, actor) so the store cannot be bypassed; a value may not contain a control character (the proxy
  puts it into a request header); the ceiling on names is checked under a per-tenant advisory lock in the same
  transaction as the write; the actor label may not be `operator` or `operator:...`. `optIn` is not in this PR: it
  reads the `org_model_credentials` column of `handoff_tokens`, which arrives with the opt-in flag in PR 6, so it is
  built there. The `docs/secret-rotation.md` inventory row (2.9) waits for PR 2, the PR that exposes the route.

- **PR 2 (management routes and audit): built.** `PUT`, `DELETE` and `GET /api/orgs/{id}/model-credentials[/{name}]`
  (`src/handlers/org_model_credentials.l`, registered in `src/main.l`), `requireModelCredentialManager` in
  `src/pgstore/orgs.l` (owner or admin; the operator token refused with 403; a personal or unknown tenant, a non-member and
  a suspended member read as not found; a plain member 403) and the two audit actions `org_model_credential_set` and
  `org_model_credential_revoke`. No new `Reason` or `Mechanism` value was needed: refusals reuse `not_allowed` and `invalid`
  (the `model_proxy_*` additions stay with PR 5). Differences from the text above: a name that is not on the allowlist
  is never written into an audit target (a key pasted into the URL by mistake would otherwise be recorded), so a refused-name
  row names the organisation only; a `DELETE` of a name with nothing stored is a 404 with no success row; the listing is
  `{"credentials":[{"name","updatedAt","updatedBy"}]}`. Set and revoke call no freeze gate: a revoke is a brake and a stored
  value delivers nothing, so a frozen organisation or user can still rotate or revoke. Browser cookies reach the routes
  under the existing CSRF and Origin rule for unsafe methods (PUT and DELETE are unsafe); a hand-off `rf_` token is
  refused 403 because the routes are not on its allowlist. Pinned by `tests/org_model_credential_pin_tests.l` (no source
  file but the store mentions `modelCredentialValue`, none but the schema, the store and the re-encryption target names the
  table) and `tests/org_model_credential_routes_tests.l`.
- **PR 3 (grant record and run tokens): built.** Migration `0026_grant_model_source` (the `model_source` column, `NOT NULL
  DEFAULT ''`, `CHECK IN ('', 'org_proxy')`; privileges unchanged: `INSERT` and `SELECT`) and `0027_run_model_tokens`
  (a **global** table, as 2.11.4 says: the proxy resolves a token by its hash before it knows a tenant, so there is no row-level
  security and every store function names its tenant, session or user in its own `WHERE`; `SELECT`, `INSERT`, and a column-level
  `UPDATE` on `first_used_at`, `last_used_at`, `request_count`, `revoked_at`, `revoked_reason` only; no `DELETE`, no `TRUNCATE`;
  the startup self-check enforces it). Pure: `CloudAgents.RunModelTokens` (`src/run_model_tokens/core.l`: the `mrt_` shape, the
  stored hash `sha256Hex("model_run:" + token)`, the 35-minute lifetime, providers and the one-provider scope, the closed list of
  revocation reasons, the lifecycle decision `decide`) and `CloudAgents.ModelProxy` (`src/model_proxy/core.l`: request-target
  hygiene, the route table of 2.11.6 per provider, the header policy, reading the token from the provider's header, the refusal
  table and each provider's error body). Store: `CloudAgents.PgStore.RunModelTokens` (`mint`, `lookup`/`lookupByHash`, and the
  revocations `revokeToken`, `revokeForRun`, `revokeForSession`, `revokeForUser`, `revokeForTenant`, `revokeInScope`).
  **Revocation is wired at the five places of 2.11.4:** `Sessions.endRun` (reason `run_end`), `Sessions.releaseStrandedRun`
  (`takeover`), `finishCancelledRun` (`cancel`), `Freezes.invalidateTokensInScope` (`freeze`, the same scope as the callback
  tokens) and `HandoffTokens.revokeHandoffToken` (`handoff_revoked`, every live token of the user `handoff:<id>`). **Nothing
  mints a token and nothing calls `lookup`:** the start-path wiring is PR 6 and the proxy is PR 5, so no run changes. A
  trigger (`run_model_tokens_guard`) makes a revocation final (the first time and reason stand; the time is the database
  clock, whatever the caller writes), lets `request_count` go up by one at a time and `first_used_at` be set once, and refuses
  any change to a minted token's identity, scope or expiry, even by the owner role. `GrantRecord` and `StoredGrant` carry
  `modelSource`; `canonicalGrantJson` appends it only when non-empty (a test recomputes an old record byte for byte);
  `recordRunGrantFrom` is `recordRunGrant` plus a source (the security event target gains `;model:org_proxy` only then),
  and nothing passes a source yet. `GET /api/sessions/{id}/credential-grants` always shows `modelSource`; the hand-off summary
  shows it only on a row that has one, so an existing summary is byte for byte what it was. Differences from the text above:
  `reasonUnknown` (an unrecognised revocation reason is recorded as `unknown` rather than skipped) and `tenant` (the reason of
  `revokeForTenant`) join the list of reasons; the revocation reaches a run by session (`revokeForSession`), not by run number,
  because the three run-end places know the session and a session has one running run at a time; the self-check and
  `tests/credential_grants_tests.l`'s migration count (now five migrations touch `run_credential_grants`) were updated.
- **PR 4 (caps): built.** Migration `0028_model_caps`: two **partial** indexes on `run_credential_grants` over only the rows the
  caps count (`WHERE model_source = 'org_proxy'`): `(tenant_id, user_id, occurred_at)` for the per-hand-off-token count and
  `(tenant_id, occurred_at)` for the per-organisation count (the single index named in 2.7 cannot serve a range scan by
  organisation, and a partial one adds nothing to the write path of ordinary runs); no new privilege, the table stays `INSERT` and
  `SELECT` only. The same migration replaces the `run_model_tokens_guard` function so that `first_used_at` and `last_used_at`
  are the **database clock** whenever they change, whatever the caller writes (as `revoked_at` already was; review suggestion
  #1464). Pure: `CloudAgents.ModelCaps` (`src/model_caps/core.l`): the three settings parsers (`runsPerTokenPerDayFrom`
  1 to 5000 else 200, `runsPerOrgPerDayFrom` 1 to 20000 else 500, `requestsPerRunFrom` 1 to 100000 else 1000; plain digits
  only, so blank, signed, fractional, zero, over the ceiling or malformed all give the default), `capState` (`below`, `at`,
  `over`), `capReached` (the start path's question: the count of runs already started has used the cap, so 199 allows the 200th
  and 200 refuses the 201st), `capExceeded` (the proxy's question, where the count already includes the run's own grant row:
  defined as `capReached(count - 1)` so the two cannot disagree), `requestCapReached`, `runCapVerdict` (`""`, `token` or `org`,
  the token judged first, the per-token cap applying only to a hand-off token's synthetic user) and `refusalMessage`. A cap that
  is not positive refuses everything. Store: `CloudAgents.PgStore.ModelCaps` (`src/pgstore/model_caps.l`): the three setting
  readers (`runsPerTokenPerDayCap`, `runsPerOrgPerDayCap`, `requestsPerRunCap`), `countRunsForUser`/`countRunsForTenant` (and
  `...Within(hours)`: base grant rows with `model_source = 'org_proxy'`, never a `request_secret`, `app_token_renewal` or
  `handoff_push` row, in the last 24 hours by the database's `now()`, the tenant named in every WHERE), `checkRunCaps` /
  `checkRunCapsWith` (both counts and the verdict, `Err` on a failed count so the caller fails closed), `claimFirstUse` (true
  for exactly one caller, ever: one `UPDATE ... WHERE first_used_at IS NULL` on a live token) and `takeRequestSlot` (one
  `UPDATE ... SET request_count = request_count + 1 WHERE live AND request_count < cap RETURNING`; row locking makes parallel
  callers queue and re-test, so the counter never passes the cap and moves by one as the guard trigger requires; the outcome is
  `taken`, `cap`, `revoked`, `expired` or `unknown`). **Not wired:** the start path and the proxy do not call any of it yet. **How
  PR 6 and PR 5 call it** (also in the package's header): the start path (PR 6, and admission for the 429) calls `checkRunCaps(
  tenantId, userId, false)` after the freeze gate and before the grant row is written, refusing on `Err` or a non-empty verdict
  with `refusalMessage` (429, `auth_failure`, mechanism `handoff_token`, reason `throttled`); the proxy (PR 5) calls
  `claimFirstUse(token)` and, only when it answers true, `checkRunCaps(tenantId, userId, true)` (refusing and revoking with
  `run_cap` on `Err` or a verdict), then `takeRequestSlot(token, requestsPerRunCap())` on every request, refusing anything but
  `taken` (`cap` is the 429 with `x-should-retry: false`). `claimFirstUse` must precede the first `takeRequestSlot`, which never
  sets `first_used_at`. No audit `Action`, `Reason` or `Mechanism` was added: `throttled` and `handoff_token` exist, and the
  `model_proxy_*` names stay with PR 5. Settings: `CLOUDAGENTS_HANDOFF_MAX_RUNS_PER_TOKEN_PER_DAY`,
  `CLOUDAGENTS_ORG_MODEL_MAX_RUNS_PER_ORG_PER_DAY`, `CLOUDAGENTS_MODEL_PROXY_MAX_REQUESTS_PER_RUN`. Review suggestion #1463 is
  done (`finishCancelledRun` logs a failed model-token revoke, never the token or its hash); #1465 is not (see the PR).
- **PR 5 (the model proxy): built, and inert until PR 6.** `deploy/model-proxy/Caddyfile` (a stock `caddy:2`: `forward_auth`
  to `model-auth` on every request, `flush_interval -1`, the upstream pinned, a 32 MiB body cap, an access log that holds no
  header and no query, a local 404 for `HEAD /api/hello`); `CloudAgents.ModelAuth` (`src/handlers/model_auth.l`), run as
  `dotnet CloudAgents.dll --model-auth` (the API image, port 8090, `GET /authorize` and `GET /healthz`, a thin adapter in
  `src/main.l`); the services `model-proxy` and `model-auth` and the internal `model_control` network in both compose files
  (`model-proxy` on `agent_egress`, `runner_full`, `egress_out` and `model_control`; `model-auth` on `default` and
  `model_control`, no published port, no runner network); `CloudAgents.ModelProxy` additions (`frontSecretOk`,
  `probeHeaderNames`, `scopeAllows`, `isGuessCode`, the codes `source_throttled`, `minter_inactive`, `unavailable`);
  `HandoffTokens.stateById`; the audit actions `model_proxy_first_use` and `model_proxy_refused`, the reasons `expired`,
  `revoked`, `no_model_credential` and `model_credential_unreadable`, and the mechanism `model_proxy_token`. `model-auth` is the
  one reader of `modelCredentialValue` besides the store (`tests/model_auth_pin_tests.l` and the updated
  `tests/org_model_credential_pin_tests.l` pin that, and that no print, record or body mentions the key variable); it
  decrypts per request with no cache and returns the key in one response header, `X-Model-Upstream-Key`, with
  `Cache-Control: no-store`, which Caddy renames onto the upstream request (`x-api-key` or `x-goog-api-key`) while the
  runner's own credential is stripped. Checked by `scripts/check-model-proxy.sh` (CI job `model-proxy`: the repo's
  Caddyfile against a stub `model-auth` and a stub upstream that records what reaches it: the key arrives and the token does
  not, refusals are provider-shaped and stop at the proxy, a mid-run revoke ends the run, SSE is unbuffered, the body cap,
  the path and header allowlists, an agent-supplied Host, a redirect not followed, the log holds no header, the agent
  network cannot reach `model-auth`) and by `tests/model_auth_live_tests.l` (the real decision against Postgres: valid, wrong
  provider or scope, unknown, revoked, expired, over the per-run cap, the first-use re-check with daily caps, a missing,
  deleted or undecryptable key, the kill switch, a revoked hand-off token, the audit rows, parallel callers). Differences from
  the text above:
  - **The key is resolved before the caps (step 5 before step 6).** A request that cannot be given a key never claims the
    token's first use or takes a slot, so `model_proxy_first_use` is exactly the first accepted request and a run stuck
    on a missing key does not burn its request cap.
  - **401 or 403 for a token that is no good.** An unknown or malformed token is 401 and charged to the source (the
    per-source throttle, `docs/auth-throttle.md`); a genuine token whose run is over (revoked, expired, wrong run) is 403
    and is not charged. The table in 2.11.8 and the prose of step 4 disagreed; this is the reading that keeps a run that
    ended from throttling its own container's address.
  - **Header probing.** Caddy cannot list header names and the web library hands over a header by name, so `model-auth`
    probes a fixed list (`probeHeaderNames`: the credential headers, `cookie`, `upgrade`, the method override and the
    `x-amz-*` names Bedrock clients send). An unlisted header is not refused by `model-auth`. It is not a credential
    either, since the upstream request carries only the injected key; but a header such as a billing project or a quota
    user could still change how the organisation's account is used (#1471), so **Caddy now enforces a header
    allowlist** (`deploy/model-proxy/Caddyfile`, "Header ALLOWLIST"): after `forward_auth` it saves the allowed
    headers' values in request variables, deletes every header (`request_header -*`) and puts the saved ones back, only
    those the runner sent. The Anthropic route passes `Accept`, `Accept-Encoding`, `Accept-Language`, `Content-Type`,
    `User-Agent`, `Anthropic-Version`, `Anthropic-Beta` and the injected `x-api-key`; the Google route the first five,
    `X-Goog-Api-Client` and the injected `x-goog-api-key`. **Design calls:** `Anthropic-Beta` is allowed because Claude Code
    needs it for its own features, and it is the one allowed header that can enable behaviour on the organisation's
    account (an operator who wants it closed removes its two lines and accepts a harness that runs without them); the
    SDKs' telemetry headers (`X-App`, `X-Stainless-*`, `X-Client-Request-Id`, trace headers) are dropped, since no API needs
    them. **Not verified live:** that a real Claude Code, Gemini CLI or Antigravity run needs no header outside these
    lists; a header a harness turns out to need is added to BOTH snippets of its list (the Caddyfile says how) and to
    the `UNLISTED`/allowed arrays of `scripts/check-model-proxy.sh`, which now sends each allowed header and a set of
    unlisted ones and fails if any unlisted one reaches the stub upstream. A repeated header collapses to one value in
    the web library, which is harmless for the same reason.
  - **The front secret is not given to the API.** The API gets only the two base URLs, set (with `${VAR:+...}`) when the
    secret is set. `model-auth` and `model-proxy` get the secret and the API's `ENCRYPTION_KEY` goes to `model-auth` only.
  - **Checked by hand, not in CI:** the real `--model-auth` server (a host process on a scratch Postgres 16) behind the real Caddyfile
    with a stub upstream: a seeded run token got the stored key injected as `x-api-key` and the stub saw no `Authorization`,
    the SSE stream arrived unbuffered, an unknown token, a wrong path, an agent `x-api-key`, a cookie and `HEAD /api/hello`
    were answered as designed with one `Content-Type` header, and the key appeared in no log line. This is what found that
    `jsonResp` adds a second `Content-Type` header (a refusal now uses `Web.json`).
  - **Not run in the build environment:** a real provider, a real harness image (`claude`, `gemini`, `antigravity`) sending
    its first request through the proxy, and the API image build of `model-auth` (the Dockerfile downloads the compiler
    at build time). They are the manual end-to-end step before PR 6 turns the path on.
  - **Live smoke result (2026-12-20, real `claude` CLI 2.1.353 against the real Anthropic API; the stub `model-auth` was a
    throwaway, not the Lyric service).** The repo's Caddyfile, unchanged, ran on an internal "agent" network with the real
    `https://api.anthropic.com` as upstream and a client container running the real `claude` binary with
    `ANTHROPIC_BASE_URL=http://model-proxy:8081`, a dummy run token as `ANTHROPIC_AUTH_TOKEN`, model `claude-haiku-5-5`
    and `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` (5 runs, 8 requests). **Passed:** (1) a plain `http://` base URL works and
    the response streams unbuffered (a 60-line reply arrived as 15 delta events over 0.3 s); (2) the Anthropic header
    allowlist is sufficient: a run that used a tool (two model requests) completed with no error, the CLI sent only
    `anthropic-version`, `anthropic-beta`, `accept`, `accept-encoding`, `accept-language`, `content-type` and `user-agent` from the
    allowlist, and Anthropic accepted the request without the headers it drops (`anthropic-dangerous-direct-browser-access`,
    `sec-fetch-mode`, `x-app`, `x-claude-code-session-id` and the `x-stainless-*` set; inferred from the 200s, the upstream side was not
    observed); (3) the key appeared in no proxy log, CLI output, client log or `docker inspect`, client environment or CLI transcript, and
    only the auth container held it; (4) revoking the token mid-run gave a 403 ("the run this model proxy token belongs to is over")
    on the next model request, the CLI did not retry (`x-should-retry: false` is honoured) and exited with a result event.
    **Found:** Caddy needs `HTTPS_PROXY` and a CA bundle to reach an HTTPS upstream from a sandbox with its own egress proxy
    (a normal host with stock `caddy:2` uses the system CA; the CI script only used an http stub, so this path was never run);
    Caddy logs two harmless "Unnecessary header_up" warnings at start. **Still not tested:** the real Lyric `model-auth` service with
    Postgres-backed tokens and caps, the Gemini and Antigravity routes, the real harness images and entrypoints, removing
    `anthropic-beta` (whether the CLI still works without it), a 429 over-cap answer against the real CLI, a request over the body cap, and
    the CLI without `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` (its telemetry and `/api/hello` calls). This was a hand run
    reported by a child session: it was not independently re-run and its stub and steps are not committed. It found no
    CLI-side blocker for the Claude route; the glue on a Docker host with the full stack is still unproven.

- **PR 6 (selection and the opt-in flag): built.** Migration `0029_handoff_token_org_model`: `handoff_tokens.use_org_model_credentials
  boolean NOT NULL DEFAULT false`. **Naming:** the design above calls the column `org_model_credentials`; the build uses
  `use_org_model_credentials` (column and `HandoffTokenInfo.useOrgModelCredentials`) and `useOrgModelCredentials` in the mint request and in the
  token JSON, so the name says what it does. **Immutable at mint (decision Q3), enforced twice:** the service role's table-level
  `UPDATE` on `handoff_tokens` is replaced by a column-level `UPDATE (last_used_at, revoked_at)` (the only two columns the store
  ever updates), and the trigger `handoff_tokens_guard` refuses any change of the flag even by the owner role. The startup
  self-check fails if the service role holds table `UPDATE`, `DELETE` or `TRUNCATE` on the table again, or column `UPDATE` on `id`,
  `tenant_id`, `created_by`, `token_hash`, `label`, `created_at`, `expires_at` or the flag. The trigger guards the flag only (not the
  other columns) because tests and operators legitimately move `expires_at` as the owner. **Mint:** `POST /api/orgs/{id}/handoff-tokens`
  accepts `"useOrgModelCredentials": true` (owner, admin or the operator, exactly as a token without it); a missing or `false` flag mints
  the token it always did, and a non-boolean value is refused as a malformed body. The list and the mint response show the flag, and
  the `handoff_token_create` audit target gains ` model:org_proxy` only when it is set.
  **Selection (pure `CloudAgents.OrgModelSelection`, store glue `CloudAgents.OrgProxyStart`):** a run is an org-proxy run when
  its owner is a hand-off token's synthetic user, the token row (read by tenant) carries the flag and is live. Then, in order:
  an unsupported harness is `model_harness_unsupported` (only `claude`, `gemini` and `antigravity` are routed, Q6); `antigravity`
  is `model_harness_gated` unless `CLOUD_AGENTS_ORG_PROXY_ANTIGRAVITY=1`; an unset or unusable proxy base URL
  (`CLOUD_AGENTS_MODEL_PROXY_ANTHROPIC_URL` for `claude`, `..._GOOGLE_URL` for the Google harnesses) is
  `model_proxy_not_configured`; no stored key for the harness (a key stored for another harness is no key) is
  `no_model_credential`. All four are 409 and none falls back to a vault key. Then the two daily run caps
  (`checkRunCaps(tenant, user, false)`): a verdict, or a count that cannot be read (fail closed), is 429 `throttled`. Only key
  NAMES are read (`listNames`); nothing in this path decrypts a key. **`RunnerCredentials.selectCredentials` gained a `source`:**
  `org_proxy` returns names only (never a value) in every mode, drops GitHub, reserved and other harnesses' names, and the
  vault source (`""`) is unchanged. **Start (`createRunnerContainer`):** freeze gate, then the plan (and its caps), then the vault
  fetch WITHOUT any model key, then (after the repository credential is resolved) `OrgProxyStart.mintAndRecord`: the `mrt_` token
  is minted (35 minutes, bound to the session, run, harness and provider) and the grant row is recorded with `model_source =
  org_proxy` on the BASE row only (names: what was delivered plus the token's scope); if the grant cannot be recorded the token
  is revoked (`start_failed`) and the run does not start, and if the container cannot be created the run's token is revoked
  the same way. The environment then has every model variable removed and the proxy's added (`claude`: `ANTHROPIC_BASE_URL`,
  `ANTHROPIC_AUTH_TOKEN=<token>`, `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`, never `ANTHROPIC_API_KEY`; `gemini` and
  `antigravity`: `GOOGLE_GEMINI_BASE_URL`, `GEMINI_API_KEY=<token>`), and the proxy's host is appended to an existing `NO_PROXY`.
  A refusal at start is recorded as a `runner_credentials` failure with the reason of the code, never a value.
  **Early refusal at send time (Q4):** `HandoffHandlers.requestRefusal`, after its freeze checks and before the 404 for a
  missing session, asks the same plan for a send to a session of a flagged token and answers 409 (`no_model_credential`,
  `model_proxy_not_configured`, `model_harness_unsupported`, `model_harness_gated`) or 429 (`throttled`), recorded as an
  `auth_failure` (mechanism `handoff_token`; reason `no_model_credential`, `throttled` or `not_allowed`). A token without the flag
  is asked nothing beyond reading its own flag. **Error `code`:** a refusal body may now carry `"code"` beside `message` and
  `detail`: the hand-off 401s (`handoff_token_expired`, `handoff_token_revoked`, `handoff_minter_inactive`), 403s
  (`handoff_route_not_allowed`, `frozen`), 429s (`session_cap`, `throttled`, `auth_throttled`) and the four 409 codes above.
  It is added only when a code is stamped, so every other refusal is byte for byte what it was; other 401, 403 and 429
  responses do not carry a code yet. **The Antigravity switch** is the single named setting
  `CLOUD_AGENTS_ORG_PROXY_ANTIGRAVITY` (exactly `1` turns it on; off by default, so an opted-in `antigravity` run is
  refused). Turn it on only after the live check passes: the genuine Antigravity CLI, run from a real `antigravity` runner
  image with `GOOGLE_GEMINI_BASE_URL` pointing at the Google proxy listener and a run token as `GEMINI_API_KEY`, completes a
  prompt, and the proxy's log shows the request arriving with the token (and the key injected upstream). `docs/runner-credentials.md`
  ("Turning the Antigravity route on") has the steps. **Not verified here:** a real Docker host, a real provider and a real
  harness image sending its first request through the proxy; ~~whether the Claude CLI accepts a plain `http://` base URL~~
  (it does: see the live smoke result in the PR 5 build notes, 2026-12-20; the Caddy listener is plain http on the internal network); `docker/delegate-task.sh` passing the proxy variables on to a
  delegated Claude run (`pass_env` for `ANTHROPIC_BASE_URL`, `ANTHROPIC_AUTH_TOKEN`,
  `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC`; `docker/` was out of this PR's scope). Pinned by `tests/org_model_selection_tests.l`
  (pure) and `tests/org_proxy_start_tests.l` (live Postgres: the flag, its immutability, the plan matrix, mint then record, a
  failing grant revoking the token, the caps, the early 409 and 429 through the real `admitRequest`, the freeze refusal coming first,
  and a token without the flag unchanged); the `docker_manager` glue itself needs a Docker host.
- **PR 7 (frontend): built.** On the Organisations page (`frontend/src/pages/Organisations.tsx`) two panels, both for owners and
  admins of an organisation. **Organisation model keys** (`components/OrgModelKeysPanel.tsx`) lists the two storable names
  (`ANTHROPIC_API_KEY` for Claude Code, `GEMINI_API_KEY` for Antigravity) with set or not set, when and by whom, and sets,
  replaces or revokes a key (revoke asks for confirmation). The key goes through a write-only password field: labelled,
  `autocomplete="off"`, never pre-filled, cleared the moment it is submitted (a failed save needs it typed again), sent only in
  the PUT body, and held in no URL, log, toast, query cache or browser storage; the client reads only `name`, `updatedAt` and
  `updatedBy` from a listing, so a value could not be shown even if the server sent one. A plain member and a personal
  organisation see an explanation instead and make no key calls. **Hand-off tokens** (`components/HandoffTokensPanel.tsx`) did
  not exist in the frontend, so this PR adds list, create and revoke for owners and admins, with the opt-in checkbox "Use the
  organisation's model keys" (off by default; the text says it is fixed at creation and that a new token replaces it), the flag
  shown on each listed token, the secret shown once, and a help list of the refusal codes (409 `no_model_credential`,
  `model_proxy_not_configured`, `model_harness_unsupported`, `model_harness_gated`; 429 `throttled`) in plain words. Errors
  (400, 403, 404, 409, 429, 5xx, no connection) map to fixed text in `lib/modelKeys.ts`; the server's own message is never
  shown, and only a `code` on a known list is read from a body. A frontend test reads `storableNames` from
  `src/org_model_credentials/core.l` and fails if the UI's list drifts. The frontend has no lint script, so verification is
  `tsc`, the Vitest suite and the production build. No backend, migration or route changed.
  there is no moment when a token can use an organisation key without a cap. The proxy also enforces them (2.11.8).

Ordering rules, and why:

- **Caps before the opt-in flag.** The flag and the mint field arrive only in PR 6, after the caps exist (PR 4), so
- **The proxy before the opt-in flag.** PR 5 lands before PR 6, and PR 6 is the first change that points a run at the
  proxy. There is therefore no build in which an opted-in run could receive a key in its environment: the "key in the
  environment" path of the first draft is never built.
- **Review follow-ups to PRs 3 to 6 (#1465, #1467, #1468, #1470, #1471, #1473, #1474).** No migration (the latest stays
  `0029`). What changed and what did not:
  - **#1467 and #1470, first use and the caps recount.** `model-auth` now recounts the daily run caps on every request of an
    UNCLAIMED token, takes the slot, and only then claims the first use and writes the audit row (see step 6 above and the
    header of `CloudAgents.PgStore.ModelCaps`). A request refused at the slot step no longer consumes the claim (#1470), and a
    caller that dies between the claim and the recount can no longer leave a run unchecked (#1467), because the claim is no
    longer made before the recount. The cost is one cap recount per request until the first accepted request, which is one
    request in the normal case. Pinned by two live tests in `tests/model_auth_live_tests.l`.
  - **#1468, migration 0028.** `CREATE INDEX CONCURRENTLY` cannot run here: Postgres refuses it inside a transaction block and
    `CloudAgents.Pg.Migrate` applies each migration in one transaction. The plain index build takes a SHARE lock on
    `run_credential_grants` (it blocks a run's grant INSERT, not reads) for one pass over the table; the one-shot `migrate`
    service runs before the API, so this is documented (in `modelCapStatements`) rather than changed, and 0028 is not edited.
    The guard function's two variants are now pinned equal by a test: 0028's body minus the clock clauses, with the verb
    changed, is 0027's body byte for byte, and no migration may use `CONCURRENTLY`.
  - **#1465, revoke after the callback token is cleared.** The proxy already refuses a token whose session is not RUNNING on the
    token's run (`decide`: `not_running`, `wrong_run`), so a missed revoke was never a usable token, only a row that stayed
    `live` until its 35-minute expiry. The run-end and takeover paths now call `revokeEndedRunsOfSession`, which revokes every
    live token of the session whose run is NOT the session's running run, in one statement, whether or not the session update
    changed a row. **Design choice, and why:** a sweep of "all live tokens of the session" (or revoking when `n == 0`) could end a
    NEWER run's token, since a session starts its next run the moment it is IDLE; this revoke spares the running run's token in
    the same statement, so it is safe to repeat. It runs in the session owner's scope, and revokes nothing for a session its
    scope cannot see. It also runs before a new org-proxy token is minted, as a second chance. Not built: a sweep on a
    maintenance route (it would need a `SECURITY DEFINER` function and a migration, for a token the proxy refuses anyway).
    The cancel path still revokes by session (it ends the current run on purpose).
  - **#1473, vault model keys on an org-proxy run.** In `profile` and `all` mode the vault fetch now skips the names
    `withModelProxy` removes (`modelEnvNames`), so those keys are never decrypted for the run, and the recorded grant lists only
    what was delivered plus the proxy token's scope (it already did, through `grantNames`; the finding's "names a credential that
    never reached the container" was the scope, which the row's `model_source` explains).
  - **#1474, start glue and plain http.** What is feasible offline is built: the configured base URLs are validated for scheme,
    host and port (`proxyUrlProblem`, so `http://:8081` or a bad port is `model_proxy_not_configured` instead of a base URL
    handed to a harness) and the API logs one startup line saying which routes are configured and whether a URL is malformed
    (`CloudAgents.OrgProxyStart.modelProxyBanners`, a `WARNING` when one is). It says in its own words that it is a settings check,
    not a live one. `docker/delegate-task.sh` now passes the proxy variables to a same-family worker (#1476, merged). **Still not
    verified, and not claimed:** a real harness image sending its first request through the proxy, and whether the Claude CLI
    accepts a plain `http://` base URL; the `docker_manager` glue needs a Docker host. A smoke check of the real image needs
    Docker and the images, which this environment did not have, so none was added.
  - **#1471, header allowlist.** In the Caddyfile (see "Header probing" above), checked by `scripts/check-model-proxy.sh`. Validated
    here by running the real Caddyfile (Caddy 2.11.9, from caddyserver.com) against the same two stubs without Docker; the CI job
    `model-proxy` runs the full script.
- **Follow-ups, not in the first release:** a "your key was rejected" notice on the organisation page (needs something
  that records upstream statuses, 2.11.9); more providers and harnesses (each is a new `storableNames` entry, a proxy
  listener and a live check); token and cost accounting at the proxy; a narrower database role for `model-auth`.

## 5. Open questions for the author

The first review's questions 1 to 4, 6 and 7 are decisions now (see the top of this document) and question 5 is
resolved by the design. What is left:

1. **Which binary is "agy", and does the proxy serve both Google CLIs?** (Terms confirmed by the author; image and entrypoint changes built, see "Implemented" in 2.11.3. What remains is the proxy and its live check.) Investigated (section 2.11.3, evidence-marked).
   In this repository's `antigravity:base` image `agy` is a link to the Gemini CLI; the genuine Antigravity CLI is a
   separate closed binary installed from Google's own manifest, not npm. It has a documented API-key mode and a
   documented `GOOGLE_GEMINI_BASE_URL` override, and a real run against a stub showed it sending a Gemini-shaped request
   with the token in `x-goog-api-key` over plain http, so a proxy-injected key design works for it. Two things are still
   needed: **(a)** your confirmation of Google's Antigravity terms for a build-time download into the runner image (I could not read the
   terms text; the FAQ permits headless `agy -p`), and **(b)** the image and entrypoint changes listed in 2.11.3 (the
   current entrypoint's `--yolo` flag does not exist in `agy`, and its default model and key aliases are wrong for it).
   Separately, the `gemini` harness needs a fix before it works through the proxy on current Gemini CLI releases
   (`GEMINI_CLI_TRUST_WORKSPACE=true` and a pinned `selectedType`), which the earlier reading of its code missed.
   **Recommendation: route `claude` and `gemini` in the first release; ship genuine `antigravity` in the first release
   only if (a) is confirmed and its image PR and live check are done, otherwise keep an opted-in `antigravity` run refused
   (fail closed) until they are.** Do you confirm (a), and do you want `antigravity` held to the first release or allowed
   to follow it?
2. **Org-owned automation** (the old question 8, still unanswered). The `optIn` function is the extension point. Do you
   want that design (an organisation identity, organisation-owned profiles) written now, or after this lands?
   **Recommendation: after.** It changes who owns a run, which is a bigger decision than this feature, and nothing here
   blocks it.
