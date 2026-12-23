# Per-tenant GitHub Apps

Extends `docs/runner-credentials.md` (D1, D4). Status: built (migrations `0016`, `0020`, `CloudAgents.PgStore.TenantGithubApps`, `CloudAgents.RunnerBroker.resolveRepoCredential`, `/api/orgs/{id}/github-app`).

## Why

The platform registers one GitHub App. Some organisations will not install a third-party
App, but will register and install their own on chosen repositories. This lets an
organisation bring its own App: its owner or admin stores the App id and private key, and
runs in that organisation's tenant mint installation tokens with it. The platform App and
the vault fallback keep working for everything else.

## Resolution order (per run)

For a session in tenant T that needs a repository credential:

1. **Tenant App**, if T has one: look up the installation of each of the session's
   repositories and mint, exactly as D1 does for the platform App.
2. **The platform** (testamur), if `CLOUD_AGENTS_PLATFORM_URL` is set and T stored a platform key
   (docs/runner-credentials.md "Platform-minted tokens"), and the tenant App did not give a token for a
   coverage reason (`no_installation`, `not_covered`).
3. **Platform App** (cloud-agents' own), if configured and the sources above did not cover the session or the
   platform could not be reached.
4. **Vault `GITHUB_TOKEN`**, unless a requirement below refuses the run.

A tenant App that fails for any other reason (rejected key, GitHub unreachable, an
unusable mint response) does **not** fall through to the platform App or the vault: the run
is refused with the failure message. The organisation chose its own App; a silent switch to
a broader credential would defeat that choice.

A stored tenant App that cannot be read (database error, undecryptable key) refuses the run
for the same reason. It never degrades to the vault token.

## Requiring tokens per organisation

`require_tokens` (set with the App; the request must state it, `false` for no requirement) behaves like
`CLOUD_AGENTS_REQUIRE_APP_TOKENS=1` for that tenant only: no fallback to the vault token.
The effective requirement is the deployment switch OR the tenant's flag. With the flag on,
steps 2 and 3 still apply (both give per-run tokens) but step 4 does not.

## Strict isolation

`strict_isolation` (migration `0020`, set with the App; the request must state it) removes
steps 2 and 3: neither the platform nor the platform App is tried for this tenant. Its runs use the tenant App, then
the vault token (unless `require_tokens` forbids it). Use it for an organisation that must
never have its repositories reached by the platform's App. The run-token renewal path
applies the same candidate list as the start of the run.

A refusal because tokens are required does not name a single source: the requirement can come
from the deployment (`CLOUD_AGENTS_REQUIRE_APP_TOKENS`) or from the organisation's setting.

## Reading the stored App

The start of a run reads the tenant's `require_tokens` from the status row (no decryption).
The key is decrypted only for a run that needs a repository credential, so a run with no
repository grant never touches it.

## Storage

Migration `0016_tenant_github_apps`: `tenant_github_apps(tenant_id PK, app_id,
key_encrypted, require_tokens, strict_isolation, updated_by, updated_at)`, forced row-level security on the
tenant like every tenant table. One App per tenant. The key is encrypted with the vault
cipher (`CloudAgents.Crypto`), is listed in `CloudAgents.PgStore.Reencrypt.targets`, is
never returned by any endpoint and is never logged, audited or put in a container.

## API

Owner or admin of the organisation only (a plain member gets 403, a non-member 404):

- `GET /api/orgs/{id}/github-app`: `{"configured":false}` or
  `{"configured":true,"appId":"...","requireTokens":false,"strictIsolation":false,"updatedAt":"..."}`.
- `POST /api/orgs/{id}/github-app`: body `{"appId":"...","privateKey":"-----BEGIN ...","requireTokens":false,"strictIsolation":false}`.
  The id must be a valid App id and the key a PEM RSA key that signs and verifies a test
  JWT (`CloudAgents.GitHubApp.selfCheck`, the same check the startup banner uses); at most
  8 KiB. Replaces any existing App. The response is the status above.
  **All four fields are required.** `requireTokens` and `strictIsolation` have no default on
  purpose: a body that omits either is a `400` (the JSON decode fails), so a re-POST can never
  silently turn isolation or the token requirement off. A client written before
  `strictIsolation` existed must add it (`false` keeps the old behaviour). Note that
  `strictIsolation` alone stops the platform App being tried; a tenant still falls back to the
  vault `GITHUB_TOKEN` unless `requireTokens` is also `true`.
- `DELETE /api/orgs/{id}/github-app`: removes it (runs then use the platform App or the
  vault token).

Security events `github_app_set` and `github_app_clear` record the change (organisation,
actor, never the key or its id).

## Live check

Setting an App asks GitHub who it is: `GET /app` with a JWT the key signs
(`CloudAgents.GitHubApp.checkAppLive`). The typed id may be the numeric App id or the client id;
either matching the answer verifies it.

- GitHub answers 401 (the id and key do not belong together): `400`, nothing stored.
- The answer names a different App than the id typed: `400`, nothing stored.
- GitHub cannot be reached (transport failure, 5xx, rate limit): the App is stored and the answer
  says `"verified":false` with a `verifyNote` (a status text, never the key or JWT). The first run
  that mints is then the check, as before.

The save response carries `verified` and `verifyNote` beside the status fields; `GET` does not.

## Personal tenants

A user can bring their own App for their personal tenant (`personal:<user id>`), with the same
table, checks, flags and audit events (tenant is the personal one, target `personal`):

- `GET|POST|DELETE /api/me/github-app`, bodies as for an organisation. There is no role check:
  the route only ever reaches the caller's own personal tenant.

Sessions in a personal tenant already resolve the App by their tenant id, so nothing else changes.

## Settings panel

The Organisations page shows a "GitHub App" panel to an organisation's owner and admins, and on
the personal organisation for the user: App id, a write-only private key field (cleared after a
save, never read back), and the two flags. Changing a flag needs the key again, since it is never
returned.

## Not in this change

- More than one App per tenant (for example one per GitHub organisation). An App can be
  installed on several organisations, so one per tenant covers the common case.
- Applying a tenant's `require_tokens` to `request_secret` delivery (that path reads the
  deployment switch only).

## Observability

The grant record (`run_credential_grants`) is unchanged: its `installation_id` identifies
which App minted the token, since installation ids are unique across Apps.
