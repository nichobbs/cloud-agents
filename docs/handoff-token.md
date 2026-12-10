# Hand-off service token (`rf_`)

A narrow server-to-server credential so a separate product (Rangefinder's **Hand to agent** step,
`docs/rangefinder-handoff.md` decision 2) can start and read cloud-agents sessions without a browser session or the
operator token. It is modelled on the import tokens (`docs/claude-session-import.md`): minted by a person, shown
once, stored only as a SHA-256, expired on the database clock, revoked, restricted to its own routes, audited and
accepted by the auth middleware.

## What it is

- An organisation credential. An organisation owner or admin (or the operator token) mints it under
  `/api/orgs/{id}/handoff-tokens`. It acts in that organisation's tenant and nowhere else: the
  `X-CloudAgents-Org` header is ignored for it.
- It acts as **no user**. Its sessions belong to a synthetic owner `handoff:<token id>`
  (`CloudAgents.Handoff.userIdFor`), so the ordinary session ownership rule ("a session is visible to the user
  that created it, inside its tenant") gives "only sessions it created" with no new table or join. A second token of
  the same organisation, an organisation member and another organisation all see 404 for those sessions.
- Table `handoff_tokens` (migration `0021`): `id`, `tenant_id`, `created_by` (an actor label), `token_hash`
  (SHA-256 of `handoff:` + the token), `label`, `created_at`, `last_used_at`, `revoked_at`, `expires_at`. Like
  `import_tokens` it is a global table without forced RLS, because the lookup runs before any tenant is known; the
  handlers authorise each call themselves and every listing is filtered by the caller's organisation.
  The app role holds `SELECT`, `INSERT` and `UPDATE` only.

## Routes it may call

Exactly these (`CloudAgents.Handoff.classifyRoute`: exact method and path, case-sensitive, no trailing slash, a
session id of 1 to 64 of `A-Za-z0-9_-`):

| Method and path | Notes |
|---|---|
| `POST /api/sessions` | the branch must match `rf/<ticket-key>-<number>-<slug>` (400 otherwise); no feature space or area; the session is owned by the token |
| `POST /api/sessions/{id}/messages` | starts a run; attachments are refused (400) |
| `GET /api/sessions/{id}` | new route, also available to ordinary users for their own sessions (repo, branch, harness, model, status, archived) |
| `GET /api/sessions/{id}/events` | the hash-chained capture events |
| `GET /api/sessions/{id}/credential-grants` | what the run was given |
| `GET /api/sessions/{id}/ledger` and `GET /api/sessions/{id}/ledger/entries/{entryId}` | the ledger read routes |

Everything else answers **403** (`not_allowed`, recorded), including listing sessions, cancel, delete, profile,
ledger writes, the inbox, spaces, `/api/orgs/*` (a token cannot mint tokens), credentials and the vault, `/api/admin/*`
(freeze) and imports. `/api/maintenance/*` answers 401 to it (that prefix accepts only the maintenance token). A
session id that is not the token's own, or belongs to another organisation, answers 404.

The branch rule: key starts with a letter, letters and digits, at most 16 characters; ticket number 1 to 9 digits;
slug lower-case words joined by single hyphens, 1 to 60 characters (`rf/PROJ-123-add-login`).

## What is not loosened

Every run a token starts goes through the same gates as any other run, with nothing added to bypass them:

- `Freezes.gate(tenant, user)` is asked on create and send; a frozen tenant (or global freeze) refuses the token
  (403, recorded as `frozen`). Reads still work during a freeze. The container start path asks the gate again.
- `RunnerCredentials.selectCredentials` decides what the run receives and `run_credential_grants` records it.
  The repository credential still comes from the per-run GitHub App installation token (the organisation's own App
  or the platform App), minted after the freeze gate.

## Limits

- Lifetime: 30 days by default, `ttlDays` 1 to 90 on the mint request; more than 90 is refused (400), never
  shortened. Expiry is judged on the database clock in the statement that records the use.
- At most **5 live tokens per organisation** (`CLOUDAGENTS_HANDOFF_MAX_TOKENS_PER_ORG`, 1 to 50, anything else is
  5). Live means not revoked and not expired. A mint over the cap answers 409 and writes nothing. Mints for one
  organisation are serialised by a row lock, so concurrent requests cannot exceed the cap.
- Label 1 to 100 printable characters.

## Failed use

- An **unknown** `rf_` token is a credential guess: charged to the request source's failed-authentication budget
  (`docs/auth-throttle.md`), answered 401, then 429 with `Retry-After` once the source is over budget, and recorded
  (`auth_failure`, mechanism `handoff_token`, reason `invalid`, `auth_throttled`).
- An **expired** or **revoked** token is refused 401 and recorded (reason `not_allowed`, actor
  `token:<id>:expired` or `token:<id>:revoked`) but is not charged: it is a genuine credential that ended, not a guess.
- A valid token on a route off the list is 403 and recorded (reason `not_allowed`, actor the synthetic owner),
  so a misconfigured integration is attributable.
- A valid token is never throttled by another credential's failures; the throttle charges failures only.

## Audit

`handoff_token_create` and `handoff_token_revoke` (target `token:<id>` plus the label on create; refusals and a cap
hit are recorded as failures), plus `auth_success` / `auth_failure` with mechanism `handoff_token`
(`docs/security-events.md`). No token value, prefix or hash is ever recorded; tests assert the raw value and its
first 12 characters appear in no stored row.

## Minting, listing and rotating

```sh
# Mint (owner or admin of the organisation, or the operator token). The secret is in the response once.
curl -sS -X POST "$API/api/orgs/$ORG/handoff-tokens" -H "Authorization: Bearer $CALLER" \
  -H 'Content-Type: application/json' -d '{"label":"rangefinder prod","ttlDays":30}'
# {"token":{"id":"...","label":"...","expiresAt":"..."},"secret":"rf_..."}

# List (no values) and revoke
curl -sS "$API/api/orgs/$ORG/handoff-tokens" -H "Authorization: Bearer $CALLER"
curl -sS -X DELETE "$API/api/orgs/$ORG/handoff-tokens/$TOKEN_ID" -H "Authorization: Bearer $CALLER"
```

Rotate (`docs/secret-rotation.md` runbook I): mint a new token, give it to Rangefinder, wait for sessions in flight
under the old token to finish, then revoke the old one. Because sessions belong to the token that created them, the
new token cannot read the old token's sessions; overlap the two for as long as runs take.

## Residuals

- **No vault model credentials.** Vault credentials are per user and a token is no user, so a run it starts receives
  no vault model API key (the repository credential can still come from the organisation's GitHub App). Until
  organisation-level model credentials exist, such a run needs another source for its harness credentials. This is
  the main follow-up before the token is useful end to end.
- A token cannot set a session profile, so a run gets the default egress policy and no profile grants.
- Organisation owners do not see a token's sessions in the UI; they are readable only through the token.
- There is no per-token cap on sessions created or messages sent; the freeze switch and revocation are the brakes.
- A token outlives the admin who minted it; revoke it explicitly when that person leaves.
- Branch restriction is enforced by cloud-agents at session creation. A hand-off run's own installation token is
  read-only, so the agent cannot push at all; cloud-agents pushes the `rf/` branch itself at the end of the run
  (`docs/runner-credentials.md`, "Hand-off runs"). A ruleset limiting the App to `rf/*` is still worthwhile
  defence in depth (`docs/rangefinder-handoff.md` decision 1).
- `GET /api/sessions/{id}` is new and visible to ordinary users for their own sessions too.
