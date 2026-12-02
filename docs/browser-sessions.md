# Browser sessions: the browser never holds a GitHub token

Status: design, implemented in the commits that follow it.

## Problem

After "Sign in with GitHub" the user's GitHub OAuth token (scopes `repo read:user
read:org`) is returned to the browser and kept in `localStorage`. It is the API
bearer on every request and doubles as the GitHub connection for the repo, PR and CI
panels, which call `api.github.com` straight from the page. Anything that can read
`localStorage` (an XSS, a malicious extension, a shared device) walks away with a
long-lived token that can read and write the user's private repositories and works
without this server. It is finding #5 of `docs/review-2026-07-03.md` and item 3 of
the access-hardening ticket.

## Goal

1. The GitHub token never reaches the browser. It stays on the server, encrypted.
2. The browser holds an opaque, short-lived, revocable **session** that cannot be
   used against GitHub and is useless once it expires or is revoked.
3. Revoking the token at GitHub still ends the session within ten minutes, as today.
4. API clients that send a bearer keep working, with an explicit switch to close that
   door later.

## Design

### The session

A *browser session* is a row in a new global table `web_sessions` (a session is read
before any tenant is known, like `import_tokens` and `github_token_cache`, so it has
no row-level security and `CloudAgents.PgStore.WebSessions` authorises each read
itself).

| Column | Meaning |
|---|---|
| `token_hash` | SHA-256 of the session id (domain-separated, `browser-session:` prefix). **The only thing stored of the id.** Unique. |
| `public_id` | random handle for listing and revoking; not a credential |
| `user_id`, `login` | who it is for (`gh-<id>`, the GitHub login for display) |
| `csrf_hash` | SHA-256 of the per-session CSRF token |
| `github_token_encrypted` | the session's own copy of the GitHub token, encrypted with the existing `CloudAgents.Crypto` (the vault's key and format) |
| `created_at`, `last_used_at`, `expires_at` | absolute lifetime and idle clock |
| `github_validated_at` | when GitHub last confirmed the token |
| `revoked_at`, `revoked_reason` | set by logout, an admin, or GitHub rejecting the token |
| `created_source`, `created_user_agent` | the unverified `X-Forwarded-For` text and user agent at sign-in, for the user's own session list |

**Why a separate encrypted copy and not the vault's `GITHUB_TOKEN`.** The vault entry
is only written at sign-in when the user has none (a hand-configured fine-grained PAT
must never be overwritten, #441), and runner containers receive it. The session must
track the token *this sign-in* produced, so its validity means "GitHub still honours
the token this person authenticated with". The vault is left exactly as it is.

**The session id** is 32 bytes' worth of randomness (three random UUIDs' hex digits,
366 bits, well over the 256 required) with a `cas_` prefix (so it is recognisable and
distinct from import tokens, `cai_`). It is minted server-side only after a
successful code exchange, never accepted from a client (no session fixation), shown
once in a `Set-Cookie` and then only its hash exists.

**Lifetimes.** Absolute 12 hours (`CLOUD_AGENTS_SESSION_TTL_HOURS`, 1 to 168), idle
2 hours (`CLOUD_AGENTS_SESSION_IDLE_HOURS`, 1 to 24, never longer than the absolute
one). Each admitted request moves `last_used_at` forward, at most once a minute (so a
busy page does not write on every call). A GitHub token is re-confirmed with GitHub at
most every 10 minutes (`github_validated_at`), the same cadence as today's validation
cache.

### The cookie

`Set-Cookie` on the sign-in response:

```
__Host-cloud_agents_session=<id>; Path=/; Max-Age=<remaining>; HttpOnly; Secure; SameSite=Strict
```

- **HttpOnly**: script cannot read it, so XSS can use a session in that page but cannot
  carry it away.
- **`__Host-` prefix, `Secure`, `Path=/`, no `Domain`**: the browser refuses the cookie
  unless it is set over TLS by this exact host, and a sibling subdomain cannot
  overwrite it ("cookie tossing").
- **Secure behind a TLS-terminating proxy.** The API sees plain HTTP from Caddy (or
  Coolify's proxy). It treats the request as secure when `X-Forwarded-Proto` is
  `https` (both shipped Caddyfiles set it; the public Caddy overwrites it, the Coolify
  one trusts only private proxies). `CLOUD_AGENTS_COOKIE_SECURE=1` forces Secure (a
  deployment whose proxy does not set the header), `=0` forces it off (plain-HTTP
  development), default `auto`. Without Secure the name is `cloud_agents_session` (the
  `__Host-` prefix is not allowed without it). The server reads **only the name its
  own Secure decision calls for**, so a planted lookalike cookie is ignored.
- **SameSite=Strict, not Lax.** The OAuth round trip is GitHub redirecting the
  browser to the SPA's `/auth/callback`; that page then calls the exchange with a
  same-origin `fetch`, and the cookie is set by *that response*. No cookie has to
  travel on the cross-site navigation, so Strict costs nothing. A user following an
  external link into the app lands on the static shell (no cookie needed) and its
  API calls are same-site `fetch`es that carry the cookie.
- **Max-Age** is the remaining absolute lifetime, so the browser drops it with the
  session. The API is same-origin with the SPA (Caddy serves both); a separate API
  origin is not supported (the server has no CORS, as it did not before).

### CSRF

A cookie is an ambient credential, so every **state-changing** request authenticated
by cookie must prove it came from the app:

1. a per-session **CSRF token** in the header `X-CloudAgents-CSRF`. It is generated at
   sign-in, only its hash is stored, and the page learns it from the exchange
   response and from `GET /api/auth/session` (which a cross-site page cannot read: no
   CORS). A cross-site form or `fetch` cannot set a custom header without a CORS
   preflight, which the server never grants;
2. when the browser sends them, **`Sec-Fetch-Site`** must be `same-origin` (or `none`),
   and **`Origin`** (else the `Referer`'s origin) must equal this deployment's origin
   (`<scheme from X-Forwarded-Proto>://<Host>`, plus any in
   `CLOUD_AGENTS_ALLOWED_ORIGINS`); `Origin: null` is refused;
3. `SameSite=Strict` as the first line of defence.

Safe methods (`GET`, `HEAD`, `OPTIONS`) need none of this, because **no GET route
changes state** (the route table is checked by a test that lists every GET route).
Requests that carry an `Authorization` bearer (the operator token, import tokens,
maintenance, callback tokens, GitHub bearers, CLI and API clients) are not ambient and
are exempt from CSRF; they never involve the cookie. If a request carries both, the
bearer is what authenticates it.

### Authenticating a request

`AuthMiddleware` (`admitRequest`) is extended, not replaced. In order:

1. paths that were already exempt (`/api/health`, `/api/auth/*`, container callbacks)
   stay exempt (the new `/api/auth/session*` handlers authenticate themselves);
2. maintenance and import-token handling, unchanged;
3. **if there is no `Authorization` bearer and the expected session cookie is
   present**: look the session up by hash. Unknown id: a failed credential guess,
   charged to the per-source throttle exactly like a bad bearer (`isGuessFailure`),
   answered 401 (or 429 once the source is over budget). Revoked, expired or idle
   session: 401 `session ended`, *not* charged (the id was genuine; an honest browser
   with an old tab must not exhaust its address's budget). Then the whitelist is
   re-applied on every request (as it is for a cached bearer, #424), the CSRF rule
   above for unsafe methods, and the GitHub revalidation if it is due;
4. otherwise the existing bearer path, unchanged, except for the compatibility switch
   below.

After admission the request continues exactly as a bearer-authenticated one: personal
tenant, `X-CloudAgents-Org` membership check, security event, read-only import guard.
The audit **mechanism** is the new `web_session`.

### GitHub revocation and expiry

Every 10 minutes of use, the stored token is presented to `GET /user`:

- accepted: `github_validated_at` moves, the request proceeds;
- **confirmed rejection** (401/403 from GitHub): if the user has expiring-token
  metadata (`github_oauth_refresh`), the existing refresh (`doRefresh`) is tried and
  the session keeps the new token; otherwise the session is **revoked**
  (`revoked_reason = github_revoked`) and the request is refused. Revoking the token
  at GitHub therefore ends the session within ten minutes of its next use, as it does
  today, and a revoked session never comes back;
- **GitHub unreachable** (a transport error): the request fails closed (401) but the
  session is not revoked, as the bearer path does not negatively cache transport
  failures either.

Because the session never exposes the token, the PWA no longer calls
`/api/auth/github/refresh`; the server refreshes expiring tokens itself. The endpoint
stays for bearer clients.

### Logout, listing, revocation, the kill switch

- `POST /api/auth/session/logout` revokes the current session and clears the cookie
  (`Max-Age=0`). Idempotent.
- `GET /api/web-sessions` lists the caller's active sessions (public id, created, last
  used, user agent, unverified source, a `current` flag); `DELETE
  /api/web-sessions/{publicId}` revokes one of **their own** (another user's id is a
  404). Both go through the normal middleware, so DELETE needs CSRF.
- `POST /api/admin/web-sessions/revoke` (operator only; body `{"userId": "..."}`)
  revokes every session of a user: the incident control. Revocation is an
  `UPDATE`, immediate for every instance (each request reads the row).
- **Kill switch (`docs/kill-switch.md`).** Sessions and freezes are independent: a
  frozen user keeps a session and can read, but starts no runs and receives no
  secrets, exactly as with a bearer. The runbook adds "revoke the user's sessions" as
  an optional step when the account itself is suspect.
- Expired and revoked rows are deleted after seven days by the same best-effort sweep
  that writes them.

### Compatibility

- `Authorization: Bearer <GitHub token>` keeps working for API clients, controlled by
  **`CLOUD_AGENTS_ACCEPT_GITHUB_BEARER`** (default on, so no deployment's clients break
  silently; the value `0` closes it, and a closed gate answers 401 with a message that
  says to sign in through the app). It governs only GitHub-token bearers: the operator
  token, import tokens, maintenance and callback tokens are separate mechanisms and
  unaffected. The startup log states the setting.
- `POST /api/auth/github/exchange` no longer returns the token. It returns
  `{ login, userId, csrfToken, expiresAt }` and sets the cookie. A script that used the
  exchange to obtain a bearer must instead use a GitHub token it already has (a PAT,
  or `gh auth token`) as the bearer. An old PWA bundle still in a service-worker cache
  during a deploy cannot sign in until it updates (the app is deployed as one unit;
  `registerType: autoUpdate` swaps it on the next navigation).
- `/api/auth/github/refresh` and `/api/auth/github/logout` are unchanged for bearer
  clients.
- Legacy browser state: on first load the new bundle deletes the `cloud_agents_token`
  key and the GitHub entry of `cloud_agents_connections` that an earlier sign-in
  wrote, so an upgraded browser stops holding the token at once. The user signs in
  again (their old bearer would still work against the server while the compat switch
  is on; clearing it locally is the point).

### Audit and throttling

Security events (`docs/security-events.md`), no secrets, never a session id, cookie or
token:

- `web_session_create` (success; the sign-in's existing `auth_success sign-in` row
  stays), `web_session_logout`, `web_session_revoke` (success; target `self`,
  `public:<id>`, `user:<id>` or `github` with the reason as the target, and a failure
  row for a refused attempt).
- failed session authentication is an `auth_failure` with mechanism `web_session`
  (reason `invalid` for an unknown id, `not_allowed` for a revoked or expired one);
- an unknown session id is charged to the per-source throttle like every other
  credential guess (`CloudAgents.Throttle`, `docs/auth-throttle.md`).

## What this does NOT cover

- **XSS in the app.** HttpOnly stops the session being *carried away*, but script in
  the page can still make authenticated requests as the user for as long as the page
  lives (and read the CSRF token). The design narrows what a stolen browser state is
  worth (no GitHub token, nothing usable after logout or twelve hours); it does not
  make the page trustworthy.
- **Keys the user types into the Integrations page** (Anthropic, OpenAI, Gemini,
  OpenCode keys, and a GitHub personal access token pasted there) are still kept in
  `localStorage` by that page's explicit action, so the repo and model pickers can call
  the providers directly. They are not the sign-in token and are untouched here; the
  GitHub repo, PR and CI panels now go through the server (vault token) first, and
  fall back to a pasted PAT only if the user supplied one. Removing that fallback is a
  follow-up.
- **The vault.** `GITHUB_TOKEN` stays in the credential vault for runner containers and
  server-side GitHub features, as before.
- **No second factor of our own.** MFA is GitHub's.
- **Cross-origin API deployments** (the SPA and the API on different origins) are not
  supported: there is no CORS, with or without this change.
- **A compromised server or database key** still exposes the stored tokens (as the
  vault already would).
- **The existing 10-minute window** between a token being revoked at GitHub and the
  server noticing it.

## Testing

Pure core (`CloudAgents.WebSession`): id generation shape, the hash, expiry/idle/
revalidation arithmetic, the CSRF/Origin decision, cookie building and parsing.
Live Postgres: hash-only storage, the token encrypted at rest, create/lookup/expire/
idle/revoke, revocation by user, the whole auth path through `admitRequest` (cookie
admits, unknown/expired/revoked refuse, only unknown charges the throttle, CSRF
required on POST and not on GET, bearer paths unchanged, the org header still checked,
the freeze interplay, the compatibility switch), and audit rows. A browser check with
Playwright against the real server covers cookie flags and the login round trip as far
as it can without GitHub.
