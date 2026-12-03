# Phase Progress

Status of each phase against its deliverables. See `docs/phaseN-*.md` for the
design of each phase and `docs/BUILD.md` for build/verification notes.

> **Build status:** `lyric build` now succeeds for the full project — all
> 12 packages — for the first time in this project's history, as of the
> v0.4.14 compiler. `scripts/verify.sh` also genuinely passes: all 24
> Phase 1–3 logic checks (SSE framing, state machine, recycling, SQL, auth)
> ran and succeeded for real. Every "✅ verified" label below is now backed
> by an actual successful compile and run, not just belief.
>
> **The server actually starts now** (`lyric run`/`scripts/run-api.sh`), for
> the first time in this project's history, as of the v0.4.17 compiler —
> at that point it could not yet serve a real request: `Lyric.Web` crashed
> on the first one it answered, and even without that crash didn't dispatch
> to this project's handlers yet. Both were root-caused, upstream
> `Lyric.Web` gaps, not compiler bugs. **Both are fixed as of the
> `Lyric.Web` 0.4.26 pin** — real request dispatch and request-header access
> now exist, and `src/main.l` was migrated to the new `Handler`/`Middleware`
> model accordingly, wiring in auth enforcement — see `docs/BUILD.md`
> "Dependencies" for detail, including the important caveat that this is
> confirmed by compiling and `repro-web-bug.sh`'s diagnostic, not yet by an
> automated end-to-end HTTP test (nichobbs/cloud-agents#354).
> Five upstream *compiler* bugs are now fixed in sequence, each only reachable once the
> last one was: bug 1 (`buildProject` crash,
> [lyric-lang#4925](https://github.com/nichobbs/lyric-lang/issues/4925),
> fixed in [v0.4.11](https://github.com/nichobbs/lyric-lang/releases/tag/v0.4.11)),
> bug 2 (`Std.Core`'s `Option`/`Result`/`Some`/`None`/`Ok`/`Err` never
> resolving, [lyric-lang#4980](https://github.com/nichobbs/lyric-lang/issues/4980),
> fixed in [v0.4.12](https://github.com/nichobbs/lyric-lang/releases/tag/v0.4.12)),
> bug 3 (NuGet-restored zero-arg functions rejected,
> [lyric-lang#5004](https://github.com/nichobbs/lyric-lang/issues/5004),
> fixed in [v0.4.14](https://github.com/nichobbs/lyric-lang/releases/tag/v0.4.14)),
> bug 4 (NuGet dependency DLLs not copied to the output directory,
> [lyric-lang#5066](https://github.com/nichobbs/lyric-lang/issues/5066),
> fixed in [v0.4.15](https://github.com/nichobbs/lyric-lang/releases/tag/v0.4.15)),
> and bug 5 (wrong cross-package field/method metadata tokens —
> root-caused to an `async func` awaiting an unqualified call into a
> *later*-declared package, exactly this project's `CloudAgents.Docker` →
> `Lyric.Docker` shape, corrupting token bookkeeping for every package
> declared in between,
> [lyric-lang#5177](https://github.com/nichobbs/lyric-lang/issues/5177),
> fixed in [v0.4.17](https://github.com/nichobbs/lyric-lang/releases/tag/v0.4.17)).
> `CloudAgents.DbTests` (the suite that used to hit bug 5's corruption
> directly) now passes 11/11.
>
> **A sixth upstream bug, unrelated to bug 5's package-order mechanism, is
> now fixed**: `slice[T].append(x)` — the compiler's own documented idiom
> for building up a slice — used to throw `"unsupported method 'append'"`
> at runtime unconditionally, for any element type, in complete isolation
> (no packages, no async). Not a regression — it had been broken since at
> least v0.4.15 — just never runtime-exercised in this project until bugs
> 1-5 stopped masking it. Filed as
> [lyric-lang#5244](https://github.com/nichobbs/lyric-lang/issues/5244),
> **fixed in [v0.4.18](https://github.com/nichobbs/lyric-lang/releases/tag/v0.4.18)** —
> `CloudAgents.AuthTests` now passes 5/5.
>
> **A seventh upstream bug, found while diagnosing the one
> `CloudAgents.SessionTests` case bug 6's fix didn't clear (`Test Handler
> createSession validation`, previously indistinguishable from bug 6's
> symptoms), is now also fixed**: a package-scope (top-level) `val` with no
> explicit type annotation, initialized to a string literal, used to crash
> `.length` at runtime with `System.InvalidCastException: Unable to cast
> object of type 'System.String' to type 'System.Collections.IList'` —
> same-package, unqualified, no cross-package reference needed. Root-caused
> (with direct access to `nichobbs/lyric-lang`) to
> `lyric-compiler/msil/codegen.l`'s package-level val/const pre-scan
> defaulting an untyped declaration's MSIL type to `MObject` instead of
> inferring it from the initializer, which routed `.length` through a
> fallback that assumed any object-typed receiver is a List-backed slice.
> `src/handlers/sessions.l`'s `createSession` reads exactly such a `val`
> (`httpsPrefix`), which is why that one test case used to fail. Filed as
> [lyric-lang#5298](https://github.com/nichobbs/lyric-lang/issues/5298),
> **fixed in [v0.4.19](https://github.com/nichobbs/lyric-lang/releases/tag/v0.4.19)** —
> distinct from
> [lyric-lang#5258](https://github.com/nichobbs/lyric-lang/issues/5258) (a
> related but different MSIL bug, fixed a day earlier, about *cross*-package
> qualified `pub val` access; that fix didn't cover this same-package,
> untyped-inference gap). **All seven known upstream compiler bugs are now
> fixed** — `lyric test` is 24/24 across every suite for the first time in
> this project's history. See `docs/BUILD.md` "Compiler notes"/"Running
> tests" for full detail and evidence.
>
> Building the full project for the first time also surfaced one genuine
> bug in this project's own source: `vendor/lyric-docker/src/docker.l`
> called a nonexistent `unwrapResult(x)` function instead of the documented
> `x.unwrap()` method, at four call sites — never caught before because the
> compiler always crashed before type-checking this file. Fixed.
>
> The dependency/package structure itself is confirmed correct — all 12
> packages (API + Web + Docker) now compile together, with Lyric.Web/
> Std.Logging as published NuGet binaries and `vendor/lyric-docker`
> compiled as an ordinary local package (the published `Lyric.Docker`
> package lacks the container-lifecycle API this project needs — see
> `docs/BUILD.md`).

## Phase 1 — Core Loop ✅ complete

| Deliverable | Status | Where |
|-------------|--------|-------|
| API server (routes + handlers) | ✅ | `src/main.l`, `src/handlers/sessions.l` |
| Container management | ✅ | `src/docker_manager.l` |
| Session store | ✅ | `src/sessions/session_manager.l` |
| **SSE streaming** | ✅ added | `src/streaming/streaming.l` (runtime-verified), wired into `sendMessage` |
| **Base Docker image** | ✅ added | `docker/Dockerfile`, `docker/entrypoint.sh` |
| **Streaming web frontend** | ✅ added | `frontend/index.html` (fetch + SSE + ansi_up) |
| **Credential mount documented** | ✅ added | `docs/credentials.md` |

## Phase 2 — Session Management 🟡 started

| Deliverable | Status | Where |
|-------------|--------|-------|
| Session state machine | ✅ verified | `db_client.l` (`SessionStatus`, `SessionEvent`, `Transition`, `nextStatus`) — exhaustive, runtime-tested |
| Idle recycling decision | ✅ verified | `db_client.l` (`recycleDecision`, warm 5min / cold 1h windows) |
| Persistence SQL (owner-scoped) | ✅ verified | `db_client.l` (`insert/select/list/update/touch/delete/recover…Sql`) |
| SQLite schema | ✅ | `db_client.l` (`sessionsSchemaSql`) |
| Volume naming | ✅ | `db_client.l` (`workspaceVolumeBindFor`, `homeVolumeBindFor`, `homeMountPathForHarness`; the never-wired Phase-3 draft helpers were removed as dead code, #443) |
| Background sweep + concurrency control | ⬜ pending | needs `Std.Concurrency` + lyric-db wiring (runtime) |
| Multi-repo sessions | ✅ added | `session_repos` table (migration 0008), `db_client.l`/`repository.l` CRUD, `sessions.l` (`list/add/deleteSessionRepoHandler`, `extraReposEnvValue`), routes `GET/POST /api/sessions/{id}/repos` + `DELETE …/{rid}`; `EXTRA_REPOS` threaded through `docker_manager.l` to all four entrypoints (clone into `/workspace/repos/<name>`); frontend `LinkedReposPanel` — an agent can work across several checkouts in one run |

## Phase 3 — Multi-Tenancy & Security 🟡 started

| Deliverable | Status | Where |
|-------------|--------|-------|
| Bearer token extraction | ✅ verified | `auth.l` (`extractBearerToken`) |
| Whitelist access control | ✅ verified | `auth.l` (`isWhitelisted`, `parseWhitelist`) — not covered by `scripts/verify.sh`, but `lyric test`'s `auth_tests.l` now passes since [lyric-lang#5244](https://github.com/nichobbs/lyric-lang/issues/5244) (`slice[String].append()`) was fixed in v0.4.18 |
| Validation cache (TTL) | ✅ added | SQLite-backed, keyed by token SHA-256 — `github_token_cache` (migration 0007), `repository.l` (`cacheGitHubToken`/`cachedGitHubToken`), exercised by `oauth_tests.l` |
| Ownership enforcement | ✅ verified | `auth.l` (`ownsResource`) |
| GitHub `/user` response parsing | ✅ verified | `auth.l` (`parseJsonString/Number`, `indexOfFrom`) |
| Identity model | ✅ | `GitHubUser`, `AuthError` |
| Live `api.github.com/user` call | ✅ added | `github_api.l` (`httpGetWithBearer`) — direct `HttpWebRequest` externs; `Std.Http`'s documented surface has no request-header support, so the BCL binding route (the same one `crypto.l`/`nowMillis` use) unblocked this |
| GitHub OAuth login (web flow) | ✅ added | `oauth.l` (`exchangeCode` via `POST /api/auth/github/exchange`, config via `GET /api/auth/github/config`), frontend `lib/auth.ts` + `pages/AuthCallback.tsx` + Nav sign-in/out |
| Per-request identity | ✅ added | `AuthMiddleware` stamps the authenticated user id thread-locally (`Auth.setCurrentUserId`); the async Docker path takes the owner explicitly since thread-locals don't flow to worker threads |
| Per-user volumes | ✅ added | `db_client.l` (`workspaceVolumeBindFor`, `homeVolumeBindFor`) wired into `docker_manager.l` — OAuth tenants get `user-<id>-<harness>-home` + `session-<id>-<sessionId>-workspace`; the operator `default` identity keeps the legacy shared names (see `docs/credentials.md`) |
| Encrypted credential upload | ✅ added | write-only vault (`POST /api/credentials`, AES-256 at rest); `scripts/upload-credentials.sh` auto-detects keys, and `--claude-home` bundles the `~/.claude` subscription (OAuth) login as a base64 tar.gz credential (`CLAUDE_HOME_TARBALL_B64`) the claude entrypoint unpacks onto a fresh home volume — the one auth state an env-var key can't carry. See `docs/credentials.md` |

> "verified" = compiles **and** runtime-tested via `scripts/verify.sh` (CI runs
> it on every push). With the OAuth rows above, requests bearing a GitHub
> OAuth token now resolve a real per-tenant identity (`gh-<id>`), whitelisted
> via `CLOUD_AGENTS_WHITELIST`; the static `CLOUD_AGENTS_API_TOKEN` scheme
> remains the single-operator fallback. With OAuth configured, a request with
> no bearer is refused; with neither configured, every request is refused
> unless `CLOUD_AGENTS_ALLOW_UNAUTHENTICATED=1` (credential routes refuse
> regardless; `docs/CAPABILITY_AUDIT.md` §2.2).

## Phase 4 — GitHub Tools & Tool Packs 🟡 started

| Deliverable | Status | Where |
|-------------|--------|-------|
| GitHub MCP config | ✅ | `seed/mcp-servers/github.json` (disabled by default), gated by the Library's per-server `enabled` flag — supersedes the old always-on `docker/mcp.json.template` Phase-4 rendering, retired in #764/#765 for bypassing that gate. As of #768, this is a url-transport entry pointing at GitHub's hosted MCP endpoint (`https://api.githubcopilot.com/mcp/`) with an `Authorization: Bearer ${GITHUB_TOKEN}` header, not `npx @modelcontextprotocol/server-github` — that npm package is deprecated upstream. The new per-server `headers` field it needed is threaded through `src/handlers/library.l`/`src/db/repository.l`/`src/db/db_client.l` and rendered per-harness in `docker/inject-library.sh` |
| Auto-approval settings | 🟡 | `docker/settings.json.template` |
| Tool pack images | 🟡 | `docker/Dockerfile.rust`, `docker/Dockerfile.data` |
| Frontend GitHub panels | ✅ added | `frontend/src/components/GitHubPanel.tsx` (per-session repo/PR/CI status), `frontend/src/pages/Repos.tsx` (repo browser), `frontend/src/lib/github.ts` — browser-side calls to `api.github.com` with a locally-connected token (`frontend/src/pages/Integrations.tsx`), since the Lyric backend has no outbound HTTPS |

## Phase 5 — Deployment & Monitoring 🟡 started

| Deliverable | Status | Where |
|-------------|--------|-------|
| Compose topology | 🟡 | `deploy/docker-compose.yml`, `deploy/api.Dockerfile` |
| Reverse proxy + TLS | 🟡 | `deploy/Caddyfile` |
| VM provisioning | 🟡 | `deploy/install-docker.sh` |
| Persistent state | ✅ | `CLOUD_AGENTS_DATA_DIR` host dir (default `/var/lib/cloud-agents`) bind-mounted at the same path in both compose files; holds the SQLite DB, artifacts and attachments, which previously defaulted into the container layer and were lost on every redeploy. Upgrade steps in `deploy/RUNBOOK.md` |
| Backups | 🟡 | `deploy/backup.sh` now snapshots the DB online (`sqlite3 .backup` + integrity check) and archives artifacts/attachments alongside `user_data`; no off-server copy yet |
| Runbook | 🟡 | `deploy/RUNBOOK.md` |
| Automated e2e HTTP smoke test | ✅ added | `scripts/e2e-http.sh` (wired into `ci.yml`) starts the built server on a throwaway DB/port and curls a multi-param route (`/api/sessions/{id}/output/{offset}`) plus the proxy routes — the automated proof of multi-param dispatch that `@test_module` can't give (Web.Request isn't constructible in a test, #354), closing #442 |

## Phase 8 — Scheduled jobs 🟡 started

| Deliverable | Status | Where |
|-------------|--------|-------|
| `scheduled_jobs` table + CRUD | ✅ added | migration `0027_scheduled_jobs` (`db_client.l`/`repository.l`), `CloudAgents.Jobs` (`src/handlers/jobs.l`) |
| Maintenance trigger endpoint | ✅ added | `POST /api/maintenance/trigger-jobs` (`CloudAgents.Jobs.triggerDueJobsHandler`) — same "external scheduler polls a maintenance endpoint" idiom as container reaping/webhook delivery, since Lyric.Web has no in-process timer |
| Blocking (non-SSE) job run | ✅ added | `CloudAgents.Docker.runSessionMessageBlocking` — a no-live-viewer sibling of `streamSessionMessage` |
| `schedule_job`/`list_jobs`/`update_job`/`cancel_job` MCP tools | ✅ added | `shim/src/v2_transport.l`/`v2_client.l`/`v2_tools.l`/`main.l`; `schedule_job` always attaches the calling session, so "if it triggers again, continue this session" holds by construction |
| Tests | ✅ added | `tests/jobs_tests.l` (validation, owner scoping, schedule transitions, due-job scan) |
| Frontend panel | ⬜ not started | host + shim only in this phase, matching phases 6/7's own sequencing |

See `docs/phase8-scheduling.md` for the full design, including why a
cron-expression DSL was deliberately not built and the "compile-time only"
verification caveat (no `lyric` toolchain in the authoring environment —
same caveat class as several entries above before their own first real
compile).

## Phase 9 — Full-text message search ✅ complete

| Deliverable | Status | Where |
|-------------|--------|-------|
| `messages_fts` FTS5 index + sync trigger + backfill | ✅ added | migration `0028_message_search` (`db_client.l`/`repository.l`) |
| Safe MATCH-expression builder | ✅ added | `CloudAgents.Search.buildFts5MatchExpr` (`src/handlers/search.l`) — quoted-prefix tokens neutralize FTS5 query syntax, verified against the real vaulted SQLite build |
| `GET /api/search/messages?q=...` | ✅ added | `CloudAgents.Search.searchMessagesHandler`, owner-scoped via a join through `sessions` |
| Frontend search page | ✅ added | `frontend/src/pages/Search.tsx`, `api.searchMessages()`, nav entry |
| Tests | ✅ added | `tests/search_tests.l` (tokenizer/escaping, validation, matching, prefix search, cross-user isolation) |

See `docs/phase9-message-search.md` for the full design, including the
external `ctypes`-based verification of FTS5 availability and the escaping
scheme. Merged as PR #905, genuinely run through CI's real `lyric build`/
`lyric test` gate (unlike several earlier phases, which shipped
compile-time-only from an authoring environment with no local `lyric`
toolchain) — CI caught one real bug (a wrong hand-computed expected value in
`tests/search_tests.l`'s multi-word tokenizer test), fixed in the same PR,
confirmed green before merge.

## Phase 10 — Open PR (opt-in) 🟡 started

| Deliverable | Status | Where |
|-------------|--------|-------|
| `POST /api/sessions/{id}/open-pr` | ✅ added | `CloudAgents.OpenPr.openPrHandler` (`src/handlers/open_pr.l`) — compare-then-dedup-then-create against GitHub's own API, no local checkout inspection needed |
| Pure compare/dedup/create decision | ✅ added | `CloudAgents.OpenPr.decidePrAction` — a `PrDecision` union (`Reject`/`Reuse`/`Create`), unit-tested independent of any network call |
| Frontend "Open PR" button | ✅ added | `frontend/src/components/GitHubPanel.tsx`, `api.openPr()` — server-side only, no direct-browser fallback |
| Tests | ✅ added | `tests/open_pr_tests.l` (URL parsing, the pure decision logic, and every pre-network-call validation path) |
| Automatic PR-on-run-finish | ⬜ not started | deliberately deferred — see `docs/phase10-auto-open-pr.md` §2 |

See `docs/phase10-auto-open-pr.md` for the full design, including why this
first version is an opt-in button rather than automatic (no `docker exec`
capability to verify a run actually pushed anything, plus the noisy-PR risk
of firing on every run). An attempt to install the `lyric` toolchain locally
this session hit a known session-level MCP connection issue (`add_repo`
requiring approval with no prompt surfaced), so this relies on CI's `Build &
verify` job for its actual compile — and that job's first pass on this PR
genuinely failed with a real error (a `val` name colliding with an
already-imported function of the same name from `CloudAgents.OAuth`), fixed
in a follow-up commit alongside two real review findings (an unvalidated
branch name reaching raw GitHub API URLs, and two wasted API calls on the
already-on-default-branch path) — see §6 of the phase doc for detail.

## Phase 11 — Postgres and organisation tenancy ✅ complete

| Deliverable | Status | Where |
|-------------|--------|-------|
| Spec (ADR-008 phase 1) | ✅ merged (#1140) | `docs/phase11-postgres-tenancy.md` |
| Slice A: foundations | ✅ merged (#1156) | `src/pg/` (scopes/units, migration runner + `--migrate`, typed baseline schema with RLS and claim functions, self-check), `deploy/postgres/provision.sql`, `tests/pg_live_tests.l` (13 live cases), CI Postgres service |
| Slices B+C, prompts domain | ✅ merged (#1161) | `CloudAgents.PgStore.Prompts`, scope-taking prompt repository functions, `tests/pgstore_prompts_tests.l` |
| Slices B+C, library domain (profiles, skills, subagents, MCP servers) | ✅ merged (#1165) | `CloudAgents.PgStore.Library`, scope-taking library repository functions, `tests/pgstore_library_tests.l`; `decryptedCredentialsForProfile`'s Postgres version lands with the credentials domain |
| Slices B+C, credentials domain (vault, GitHub OAuth refresh, model-listing cache) | ✅ merged (#1166) | `CloudAgents.PgStore.Credentials` (user-scoped units, spec §4.3a), `UserScope`-taking repository functions, `CloudAgents.Auth.requestUserScope()`, `tests/pgstore_credentials_tests.l` |
| Slices B+C, sessions core and child tables (`sessions`, `session_routes`, messages and everything hanging off a session) | ✅ merged (#1169, #1171) | Sessions: `CloudAgents.PgStore.Sessions`, scope-taking `CloudAgents.SessionStore` functions (no more thread-local reads), and `session_routes` (with the owner's `user_id`), written with each session and used to resolve callback scope (`tests/pgstore_sessions_tests.l`). Child tables: messages, comments and todos (`CloudAgents.PgStore.Messages`, `tests/pgstore_messages_tests.l`); runs, linked repositories, groups, attachments, highlights and branching (`CloudAgents.PgStore.SessionData`, `tests/pgstore_session_data_tests.l`; branching is one transaction on Postgres and writes the new session's route). The cross-tenant stranded-run sweep and warm reaper land with the run heartbeats (row below); message full-text search belongs to the search domain. |
| Slices B+C, interactive requests (permission requests and rules, questions, progress, secret requests, artifacts, notifications, repo memory and tasks) | ✅ merged (#1174) | `CloudAgents.PgStore.Interactive`, `tests/pgstore_interactive_tests.l`; container callbacks run in the scope `authorizeCallbackToken` resolves from the session's route (`SessionStore.sessionRouteScope`), human handlers in `requestScope()`; capped memory/task writes are serialised per (tenant, owner, repo) on Postgres |
| Slices B+C, message search | ✅ merged (#1179) | `CloudAgents.PgStore.Messages.searchMessages` over the generated `messages.search_vector` (GIN), `tests/pgstore_messages_tests.l`; `Repository.searchMessages` now takes the user's raw term on both stores. Differences from FTS5 (compound tokens, accents) are in `docs/phase9-message-search.md` §8 |
| Slices B+C, webhooks and the GitHub token cache | ✅ merged (#1176) | `CloudAgents.PgStore.Webhooks` (tenant-scoped, per user) and `CloudAgents.PgStore.TokenCache` (the global `github_token_cache`, read before a tenant is known, unscoped units), `tests/pgstore_webhooks_tests.l`. Scheduled jobs and the graph-ingest outbox (cross-tenant claim functions) follow in their own PR |
| Slices B+C, session ledger (items, entries, feedback, GitHub sync state, policy cache, inbox) | ✅ merged (#1181); observer bookkeeping ✅ merged (#1187) | `CloudAgents.PgStore.Ledger`, `tests/pgstore_ledger_tests.l`; the ledger store functions take the session's tenant scope (`SessionContext.tenantScope`), the inbox the request's. A GitHub issue is owned per tenant. The observer bookkeeping (settings, state, pending passes, observer-session links) takes the observed session's scope: the route's for callbacks and passes, the request's for owner routes, the owner's in the run loop; an observer session is created in its observed session's tenant. Not yet: the cross-tenant maintenance scans (`sessionsToSync`, `pendingObserverSessions`), which wait on the multi-instance design decision |
| Slices B+C, captured session events | ✅ merged (#1184) | `CloudAgents.PgStore.SessionEvents`, `tests/pgstore_session_events_tests.l`; the session-event repository functions take the session's scope (the owner's in the run loop, the route's for observer passes, the request's for the events endpoint). The divergent-content check (#965) runs after each insert inside the unit, so it holds against concurrent appends too. The graph-ingest outbox follows with the cross-tenant claim functions |
| Slices B+C, scheduled jobs; several API instances (§5.3a) | ✅ merged (#1185) | `CloudAgents.PgStore.Jobs`, `tests/pgstore_jobs_tests.l`; the job repository functions and handlers take the caller's scope (callbacks: the session's route scope). `claim_scheduled_jobs` claims due jobs across tenants by advancing each one's schedule in the claiming statement, on both stores, so overlapping polls on any instance never fire a slot twice and an interrupted run is not re-fired; the startup `recoverStrandedScheduledJobs` sweep is removed. Owner decision recorded in the spec (§5.3a, §11.3) and ADR-008 |
| Slices B+C, graph-ingest outbox (cross-tenant drain under a 5-minute lease) | ✅ merged (#1191) | `CloudAgents.PgStore.GraphIngest`, `tests/pgstore_graph_ingest_tests.l`; drains claim rows through `claim_graph_ingest_outbox` (now returning the owner's `user_id`), the immediate attempt after an enqueue claims its one row, an outcome releases the lease, and `prune_graph_ingest_outbox` deletes delivered rows only. The SQLite store has the same claim semantics (`claimDueGraphIngest`, `claimGraphIngest`), so drains are safe on several instances (spec §5.3a) |
| Slices B+C, run heartbeats, stranded-run sweep and warm reaper (§5.3a) | ✅ merged (#1193) | The instance driving a run records itself and a 30 s heartbeat on the session (SQLite migration `0040_run_heartbeat`); `POST /api/maintenance/reap` takes over runs with no heartbeat for 2 minutes (`claim_stranded_runs` on Postgres), stops their containers, fails their runs and frees the sessions, and reaps idle WARM sessions under a lease (`claim_warm_sessions`), freeing the session before stopping its container. Startup no longer resets RUNNING/WARM sessions. `CloudAgents.PgStore.Sessions`, `tests/session_tests.l`, `tests/pgstore_sessions_tests.l` |
| Slices B+C, cross-tenant ledger-sync and observer listings (§5.3a) | ✅ merged (#1207) | `list_sessions_to_sync` and `list_observer_passes`: read-only listing functions returning scope keys, so a sweep finds work in every tenant; the existing per-session claims (`acquireSyncLease`, `claimObserverPass`) still take each session. `CloudAgents.PgStore.Ledger.sessionsToSync`/`pendingObserverSessions`, `tests/pgstore_ledger_tests.l` |
| Deployment: Postgres and the maintenance poller in both compose files | ✅ merged (#1211, #1216) | `postgres` service (`deploy/postgres.Dockerfile`, first-start `deploy/postgres/init.sh` runs `provision.sql`), one-shot `migrate`, `maintenance` poller (`deploy/maintenance.sh`), `CLOUD_AGENTS_API_TOKEN` required, `backup.sh` `pg_dump`; `deploy/COOLIFY.md`, `deploy/RUNBOOK.md`, spec §8 |
| Slice D: SQLite export | ➖ dropped | production holds no data worth keeping; the cut-over starts on an empty database (spec §7, §11.4) |
| Slice E: cut-over to Postgres | ✅ merged (#1223) | The repository, session and ledger facades delegate every store function to `CloudAgents.PgStore.*`; personal tenants provisioned on first authenticated request (`CloudAgents.PgStore.Tenancy`); the service requires `LYRIC_CONFIG_DB_CONNECTION_URL`; the SQLite driver, SQL builders, NuGet packages and native runtimes deleted (`CloudAgents.Db.DbError` is the store error); migration `0002_cutover`; every live suite runs against Postgres with a fresh user per test. Spec §9 E |
| Slice F1: organisation scope, native organisations and invitations | ✅ merged (#1230) | The auth middleware resolves the active organisation from `X-CloudAgents-Org` against an active membership (403 otherwise) and `CloudAgents.Auth.requestScope()` returns it; `/api/orgs` (list, create native, members, roles, removal and leaving, invitations, accept) in `CloudAgents.Orgs` over `CloudAgents.PgStore.Orgs`; sign-in records the GitHub login invitations are matched against. `tests/org_tests.l`, `scripts/e2e-http.sh`. Spec §5.2, §6.3, §6.4 |
| Slice F2: GitHub organisations and the hourly membership sync | ✅ merged (#1239) | `POST /api/orgs/github` connects an organisation the caller administers on GitHub (checked with their vaulted token) as a `github:<id>` tenant they own; sign-in reconciles `github` memberships with `GET /user/memberships/orgs`; `POST /api/maintenance/membership-sync` (polled by the maintenance service every 300 s) re-checks users whose sync is over an hour old via `claim_membership_sync`, and suspends their GitHub memberships when GitHub refuses the token. `CloudAgents.OrgSync`, `tests/org_sync_tests.l`. Spec §6.2 |
| Slice F3: organisation switcher and settings page | ✅ merged (#1232) | `apiFetch` sends `X-CloudAgents-Org` for a selected non-personal organisation (stored in localStorage; cleared when the server refuses the header); `OrgContext` loads `/api/orgs` and remounts the routed tree on a switch; the nav switcher (hidden with only a personal organisation); the `/orgs` settings page (organisations, members and roles, invitations with a one-time link, connect a GitHub organisation) and `/invite/:token`; the OAuth scope gains `read:org`. Spec §6.4 |

## Session ledger ✅ phases 1–4 complete

| Deliverable | Status | Where |
|-------------|--------|-------|
| Pure core: vocabularies, validation, ref normalisation, work-item state machine, raise-only severity policy, summaries | ✅ added | `CloudAgents.Ledger.{Model,StateMachine,Policy,Summary}` (`src/ledger/`) |
| Storage: migration `0037_session_ledger`, change cursor, optimistic transitions, claim-then-read feedback delivery, inbox query | ✅ added | `CloudAgents.Ledger.{Schema,Store}` |
| Operations, tolerant tool-argument decoding, repo `.agent-ledger.json` policy (default branch) | ✅ added | `CloudAgents.Ledger.{Service,ToolArgs,RepoPolicy}` |
| Agent callbacks + owner API + inbox routes | ✅ added | `CloudAgents.LedgerHandlers` (`src/handlers/ledger.l`), `src/main.l` |
| Eight `ledger_*` shim tools; agent todo / follow-up tools retired | ✅ added | `shim/src/ledger_tools.l`, `docker/session-tools-guide.md`, Codex prompt prefix |
| Next-run feedback nudge; ledger reviews in session attention | ✅ added | `nextRunPromptPrefix` (sessions + jobs), `sessionSummariesJson` |
| PWA: ledger panel, entry detail, inbox, review actions, review badge | ✅ added | `frontend/src/components/Ledger*.tsx`, `frontend/src/pages/Inbox.tsx` |
| Tests | ✅ added | `tests/ledger_{core,store,service,sync,observer}_tests.l`, `tests/observer_handlers_tests.l`, `shim/tests/ledger_tools_tests.l`, `frontend/src/**/Ledger*.test.tsx`, `Inbox.test.tsx`, `lib/ledger.test.ts` |
| Review follow-ups (#1061–#1064, #1066–#1074): glob boundaries, policy caps and tag checks, 404 vs no-access, cheap polls with SQL summaries, newest-first truncation, url and nudge fixes, clearer shim failures, five-copy tool-list CI check, UI polling fixes | ✅ added | same packages; forced-race retry, owner scoping on every human route, blocker notification and no-arguments MCP calls now tested (unit and e2e) |
| Phase 3 GitHub reconciliation: `agent:*` labels, one blocker comment per item edited in place, merged PRs finish items, closed issues unblock, label changes on GitHub requeue; operator-polled `POST /api/maintenance/ledger-sync` + owner `POST /api/sessions/{id}/ledger/sync` and a panel button | ✅ added | `CloudAgents.Ledger.{GitHubSync,GitHubPort,Sync}`, migration `0038_ledger_github_sync`, `tests/ledger_sync_tests.l` (in-memory GitHub fake), `docs/session-ledger.md` §9 |
| Phase 4 observer: a hidden agent session per observed session, on the harness/model/repo access the profile chooses, reads transcript windows and reports undeclared decisions/deviations/shortcuts/blockers; a deterministic core drops, dedups, matches to declared entries or stores undeclared (raised to review), provisional mid-run findings are matched retroactively; end-of-run and mid-run triggers, `POST /api/maintenance/observe`, Observe now, daily cap, narrowed observer container | ✅ added | `CloudAgents.Ledger.{Reconcile,ObserverWindow,ObserverPolicy,Observer}`, `CloudAgents.ObserverHandlers`/`ObserverDocker`, migration `0039_ledger_observer`, shim `observer_*` tools, entrypoints' observer mode, `tests/ledger_observer_tests.l` (fixture acceptance), `tests/observer_handlers_tests.l` (fake runner), `docs/session-ledger.md` §10 |

See `docs/session-ledger.md` for the design, the recon of how the source spec
(written for a Cloudflare Workers stack) maps onto this repo, and the
consolidation. Verified live end to end, not just by unit tests: the real
server plus the real `cloud-agents-shim` binary over stdio drove a batch
(register, progress, a shortcut, a blocked item, an illegal move rejected
in-band), the owner API rejected an entry, the agent collected that feedback
exactly once, and finishing the blocking item auto-unblocked the dependent
one; the PWA views were checked at phone width against the same server.

## Feature spaces MVP

Team-oriented feature spaces: a shared workspace per feature slice with an
owner-approved plan, a versioned interface contract, agent proposals the owner
decides, and a "Needs you" view. Guide: `docs/spaces.md`; plan:
`docs/superpowers/plans/2026-12-03-feature-space-mvp.md`. Verification levels
below are stated as run, not as hoped: "live-PG" means the suite ran against a
local Postgres 16 with `CLOUD_AGENTS_REQUIRE_LIVE_PG=1` (a skip would fail).

| Task | Deliverable | Status | Verified by |
|---|---|---|---|
| 1 | Pure model and rules (`src/spaces/model.l`) | done | `spaces_core_tests` (offline) |
| 2 | Migration `0012_spaces` (`src/pg/schema.l`) | done | `pgstore_spaces_tests`, live-PG (table and CHECK-vocabulary tests; not every CHECK is pinned) |
| 3 | Spaces, members, attached sessions store | done | live-PG; the `removeMember` lock is pinned as a statement, not by a concurrent run |
| 4 | Plans, contract, proposals store | done | live-PG; stale-draft refusal and exactly-one contract version tested sequentially |
| 5 | Space-scoped session and message reads | done | live-PG (`getSessionInSpace`, `listMessagesInSession`) |
| 6 | Space, member and session-attach handlers and routes | done | `spaces_handlers_tests` (live-PG), route wiring compiled |
| 7 | Plan, contract, proposal and needs-you handlers | done | live-PG; sequential double-decide only |
| 8 | Transcript read, pause, redirect | done, partly unverified | DB half live-PG (including pausing another member's session). **Docker half of pause (`stopPausedRun`) and the `finishCancelledRun` extraction are verified only by compile and code reading**: they need a Docker host |
| 9 | Plan gate on `createSession` (`spaceId`, `area`) | done | live-PG; existing session, main and jobs suites unchanged and green when run |
| 10 | Agent callbacks and `space_*` shim tools | done | `space_callbacks_tests` (live-PG), shim suites; the CI shim tool-list sync check was run locally and passes (27 tools in all four copies) |
| 11 | Frontend: spaces list and detail pages | done earlier (separate review) | frontend tests; not re-run here |
| 12 | Frontend: needs-you, agents panel, navigation | done earlier (separate review) | frontend tests; not re-run here |
| F1 | Frontend: Decisions, Plan, Contract and Activity tabs show loading and failure, not the empty state | done | frontend tests (7/7 in the touched file) |
| 13 | `docs/spaces.md`, `scripts/verify-spaces.sh`, this section | done | see below |

**End-to-end (`scripts/verify-spaces.sh`).** Run for real against the built
server (`bin/CloudAgents.dll`, started on a local port with a static API token)
and local Postgres, no Docker: create a space, plan gate refuses a backend
session (409), save and approve a plan (space becomes active), create a session,
raise a contract proposal through `callbacks/space/propose` with a session
token, decide it as owner, contract version 0 to 1; it printed `spaces: ok`.
Against a stopped API the same script fails with `spaces: FAIL ... could not
reach`. The callback token is test scaffolding (a `psql` update of
`session_routes.callback_token_hash`, because the runner that normally mints it
needs Docker). CI does not run this script yet (only `bash -n`).

**Not verified, stated plainly.**
- Real concurrent races: the harness has no threads, so two simultaneous
  deciders or approvers are not tested; the design relies on `FOR UPDATE` on the
  space row plus the version primary key (`src/pgstore/spaces.l`).
- Docker half of pause and `finishCancelledRun` (above).
- A live run of a space session on a Docker host (agent actually calling
  `space_*` tools from a container).
- The full `lyric test` was not run for this task (about 45 minutes); the
  suites listed above were run one at a time.

**Known gaps and deferred** (details in `docs/spaces.md`): only the creator is an
owner (the API grants contributor and viewer only); no HTTP route to remove a
member, change a role or move a space to done or archived; `space_propose` is
not blocked for done or archived spaces; existing `selected`-mode profiles must
be granted the three tools by hand; no quorum (`mayApprove` is the seam); no
mid-run injection (redirect lands at the next boundary); plan, contract and
proposal lists show only the newest 500 rows (no paging); `requestCancelInSpace` has no run-sequence guard.

## Recent hardening (2026-07)

- **Live output streaming.** `POST /api/sessions/{id}/messages` now streams the
  container's output as real SSE `data:` frames while the run executes, using
  `Lyric.Web 0.4.33`'s chunked-response API (`StreamingHandler` +
  `startStreaming`; the feature this project filed upstream — see
  `docs/upstream/lyric-web-streaming.md`). `CloudAgents.Handlers.streamSendMessage`
  drives the run lifecycle and hands the `ResponseWriter` to
  `CloudAgents.Docker.streamSessionMessage`, which polls the container's
  logs-so-far and writes each delta, stopping (and terminating the container)
  when `writeChunk` reports the client disconnected. The old buffer-the-whole-
  run handler is gone; the `/output` + `/output/{offset}` polling endpoints are
  kept only as a pre-first-chunk bridge and older-client fallback (the frontend
  hook drops to real chunks the instant they arrive). NOTE: compile-verified in
  CI; the live run loop itself isn't exercised by CI (no Docker), so it's
  runtime-verified manually — same class as the #354/#442 caveat.
- **Model-listing cache (#446).** The models proxy now caches each provider's
  raw listing per `(user, provider)` for 1h in `model_listing_cache` (migration
  0009), so the sequential provider fetch cost is paid at most once per window
  instead of on every call — `db_client.l`/`repository.l`
  (`cachedModelListing`/`cacheModelListing`), consumed in
  `proxy.l` (`cachedOrFetchedModelsBody`). Best-effort: a cache read/write
  failure falls back to a live fetch.
- **Multi-repo cleanup (#460).** Unlinking a repo now removes its checkout from
  `/workspace/repos` on the next run (the entrypoints reconcile — clone linked,
  prune unlinked — rather than only ever adding), and the UI's "Remove" makes
  the on-disk consequence explicit.
- **SQLite concurrency (WAL).** `sqlite_driver.l` now applies
  `PRAGMA journal_mode=WAL` + `busy_timeout=5000` on every connection
  (best-effort): readers and a writer no longer block each other, and a held
  write lock makes a connection wait rather than failing with `SQLITE_BUSY`.
  This is the cheap single-node win from the SQLite review — the store stays
  SQLite (single-VM/personal scale); the `db_client.l`/`repository.l` seam keeps
  a Postgres driver swap feasible if multi-node/HA is ever needed, and the
  TEXT-only driver (not SQLite itself) is the bigger constraint to revisit
  first.

Legend: ✅ done · 🟡 in progress / scaffolded · ⬜ not started
