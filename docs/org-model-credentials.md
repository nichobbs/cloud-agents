# Organisation model credentials (design)

Status: design for review. Nothing here is built. It closes the main residual in `docs/handoff-token.md` ("No vault
model credentials") so that a run started with an `rf_` hand-off token (`docs/rangefinder-handoff.md`) works end to
end. Related: `docs/runner-credentials.md`, `docs/credentials.md`, `docs/secret-rotation.md`,
`docs/tenant-github-apps.md`, `docs/kill-switch.md`, `docs/security-events.md`.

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
explicit, immutable flag saying its runs may use them. A run of a flagged token takes its model credentials from the
organisation's store instead of the (empty) personal vault, through the same `selectCredentials` filter, and the run's
grant row records the names and that the source was the organisation. Run counts per token and per organisation cap
the damage, a freeze or a revoke stops delivery, and everything is audited. Nothing is ambient: no key is delivered
unless a person stored it for the organisation and a person minted the token with the flag.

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
  two stores have different readers (the vault is read by the owner's runs and `request_secret`; this one by the run
  path only). A separate table keeps each policy simple and keeps `request_secret` from ever seeing these rows.
- **Name allowlist at write time.** A stored name must be one of the API-key names in `modelCredentialNames` across
  harnesses, and must not be `isReservedCredentialName` or `isGitHubCredentialName`. In the first build that is
  `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `CODEX_API_KEY`, `GEMINI_API_KEY`, `GOOGLE_API_KEY`, `OPENCODE_API_KEY`,
  `OPENCODE_ZEN_API_KEY` and `ANTIGRAVITY_API_KEY`. **Subscription logins are refused**: `CLAUDE_CODE_OAUTH_TOKEN`
  and `CLAUDE_CREDENTIALS_JSON` are one person's login (a refresh token the CLI rewrites and the agent can read from
  the home volume, `docs/runner-credentials.md` "The model-provider login"); they must not become shared
  organisation automation credentials. The allowlist lives in one pure function
  (`CloudAgents.OrgModelCredentials.storableNames`) derived from `modelCredentialNames`, so a new harness name is added
  in one place.
- **Size.** Value 1 to 4096 characters, trimmed; at most 8 names per organisation.
- **Reencrypt.** Add a `Target(name = "tenant_model_credentials", table = "tenant_model_credentials", kind = "tenant",
  ownerCol = "tenant_id", keyCol = "name", valueCol = "value_encrypted")` to `CloudAgents.PgStore.Reencrypt.targets`.
  `keyCol` is `name` because, unlike the one-row-per-tenant targets, a tenant has several rows and the pass pages by
  key. The existing schema-enumeration test (`tests/reencrypt_live_tests.l`, which lists every `*encrypted*` column)
  fails until the target is added, which is the rule in `docs/secret-rotation.md`.
- **Never read back.** No route returns a value, a prefix, a suffix or a hash. The listing returns name, `updatedAt`
  and `updatedBy`.

### 2.3 Who may set, rotate and revoke

Only an **active owner or admin of the organisation**, through a new `requireModelCredentialManager(callerId,
tenantId)` in `src/pgstore/orgs.l`, a copy of `requireGithubAppManager` (non-member: not found; plain member:
forbidden). The operator token is **not** accepted: the operator already controls the deployment, but an
organisation's model key is the organisation's to hold, and an actor label of `operator` would make the audit trail
say nothing about whose key it is. (This differs from hand-off token minting, which the operator may do; see open
question 1.) A personal tenant is not an organisation: the routes answer not found there, so a user's own key stays in
their vault.

Routes, in `src/handlers/orgs.l` beside the GitHub App routes and registered in `src/main.l`:

| Route | Effect |
|---|---|
| `GET /api/orgs/{id}/model-credentials` | list (name, `updatedAt`, `updatedBy`); owner or admin |
| `PUT /api/orgs/{id}/model-credentials/{name}` | set or replace one value (`{"value": "..."}`), one atomic upsert; this is rotation |
| `DELETE /api/orgs/{id}/model-credentials/{name}` | revoke one name (delete the row) |

The request body is never echoed or logged. Set and revoke are **not** blocked by a freeze: a revoke is itself a brake,
and storing a value delivers nothing (delivery is gated, 2.6).

### 2.4 How a run selects them (explicit opt-in, never ambient)

Two things must both be true, and both are explicit human acts:

1. **The organisation stored a key** for a name the run's harness reads.
2. **The token was minted with `useOrgModelCredentials: true`.** This is a new column on `handoff_tokens`,
   `org_model_credentials boolean NOT NULL DEFAULT false`, set only at mint time by the owner or admin and **immutable**:
   the mint response and the listing show it, and no route changes it. To change it, mint a new token and revoke the
   old one. Existing tokens and every token minted without the field keep today's behaviour (no model credential).
   The service role's `UPDATE` on `handoff_tokens` is narrowed by the same migration to the two columns the code
   updates (`last_used_at`, `revoked_at`), so a bug or injected statement cannot flip the flag. The build PR extends the
   startup self-check to enforce it, as it does for the append-only tables, and confirms those are the only updated
   columns.

At run time, in `createRunnerContainer`, **after** the first `startRefusal` and in place of the personal-vault read:

- A pure function `CloudAgents.OrgModelCredentials.optIn(ownerUserId, tokenRow)` decides eligibility: the owner is
  `isHandoffUserId`, the token row exists in the same tenant, `org_model_credentials` is true, and the token is not
  revoked or expired (database clock). Anything else is not eligible and the run proceeds exactly as today. This is the
  single place a later org-owned automation identity adds its own opt-in; it is why the storage is per organisation and
  not per token.
- An eligible run reads `decryptedTenantModelCredentials(routeScope, modelCredentialNames(harness))` instead of
  `decryptedCredentialsByName(userScope(userId), ...)`. Only the names the harness reads are decrypted; the other
  stored names are not touched.
- The names and values then go through **`selectCredentials`**, with one new parameter `source` (`"vault"` or `"org"`).
  `credentialAllowed` gets a first rule: when `source == "org"`, allow only a name in `modelCredentialNames(harness)`
  that is on the storable list, **in every mode** (so `legacy` mode cannot widen it), and never a GitHub name. The
  repository credential is unchanged: it still comes from the App token via `resolveRepoCredentialWith`, and an
  eligible run's vault read for `GITHUB_TOKEN` is skipped (a hand-off owner has no vault anyway).
- `request_secret` and renewal cannot deliver these names, because they read the base grant's granted names and the
  user's vault, and the organisation store is not reachable from either.

**What a profile may grant: nothing, in this build.** A profile lives in the owner's personal tenant
(`Library.getProfile(profileId, credScope)`), its `selected` grants name that user's vault credentials, and a token
cannot set one. An organisation credential is therefore not grantable by name from a profile, so a profile cannot widen
or narrow it. If org-owned automation later needs profiles, the right shape is an organisation-owned profile with its
own `org_model_credentials` flag, designed with that feature, not a hole punched in personal profiles now.

### 2.5 The grant row

Migration `0026` adds `model_source text NOT NULL DEFAULT '' CHECK (model_source IN ('', 'org'))` to
`run_credential_grants` (privileges unchanged: INSERT and SELECT only; the column list asserted in
`tests/credential_grants_tests.l` is updated). `GrantRecord` gets `modelSource`, and `credential_names` lists the
delivered names (for example `ANTHROPIC_API_KEY`) exactly as it does for vault credentials. The digest stays
comparable: `canonicalGrantJson` appends `,"modelSource":...` **only when it is non-empty**, so every existing row's
digest recomputes byte for byte. `mode` stays `default`. The hand-off summary's `credentialGrants` and
`GET /api/sessions/{id}/credential-grants` show `modelSource`; neither ever shows a value. The security event
`runner_credentials` target gains `;model:org`. The row is written by the same `recordRunGrant`, after the freeze gate
and before the container exists, so the existing rule holds: no grant row, no run. `isBaseGrantSource` is unchanged
(the new field is on a base row, not a new source).

### 2.6 Freeze and kill switch

- **Delivery is gated by the existing choke point.** The org store is read only after the first `Freezes.startRefusal`
  (which asks `Freezes.gate(tenant, user)` and fails closed), and the second and third `startRefusal` calls still wrap
  the grant record and the container create. No new path starts a run, so no new gate is needed; a test pins that the
  org read is not reachable before the gate (the same style as the existing "a frozen scope decrypts nothing" tests).
- **Admission.** `POST /api/sessions/{id}/messages` already asks `Freezes.gate` for the token's synthetic owner and
  its minter. An organisation freeze stops everything; a global freeze too.
- **A user-scope freeze on the minter** already blocks new runs at admission (`docs/handoff-token.md`). The org keys
  belong to the organisation, not the minter, so nothing further is needed.
- **Running containers** hold the key in their environment; the freeze sweep stops them as it stops any run of the
  tenant. A freeze does not unlearn a key an agent already read. The brake for that is the next bullet.
- **Revoke is the key brake.** Deleting the stored name stops delivery to every later run at once. Because the value
  was already in a container's environment, an operator treating a suspected leak must also revoke the key at the
  provider. The doc and the UI say so. Provider-side limits are the only control that stops spend by a key an agent
  has exfiltrated.

### 2.7 Spend and abuse limits

cloud-agents cannot meter tokens, so the caps count **runs**, from `run_credential_grants` (append-only, so a count
cannot be shrunk by deleting sessions, and it needs no new counter table):

| Cap | Default | Setting | Counted from | On reaching it |
|---|---|---|---|---|
| Runs per hand-off token per 24 hours | 200 | `CLOUDAGENTS_HANDOFF_MAX_RUNS_PER_TOKEN_PER_DAY` (1 to 5000, else 200) | base grant rows with `user_id = handoff:<id>` and `model_source = 'org'`, `occurred_at` in the last 24 hours | `POST .../messages` answers 429 and records `auth_failure`, mechanism `handoff_token`, reason `throttled`; the run path refuses with the same message if a send raced past |
| Org-keyed runs per organisation per 24 hours | 500 | `CLOUDAGENTS_ORG_MODEL_MAX_RUNS_PER_ORG_PER_DAY` (1 to 20000, else 500) | base grant rows with `tenant_id` and `model_source = 'org'` | the same, with reason `throttled` and a message naming the organisation cap |

Both are **soft** like the existing session cap: the count and the run are separate statements, so a burst can
overshoot by the number in flight. The freeze switch and revocation stay the hard brakes. They sit beside the existing
cap of 100 sessions created per token per day, which does not limit messages. Base rows only: the count excludes
`request_secret`, `app_token_renewal` and `handoff_push` rows (`isBaseGrantSource`). One index,
`run_credential_grants (tenant_id, user_id, occurred_at)`, makes the count cheap (migration `0027`).

Further controls: the key is delivered only for the harness's own names; the run keeps default-deny egress (`restricted`
unless a profile says `full`, and a token cannot set a profile), so the key can reach only the allowlisted
destinations; and the UI tells the person storing a key to create a **dedicated key with a provider-side spend limit**
for cloud-agents, because that is the only real money cap. The caps above are a runaway-loop brake, not a budget.

### 2.8 Audit (`security_events`)

Extend `CloudAgents.Audit.Action`, its `actionName` and `allActions` (the closed set; `docs/security-events.md`):

| Action | When | Target |
|---|---|---|
| `org_model_credential_set` | a value stored or replaced | `org:<id> name:<NAME>` (never a value, prefix or hash) |
| `org_model_credential_revoke` | a name deleted | `org:<id> name:<NAME>` |

Refusals (a plain member, a bad name, an over-size value) are recorded as failures of the same actions, like the
hand-off token routes. Delivery is already audited by `runner_credentials` (names, source, digest) with `;model:org`
added. Run refusals for a missing, unreadable or capped key are recorded as `runner_credentials` failures with new
`Reason` values `no_model_credential`, `model_credential_unreadable` and `throttled` (already present). Tests assert
that no stored event, log line or response contains the value or its first 12 characters, as the hand-off token tests
do.

### 2.9 Secret-rotation inventory entry

Add to the table in `docs/secret-rotation.md` (when the feature is built, not now):

| Secret | Owner | Where it lives | TTL | Rotation (running stack) | Blast radius if leaked | Automated / manual |
|---|---|---|---|---|---|---|
| Organisation model credentials (`tenant_model_credentials`) | org owner / admin | database, encrypted under `ENCRYPTION_KEY`; set with `PUT /api/orgs/{id}/model-credentials/{name}` | until the owner rotates it | `PUT` the new value (replaces the old atomically), wait for runs in flight (their container holds the old value), then revoke the old key at the provider, runbook J | the provider account's quota for that key, for any run of the organisation's opted-in tokens; a leak from inside a run is bounded only by the provider-side limit on the key | at-rest key covered by `--reencrypt`; the key itself is rotated by the owner: manual |

Runbook J: (1) create a new key at the provider with its own spend limit; (2) `PUT` it; (3) after the longest run in
flight has finished, delete the old key at the provider; (4) check `runner_credentials` events for the grant
digests changing. Overlap is the provider's (two keys live at once) and the data model's (the next run reads the new
value).

### 2.10 Failure modes

| State | Behaviour |
|---|---|
| Token opted in, **no stored name** for the harness | The send is refused at admission with **409** `no_model_credential` (a cheap existence check, no decryption), so the integrator learns before a run is queued. If it races past (the key was deleted in between), the run is refused at start with the same message and a `runner_credentials` failure. It never runs with no key and never falls back to anything else. |
| Key **revoked** (deleted) while a run is in flight | That run continues with the value it already holds. The next send is refused as above. |
| Key **rotated** | The next run reads the new value. An in-flight run keeps the old one, so keep the old key valid at the provider until it ends. |
| Stored value **unreadable** (`ENCRYPTION_KEY` rotated without the previous key, tampered blob) | The run is refused with a message naming the organisation store and `--reencrypt`. Unlike the vault, which skips one bad row with a warning, an unreadable organisation key must not become a run that silently has no key. |
| Provider **rejects** the key (revoked or over its own limit) | The agent fails inside the run; cloud-agents cannot see why. The run's own output and the ledger show it. (Open question 5.) |
| Token not opted in | Today's behaviour exactly: no model credential, and the run fails inside the harness. A mint response and the docs say so. |
| Token revoked or expired, or minter no longer owner or admin | Admission refuses (401), so no run starts; the eligibility check repeats at run start for a queued send. |
| Both caps unreadable or the count query fails | Fail closed: refuse the run, as the freeze gate does. |
| Key stored for another harness only (for example `OPENAI_API_KEY` and a `claude` session) | Treated as "no stored name for the harness": 409. |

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
8. **A model proxy that keeps the key out of the container.** Stronger than an environment variable, and the right
   later hardening (it is the same idea as the "refresh broker" in `docs/runner-credentials.md`), but it needs a
   per-harness base-URL override that not every harness supports, and a new always-on service. Deferred, not
   rejected; the provider-side spend limit covers the gap until then.

## 4. Build plan

Small PRs, each shippable on its own and behaviour-neutral until the last. Migration numbers are the next free ones at
the time of writing (`latestVersion` is `0024_handoff_push_queue`); take the next free number if another lands first.

1. **Pure core and storage** (migration `0025_tenant_model_credentials`). `CloudAgents.OrgModelCredentials` (pure:
   `storableNames`, `validateName`, `validateValue`, the cap constants, `optIn`), table, `CloudAgents.PgStore.TenantModelCredentials`
   (put, delete, list, decrypt by names), the `Reencrypt.targets` entry. Tests: offline (name allowlist rejects login
   blobs, reserved and GitHub names; size limits); live Postgres (RLS: another tenant sees nothing; the value is
   ciphertext at rest; replace is atomic; `--reencrypt` rewrites it and the schema-enumeration test passes; unreadable
   blob reports, not throws).
2. **Management routes and audit.** `requireModelCredentialManager`, the three routes, the two audit actions and
   `Reason` values. Tests: owner and admin can set, plain member forbidden, non-member not found, operator token
   refused, personal tenant not found; no value in any response, event or log line; set and revoke work during a
   freeze; `allActions` and `parseAction` cover the new actions.
3. **Grant record** (migration `0026_grant_model_source`). `modelSource` on `GrantRecord`, `canonicalGrantJson` only
   when non-empty, store, `credential-grants` and hand-off summary JSON, the `runner_credentials` target. Tests: an old
   row's digest recomputes unchanged; the column list test; summary shows `modelSource` and never a value.
4. **Caps** (migration `0027_grant_counts_index`). Counting queries, the two settings parsers (strict, like
   `maxSessionsPerDayFrom`), the pure `capReached`. Not wired to any route yet. Tests: offline parsers and boundary;
   live counts exclude `request_secret`, `app_token_renewal` and `handoff_push` rows and rows older than 24 hours.
5. **Selection and the opt-in** (migration `0028_handoff_token_org_model`). The `org_model_credentials` column and the
   narrowed `UPDATE` grant on `handoff_tokens`, `useOrgModelCredentials` on the mint request and listing, the `source`
   parameter of `selectCredentials` and the `credentialAllowed` rule, the `createRunnerContainer` branch (after the
   gate), the 409 at admission, the cap checks, the refusals. Tests: offline (`selectCredentials` with `source = "org"`
   drops everything off the harness's list in every mode including `legacy`, drops GitHub names, keeps order; the
   eligibility function for each owner and token state); live (an opted-in token's run gets exactly the stored names
   for its harness and the grant row says so; a non-opted token and an ordinary user are unchanged; no key gives 409
   and a start refusal; a frozen organisation reads and decrypts nothing; a revoked token reads nothing; the flag
   cannot be updated through the service role; `request_secret` cannot return an organisation name; another
   organisation's key is never read).
6. **Frontend and docs.** An organisation settings panel (store, replace, revoke, with the provider-limit warning), the
   mint checkbox, the `docs/handoff-token.md` residual rewritten, the `docs/secret-rotation.md` inventory row and
   runbook J, and `docs/runner-credentials.md` D3 (a new source) updated. The Docker-side live check (a real run with a
   stored key and a real harness, an exhausted cap, a revoke between two sends) is the same manual step as the rest of
   this arc and needs a Docker host.

The opt-in column and the mint field arrive only in PR 5, after the caps exist, so there is no moment when a token can
spend an organisation key without a cap.

## 5. Open questions for the author

1. **Operator token for keys.** I recommend owners and admins only, so the audit trail names a person. Should the
   operator be able to set an organisation key (for example to bootstrap a new organisation) the way it can mint
   hand-off tokens?
2. **Cap numbers.** Are 200 runs per token and 500 per organisation per day the right starting values for Rangefinder's
   expected use? They count runs, not money.
3. **Opt-in immutability.** I recommend the flag is fixed at mint (mint a new token to change it). Is a later toggle
   worth the extra audited route and the risk of flipping on a live token?
4. **Refuse early.** I recommend a 409 at send time when no key is stored. Would you rather accept the send and let the
   run fail, so Rangefinder sees one uniform failure path?
5. **Provider rejection.** cloud-agents cannot tell a run failed because the key was rejected or exhausted. Is that
   acceptable for the first build, or should the runner surface a recognisable provider-authentication failure so an
   owner sees "your key was rejected" on the organisation page? (The structured stream may carry usage and cost data;
   I have not verified that against the harnesses, and it would also be the route to a real money cap.)
6. **Which harnesses** does Rangefinder need first? The design stores any harness's API key name; the first build and
   its live check could cover `claude` and `codex` only.
7. **Model proxy.** Is the key being readable by the agent (as every environment credential is) acceptable for the
   hand-off use case given a provider-side limit and `restricted` egress, or should the proxy in alternative 8 come
   before the first release?
8. **Org-owned automation.** The `optIn` function is the extension point. Do you want that design (an organisation
   identity, organisation-owned profiles) written now, or after this lands?
