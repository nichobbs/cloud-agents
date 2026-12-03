# Browser sessions: the browser never holds a GitHub token

Status: implemented (this document was written first, then revised to match what was built).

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

**The session id** is 366 bits of randomness (the hex digits of three random UUIDs; each
is a version-4 UUID with 122 random bits, from .NET's `Guid.NewGuid`, which draws from
the operating system's CSPRNG) with a `cas_` prefix (so it is recognisable and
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
- **Production behind TLS should set `CLOUD_AGENTS_COOKIE_SECURE=1`.** `auto` trusts
  `X-Forwarded-Proto`, which is right only while every request really arrives through
  the proxy that sets it; forcing Secure makes the `__Host-` cookie independent of that
  header. The shipped compose files set it (the shipped Caddyfiles terminate TLS); a
  plain-HTTP development setup leaves it out or sets `0`. The startup log states the
  effective cookie mode next to the bearer-acceptance line.
- **SameSite=Strict, not Lax.** The OAuth round trip is GitHub redirecting the
  browser to the SPA's `/auth/callback`; that page then calls the exchange with a
  same-origin `fetch`, and the cookie is set by *that response*. No cookie has to
  travel on the cross-site navigation, so Strict costs nothing. A user following an
  external link into the app lands on the static shell (no cookie needed) and its
  API calls are same-site `fetch`es that carry the cookie. **Strict governs when a
  cookie is *sent*, not whether a response may *set* one:** a cross-site page that makes
  the browser POST to this site (a form submission is enough) can have the response's
  `Set-Cookie` accepted. That is why the cookie-setting routes carry their own
  cross-site rule below ("Login CSRF").
- **Max-Age** is the remaining absolute lifetime, so the browser drops it with the
  session. The API is same-origin with the SPA (Caddy serves both); a separate API
  origin is not supported (the server has no CORS, as it did not before).

### Session count and fixation

- **At most 20 live sessions per user** (`maxLiveSessionsPerUser`). Creating one beyond
  that revokes the user's oldest (reason `session_cap`), so a stolen-then-forgotten
  sign-in cannot pile up indefinitely and the sessions list stays reviewable. Signing in
  revokes **nothing else**.
- **No id rotation is needed.** The id is minted by the server at sign-in from fresh
  randomness and is never accepted from the client, and there is no pre-login session
  whose id could be fixated. The one way to *plant* a session in a victim's browser is
  the login-CSRF path above, which is closed by the origin and content-type rules.
- A **per-session JSON response** (and every JSON response the API builds with
  `jsonResp`) carries `X-Content-Type-Options: nosniff`.

### CSRF

A cookie is an ambient credential, so every **state-changing** request authenticated
by cookie must prove it came from the app:

1. a per-session **CSRF token** in the header `X-CloudAgents-CSRF`. It is *derived*
   from the session id (a SHA-256 under its own domain: nothing about it is stored and
   knowing it reveals nothing of the id), so the page learns it from the exchange
   response and again, after a reload, from `GET /api/auth/session` (which a
   cross-site page cannot read: no CORS). A cross-site form or `fetch` cannot set a custom header without a CORS
   preflight, which the server never grants;
2. when the browser sends them, **`Sec-Fetch-Site`** must be `same-origin` (or `none`),
   and **`Origin`** (else the `Referer`'s origin) must equal this deployment's origin
   (`<scheme from X-Forwarded-Proto>://<Host>`, plus any in
   `CLOUD_AGENTS_ALLOWED_ORIGINS`); `Origin: null` is refused;
3. `SameSite=Strict` so the cookie is not even sent on a cross-site request.

Safe methods (`GET`, `HEAD`, `OPTIONS`) need none of this. **The rule for the codebase
is: do not add a state-changing GET route**, and do not rely on a cookie-authenticated
GET being safe to call from anywhere. That is a convention, not something a test
proves (`AGENTS.md` states it and every new GET route is reviewed against it). Some
existing GETs have side effects short of changing user data, and their exposure is
same-site only (with `SameSite=Strict` a cross-site page cannot make the browser send
the cookie with them at all):
`GET /api/sessions/{id}/workspace/{diff,files,file}` start a short-lived read-only
inspection container; `GET /api/models/{harness}` writes a model-listing cache row;
`GET /api/github/*` makes an outbound read with the user's vault token;
`GET /api/sessions/{id}/output` and `.../events` read a run's log (and may touch the
container); the `callbacks/*` GETs authenticate with the container's own bearer, not the
cookie. None of them create, delete or change a user's sessions, credentials, runs or
settings. If one of them is ever made to do more, it becomes a POST.

### Login CSRF and the cookie-setting routes

`POST /api/auth/github/exchange` and `POST /api/auth/session/logout` set or clear the
cookie, run before any session exists (so there is no CSRF token to demand), and live
under the middleware-exempt `/api/auth/` prefix. A hostile page could otherwise use
them: **login CSRF** (the page auto-submits a form to the exchange carrying the
*attacker's* own OAuth code; the victim's browser is silently signed in as the
attacker and the victim's later work, such as sessions and pasted secrets, lands in the
attacker's account) and **logout CSRF** (clearing the victim's cookie). `SameSite=Strict` does not
stop either, because it does not govern setting a cookie from a response, and a plain
`<form enctype="text/plain">` can carry a JSON-looking body (`{"code":"...","x":"="}`)
cross-site with no preflight. Both routes therefore enforce, before the body is parsed
or any cookie is touched:

- the **origin rule** (`CloudAgents.WebSession.originDecision`): a browser-supplied
  `Sec-Fetch-Site` must be `same-origin` or `none`, and `Origin` (else `Referer`) must
  be this deployment's origin or an allowed one. A client that volunteers none of them
  (a script) is not refused on that account;
- on the exchange, **`Content-Type: application/json`**: the only content types a
  cross-site HTML form can send are `text/plain`, `application/x-www-form-urlencoded`
  and `multipart/form-data`, and a cross-site `fetch` with `application/json` needs a
  CORS preflight the server never grants;
- logout additionally needs the CSRF token whenever it carries a live session, and
  sends the clearing `Set-Cookie` only when the origin rule passed.

A refusal is a 403, is recorded as a failed authentication of mechanism `web_session`
(`not_allowed`), and is not charged to the source's throttle (no credential was guessed).

The SPA's **OAuth `state` check** (`AuthCallback`) is a separate defence of the
*callback page*: a link `/auth/callback?code=<attacker's>&state=<anything>` is
refused because the page compares `state` with the value it stored in the victim's own
`sessionStorage` when *that* browser started the login, which a cross-site attacker
cannot read or set. It does not protect the exchange endpoint (a forged POST skips the
page entirely), which is what the rules above are for.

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
stays for bearer clients, under these rules: it is the **only** endpoint that returns a
GitHub token, it returns it only to a caller authenticated as that user by a GitHub
bearer that is **currently valid** (a fresh validation-cache hit, or a live
GitHub check), it is closed by `CLOUD_AGENTS_ACCEPT_GITHUB_BEARER=0` (as is
`/api/auth/github/logout`), its response is `Cache-Control: no-store`, and a token that
is no longer validated (expired, revoked at GitHub, replaced) is **not** exchanged for
the current one: the historical-cache path that once allowed that was removed, since
nothing in the app uses it and it handed the current token to any holder of an old one.
A browser session never receives the token from any route.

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

## Streams and long-lived requests

The app has exactly one streaming route, `POST /api/sessions/{id}/messages` (a run's
output as server-sent events). It is read with `fetch` and a stream reader, **not**
`EventSource`, and there are no WebSockets. It never authenticated through the URL:
today it sends the `Authorization` header, and under sessions it sends the cookie and the
CSRF header like any POST. A grep of the frontend finds no token in a query string, and
nothing here may add one. Concretely:

- the streaming table runs the same `AuthMiddleware` as every other route (the router's
  middleware applies to both tables), so the cookie is accepted, and the CSRF rule
  applies, **because it is a POST**; a stream needs no exemption;
- **a stream outlives its session by at most 15 seconds.** Authentication happens once,
  when the request arrives, and a run can stream for 30 minutes, so the stream's poll
  loop re-checks the session row every 15 seconds (`isLiveForStream`: not revoked, not
  past its absolute lifetime; the idle clock is ignored because the stream is the
  activity). A revoked or expired session ends the stream exactly as a client that went
  away does: the run's container is terminated and the handler returns "session ended".
  The same check also re-applies the sign-in whitelist (a user removed from it ends
  their open streams, as a new request would be refused), and **fails closed**: a
  stream that was admitted by a session but whose session cannot be identified, or whose
  state cannot be read, ends. Streams not admitted by a session (operator token, bearer)
  are not re-checked here.
  Revoking a session therefore also stops the run its page was watching; the kill switch
  is the control for stopping runs without ending sessions. An unreadable session state
  ends the stream too (fail closed);
- every other endpoint is an ordinary request authenticated each time. The GET that
  polls a run's output (`.../output`) is one of them.

## The GitHub proxy: the page's only way to GitHub

With no GitHub token in the page, the repo browser, the new-session repo picker and the
PR and CI panels use the server's proxy, which calls GitHub with the token the server
holds. That proxy is the part of this design that could become an open proxy or a token
oracle, so its whole surface is fixed and tested:

| Route (all `GET`, any signed-in caller) | Fetches (fixed host `api.github.com`) |
|---|---|
| `/api/github/repos/{page}` | `/user/repos?per_page=100&sort=pushed&direction=desc&page=<1..10>` |
| `/api/github/repos/{owner}/{repo}` | `/repos/<owner>/<repo>` |
| `/api/github/pulls/{owner}/{repo}/{branch}` or `.../{repo}?branch=` | `/repos/<owner>/<repo>/pulls?state=open&per_page=20&head=<owner>:<branch>` |
| `/api/github/checks/{owner}/{repo}/{branch}` or `.../{repo}?ref=` | `/repos/<owner>/<repo>/commits/<branch>/check-runs?per_page=50` |

The query forms exist because a branch containing a slash (`feature/x`) does not fit a
path segment. There are no other routes, no POST or other write, no caller-supplied
host, path or query, and no pass-through of caller headers.

- **Allowlist.** Each URL is built by a pure function from validated parts (owner and
  repo: 1 to 100 of `[A-Za-z0-9_.-]`, no leading `-` or `.`; branch: up to 255 of the
  same plus `/`, no leading `-` or `.`, no `..`; page: 1 to 10) and the finished string
  is then checked again by `isAllowedGitHubUrl`, which accepts only the four shapes
  above, structurally (a pull request's `head` must name the path's owner; every other
  path under `/repos/` is refused). A second check in `httpGetGitHubApi` insists on the
  `https://api.github.com/` prefix.
- **Credential handling.** The token is the caller's own vault `GITHUB_TOKEN`, sent only
  in the `Authorization` header of that one request. Redirects are **not followed**, so
  it cannot be replayed to another host; only a 2xx answer is returned; a 401 or 403
  from GitHub becomes a "reconnect GitHub" message, never GitHub's text; other upstream
  detail is logged server-side, not returned.
- **Bounds.** 15 seconds to connect and to read, at most 1 MiB of response read, a
  fixed `per_page` on every list.
- **Tests** (`tests/proxy_tests.l`): the four builders' exact outputs; hostile owners,
  repos, branches and pages (traversal, `@`, `%`, `#`, `?`, `&`, `=`, `:`, backslash,
  control characters, unicode, overlong); about forty URLs the allowlist must refuse
  (other hosts and schemes, a userinfo trick, other API paths, extra query parameters,
  another owner in `head`, `//`, `..`) and the six it must accept; the handlers' 400s.
- **Not a token oracle.** The proxy returns GitHub's data for that token and nothing
  about the token. A user can already read whatever their token can read; this adds no
  access they lacked and no access to anyone else's token.

The page still holds a GitHub credential in exactly one case: a **personal access token
the user pasted on the Integrations page** (it keeps a local copy so the repo browser
can fall back to calling GitHub directly if the server has no vault token). That is the
user's own deliberate action with a token of their choosing, not the sign-in token, and
it is called out under "What this does not cover".

## Local development

`vite` proxies `/api` to the API on port 8080. The proxy must keep the browser's `Host`
header (`changeOrigin: false`, set in `frontend/vite.config.ts`): Vite's string shorthand
rewrites it to the API's address, and then every unsafe request fails the Origin check
as cross-site (found by running the real app against the real server). Behind another
proxy that rewrites `Host`, list the browser's origin in `CLOUD_AGENTS_ALLOWED_ORIGINS`.
With plain HTTP set `CLOUD_AGENTS_COOKIE_SECURE=0` (the cookie is then `cloud_agents_session`,
not `__Host-`).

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
Live Postgres (`tests/web_session_tests.l`, 32 tests): hash-only storage, the token encrypted at rest, create/lookup/expire/
idle/revoke, revocation by user, the whole auth path through `admitRequest` (cookie
admits, unknown/expired/revoked refuse, only unknown charges the throttle, CSRF
required on POST and not on GET, bearer paths unchanged, the org header still checked,
the freeze interplay, the compatibility switch), and audit rows. A browser check with
Playwright against the real server covers cookie flags and the login round trip as far
as it can without GitHub.
