# Agent Instructions

This is the canonical file — keep everything here, don't fork the content
into `CLAUDE.md` too. `CLAUDE.md` is a one-line pointer to this file (not a
symlink: symlinks aren't resolved by GitHub's raw-file/contents-API
endpoints or by checkouts without symlink support, so a symlinked
`CLAUDE.md` can silently serve the literal text "AGENTS.md" instead of real
content). This fixes the drift that happened before: `AGENTS.md` was a
separate copy of `CLAUDE.md` and silently fell out of sync when only one
got edited.

## What this repo is

A Lyric application. Lyric is a safety-oriented language targeting .NET 11 (primary) and JVM (Java 21). Syntax is Kotlin/C#/TypeScript-adjacent. It is not TypeScript or Kotlin — read the docs before writing code.

## Installing the Lyric compiler (if `lyric` isn't on PATH)

In a fresh agent session the `lyric` CLI usually isn't installed yet. Install it with:

```sh
curl -fsSL https://raw.githubusercontent.com/nichobbs/lyric-lang/main/scripts/install.sh | sh
```

or, for a pinned version, download the release tarball directly (adjust the version):

```sh
curl -fsSL -o lyric.tar.gz https://github.com/nichobbs/lyric-lang/releases/download/v0.4.33/lyric-0.4.33-linux-x64.tar.gz
```

**In a Claude Code remote/cloud session**, both of the above go through the session's
GitHub egress proxy, which blocks direct downloads from `github.com/nichobbs/lyric-lang`
release assets (`api.github.com`/`github.com` requests for a repo return 403 "GitHub
access to this repository is not enabled for this session") until that repo is added to
the session's scope — `raw.githubusercontent.com` fetches (e.g. the installer script
itself) are not gated the same way, but the release-asset download inside the script
still is. Add the repo first with the `add_repo` tool (owner `nichobbs`, repo
`lyric-lang`) before running the installer or curling a release tarball. If `add_repo`
(or any other `claude-code-remote`-server tool) fails with "MCP tool call requires
approval" even after the user approves, that's a session-level connection issue with
that MCP server, not a real permission denial — retrying the same call won't fix it;
ask the user to grant access via the Claude GitHub settings UI (claude.ai admin
settings) instead of continuing to retry the tool call.

## Toolchain policy: always the latest

The Lyric compiler is never pinned: CI, `deploy/api.Dockerfile` and `docker/Dockerfile` resolve the latest
lyric-lang release at build time, and the NuGet libraries in `lyric.toml` / `shim/lyric.toml` float (`"*"`) in
lockstep with it. `MIN_LYRIC_VERSION` is only the floor the source needs (builds fail if the resolved compiler is
below it); `--build-arg LYRIC_VERSION=X.Y.Z` still reproduces an old build. `Lyric.Db` takes a `SqlText`: use
`Db.sql("...")` for statements (checked: one well-formed statement, `@pN` placeholders only) and
`Db.unsafeRawSql(...)` only for fixed text `Db.sql` rejects (migration DDL), with a comment saying why. Never
name a parameter or local `sql`: it shadows the qualified `Db.sql(...)` call and fails at runtime with a
`System.String` to `Func` cast error, not at compile time.

## Build and run

```sh
lyric restore        # fetch [nuget] dependencies (run before build/test)
lyric build          # compile (discovers lyric.toml from any subdir)
lyric run            # build + execute
lyric test           # run all @test_module files
lyric fmt --write    # format in place (opinionated, no config)
lyric lint           # style checks
lyric check          # type-check without emitting artifacts
lyric prove          # SMT verification on @proof_required packages
```

All commands discover `lyric.toml` by walking up from the working directory. No arguments needed from any subdir.

**`lyric run` finally works against this real project as of v0.4.17 — all
seven upstream bugs found in sequence are now fixed, as of v0.4.19.** Not
specific to this project. Bug 1 (`buildProject` crash,
[lyric-lang#4925](https://github.com/nichobbs/lyric-lang/issues/4925)) is
fixed in [v0.4.11](https://github.com/nichobbs/lyric-lang/releases/tag/v0.4.11);
bug 2 (`Std.Core`'s `Option`/`Result`/`Some`/`None`/`Ok`/`Err` never
resolving, [lyric-lang#4980](https://github.com/nichobbs/lyric-lang/issues/4980))
is fixed in [v0.4.12](https://github.com/nichobbs/lyric-lang/releases/tag/v0.4.12);
bug 3 (NuGet-restored zero-arg functions rejected,
[lyric-lang#5004](https://github.com/nichobbs/lyric-lang/issues/5004)) is
fixed in [v0.4.14](https://github.com/nichobbs/lyric-lang/releases/tag/v0.4.14)
— **and with those fixed, the full project (all 12 packages) builds
successfully, and `scripts/verify.sh` genuinely passes**, both for the
first time. Bug 4 (NuGet dependency DLLs not copied to the output
directory,
[lyric-lang#5066](https://github.com/nichobbs/lyric-lang/issues/5066)) is
fixed in [v0.4.15](https://github.com/nichobbs/lyric-lang/releases/tag/v0.4.15);
bug 5 (wrong cross-package field/method metadata tokens — an `async func`
awaiting an unqualified call into a *later*-declared package, this
project's `CloudAgents.Docker` → `Lyric.Docker`, corrupted token
bookkeeping for every package in between,
[lyric-lang#5177](https://github.com/nichobbs/lyric-lang/issues/5177)) is
fixed in [v0.4.17](https://github.com/nichobbs/lyric-lang/releases/tag/v0.4.17)
— **`scripts/run-api.sh`/`lyric run` now actually starts the API server**,
for the first time in this project's history. At that point it could not
yet survive or correctly answer a real HTTP request — two root-caused
`Lyric.Web` gaps. **Both are now fixed as of the `Lyric.Web` 0.4.26 pin**
(real request dispatch + header access), and `src/main.l` was migrated to
the resulting `Handler`/`Middleware` model, wiring in auth enforcement.
**Genuinely confirmed end-to-end as of 2026-07-15** (not just compiling):
a real running server answered real `curl` requests correctly, and a real
session creation spawned a real Docker container that cloned a real repo
and streamed real output back — see `docs/BUILD.md` "Dependencies" /
"Net effect" for the full verification, including two `Lyric.Docker`
bugs found and fixed along the way (the automated end-to-end test that
nichobbs/cloud-agents#354 asked for still doesn't exist, but the behavior it
was concerned about is now independently confirmed by manual live
verification). Bug 6
(`slice[T].append(x)` — the compiler's own documented idiom for building up
a slice — threw `"unsupported method 'append'"` at runtime unconditionally,
builds fine, failed only when actually called,
[lyric-lang#5244](https://github.com/nichobbs/lyric-lang/issues/5244)) is
fixed in [v0.4.18](https://github.com/nichobbs/lyric-lang/releases/tag/v0.4.18).
Bug 7 (found while diagnosing the one test case bug 6's fix didn't clear —
a package-scope (top-level) `val` with no explicit type annotation,
initialized to a string literal, crashed `.length` at runtime with
`System.InvalidCastException: Unable to cast object of type 'System.String'
to type 'System.Collections.IList'` — same-package, unqualified, no
cross-package reference needed; root-caused to
`lyric-compiler/msil/codegen.l`'s package-level val/const pre-scan
defaulting an untyped declaration's MSIL type to `MObject` instead of
inferring it from the initializer; filed as
[lyric-lang#5298](https://github.com/nichobbs/lyric-lang/issues/5298); not
a regression, not specific to this project, and distinct from
[lyric-lang#5258](https://github.com/nichobbs/lyric-lang/issues/5258), a
related but different MSIL bug about *cross*-package qualified `pub val`
access) is **fixed in [v0.4.19](https://github.com/nichobbs/lyric-lang/releases/tag/v0.4.19)**.
Bug 8 (a local `val` bound before one `await` silently losing its value if
read again after a SECOND, different-callee `await` in the same async
function — no exception, no diagnostic — found while root-causing a
recurring production crash) was filed as
[lyric-lang#6249](https://github.com/nichobbs/lyric-lang/issues/6249),
**open as of v0.4.35** but **fixed upstream as of v0.7.3** (confirmed by
re-running the fixed version of `./scripts/repro-compiler-bug.sh` check 8
directly against a freshly-installed 0.7.3; this project now floats to the latest release,
which also has the fix).
It never blocked build/run/test, and needed a source-level workaround —
see `src/docker_manager.l`'s doc comments for the `runSessionMessageAsync`/
`waitForContainer` pattern. That workaround has **not** been reverted yet
(a separate decision from re-verifying this doc) — `docs/lyric/gotchas.md`
no longer documents this bug since it's fixed on the version this project
now pins, but the workaround itself is cheap and still correct, so it's
been left in place pending a deliberate follow-up.
Run `./scripts/repro-compiler-bug.sh` to check which bugs your compiler
still has before assuming a local failure needs a local fix. See
`docs/BUILD.md` "Compiler notes" for full detail.

**`lyric test` runs (as of v0.4.15) and fully passes as of v0.4.19 — every
suite in `lyric.toml`'s `[project.tests]` (the authoritative roster; counts
here would go stale as suites are added).** It no longer crashes as of
v0.4.11 (that was bug 1 above, which also hit this entry point), no longer
fails every test outright on a missing `Lyric.Stdlib.dll` as of v0.4.15
(the same underlying fix as bug 4), no longer fails on cross-package field
corruption as of v0.4.17 (bug 5), no longer fails on `slice[T].append()`
as of v0.4.18 (bug 6), and no longer fails on the top-level untyped
`val`'s `.length` as of v0.4.19 (bug 7 — the previously-failing `Test
Handler createSession validation` case read a top-level `val httpsPrefix =
"https://"` via `.length`, exactly bug 7's trigger).
`./scripts/verify.sh` also still genuinely passes. The live-database
suites run against Postgres (set `LYRIC_CONFIG_DB_CONNECTION_URL` and
`CLOUD_AGENTS_MIGRATE_DATABASE_URL`; `CLOUD_AGENTS_REQUIRE_LIVE_PG=1` makes a
missing database fail instead of skip) — see `docs/BUILD.md` "Running tests". More runtime gotchas found since
(broken `Instant.now()`, `unwrapResult`-family methods, qualified record
construction) are catalogued in `docs/lyric/gotchas.md` — read it before
writing runtime-executed code.

## Lyric 0.7.16 and .NET 11

The repo builds, tests and packages on Lyric 0.7.16 with .NET 11 (CI, the
Dockerfiles and `dist/CloudAgents.Native` all target .NET 11). 0.7.16 turned on
a strict internal check (`I0002`, "the builder has no case for a call the
checker did not resolve") that rejects valid code earlier releases accepted.
`MIN_LYRIC_VERSION` is 0.7.16: the NuGet libraries float (`"*"`) and now resolve to a release
that supports `net11.0` only, so an older compiler (which restores for `net10.0`) fails restore with
`NU1202` before it reaches the source. The source itself still builds on older compilers when the
libraries are pinned.

Two patterns to avoid:

- **Constructing a record through a type alias.** `CloudAgents.Pg` re-exports
  `TenantScope`/`UserScope` as aliases; `CloudAgents.Pg.TenantScope(...)` (or a
  bare `TenantScope(...)` resolved through that alias) fails. Construct with the
  declaring package: `CloudAgents.Scope.TenantScope(...)`, importing it
  selectively (`import CloudAgents.Scope.{TenantScope}`) so the bare name stays
  unambiguous with `CloudAgents.Pg`'s alias (T0123).
  [lyric-lang#9602](https://github.com/nichobbs/lyric-lang/issues/9602)
- **A multi-`+` expression with an unannotated extern-property operand.**
  `Env.MachineName + "-" + toString(Env.ProcessId)` fails; bind the operands
  first (`val machine: String = Env.MachineName`).
  [lyric-lang#9603](https://github.com/nichobbs/lyric-lang/issues/9603)

## Store (Postgres)

Since phase 11 (`docs/phase11-postgres-tenancy.md`) the store is Postgres;
SQLite, its driver, SQL builders and NuGet packages are gone, with no data
migration. `CloudAgents.Repository`, `CloudAgents.SessionStore` and
`CloudAgents.Ledger.Store` are thin facades over `src/pgstore/`. Every user
gets a personal tenant (`personal:<user id>`) on their first authenticated
request (`src/pgstore/tenancy.l`). A request acts in the organisation named
by its `X-CloudAgents-Org` header (default: personal) once the auth middleware
has checked an active membership; handlers get it from
`CloudAgents.Auth.requestScope()`. Organisations, memberships and invitations
live in `src/pgstore/orgs.l` (global tables, so that package authorises each
call itself) behind `/api/orgs` (`src/handlers/orgs.l`). The schema is applied by
`dotnet bin/CloudAgents.dll --migrate` (migrations in `src/pg/schema.l`); the
API needs `LYRIC_CONFIG_DB_CONNECTION_URL` (the `cloudagents_app` DSN) and
refuses to start without it. For a local database, provision with
`deploy/postgres/provision.sql`, run `--migrate` and set the DSNs (see
`docs/BUILD.md` "Running tests"); the compose stack in `deploy/` runs
Postgres for you. Message search uses Postgres `tsvector`
(`docs/phase9-message-search.md` §8).

**Maintenance routes** (`/api/maintenance/*`, polled by `deploy/maintenance.sh`)
authenticate with their own `CLOUD_AGENTS_MAINTENANCE_TOKEN` (`CloudAgents.Auth.authorizeMaintenance`,
called first in `AuthMiddleware`): accepted only on those routes, at least 32 characters and different from the
operator token or it is ignored, never an OAuth identity or open mode. While it is set the operator token is not
accepted there unless `CLOUD_AGENTS_MAINTENANCE_ALLOW_OPERATOR_TOKEN=1`. Both Caddyfiles answer 404 for the prefix on
the public listener; the poller holds no other credential. See `deploy/COOLIFY.md` "Credential and exposure".

**GitHub sign-in is closed by default.** An empty `CLOUD_AGENTS_WHITELIST` admits
no GitHub user (the operator token and all org-membership paths are unchanged);
`CLOUD_AGENTS_OPEN_SIGNUP=1` (exactly `1`, parsed by `CloudAgents.Auth.isOpenSignupValue`)
opts in to letting any authenticated GitHub user in, and never widens a non-empty
list. A deployment that relied on the old "empty list is open" behaviour must now
set the flag. The startup log states the mode (`CloudAgents.OAuth.signupBanner`);
see `docs/credentials.md`. Test fixtures that sign in an arbitrary GitHub identity
set the flag explicitly.

**Failed authentication is throttled per source** (`docs/auth-throttle.md`):
`CloudAgents.Throttle` (pure) and `CloudAgents.SourceThrottle` (bounded table) charge
each credential-guessing failure (not a missing bearer or a policy refusal) to the
unverified `X-Forwarded-For` source, atomically, answer 429 with
`Retry-After` once a source passes `CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE`
(default 10; exactly `0` disables), and record `auth_throttled`. An unidentifiable
source has no bucket (only the global backstop applies); the table is bounded and
never cleared early. `CLOUD_AGENTS_TRUSTED_PROXY_HOPS` (default 1) says which
`X-Forwarded-For` entry from the right is the client. Stock Caddy has no
`rate_limit`, so the limit lives in the app.

**Agent egress is default-deny** (`docs/egress-policy.md`): a session with no profile (or
an empty profile policy) gets `CLOUD_AGENTS_DEFAULT_NETWORK_POLICY`, `restricted` unless
set, and an unrecognised value fails closed to `restricted`, an unknown profile policy to
`none`, never `full` (`CloudAgents.NetworkPolicy.effectivePolicyWith`). `full` is an
explicit per-profile opt-in. The compose files ship a squid `egress-proxy`
(`deploy/egress/`, allowlist in `allowed-domains.txt`, per-destination access log on
stdout; IP-literal destinations are refused because a raw IP would match `dstdomain`
through reverse DNS), a callback-only `callback-gateway` (the only agent-network route to
the API; it forwards `/api/sessions/{id}/callbacks/...` and 404s the rest) and an
internal network pinned to the name the API passes to Docker; profiles that already
store `full` stay `full` (`docs/egress-policy.md` has the query to list them);
`scripts/check-egress.sh`
is the live check (needs Docker; CI job `egress-proxy`). Sessions that used to reach
arbitrary hosts are now restricted unless their profile says `full`.

**Browser sessions** (`docs/browser-sessions.md`): the browser holds no GitHub token.
The OAuth exchange stores the token (encrypted, `web_sessions`, only the SHA-256 of the
session id) and answers with an HttpOnly, SameSite=Strict cookie (`__Host-` when Secure)
and a CSRF token derived from the id. `CloudAgents.admitRequestFull` authenticates a
request with no bearer and a cookie (`CloudAgents.WebSessionHandlers.authenticate`):
unknown id = a charged guess, revoked/expired/idle = `SessionEnded` (not charged), the
whitelist every request, CSRF/Origin on unsafe methods only (**no GET route may change
state**), GitHub re-confirmed every 10 minutes (refusal revokes), open streams re-check
every 15 s. Bearer paths are unchanged; `CLOUD_AGENTS_ACCEPT_GITHUB_BEARER=0` closes
GitHub bearers only. The GitHub panels use `CloudAgents.Proxy`'s four allowlisted GETs
(`isAllowedGitHubUrl`): add a route there only with its own builder, allowlist shape and
tests. Pure core: `CloudAgents.WebSession`. Type names must be unique across packages
(a duplicate `Verdict` erased a type in another package: T0121).

**Runner credentials** (`docs/runner-credentials.md`): a run no longer receives every vault
credential. With no profile it gets only its harness's model credentials
(`CloudAgents.RunnerCredentials.modelCredentialNames`) plus one repository credential;
a `selected` profile gets exactly its grants; an `all` profile (explicit opt-in) and
`CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION=1` (exactly `1`) keep the old everything. The repository
credential is a per-run GitHub App installation token restricted to the session's repositories
(`CloudAgents.GitHubApp`, `CLOUD_AGENTS_GITHUB_APP_ID` + `_PRIVATE_KEY(_B64)`), minted in
`createRunnerContainer` AFTER the freeze gate and BEFORE the grant is recorded; no App, or no
installation, falls back to the vault `GITHUB_TOKEN` unless `CLOUD_AGENTS_REQUIRE_APP_TOKENS=1`
(exactly `1`), which refuses the run instead, and any other GitHub failure refuses the run
whatever the setting. Every run's names/source/repos/expiry go to the append-only
`run_credential_grants` (migration `0010`; **a run whose grant cannot be recorded is not started**)
and `GET /api/sessions/{id}/credential-grants`. A new credential path must go through
`RunnerCredentials.selectCredentials` and be recorded; never log or store an installation token,
a JWT or the App key. **The run token is renewed during the run** (#1368): the git credential helper
(`docker/github-credential-helper.sh`, registered by all five entrypoints) calls
`POST /api/sessions/{id}/callbacks/github-token` (`RunnerBroker.renewRunTokenWith`: freeze gate, running
run only, App-token runs only (a vault-token run gets 409 and keeps its env token), `selectCredentials`
policy, at most 24 renewals per run and only within 15 minutes of expiry, a new token for exactly the base
grant's repositories, an append-only `app_token_renewal` grant row written BEFORE the token is served
(migration `0018`), stash swap + revoke of the previous token); the helper falls back to `GITHUB_TOKEN` on
any failure. `gh` and other tools that read the `GITHUB_TOKEN` variable do not renew. A renewal row is never
a run's base grant (`currentRunGrant` skips it). Renewals of one session are serialised by a per-session
lease row (`run_renewal_leases`, migration `0019`, `CredentialGrants.acquireRenewalLease`; the lease is
consumed in the same transaction as the grant row, no connection is held across the mint): a concurrent
request waits up to 5 s, then gets `429 renewal_in_progress`.

**Org model credentials, selection** (`docs/org-model-credentials.md` "Build status", PR 6): a hand-off token minted with
`useOrgModelCredentials` (column `handoff_tokens.use_org_model_credentials`, migration `0029`, immutable: column-level
`UPDATE` grants plus a trigger, checked by the startup self-check) makes its runs take model access from the organisation's
stored key through the model proxy. `RunnerCredentials.selectCredentials` has a `source` (`org_proxy` returns names only);
`CloudAgents.OrgModelSelection` (pure) and `CloudAgents.OrgProxyStart` (store glue) decide, `createRunnerContainer` mints the
`mrt_` token after the freeze gate and caps and records the `model_source = org_proxy` grant BEFORE the container starts
(a failed grant revokes the token); a send with no stored key is refused 409 at admission with a `code`. `claude`, `gemini`
and `antigravity` only, and `antigravity` stays refused until `CLOUD_AGENTS_ORG_PROXY_ANTIGRAVITY=1` (`docs/runner-credentials.md`).
A token without the flag is unchanged. Nothing in these paths may decrypt a key (`modelCredentialValue` stays the proxy's).

**Per-tenant GitHub Apps** (`docs/tenant-github-apps.md`): an organisation owner or admin can store the
organisation's own App (`/api/orgs/{id}/github-app`, or a user's `/api/me/github-app` for their personal
tenant; `tenant_github_apps`, migrations `0016`/`0020`; the key is encrypted and is a `Reencrypt.targets`
entry; saving checks it against GitHub's `GET /app`, a rejection or id mismatch stores nothing, an outage
stores it unverified). `RunnerBroker.resolveRepoCredential` tries the tenant App, then
the platform App (only on `no_installation`/`not_covered`, and never when the tenant sets `strictIsolation`),
then the vault token; the key is decrypted only for a run that needs a repository credential; any other failure of an App
refuses the run, an unreadable stored App refuses the run, and the tenant's `requireTokens` forbids the vault
fallback for that tenant (`docker_manager.l` ORs it into the deployment switch before credential selection).

**Organisation model keys** (`docs/org-model-credentials.md`, build plan PRs 1 and 2): an organisation owner or
admin stores `ANTHROPIC_API_KEY` / `GEMINI_API_KEY` with `PUT /api/orgs/{id}/model-credentials/{name}` (list names with
`GET`, revoke with `DELETE`; `src/handlers/org_model_credentials.l`, table `tenant_model_credentials`, store
`CloudAgents.PgStore.TenantModelCredentials`). The operator token is refused, a personal tenant is not found, no route
returns a value, the listing never decrypts, and **no API handler may call `modelCredentialValue`** (the model proxy's
authorisation service will be the one reader; `tests/org_model_credential_pin_tests.l` fails otherwise). Set and revoke
ignore a freeze on purpose (a revoke is a brake); audit actions `org_model_credential_set` / `_revoke` name the key only
when it is on the allowlist. Nothing delivers these keys to a run yet (PRs 3 to 6).

**Runner isolation** (`docs/runner-isolation.md`): the API holds no Docker socket and runs as uid 10001.
`deploy/docker-proxy/` (Python, standard library only) is the only service with the socket: it allows the
few calls the API makes (create, start, stop, wait, logs, inspect, remove a container; remove a workspace
volume; ping), **rewrites every `POST /containers/create` body to the policy** (all capabilities dropped but
CHOWN/DAC_OVERRIDE/FOWNER/SETUID/SETGID, `no-new-privileges`, memory/CPU/PID limits, forced log cap, no privileged mode, host binds only as `<attachments root>/<session id>` (lstat-checked, no symlinks) and one CA file, the runner images and volume patterns only) and acts only on containers it labelled
`cloud-agents.managed`. **Runner networks** are exactly `none`, `CLOUD_AGENTS_RESTRICTED_NETWORK` (internal,
allowlisting proxy), `CLOUD_AGENTS_FULL_NETWORK` (the `full` policy: a dedicated NON-internal network with only
the callback gateway on it, `cloud-agents-runner-full`) and the optional callback network, all via
`DOCKER_PROXY_ALLOWED_NETWORKS`; the shared `default` bridge is not allowed (#1374): the proxy refuses to start with
`default` listed and refuses a create that names or omits the network, and a `full` session with no usable
`CLOUD_AGENTS_FULL_NETWORK` is refused at start with a message (`CloudAgents.NetworkPolicy.fullNetworkProblem`),
never silently isolated or put on the bridge. `scripts/check-compose-paths.sh` keeps compose and policy in agreement. A new Docker call in `docker_manager.l` needs its endpoint added to
`deploy/docker-proxy/policy.py` with a test; a new bind or network a runner needs goes in the policy
(`DOCKER_PROXY_*`), never as a wider allowlist. `Lyric.Docker`'s create sets only image, env, binds,
network mode and DNS: everything else comes from the proxy. A cloned repository's `.mcp.json` is not
trusted unless the session says so (`CLOUD_AGENTS_REPO_MCP_TRUST`, a profile opt-in,
`docker/repo-mcp-trust.sh`).

**Model proxy** (`docs/org-model-credentials.md` section 2.11, build plan PR 5; **inert until the start path, PR 6,
mints run tokens**): `model-proxy` (stock `caddy:2`, `deploy/model-proxy/Caddyfile`, :8081 Anthropic and :8082 Google) asks
`model-auth` (`dotnet bin/CloudAgents.dll --model-auth`, `src/handlers/model_auth.l`, `CloudAgents.ModelAuth`, port 8090,
on `default` and the internal `model_control` network, no runner network, no published port) about EVERY request with
`forward_auth`. `model-auth` runs the pure policy (`CloudAgents.ModelProxy`), the token lifecycle, the PR 4 caps and
`modelCredentialValue`, then answers with the key in one `X-Model-Upstream-Key` header, which Caddy renames to `x-api-key` /
`x-goog-api-key` while the runner's own credential is stripped. **`model-auth` is the only caller of `modelCredentialValue`
besides the store** (`tests/org_model_credential_pin_tests.l`, `tests/model_auth_pin_tests.l`): it decrypts per request with no
cache, and the key never reaches a print, a record, an error or a body. The key is resolved BEFORE the caps (so
`model_proxy_first_use` is the first accepted request); an unknown or malformed token is a 401 charged to the source, a genuine
token whose run is over is a 403 and is not. `CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET` (at least 32 characters, shared by the two
services, never given to the API) unset means `model-auth` refuses everything. Audit: `model_proxy_first_use` and
`model_proxy_refused` (`docs/security-events.md`). `scripts/check-model-proxy.sh` (CI job `model-proxy`) runs the Caddyfile against
stubs; `tests/model_auth_live_tests.l` runs the decision against Postgres. A hand run (2026-12-20) put the real `claude` CLI
through the unchanged Caddyfile to the real Anthropic API over a plain-http base URL (streaming, header allowlist, no key leak and a
clean revoke all passed; `docs/org-model-credentials.md` PR 5 notes). Not yet run: the Lyric `model-auth` service with the real
store, the Gemini and Antigravity routes, and the real harness images.

**Secret rotation** (`docs/secret-rotation.md` is the inventory of every static secret and the runbooks):
the operator and maintenance tokens each accept a current and a `_PREVIOUS` value (constant-time against
both, the audit actor says `operator:previous` / `maintenance:previous`, the previous value is never wider
than the current one), vault ciphertext is `k1:<key id>:<body>` with `ENCRYPTION_KEY_PREVIOUS` for decryption
and `dotnet bin/CloudAgents.dll --reencrypt [--dry-run] [--limit N]` (service role, every `*_encrypted`
column listed in `CloudAgents.PgStore.Reencrypt.targets`, a test fails on a new one) to move everything to
the current key, and import tokens expire (`expires_at`, default 30 days, database clock). A new column that
holds ciphertext must be added to `targets()`; a new static secret goes in the inventory table.

**Kill switch** (`docs/kill-switch.md`): `POST /api/admin/freeze` / `unfreeze` (scope `global`,
`tenant` or `user`; the operator token for any scope, an org owner or admin for their own
organisation and its members, never a plain member; an operator-placed freeze only the operator
lifts) records the state in Postgres first (`freezes`, append-only `freeze_history`), then
invalidates callback tokens and stops running containers best-effort (`CloudAgents.FreezeHandlers.sweep`,
idempotent). Every path that starts a run or delivers a credential asks the one choke point
`CloudAgents.PgStore.Freezes.gate`, which fails closed: the send handler, scheduled jobs, observer
passes, `request_secret` and its delivery, and the container start path
(`Freezes.startRefusal`, three times, in `docker_manager.l`). A new run or credential path must call
`gate`. Cancel works before the container exists through `sessions.cancel_requested`; callback
tokens are cleared at run end, cancel and freeze. The Docker stop is only verifiable on a Docker
host (drill in the doc); `scripts/kill-switch.sh` is the operator helper.

**Security events** (`docs/security-events.md`) are an append-only audit trail:
`security_events` (migration `0007`) records successful and failed authentication
for every mechanism, import-token, credential, secret, organisation and
graph-ingest-token changes, and the kill switch's `freeze`/`unfreeze`, with a
one-line `AUDIT security_event ...` stdout copy. The service role holds `INSERT`
and `SELECT` only (the startup self-check enforces it), writes go through
`CloudAgents.SecurityEvents` (best-effort, own unit, never changes a response;
failure rows are capped at 600 a minute, 60 a minute per source), and every string is sanitised
(`CloudAgents.Audit.sanitize`). The source is the unverified `X-Forwarded-For`.
Add an action by extending `CloudAgents.Audit.Action`, its name and `allActions`,
and call a `record*` function after the real action; never record a value, a
bearer or a body. Read it at `GET /api/security-events` (operator: all; org
owner or admin: their org) and `/api/security-events/detections`. Retention: the
operator-polled `POST /api/maintenance/prune-security-events` calls the owner-owned
`SECURITY DEFINER` function `prune_security_events` (migration `0017`; never younger than
30 days, 10000 rows a call) with `CLOUD_AGENTS_SECURITY_EVENTS_RETENTION_DAYS` (opt-in: unset,
blank, `0` or invalid = keep everything; set e.g. 400 to turn it on); the service role itself still cannot delete.

The per-source cap on failure rows keys on the trusted-hop `X-Forwarded-For` entry
(`CLOUD_AGENTS_TRUSTED_PROXY_HOPS`, the throttle's key, derived in SQL in
`CloudAgents.PgStore.SecurityEvents.insertSql`), never on the raw header, and
`sourceFromForwarded` keeps the LAST 120 characters of a long header so padding cannot push the
trusted entry out; a source with no trusted entry is charged to the global budget only.

**Feature spaces** (`docs/spaces.md`): a shared workspace for several sessions around one
plan, contract and decision queue (`/api/spaces`, `CloudAgents.PgStore.Spaces`,
`CloudAgents.Spaces`, the `space_*` shim tools and `scripts/verify-spaces.sh`). A
`planning` space accepts only `planner` sessions until a plan (or an approved
`plan_change` proposal) makes it `active`; read the doc before changing the gate,
the proposal flow or the agent callbacks.

**Organisation model credentials** (`docs/org-model-credentials.md`, build plan in section 4): an organisation key is
stored (`CloudAgents.PgStore.TenantModelCredentials`, PR 1) and a run will reach the model through a proxy holding only a per-run
`mrt_` token instead of the key. PR 3 is in: `run_credential_grants.model_source` (migration `0026`, `''` or `org_proxy`, in
the digest only when set), the global `run_model_tokens` table (migration `0027`, SHA-256 only, 35 minutes, column-level
`UPDATE` plus a guard trigger, self-checked), the pure `CloudAgents.RunModelTokens` and `CloudAgents.ModelProxy` rules, the
store `CloudAgents.PgStore.RunModelTokens`, and revocation at run end, takeover, cancel, the freeze sweep and hand-off token
revoke. Nothing mints a token or reads the proxy rules yet (PRs 5 and 6), so no run changes. A new place that clears the
callback token must also call `RunModelTokens.revokeForSession`.
PR 4 (caps) is in, also not wired: migration `0028` (two partial indexes on `run_credential_grants`; the token guard
trigger now makes `first_used_at`/`last_used_at` the database clock), the pure `CloudAgents.ModelCaps` (settings parsers,
`capReached`/`capExceeded`, `runCapVerdict`) and `CloudAgents.PgStore.ModelCaps` (counts of base `org_proxy` grant rows over
24 hours, `claimFirstUse`, the atomic `takeRequestSlot`). Soft caps 200 runs per hand-off token and 500 per organisation per
day, 1000 requests per run (`CLOUDAGENTS_HANDOFF_MAX_RUNS_PER_TOKEN_PER_DAY`, `CLOUDAGENTS_ORG_MODEL_MAX_RUNS_PER_ORG_PER_DAY`,
`CLOUDAGENTS_MODEL_PROXY_MAX_REQUESTS_PER_RUN`); the call order for PRs 5 and 6 is in the store's header.

Source files use `.l` extension. Entry point is `func main(): Unit` in the appropriate package.

## Before writing any Lyric code

Read `docs/lyric/reference.md`. It covers syntax, type system semantics, and the things that look like TypeScript/Kotlin but aren't.

Read `docs/lyric/gotchas.md` before making assumptions.

## Key doc files

| File | When to read |
|------|-------------|
| `docs/lyric/reference.md` | Before writing any Lyric |
| `docs/lyric/stdlib.md` | Before using Std.* imports |
| `docs/lyric/idioms.md` | Canonical patterns — follow these |
| `docs/lyric/gotchas.md` | If something won't compile |
| `docs/session-ledger.md` | Before changing agent reporting / review |
| `docs/vocabulary.md` | Before changing user-visible words (slice, task, deploy, release) |
| `src/` | Working code to pattern-match from |

## Project layout

```
src/          # application source (.l files)
tests/        # @test_module files
docs/lyric/   # agent reference docs
lyric.toml    # project manifest
```

## Session ledger

`docs/session-ledger.md` is the design (read it before touching `src/ledger/`,
`src/handlers/ledger.l`, `shim/src/ledger_tools.l` or the frontend's
`Ledger*` views). The agent reports work items, decisions, deviations,
shortcuts, questions and blockers through eight `ledger_*` shim tools; the
owner reviews asynchronously in the PWA (session panel + `/inbox`) and their
feedback reaches the agent via `ledger_check_feedback` and a next-run prompt
nudge. Business rules live in the pure `CloudAgents.Ledger.{Model,
StateMachine,Policy,Summary}` packages (the Testamur port unit);
`CloudAgents.Ledger.Store` is storage only. The ledger replaced the agent's
`add_todo`/`update_todo`/`list_todos`/`add_followup_task` tools — don't
reintroduce parallel agent-reporting tools; extend the ledger. Keep the tool
name list in sync across `shim/src/ledger_tools.l`, `shim/src/space_tools.l` (the
three `space_*` feature-space tools: `CloudAgents.SpaceCallbacks`, agents propose
and never decide), `shim/src/main.l`, `shim/tests/config_tests.l`,
`src/handlers/profiles.l` and `frontend/src/pages/Profiles.tsx`. GitHub
reconciliation (§9) is built: `CloudAgents.Ledger.GitHubSync` holds the pure label/comment/inbound rules,
`CloudAgents.Ledger.Sync` runs a budgeted pass through the `GitHubPort`
interface (tested against an in-memory fake), triggered by the operator-polled
`POST /api/maintenance/ledger-sync` or the owner's per-session sync. The
observer (§10) is built: a profile can enable a hidden observer agent session
(its own harness/model, repo access none/diff/workspace) that reads transcript
windows through `observer_get_window` and proposes undeclared entries through
`observer_report`; `CloudAgents.Ledger.Reconcile` (pure) decides what is kept.
Passes are queued at run end and mid-run and run from the operator-polled
`POST /api/maintenance/observe`; `CloudAgents.ObserverHandlers` holds the pass
logic behind an `ObserverRunner` interface (`CloudAgents.ObserverDocker` is the
real one). The observer tools are not profile-grantable and stay out of the
tool-name sync list.

**Sequence detection** (`docs/sequence-detection.md`, testamur#374): `CloudAgents.Detect` (pure) judges one run's tool
calls with deterministic rules R1 to R5; `CloudAgents.Detect.Claude` adapts stream-json, any other harness is
`not_evaluated`. It is detection, not a control. `CloudAgents.Detect.Monitor` runs it on each run and writes hits as
`source = detected` ledger entries (migration `0034`), kept out of the agent's ledger view.
Cancel is opt-in per rule in the profile only (`profiles.detect_cancel_rules`); never add a way for a repository or an
agent to set it, and never let a rule place a freeze. Every new rule or parser change needs a
positive and a near-miss test in `tests/detect_tests.l`.

**Claude session import** (`docs/claude-session-import.md`) brings the same
review signal to Claude Code cloud sessions cloud-agents did not run, in any
repo, old ones included. There is no supported sessions API, so an importer
(a claude.ai scheduled task, `deploy/importer/`) reads sessions with the
remote-session tools, extracts findings itself and POSTs only those to
`/api/imports/claude/*` with a `cai_` import token (`CloudAgents.ImportHandlers`;
the token works on no other route). `CloudAgents.Ledger.Import` (pure) judges
each chunk with the observer's validation and `Reconcile`, after
`CloudAgents.Ledger.Redact` scrubs secrets; findings are stored as observed
entries on a read-only `sessions` row (`imported_from = 'claude-cloud'`,
`CloudAgents.PgStore.Imports`, migration `0005`) and reach `/inbox` only:
imported sessions are excluded from GitHub sync and the observer sweep, and
run-changing routes refuse them. Off unless `CLOUDAGENTS_IMPORTS_ENABLED=1`.
The importer's guidance on what to report is the observer's own
(`CloudAgents.Ledger.Observer.whatToLookFor`), so change it in one place.

**Registry proxy for runners** (`docs/ingress-registry.md`): with `CLOUD_AGENTS_INGRESS_URL` set, a run whose tenant has an
`ingress` key (`/api/orgs/{id}/ingress-key`, table `tenant_ingress_keys`, migration `0030`, encrypted, a `Reencrypt.targets` entry,
audit `ingress_key_set`/`_clear`, never returned or logged) gets `npm_config_registry` and the key; `docker/ingress-registry.sh`
(`ingress-registry-setup`, every entrypoint) rewrites a managed `~/.npmrc` block on EVERY run (the home volume persists) and the
entrypoint unsets the variable. The key is infrastructure like the callback token: recorded in the run's grant by name, not governed
by a profile; a stored key that cannot be read refuses the run. `registry.npmjs.org` stays on the allowlist; `CLOUD_AGENTS_NPM_PROXY_ONLY`
(any value but blank and `0`; set once the proxy is deployed) makes the egress proxy deny the public registry
(`deploy/egress/start.sh`) and the API refuse `full` runs. Unset, the proxy is advisory. `CloudAgents.IngressRegistry` is pure; `scripts/test-ingress-registry.sh` is the offline test.

**Platform-minted runner tokens** (`docs/runner-credentials.md` "Platform-minted tokens", testamur ADR-0044; inert unless
`CLOUD_AGENTS_PLATFORM_URL` is set and the tenant stored a key): a tenant stores a `mint`-scope platform key (`/api/orgs/{id}/platform-mint-key`, table `tenant_platform_mint_keys`,
migration `0031`, encrypted, a `Reencrypt.targets` entry, audit `platform_mint_key_set`/`_clear`, never returned or logged) and
`CLOUD_AGENTS_PLATFORM_URL` names the platform. `CloudAgents.PlatformMint` is the client: it decides the outcome by the reply body's
`error` code (never the bare status), falls through only on `not_covered`/`unavailable`/a transport failure, refuses on anything else,
checks a 2xx reply against the request and revokes a token it will not use. Its real port is a bounded synchronous `System.Net.Http`
POST (the status and body of a non-2xx are needed, which `HttpWebRequest` hides); `scripts/test-platform-mint.sh` runs the real-port
checks against `scripts/platform-mint-fake.py`. The broker order is tenant App, platform, own App, vault
(`resolveRepoCredentialFrom`); a platform run's base grant is `platform_token` (migration `0032`), and a renewal never changes
source. The key is decrypted only through `RunnerBroker.loadPlatformAccess` (run start, renewal, hand-off push).

**Hand-off service token** (`docs/handoff-token.md`): an `rf_` organisation credential so Rangefinder can start and read
sessions without a browser session or the operator token. Minted, listed and revoked by an org owner or admin (or the
operator) under `/api/orgs/{id}/handoff-tokens` (`CloudAgents.HandoffHandlers`, `CloudAgents.PgStore.HandoffTokens`,
migration `0021`): SHA-256 only, shown once, 30 days by default (90 at most), 5 live per organisation
(`CLOUDAGENTS_HANDOFF_MAX_TOKENS_PER_ORG`). It authenticates only the routes in `CloudAgents.Handoff.classifyRoute`
(create session on an `rf/<ticket-key>-<slug>` branch, send, get, events, credential-grants, ledger reads, handoff-summary), acts in its
own tenant as the synthetic owner `handoff:<token id>` (so it sees only sessions it created), and every other route is 403
(maintenance 401). Run starts still pass `Freezes.gate` and `RunnerCredentials.selectCredentials`; an unknown `rf_` is a
charged guess, an expired or revoked one is refused and recorded but not charged. A token ends with its minter's authority:
`resolveHandoffTokenState` refuses it (401, audit reason `minter_inactive`, not charged, nothing written, so it revives if the
minter is restored) when the person who minted it (`created_by`; `operator` has none) is no longer an active owner or admin of the
organisation, and `requestRefusal` asks `Freezes.gate` for the minter as well as the synthetic owner (a user freeze stops new work).
`last_used_at` is written at most once a minute, in a second guarded statement, and a token may create at most
`CLOUDAGENTS_HANDOFF_MAX_SESSIONS_PER_TOKEN_PER_DAY` (default 100) sessions in 24 hours (429). A token is no user, so a run it starts
gets no vault model credentials (a known residual). Add a route to the list only with its own test. `GET /api/sessions/{id}/handoff-summary`
(`CloudAgents.HandoffSummary` pure, `CloudAgents.HandoffSummaryHandlers`, `handoff_push_outcomes` migration `0023`) is the one bounded
response Rangefinder reads after a run: branch, whether it was pushed, the draft PR, commits ahead, the ledger summary, the capture chain
check, run status and credential grants (names only). Its `push` is the outcome of the session's CURRENT run only
(`latestOutcome` compares `run_seq` with the session's in SQL):
a later run with none shows `state` `pending` (queued or being pushed, with `attempts`/`maxAttempts`/`lastCode`), `in_progress`, `not_recorded` or `unknown`, never an older run's `pushed`.
**The end-of-run push is queued, not inline** (#1439, `docs/runner-credentials.md` "The push is queued"): `queueHandoffPush` in `docker_manager.l` only
enqueues a `handoff_push_queue` row (migration `0024`: tenant table, forced RLS, no DELETE/TRUNCATE, a trigger state machine
`pending`/`pushing`/`done`/`given_up`, one row per run) and `POST /api/maintenance/drain-handoff-push` (`CloudAgents.HandoffPushDocker.drainHandler`,
`CloudAgents.HandoffPushDrain.drain`, polled by `deploy/maintenance.sh`, `CLOUD_AGENTS_HANDOFF_PUSH_DRAIN_LIMIT` default 3) makes the push with the unchanged
`HandoffPushFlow` credential path. Attempts are counted at claim, before any token is minted (4 at most, 60/300/900 s backoff); only a failed mint or
push is retried, a success never is, and a row whose lease expired is closed `failed`/`interrupted` rather than repeated. The flow records nothing itself:
the drain closes the row and writes the outcome in one transaction. A new refusal code must be classed in `CloudAgents.HandoffPushQueue`. Pure rules sit in
`HandoffPushQueue` (the Docker glue in `push_docker.l`/`docker_manager.l` is not reachable from a `@test_module`). Everything in it is labelled "captured by the runner": it counts for nothing in a
ready condition, whatever it says.

## Provenance capture (Testamur §4.1 / ADR-0004; audit WP4)

`CloudAgents.Capture` (`src/capture/stream_json.l`,
`docs/capture-stream-json.md`) is the offline, verifiable **core** of the
runner capture adapter: it parses `claude -p --output-format stream-json`
NDJSON into typed, seq-numbered, **hash-chained** `CaptureEvent`s (verbatim
payloads, malformed lines captured not dropped, resumable across chunks) with a
`verifyChain` tamper check. It does no Docker/DB/HTTP work — it is pure Lyric,
fully unit-tested (`tests/capture_tests.l`).

**Display-render core — built.** `CloudAgents.Capture.Render`
(`src/capture/render.l`, `docs/capture-display-render.md`) is the pure interpret
layer on top of that fidelity core: `displayTextOf`/`renderDisplayText`
reconstruct the visible assistant transcript (assistant `text` blocks only —
`thinking`/`tool_use`/`tool_result` excluded, matching what plain `--print`
showed) from parsed `CaptureEvent`s, and `finalResultText` extracts the terminal
`result` string. It is the piece that makes the runner flip to
`--output-format stream-json` safe — without it, byte-diffing the NDJSON log to
the PWA would show raw JSON. Grounded on **real** captured harness output
(`tests/fixtures/stream-json/`, two live `claude -p --output-format stream-json`
turns, sanitized only for session-identifying ids/paths), fully offline-tested
(`tests/capture_render_tests.l`). **Runner wiring — landed.** The entrypoint flag is flipped
(`docker/entrypoint.sh` adds `--output-format stream-json --verbose` to every
`claude -p` site via a shared `STREAM_JSON_ARGS` array), the poll loop
(`src/docker_manager.l` `streamSessionMessage`) parses each NDJSON delta into
hash-chained `CaptureEvent`s (`renderLogDelta`), persists them
(`appendSessionEvents`, idempotent/best-effort), and streams the reconstructed
visible text to the PWA; the read-back paths (`getRunOutput` /
`getRunOutputFrom` in `handlers/sessions.l`) route the container log through the
same renderer so a reconnecting client sees text, not raw NDJSON. The offline
core (renderer + `renderLogDelta`/`renderFullLog`) is unit-tested; the live
UI-non-regression check (a real container + the `claude` harness) is the manual
end-to-end step. See the spec §6 "LANDED".

**Checkpoint emitter (WP6) — built.** `CloudAgents.CheckpointBridge`
(`src/capture/checkpoint_bridge.l`, `docs/capture-checkpoint.md`) turns a
captured session's `CaptureEvent`s into the Testamur checkpoint format (a
`Session` + `Step`s + terminal `Checkpoint`, content-addressed exactly as the
platform computes them): it verifies the capture chain, reconstructs the
transcript from the event payloads, and delegates the mapping to the reviewed
platform adapter. The "open decision" that gated it is resolved — *copy the
contract now, migrate to a NuGet package later*: `Testamur.CheckpointFormat` is
**vendored verbatim** under `vendor/testamur-checkpoint-format/` (see its
`VENDORED.md`), package names kept identical to upstream so content addresses
match and the NuGet swap is a manifest-only change. A cross-repo drift-guard test
pins that a fixed transcript maps to the exact ids testamur computes. Pure and
offline (`tests/checkpoint_bridge_tests.l`).

Sequenced follow-ups:
- **Runner wiring — landed** (offline core; live UI check pending a Docker host).
  `docker/entrypoint.sh` emits `--output-format stream-json --verbose`, the poll
  loop (`src/docker_manager.l` `streamSessionMessage`) parses each NDJSON delta
  into hash-chained events (`renderLogDelta`), persists them
  (`appendSessionEvents`), and streams the reconstructed visible text; the
  read-back paths (`getRunOutput`/`getRunOutputFrom`) render the log through the
  same seam. The renderer + delta helpers are unit-tested; the live
  UI-non-regression check (a real container + the `claude` harness rendering
  identical visible text to the old `--print` path) is the remaining manual
  end-to-end step, which needs a Docker host.
- **Persistence — store AND endpoint built.** The `session_events` table
  (created by the SQLite-era migration `0030`, now part of the `0001_baseline` Postgres schema; the live `0030` is `0030_tenant_ingress_keys`) + `Repository` accessors (`appendSessionEvents` /
  `sessionEventsAfterSeq`, over `CaptureEvent`, idempotent batch append and an
  exclusive after-seq cursor) are done and live-Postgres tested
  (`docs/session-events-store.md`, `tests/session_events_tests.l`). The
  `GET /api/sessions/{id}/events?after=seq` endpoint (the other half of the WP4
  acceptance) **shipped** — `getSessionEvents` in `src/handlers/interactions.l`,
  routed in `src/main.l`, spec `docs/session-events-endpoint.md` (merged as
  nichobbs/cloud-agents#966). The remaining piece is now cross-repo: the
  **platform-side fetch client** (Testamur's `CaptureFetch` GETs this endpoint,
  maps, and `ingestObjects` into the graph — the deferred transport seam).
- **Graph handoff**: pass the emitted objects to the platform's `GraphIngest`
  (cross-repo; today the emitted objects are the deliverable).
- **Q4 file-change capture — parser + bridge wiring built; contract re-vendored.**
  `CloudAgents.Capture.GitDiff` (`src/capture/git_diff.l`,
  `docs/capture-git-diff.md`) parses `git diff` unified output into
  checkpoint-format `FileDelta`s (new-side hunk ranges + path; add/modify/delete/
  rename/copy/binary), the input a `file_change` step carries. The vendored
  `Adapt` (`vendor/testamur-checkpoint-format/`) was re-vendored from testamur
  #127 to gain `mapStreamJsonWithFileChanges` (agent-origin `file_change` step as
  the checkpoint frontier tip — ADR-0016), and `CheckpointBridge` now exposes
  `emitFromCaptureWithFileChanges` / `emitFromCaptureWithDiff` (the latter parses
  the runner's `git diff HEAD` — its inspect-diff output — into deltas). So a
  captured session + a real workspace diff emits a `file_change`-bearing
  checkpoint, which is what makes Q4 answer on a runner session (Q4 itself proven
  testamur-side on live PG in #127). Empty deltas ⇒ byte-identical content
  addresses (the cross-repo drift-guard test still pins the exact ids). Tests:
  `tests/capture_git_diff_tests.l` (real `git diff` fixtures) +
  `tests/checkpoint_bridge_tests.l` (real diff → file_change step + re-anchored
  checkpoint). `beforeSha256`/`afterSha256` stay `None` (git blob ids are SHA-1,
  not SHA-256; attribution needs only ranges). **The capture→checkpoint pipeline
  is now LIVE-verified on a genuinely fresh real session**
  (`tests/live_capture_e2e_tests.l`): a live `claude -p --output-format
  stream-json` run really edited `app.py` (Edit tool), and its verbatim NDJSON +
  real `git diff HEAD` (`tests/fixtures/stream-json/live-edit-turn.ndjson` /
  `live-edit.diff`) run through the exact runner calls (`parseStreamJson` →
  `verifyChain` → `emitFromCaptureWithDiff`) to emit a checkpoint whose
  `file_change` hunk matches the diff (+1,6). **The RUNTIME wiring has now landed
  too** (opt-in): `src/docker_manager.l`'s `emitRunnerCheckpoint` is called from both
  successful-run seams (`streamSessionMessage` + `runSessionMessageBlocking`, both
  sync — no `await`, so #6249-safe), **gated behind the
  `CLOUDAGENTS_CAPTURE_CHECKPOINTS` env flag (OFF by default, #1020)** since the
  inspect-container round trip taxes every run's hot path for a currently-logged-only
  result. When enabled it captures the workspace `git diff HEAD` via the existing
  inspect container (`runInspectContainer(…, "diff", …)` → section 2), builds the
  `InvocationContext` (agent-convention principal `"agent:" + harness`, #1019;
  `Repository.nowRfc3339Utc()` invariant-culture `startedAt`), and calls the pure
  `CheckpointBridge.emitFromRunnerCapture(rawNdjson, diff, ctx)` on the run's raw
  NDJSON. Best-effort (a diff/mapping failure is logged, never fails the run); logs
  a structured summary.
  The pure `emitFromRunnerCapture` is unit-tested on the real fixtures; the
  docker_manager glue needs a live Docker host to observe (@test_module can't reach
  `CloudAgents.Docker`).
- **Runtime graph handoff + terminal checkpoint (M1.2) — landed**
  (`docs/capture-runtime-handoff.md`). Both of the prior bullet's deferrals are
  now closed. (1) The inspect `diff` mode's entrypoint emits a 4th section, the
  workspace tree hash (`git rev-parse --verify HEAD^{tree}`, or — when there is no
  `HEAD` yet — a throwaway-index `git write-tree` fallback so a fresh repo before
  its first commit still anchors a checkpoint, dogfood F3; `--verify` is
  load-bearing, a bare `rev-parse HEAD^{tree}` prints the literal `HEAD^{tree}` on
  a no-HEAD repo), which `emitRunnerCheckpoint` threads as
  `runnerContext(…, Some(tree))` — so a run now emits a **terminal checkpoint**
  (`mapping.checkpointId = Some(…)`); only a workspace where even the fallback
  fails degrades to steps-only (`None`) without error. (2) After a successful emit the
  runner **POSTs the emitted `ProvenanceObject`s** to the platform graph
  service's `POST /api/ingest` (objects form, `{"objects":[…]}` via the new pure
  `CheckpointBridge.objectsToIngestJson`), gated behind the existing
  `CLOUDAGENTS_CAPTURE_CHECKPOINTS` flag plus `CLOUDAGENTS_GRAPH_INGEST_URL`
  (empty ⇒ log-only, today's behavior exactly) and a bearer: the tenant's own encrypted
  graph-ingest token (set by an org owner/admin via
  `POST /api/orgs/{id}/graph-ingest-token`, table `tenant_graph_ingest_tokens`,
  resolved fresh per attempt by `GraphIngestDrain.resolveIngestToken`; opaque
  to cloud-agents, mint it `scope=ingest`), else the global
  `CLOUDAGENTS_GRAPH_INGEST_TOKEN` fallback (neither ⇒ skip, never POST
  unauthenticated). The POST reuses
  `GitHubApi.httpPostJsonWithBearerTimeout` (bearer, bounded 15s timeout,
  2xx-only, now no-redirect via `setAllowAutoRedirect(false)` — bearer-leak
  defense); best-effort throughout (every hop logged and swallowed, never fails
  the run) and synchronous (no new `await`, #6249-safe). `objectsToIngestJson` is
  unit-tested offline on the real live-edit fixtures (byte-identical to the
  platform's `Model.encodeObject` + `Canon.encodeCanonical`); the docker glue +
  the live POST need a live Docker host + a running graph service to observe (the
  documented manual step). **Durable outbox / retry — landed**
  (`docs/capture-ingest-outbox.md`): the POST is no longer at-most-once
  fire-and-forget. `emitRunnerCheckpoint` now enqueues the serialized body into
  a durable `graph_ingest_outbox` table (migration `0035`,
  `CloudAgents.Repository`) BEFORE attempting delivery, so the happy path is
  still one POST with no added latency, but a failed delivery leaves a row for
  `POST /api/maintenance/drain-graph-ingest` (`CloudAgents.GraphIngestDrain`) —
  an operator-polled maintenance endpoint, following the exact same
  no-in-process-timer idiom `docs/phase8-scheduling.md`'s `trigger-jobs`
  endpoint already established — to retry with exponential backoff + jitter
  (`CloudAgents.GraphIngestOutbox`) until it succeeds or a configurable
  attempt cap gives up (default 50 attempts, ~2 days). The bearer token is
  never persisted (read fresh from env at every attempt); re-enqueuing an
  identical `(session, body)` pair is idempotent. Pure backoff/terminal logic
  and the live-Postgres enqueue→due→attempt→delivered/terminal state machine are
  unit-tested (`tests/graph_ingest_outbox_tests.l`); the actual bearer-authed
  POST to a real platform stays the same documented manual/live step as
  everything else in this arc. Still deferred: credential issuance/rotation
  for the bearer, and the NuGet migration of the vendored contract.
- **Audit-row enrichment — derivation built, checkpoint attachment deferred.**
  `CloudAgents.PermissionEnrichment` (`src/capture/permission_enrichment.l`,
  `docs/capture-permission-enrichment.md`) folds the existing
  `permission_requests`/`secret_requests` rows into a per-tool `permission` map
  (`derivePermissions` + `permissionForTool` + `permissionsForSession`,
  conservative `Denied > Granted > Auto` fold), replacing the single
  context-level mode. It ships the derivation + accessor + tests
  (`tests/permission_enrichment_tests.l`, offline + live-Postgres). Attaching the
  map to the emitted checkpoint steps is the remaining piece: the step-permission
  assignment lives in the **vendored** `Adapt.mapStreamJson`
  (`vendor/testamur-checkpoint-format/`, the drift-guard / content-address
  contract), which supports only one session-level permission — teaching it a
  per-tool map is a change to the shared checkpoint-format contract and belongs
  upstream in testamur, not as a local fork (see the spec §"Attachment point").
- **Run facts (testamur#375)**: `CloudAgents.RunPosture` (`src/capture/run_posture.l`, pure) builds the ingest's
  `run` object from `CloudAgents.PgStore.RunPostures` (`run_postures`, migration 0035: network and oversight mode at
  run start) plus the run's grants and permission/secret decisions (`docs/capture-runtime-handoff.md` §6.1). Never
  claim more supervision than is held: unknown is `"unknown"`. testamur rejects the whole ingest on a malformed `run`.
- **NuGet migration**: replace the vendored copy with a published
  `Testamur.CheckpointFormat` NuGet package.
