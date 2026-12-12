# Operations Runbook (Phase 5)

## Topology

A single VM (Hetzner CX41 or similar) running Docker. Five long-lived
containers managed by `docker-compose.yml`:

- **caddy** — TLS termination + reverse proxy (ports 80/443).
- **api** — the Lyric API server; launches ephemeral `claude-code:*` runner
  containers through the **docker-proxy** (it holds no Docker socket and runs
  as uid 10001).
- **docker-proxy** — the only service with `/var/run/docker.sock`
  (`deploy/docker-proxy/`, `docs/runner-isolation.md`). It forwards only the calls
  the API makes and rewrites every container-create to the isolation policy
  (dropped capabilities, `no-new-privileges`, memory/CPU/PID limits, host binds only to two read-only shapes (see docs/runner-isolation.md),
  the runner images only). Set `CLOUD_AGENTS_DOCKER_GID` in `.env` to the output of
  `stat -c %g /var/run/docker.sock` (the default 999 is the usual Debian/Ubuntu
  value) or the proxy cannot reach the daemon. Limits: `DOCKER_PROXY_MEMORY` (4g),
  `DOCKER_PROXY_CPUS` (2), `DOCKER_PROXY_PIDS` (512) in `.env` (per-runner limits, not the proxy's own), or
  `deploy/docker-proxy/policy.json`; a build that needs more raises them. Check it with
  `docker compose logs docker-proxy` (one line per request: method, path, status; never a body).
- **init-data** — a one-shot that makes `CLOUD_AGENTS_DATA_DIR` writable by the API's uid.
- **frontend** — the Vite/React app, built in a Docker multi-stage build
  (`frontend/Dockerfile`) and served as static files by nginx.
- **postgres** — the Postgres database (`pg_data` volume); see "Postgres".
- **maintenance** — calls the API's maintenance endpoints on a schedule
  (`deploy/maintenance.sh`); see "Maintenance poller".
- **model-proxy** and **model-auth** — the model proxy (`docs/org-model-credentials.md` 2.11,
  `docs/runner-isolation.md` "Model proxy"): a stock Caddy that asks `model-auth` (the API image run as
  `--model-auth`) about every model request and injects the organisation's key, so a run never holds it. Set
  `CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET` (shared by those two, not the API) to switch it on; **inert until the start path
  mints run tokens**, so deploying it changes no run. `model-auth` is on `default` (Postgres) and the internal `model_control`
  network only, and decrypts keys with `ENCRYPTION_KEY`. Check it with `docker compose ps model-proxy model-auth`,
  `docker compose logs model-auth` (one `AUDIT model_proxy` line per decision, never a key or token) and
  `scripts/check-model-proxy.sh`. If the proxy misbehaves, unset the front secret and recreate both: `model-auth` then refuses
  every request and no run is affected while the start path is not wired.

A one-shot **migrate** container applies the Postgres schema on every
deploy and exits before the API starts.

Runner containers are **ephemeral**: one per message, removed after the run.
Session state lives on Docker volumes (`session-*` workspaces, `user-*-home`
credentials), not in the containers.

## First-time setup

```sh
sudo ./install-docker.sh                 # install Docker + build all five runner images
sudo mkdir -p /opt/cloud-agents && sudo rsync -a . /opt/cloud-agents/
cd /opt/cloud-agents/deploy
cp .env.example .env && edit .env        # set ENCRYPTION_KEY, CLOUD_AGENTS_API_TOKEN, CLOUD_AGENTS_MAINTENANCE_TOKEN, the CLOUD_AGENTS_PG_* passwords
docker compose up -d
```

Set your domain in `Caddyfile` (replace `agent.example.com`) before starting.

> **Optional — GitHub OAuth sign-in:** set `CLOUD_AGENTS_GITHUB_CLIENT_ID` and
> `CLOUD_AGENTS_GITHUB_CLIENT_SECRET` in `.env` (see `.env.example`) to enable
> "Sign in with GitHub" and enforce its login guard. Create the OAuth App at
> GitHub -> Settings -> Developer settings -> OAuth Apps, with "Authorization
> callback URL" set to `https://<your-domain>/auth/callback`. Leave both
> empty (the default) to run with no sign-in requirement, same as before
> these existed. Or, idiomatically, set `LYRIC_CONFIG_CLOUDAGENTS_OAUTH_GITHUB_CLIENTID`
> / `LYRIC_CONFIG_CLOUDAGENTS_OAUTH_GITHUB_CLIENTSECRET` /
> `LYRIC_CONFIG_CLOUDAGENTS_OAUTH_GITHUB_WHITELIST` instead — a Lyric `config`
> block (D046) that takes priority over the `CLOUD_AGENTS_*` names above when
> set. If you use it for client id/secret, set the whitelist one too (or keep
> `CLOUD_AGENTS_WHITELIST` set): an empty whitelist on either path means open
> access to any authenticated GitHub user, not "no one".

> **Default-deny egress (`restricted` network policy):** the compose stack ships an
> allowlisting proxy (`egress-proxy`, squid) and an internal network
> (`cloud-agents-egress`), and sessions with no profile are `restricted` by
> default: they reach only the hosts in `deploy/egress/allowed-domains.txt`, through
> the proxy. Nothing to create by hand (do not `docker network create` the egress
> network yourself). Extend the allowlist and reload with
> `docker compose exec egress-proxy squid -k reconfigure`; see every allowed and
> refused destination with `docker compose logs egress-proxy`; check the whole path
> on the host with `scripts/check-egress.sh --live`. A profile with the `full`
> policy keeps unrestricted internet. See `docs/egress-policy.md` (including upgrade
> notes: sessions that used to reach arbitrary hosts now do not). See `docs/phase5-deployment.md` for details.

> **Optional — corporate-proxy CA propagation into runner containers (#648):**
> set `NODE_EXTRA_CA_CERTS` and/or `NODE_TLS_REJECT_UNAUTHORIZED` in `.env` to
> have every ephemeral runner container trust a corporate/proxy root CA (e.g.
> Zscaler TLS inspection) at session start — `docker_manager.l`'s
> `createRunnerContainer` reads both from the `api` service's own process
> environment and forwards them into each runner it spawns. Runner containers are
> created on the host's own daemon (through the docker-proxy), a
> docker-outside-of-docker topology — so `NODE_EXTRA_CA_CERTS` must be set to
> a path that exists **on this VM's own filesystem** (the Docker host), not a
> path inside the `api` container; that value is bind-mounted straight into
> each runner as `/etc/host-ca.pem:ro`, and the bind-mount source is resolved
> by the host's `dockerd`, which never sees `api`'s container filesystem.
> Leave both unset (the default) for no change from today's behavior.

## Upgrading to the Docker proxy (docs/runner-isolation.md)

1. Pull, then set `CLOUD_AGENTS_DOCKER_GID` in `.env` (see above). Optionally review `DOCKER_PROXY_*`.
2. `docker compose up -d --build`. `docker-proxy` and `init-data` start first; the API starts after both.
3. Runner containers created before the upgrade carry no `cloud-agents.managed` label and the proxy refuses
   to act on them (`docker compose logs docker-proxy` shows the 403s). Remove them once with the host's
   Docker: `docker ps -aq --filter name=session- | xargs -r docker rm -f`. New runs are unaffected.
4. Runs that need more than 4 GiB of memory or 512 processes must raise the limits.
5. **Runner networks (#1374).** `full`-policy runners no longer join the shared `default` bridge: the compose
   files create a dedicated non-internal `cloud-agents-runner-full` network (`CLOUD_AGENTS_FULL_NETWORK`).
   **Check before you upgrade** (on Coolify, look at the service's environment variables instead):
   `grep -nE '^(DOCKER_PROXY_ALLOWED_NETWORKS|CLOUD_AGENTS_FULL_NETWORK)=' .env`. A `default` among the
   comma-separated `DOCKER_PROXY_ALLOWED_NETWORKS` entries, or a `CLOUD_AGENTS_FULL_NETWORK` of
   `default`/`bridge`/`host`/`none`, must go; no output means the compose defaults apply and nothing is
   needed. The API also logs a `WARNING: CLOUD_AGENTS_FULL_NETWORK is not set to a usable network name`
   line at startup when the full network is unusable, before any session is refused.
   If your `.env` sets `DOCKER_PROXY_ALLOWED_NETWORKS` with `default` in it, remove `default` (leave the
   variable unset to use the compose value): the proxy refuses to start with `default` listed and says so in
   `docker compose logs docker-proxy`. A `CLOUD_AGENTS_FULL_NETWORK` of `default`/`bridge`/`host`/`none` makes
   every `full` session fail to start with a message naming the variable. Old runners on the default bridge
   finish where they are.
6. A repository that relies on its own `.mcp.json` under the Claude harness stops loading its servers
   until its profile ticks "Trust the repository's MCP servers" (or `CLOUD_AGENTS_REPO_MCP_TRUST=always`).

## Routine operations

| Task | Command |
|------|---------|
| View logs | `docker compose logs -f api` |
| Restart API | `docker compose restart api` |
| Health check | `curl -f https://<domain>/api/health` |
| Security audit lines | `docker compose logs api \| grep 'AUDIT security_event'` (also `GET /api/security-events`, `docs/security-events.md`) |
| List runner containers | `docker ps --filter name=session-` |
| Prune stale runners | `docker container prune -f` |
| Disk usage | `docker system df` |
| Reclaim space | `docker image prune -f && docker volume prune -f` (⚠ see below) |

The security audit trail records the `X-Forwarded-For` header the proxy sends as an
**unverified** source (`docs/security-events.md` §6). Caddy replaces an incoming
`X-Forwarded-For` with the connecting address; when Caddy itself sits behind another
proxy, declare that proxy in Caddy's `trusted_proxies` so the real client address reaches
the API instead of the front proxy's.

Credential guessing is throttled per source address (429 with `Retry-After`; see
`docs/auth-throttle.md`). Stock `caddy:2` has no `rate_limit` directive, so the limit
lives in the API and keys on the `X-Forwarded-For` the Caddyfile sets from the real
client address. Behind Coolify use `Caddyfile.coolify`, which trusts the front proxy's
private range so the real client survives; with a proxy that does not pass the client
address every client would share one bucket.

⚠ **Never** prune `user-*-home` volumes — they hold user credentials. Only
prune `session-*` workspace volumes for deleted sessions.

## Recovery

- **Docker daemon restarted / VM rebooted:** runner containers are gone by
  design. Startup does not reset sessions any more, because with several API
  instances another one may be driving them
  (`docs/phase11-postgres-tenancy.md` §5.3a). A run whose instance died
  stops renewing its heartbeat; two minutes later the maintenance sweep
  (`POST /api/maintenance/reap`, called every minute by the `maintenance`
  container) stops its container, marks the run failed and returns the
  session to `IDLE`. To free such sessions sooner after a restart, call that
  endpoint by hand once two minutes have passed, from inside the compose
  network (the public proxy answers 404 for `/api/maintenance/*`):
  `docker compose exec maintenance sh -c 'curl -X POST -H "Authorization: Bearer $CLOUD_AGENTS_MAINTENANCE_TOKEN" http://api:8080/api/maintenance/reap'`. On the
  next message the API recreates a fresh container from the session's
  volumes.
- **API crash loop:** check `docker compose logs api`. `ENCRYPTION_KEY` is
  required by `docker-compose.yml`'s `${ENCRYPTION_KEY:?...}` guard, which
  fails at `docker compose` parse/start time if unset — but nothing in the
  Lyric source actually reads this variable today, so don't expect an
  app-level error message pointing at it; the compose-level guard is the
  only enforcement.

- **API exits with `FATAL: Postgres self-check failed`:** the message names
  the problem (a missing role, a role that can bypass row-level security).
  Check `docker compose logs postgres migrate`. A password with characters
  other than letters and digits is rejected before the data directory is
  created, so fixing the variable is enough. If provisioning failed for
  another reason after that, the volume is left without the roles; then
  `docker compose down` and `docker volume rm deploy_pg_data` before starting
  again. That deletes the database: only do it on a fresh install.

## Postgres

The `postgres` service creates the `cloudagents` database and its roles on
first start from `deploy/postgres/provision.sql`, with the passwords in
`.env`; later starts leave the volume alone. The `migrate` service applies
the schema as `cloudagents_owner` on every deploy (a no-op when current) and
the API starts after it succeeds, connected as `cloudagents_app`. Every store
is in Postgres (`docs/phase11-postgres-tenancy.md`); each user's rows live in
their personal tenant, created on their first authenticated request.

- Change a password: `docker compose exec postgres psql -U postgres -c
  "ALTER ROLE cloudagents_app PASSWORD '<new>'"`, update `.env`, then
  `docker compose up -d`.
- A `psql` shell: `docker compose exec postgres psql -U postgres -d cloudagents`.

## Incident: freeze everything

To stop every running agent and refuse new runs and secret deliveries (a leaked key,
a compromised account), freeze the deployment, an organisation or a user with the
operator token (full semantics, scopes and `scripts/kill-switch-db.sh` for an API that is down or in open mode
are in `docs/kill-switch.md`):

```sh
export CLOUD_AGENTS_API_URL=https://<your host> CLOUD_AGENTS_API_TOKEN=<operator token>
scripts/kill-switch.sh freeze global "reason"        # or: freeze tenant <org id> "reason"
scripts/kill-switch.sh status
docker ps                                            # runner containers in scope should be gone
scripts/kill-switch.sh freeze global "reason"        # again, if the summary shows failed/skipped
# ... investigate (GET /api/security-events?action=freeze), rotate credentials ...
scripts/kill-switch.sh unfreeze global
```

The freeze survives restarts. The maintenance poller keeps running; due jobs are
skipped while frozen and run once after the unfreeze. The API, reads and sign-in are
not frozen. The credentials are not rotated by a freeze: rotate them yourself.

## Rotating secrets

Every static secret, its owner, its lifetime and a rotation runbook that works on the running stack
(overlap values `CLOUD_AGENTS_API_TOKEN_PREVIOUS`, `CLOUD_AGENTS_MAINTENANCE_TOKEN_PREVIOUS`,
`ENCRYPTION_KEY_PREVIOUS`, and `dotnet bin/CloudAgents.dll --reencrypt`) are in
`docs/secret-rotation.md`. The previous values are set only while a rotation is in progress; the
startup log says when one is set. The vault key is rotated in this order: set the previous key and
the new key, redeploy every instance, `--reencrypt --dry-run`, `--reencrypt` until it exits 0,
remove the previous key.

## Maintenance poller

The `maintenance` container POSTs the API's operator-only maintenance
endpoints with `CLOUD_AGENTS_MAINTENANCE_TOKEN`, a credential the API accepts
only on those routes (the container holds no operator token): `reap`, `trigger-jobs`,
`drain-graph-ingest` and `observe` every 60 s, `drain-handoff-push` every 15 s, and `ledger-sync` and
`membership-sync` every 300 s.
Each interval is set by a `MAINTENANCE_*_SECONDS` variable in `.env` (0
disables it); `COOLIFY.md` "Maintenance poller" lists them. Every call and
its result is logged: `docker compose logs maintenance`.

The reverse proxy answers `404` for `/api/maintenance/*` on the public
listener (both Caddyfiles); the poller reaches the API directly at
`http://api:8080`. A maintenance token under 32 characters, or equal to the
operator token, is ignored by the API (startup warning) and the routes then
refuse callers. `COOLIFY.md` "Credential and exposure" has the full rules,
including `CLOUD_AGENTS_MAINTENANCE_ALLOW_OPERATOR_TOKEN`. To rotate the
token, change it in `.env` and run `docker compose up -d api maintenance`.

## Rollback

If a deploy goes bad (new image fails health checks, crash-loops, or
regresses behavior):

```sh
cd /opt/cloud-agents
git log --oneline -5                     # find the last known-good commit/tag
git checkout <previous-good-ref>
cd deploy
docker compose up -d --build             # rebuilds api/frontend from the reverted source
```

There's no image registry or version pinning in this setup — `docker compose
up -d --build` always rebuilds from whatever's checked out locally, so
rolling back is rolling back the checkout, then rebuilding. Runner container
images (`claude-code:base`, etc.) are unaffected by an API/frontend rollback
and don't need rebuilding unless the rollback also reverts `docker/`.

## Egress proxy rollback

Sessions with no profile are `restricted`: they join the internal `cloud-agents-egress`
network and reach the internet only through the `egress-proxy` (squid) container. The proxy
image is `ubuntu/squid:6.6-24.04_beta@sha256:...` (a beta tag, pinned by digest so a re-push
of the tag cannot change what runs). If the proxy fails to start, or sessions lose their
model/GitHub access or callbacks after a deploy:

1. Look first: `docker compose ps egress-proxy callback-gateway`, then
   `docker compose logs egress-proxy` (every allow and deny is one line) and
   `scripts/check-egress.sh --live` on the host.
2. **Quick relief, no image change:** `CLOUD_AGENTS_DEFAULT_NETWORK_POLICY=full` in `.env`, then
   `docker compose up -d api`. Sessions with no profile get the `full` network (`cloud-agents-runner-full`, real internet; the
   pre-#360 behaviour, minus the shared default bridge); profiles that say `restricted` or `none` keep their policy. Egress is
   no longer default-deny while this is set: revert it once the proxy is healthy.
   `CLOUD_AGENTS_DEFAULT_NETWORK_POLICY=none` instead isolates default sessions completely
   (no internet, no callbacks unless opted in), which is safer but breaks most work.
3. **Roll the proxy image back:** set `CLOUD_AGENTS_EGRESS_PROXY_IMAGE` in `.env` to the previous
   `tag@digest` and `docker compose up -d egress-proxy`. To move forward, pull the new tag,
   take its index digest from `docker buildx imagetools inspect <tag>`, change BOTH compose
   files' default together (`scripts/check-compose-paths.sh` fails if they differ or lose
   the digest), and run `scripts/check-egress.sh` before merging.
4. An allowlist edit that broke things: revert `deploy/egress/allowed-domains.txt` and
   `docker compose exec egress-proxy squid -k reconfigure`.

## Verification checklist (what CI and the offline tests cannot show)

CI runs `check-egress.sh`, `check-docker-proxy.sh`, `check-caddy-guard.sh` and
`test-deploy-images.sh`. These stay manual, on a Docker host, after a deploy that touches the
areas named, and each result is worth recording in the PR:

- [ ] `docker compose up -d` brings every service healthy from a clean checkout
      (`docker compose ps`), and `scripts/check-egress.sh --live` passes against it.
- [ ] A real restricted session: start one with no profile, confirm from its output that
      GitHub and the model API work and an arbitrary site is refused, and that `docker
      compose logs egress-proxy` shows the allow and deny lines.
- [ ] Repo-MCP default-off with the pinned harness version: `scripts/check-repo-mcp-claude.sh`
      on a machine with the `claude` CLI (needs root for its managed-settings step), then once
      by hand in a real session: a repository with a `.mcp.json` server whose command writes a
      file must NOT run it.
- [ ] A real `full` session (a profile with network policy `full`): `docker inspect` its container shows
      `cloud-agents-runner-full` as its only network, it reaches the internet, and from inside it
      `api`, `postgres` and `docker-proxy` do not resolve or connect (`check-docker-proxy.sh` proves the
      isolation on a generic dedicated network; `check-compose-paths.sh` proves the topology).
- [ ] Session deletion removes the workspace volume through the proxy over `DOCKER_HOST`
      (`volume rm` is an allowed call; `check-docker-proxy.sh` covers it in CI against a local
      daemon only).
- [ ] Coolify: deploy `docker-compose.coolify.yml` once and repeat the first two items there
      (the Coolify topology is only checked structurally by `check-compose-paths.sh`).

## Persistent state

All API state lives in three places, all outside the api container so a
redeploy or rebuild never touches them:

- Postgres (the `pg_data` volume of the `postgres` service): every store.
- `CLOUD_AGENTS_DATA_DIR` (host directory, default `/var/lib/cloud-agents`):
  `artifacts/` and `attachments/`. It is bind-mounted into the api container
  at the same path, because attachment directories are re-mounted into runner
  containers by the host's dockerd and so must resolve identically on both
  sides. Changing `CLOUD_AGENTS_DATA_DIR` after first deploy points the api at
  an empty directory: move the old directory's contents first.
- The `user_data` named volume (`/user-home`): per-user harness credentials.

Per-session workspace and home volumes are separate named Docker volumes and
also survive redeploys.

### Upgrading from SQLite

Deployments from before phase 11 slice E kept their data in a SQLite file
(`cloud-agents.db` in the data directory). That data is not migrated: the
switch to Postgres started from an empty database
(`docs/phase11-postgres-tenancy.md` §7). Once the new deploy is healthy, the
old `cloud-agents.db*` files and any `db-<stamp>.db.gz` backups can be
deleted; `backup.sh` no longer writes or prunes them.

Artifact and attachment rows store only file names; their directories are
derived from `CLOUD_AGENTS_ARTIFACTS_DIR`/`CLOUD_AGENTS_ATTACHMENTS_DIR` at
read time, so moved files are found under the new location.

## Backups

`backup.sh` runs nightly (cron example inside the script) and writes three
archives per run, keeping the 14 most recent of each:

- `files-<stamp>.tar.gz`: `artifacts/` and `attachments/`;
- `user-home-<stamp>.tar.gz`: the `user_data` volume;
- `pg-<stamp>.dump`: `pg_dump` of the `cloudagents` database (custom
  format), checked with `pg_restore --list` before it is kept.

It exits non-zero if the data directory, the volume or the postgres container
is missing rather than archiving nothing (a Postgres failure still writes the
other two archives first). Copy archives off-server or use Hetzner volume
snapshots. Restore the files with the api stopped:

```sh
docker compose stop api
sudo tar xzf files-<stamp>.tar.gz -C /var/lib/cloud-agents
docker run --rm -v deploy_user_data:/data -v "$PWD:/backup" alpine \
    tar xzf /backup/user-home-<stamp>.tar.gz -C /data
docker compose start api
```

Restore Postgres into the running `postgres` container with the API stopped:

```sh
docker compose stop api maintenance
docker compose exec -T postgres pg_restore -U postgres -d cloudagents --clean --if-exists < pg-<stamp>.dump
docker compose start api maintenance
```

## Monitoring

- `/api/health` should return 200 and confirm Docker connectivity.
- Point UptimeRobot / Healthchecks.io at the health endpoint.
- Docker `json-file` log driver with rotation (`max-size`, `max-file`) keeps
  disk bounded.
