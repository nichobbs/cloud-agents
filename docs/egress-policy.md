# Egress policy: default-deny agent network

An agent container holds credentials and runs model-directed code, so what it can
talk to matters as much as what it can read. Sessions now start with **restricted**
egress: they can reach only the hosts on an allowlist, through a proxy, and every
allowed or refused destination is logged. Unrestricted network (`full`) is an
explicit per-profile choice.

Code: `src/network_policy.l` (pure policy resolution, in `CloudAgents.NetworkPolicy`),
`src/pgstore/library.l` (`profileNetworkPolicy`), `src/docker_manager.l` (applies
the result), `deploy/egress/` (the proxy config and allowlist), the compose files in
`deploy/`, and `scripts/check-egress.sh` (the live check). Tests:
`tests/network_policy_tests.l` (offline), `scripts/check-egress.sh` (needs Docker).

## Policies

| Policy | What the container gets |
|---|---|
| `restricted` | the **internal** Docker network named by `CLOUD_AGENTS_RESTRICTED_NETWORK`, whose only way out is the allowlisting proxy; `HTTP(S)_PROXY`, `NO_PROXY` and `NODE_USE_ENV_PROXY` set |
| `none` | no network at all |
| `full` | the dedicated **non-internal** runner network named by `CLOUD_AGENTS_FULL_NETWORK` (`cloud-agents-runner-full` in the compose files): unrestricted internet, and no API, database or Docker proxy on it (never the shared default bridge, #1374) |

A session with **no profile**, or a profile whose policy is empty, gets
`CLOUD_AGENTS_DEFAULT_NETWORK_POLICY`, which is `restricted` unless set. The
resolution (`effectivePolicyWith`) is deliberately closed:

- the setting accepts exactly `restricted`, `none` or `full`; anything else (a typo, a
  different case, padding) is `restricted`, never `full`;
- an unknown policy string on a profile is `none`, never `full` (the API validates
  profiles and the database constrains the column, so this only guards a bad row);
- `restricted` with no egress network configured is `none` (no network), as before,
  not a bridge. `full` with no usable `CLOUD_AGENTS_FULL_NETWORK` refuses the run with a message
  (it is never silently isolated or placed on the default bridge).

### Known limitation: `full` runners share a network (#1411)

Every `full` runner is on the one `cloud-agents-runner-full` network, so a `full` runner can reach the other
`full` runners (and the callback gateway) by address. Setting `enable_icc=false` on that network is not a fix: it
would also stop the callback gateway being reachable from the runners. The real fix is a network per session.

This is accepted while every tenant on the deployment is trusted: `full` is an explicit per-profile opt-in, and
the API, database and Docker proxy are never on this network. **Do not grant `full` to a tenant you do not trust
with the other tenants' running sessions** until per-session networks exist (tracked in #1497).

## What ships

Both compose files (`deploy/docker-compose.yml`, `deploy/docker-compose.coolify.yml`)
add:

- `deploy/egress/start.sh`, the proxy's entrypoint: with `CLOUD_AGENTS_NPM_PROXY_ONLY` set it denies the public npm
  registry ahead of the allowlist (docs/ingress-registry.md);
- a network `agent_egress` with `internal: true` (Docker gives it no route out),
  **named explicitly** (`cloud-agents-egress`, override with
  `CLOUD_AGENTS_RESTRICTED_NETWORK`). Compose otherwise prefixes network names with the
  project name, and the API passes the name to the Docker API verbatim when it
  creates a runner;
- `egress-proxy`, a **squid** forward proxy on that network and on an outbound
  network, from the stock `ubuntu/squid` image. The tag has one default,
  `CLOUD_AGENTS_EGRESS_PROXY_IMAGE`, in both compose files (`scripts/check-compose-paths.sh`
  keeps them equal and `scripts/check-egress.sh` reads it); bump it deliberately.
  Squid needs no custom build, allowlists CONNECT by destination domain, and has a
  configurable access log. Its config is `deploy/egress/squid.conf`;
- `callback-gateway`, a stock `caddy:2` with the checked-in
  `deploy/egress/callback-gateway.Caddyfile`, on `agent_egress` **and** the default
  network. It is the only way runners reach the API
  (`CLOUD_AGENTS_CALLBACK_API_URL=http://callback-gateway:8080`, in the container's
  `NO_PROXY`). It forwards only `/api/sessions/{id}/callbacks/...` (not the human
  `.../answer` and `.../pending` routes), answers 404 to everything else, and sets
  `X-Forwarded-For` from the connecting address, replacing whatever the agent sent.
  The API itself is **not** on the agent network: an agent cannot reach
  `/api/maintenance/*` (which the public Caddyfiles hide), postgres or any other
  service. Needs Caddy 2.6 or later for the gateway; `deploy/Caddyfile.coolify` uses
  `trusted_proxies` and `{client_ip}` and so needs Caddy 2.7 or later;
- `model-proxy`, a stock `caddy:2` (`deploy/model-proxy/Caddyfile`, `docs/org-model-credentials.md` 2.11), is the third member
  of the restricted network and, like the callback gateway, is on the full runner network too. It is the only agent-network
  service that reaches a model provider with an organisation's key, and it reaches the providers itself (it is on `egress_out`):
  a restricted run never needs the squid allowlist for a model host when it uses the proxy. It is **inert until the start path
  mints run tokens**, so today it changes no run's egress. It asks `model-auth` (on the internal `model_control` network, not on
  any agent network) about every request;
- API environment defaults: `CLOUD_AGENTS_RESTRICTED_NETWORK`,
  `CLOUD_AGENTS_EGRESS_PROXY=http://egress-proxy:3128`,
  `CLOUD_AGENTS_DEFAULT_NETWORK_POLICY=restricted`, `CLOUD_AGENTS_EGRESS_NO_PROXY`.

The API's access to the Docker socket is unchanged.

Enforcement is the network, not the environment variables: the agent network is
internal, so a process that ignores `HTTPS_PROXY` has no route anywhere
(`scripts/check-egress.sh` asserts this). The variables make git, npm, pip, cargo,
Go and the harness CLIs use the proxy: they are the standard `HTTP(S)_PROXY` /
`NO_PROXY` pair, plus `NODE_USE_ENV_PROXY=1` for Node's own fetch (Node 22.21 and
later; older Node versions ignore it, in which case a CLI that does not read
`HTTPS_PROXY` itself cannot reach the internet and will show up as a connection
failure, not a leak).

Which harnesses honour the proxy variables (from the images, not exercised end to end
here): Claude Code and Codex are native binaries that read `HTTPS_PROXY`. The Gemini,
OpenCode and Antigravity images are `node:22-slim`, a floating tag that currently
carries Node newer than 22.21, so `NODE_USE_ENV_PROXY=1` works; a stale cached image
older than that would fail to connect (visible, not a leak). The base image's Debian
`nodejs` is only used for `npm`/`npx`, which read the proxy variables themselves. `git`
over HTTPS, `curl`, `pip`, `cargo` and `go` honour them. **`git` over SSH (port 22) is
blocked** (the proxy only tunnels 443); use HTTPS remotes. The images do not use
`apt` at runtime, so Debian mirrors are not on the allowlist; a profile that installs
OS packages needs `full` or an allowlist addition. If
`CLOUD_AGENTS_CALLBACK_API_URL` is unset for a restricted session the API logs a
warning when the container is created (the default `host.docker.internal` is not
reachable from the agent network).

## The allowlist

`deploy/egress/allowed-domains.txt`, one squid `dstdomain` entry per line
(`host.example` matches that host; `.example.com` matches the domain and its
subdomains; do not list a host both ways). It ships with the model provider APIs the
harnesses use (Anthropic, OpenAI, specific Google endpoints, OpenCode), GitHub
(`github.com`, `api.github.com`, `codeload.github.com`, and the named content hosts
`raw.`, `objects.` and `release-assets.githubusercontent.com`, not the
`.githubusercontent.com` wildcard, which also covers gists and other user content),
and the package registries the `docker/` images and tool installs use (npm, PyPI,
crates.io and rustup, the Go proxy, Maven Central and Gradle, NuGet, `astral.sh`).

To add a host (a private registry, an MCP server): edit the file and run
`docker compose exec egress-proxy squid -k reconfigure`. No rebuild. The file is
mounted read-only, so the change survives restarts.

### Residual exfiltration channels

The allowlist removes the open internet; it does not make an allowed service safe.
Data can still leave through:

- **GitHub.** An agent holding a GitHub token can push to any repository that token
  can write to, including one the attacker owns, or create a gist, issue or release.
  `github.com` and `api.github.com` are allowed because clones and pushes need them.
- **The `*.githubusercontent.com` family** is narrowed to three named hosts, but those
  still serve user-uploaded content.
- **Model provider APIs.** A call to an allowed model API carries its payload to the
  provider, and an attacker's own API key in the request turns it into a data sink.
- **Package registries**, if a token for one is in the container: a publish is an
  upload. Without a token, registries are read-only.
- **CDN fronting.** The proxy matches the name in the CONNECT request, not the TLS SNI
  or the origin. A name on the allowlist that is served by a shared CDN can be
  asked to forward to a different origin by a client that controls the Host header
  inside the tunnel, and the proxy cannot see inside it.
- **Timing and volume** over any allowed connection.

The general rule behind every item: **any allowlisted host that accepts content from
its caller is an exfiltration channel for whatever credential or file the container
holds, and Squid cannot tell a legitimate request to it from a hostile one.** So an
entry is a standing trust decision, not a convenience. Keep the list minimal (add a
host only for a concrete need, name the exact host rather than a parent domain, and
prefer a read-only mirror to a registry that takes publishes), and treat a credential
granted to a restricted profile as readable by anyone who can steer the agent.

`NO_PROXY` (`CloudAgents.NetworkPolicy.noProxyList`) carries the callback API's host
and the proxy's host, taken from their URLs by `hostOfUrl`, plus `localhost`,
`127.0.0.1` and the operator's `CLOUD_AGENTS_EGRESS_NO_PROXY`. A bracketed IPv6
literal is added bare (`::1`), a form some HTTP clients do not parse; a client that
ignores such an entry would send that request to the proxy, which refuses it
(IP-literal destinations and private ranges are refused), so the failure is a refused
callback, not a bypass. The harness CLIs' handling of an IPv6 `NO_PROXY` entry has not
been verified; use a hostname for the callback API (the compose files do).

Mitigations that do work: keep tokens out of restricted profiles (profiles grant
credentials by name), prefer scoped, short-lived tokens, and review the proxy log. A
deployment that needs more must break TLS (a proxy CA in the images), which this
change deliberately does not do.

Squid's own rules (`deploy/egress/squid.conf`, in order): refuse ports other than 80
and 443 and CONNECT to anything but 443, refuse clients outside the private ranges,
refuse **IP-literal destinations** (a raw IP otherwise matches a `dstdomain` entry
through reverse DNS, so an attacker-controlled PTR record would pass), refuse
anything off the allowlist, refuse destinations in private, loopback, link-local,
CGNAT, benchmarking, multicast and reserved ranges (IPv4 and IPv6), and allow the
rest. Google's `googleapis.com` is listed per endpoint, not as a wildcard, because it
hosts arbitrary storage buckets. TLS is not decrypted (CONNECT tunnels only), so no CA
is installed in the containers. Each client address is limited to 128 concurrent
connections. DNS from the agent network resolves only compose-internal names; the
check asserts a random external name does not resolve.

## Egress log

The proxy writes one line per request, allowed or refused, to its stdout (the compose
entrypoint hands `/dev/stdout` to the unprivileged squid user), so
`docker compose logs egress-proxy` is the stream to ship. Docker's `json-file` driver
is capped at 5 files of 10 MB:

```
ts=2026-12-03T10:15:02Z decision=allow src=172.20.0.5 run=- method=CONNECT host=api.github.com port=443 status=200 result=TCP_TUNNEL bytes=4812
ts=2026-12-03T10:15:09Z decision=deny src=172.20.0.5 run=- method=CONNECT host=example.com port=443 status=403 result=TCP_DENIED bytes=0
```

`decision` is `deny` exactly when an access rule refused the request (squid's
`ERR_ACCESS_DENIED`); a plain-HTTP origin that answers 403 is `allow` with that
status, and a malformed request (status 400 and similar, never matched to an
allowlist entry) is `invalid`. `src` is the container's address
on the agent network. HTTPS destinations are the CONNECT target (the host and port,
not the URL or the contents).

## Attribution

With `CLOUD_AGENTS_EGRESS_AUTH_SECRET` set (32 to 256 printable characters, no spaces; for example
`openssl rand -hex 32`), each restricted container's proxy URL carries a credential for that run, and `run=`
in the log names it: `r1.<session id>.<run seq>.<expiry>` (`-1` for a hand-off push).

```
ts=2026-12-26T10:15:02Z decision=allow src=172.20.0.5 run=r1.<session>.3.1798365302 method=CONNECT host=api.github.com port=443 status=200 result=TCP_TUNNEL bytes=4812
```

- The password is `HMAC-SHA256(secret, "cloudagents-egress:v1:<user>")`. The API makes it
  (`src/egress_auth.l`); the proxy checks it with `deploy/egress/run-auth.pl`. Neither needs the other or the
  database, and a run cannot make another run's credential. It expires an hour after the run starts, or when
  revoked ("Revocation" below).
- A request without a valid credential is refused with 407, and that line always has `run=-`. `run=` is only
  the note the helper sets on a credential it verified, so a rejected user name is never logged as a run, and an
  origin's error status never removes one.
- A run can read its own credential, and could keep it in the workspace or the user's home volume for a later
  run to use. Hence revocation.
- Off (unset): no authentication and `run=-`. A value that is set but unusable stops the proxy, and the API
  refuses restricted runs, rather than running unattributed.
- Checked on 2026-12-26 that each sends the credential from the proxy URL: curl, git, npm, pip, Node's fetch
  with `NODE_USE_ENV_PROXY`, and the Claude Code, Codex, Gemini, OpenCode and Antigravity CLIs (their
  newest versions then, against a proxy that demands it). Java tools ignore these variables altogether, with
  or without authentication.

Without the secret, `src` is the only link to a session: while a runner is alive,
`docker network inspect cloud-agents-egress` lists each member's address and container id, to join on
`sessions.container_id`.

## Collection

With the secret above and `CLOUD_AGENTS_EGRESS_COLLECTOR_TOKEN` set, what each run connected to is stored
by the API:

- squid writes a second copy of the lines of verified runs to the `egress_log` volume (at most five old files
  of about 20 MB).
- `egress-collector` (`deploy/egress-collector/`, standard-library Python) reads it and posts batches to
  `POST /api/maintenance/egress-lines`, which takes only the collector's token and is never served by the
  public listener. It is on an internal network with the API and nothing else.
- Delivery is at least once and a batch is applied once per tenant. If log data is lost the collector says so.
- The API stores counts per run, host, port and decision (`egress_contacts`, row-level security per tenant).
  A host the platform would refuse is stored as `invalid-host.invalid`. Past 1000 refused destinations in a
  run (5000 allowed) the rest are counted as `egress-overflow.invalid`.

Limits: a tunnel is logged when it closes, so a warm container's open connection appears later; a proxy
killed outright loses its open tunnels; a permitted request that failed (status 5xx) is counted apart.

## Revocation

Each credential is recorded (`egress_credentials`) before its container is created. A run's is revoked when the
run is over (on the collector's next post), a hand-off push's when its container is done. The API answers each
collector post with every revoked, unexpired credential; the collector writes them to the `egress_revoked` volume,
where the proxy's helper reads them on every check (squid remembers an accepted one for a second). The next post
says which list is on disk, and only if the proxy left its `proxy-enforces` marker there does the API count those
as revoked. If the list or the marker goes, every confirmation is undone. A list the helper cannot read refuses
everyone.

A report is `complete` only if every other credential of the same user and harness was confirmed revoked before
the run started. So a run is `partial` when another of that user's runs on the harness overlaps it, when it starts
within about twenty seconds of one ending, and for up to an hour after a run whenever the collector is not running.

`complete` does not cover runs working together while both are live: containers on the runner network can reach
each other, so one can carry another's traffic with or without its credential.

On the upgrade that adds revocation, rotate `CLOUD_AGENTS_EGRESS_AUTH_SECRET`: credentials issued before it are
not recorded and stay valid for their hour.

## Reporting

With attribution on and `CLOUDAGENTS_GRAPH_INGEST_URL` ending `/api/ingest`, each run is recorded when it starts
and queued for `/api/egress` beside it (delivered by `drain-graph-ingest`) once the session is no longer running it and the log has been read past that
point (or 15 minutes have gone by, as `partial`). It uses the organisation's graph ingest token and the same outbox,
retried the same way. Lines that arrive later cause the report to be sent again, replacing the earlier one.

`coverage` is `none` for a `full` run, `complete` for a `none` run, and for a `restricted` run `complete` only when
the log was read past the end with nothing lost, no model or registry proxy and no `CLOUD_AGENTS_EGRESS_NO_PROXY`
host was available to it, every destination fits and at least one was seen; otherwise `partial`. Observer passes are not numbered runs and
are not reported. The report names the principal `agent:<harness>` and the repository as workspace; `sessionId` is
empty. Userinfo, query and fragment are removed from the repository URL.

`complete` also needs the other credentials revoked ("Revocation" above). What it cannot see: a tunnel still open
when the proxy is killed is never logged.

Only the forward proxy is covered: the model proxy, the registry proxy, the callback gateway and
`CLOUD_AGENTS_EGRESS_NO_PROXY` hosts do not pass through it, and `full` runs have no log.

## Upgrading

- **Behaviour change.** Sessions with no profile used to have unrestricted internet.
  They are now restricted. A profile whose policy is `full` is unchanged. To keep the
  old behaviour for everything, set `CLOUD_AGENTS_DEFAULT_NETWORK_POLICY=full`
  explicitly; to move specific work back, give those profiles `full`.
- **Existing profiles keep their stored policy.** The profile form used to default to
  `full`, so profiles created through it **stored `full` and stay `full`**; only
  sessions with no profile (or an empty policy) become restricted. List the profiles
  that still have unrestricted internet, as a role that bypasses row-level security
  (the profiles table is tenant-scoped):

  ```sql
  SELECT tenant_id, user_id, id, name, harness, updated_at
    FROM public.profiles WHERE network_policy = 'full' ORDER BY tenant_id, name;
  ```

  and change the ones that do not need it with the profile editor (or
  `UPDATE public.profiles SET network_policy = 'restricted' WHERE id = '...'`).
- **First-run gaps.** The shipped allowlist is a starting point. A session that needs a
  host not on it fails with a proxy 403 (visible in `docker compose logs egress-proxy`
  as a `decision=deny` line naming the host); add the host to
  `deploy/egress/allowed-domains.txt` and reconfigure.
- **A manually created egress network.** If you earlier ran `docker network create
  --internal egress-net` and set `CLOUD_AGENTS_RESTRICTED_NETWORK=egress-net`, Compose
  now creates a network of that name itself. Remove the manual network (or unset the
  variable to use the default name) before `docker compose up`.
- **Callbacks.** `CLOUD_AGENTS_CALLBACK_API_URL` defaults to
  `http://callback-gateway:8080` in the compose files, which resolves on the agent
  network. The callback gateway is also on the full runner network, so the same name
  resolves for `full` sessions (and only the callback routes are forwarded there too). Runners no longer reach the API directly (`http://api:8080` is not on
  their network).
- **Proxy image and healthcheck.** The proxy's healthcheck is `squid -k check`; a
  proxy that is up but not ready is unhealthy. Override the image with
  `CLOUD_AGENTS_EGRESS_PROXY_IMAGE` only to a build with the same layout.
- **Not on the compose stack.** A deployment that does not use these compose files and
  sets neither `CLOUD_AGENTS_RESTRICTED_NETWORK` nor a default policy now gets
  `restricted` failing closed to **no network** for profile-less sessions (their clone
  fails) until it provisions an egress network or sets the default policy to `full`.

## Verifying

`scripts/check-egress.sh` (needs a Docker daemon; internet access for the allowed-host
assertion) runs a client on a network configured like a restricted agent's and asserts
that an allowlisted host passes through the proxy; an arbitrary host, a bare IP and a
non-443 port on an allowed host are refused with 403; none of them, and no external DNS
name, is reachable without the proxy (each against a positive control, and a docker
failure is reported as a harness error, not as "blocked"); the callback gateway
forwards a callback route and answers 404 for everything else, with the API itself
unreachable; and the proxy log has the allow and the deny lines.
It fails if the proxy never becomes ready.
`scripts/check-egress.sh --live` runs the same client against a running compose stack.
CI runs the standalone form (`egress-proxy` job in `docker-build-ci.yml`).
