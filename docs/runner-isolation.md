# Runner container isolation and Docker socket mediation

Status: implemented (the proxy, the compose and image changes and the repository MCP trust); the CI checks run on Docker. Related:
`docs/runner-credentials.md` (what a run is handed), `docs/egress-policy.md` (where a run can
connect), `docs/kill-switch.md`, `docs/credentials.md`.

## Problem

A runner container is where model-chosen commands run, often with approvals bypassed
(`codex --dangerously-bypass-approvals-and-sandbox`, `gemini --yolo`, delegated Claude workers
with `--dangerously-skip-permissions`). The container is therefore the only boundary, and today
the boundary is whatever the library defaults happen to be, and the thing that creates it is
reachable by anyone who owns the API process.

1. **The create call sets almost nothing.** `Lyric.Docker`'s container-create body carries the
   image, the environment, the binds, the network mode and DNS, and nothing else (below). No cap
   drop, no `no-new-privileges`, no memory, CPU or PID limit, no read-only root, no seccomp
   choice: the effective values are the daemon's defaults. A runaway or hostile run can fork-bomb
   the host's PID space or exhaust its memory.
2. **The API holds the Docker socket and runs as root.** `deploy/docker-compose.yml` mounts
   `/var/run/docker.sock` into the API container and `deploy/api.Dockerfile` has no `USER`. The
   socket is root on the host: a compromised API process (or a bug in it) can create a privileged
   container with the host filesystem mounted. Nothing between the API and the daemon says no.
3. **A cloned repository's `.mcp.json` is trusted.** `docker/entrypoint.sh` pre-accepts the
   workspace trust dialog so `permissions.allow` is honoured, and that same flag governs
   whether a repository-root `.mcp.json` is auto-loaded. A repository can define an MCP server
   whose command is run **at startup, without any tool-permission prompt**, with the run's
   environment (model keys, `GITHUB_TOKEN`).

## What `Lyric.Docker` sets today (investigated)

`Lyric.Docker` is a NuGet package (`lyric.docker/0.7.16`, `lib/net11.0/Docker.dll`; only the
assembly ships, no `.l` sources). Its public surface, read from the manifest embedded in the
assembly and its string literals:

- **Create:** `createContainer`, `createContainerWithNetwork`, `createContainerWithNetworkAndDns`
  (and the `createContainerBody*` builders). The body is exactly
  `{"Image":…,"Env":[…],"HostConfig":{"Binds":[…],"NetworkMode":"…","Dns":[…]}}`
  (the literals `{"Image":"`, `","Env":`, `,"HostConfig":{`, `"Binds":`, `,"NetworkMode":"`,
  `,"Dns":` are the only body fragments in the assembly). The functions take no other
  parameter, and there is **no `hostConfigOverride`-style argument**: the assembly has a
  `hostConfigOverrideSupported` symbol, but no public function accepts an override. So with this
  package the API **cannot** pass `CapDrop`, `CapAdd`, `SecurityOpt`, `Memory`, `MemorySwap`,
  `PidsLimit`, `NanoCpus`, `ReadonlyRootfs`, `Privileged`, `Devices`, `Tmpfs`, `UsernsMode`,
  `Labels`, `Cmd`, `Entrypoint` or `User`, and cannot stop the daemon applying its defaults.
  It does validate: `allBindsValid` (bind shape), `allEnvEntriesHaveEquals`, a non-empty image.
- **Other calls**, each at API version prefix `/v1.40` (the literal): `GET /_ping`,
  `GET /info`, `GET /containers/json`, `GET /images/json`, `POST /containers/{id}/start`,
  `POST /containers/{id}/stop?t=N`, `POST /containers/{id}/wait`,
  `DELETE /containers/{id}?force=true`, `GET /containers/{id}/logs?stdout=true&stderr=true`,
  `GET /containers/{id}/json` (to learn whether the container has a TTY, for log demultiplexing).
- **Transport:** a unix socket (`/var/run/docker.sock`, `.raw`, rootless) or **plain-HTTP TCP**
  (`makeDockerClientTcp("host:port")`, `DOCKER_HOST=tcp://host:port`). No TLS, no custom headers.

What this repository actually calls (`src/docker_manager.l`, `src/handlers/freeze*.l`): create
(`createContainerWithNetworkAndDns` for runs, `createContainerWithNetwork` with network `none` for
inspect containers), `startContainer`, `stopContainer`, `waitContainer`, `removeContainer`,
`getContainerLogs`; and one shell-out, `docker volume rm session-…-workspace`
(`deleteWorkspaceVolume`), which uses the Docker CLI baked into the API image against the same
daemon. **Nothing in the code lists containers, pulls or builds images, execs, attaches, copies
files, or creates networks or volumes** (volumes are auto-created by a bind in the create call).

Consequence: closing the gap through `Lyric.Docker` would need an upstream release that adds a
host-config parameter, and would still leave the socket in the API. The design below does not
depend on it.

## Threat model

Assumed attacker: (a) code running inside a runner container, with whatever the container can
reach; (b) an attacker who has achieved code execution **in the API process** (an injection, a
dependency, a bug in a handler), which is the realistic precondition for abusing the socket.
Not assumed: a compromised Docker host, a kernel or runtime escape from a correctly configured
container, a compromised proxy image supply chain beyond the pinned base.

| Threat | Today | After |
|---|---|---|
| API compromise creates a privileged container or mounts the host root | yes: it has the socket, as root | the API has no socket; the proxy refuses `Privileged`, host binds other than two exact read-only shapes (below), host namespaces, devices, extra capabilities, other images |
| API compromise stops or removes a non-runner container (the database, the proxy itself) | yes | the proxy acts only on containers it created (label check), so no |
| A runner forks without limit or allocates all memory | possible | `PidsLimit`, `Memory` (and no swap) and CPU are set on every create, whatever the client sent |
| A runner gains privilege (setuid binary, file capabilities) | possible | all capabilities dropped but the five the entrypoint's root phase needs, and `no-new-privileges` |
| A hostile `.mcp.json` runs a command before any prompt | yes (claude) | off by default; a profile must opt in |
| A runner binds a host path or another tenant's volume | the API chooses the binds | only volume names matching the runner patterns with fixed targets, plus two read-only host shapes: `<attachments root>/<session id>` and one exact CA file |
| A compromised API deletes another session's workspace volume | yes | removal is refused while an unmanaged (non-runner) container mounts it. **Still possible** for another session's volume that only managed runners (or nothing) use: names carry no ownership the proxy can check |
| A compromised API mounts ANOTHER user's workspace or home volume read-write | yes | **still possible**: the proxy checks the name pattern, not who owns it. Names carry user and session ids; the proxy cannot know which belong together |
| A compromised API starts many containers or creates many volumes | yes | containers: capped by `DOCKER_PROXY_MAX_CONTAINERS` (default 64, 429 beyond). container creates are serialised with their budget check, so concurrent creates cannot overshoot the cap. Volumes: **not capped** (a bind auto-creates a volume); disk exhaustion is a residual |
| A runner reaches other containers on the default bridge | yes | closed (#1374): the shared `default` bridge is not an allowed runner network. `restricted` runners join the internal `cloud-agents-egress` network, `full` runners the dedicated non-internal `cloud-agents-runner-full` network (`CLOUD_AGENTS_FULL_NETWORK`) whose only service is the callback-only gateway: not the API, postgres, the docker proxy or the frontend. The proxy refuses to start if `default` is listed and refuses a create that names it or omits the network |
| A compromised API plants a symlink in the attachments directory | not applicable | refused: every component is `lstat`ed, symlinks are refused (below); a swap between check and the daemon's resolution is a documented residual |

## Options considered

**A. Extend `Lyric.Docker` upstream** (the ticket's first proposal). Correct in the long run and
useful to every user of the package, but it needs a release of a package we do not own, a floor
bump (`MIN_LYRIC_VERSION`/NuGet floor), and it only fixes item 1: the socket stays in the API.
Kept as a follow-up (it would let the API state the policy itself, with the proxy as the
enforcement that does not trust it).

**B. A stock socket proxy** (`tecnativa/docker-socket-proxy`, HAProxy based). Allows or denies
endpoints by path prefix and method. It cannot look inside a request body, so it cannot force
`CapDrop`, deny `Privileged` or restrict binds: "POST /containers/create allowed" means
"anything allowed". Rejected: it fails the one requirement that matters.

**C. A purpose-built mediating proxy** (recommended, built here). A small service that exposes
exactly the endpoints the API calls, **rewrites or rejects `POST /containers/create` bodies to
the isolation policy whatever the client sent**, and denies everything else. It needs no
upstream change, can be unit-tested without Docker (a fake daemon on a unix socket), and
enforces policy even if the API is compromised. Cost: a component we maintain (about 600 lines,
standard library only).

**Recommendation: C**, with A as a later hardening. Language: **Python 3, standard library only**
(`http.server`, `http.client` over a unix socket, `json`, `ipaddress`). Chosen over Go and Node
because it needs no toolchain beyond a pinned `python:3.12-slim` image, has no third-party
dependencies to pin or audit, is buildable and testable in CI and on a laptop with `python3 -m
unittest`, and is short enough to review in one sitting. The proxy is not on the hot path of a
model call (it sees a handful of requests per run), so performance is irrelevant.

## Design

### The proxy (`deploy/docker-proxy/`)

```
api ──tcp (docker_control network, internal)──▶ docker-proxy ──unix socket──▶ dockerd
```

- Listens on TCP `0.0.0.0:2375` **inside an internal network** (`docker_control`) that only the
  `api` and `docker-proxy` services join; no published port. Runner containers are never on it.
  (The API's client speaks plain HTTP over TCP, so there is no TLS and no credential header; the
  boundary is the network, exactly as it is for the Postgres connection.)
- The only service with the daemon socket. It runs as a non-root user with `group_add` of the
  socket's group, `read_only: true`, `cap_drop: [ALL]`, `no-new-privileges`, a small memory cap,
  and a `tmpfs` for `/tmp`.
- Default deny. **Endpoints** (after stripping an optional `/v1.NN` prefix; a request that
  differs by one byte from these is refused with 403):

  | Method and path | Notes |
  |---|---|
  | `GET`, `HEAD` `/_ping` | the CLI and the client probe it |
  | `POST /containers/create` | body validated and **rewritten** (below); no query |
  | `POST /containers/{id}/start` | |
  | `POST /containers/{id}/stop?t=N` | `t` an integer 0 to 3600 |
  | `POST /containers/{id}/wait` | long poll, streamed; `condition` only a known value |
  | `DELETE /containers/{id}?force=true` | `force` and `v` only |
  | `GET /containers/{id}/logs?stdout=true&stderr=true` | `follow`, `since`, `until`, `timestamps`, `tail` also |
  | `GET /containers/{id}/json` | inspect; `size` only |
  | `DELETE /volumes/{name}` | only names matching the workspace-volume pattern; `force` refused; **refused (403) while any container that is not labelled `cloud-agents.managed` mounts the volume** (the proxy lists containers filtered by that volume first). Residual: volumes carry no label (a bind auto-creates them), so a volume used only by another session's runner, or by nothing, is not told apart from one's own |

  Everything else is refused: `images/*` (no pull, no build, no `images/json`), `exec`, `attach`,
  `archive`, `kill`, `restart`, `update`, `rename`, `top`, `stats`, `export`, `commit`,
  `networks/*`, `volumes/create` and the other volume calls, `containers/json` (listing),
  `info`, `version`, `events`, `system/*`, `swarm`, `secrets`, `plugins`, `build`, `session`.
  No `Upgrade` or hijacked connection is supported (nothing the API calls needs one).
- **Container identity.** The proxy stamps every container it creates with the label
  `cloud-agents.managed=1`, and `start`, `stop`, `wait`, `delete`, `logs` and `json` are refused
  unless the target carries it (one inspect against the daemon, cached for the positive answer).
  A compromised API therefore cannot stop, read the logs of or delete the database or the proxy.
  Containers created before the proxy existed lack the label; they are refused and must be
  removed by an operator with the host's Docker CLI (documented in the upgrade notes).
- **Path and query hygiene.** The path must match a strict pattern; a `%`, `..`, `//`, `\`, `;`,
  NUL or other control character, or a path longer than 256 bytes, is refused before any parsing.
  Query strings are parsed strictly (no repeated keys, only the listed keys). A container id is
  hex of 12 to 64 characters or a name matching Docker's own pattern.
- **Bodies are re-serialised.** The create body is parsed once (duplicate keys refused), checked,
  rewritten, and the proxy forwards **its own serialisation**, never the client's bytes, so what
  Docker parses is exactly what was validated. Size cap 4 MiB (the prompt travels in `Env`).
- **Streaming.** `wait` and `logs` are copied through without buffering and re-chunked for the
  client; the upstream connection is closed if the client disappears.

### The create policy

Fields the **client may send** (anything else is a 403 naming the field):
`Image`, `Env`, and in `HostConfig` only `Binds`, `NetworkMode`, `Dns`; plus **policy-owned**
fields the proxy overwrites. A client that sends a policy-owned field with a *wider* value
(`Privileged: true`, a `CapAdd` outside the policy) is refused rather than silently narrowed, so
a bug or an attack shows up as an error; any other value is replaced by the policy's.

| Field | Policy |
|---|---|
| `Image` | must equal one of the allowlisted runner images (default `claude-code:base`, `codex:base`, `opencode:base`, `gemini:base`, `antigravity:base`) |
| `HostConfig.Privileged` | forced `false`; `true` refused |
| `HostConfig.CapDrop` | forced `["ALL"]` |
| `HostConfig.CapAdd` | forced to the minimal set below; anything outside it refused |
| `HostConfig.SecurityOpt` | forced `["no-new-privileges:true"]` |
| `HostConfig.Memory`, `MemorySwap` | forced to the policy (default **4 GiB**, swap equal to memory, i.e. none) |
| `HostConfig.PidsLimit` | forced (default **512**) |
| `HostConfig.NanoCpus` | forced (default **2 CPUs**) |
| `HostConfig.ReadonlyRootfs` | policy value, default **false** (see below) |
| `HostConfig.PidMode`, `IpcMode`, `UTSMode`, `UsernsMode`, `CgroupnsMode` | forced to the daemon default (private); host or container modes refused |
| `HostConfig.NetworkMode` | `none`, or a network the operator lists (`cloud-agents-egress`, `cloud-agents-runner-full`, the callback network). **Not** `""`/`default` (the shared default bridge, #1374), `bridge`, `host`, `container:*` or anything unlisted: 403 |
| `HostConfig.Binds` | each bind is `source:target[:ro\|rw]`. A **named volume** matching a runner pattern (`session-…-workspace`, `user-…-<harness>-home`, `<harness>-home-default`) may bind only to its own fixed targets (`/workspace`, `/workspace/observed`, `/home/<harness>-user`). A **host path** is allowed only read-only, only under an operator-listed prefix (`…/attachments`, the CA bundle file), only to `/workspace/.attachments` or `/etc/host-ca.pem`. Any other source, any `..`, a relative path, an unlisted target, or an option other than `ro`/`rw` is refused |
| `HostConfig.Dns` | a list of IP literals |
| `Devices`, `DeviceCgroupRules`, `Mounts`, `Tmpfs`, `VolumesFrom`, `Links`, `PortBindings`, `PublishAllPorts`, `Sysctls`, `Ulimits`, `ExtraHosts`, `GroupAdd`, `CgroupParent`, `Runtime`, `Init`, `LogConfig`, `RestartPolicy`, `AutoRemove`, `Cmd`, `Entrypoint`, `User`, `WorkingDir`, `Labels`, `ExposedPorts`, `Tty`, `Hostname`… | **refused** if sent (the API sends none of them) |
| `Labels` | set by the proxy: `cloud-agents.managed=1` |

**The capability set.** The Claude runner image starts as root and does a short root prelude
(`docker/entrypoint.sh`): `update-ca-certificates`, `chown -R claude-user` on the home volume and
`/workspace`, `chmod 700`/`600` on files it just chowned, `git config --system`, then
`exec runuser -u claude-user`. Derived needs: `CHOWN` (chown), `DAC_OVERRIDE` (traverse and
rewrite directories owned by the agent user, mode 700), `FOWNER` (chmod on files the root user
does not own, after the chown), `SETUID` and `SETGID` (`runuser`). Nothing binds a low port,
changes the network, mounts, or loads modules. The other four images start as their own
non-root user and need none, but they get the same set (one policy, and an unused capability in
the bounding set of a non-root process is inert). After `runuser`, the agent process holds **no**
capabilities (a uid change from 0 clears them) and cannot regain any (`no-new-privileges`
forbids setuid and file-capability gains). `no-new-privileges` is compatible with the
root-then-drop pattern: dropping is not gaining. This derivation is reasoning plus the
existing privilege-drop test; **CI verifies it empirically** (the privilege-drop test is re-run
under exactly these flags, below).

**Read-only root filesystem is off by default.** The Claude entrypoint writes outside the
volumes (`/usr/local/share/ca-certificates`, `/etc/ssl`, `/etc/gitconfig`, `/tmp`, tool
caches). Enabling `ReadonlyRootfs` needs a per-image `tmpfs` list verified against each
entrypoint; the knob exists (`readonly_rootfs`, adds tmpfs for `/tmp` and `/run`) but is **not
supported for the shipped images until verified**, and the doc says so.

**Resource defaults** (4 GiB, 2 CPUs, 512 PIDs): a Node-based harness plus a language toolchain
and a test suite routinely uses 1 to 3 GiB; 512 PIDs covers a parallel build without allowing a
fork bomb to take the host; 2 CPUs keeps one run from monopolising a small VM. They are
deployment-wide settings (`policy.json` and `DOCKER_PROXY_*` variables); per-profile overrides
are out of scope.

### Configuration (strict)

`deploy/docker-proxy/policy.json` (mounted read-only) holds the defaults above; each key can be
overridden by an environment variable (`DOCKER_PROXY_MEMORY`, `DOCKER_PROXY_CPUS`,
`DOCKER_PROXY_PIDS`, `DOCKER_PROXY_ALLOWED_IMAGES`, `DOCKER_PROXY_ALLOWED_NETWORKS`,
`DOCKER_PROXY_ALLOWED_HOST_RO_DIRS`, `DOCKER_PROXY_ALLOWED_HOST_RO_FILES`, `DOCKER_PROXY_MAX_CONTAINERS`,
`DOCKER_PROXY_LOG_MAX_SIZE`, `DOCKER_PROXY_LOG_MAX_FILE`, `DOCKER_PROXY_READONLY_ROOTFS`, `DOCKER_PROXY_UPSTREAM`,
`DOCKER_PROXY_LISTEN`). Parsing is strict: a value that does not parse (`4gb2`, `-1`, `2.x`,
a relative host path) makes the proxy **refuse to start** (exit 2) rather than guess. Memory
accepts `<n>[k|m|g]`; CPUs a positive decimal up to 64; PIDs an integer 16 to 65536.

### The API container

- **No socket.** The compose files drop `/var/run/docker.sock` from `api`; the API gets
  `CLOUD_AGENTS_DOCKER_TCP_HOST=docker-proxy:2375` (the existing switch) and
  `DOCKER_HOST=tcp://docker-proxy:2375` for the CLI's `volume rm`.
- **Non-root.** `deploy/api.Dockerfile` creates uid 10001 and sets `USER`. The API writes only
  `CLOUD_AGENTS_DATA_DIR` (artifacts, attachments; a host directory bind-mounted at the same
  path) and `/tmp`. A one-shot `init-data` service (root, `cap_drop ALL` plus `CHOWN`) sets the
  ownership of that directory before the API starts, so existing installs, whose files are
  root-owned, keep working. The API also gets `cap_drop: [ALL]` and `no-new-privileges`.
- **No legacy mode in the shipped compose files.** A direct-socket API cannot be made safe
  and the non-root user cannot read the socket anyway. The API binary still speaks to a socket
  when `CLOUD_AGENTS_DOCKER_TCP_HOST` is unset (development, tests), and **logs a warning at
  startup** saying so. Operators who must keep the old topology can do it in their own override
  file; this is documented as unsupported and unsafe, not shipped.

### Interplay

- **Kill switch.** The sweep and cancel stop and remove containers by the ids stored on the
  session rows: `stop`, `delete`, `wait`, `logs` and `json` all pass the proxy for labelled
  containers. The freeze gate still runs before credentials are read; the proxy sits after it.
- **Egress.** Network modes are validated against the operator's list, which includes the
  restricted network name the API already passes; the proxy does not change where a run connects.
- **Credentials.** Unchanged; the proxy sees `Env` (it contains the credentials) only in memory,
  never logs it, and its access log records method, path and status only.

## Model proxy

The model proxy (`docs/org-model-credentials.md` section 2.11) is how a run uses an organisation's model key without
holding it. **It is inert until the start path (PR 6) mints run tokens and points a harness at it**: today no run holds a
token, so every request it sees is refused as an unknown token, and nothing in the runner topology or the Docker proxy
policy changed to add it.

- `model-proxy` is a stock `caddy:2` (`deploy/model-proxy/Caddyfile`) on `agent_egress` (internal), `runner_full`,
  `egress_out` and `model_control`: a restricted runner reaches a model only through it, a full runner reaches it as one
  more host. It listens on :8081 (Anthropic) and :8082 (Google), holds no database access, no Docker socket and no
  capability, and the only secret it has is the front secret.
- `model-auth` is the API image run as `--model-auth`, on `default` (Postgres) and `model_control` (internal, shared with
  `model-proxy` only), publishing no port. It is the one process besides the store that decrypts an organisation key, once per
  request with no cache. **A runner cannot reach it**: it is on no runner network, and `scripts/check-model-proxy.sh`
  asserts the agent network resolves neither it nor the upstream.
- `DOCKER_PROXY_ALLOWED_NETWORKS` and the Docker proxy policy are unchanged: the runner networks are the same two. No
  new bind or network is a runner's.
- Only an ALLOWLIST of the runner's headers goes upstream (#1471): Caddy saves the allowed ones, deletes every header and puts
  the saved ones back, so a header outside the list (a billing project, a quota user, any other `x-goog-*` or custom header) is
  dropped, and the runner's token and the forwarding headers with them. The upstream's own `Host` is set. The lists are in the
  Caddyfile and `docs/org-model-credentials.md` (Build status, "Header probing");
- The runner's token never goes upstream (it is not on the list; Caddy also sets the upstream's own `Host`); the key is returned to Caddy in one response header, `X-Model-Upstream-Key` with `Cache-Control: no-store`, and put
  on the upstream request as `x-api-key` or `x-goog-api-key`. The Caddy access log holds no header and no query.
- `scripts/check-compose-paths.sh` asserts the topology (member lists of `agent_egress`, `runner_full` and `model_control`,
  `model-auth` on no runner network, no published port, no capabilities, no Docker socket, the front secret on the two services
  and not on the API, `model-auth` on the service role, never the owner). `scripts/check-model-proxy.sh` (CI job `model-proxy`)
  runs the Caddyfile against a stub `model-auth` and a stub upstream.

## `.mcp.json` and the repository-controlled configuration

### The decision

**Default off; a profile opts in** (`trust_repo_mcp`, a checkbox labelled "Trust the repository's
MCP servers (they run commands when a session starts)"), with a deployment switch
`CLOUD_AGENTS_REPO_MCP_TRUST`: unset or `profile` (a profile's opt-in decides, the default),
`always` (every session trusts it, the old behaviour, for deployments that need time) or
`never` (nothing can opt in). An unrecognised value is treated as `never` and warned about.
Sessions with no profile get the default (off). The runner receives
`CLOUD_AGENTS_TRUST_REPO_MCP=1` only when trust is on.

### What each harness does with a cloned repository's own config

| Harness | Repository-controlled MCP/config it reads | Default today | Stance here |
|---|---|---|---|
| **claude** | repo-root `.mcp.json` (project-scope MCP servers: a stdio server's command **runs at startup, with no tool prompt**); `.claude/settings.json` and `settings.local.json` (hooks run commands) | the entrypoint pre-accepts workspace trust, which also trusts these | `enableAllProjectMcpServers` is set explicitly in the settings the entrypoint renders each run: `false` plus the repo's server names in `disabledMcpjsonServers` when off; `true` when on; and the root prelude writes a **managed** setting (highest precedence, not overridable by the repo) with `enableAllProjectMcpServers: false` when off. This is the substantive case: the Claude runner restricts tools through a permission prompt, and a repo MCP server bypasses it |
| **codex** | `CODEX_HOME=/workspace/.codex` is **inside the checkout**, so a committed `.codex/config.toml` (MCP servers, `notify` command) is read | auto-loaded | documented residual (below): codex runs with approvals and sandbox bypassed, so a repo-defined server adds no capability the agent does not already have in the container |
| **gemini** | `.gemini/settings.json` in the workspace (MCP servers, and, once the workspace is trusted, `security.auth`), `.env` / `.gemini/.env` (environment, including `GOOGLE_GEMINI_BASE_URL`) | loaded; `--yolo`; the entrypoint sets `GEMINI_CLI_TRUST_WORKSPACE=true` (headless runs are refused otherwise) | the entrypoint pins `security.auth.selectedType` in a **system settings file** (`GEMINI_CLI_SYSTEM_SETTINGS_PATH`, which outranks the workspace file) and pins `GOOGLE_GEMINI_BASE_URL` when unset, because a repository `.env` is only applied to an unset variable and would otherwise redirect a direct-key run (and the key) to a repository-chosen endpoint. It also pins the proxy variables (`HTTPS_PROXY`, `HTTP_PROXY`, `ALL_PROXY`, `NO_PROXY` and the lower-case names) to the run's own value or to empty, and sets `advanced.ignoreLocalEnv` in the system settings so the CLI does not read a repository `.env`. Unless the session trusts the repository (`CLOUD_AGENTS_TRUST_REPO_MCP=1`) `.gemini/settings.json` (MCP servers, hooks, `tools.discoveryCommand`) and `.gemini/.env` are **set aside for the run** (below) |
| **opencode** | `opencode.json`, `.opencode/` in the repository | loaded | residual, same reasoning |
| **antigravity** | the genuine Antigravity CLI (`agy`, pinned in `docker/antigravity-cli.pin`, `docs/org-model-credentials.md` 2.11.3). Checked against 1.5.29: workspace settings files (`.agents/settings.json`, `.gemini/settings.json` and the other spellings) and `.env` files are **ignored**, so a repository cannot change `modelProvider` or the endpoint. `.agents/mcp_config.json`, `.agents/hooks.json` and `.agents/plugins/*/{mcp_config.json,hooks.json}` **run commands at startup with no prompt or trust gate**, with the run's environment (the model key included) | `--dangerously-skip-permissions` (`--yolo` is not an `agy` flag); `--settings '{"modelProvider":"gemini"}'` is inline so no file decides the provider | **neutralised**: `docker/repo-agy-trust.sh` moves those paths aside for the run and restores them at exit (below); `CLOUD_AGENTS_REPO_MCP_TRUST` (profile opt-in, `1`) leaves them in place |

For the harnesses that already run commands unprompted, a repository-defined server runs in the
same container with the same environment as the agent's own tools: it gains nothing the agent
did not have, so the control that matters for them is the container boundary (this document) and
the credentials they are handed (`docs/runner-credentials.md`), not trust prompts.

### Antigravity: repository config moved aside (`docker/repo-agy-trust.sh`)

`agy` has no trust prompt for workspace MCP servers, hooks or plugins, and `--dangerously-skip-permissions` is the
isolation model here (the container boundary, `docs/runner-isolation.md` above), so a committed `.agents/mcp_config.json`
would start a process holding `GEMINI_API_KEY` (or, later, the run's proxy token). Unless the session trusts repository
MCP (`CLOUD_AGENTS_TRUST_REPO_MCP=1`, the same switch as `.mcp.json`), `entrypoint-antigravity.sh`:

- moves `mcp_config.json`, `hooks.json`, `plugins.json` and `plugins/` out of `.agents`, `.agent`, `_agents` and `_agent`
  (a symlinked `.agents` whole) into `<gitdir>/cloud-agents-agy-quarantine` (else `.cloud-agents/agy-quarantine`), marking
  tracked files `skip-worktree` so `git status` stays clean, and restores them in an `EXIT`/`TERM` trap;
- restores leftovers from a killed run first; if the agent re-created a path during the run its file wins and the original
  is kept beside it as `<name>.original` with a warning;
- leaves skills, rules and `.agents/agents` in place (prompt content, not code that runs at startup).

The global registration (`~/.gemini/config/mcp_config.json`) is a static, tokenless `cloud-agents-shim` entry: `agy` hands
its own environment to stdio servers (checked), and the home volume is shared by a user's concurrent sessions, so no
per-run token may be written there. Library-granted MCP servers are also written to that file (keys
`cloud-agents-lib-*`), so concurrent sessions of one user share them; a secret in such a server's `env` lands in that
0600 file on the home volume.

Not a boundary against the agent itself (it can recreate or read the moved files, and they are absent during the run).
A killed run leaves them aside until the next run of that workspace. Tests: `scripts/test-repo-agy-trust.sh` (offline),
`scripts/test-agy-repo-config.sh` (real `agy`, needs `AGY_BIN`; CI runs it against the built image).

### Gemini: repository config moved aside (`docker/repo-gemini-trust.sh`)

A trusted workspace (`GEMINI_CLI_TRUST_WORKSPACE=true`, which a headless run needs) makes the Gemini CLI load the
repository's `.gemini/settings.json` and run what it names with the run's environment, and read `.gemini/.env` whatever
`advanced.ignoreLocalEnv` says. Checked against 0.73.0 with a hostile checkout (`scripts/test-gemini-entrypoint.sh`, needs
`GEMINI_BIN`): an `mcpServers` command, a `hooks` command and a `tools.discoveryCommand` all ran, and the `HTTPS_PROXY` of a
repository `.env` carried the API request through the repository's own host. With the entrypoint's pins and the set-aside
below none of them ran or was used, and the request reached the intended endpoint with the run's key. Unless the session
trusts repository MCP (`CLOUD_AGENTS_TRUST_REPO_MCP=1`), `entrypoint-gemini.sh`:

- moves `.gemini/settings.json` and `.gemini/.env` (a symlinked `.gemini` whole) into
  `<gitdir>/cloud-agents-gemini-quarantine` (else `.cloud-agents/gemini-quarantine`), marking tracked files `skip-worktree`,
  and refuses to start the CLI if that fails (exit 70);
- writes the platform's own entries (the callbacks shim, profile MCP servers) into a fresh `.gemini/settings.json`, as before;
- runs `gemini` as a child instead of `exec`ing it, so that on exit or `TERM` it drops that generated file (when the agent did
  not change it) and puts the repository's files back byte for byte. The generated file, which carries the callback token, no
  longer outlives the run. If the agent did change it, its file wins and the original is kept as `<name>.original`;
- restores leftovers of a killed run first.

The system settings file lives under the user-writable home, so it protects against the repository but not against the agent
itself, which can rewrite it, the moved files and the environment of its own tools. The same holds for the set-aside files.
Trusting a repository leaves its `.env` honoured except for the proxy variables, which are pinned either way. Tests:
`scripts/test-repo-gemini-trust.sh` (offline), `scripts/test-gemini-entrypoint.sh` (the real CLI with `GEMINI_BIN`).

### Residual repository-controlled auto-execution (what the runner does, and does not)

- **Git hooks** (`.git/hooks`, `core.hooksPath`): a clone does not copy hooks, and the runner
  does not set `core.hooksPath`; a hook the *agent* writes runs on its own `git` commands.
  Not mitigated.
- **`.claude/settings.json` hooks / `settings.local.json`** from the repository: the entrypoint
  overwrites `/workspace/.claude/settings.json` each run (so a committed one is replaced), but
  does not delete a committed `settings.local.json`, which has higher precedence. Residual for
  claude; the managed `enableAllProjectMcpServers: false` still holds because managed settings
  outrank it (measured), but it does NOT veto an `enabledMcpjsonServers` entry in that file, so
  the entrypoint rewrites `settings.local.json` after the clone. Hooks in a committed `settings.local.json` are not blocked.
- **devcontainer** (`.devcontainer`): never read; the runner does not use it.
- **`AGENTS.md`/`CLAUDE.md` and other instruction files**: prompt content, not code; a
  prompt-injection surface, not an execution one, and out of scope here.
- **Package-manager lifecycle scripts** (`npm install`, a Makefile) run when the agent runs them.
  Not mitigated; the answer is the container boundary and the credentials policy.

## Compatibility and upgrade plan

- **Existing containers** (created before the proxy) carry no label and are refused by the
  proxy; the reaper reports them. Remove them once with the host's Docker CLI
  (`docker rm -f $(docker ps -aq --filter name=…)`); new runs are unaffected.
- **`docker compose up`** now starts `docker-proxy` and `init-data`; set
  `CLOUD_AGENTS_DOCKER_GID` to the host's docker group id (`stat -c %g /var/run/docker.sock`;
  the default 999 is the Debian/Ubuntu package default). Coolify: the same variable.
- **Runs that needed more than the policy allows** (more than 4 GiB, more than 512 processes)
  must raise the limits (`DOCKER_PROXY_MEMORY`, `DOCKER_PROXY_PIDS`) in `.env`; a build that
  does heavy parallel work is the usual case.
- **A repository that depends on its own `.mcp.json`** under claude stops loading those servers
  until its profile ticks the box (or the deployment sets `CLOUD_AGENTS_REPO_MCP_TRUST=always`).
- **The API's data directory** is chowned to uid 10001 on first start.
- **Observers and inspect containers** go through the same policy (network `none`, read-only
  binds where they have them).

## What this does NOT cover

- **A kernel or container-runtime escape.** Capability drop, `no-new-privileges`, limits and
  the default seccomp and AppArmor profiles reduce the surface; they are not a hypervisor. The
  next step up is gVisor or Kata (`runtime`), a deployment choice this policy deliberately
  refuses to let a client select.
- **A compromised proxy.** It holds the socket; it is small, non-root, read-only, network
  isolated, and has no secrets, but a bug in it is a host compromise. It is the one component
  to review closely.
- **The `full` network (#1374, resolved).** A run with the explicit `full` network policy joins the
  dedicated `cloud-agents-runner-full` network (non-internal: real internet). It no longer shares a
  bridge with the API, postgres, the docker proxy or the frontend, so it cannot reach them (Docker keeps
  separate bridges apart; `scripts/check-docker-proxy.sh` proves a container on a dedicated network cannot
  reach a service on another). What remains: other `full` runners share that network (and the callback
  gateway, which forwards callback routes only), and a runner can still reach the Docker host through the
  network's gateway address and any host-published port (egress firewalling of the host is the operator's).
  **Runner-to-runner isolation on that network was evaluated (#1411) and not changed.** The two obvious
  options do not fit this design. `com.docker.network.bridge.enable_icc=false` blocks ALL
  container-to-container traffic on the bridge, including a runner's traffic to the `callback-gateway`
  that sits on the same network, which would break every `full` runner's MCP callbacks (a `NetworkMode`
  names one network, so the gateway cannot be reached over a second one). A network per runner needs the
  proxy to gain `POST /networks/create`, network removal and a connect call for the gateway, a new
  mutating Docker surface that cannot be verified without a Docker host and is out of proportion to the
  risk (`full` is an explicit per-profile opt-in). Until then, treat all `full` runners on one deployment as
  mutually reachable and give mutually untrusted tenants separate deployments or no `full` profiles.
- **Residual repository-controlled execution** listed above.
- **Per-profile resource limits**, a read-only root filesystem for the shipped images, user
  namespaces and a custom seccomp profile.
- **Existing mounted named volumes' contents** (a login written by an earlier run persists:
  `docs/runner-credentials.md` D6).

## Implementation notes

- `deploy/docker-proxy/policy.py` is the pure policy (endpoint matching, create rewriting, strict
  configuration); `proxy.py` is the server. `GET /containers/json` is refused: nothing the API does lists
  containers (the kill switch and cancel act on the container ids stored on the session rows).
- The proxy forwards the daemon's answer for the allowed calls unchanged except for headers it does not
  relay; error answers it produces itself are `{"message": "..."}` with status 403 (policy), 400 (a malformed
  body), 404 (no such container), 413 (too large) or 502 (the daemon is unreachable).
- Every refused request is one stderr line (method, path without query, status). A body is never logged, so
  the credentials in `Env` are not either.
- `scripts/check-compose-paths.sh` asserts the topology: the socket only on `docker-proxy`, the API non-root
  and pointed at the proxy, `docker_control` internal with exactly the API and the proxy, the proxy non-root,
  read-only, capability-less and publishing no port.
- `Lyric.Docker`'s `stopContainer`, `waitContainer`, `getContainerLogs` and `removeContainer` pass through;
  `containerIsTty`'s inspect is the same `GET /containers/{id}/json` the label check uses.

## Tests and CI

- **Unit (no Docker):** `deploy/docker-proxy/test_policy.py` and `test_proxy.py`, run with
  `python3 -m unittest`: a table of hostile create bodies (privileged, host pid, ipc or network,
  device, cap add, extra binds, host binds, `..`, wrong image, huge memory, missing limits,
  duplicate keys, unknown fields) that must be refused or rewritten, the endpoint allowlist
  (every disallowed method and path, traversal, encoded slashes, version prefixes), and an
  end-to-end pass through the proxy against a fake daemon on a unix socket (rewritten body
  observed by the fake, label enforcement, streaming `logs` and `wait`, refused methods never
  reach the fake).
- **Lyric side:** the repository-MCP-trust decision (`CloudAgents.RunnerEnv`), the profile field,
  the banner for a direct-socket API.
- **Shell:** `scripts/test-repo-mcp-trust.sh` runs the entrypoint's settings logic with `jq`.
- **CI (needs Docker):** `scripts/check-docker-proxy.sh` builds the proxy and API images, starts
  the proxy against the runner's dockerd, creates a runner-like container through it, and
  asserts with `docker inspect` the dropped capabilities, limits, `no-new-privileges` and
  labels; asserts a privileged create, a host bind, a host network and a wrong image are
  refused, and a `containers/json` and `exec` are refused; re-runs
  `scripts/test-entrypoint-privsep.sh` under the policy's flags (the empirical check of the
  capability set); and checks that the API image runs as a non-root uid.

## Not verified without a real deployment

- The proxy against a long-lived real daemon under load, and `wait` for runs of hours.
- That Claude Code honours `enableAllProjectMcpServers` in managed settings in every
  version. It WAS run against Claude Code 2.1.336 (`scripts/check-repo-mcp-claude.sh`, which
  launches the real `claude mcp list` and watches whether a repo `.mcp.json` server starts):
  a trusted repo starts (control); with the policy applied it does not, including against
  hostile pre-seeded `settings.local.json`, `~/.claude/settings.json` and `~/.claude.json`
  approvals; and a managed `enableAllProjectMcpServers: false` overrides a repo `true`.
  Measured limits of that version: a managed `false` does **not** stop a server the repo
  lists in `enabledMcpjsonServers` (so the entrypoint's removal of every enabled list is
  load-bearing, not redundant), and `disabledMcpjsonServers` beats `enabledMcpjsonServers`.
  Re-run the script when the pinned Claude Code version changes (manual step: it needs the
  `claude` CLI, which CI does not install).
- **The shared default bridge is disallowed (#1374).** Both compose files now ship
  `DOCKER_PROXY_ALLOWED_NETWORKS=none,<restricted>,<full>[,<callback>]` (the three names the API is
  given: `CLOUD_AGENTS_RESTRICTED_NETWORK`, `CLOUD_AGENTS_FULL_NETWORK`, `CLOUD_AGENTS_CALLBACK_NETWORK`)
  and create the dedicated `runner_full` network (name `cloud-agents-runner-full`, non-internal, pinned
  like `agent_egress`). A `full` policy resolves to `CLOUD_AGENTS_FULL_NETWORK`
  (`CloudAgents.NetworkPolicy.networkModeForPolicy`); the callback gateway is also on that network so
  `full` runners keep their MCP callbacks (`http://callback-gateway:8080`), and being its only member it
  also makes Compose create the network (Compose does not create a network no service uses). The
  proxy default is `none` alone, `default` in the list is a `ConfigError` at start, and a create with
  `NetworkMode` `default`, `""` or omitted is a 403. `scripts/check-compose-paths.sh` fails when the compose
  files and the policy disagree on either name, list `default`, or put anything but the gateway on the
  full network.

  **Upgrading.** The failure is deliberately loud, never a silent fall-back to the shared bridge:
  an env that still has `DOCKER_PROXY_ALLOWED_NETWORKS=default,...` makes `docker-proxy` exit at
  start with a message naming the variable and `CLOUD_AGENTS_FULL_NETWORK` (the API then cannot
  reach Docker, so nothing starts quietly in the wrong place); an env that sets
  `CLOUD_AGENTS_FULL_NETWORK=default` (or `bridge`, `host`, `none`, `container:*`), or an API deployed
  without the variable next to a non-compose setup, makes every session whose policy is `full` fail to
  start with the same explanation (and the API logs a WARNING at startup);
  `restricted` and `none` sessions are unaffected. Operators of the compose files change nothing
  but remove any `default` they had put in `DOCKER_PROXY_ALLOWED_NETWORKS`; operators who run the
  API outside these compose files create a non-internal network, allow it in the proxy and set
  `CLOUD_AGENTS_FULL_NETWORK` to it. A runner created on the old default bridge before the upgrade
  keeps running there until it exits; new runs use the new network.
- `docker compose up` end to end, Coolify, and `volume rm` over `DOCKER_HOST`: see the
  manual checklist in `deploy/RUNBOOK.md` ("Verification checklist").
- The Coolify topology end to end (the compose file is checked structurally only).
- The capability set on arm64 hosts and on rootless Docker.

## Review round: host binds, proxy limits, mcp trust

**Host binds are not a string prefix.** The only host paths a runner create may bind are, read-only:

1. `<root>/<name>` at `/workspace/.attachments`, where `<root>` is an entry of
   `DOCKER_PROXY_ALLOWED_HOST_RO_DIRS`, `<name>` matches `[A-Za-z0-9][A-Za-z0-9_-]{0,127}` (one
   component, no `..`, no `/`) and the proxy `lstat`s `<root>` and `<root>/<name>`: both must exist,
   be directories and not be symbolic links. The proxy mounts each root read-only at the same path
   (compose does this), so it sees what the daemon will resolve.
2. One exact file from `DOCKER_PROXY_ALLOWED_HOST_RO_FILES` at `/etc/host-ca.pem`. It must lie
   outside every directory root (else the proxy refuses to start). It is not mounted into the proxy,
   so it cannot be `lstat`ed: the operator owns that path.

The data directory stays root-owned; only `artifacts/` and `attachments/` are chowned to the API's
uid, so a compromised API cannot swap `attachments/` itself, only entries inside it.

**Residual (TOCTOU).** The API can rename or replace `<root>/<name>` between the proxy's check and
the daemon's resolution of the bind. The window is small, the target stays read-only and the
mount point inside the runner is fixed, but a symlink swapped in that window would expose what it
points at read-only. Closing it needs the proxy to resolve and pass a file descriptor or a
bind-by-inode, which the Docker API does not offer; mounting the attachments root as a dedicated
volume the API cannot write would close it.

**Proxy limits.** Chunked request bodies accept only hex sizes (no sign, no `0x`, no extensions),
with a cumulative cap; client sockets time out (`client_timeout`, 30 s); streaming calls (wait,
logs) run a watchdog that closes the upstream when the client goes away; at most 64 concurrent
connections (503 beyond); a JSON answer nested deeper than the interpreter allows is a 400.
`pids_limit: 256` for the proxy: 64 connections, each possibly with a watchdog thread, plus the
main and interpreter threads, is under 140; the rest is headroom.

**Authorisation.** Every action on a container inspects it, requires the `cloud-agents.managed`
label on the FULL id and then forwards to that full id; there is no cache, so a prefix, a reused
name or a removed-and-recreated container cannot borrow an earlier verdict.

**Logs.** `HostConfig.LogConfig` is forced to `json-file` with `max-size` and `max-file`
(`DOCKER_PROXY_LOG_MAX_SIZE` default 100m, `_FILE` default 3), so a runner cannot fill the disk
through the log driver or switch it to one that ships output elsewhere.

**Repository `.mcp.json` trust is defence in depth, not a boundary.** After the clone the entrypoint,
as the runner user, neutralises `.claude/settings.local.json`, strips approvals from
`~/.claude.json` (`projects["/workspace"]`) and `~/.claude/settings.json`, and writes the managed
settings file (a tmpfs `/etc/claude-code` under a read-only rootfs). A failure in any of these is
fatal for the run. The residual: the repository is cloned by, and its files are readable and
writable by, the same user that runs the harness, so a repository's own hooks that run before the
entrypoint's neutralisation, or a harness version that reads another settings location, are not
covered. Not verified against every Claude Code release.

**Runbook note.** Dropped capabilities and `no-new-privileges` break: Chromium/Playwright sandboxes
needing user namespaces (use `--no-sandbox` inside the runner, accepted risk), `ping` (needs
`NET_RAW`), binding ports below 1024, and setuid helpers (`sudo`, `su`). Raise nothing in the
proxy to fix these without a review; change the workload.

**Unlabelled containers.** Runner containers created before the proxy have no label, so the proxy
answers 403 for them. `scripts/remove-unlabelled-runners.sh` (dry run by default, `--yes` to
remove) lists and removes them on the Docker host once; the API's sweep and stop report such a 403
as "unlabelled, remove manually".
