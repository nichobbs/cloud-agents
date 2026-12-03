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
3. **Find the installation** for the repositories' owner:
   `GET /repos/{owner}/{repo}/installation` (App JWT). 404 means the App is not installed
   on that repository: *no installation*.
4. **Mint the token**: `POST /app/installations/{id}/access_tokens` with
   `{"repositories": [<names>], "permissions": {...}}`. GitHub restricts the token to those
   repositories (a repository the installation does not cover is a 422) and to those
   permissions, and fixes the lifetime at one hour; `expires_at` is recorded.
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
| App not configured | the vault `GITHUB_TOKEN`, exactly as today (subject to the mode) |
| Configured; **no installation** for the owner (404) or the installation **does not cover** a repository (422) | the vault `GITHUB_TOKEN`, as today, with a warning in the log |
| Configured; **any other failure** (JWT rejected, 403 suspended or rate limited, 5xx, transport error, an unreadable key) | **the run is refused** with a clear error. A transient GitHub failure must never silently widen a run to the user's broad token |
| `CLOUD_AGENTS_REQUIRE_APP_TOKENS=1` | **no fallback at all**: not configured, not installed, not covered or any failure refuses the run; the user's own GitHub token never reaches a runner |

`CLOUD_AGENTS_REQUIRE_APP_TOKENS` is parsed strictly (exactly `1`). A profile that does
not grant a repository credential, and an observer, need no token and are not refused.

### D5. The grant record (fail closed)

`run_credential_grants` is **append-only** (migration `0010`; the service role holds
`INSERT` and `SELECT` only and the startup self-check refuses to serve if it can change
or remove a row, like `freeze_history` and `security_events`). One row per run:

`id`, `occurred_at`, `session_id`, `run_seq`, `tenant_id`, `user_id`, `harness`, `mode`
(`default`/`profile`/`all`/`legacy`), `credential_names` (sorted, **names only**: every
credential environment variable delivered, including `GITHUB_TOKEN` whichever way it was
sourced and the per-run `CLOUD_AGENTS_CALLBACK_TOKEN`; `repo_source` says where
`GITHUB_TOKEN` came from),
`repo_credential_source` (`app_token`/`vault`/`none`), `app_repos` (`owner/repo` list),
`app_permissions` (the requested set), `app_token_expires_at`, `installation_id`, and
`grant_digest`: the SHA-256 of a canonical JSON form of the fields above (without `id` and
`occurred_at`), so a later governed-run attestation can bind to it without trusting the
table's ordering. **No value, token, key or JWT is ever in the row.**

It is written **before the container is created**, after the credentials were resolved
and the token minted. If the row cannot be written, **the run is refused**: no credential
is delivered without a record. (An App token minted for a run that is then refused simply
expires; nothing was delivered.) The same facts go to the security events trail as
`runner_credentials` (names, source, repos and expiry; never a value).

A grant row means the credentials were *resolved and recorded for a run attempt*; if a later
step (the network policy, the container create) then fails, the row stays: the table records
what was about to be delivered, never less.

Read access: `GET /api/sessions/{id}/credential-grants` returns the rows of the session in
the tenant the request acts in: the caller's own runs, and every member's runs for an
owner or admin of the organisation. Anyone else sees an empty list (a session id from
another tenant lists nothing). It is read-only.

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

### D7. Ordering, the kill switch and egress

The order in `createRunnerContainer` stays: **freeze gate and cancel marker, then read
credentials and mint, then record the grant, then create the container.** A frozen scope
gets nothing decrypted and nothing minted.

The minting call is made **by the API process**, not by the runner, and the agent egress
policy (`restricted` squid proxy, `docs/egress-policy.md`) applies only to runner
containers. The API must be able to reach `api.github.com`; runners still need
`github.com` and `api.github.com` on the `restricted` allowlist to clone and open PRs
(they are already in `deploy/egress/allowed-domains.txt`).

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

## Where the code is

`CloudAgents.RunnerCredentials` (pure: repositories, permissions, request body, JWT claims,
modes, credential selection, the grant record and digest), `CloudAgents.GitHubApp` (RS256
signing, the `GitHubPort` seam, minting), `CloudAgents.RunnerBroker` (the decision and the
write-before-start grant record), `CloudAgents.PgStore.CredentialGrants` (migration `0010`),
`CloudAgents.CredentialGrantHandlers` (the endpoint), the call site in
`createRunnerContainer`, and `CloudAgents.Audit.ActRunnerCredentials`
(`runner_credentials`).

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

## Not verified without a real App

- That GitHub accepts the JWT this code signs, and the response shapes (fixtures follow
  GitHub's documented examples).
- That an installation token really cannot read a repository outside the session, and is
  dead after an hour (the done-when "live check").
- That the minimum permissions suffice for every harness's real workflow (clone, push, PR,
  checks) on a real repository.
- The actual rate-limit behaviour of the installation endpoints.
- The Docker-package call site (a `@test_module` cannot reach `CloudAgents.Docker`): the
  decision logic is in tested packages; the wiring is verified by reading and a build.
