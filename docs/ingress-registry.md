# Registry proxy for runners (ingress)

A run's package manager can be pointed at the tenant's registry proxy (the platform's `ingress` service,
`testamur --ingress`) so that a package the platform judges malicious is refused before it reaches an agent. This
document is the cloud-agents half: where the tenant's key lives, how a run receives it, and what the egress
allowlist must say once the proxy is in place. The proxy itself, its policy and its verdict feed are specified in
the platform repository.

## Switch

The feature is off until the operator sets `CLOUD_AGENTS_INGRESS_URL` on the API, the registry proxy's base URL as
a runner reaches it (`http://ingress:4873`). It must be an `http` or `https` URL with a host and no user-info,
query or fragment; anything else is ignored with a startup warning (`CloudAgents.IngressRegistry.configProblem`).
With it unset nothing below applies and a run is exactly as before. Both compose files pass it to the API.

## Closing the public registry

`CLOUD_AGENTS_NPM_PROXY_ONLY` is the operator's statement that the proxy is running and runners must not reach the
public npm registry. Unset, blank or `0` is off (the default, so a deployment with no proxy is unaffected); any
other value is on. Set it for the `api` and `egress-proxy` services (one `.env` line in the compose files) and
recreate both. Then:

- the egress proxy denies `.npmjs.org`, `.npmjs.com` and `.yarnpkg.com` whatever `allowed-domains.txt` lists
  (`deploy/egress/start.sh` writes the rules `squid.conf` includes; without the script squid does not start);
- a run whose network policy is `full` is refused, because it does not go through the egress proxy;
- a run of an organisation with no ingress key still starts, but `npm install` fails in it;
- with no usable `CLOUD_AGENTS_INGRESS_URL` no run can install npm packages (the API warns at startup).

It does not cover npm packages fetched from somewhere else: a `git+https` or GitHub tarball dependency goes to the
allowlisted GitHub hosts, and images already contain what they were built with. It also cannot bind a network the
operator provisioned without this egress proxy.

## The tenant's key

An organisation owner or admin stores one key per organisation:

| Route | Effect |
|---|---|
| `POST /api/orgs/{id}/ingress-key` `{"key": "..."}` | set or replace |
| `GET /api/orgs/{id}/ingress-key` | `{"configured": bool, "updatedAt": ms, "proxyEnabled": bool}` |
| `DELETE /api/orgs/{id}/ingress-key` | clear |

The key is an opaque bearer the platform minted with the `ingress` scope (`POST /api/admin/tenants/{tenant}/keys`
with `"scope": "ingress"`); that scope reaches the proxy and no graph route, so a runner that leaks it exposes
package fetches and nothing else. cloud-agents does not interpret it. It is stored encrypted in
`tenant_ingress_keys` (migration `0030`, one row per tenant, forced row-level security), listed in
`Reencrypt.targets`, never returned by any route and never logged. It is 1 to 4096 printable ASCII characters with
no whitespace, because it ends up in a configuration file. Audit actions `ingress_key_set` and `ingress_key_clear`
(`docs/security-events.md`); a refused attempt is a failure row.

## What a run receives

When `CLOUD_AGENTS_INGRESS_URL` is set and the run's tenant has a key (`createRunnerContainer`, after the network
policy's proxy variables are in the environment):

- `npm_config_registry=<url>/`: npm, pnpm and yarn read it ahead of a cloned repository's own `.npmrc`, so a
  repository cannot choose the registry. Any `npm_config_registry` a vault credential carried is removed.
- `CLOUD_AGENTS_INGRESS_REGISTRY` and `CLOUD_AGENTS_INGRESS_KEY`, read by `docker/ingress-registry.sh`
  (`ingress-registry-setup`, called by every entrypoint). It writes a managed block into `~/.npmrc` giving the key
  for that registry only, mode 600, and the entrypoint then unsets `CLOUD_AGENTS_INGRESS_KEY`, so the harness does
  not inherit it in its environment. The home directory is a persistent volume, so the block is removed and
  rewritten on **every** run: clearing the key removes it from the next run's `~/.npmrc`.
- The proxy's host is added to `NO_PROXY`: it is reached directly over the internal network, never through the
  egress proxy, which refuses a private destination.

The key is infrastructure, like the callback token: a profile's grants do not govern it, and it is recorded in the
run's credential grant (`run_credential_grants`, name `CLOUD_AGENTS_INGRESS_KEY`, no value). It is not delivered to
an observer, and not to a `none`-network run, which could not use it.

**A stored key that cannot be read, or fails the shape check, refuses the run.** Starting it without the proxy
would quietly lose the protection the tenant asked for. A tenant with no key, or a deployment with no URL, is not
affected.

## Deploying it (operator steps)

Only a deployment can do these; none has been done or checked by this repository.

1. Run the platform's ingress (`testamur --ingress`) with `TESTAMUR_INGRESS_PUBLIC_URL=http://ingress:4873` (the
   exact URL runners use, or tarball fetches leave the proxy), `TESTAMUR_INGRESS_UPSTREAM=https://registry.npmjs.org`,
   its database, and `TESTAMUR_INGRESS_ENFORCEMENT=enforce`. Give it outbound access to the registry and to
   `api.osv.dev`.
2. Attach it to the restricted runner network with the name `ingress`:
   `docker network connect --alias ingress cloud-agents-egress <ingress container>` (or declare that network
   `external` in its compose file). It must not be published to the internet.
3. In the tenant's ingress policy file, list the packages that need install scripts in `scriptAllowlist`
   (for example `esbuild`): under `Enforce` any other package with one is denied, and a version younger than 7 days
   is hidden.
4. Mint a key with scope `ingress` for the tenant and store it: `POST /api/orgs/{id}/ingress-key`.
5. Set `CLOUD_AGENTS_INGRESS_URL=http://ingress:4873`, recreate `api`, run a session that does `npm install`, and
   check the decisions were recorded on the platform.
6. Set `CLOUD_AGENTS_NPM_PROXY_ONLY=1`, recreate `api` and `egress-proxy`, and check from a runner that
   `curl https://registry.npmjs.org/` is refused.

## What is not done here

- Non-npm ecosystems (pip, cargo, Go): the proxy is an npm registry proxy.
- Anything beyond the first-party tenant: the key is per organisation.

## Verifying

`scripts/test-ingress-registry.sh` (offline) covers the managed block: written for a key, never duplicated,
removed when the key is gone, the user's own lines kept, mode 600, a key with a newline or space refused.
`tests/ingress_registry_tests.l` covers the URL and key rules and the environment; `tests/ingress_key_tests.l`
(live Postgres) the store and the routes. `scripts/check-egress.sh` (Docker; CI job
`egress-proxy`) checks that the switch refuses the public registry. The live check, in a deployment with the proxy
running, is steps 5 and 6 above plus: a package the feed marks malicious is refused by `npm install` in a runner.
