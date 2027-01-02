# Deploying to Coolify

An alternative to the standalone-VM setup in `RUNBOOK.md`, for running this
app on a Coolify instance that also hosts other projects. Uses
`docker-compose.coolify.yml` / `Caddyfile.coolify` instead of
`docker-compose.yml` / `Caddyfile` — see the comments at the top of that
compose file for what differs and why.

## Setup

1. **Connect the repo.** In Coolify: Settings → Sources → add a GitHub App
   (Coolify pre-fills the webhook/homepage/redirect URLs) → install it on
   this repo.
2. **Create the resource.** New Resource → pick that source → select the
   repo and branch → build pack **Docker Compose** → set the compose file
   path to `deploy/docker-compose.coolify.yml`.
3. **Set environment variables** in the resource's Environment Variables tab
   (see `.env.example` for what each does):
   - `ENCRYPTION_KEY` (required — generate with `openssl rand -base64 32`)
   - `CLOUD_AGENTS_API_TOKEN` (required — generate with `openssl rand -hex 32`).
     Signing in with GitHub keeps working; the static token
     is an extra operator credential. The web UI has no field for the
     static token, so browser users need GitHub OAuth (below) to sign in.
   - `CLOUD_AGENTS_PG_SUPERUSER_PASSWORD`, `CLOUD_AGENTS_PG_OWNER_PASSWORD`,
     `CLOUD_AGENTS_PG_APP_PASSWORD` (required — letters and digits only,
     generate each with `openssl rand -hex 24`; see "Postgres" below)
   - `CLOUD_AGENTS_MAINTENANCE_TOKEN` (required — at least 32 characters,
     different from the operator token; generate with `openssl rand -hex 32`).
     The maintenance poller authenticates with it, and the API accepts it only
     on `/api/maintenance/*` (see "Maintenance poller" below).
   - Rotation (optional, only while rotating; `docs/secret-rotation.md`):
     `CLOUD_AGENTS_API_TOKEN_PREVIOUS`, `CLOUD_AGENTS_MAINTENANCE_TOKEN_PREVIOUS`, `ENCRYPTION_KEY_PREVIOUS`
     hold the value being retired next to the new one; remove each once nothing uses it.
   - `MAINTENANCE_*_SECONDS` (optional — poller intervals, see
     "Maintenance poller" below)
   - `CLOUD_AGENTS_WHITELIST` (comma-separated GitHub numeric user ids allowed
     to sign in) and `CLOUD_AGENTS_OPEN_SIGNUP` (optional). **An empty
     whitelist admits no GitHub user** (the operator token still works); set
     `CLOUD_AGENTS_OPEN_SIGNUP=1` (exactly `1`) to let any authenticated
     GitHub user in. A deployment that previously ran with an empty whitelist
     and relied on that being open must now set the flag. The API logs the
     active mode at startup.
   - `CLOUD_AGENTS_GITHUB_CLIENT_ID`, `CLOUD_AGENTS_GITHUB_CLIENT_SECRET`
     (optional — from a GitHub OAuth App with its callback URL set to
     `https://<your-domain>/auth/callback`; leave both empty to run with no
     sign-in requirement). Or, idiomatically, set
     `LYRIC_CONFIG_CLOUDAGENTS_OAUTH_GITHUB_CLIENTID` /
     `LYRIC_CONFIG_CLOUDAGENTS_OAUTH_GITHUB_CLIENTSECRET` /
     `LYRIC_CONFIG_CLOUDAGENTS_OAUTH_GITHUB_WHITELIST` instead (a Lyric
     `config` block, D046) — these take priority over the `CLOUD_AGENTS_*`
     names above when set. If you use the `LYRIC_CONFIG_*` names for client
     id/secret, also set the whitelist one (or keep `CLOUD_AGENTS_WHITELIST`
     set): an empty whitelist on either path admits no one unless
     `CLOUD_AGENTS_OPEN_SIGNUP=1`.
   - `CLOUD_AGENTS_DEFAULT_NETWORK_POLICY`, `CLOUD_AGENTS_RESTRICTED_NETWORK`, `CLOUD_AGENTS_FULL_NETWORK`
     (the dedicated non-internal network `full`-policy runners join; the compose file creates it. Do not
     put `default` in `DOCKER_PROXY_ALLOWED_NETWORKS` or here: both refuse it; when upgrading, delete any
     leftover `DOCKER_PROXY_ALLOWED_NETWORKS` entry that lists `default` from the service's environment, or the
     proxy will not start, see `deploy/RUNBOOK.md` "Upgrading to the Docker proxy" step 5),
     `CLOUD_AGENTS_EGRESS_PROXY`, `CLOUD_AGENTS_EGRESS_NO_PROXY` (all optional, with
     working defaults: **sessions with no profile are `restricted` by default**, and the
     compose file ships an allowlisting `egress-proxy` plus an internal
     `cloud-agents-egress` network, so restricted egress works out of the box. Extend
     `deploy/egress/allowed-domains.txt` for extra hosts; `full` is a per-profile
     opt-in. See `docs/egress-policy.md`, including the upgrade notes.)
   - `CLOUD_AGENTS_RUNNER_DNS` (optional; see `.env.example` — the default
     ("full"-policy) runner network is a bridge that can inherit the HOST's own
     `/etc/resolv.conf` rather than Docker's embedded DNS. On a host whose resolver is a
     loopback stub (`systemd-resolved`'s 127.0.0.53, common on Ubuntu — and
     the default on most Coolify hosts), that leaves runner containers
     unable to resolve external hosts (surfaces as `claude` reporting
     `Can't reach the API server`/`FailedToOpenSocket`). Cloud Agents pins
     `1.1.1.1`/`1.0.0.1` by default to sidestep this; set this var to
     override the list, or to `off` to disable the override — the right
     choice if this host's resolver already works and resolves internal/
     corporate/split-horizon names the public default can't)
   - `NODE_EXTRA_CA_CERTS`, `NODE_TLS_REJECT_UNAUTHORIZED` (optional,
     corporate-proxy TLS interception, #648) — `docker_manager.l`'s
     `createRunnerContainer` reads both from the `api` service's own process
     environment and forwards them into every runner container it spawns, so
     they must be set here (Compose doesn't forward arbitrary host env vars
     on its own). Since runners are created on the host's own daemon
     (docker-outside-of-docker, through the docker-proxy), `NODE_EXTRA_CA_CERTS` must name a path
     on the **Coolify host's own filesystem**, not a path inside the `api`
     container — it's bind-mounted straight into each runner as
     `/etc/host-ca.pem:ro`, and that bind-mount source is resolved by the
     host's `dockerd`, which has no visibility into `api`'s container
     filesystem. Leave both unset (the default) for no change from today.
   - `SERVICE_FQDN_CADDY_80` — Coolify manages this one itself once it
     detects the bare reference in the compose file; set your domain there,
     or leave it for Coolify to assign a subdomain.
4. **Enable auto-deploy** on push to whichever branch you want live. Every
   push fires the GitHub App's webhook, which Coolify verifies and redeploys
   from, posting a commit status back to GitHub.

## Postgres

The compose file runs Postgres as a service of this resource (`postgres`,
built from `deploy/postgres.Dockerfile`, data in the `pg_data` volume), not
as a separate Coolify database resource. On its first start with an empty
volume it creates the `cloudagents` database and its roles from
`deploy/postgres/provision.sql`, using the three `CLOUD_AGENTS_PG_*`
passwords. The one-shot `migrate` service then applies the schema as
`cloudagents_owner` and exits, and the API starts only after that succeeds.
It connects as `cloudagents_app` and checks at startup that the role cannot
bypass row-level security; if the check fails it logs `FATAL: Postgres
self-check failed` and exits.

Every store is in Postgres (`docs/phase11-postgres-tenancy.md`). The files
in `/var/lib/cloud-agents` are only artifact and attachment bytes; a
pre-Postgres deployment's `cloud-agents.db` there is no longer read and can be
deleted once the new deploy is healthy.

- The passwords take effect only when `pg_data` is first created. To change
  one later, run `ALTER ROLE <role> PASSWORD '<new>'` as `postgres` from the
  `postgres` container's terminal, then update the variable and redeploy.
- No port is published; only services in this resource can reach it.
- Coolify's scheduled database backups cover database resources only, not
  a compose service, so back it up with `backup.sh` (see "Backups").
- The container is limited to 1 GB of memory (`mem_limit`).

## Maintenance poller

The API has no in-process timer, so periodic work is done by POSTing its
operator-only maintenance endpoints. The `maintenance` service
(`deploy/maintenance.sh`) does that on a schedule, authenticating with its own
credential, `CLOUD_AGENTS_MAINTENANCE_TOKEN` (see "Credential and exposure"
below), reaching the API directly at `http://api:8080`:

| Endpoint | Interval (default) | Timeout (default) | What it does |
|---|---|---|---|
| `/api/maintenance/reap` | `MAINTENANCE_REAP_SECONDS` (60) | `MAINTENANCE_REAP_TIMEOUT_SECONDS` (1800) | frees sessions whose run died (no heartbeat for 2 minutes) and stops idle warm containers |
| `/api/maintenance/trigger-jobs` | `MAINTENANCE_TRIGGER_JOBS_SECONDS` (60) | `MAINTENANCE_TRIGGER_JOBS_TIMEOUT_SECONDS` (10800) | runs due scheduled jobs |
| `/api/maintenance/drain-graph-ingest` | `MAINTENANCE_DRAIN_GRAPH_INGEST_SECONDS` (60) | `MAINTENANCE_DRAIN_GRAPH_INGEST_TIMEOUT_SECONDS` (1800) | retries failed graph-ingest deliveries |
| `/api/maintenance/drain-handoff-push` | `MAINTENANCE_DRAIN_HANDOFF_PUSH_SECONDS` (15) | `MAINTENANCE_DRAIN_HANDOFF_PUSH_TIMEOUT_SECONDS` (1800) | makes the queued hand-off branch pushes (`CLOUD_AGENTS_HANDOFF_PUSH_DRAIN_LIMIT`, default 3, at most 20 a call) |
| `/api/maintenance/observe` | `MAINTENANCE_OBSERVE_SECONDS` (60) | `MAINTENANCE_OBSERVE_TIMEOUT_SECONDS` (10800) | runs queued ledger observer passes |
| `/api/maintenance/ledger-sync` | `MAINTENANCE_LEDGER_SYNC_SECONDS` (300) | `MAINTENANCE_LEDGER_SYNC_TIMEOUT_SECONDS` (3600) | reconciles ledger items with GitHub |
| `/api/maintenance/membership-sync` | `MAINTENANCE_MEMBERSHIP_SYNC_SECONDS` (300) | `MAINTENANCE_MEMBERSHIP_SYNC_TIMEOUT_SECONDS` (1800) | re-checks GitHub organisation memberships over an hour old, so a member removed on GitHub loses access within the hour |
| `/api/maintenance/prune-security-events` | `MAINTENANCE_PRUNE_SECURITY_EVENTS_SECONDS` (3600) | `MAINTENANCE_PRUNE_SECURITY_EVENTS_TIMEOUT_SECONDS` (1800) | deletes security audit events older than `CLOUD_AGENTS_SECURITY_EVENTS_RETENTION_DAYS` (opt-in: unset, blank, `0` or an invalid value keeps everything; a whole number of at least 30 turns pruning on, 400 is a sensible start), at most 100000 rows a call |

Set an interval to `0` to disable that endpoint. Each endpoint has its own
loop, so a long call (`trigger-jobs` runs due jobs inline) never delays the
others, and each call is abandoned after its endpoint's timeout, so a hung
connection cannot stall a loop for long. `trigger-jobs` and `observe` run
their work inline, hence their longer timeouts. The `maintenance` container's logs show every call and its result.

### Credential and exposure

- `/api/maintenance/*` is an operator control plane for the poller, never for
  browsers: both Caddyfiles answer `404` for it on the public listener, and the
  poller calls the API over the internal network.
- `CLOUD_AGENTS_MAINTENANCE_TOKEN` is accepted only on those routes; on every
  other route it is just an unknown bearer. The `maintenance` container is
  given this token and nothing else, so it holds no credential that works on
  any other route.
- The API ignores a maintenance token shorter than 32 characters or equal to
  `CLOUD_AGENTS_API_TOKEN` (and logs a warning at startup), so a bad value
  leaves the routes refusing callers, never open.
- Maintenance routes never admit a GitHub OAuth identity or open
  (`CLOUD_AGENTS_ALLOW_UNAUTHENTICATED`) mode.
- While a maintenance token is set, the operator token is not accepted on
  these routes. `CLOUD_AGENTS_MAINTENANCE_ALLOW_OPERATOR_TOKEN=1` accepts both;
  any other non-empty value (`0`, a typo) accepts the maintenance token only.
  With no maintenance token configured (a deployment not yet migrated), the
  operator token still works there, as before.
- To rotate, change the variable and redeploy the `api` and `maintenance`
  services together.

`reap` matters most: the API no longer resets sessions at startup, so after a
redeploy, crash or Docker restart, a session whose run was cut off stays
`RUNNING` until `reap` frees it (`docs/phase11-postgres-tenancy.md` §5.3a).

## Docker socket and the Docker proxy

Only the `docker-proxy` service mounts `/var/run/docker.sock`; `api` has no socket, runs as a
non-root user and reaches Docker through the proxy (`docs/runner-isolation.md`). The proxy
forwards only the calls the API makes and rewrites every container-create to the isolation policy
(dropped capabilities, `no-new-privileges`, memory, CPU and PID limits, host binds only to two read-only shapes, runner
images only), so a compromised `api` can no longer start a privileged container or touch your
other Coolify projects' containers: the proxy acts only on containers it created itself. The
blast radius of the **proxy** is still the whole host (it holds the socket), which is why it is a
small, non-root, read-only, capability-less service on a network with nothing but `api`. If that
matters more than convenience, put this app on its own VM instead of a shared Coolify host.

Set `CLOUD_AGENTS_DOCKER_GID` in the environment variables tab to the host's docker group id
(`stat -c %g /var/run/docker.sock`; the default 999 is common on Debian and Ubuntu). Tune the
per-runner limits (they apply to each runner container, not to the proxy) with `DOCKER_PROXY_MEMORY` (default 4g), `DOCKER_PROXY_CPUS` (2) and `DOCKER_PROXY_PIDS` (512).

### Coolify file mounts

Coolify never puts the repository's files at the host path of a bind mount: it registers every
single-file bind mount as a read-only "directory" storage record and makes an EMPTY directory there (so a
mounted `squid.conf` fails with "not a directory", and a directory mount of a repository folder holds only
empty directories where the files should be). Build contexts come from the clean clone and are fine. So
`docker-compose.coolify.yml` takes all its config through small images in `deploy/coolify/` (`caddy`,
`callback-gateway`, `model-proxy` and `egress-proxy` each `COPY` their config in), not bind mounts. Do not
add a bind mount of a repository file or directory to that file. The Docker socket and
`/var/lib/cloud-agents` are host paths outside the checkout and stay. Storage records left by an earlier
deploy cannot be deleted through the API and are harmless once nothing mounts them.

### Coolify networks: leave "Connect to Predefined Network" off

The application's "Connect to Predefined Network" setting (`connect_to_docker_network`) must stay **off**.
On, Coolify also attaches every container of the stack to the server-wide `coolify` network, where
Traefik, Coolify's own database (`coolify-db`, alias `postgres`) and every other application live. Docker's
DNS then answers the short service names this stack uses (`postgres`, `api`, `frontend`) with containers
from both networks. Seen on a live deploy: the API connected to `coolify-db` some of the time and got
`28P01: password authentication failed for user "cloudagents_app"` from a server that never logged it, so
the failures were intermittent, audit rows were lost (`store="store_failed"`) and a hand-off push row could
not be read.

With the setting off (the default) the stack runs on its own network and Coolify attaches only the proxy to
it, which is all Traefik needs. To check a running deploy, from the API container:

```sh
docker exec $(docker ps --format '{{.Names}}' | grep '^api-') getent ahosts postgres | sort -u
```

One address (plus its IPv6 form) is right. Two different addresses mean the stack shares a network with
another `postgres`. Do not "fix" a routing problem by turning the setting on.

Coolify has had bugs where a file-path bind mount lands as a directory instead of the real
file/socket. After the first deploy, confirm it worked on the **proxy**:

```sh
docker compose exec docker-proxy python3 -c "import os,stat; print(stat.S_ISSOCK(os.stat('/var/run/docker.sock').st_mode))"
```

If that prints `False`, the mount didn't come through as a socket, and the API's runs fail with
"the Docker daemon could not be reached" (502 in `docker compose logs docker-proxy`). Note
`/api/health` won't tell you that: `checkHealth()` (`src/handlers/sessions.l`) only probes the
database; the check above, or a first session, is how to catch it.

Containers created before the proxy existed lack its label and are refused: remove them once with
the host's Docker (`docker ps -aq --filter name=session- | xargs -r docker rm -f`).

## Model proxy (inert until the start path lands)

Two more services, `model-proxy` (a stock `caddy:2`) and `model-auth` (the API image run as `--model-auth`), are the model
proxy of `docs/org-model-credentials.md` section 2.11: the first asks the second about every model request and injects the
organisation's key, so a run holds only a per-run token. Set `CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET` (at least 32 characters,
`openssl rand -hex 32`) in the environment variables tab to switch it on; unset, `model-auth` refuses every request. It is
inert until the start path mints run tokens, so adding it changes no run. `model-auth` uses the same `ENCRYPTION_KEY`,
`ENCRYPTION_KEY_PREVIOUS` and `CLOUD_AGENTS_PG_APP_PASSWORD` as the API (it connects as the service role, never the owner) and sits on
the `default` and internal `model_control` networks only, with no published port; `model-proxy` joins the two runner networks.
Both are `exclude_from_hc` like the other helper services. To rotate the front secret, change it and redeploy: both services
are recreated together (`docs/secret-rotation.md`). Check it after a deploy with `docker compose logs model-auth` (a banner
says whether it will authorise anything) and `scripts/check-model-proxy.sh` on a Docker host.

## Runner base images

`docker-compose.coolify.yml` can build these directly (`claude-code-base`,
`codex-base`, `opencode-base`, `gemini-base`) — no manual `docker build` on
the host needed for whichever are enabled. Each is a normal Compose service
with `build:` pointed at the matching `docker/Dockerfile*`, but an explicit
`image:` tag overriding Compose's default `<project>-<service>` naming so
the built image lands under the exact name `imageForHarness()`
(`src/docker_manager.l`) looks for (`claude-code:base`, etc.) — and
`entrypoint: ["true"]` + `restart: "no"` so the "service" does nothing at
runtime beyond getting built. `claude-code-base` alone uses `context: .`
(repo root) rather than `./docker` like the other three: its Dockerfile
builds `cloud-agents-shim` in its own build stage from `shim/`, so it needs
both `docker/` and `shim/` in one build context (#601 — this used to be
staged externally by `scripts/build-docker.sh` before `docker build` ran,
which worked for a local `make docker` but not for Coolify's `docker compose
build`, since nothing there ever ran that staging step; it's now built
inside the Dockerfile itself, so any orchestrator works standalone).

**All five runner images build unconditionally** — `claude-code-base`,
`codex-base`, `opencode-base`, `gemini-base`, and `antigravity-base` all deploy on every push,
no `COMPOSE_PROFILES` setting required, so a fresh deployment offers every
harness immediately instead of reporting the other four unavailable in
`GET /api/harnesses` / the frontend picker.

This wasn't always safe: `docker compose build` (how Coolify invokes it, no
service argument) builds every *active* service in one shot, and a failure
in *any one* fails the whole command, blocking `api`/`frontend`/`caddy`
from deploying too, not just the broken harness. This happened for real
once — `Dockerfile.codex`'s `npm install -g @openai/codex` failed mid-build
against an unpinned `@latest` and took the entire deploy down with it, even
though nothing about `api`/`frontend` had changed — which is why
`codex-base`/`opencode-base`/`gemini-base` used to be gated behind Compose
`profiles:` (opt-in only, off by default). Both root causes of that
failure are now handled at the source by `docker/install-harness-cli.sh`
instead of worked around. Each install retries three times against transient
npm-registry failures. The newest release at least a week old (a
cool-down against compromised releases) is checked against the flags
cloud-agents passes it, and if it fails, the last known-good release is
installed instead, with a warning in the build log, so a breaking CLI release
doesn't fail the build (`docs/delegation.md`, "CLI versions").

If a harness image ever fails to build again despite that:

1. Reproduce standalone — `docker build -f docker/Dockerfile.codex .` (repo-root context — all five runner images build the shim from shim/, #601)
   (swap in the relevant Dockerfile) — to isolate and fix the real problem.
2. If you need to unblock a deploy immediately while you do that, comment
   out that one service block in `docker-compose.coolify.yml` and redeploy
   — that harness will 404 at container-creation time until you restore it,
   but `api`/`frontend`/`caddy` and the other harnesses deploy unaffected.
   Prefer this targeted, temporary fix over reintroducing blanket
   `profiles:` gating for everyone.

### Picking up a newer Lyric release

`claude-code-base`'s Dockerfile (`docker/Dockerfile`) auto-resolves the
latest `lyric-lang` release at build time by default rather than pinning a
version (`--build-arg LYRIC_VERSION=X.Y.Z` still overrides this). Like any
other `RUN` instruction, that resolution is cached — once a layer for it
exists, an ordinary redeploy reuses it and keeps whatever version it first
resolved to, rather than re-checking for a newer release. A normal push
only invalidates that cache if something upstream changed (`shim/`,
`MIN_LYRIC_VERSION`, or the base image digest) — otherwise you're on
whatever "latest" resolved to the first time this image built on this host.

To force a fresh resolution: Coolify's per-deployment **"Force rebuild
(without cache)"** option (also settable persistently via the app's
Build → Advanced → **"Disable Build Cache"** toggle) adds Docker's
`--no-cache` flag, which re-runs every layer including this one. There have
been open Coolify bugs where this toggle doesn't take effect on
webhook-triggered auto-deploys specifically (see
[coollabsio/coolify#6133](https://github.com/coollabsio/coolify/issues/6133)) —
if a manual "Force rebuild" from Coolify's UI doesn't pick up a newer
release either, that's a Coolify-side caching bug to chase, not something
this Dockerfile can work around.

Enabled services show as **"Exited (0)"** in Coolify's service list —
that's the intended behavior, not a failure; only the built image matters.
Each runner-image service also sets Coolify's documented `exclude_from_hc:
true` flag (#516) so Coolify's own healthcheck evaluation skips it rather
than treating the non-restarting exited container as an unhealthy/failed
deployment signal — see
[Coolify's Docker Compose docs](https://coolify.io/docs/knowledge-base/docker/compose),
which use the same one-shot-service shape (a `migrate` container) as their
own example. All five runner Dockerfiles (`docker/Dockerfile`,
`docker/Dockerfile.codex`, `docker/Dockerfile.opencode`,
`docker/Dockerfile.gemini`, `docker/Dockerfile.antigravity`) build natively
for whichever platform `docker build`/`docker compose build` runs on — none
of them force `--platform=linux/amd64` any more. This used to force
`linux/amd64` unconditionally (which meant QEMU user-mode emulation on an
arm64 Coolify host — see `docker/Dockerfile`'s header comment for the
production failure that motivated dropping it); Lyric publishes
`linux-arm64` releases and the Node-based harness CLIs install cross-arch,
so there's no reason to force emulation on any of the five images on an
arm64 host today.

## Backups

Artifact and attachment bytes live in the host directory
`/var/lib/cloud-agents`, bind-mounted into the api container at the
same path, so redeploys keep them. Unlike the standalone
compose file, the Coolify one cannot take the directory from
`CLOUD_AGENTS_DATA_DIR`: Coolify rejects a volume path containing `${`. To
use another directory, change every `/var/lib/cloud-agents` in
`docker-compose.coolify.yml` together (the two path variables and both
sides of the mount), and export the same path as
`CLOUD_AGENTS_DATA_DIR` when running `backup.sh`. Upgrading a pre-Postgres
deployment: see `RUNBOOK.md` "Upgrading from SQLite".

`backup.sh` defaults to volume name `deploy_user_data` — Compose's
`<project>_<volume>` naming when run from a directory literally called
`deploy`, which is how the standalone-VM setup invokes it. Coolify assigns
its own project name, so the real volume will be named differently. Find it
with `docker volume ls | grep user_data` after first deploy, then either
edit `USER_DATA_VOLUME` in your cron invocation or export it before running
`backup.sh` — the script accepts it as an override
(`VOLUME="${USER_DATA_VOLUME:-deploy_user_data}"`). Skipping this doesn't
error: `docker run -v <wrong-name>:...` silently creates and archives an
empty volume, so backups would look like they're working while being empty.

`backup.sh` also dumps Postgres with `pg_dump` from the running postgres
container, which it finds by name (`PG_CONTAINER`, default
`deploy-postgres-1`). Coolify names containers differently; find the name
with `docker ps --format '{{.Names}}' | grep postgres` and export
`PG_CONTAINER` before running `backup.sh`. A wrong name fails the backup
rather than skipping the dump.

## Everything else

Routine operations and recovery notes in `RUNBOOK.md` apply unchanged —
they operate on the same container roles regardless of which compose file
brought them up.
