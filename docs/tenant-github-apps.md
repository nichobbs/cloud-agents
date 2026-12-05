# Per-tenant GitHub Apps

Extends `docs/runner-credentials.md` (D1, D4). Status: built (migration `0016`, `CloudAgents.PgStore.TenantGithubApps`, `CloudAgents.RunnerBroker.resolveRepoCredential`, `/api/orgs/{id}/github-app`).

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
2. **Platform App**, if configured and the tenant App did not give a token for a
   coverage reason (`no_installation`, `not_covered`).
3. **Vault `GITHUB_TOKEN`**, unless a requirement below refuses the run.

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
step 2 still applies (the platform App is an App token) but step 3 does not.

## Storage

Migration `0016_tenant_github_apps`: `tenant_github_apps(tenant_id PK, app_id,
key_encrypted, require_tokens, updated_by, updated_at)`, forced row-level security on the
tenant like every tenant table. One App per tenant. The key is encrypted with the vault
cipher (`CloudAgents.Crypto`), is listed in `CloudAgents.PgStore.Reencrypt.targets`, is
never returned by any endpoint and is never logged, audited or put in a container.

## API

Owner or admin of the organisation only (a plain member gets 403, a non-member 404):

- `GET /api/orgs/{id}/github-app`: `{"configured":false}` or
  `{"configured":true,"appId":"...","requireTokens":false,"updatedAt":"..."}`.
- `POST /api/orgs/{id}/github-app`: body `{"appId":"...","privateKey":"-----BEGIN ...","requireTokens":false}`.
  The id must be a valid App id and the key a PEM RSA key that signs and verifies a test
  JWT (`CloudAgents.GitHubApp.selfCheck`, the same check the startup banner uses); at most
  8 KiB. Replaces any existing App. The response is the status above.
- `DELETE /api/orgs/{id}/github-app`: removes it (runs then use the platform App or the
  vault token).

Security events `github_app_set` and `github_app_clear` record the change (organisation,
actor, never the key or its id).

## Not in this change

- Personal-tenant Apps (a user bringing their own). The table and broker are tenant-generic;
  only the endpoint is org-only.
- More than one App per tenant (for example one per GitHub organisation). An App can be
  installed on several organisations, so one per tenant covers the common case.
- A live check against GitHub at set time (the first run that mints is the check).
- A PWA settings panel.

## Observability

The grant record (`run_credential_grants`) is unchanged: its `installation_id` identifies
which App minted the token, since installation ids are unique across Apps.
