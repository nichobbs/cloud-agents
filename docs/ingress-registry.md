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
With it unset nothing below applies and a run is exactly as before.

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

## What is not done here

- **The egress allowlist.** `deploy/egress/allowed-domains.txt` still lists `registry.npmjs.org`; while it does, a
  run can reach the public registry directly and the proxy is advisory. Removing it, and attaching the proxy to the
  runner networks, is a deployment change that needs the proxy running; see the deployment notes in the platform
  repository's `docs/specs/ingress-proxy-mvp.md`. A deployment that removes the line without running the proxy has
  no working `npm install`.
- Non-npm ecosystems (pip, cargo, Go): the proxy is an npm registry proxy.
- Anything beyond the first-party tenant: the key is per organisation.

## Verifying

`scripts/test-ingress-registry.sh` (offline) covers the managed block: written for a key, never duplicated,
removed when the key is gone, the user's own lines kept, mode 600, a key with a newline or space refused.
`tests/ingress_registry_tests.l` covers the URL and key rules and the environment; `tests/ingress_key_tests.l`
(live Postgres) the store and the routes. The live check, on a Docker host with the proxy running, is: a package
the feed marks malicious is refused by `npm install` in a runner, and with the allowlist line removed a runner
cannot reach `registry.npmjs.org` directly.
