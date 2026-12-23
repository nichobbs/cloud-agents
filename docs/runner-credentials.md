# Runner credentials: short-lived, repository-scoped, least privilege

Status: implemented, off until configured (the credential-mode change is on by default).
Related: `docs/credentials.md` (the vault),
`docs/egress-policy.md`, `docs/kill-switch.md`, `docs/security-events.md`,
`docs/browser-sessions.md`.

## Problem

A run's container is where a stolen credential is most likely to originate: it executes
model-chosen commands against a checked-out repository, often with network access and
prompt text that came from elsewhere. Today it receives the broadest and longest-lived
credentials the product holds.

- **Everything by default.** `createRunnerContainer` (`src/docker_manager.l`) asks
  `decryptedCredentialsForProfile`, which for a session with **no profile** and for a
  profile in **`all` mode** returns *every* credential in the user's vault, and
  `RunnerEnv.withCredentialEnvs` puts each in the container environment as plaintext.
  A run that needs one model key also receives the cloud tokens, registry tokens and
  provider keys of every other harness.
- **The repository credential is the user's own token.** `GITHUB_TOKEN` is a PAT or the
  user's GitHub OAuth token with `repo` scope: every repository the user can reach, not
  the session's repository, valid until the user revokes it.
- **No record.** Nothing says which credentials a given run received.
- **The model login's refresh token sits on the home volume**, readable by the agent
  (`CLAUDE_CREDENTIALS_JSON`, `docker/entrypoint.sh`).

## Goals

1. A run gets a GitHub credential that can read and write **only the session's
   repositories**, with the **minimum permissions** a run needs, that **expires within
   about an hour**: a GitHub App installation token minted per run by the server.
2. A session with no profile gets **only what its harness needs plus that repository
   credential**. Anything else is a deliberate grant.
3. Every run's credential grant is **recorded** before the credential is delivered, in a
   form that can later be hashed into a governed-run attestation.
4. The existing behaviour remains available, explicitly, so a deployment can adopt this
   in steps and nothing breaks silently.

## Non-goals (what this does NOT cover)

- **A compromised API process or database key.** The server holds the App private key and
  the vault; this narrows what a *run* holds, not what the *server* holds.
- **What the agent does with a credential it legitimately holds.** A run granted write
  access to a repository can push to it, including to a branch the repository's own
  rules permit. Branch protection, required reviews and the checks gate are the controls.
- **Exfiltration over an allowed network path** (the `full` policy, or an allowlisted
  host). A short-lived token limits the window; it does not stop the copy.
- **Model-provider credentials stay in the container environment** for the run (section
  "The model-provider login"), as the harness CLIs require.
- **Webhooks and the platform-held gate identity (testamur#371)** share the App but are
  not built here (see "Relation to testamur#371").
- **A GitHub App has to be registered and installed by a human.** Everything here is built
  and tested against a fake GitHub; only a real App on a real repository proves the live
  behaviour (see "Not verified").

## Threat model

| Threat | Today | After |
|---|---|---|
| A prompt-injected or malicious run reads the token from its environment or the git credential helper and keeps it | The user's token: every repo, until revoked | An installation token: the session's repos only, at most an hour |
| The same run reads the other secrets in the vault | All of them (no profile / `all`) | Only its harness's model credentials (no profile), or the profile's explicit grants |
| A token minted for one session is used on another repo | n/a | Rejected by GitHub: the token is restricted to the session's repositories |
| Someone needs to know what a run could reach | Not recorded | A `run_credential_grants` row per run: names, source, repos, expiry, mode |
| The grant is delivered, then the record fails | n/a | The run is refused: **no credential is delivered without a record** |
| A frozen user's run mints a token | gate before credentials | gate, then mint, then record, then create: unchanged order |

Assumed attacker: code running as the agent inside a runner container, able to read its
own environment, home and workspace volumes and to reach whatever its network policy
allows. Not assumed: container escape, a compromised host.

## Decisions

### D1. One GitHub App, installation tokens per run

The platform registers **one GitHub App**. Its private key lives only in the API's
configuration (`CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY` or `_B64`); it is never put in a
container, a log, a database row, an audit event or a response.

Per run, in `createRunnerContainer` after the kill-switch gate:

1. Parse the session's repositories (the main `repoUrl` plus the `EXTRA_REPOS` list) into
   `owner/repo` pairs (`CloudAgents.RunnerCredentials.planRepos`, pure).
2. Sign an **App JWT** (RS256: `iss` = App id, `iat` = now minus 60 s of clock skew, `exp`
   = now plus 9 minutes, below GitHub's 10-minute ceiling; one `System.Security.Cryptography.RSA`
   call, the same extern style as `Testamur.Attestation.RealSigner`).
3. **Find the installation of every repository**: `GET /repos/{owner}/{repo}/installation`
   (App JWT) for each one. 404 means the App is not installed on that repository (*no
   installation* for the first, *not covered* for a later one); different installation ids
   mean the repositories cannot share a token (*not covered*). Coverage is decided here,
   before any token exists.
4. **Mint the token**: `POST /app/installations/{id}/access_tokens` with
   `{"repositories": [<names>], "permissions": {...}}`. GitHub restricts the token to those
   repositories and permissions and fixes the lifetime at one hour. The response is checked:
   a token, `repository_selection: selected`, and an `expires_at` that parses, is in the
   future and at most 65 minutes ahead; anything else is a failed mint, and a token that came
   back unusable is revoked at once. A **422 is a failure, never coverage**: GitHub also answers
   422 for permissions the App does not hold, and a misconfigured App must not degrade every
   run to the user's own token. (The 422 body is not available to us: the platform's
   exception carries a message only. That is why coverage is decided by the lookups.)
5. Inject it as `GITHUB_TOKEN`, **instead of** the user's token (the entrypoints and the
   git credential helper already read `GITHUB_TOKEN`, so no runner change is needed).

Minting is **per run**, and runs are per message, so a resumed or follow-up message gets
a fresh token. Nothing is cached across runs: a token is never reused and never stored.

**Repositories in several owners.** An installation belongs to one owner, and a token
belongs to one installation. If every repository of the session is covered by one
installation, the token covers them all. If they span owners (or any repository is not on
`github.com`), the session is *not coverable*: it falls back (D4) or, under
`CLOUD_AGENTS_REQUIRE_APP_TOKENS=1`, the run is refused with a message naming the first
repository that cannot be covered. We do not mint several tokens and pick one, and we do
not give a partial token the agent would silently fail with mid-run.

**An organisation's own App.** An owner or admin can register the organisation's own GitHub App
(`POST /api/orgs/{id}/github-app`); its runs try that App first, then the platform App, then the
vault token. See `docs/tenant-github-apps.md` for the resolution order and what refuses a run.

### D2. The minimum permissions, and why

| Permission | Level | Why |
|---|---|---|
| `contents` | write | clone and fetch, push the work branch |
| `pull_requests` | write | open and update the PR the run's branch policy asks for |
| `checks` | read | read CI results for the branch (the PWA's checks panel and the agent's own "is CI green" step) |
| `metadata` | read | mandatory for every installation token |

Not requested: `workflows` (so a run cannot edit `.github/workflows/*`: GitHub rejects
such a push, which is the intended behaviour, a workflow edit is a CI-control change),
`actions`, `administration`, `issues`, `secrets`, `packages`, `deployments`, `statuses`.
The set is the same for every harness: all five harnesses clone, push and open PRs
through the same git credential helper and `gh`; none needs more. A token is
`permissions` ∩ what the App was granted at registration, so a deployment can narrow it
further by registering the App with less.

**Observers** (hidden ledger observer sessions) get **no repository credential at all**,
as today (`ObserverPolicy`); no token is minted for them.

### D3. Default credential mode: none unless granted

`CloudAgents.RunnerCredentials.selectCredentials` (pure) decides which vault credentials
reach the container, by **mode**:

| Mode | When | Vault credentials delivered |
|---|---|---|
| `default` | no profile (or a profile that resolves to none) | only the harness's model credentials (the same allowlist the observer uses, `ObserverPolicy.observerCredentialNames`), plus the repository credential of D1/D4 |
| `profile` | a profile in `selected` mode | exactly the profile's named grants. A granted `GITHUB_TOKEN` is replaced by the App token when one is in use; a profile that does not grant `GITHUB_TOKEN` gets no repository credential, as today |
| `all` | a profile in `all` mode | every vault credential (explicit opt-in), except that the user's GitHub token is replaced by the App token when one is in use |
| `legacy` | `CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION=1` | the pre-change behaviour: every credential for no profile and `all` |

- **`all` mode stays as an explicit opt-in**, labelled in the profile UI as the broadest
  choice. New profiles default to `selected` (was `all`); stored profiles keep the mode
  they have. We do not rewrite existing rows.
- "Model credentials for a harness" is an allowlist, not a denylist: a new kind of
  credential is *not* delivered by default.
- When an App token is in use, or `CLOUD_AGENTS_REQUIRE_APP_TOKENS=1`, **every credential
  that is a GitHub token under any common name** (`GITHUB_TOKEN`, `GH_TOKEN`,
  `GITHUB_PERSONAL_ACCESS_TOKEN`, `GITHUB_PAT`, `GH_ENTERPRISE_TOKEN`) is withheld from
  the vault set, so the user's own token cannot ride along under another name.
- `CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION` is parsed strictly (exactly `1`; anything
  else, including `true`, keeps the new default). The startup log states the mode.

### D4. Fallback policy

| State | Behaviour |
|---|---|
| App not configured | the vault `GITHUB_TOKEN`, exactly as today (subject to the mode); grant row `app_fallback = not_configured` |
| Configured; the App is **not installed** on the first repository (404) | the vault `GITHUB_TOKEN`, with a `WARNING` log line; `app_fallback = no_installation` |
| Configured; a later repository is **not covered** (404, or another installation), or the session spans owners or non-GitHub hosts | the vault `GITHUB_TOKEN`, with a `WARNING`; `app_fallback = repos_not_covered` |
| Configured; **any other failure**, including a **422 on the mint** (JWT rejected, 403 suspended or rate limited, 5xx, transport error, an unreadable key, missing permissions, an unusable response) | **the run is refused** with a clear error. A transient GitHub failure or a misconfigured App must never silently widen a run to the user's broad token |
| `CLOUD_AGENTS_REQUIRE_APP_TOKENS=1` | **no fallback at all**: not configured, not installed, not covered or any failure refuses the run; the user's own GitHub token never reaches a runner, **by any route**: the vault set withholds every GitHub-token name, and `request_secret` refuses them (below) |

`CLOUD_AGENTS_REQUIRE_APP_TOKENS` and `CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION` are parsed
strictly (exactly `1`). A value that is set but is not `0` or `1` (`true`, `yes`) leaves the
switch OFF and the startup log says so in a `WARNING`: a typo on the requirement fails open,
so it is called out. A profile that does not grant a repository credential, and an observer,
need no token and are not refused.

**GitHub-token names.** `isGitHubCredentialName` is case-insensitive (`-` and `.` read as
`_`) and matches an explicit list (`GITHUB_TOKEN`, `GH_TOKEN`, `GITHUB_PERSONAL_ACCESS_TOKEN`,
`GITHUB_PAT`, `GH_PAT`, `GH_ENTERPRISE_TOKEN`, `GITHUB_ENTERPRISE_TOKEN`,
`COPILOT_GITHUB_TOKEN`, `GITHUB_ACCESS_TOKEN`) and a pattern: a name that mentions GitHub
(`GITHUB` anywhere, a `GH_` prefix, a `_GH` suffix) together with TOKEN, PAT, KEY, SECRET,
CREDENTIAL, PASSWORD or AUTH. **A secret that holds a GitHub token under a name that says
nothing about GitHub cannot be recognised**: only a `selected` profile keeps such a secret out
of a run.

**`request_secret` is the other route to a credential, and it obeys the same rules.** The agent
can ask a human to release one named vault credential during a run
(`/api/sessions/{id}/callbacks/secret`). It still needs a human's approval each time, and:

- **a GitHub token, under any name above, is refused while `CLOUD_AGENTS_REQUIRE_APP_TOKENS=1`
  or an App token is in use for the run**, at request time and again at delivery (the policy
  may have changed in between); the refusal is a failed `secret_delivery` event;
- **under a `selected` profile only that profile's grants may be asked for**: the user chose a
  narrow list on purpose, so an approval click cannot widen it. This is judged from the run's
  grant row (the names it was handed), so a credential added to the vault after the run
  started is not grantable that run;
- **a run with no profile, an `all` profile or legacy injection may ask for any non-GitHub
  credential** (with the approval): this is how a default run is granted more than its model
  credentials, and the human is the control;
- **a delivered credential is recorded first**: a `run_credential_grants` row (source
  `request_secret`, the one name, the run's number, mode and harness) is written before the
  value is read; if it cannot be written the value is not returned (the one-time slot is
  consumed and the agent must ask again).

### D5. The grant record (fail closed)

`run_credential_grants` is **append-only** (migration `0010`; the service role holds
`INSERT` and `SELECT` only and the startup self-check refuses to serve if it can change
or remove a row, like `freeze_history` and `security_events`). One row per run:

`id`, `occurred_at`, `session_id`, `run_seq`, `tenant_id`, `user_id`, `harness`, `mode`
(`default`/`profile`/`all`/`legacy`), `credential_names` (sorted, **names only**: every
credential environment variable delivered, including `GITHUB_TOKEN` whichever way it was
sourced and the per-run `CLOUD_AGENTS_CALLBACK_TOKEN`; `repo_source` says where
`GITHUB_TOKEN` came from),
`repo_credential_source` (`app_token`/`platform_token`/`vault`/`none`, or `request_secret` for the row recording
a credential released through `request_secret`), `app_fallback` (why a configured App did not
give the run its token: `not_configured`, `no_installation`, `repos_not_covered`, else empty), `app_repos` (`owner/repo` list),
`app_permissions` (the requested set), `app_token_expires_at`, `installation_id`,
`model_source` (migration `0026`: empty for every row so far; `org_proxy` for a run whose container receives only a
per-run model proxy token, in which case `credential_names` is the token's **scope**, not names delivered to the container,
and no value or token is in any row; `docs/org-model-credentials.md` 2.5; nothing writes it yet; the daily run caps count the BASE rows with this source, never a `request_secret`, renewal or push row, `CloudAgents.PgStore.ModelCaps`, migration `0028`), and
`grant_digest`: the SHA-256 of a canonical JSON form of the fields above (without `id` and
`occurred_at`; `model_source` joins the form only when non-empty, so every earlier row's digest is unchanged), so a later governed-run attestation can bind to it without trusting the
table's ordering. **No value, token, key or JWT is ever in the row.**

It is written **before the container is created**, after the credentials were resolved
and the token minted. If the row cannot be written, **the run is refused**: no credential
is delivered without a record. (An App token minted for a run that is then refused simply
expires; nothing was delivered.) The same facts go to the security events trail as
`runner_credentials` (names, source, repos and expiry; never a value).

`run_seq` is the session's run number at that moment; a session not marked RUNNING (an observer
pass) records `-1`, and a run number that cannot be read refuses the run.

A grant row means the credentials were *resolved and recorded for a run attempt*; if a later
step (the network policy, the container create) then fails, the row stays: the table records
what was about to be delivered, never less.

Read access: `GET /api/sessions/{id}/credential-grants` returns the rows of the session in
the tenant the request acts in: the caller's own runs, and every member's runs for an
owner or admin of the organisation. Anyone else sees an empty list (a session id from
another tenant lists nothing). It is read-only. **It lists what each run was handed, not
everything its home volume holds**: a login file an earlier run wrote there persists (see D6).

### D6. Where the token lives in the container, and when it goes

- `GITHUB_TOKEN` is a container **environment variable**. The git credential helper the
  entrypoints configure is a shell function that reads `${GITHUB_TOKEN}` when git asks;
  the token is **not written** to `~/.git-credentials`, `~/.gitconfig` or `gh`'s config on
  the home volume (the config on the volume holds only the helper text).
- The container is removed at run end, so the environment goes with it.
- One place can write the token to disk: a Library MCP server whose env value references
  `${GITHUB_TOKEN}` (the seeded "github" server) is rendered into the session's MCP config
  on the **workspace volume**. With an App token that file holds a credential that is dead
  within the hour; with the legacy token it held the long-lived one, as before. We do not
  scrub it (the file is rewritten from the environment at every run, so a stale token is
  replaced, not accumulated).

- **The git credential helper is scoped to `github.com`** (`credential.https://github.com.helper`),
  and an unscoped `credential.helper` left in the persisted home volume by an older run is
  unset first. An unscoped helper would hand the token to any https host git contacts that
  answers 401 (a submodule URL, a redirected clone, a `git clone https://other-host/...` the
  agent runs). `scripts/check-git-credential-scope.sh` demonstrates the difference with a
  local git and a local 401 server (the unscoped helper is consulted, the scoped one is not).
  Other tools in the container (`curl`, a package manager) are not covered: the token is in the
  environment, as every harness needs, and any process the agent starts can read it.
- **Revocation.** An installation token is revoked (`DELETE /installation/token`) when the run
  ends, and when its container could not be created or started, from the run's own end path,
  where the token is still in this process's memory (it is held in a per-process table, never
  stored). A **cancel or kill-switch freeze** from outside the run stops the container, and the
  run's own end path then revokes it too; but a token whose run ended in another process, or
  across an API restart, is **not** revoked: it simply expires within the hour. An unusable
  mint response (a token that is not restricted, or with a bad expiry) is revoked immediately.
- **A run token lives about an hour and is renewed during the run (#1368).** The installation
  token is minted in `createRunnerContainer` and injected as `GITHUB_TOKEN`, together with
  `CLOUD_AGENTS_GITHUB_TOKEN_EXPIRES_AT_EPOCH` (its expiry; set for an App token only). The git
  credential helper (`docker/github-credential-helper.sh`, installed at
  `/usr/local/bin/github-credential-helper` and registered for `https://github.com` by all five
  entrypoints) is described under "Renewal" below. What is **not** covered: tools that read
  `GITHUB_TOKEN` from the environment directly (`gh`, the seeded GitHub MCP server's rendered
  config, `curl` with the variable) still hold the first token and fail with `401` after about an
  hour; only `git` over https renews. Operator-visible symptom of an exhausted or failed renewal:
  a long run whose GitHub calls fail at once about an hour in while model calls still work, with
  `cloud-agents: GitHub token renewal failed ...` or `... GitHub rejected the token of this run ...`
  in the run log. The remedy then is to send a new message (a new run, a freshly minted token).
  Overlapping runs of one session each keep their own token: the in-memory table that lets a
  run's end revoke its token is keyed per run, and logs a warning (no token) if its 2000-entry
  cap is hit, in which case that token is not revoked early and simply expires.
- **The model login persists on the home volume.** `~/.claude/.credentials.json` (a refresh
  token, from `CLAUDE_CREDENTIALS_JSON`) and the delegation caches live on the per-user,
  per-harness home volume and **outlive the run that was granted them**. A later `default` or
  `selected` run of the same user and harness can read a login that an earlier `all`, legacy or
  granted run wrote there, while its own grant row lists no such name. The grant record says what
  a run was *handed*, not everything its home volume contains. This change does not scrub the
  volume (removing a login the CLI itself maintains is not clearly safe without per-harness
  testing); use an API key (`ANTHROPIC_API_KEY`) instead of a login for untrusted prompts, and
  see the follow-up list.

### Renewal (#1368)

A run's token is renewed by the container asking the API, over the callback channel it already
has (`CLOUD_AGENTS_API_URL`, `CLOUD_AGENTS_CALLBACK_TOKEN`, the callback gateway):

`POST /api/sessions/{id}/callbacks/github-token` (no body) answers `200`
`{"token","expiresAt","expiresAtEpoch"}` with `Cache-Control: no-store`. The gateway needs no change
(it forwards every `/api/sessions/<id>/callbacks/<more>` path that is not a human `answer`/`pending`).

**What the server does, in this order, failing closed at each step**
(`RunnerBroker.renewRunTokenWith`). Steps 3 to 8 run under a **per-session renewal lease** (below), so
simultaneous requests are serialised:

1. Authenticates the callback bearer against the session (as every callback; a cleared token, as
   after a run ends, cancel or freeze, no longer authenticates: `401`).
2. `Freezes.startRefusal`: the kill-switch gate and the cancel marker (`403`; recorded as a failed
   `runner_credentials` security event with reason `frozen`).
3. The session must have a **running** run (`409 no_run` otherwise).
4. Reads the run's base grant row. If its source is not `app_token` or `platform_token` (the vault `GITHUB_TOKEN`
   fallback, or none) the answer is `409 not_renewable` whose body says the run uses the vault
   token: there is nothing to renew, the helper keeps the token in its environment.
5. `RunnerCredentials.renewalDecision`: the run's mode and grants must still permit `GITHUB_TOKEN`
   (through `selectCredentials`, the one policy every run's credentials pass: `403 not_permitted`);
   **at most 24 renewals per run** (`maxRenewalsPerRun`, about a day of hourly tokens; `403
   limit_reached`, then the token simply expires and the operator sees the 401 symptom above); and
   **only within 15 minutes of the current token's expiry** (`renewalWindowSeconds`; `429 too_early`
   with `Retry-After` = seconds until the window opens). The window is the rate limit: an agent that
   found the callback token cannot mint a token a second, only one per token lifetime. The helper
   asks 5 minutes before expiry, inside the window. The count and the current expiry come from the
   run's own grant rows, so they survive an API restart.
6. Mints a **new token restricted to exactly the repositories of the base grant** with the same
   minimum permissions (`GitHubApp.mintForRepos`; a failure is `502 mint_failed`, and never a
   fall back to the vault token). A server with no App configured answers `409 app_not_configured`.
7. Records an **append-only `run_credential_grants` row** with source `app_token_renewal` (the same
   run number, the repositories, permissions, new expiry, installation, digest; migration `0018`),
   plus a `runner_credentials` security event. **A renewal whose row cannot be written is not
   served**: the new token is revoked at GitHub and the answer is `500 grant_not_recorded`.
8. Swaps the token in the in-memory stash and **revokes the previous token**
   (`RunnerBroker.swapRunTokenWith`), so the run's end path revokes the newest one. The new token is
   always kept when the stash has room (#1416): under the run's own key when the process knows it
   (which includes a run whose token was not stashed at start because the table was full), so that
   run's end path revokes it; otherwise (after an API restart, which loses the run's key and its end
   path) under a per-session `untracked-renewal` slot that the **next renewal revokes**, so at most one
   such token is live. Both untracked cases log a line without any token (`NOTICE ... no earlier token
   stashed`, or `WARNING ... table full` when even the new token could not be kept).
   **Residual, and why:** after an API restart the previous token (minted before the restart) is
   unknown: nothing persists a token, the grant row holds only the installation and expiry, and GitHub
   revokes by token, not by installation, so it simply expires (at most about 1 hour). The last renewed
   token of such a run is also only revoked by its next renewal, never by the run's end (that end path
   died with the old process), so it too expires on its own. The exposure is bounded by one live token
   per such session (at most one extra, each at most 1 hour) and by the 24-renewal cap. Only a full
   table (2000 stashed tokens) with no run key drops a renewed token entirely, logged as above.
   **Eviction (#1430):** an entry nothing takes out (a straggler renewal after its run ended, an
   untracked slot of a session that never renews again) is dropped by the next insert once it is older
   than 2 hours, twice a token's lifetime, so its token is already refused by GitHub and revoking it
   would do nothing. The table is kept in insertion order (in memory only, tokens never logged), each
   insert first evicts the expired entries oldest first, and a swap refreshes the entry's age. A run
   token still inside the retention is never evicted, whatever else is inserted; the 2000 cap and its
   `untracked_dropped` / not-kept behaviour apply only to entries still inside it.

**Concurrency (migration `0019`, `run_renewal_leases`).** Reading the run's grant rows, deciding, minting
and recording used to be unsynchronised, so two simultaneous callbacks (a duplicated or leaked callback
token, a client retry) could both see 23 renewals or the same expiring token, both mint and both record:
past the cap, two live tokens in one window. A renewal now takes the session's lease first
(`CredentialGrants.acquireRenewalLease`: one `INSERT .. ON CONFLICT DO UPDATE .. WHERE lease_until <= now()`,
atomic on the primary key, database clock). It is a row, not a database lock or a held connection, because
the mint is two GitHub calls (15 s timeout each) that must not pin a pooled connection. A second request
waits up to 2 s (polling every 100 ms; #1417) and is then judged on the grants the first left (normally `429
too_early`, or `403 limit_reached`); if the lease is still held it is answered `429 renewal_in_progress` with
`Retry-After: 5` (the helper falls back to its environment token and backs off).
The wait is a synchronous sleep on a request thread, so it is kept short: the helper's own `flock`
serialises renewals within one container, so contention needs a leaked or duplicated callback token or
several containers of one session, and the helper treats any 429 as "retry in 30 s". An async delay or an
immediate 429 were rejected: the first needs the handler chain made async (and `await` between the lease
and the grants is the shape of lyric-lang#6249), the second turns the "waiter is judged on the grants the
first left" outcome into a spurious refusal on every harmless race. The serialisation does not depend on
the wait: the lease is atomic, a waiter that gives up never mints. The grant row and the
consumption of the lease are **one transaction** (`recordRenewalUnderLease`): a holder that overran its
60 s lease cannot record (`409 renewal_lease_lost`, its token is revoked, nothing is served). Every other
exit releases the lease, so a failed mint (`502`) leaves no row and no lease and the next legitimate renewal
is not blocked; a crashed holder's lease simply expires after 60 s. Fail-closed: no lease, no mint.

Renewal rows are not base grants: `request_secret`'s lookup of the run's grant skips them, so a
renewal never changes what the agent may ask for. No token, JWT or key is logged or stored; the
token exists in the response, the stash and the container.

**The helper (`docker/github-credential-helper.sh`)**, as `claude-user`, on git's `get`:
(1) a cached renewed token while its expiry is more than a margin away (default 300 s,
`CLOUD_AGENTS_GITHUB_TOKEN_RENEW_MARGIN_SECONDS`); (2) otherwise the environment token while *its*
expiry is more than the margin away (so no call is made in the first hour); (3) otherwise a call to the
endpoint, one at a time per container (`flock`), cached; (4) on **any** failure (no `curl`/`jq`, network,
`5xx`, `429`, an unusable answer, `409`) it falls back to `GITHUB_TOKEN`, backs off 30 s after a failure
and remembers a `409` for the run. A run with no `CLOUD_AGENTS_GITHUB_TOKEN_EXPIRES_AT_EPOCH` (the vault
token, or an API from before renewal) never calls the endpoint. On `erase` (GitHub rejected the token) it
drops the cached token and prints why; with renewal off it prints the original "not renewed" message.

**Privilege separation** (`docs/runner-isolation.md`): the helper runs as the agent's own user, which
already holds `GITHUB_TOKEN` and the callback token, so nothing it reads widens the agent's reach. The
cache is a mode-`0600` file owned by that user in a mode-`0700` directory on tmpfs (`/dev/shm`, else
`/tmp`) of the container: never the home or workspace volume, gone with the container. The helper script
is root-owned in the image. The callback token goes to `curl` on stdin, not its arguments.

Tested: `tests/runner_credentials_tests.l` (the pure decision and response), `tests/runner_renewal_tests.l`
(live Postgres: freeze, not running, vault answer, grant recorded, previous token revoked, unrecorded grant
not served, bounds, handler auth, parallel renewals at the cap and inside one window, a failed mint not
consuming a slot, a held and an expired lease), `scripts/test-github-credential-helper.sh` (the helper against
`scripts/fake-github-token-endpoint.py`, run in CI). **Not verified**: a real container renewing against a
real GitHub App over a run longer than an hour (needs a Docker host and an installed App).

### D7. Ordering, the kill switch and egress

The order in `createRunnerContainer` stays: **freeze gate and cancel marker, then read
credentials and mint, then record the grant, then create the container.** A frozen scope
gets nothing decrypted and nothing minted.

The minting call is made **by the API process**, not by the runner, and the agent egress
policy (`restricted` squid proxy, `docs/egress-policy.md`) applies only to runner
containers. The API must be able to reach `api.github.com`; runners still need
`github.com` and `api.github.com` on the `restricted` allowlist to clone and open PRs
(they are already in `deploy/egress/allowed-domains.txt`).

A freeze that lands between the mint and the container being created is caught by the check
made just before creation; the run's error path then revokes the token it had minted.

### Hand-off runs: a read-only agent token, and the end-of-run push

A session started by an `rf_` hand-off token (`docs/handoff-token.md`; its owner is the synthetic
`handoff:<token id>`, its branch `rf/<KEY>-<NUM>-<slug>`) is the one kind of run whose agent must not be able to
push at all (`docs/rangefinder-handoff.md`, decision 1). Two things make that so, and together they answer
"how is the agent kept from pushing itself" (bot issue #1434).

1. **The agent's own token is read-only.** `createRunnerContainer` mints a hand-off run's repository token with
   `HandoffPush.readOnlyPermissionsJson()`: `contents`, `pull_requests` and `checks` at `read`, `metadata` at
   `read`, no write permission of any kind, on the session's repositories only. GitHub rejects a `git push` or a
   pull request made with it, whatever tool the agent uses (the git credential helper, `gh`, an MCP server,
   `curl`). A renewal mints with the permissions the run's base grant recorded
   (`HandoffPush.renewalPermissionsJson`), so a read-only run is renewed read-only and nothing here widens a
   token; a recorded set that is not one of the two known ones narrows to read-only. Every other run keeps
   `permissionsJson()` exactly as before. The run's grant row records the permissions, so
   `GET /api/sessions/{id}/credential-grants` shows them. The vault token is no way round it: a hand-off owner
   is no user and has no vault.
2. **cloud-agents pushes, from the API side.** After a SUCCESSFUL run (never a failed, timed out or cancelled
   one) of a hand-off session, `queueHandoffPush` (`src/docker_manager.l`, called next to
   `emitRunnerCheckpoint` in both end-of-run paths) queues the push and returns; the operator-polled
   `POST /api/maintenance/drain-handoff-push` then calls `CloudAgents.HandoffPushFlow.pushAndOpenDraftPr`
   (see "The push is queued" below), which pushes the session's `rf/` branch and opens a DRAFT pull request. This is a new credential path and
   follows every rule of the existing ones:

   | Rule | Where |
   |---|---|
   | Kill switch and cancel marker, before any token exists and again once the token is minted and recorded | `Freezes.startRefusal` (which asks `Freezes.gate`, failing closed), twice |
   | The credential policy decides | `HandoffPush.pushDecision` offers `GITHUB_TOKEN` through `RunnerCredentials.selectCredentials` against the run's own base grant (mode, harness, granted names); a `selected` profile that does not grant it is refused (`not_permitted`) |
   | An App token or nothing | the run's own base grant must be `app_token` or `platform_token`, and the push token is minted with `RunnerBroker.resolveRepoCredentialWith(..., requireApp = true, ...)`: the organisation's own App, then the platform, then cloud-agents' own App (only the first when the organisation is `strictIsolation`), with the same coverage rules as a run. No App, no installation, an uncovered repository or any GitHub error refuses (`no_app_token`); the vault token is never used to push |
   | Scoped to the session's repository | the plan is the session's own repository only (`planRepos(repoUrl, "")`), which must be one the run's own token covered; GitHub is asked for `selected` repositories and the response is checked |
   | Minimum permissions | `HandoffPush.pushPermissionsJson()`: `contents: write`, `pull_requests: write`, `metadata: read`. No workflows, no administration |
   | Its own grant row, BEFORE the token is used | `CredentialGrants.record` with source **`handoff_push`** (migration `0022`, which widens the `repo_source` check): the name `GITHUB_TOKEN`, the one repository, the push permissions, the expiry and the digest, against the run. If the row cannot be written nothing is pushed and the token is revoked (`grant_not_recorded`) |
   | The token is never logged or stored | it lives in this process's memory, the push container's environment and requests to `api.github.com`; the security-trail line and the grant row name no value; the push container's log is read only for marker lines, with any echoed token removed |
   | It ends with the step | revoked at GitHub (`DELETE /installation/token`) in every outcome; at most one hour either way |
   | One per run | the queue holds one row per (tenant, session, run) (a unique key), a run whose outcome shows the push ended is refused (`already_pushed`), and a run with `maxAttempts` (4) `handoff_push` grant rows is refused (`attempts_exhausted`); a new message is a new run |

   A `handoff_push` row (like `request_secret` and `app_token_renewal` rows) is never a run's base grant
   (`RunnerCredentials.isBaseGrantSource`), so renewal and `request_secret` never read it as the run's mode.

**What is pushed, and nothing else.** Only the session's own `rf/<KEY>-<NUM>-<slug>` branch (the shape
`CloudAgents.Handoff.branchProblem` enforces at session creation; `HandoffPush.pushDecision` and
`docker/handoff-push.sh` check it again): one explicit refspec `refs/heads/<branch>:refs/heads/<branch>`, no `+`,
no `--force`, no `--all`, no `--mirror`, never the default branch. A remote branch that has moved on is reported
as `push_rejected` and left alone. Only committed work is pushed. If the agent renamed the branch, the
checked-out commits are pushed under the `rf/` name.

**Where the git work happens.** In a short-lived container of the session's own harness image, started by the API
after the run (`runPushContainer`, the `push` inspect mode, `docker/handoff-push.sh`, which every entrypoint hands
over to before anything else). It has the workspace mounted READ-ONLY, no home volume (so no model login), an
environment of only the push inputs plus the egress proxy variables, and the session's own network (a policy that
leaves no route to GitHub cannot be pushed, and says so). The docker proxy's create-body policy applies to it like
any runner container, so no endpoint, bind or network was added to `deploy/docker-proxy/policy.py`. The
workspace belongs to the agent, so the script does not trust its `.git/config`, hooks or attributes: it takes the
token into a shell variable and unsets it from the environment before it touches the agent's files; makes a fresh
bare repository (no hooks, no template, its own global config, no system config) that borrows the workspace's
objects and fetches the branch; and pushes from that clean repository to `https://github.com/<owner>/<repo>.git`
with the token as an http extraheader in the environment of the one `git push` process (never argv or a config
file). `scripts/test-handoff-push.sh` proves, against a local bare repository, that a hostile workspace's hooks,
`core.fsmonitor`, `core.sshCommand`, credential helper and `url.insteadOf` run and redirect nothing, that no
other git process sees the token, and that only the one branch is created. It needs git 2.32 or later in the image.

**The draft pull request.** After a push, the flow reads the default branch, looks for an open pull request from
the branch (one that exists is left as it is), and otherwise opens one with `"draft": true`. The body says it was
opened as a draft by cloud-agents, that the agent held a read-only token, and that nothing in it is approved or
verified. cloud-agents never marks a pull request ready, approves it or merges it; a failure to open the draft
leaves the branch pushed and opens nothing else.

**Outcome.** `PushOutcome.status` is `skipped`, `refused`, `failed`, `nothing_to_push`, `pushed_no_pr`,
`draft_opened` or `draft_exists`. Every outcome is logged and recorded in the security trail as a
`runner_credentials` event (`source:handoff_push`, the pull request number on success) and never fails the run.
Every outcome except `skipped` and a second push in the same run (`already_pushed`) is also kept in
`handoff_push_outcomes` (migration `0023`, a tenant table, append-only for the service role, written by the drain
in the same transaction that closes the queue row), and `GET /api/sessions/{id}/handoff-summary`
(`docs/handoff-token.md`) serves the newest one. When the script cannot count the commits ahead of the default
branch (#1441) the branch is still pushed, but no pull request is opened blindly: the outcome is `pushed_no_pr`,
code `ahead_unknown`.

**The hand-off branch policy (#1440).** The API sets `CLOUD_AGENTS_HANDOFF=1` in the runner environment of a
hand-off session only (a `handoff:` owner). With it, `docker/render-branch-policy.sh` renders
`docker/branch-policy-handoff.md` instead of the usual rules (stay on the checked-out `rf/` branch, commit, do not
push or open a pull request, cloud-agents does both), `docker/entrypoint-codex.sh` sends the matching prompt prefix,
and `docker/create-fallback-branch.sh` does not move a run off its `rf/` branch. The read-only token remains the
control; the policy only stops the agent wasting turns on pushes that cannot work.

**The push is queued (#1439).** The push used to run inside the end of the run, so a slow GitHub or push
container (180 s cap) delayed the run's result by up to that. Now the run end only enqueues a row
(`CloudAgents.HandoffPushDrain.enqueueRun`, a handful of milliseconds) and returns.

- **The table.** `handoff_push_queue` (migration `0024`): a tenant table with forced row-level security, one row per
  (tenant, session, run) so a run is queued at most once. The service role may INSERT and SELECT, and UPDATE
  only the state columns (`state`, `attempts`, `next_attempt_at`, `claimed_until`, `last_code`, `last_message`,
  `updated_at`, `finished_at`); it has no DELETE or TRUNCATE, and the startup self-check enforces both. A trigger is
  the state machine: `pending` -> `pushing` (attempts +1), `pushing` -> `pending` (a retry, with a later
  `next_attempt_at`), `pushing` -> `done` or `given_up`; a closed row never changes again.
- **The drain.** `POST /api/maintenance/drain-handoff-push` (operator-only maintenance route, polled by
  `deploy/maintenance.sh` every `MAINTENANCE_DRAIN_HANDOFF_PUSH_SECONDS`, default 15; both Caddyfiles already answer
  404 for `/api/maintenance*` on the public listener). It claims up to `CLOUD_AGENTS_HANDOFF_PUSH_DRAIN_LIMIT` rows
  (default 3, at most 20) through the SECURITY DEFINER function `claim_handoff_pushes` (`FOR UPDATE SKIP LOCKED`, a
  lease in `claimed_until`), then makes each push with the same flow as before, so every property of the table above
  (freeze gate before and after the mint, `selectCredentials`, the grant row before use, revoke in every outcome,
  no vault fallback, `rf/` refspec only) is unchanged. The drain holds no tenant scope across rows: each row is read
  and settled under its own tenant.
- **Attempts are counted before the token is minted.** The claim sets `pushing` and adds one to `attempts` first,
  so the bound holds even if the worker dies mid-push. At most 4 attempts; a retryable failure waits 60 s, then
  300 s, then 900 s. Retryable: `app_token_failed` (GitHub or the broker failed while minting; the broker message
  prefix `no GitHub App token for this run (` is the marker), `app_unavailable` (the tenant App could not be read),
  `superseded_waiting` (see "A newer run" below), and a plain `failed` push. Permanent: a freeze, `not_permitted`,
  `no_app_token` (no App, no installation, an uncovered repository), a bad branch, `superseded` (a newer run has
  queued its own push). When the attempts run out the row closes
  `given_up` and the outcome is recorded as `failed`/`refused` with code `attempts_exhausted`, which the hand-off
  summary already understands.
- **A newer run (#1449).** Every run of a session shares one workspace and one branch, and only a SUCCESSFUL run
  queues a push. If a follow-up message starts run N+1 before run N's push is made, the flow looks at run N+1
  (`CloudAgents.HandoffPushQueue.supersededAction`): it has a queue row of its own that is not `given_up`, so its push
  covers the branch and run N's is refused `superseded`; it is still going (`RUNNING`, `CREATED`, `CLONING`), so
  run N's push is refused `superseded_waiting`, which is retryable and mints nothing, and is decided again on
  the next attempt; it has ended with no row (it failed, was cancelled, or its queueing failed), so nothing else
  will ever push the branch (a newer row that was `given_up` counts as no row) and run N's push goes ahead, with the shared workspace as it stands (committed work
  only, which may include commits a failed run made). A push that succeeded is never repeated: the run's
  outcome row and the attempt cap still apply, and a waiting attempt mints no token and writes no grant row.
  Limit: the wait is bounded by the four attempts (60 s, 300 s, 900 s apart, about 21 minutes). If the newer run
  is still going after that, the older run's push ends as `superseded_waiting` (gave up), and the branch is
  pushed only if the newer run itself succeeds. A small race remains: a newer run that has just ended but not
  yet inserted its row reads as "no row", so run N's push may go ahead and the newer run's push is then a
  second push of the same branch (harmless, the branch is the same).
- **A success is never retried**, so a retry never mints a second token for a push that reached GitHub:
  `draft_opened`, `draft_exists`, `pushed_no_pr` and `nothing_to_push` close the row as `done`. The flow itself
  also refuses when the run's outcome already shows an ended push, and when four grant rows exist for the run.
- **An interrupted push is not retried.** A `pushing` row whose lease expired means a worker died after it may
  have minted a token and possibly pushed, so the result is unknown. The drain closes it `given_up`, recording
  `failed` with code `interrupted`, and never attempts it again. That is deliberate: a repeat could mint a second
  token for a push that already succeeded. The branch may be on GitHub regardless.
- **The summary.** While a row is open the hand-off summary reports `push.state` `pending` with `attempts`,
  `maxAttempts` and `lastCode`; it never reads as `not_recorded`. See `docs/handoff-token.md`.
- **Atomic close.** The queue row's final state and the `handoff_push_outcomes` row are written in one
  transaction, so a row never closes without an outcome (and an outcome never lands for an open row).
- **Latency.** The first push now starts at the next poll, so the branch appears up to one poll interval after the
  run (15 s by default) instead of during it. The lease (`attempt cap 300 s + 60 s`) must exceed one attempt; the
  poller's timeout (default 1800 s) covers a full drain of 3 rows.

**Not verified here.** The Docker side (`runPushContainer`, the five entrypoint hooks, the Dockerfile copies) only
runs on a Docker host, and a `@test_module` cannot reach `CloudAgents.Docker`. The script is tested on its own
against a local remote, and the decision and flow against fakes. The whole path against github.com with a real App
(does GitHub accept this permission set and extraheader form, does the squid allowlist carry the push, is the
draft honoured) is the same manual step as "Not verified without a real App". A GitHub ruleset that denies the
App everything outside `rf/*` (#1427) remains worthwhile defence in depth: an installation token limits
repositories, not branches, and cloud-agents cannot check that setting.

### The model-provider login

`CLAUDE_CREDENTIALS_JSON` carries a refresh token and is written to the user's home volume
(`~/.claude/.credentials.json`) so the CLI can refresh its own login; the agent can read
that file. Options:

| Option | What it buys | Cost / feasibility |
|---|---|---|
| Deliver only a short-lived access token | the agent never holds the refresh token | The CLI cannot renew it; a run longer than the access token's life (hours) or the next run needs the server to refresh first. Needs a server-side refresher and a write-back path that today is the CLI's own refresh. Per harness: Claude Code reads the file or `CLAUDE_CODE_OAUTH_TOKEN`; Codex and Gemini keep their own login files |
| A refresh proxy or sidecar holding the refresh token, handing the harness a token per request | the strongest: the agent never sees a refresh token | Needs the CLI to talk through a local endpoint (a base-URL override) and per-harness support; not available for the OAuth logins |
| Per-run API keys (provider keys scoped to a workspace) | revocable, scopable | Provider-side feature (Anthropic workspaces and keys); the user must provision them; not available for subscription logins |
| Today: the file on the volume | works for every harness; renewal is the CLI's own | the agent can read and exfiltrate the refresh token |

**Recommendation.** Do not strip the refresh token from the file now: removing it would
make runs fail after the access token's life unless a server-side refresher exists, and
that refresher is a larger change with its own risks (rotating refresh tokens, concurrent
runs). The sound near-term step is **API keys per workspace for users who can have them**
(already supported: `ANTHROPIC_API_KEY` is a model credential), and in the docs steer
users who run untrusted prompts to a key rather than a login. The later step is a
refresh broker in the API (the API holds the refresh token, the run gets an access token
per run, the harness is pointed at a local endpoint where it supports one). **Nothing for
this item is implemented in this change** beyond the documentation; no part of it is
clearly sound enough to ship without per-harness work we cannot test here.

### Runs that use the organisation's model key (`org_proxy`)

A run owned by a hand-off token minted with `useOrgModelCredentials` (docs/org-model-credentials.md) takes its model
access from the organisation's stored key through the model proxy, never from the vault.
`RunnerCredentials.selectCredentials` has a `source` parameter for it: `""` is the vault path, exactly as before;
`org_proxy` returns the NAMES of the harness's model credential only, never a value, in every mode (default, profile,
`all`, legacy), and drops GitHub names, reserved names and other harnesses' keys. `createRunnerContainer` then mints the
run's `mrt_` token (35 minutes, bound to the session and run) after the freeze gate and the daily-cap check
(`checkRunCaps(tenant, user, false)`, 429 `throttled`, fail closed), and records the base grant with `model_source =
org_proxy` BEFORE the container starts; a grant that cannot be recorded revokes the token (`start_failed`) and the run is
not started. The container gets the proxy's base URL and the token (`claude`: `ANTHROPIC_BASE_URL`, `ANTHROPIC_AUTH_TOKEN`,
`CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`; `gemini` and `antigravity`: `GOOGLE_GEMINI_BASE_URL`, `GEMINI_API_KEY`) and no
model key variable. A run without the flag is untouched: same names, same values, a grant row with no `model_source`.

**Turning the Antigravity route on.** The genuine Antigravity CLI is refused for an opted-in token (409
`model_harness_gated`) until `CLOUD_AGENTS_ORG_PROXY_ANTIGRAVITY=1` is set on the API (exactly `1`; any other value leaves it
off). Set it only after the live check: from a real `antigravity` runner image on the runner network, run the CLI with
`GOOGLE_GEMINI_BASE_URL` set to the Google proxy listener and a seeded run token as `GEMINI_API_KEY`; it must complete one
prompt, the proxy's access log must show the request, and the model-auth log must show the token accepted. Then set the
variable, restart the API, and mint a flagged token to confirm an `antigravity` session starts. Unset it to close the
route again at once.

## Configuration

| Variable | Meaning |
|---|---|
| `CLOUD_AGENTS_GITHUB_APP_ID` | the App's numeric id |
| `CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY` / `_B64` | the App's private key, PEM (`_B64` is the base64 of the PEM, for env files) |
| `CLOUD_AGENTS_REQUIRE_APP_TOKENS` | exactly `1`: no fallback to the user's token (D4) |
| `CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION` | exactly `1`: the old default credential injection (D3) |

The App is *configured* when the id and a key are both set and the key parses; a half
configuration is reported at startup and counts as not configured (and, with
`REQUIRE_APP_TOKENS`, refuses runs). The startup log states: App configured or not,
the fallback policy, and the credential mode.

## Compatibility and upgrade notes

- Nothing changes for a deployment that sets neither new variable, **except the
  default credential mode**, which is the point of this change.
- **What breaks on upgrade**, for sessions with no profile (or after the user switches to
  a `selected` profile): any run that relied on a *non-model* vault credential being
  present (a cloud token, a registry token, `GH_TOKEN` under another name, a provider key
  of a different harness than the session's). Fix by giving the session a profile that
  grants it, or set `CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION=1` while migrating.
- "Model credentials" are what the harness itself needs: `claude`: `ANTHROPIC_API_KEY`,
  `CLAUDE_CODE_OAUTH_TOKEN`, `CLAUDE_CREDENTIALS_JSON`; `codex`: `OPENAI_API_KEY`,
  `CODEX_API_KEY`; `gemini`: `GEMINI_API_KEY`, `GOOGLE_API_KEY`; `antigravity`:
  `ANTIGRAVITY_API_KEY`, `GEMINI_API_KEY`, `GOOGLE_API_KEY`; `opencode`: `ANTHROPIC_API_KEY`,
  `OPENAI_API_KEY`, `GOOGLE_API_KEY`, `OPENCODE_API_KEY`, `OPENCODE_ZEN_API_KEY`. **Cross-harness
  delegation** (`delegate-task`) uses more (`CODEX_AUTH_JSON`, `GEMINI_OAUTH_CREDS_JSON`,
  `DEEPSEEK_API_KEY`, `OPENROUTER_API_KEY`, `GOOGLE_GENERATIVE_AI_API_KEY`, another harness's
  key): none of these is in the default, so a session that delegates needs a `selected`
  profile granting them (or legacy injection while you migrate).
  **Organisation model proxy.** A proxied `claude` run holds `ANTHROPIC_BASE_URL`,
  `ANTHROPIC_AUTH_TOKEN` and `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` (no `ANTHROPIC_API_KEY`); a
  proxied `gemini`/`antigravity` run holds `GOOGLE_GEMINI_BASE_URL` (not Google's own) and
  `GEMINI_API_KEY`. `delegate-task` passes these to a worker of the same family only, reports its
  auth as `proxy`, prefers them over a stored login, never passes `ANTHROPIC_API_KEY` beside the
  token, and withholds the Gemini proxy token from opencode workers. `NO_PROXY` is passed as before.
- Profiles in `all` mode keep delivering everything; review them.
- Existing sessions and profiles are untouched. The vault is untouched.
- The migration only adds a table.

## Operator runbook: turning on App tokens

1. **Create the GitHub App** (GitHub → Settings → Developer settings → GitHub Apps → New).
   Name it for this deployment. Homepage URL: anything. **Webhook: disabled** (not needed
   here). Where can it be installed: *Only on this account* (or the organisations you run).
2. **Repository permissions**: *Contents: Read and write*; *Pull requests: Read and
   write*; *Checks: Read-only*; *Metadata: Read-only* (automatic). Nothing else.
3. **Generate a private key** (App settings → Private keys). A `.pem` downloads. Note the
   **App ID** at the top of the page.
4. **Install the App** on the account or organisation that owns the repositories sessions
   use, choosing *All repositories* or the specific ones. A repository the App is not
   installed on falls back to the user's token (or is refused under
   `CLOUD_AGENTS_REQUIRE_APP_TOKENS=1`).
5. **Configure the API** (compose `.env` / Coolify):
   ```
   CLOUD_AGENTS_GITHUB_APP_ID=123456
   CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY_B64=$(base64 -w0 < app-private-key.pem)
   ```
   Restart. The startup log says `GitHub App tokens: CONFIGURED`.
6. **Verify** with a throwaway session on an installed repository: its first run's
   `GET /api/sessions/{id}/credential-grants` shows `repo_credential_source: app_token`,
   the repository, the permissions and an `app_token_expires_at` an hour out. Then try a
   repository the App is *not* on: it shows `vault` (or the run is refused if you set the
   next variable).
7. **Close the fallback** once every repository you use is covered:
   `CLOUD_AGENTS_REQUIRE_APP_TOKENS=1`. From then on a run's GitHub credential is always an
   installation token and the user's own token never reaches a runner.
8. **Rotate** the App key by generating a new one, updating the variable and deleting the
   old key in GitHub; there is no state to migrate.

## Relation to testamur#371 (the platform GitHub App)

The same App identity can serve the CI gate (webhook-driven checks) and runner tokens:
the JWT signing and installation-token minting built here (`CloudAgents.GitHubApp`) are
the shared part. The webhook receiver, per-tenant installation mapping and the Testamur
service's own tokens are **not** built here; if the gate service needs the same App key,
the open decision is whether it holds the key itself (simplest, one more place the key
lives) or calls a minting endpoint on cloud-agents (one place, one more authenticated
route). This change keeps minting a library inside the API process and exposes no
endpoint for it.

## Platform-minted tokens (testamur#371, second half)

The decision above was settled the other way: the testamur platform holds a separate **runner App** and mints a run's
repository token on request (`POST /api/runner-tokens`, testamur `docs/specs/runner-tokens.md`, ADR-0044), so cloud-agents
need not hold any App key. A tenant opts in by storing a platform key of the `mint` scope
(`/api/orgs/{id}/platform-mint-key`, table `tenant_platform_mint_keys`, migration `0031`, encrypted, a `Reencrypt.targets` entry,
audit `platform_mint_key_set`/`_clear`, never returned or logged; owner or admin only), and the deployment points at the platform
with `CLOUD_AGENTS_PLATFORM_URL`.

**Built so far (the client and the key):** `CloudAgents.PlatformMint` asks the route for one token restricted to the session's
repositories and one of the platform's three fixed profiles (`run`, `read`, `push`, chosen from the permission object the
broker already computes; any other set has no profile and skips the platform). The answer is decided by the body's `error`
code, never the bare status: `404` with `not_covered` and `503` with `unavailable` (or a transport failure or timeout) let the
broker try the next source; a `404` or `503` without that exact body (a wrong address, a proxy) and every other answer
(`401`/`403` for a revoked or wrong-scope key, `429`, `502 mint_failed`, a reply that does not check out) refuse the run with a
fixed message. A `2xx` reply is checked (token, an expiry within the hour, digits for the installation, exactly the requested
repositories) and a token that will not be used is revoked at GitHub with the token itself. The real port is one bounded
synchronous POST (5 s including the body, a 64 KiB response cap, redirects off) that reports the status and body of any reply.

**Selection order** (`RunnerBroker.resolveRepoCredentialFrom`): the organisation's own App, then the platform (when the
URL is set and the organisation has a key; `https`, or `http` for loopback only), then cloud-agents' own App, then the vault token unless `requireTokens`.
An organisation with `strictIsolation` asks only its own App. A session with more than ten repositories skips the
platform, which serves no more in one token. A vault fallback that happened because the platform could not be reached is
recorded as `app_fallback = platform_unavailable`; a key that cannot be read refuses the run.

**Records and renewal.** A platform token's base grant has source `platform_token` (migration `0032`); everything that
treats `app_token` as "this run holds a per-run token" (renewal, `request_secret`, the hand-off push) treats it the same.
A platform run renews only through the platform and an App run only through an App: a renewal never changes where a
credential comes from, and one that cannot be served leaves the run its current token. The end-of-run push mints its
token in the same order as a run.

**Operating it.** `CLOUD_AGENTS_PLATFORM_URL` is read by the API only (runners never reach the platform). The startup
log says whether the platform is enabled and what happens when no source covers a run; an unusable URL is a warning.
With `requireTokens` an unreachable platform refuses the run.

**Accepted risk (spec section 7).** Outside `requireTokens`, making the platform unreachable can push a run from a per-run
token to the vault `GITHUB_TOKEN`; the mitigation is `requireTokens`, which turns the fall-through into a refusal.

## Where the code is

`CloudAgents.RunnerCredentials` (pure: repositories, permissions, request body, JWT claims,
modes, credential selection, the grant record and digest), `CloudAgents.GitHubApp` (RS256
signing, the `GitHubPort` seam, minting), `CloudAgents.RunnerBroker` (the decision and the
write-before-start grant record), `CloudAgents.PgStore.CredentialGrants` (migration `0010`),
`CloudAgents.CredentialGrantHandlers` (the endpoint), the call site in
`createRunnerContainer`, and `CloudAgents.Audit.ActRunnerCredentials`
(`runner_credentials`).

Hand-off runs add `CloudAgents.HandoffPush` (pure: permission sets, the push decision, the refspec, the
`handoff_push` grant row, the push container's environment and log, the pull request text and JSON),
`CloudAgents.HandoffPushFlow` (the ordered flow over a `GitHubPort` and a `PushRunner`), the Docker side in
`src/docker_manager.l` (`queueHandoffPush`, `runPushContainer`, `DockerPushRunner`), the queue
(`CloudAgents.HandoffPushQueue` pure rules, `CloudAgents.PgStore.HandoffPushQueue`, `CloudAgents.HandoffPushDrain`,
`CloudAgents.HandoffPushDocker`, migration `0024`), `docker/handoff-push.sh`
and migration `0022_handoff_push_grants`.

The App private key is loaded by parsing the PEM's DER in Lyric and handing .NET the XML form
(`RSA.FromXmlString`), because `RSA.ImportFromPem` takes a span that an extern binding cannot
name. PKCS#1 (`BEGIN RSA PRIVATE KEY`, what GitHub issues) and PKCS#8 are both read.

## Tests

Pure core (`CloudAgents.RunnerCredentials`): repository planning and restriction, the
permission set, the request body, JWT header and claims (iat skew, exp ≤ 10 minutes,
`iss`), mode resolution and strict parsing, per-mode credential selection (no profile
gets only model credentials; a GitHub token under any name is withheld when an App token
is used), and the grant record's canonical JSON and digest. The JWT signature is verified
against the public key in a test. The mint flow runs against a **fake GitHub** (an
injectable port) for 404, 422, 403, 401, 5xx, transport errors and rate limits, asserting
the request body restricts repositories and permissions and that no token or JWT reaches a
log line. Live Postgres: the grants table is append-only for the service role, the
endpoint's authorisation, and the fail-closed record. `runner_env` tests assert that a
no-profile run's environment contains no credential it was not granted.

Hand-off runs: `tests/handoff_push_tests.l` (offline: permission sets, the decision matrix, the refspec, the grant
row, the log parser, the container environment, the pull request JSON, the mint through a fake GitHub),
`tests/handoff_push_flow_tests.l` (live Postgres, fake GitHub and fake push container: freeze, cancel, no App,
vault and none base grants, the credential policy, revocation on every failure, the grant row existing before the
token is first used, one push per run, an existing pull request, a failed draft, and that a push row never becomes
the base grant) and `scripts/test-handoff-push.sh` (the script against a local remote).

## Follow-ups (not done here)

- Remove model-login files from the home volume that the current run's grant does not include
  (needs per-harness testing: the CLIs maintain those files themselves).
- A server-side refresh broker for the model login (see "The model-provider login").
- Revoke a run's installation token from outside its process (it is in memory only; a restart or
  another instance leaves it to expire).
- Cache installation ids per owner to save one GitHub call per repository per run.
- Restrict `request_secret` further (for example to names a profile marks as askable).

## Not verified without a real App

- That GitHub accepts the JWT this code signs, and the response shapes (fixtures follow
  GitHub's documented examples).
- That an installation token really cannot read a repository outside the session, and is
  dead after an hour (the done-when "live check").
- That the minimum permissions suffice for every harness's real workflow (clone, push, PR,
  checks) on a real repository.
- The actual rate-limit behaviour of the installation endpoints.
- The git credential scoping was verified with a local git and a local 401 server
  (`scripts/check-git-credential-scope.sh`), not inside a runner image with the real entrypoints
  (`bash -n` only) and not against github.com.
- Revocation: that `DELETE /installation/token` with a `Bearer` token behaves as documented
  (GitHub's docs show `token`/`Bearer`; only the fake was exercised).
- The Docker-package call site (a `@test_module` cannot reach `CloudAgents.Docker`): the
  decision logic is in tested packages; the wiring is verified by reading and a build.

**Per-tenant Apps and renewal.** A renewal mints through the same candidates as the start of the run, in the
same order: the organisation's own App (`tenant_github_apps`), then the platform App. Only a coverage failure
(`no_installation`, `not_covered`) moves on to the next; any other failure stops there (`502 mint_failed`), and
an organisation App that cannot be read refuses the renewal (`500 unavailable`) rather than using the platform App.
