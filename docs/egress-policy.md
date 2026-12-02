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
| `full` | Docker's default bridge: unrestricted internet |

A session with **no profile**, or a profile whose policy is empty, gets
`CLOUD_AGENTS_DEFAULT_NETWORK_POLICY`, which is `restricted` unless set. The
resolution (`effectivePolicyWith`) is deliberately closed:

- the setting accepts exactly `restricted`, `none` or `full`; anything else (a typo, a
  different case, padding) is `restricted`, never `full`;
- an unknown policy string on a profile is `none`, never `full` (the API validates
  profiles and the database constrains the column, so this only guards a bad row);
- `restricted` with no egress network configured is `none` (no network), as before,
  not the bridge.

## What ships

Both compose files (`deploy/docker-compose.yml`, `deploy/docker-compose.coolify.yml`)
add:

- a network `agent_egress` with `internal: true` (Docker gives it no route out),
  **named explicitly** (`cloud-agents-egress`, override with
  `CLOUD_AGENTS_RESTRICTED_NETWORK`). Compose otherwise prefixes network names with the
  project name, and the API passes the name to the Docker API verbatim when it
  creates a runner;
- `egress-proxy`, a **squid** forward proxy on that network and on an outbound
  network, from the stock `ubuntu/squid` image (tag pinned in the compose files and
  `scripts/check-egress.sh`; bump it deliberately). Squid was chosen because it needs
  no custom build, allowlists CONNECT by destination domain, and has a configurable
  access log. Its config is `deploy/egress/squid.conf`;
- the `api` service joins `agent_egress` too, so runners reach the callback API
  directly at `http://api:8080` (`CLOUD_AGENTS_CALLBACK_API_URL`), listed in the
  container's `NO_PROXY`; it is **not** on the allowlist;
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

## The allowlist

`deploy/egress/allowed-domains.txt`, one squid `dstdomain` entry per line
(`host.example` matches that host; `.example.com` matches the domain and its
subdomains; do not list a host both ways). It ships with the model provider APIs the
harnesses use (Anthropic, OpenAI, specific Google endpoints, OpenCode), GitHub
(`github.com`, `api.github.com`, `codeload.github.com`, `.githubusercontent.com`),
and the package registries the `docker/` images and tool installs use (npm, PyPI,
crates.io and rustup, the Go proxy, Maven Central and Gradle, NuGet, `astral.sh`).

To add a host (a private registry, an MCP server): edit the file and run
`docker compose exec egress-proxy squid -k reconfigure`. No rebuild. The file is
mounted read-only, so the change survives restarts.

Residual risk: every allowed host is a place data can be sent as well as fetched. A
compromised agent can push to a GitHub repository it can write to, or publish a
package, through the allowlist. The allowlist removes the open internet; it does not
make an allowed service safe. Google's `googleapis.com` is listed per endpoint, not
as a wildcard, because it hosts arbitrary storage buckets. The proxy also refuses
destinations that resolve to private, loopback or link-local addresses (so an
allowed name cannot be pointed at the cloud metadata service), refuses ports other
than 80 and 443, and does not decrypt TLS (CONNECT tunnels only), so no CA is
installed in the containers.

## Egress log

The proxy writes one line per request, allowed or refused, to
`/var/log/squid/egress.log` inside its container, and the compose entrypoint tails it
to the container log, so `docker compose logs egress-proxy` is the stream to ship:

```
ts=2026-12-03T10:15:02Z decision=allow src=172.20.0.5 method=CONNECT host=api.github.com port=443 status=200 result=TCP_TUNNEL bytes=4812
ts=2026-12-03T10:15:09Z decision=deny src=172.20.0.5 method=CONNECT host=example.com port=443 status=403 result=TCP_DENIED bytes=0
```

`decision` is `deny` exactly when squid answered 403; `src` is the container's address
on the agent network. HTTPS destinations are the CONNECT target (the host and port,
not the URL or the contents).

**Mapping `src` to a session.** The API knows each session's container id
(`sessions.container_id`). While a runner is alive,
`docker network inspect cloud-agents-egress --format '{{range .Containers}}{{.IPv4Address}} {{.ID}} {{.Name}}{{"\n"}}{{end}}'`
lists the address, container id and name of every member; join on the container id.
The address is reused once the container is gone, so a later recorder should capture
the pair at container start. This change does not add that to the API (it needs a
container inspect call in the async Docker package, which the offline tests cannot
exercise), so mapping is operational today.

## Upgrading

- **Behaviour change.** Sessions with no profile used to have unrestricted internet.
  They are now restricted. A profile whose policy is `full` is unchanged. To keep the
  old behaviour for everything, set `CLOUD_AGENTS_DEFAULT_NETWORK_POLICY=full`
  explicitly; to move specific work back, give those profiles `full`.
- **First-run gaps.** The shipped allowlist is a starting point. A session that needs a
  host not on it fails with a proxy 403 (visible in `docker compose logs egress-proxy`
  as a `decision=deny` line naming the host); add the host to
  `deploy/egress/allowed-domains.txt` and reconfigure.
- **A manually created egress network.** If you earlier ran `docker network create
  --internal egress-net` and set `CLOUD_AGENTS_RESTRICTED_NETWORK=egress-net`, Compose
  now creates a network of that name itself. Remove the manual network (or unset the
  variable to use the default name) before `docker compose up`.
- **Callbacks.** `CLOUD_AGENTS_CALLBACK_API_URL` defaults to `http://api:8080` in the
  compose files, which resolves on the agent network. A profile using `full` lands on
  the default bridge, where that name does not resolve: set a URL reachable from the
  bridge if `full` sessions need the MCP callbacks.
- **Not on the compose stack.** A deployment that does not use these compose files and
  sets neither `CLOUD_AGENTS_RESTRICTED_NETWORK` nor a default policy now gets
  `restricted` failing closed to **no network** for profile-less sessions (their clone
  fails) until it provisions an egress network or sets the default policy to `full`.

## Verifying

`scripts/check-egress.sh` (needs a Docker daemon; internet access for the allowed-host
assertion) runs a client on a network configured like a restricted agent's and asserts
that an allowlisted host passes through the proxy, an arbitrary host is refused by the
proxy, neither an arbitrary host nor a bare IP is reachable without the proxy, an
internal peer is reachable directly, and the access log has the allow and the deny.
`scripts/check-egress.sh --live` runs the same client against a running compose stack.
CI runs the standalone form (`egress-proxy` job in `docker-build-ci.yml`).
