# Per-source failed-authentication throttle

A source that keeps presenting credentials the server refuses gets `429 Too Many
Requests` with `Retry-After`, without tripping the global flood backstop that
protects everyone else.

Code: `src/throttle/throttle.l` (`CloudAgents.Throttle`, pure: settings parsing,
source key, bucket arithmetic), `src/handlers/source_throttle.l`
(`CloudAgents.SourceThrottle`: the bounded table, the atomic charge, the glue), the
call sites in `admitRequest` (`src/main.l`, `failedAuthRefusal`) and
`authenticateGitHubBearerWith` (`src/handlers/oauth.l`). Tests:
`tests/throttle_tests.l` (pure, table and concurrency, offline) and the tests at the
end of `tests/security_events_paths_tests.l` (live Postgres).

## Why a second limiter

`CloudAgents.OAuth` already stops validating unrecognised bearers with GitHub once
30 distinct rejected bearers sit in the one-minute negative cache. That counter is
global by design, so a single source could fill it and make every other caller's
uncached bearer unvalidatable for a minute. The per-source budget is charged first, so
one source runs out of budget long before it can contribute more than its share of
the global count.

## Behaviour

- Only **credential guessing** is charged: a bad, unknown or revoked bearer, an
  operator-token mismatch, an invalid import token, an unknown hand-off token (`rf_`), a maintenance-token denial
  (`SourceThrottle.isGuessFailure`). These are NOT charged, and are answered 401 as
  before (and recorded in the audit trail): a request with no bearer, a valid
  identity refused by policy (not whitelisted, for example a signed-in user whose
  page keeps polling), and a deployment with nothing configured. A legitimate
  client can produce those on every poll, so charging them would let one such user
  lock out everyone sharing their address.
- A source with `CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE` guesses (default
  **10**) in its window has its next guess answered **429** with `Retry-After`
  (seconds left in the window). Nothing more is charged for refusals.
- The check and the charge are **one atomic step** under one lock
  (`Buckets.chargeOrRefuse`), and an uncached GitHub bearer is charged *before* it
  is validated with GitHub (`reserveValidation`; a validation that succeeds gives the
  charge back, `refundValidation`). So however many requests arrive in parallel, at
  most the budget's worth of guesses are admitted and at most that many reach GitHub
  per window from one source. A throttled source's uncached bearers are refused
  with no outbound validation and no negative-cache row, so they add nothing to the
  global backstop.
- A credential the server can recognise without an outbound call still works for a
  throttled source: the operator token, a cached GitHub token, a valid import token, a valid hand-off token.
  An uncached, genuinely valid GitHub token from a throttled source is refused until
  the window passes (users behind a shared address share a source).
- The window is **fixed** (60 seconds from a source's first charge), so a source
  that times its guesses around a boundary can make up to twice the budget within
  any 60 seconds (the end of one window and the start of the next).
- The security events trail's own per-source cap on failure rows (60 a minute,
  `docs/security-events.md` section 5) keys on this same trusted-hop entry, so the
  throttle and the audit cap agree on who a source is and neither can be charged
  to a victim by a forged `X-Forwarded-For` prefix.
- The 429 is recorded in the security events trail as `auth_throttled`
  (`reason = throttled`, `docs/security-events.md`), once per source per minute,
  with a bounded two-generation latch; if the latch is full of live sources the
  stdout line is still written (`store="dedupe_full"`) with no row. The guesses that
  earned the throttle are recorded as `auth_failure` as before.
- Not covered: the sign-in code exchange (`POST /api/auth/github/exchange`) keeps its
  own separate flood backstop and is not per-source throttled.

## Settings (read on each use, parsed strictly)

| Variable | Default | Meaning |
|---|---|---|
| `CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE` | `10` | guesses per source per minute; **exactly `0` disables** the per-source throttle (the global backstop still applies). Anything that is not 1 to 6 digits (garbage, a sign, spaces, a decimal) keeps the default: a typo can never silently disable the limit |
| `CLOUD_AGENTS_TRUSTED_PROXY_HOPS` | `1` | how many `X-Forwarded-For` entries, counted from the right, to skip to find the client. `1` means "the rightmost entry is the client" (what the shipped Caddyfiles produce: they overwrite the header with one address). `0` ignores the header entirely. Above 8 or garbage keeps the default |

The startup log states the active configuration (`SourceThrottle.banner`). It cannot
tell whether the proxy in front really sets the header, so it does not warn about
that; the line says which entry is trusted and that a proxy you control must set it.

## The source is unverified: what that means, and the deployment that fixes it

`Lyric.Web`'s request has no peer address. The only source information is
`X-Forwarded-For`, which the application cannot verify. The throttle is therefore
only as sound as whatever sets that header. **The residual risk:** anyone who can
choose the `X-Forwarded-For` entry the application trusts can name another
address there and spend that address's budget with their own bad guesses, which
makes that address's own fresh GitHub validations answer 429 for up to a minute
(its cached credentials, the operator token and valid import tokens still work).
The same applies in reverse: on a deployment where every client reaches the API
through one proxy that does not pass the real address, **all clients share one
bucket**, and one client's guessing throttles everyone's fresh validations. Both are
fixed in one place, the proxy: it must set the header to the address it actually
saw, discarding what the client sent.

- **Shipped Caddyfile (`deploy/Caddyfile`, Caddy is the edge):** Caddy trusts no
  proxy, so `header_up X-Forwarded-For {client_ip}` hands the API the connecting
  address and nothing the client sent.
- **Coolify (`deploy/Caddyfile.coolify`, Coolify's proxy is in front of Caddy):**
  without more, Caddy would see only the front proxy's address and everyone would
  share a bucket. The file declares `trusted_proxies static private_ranges` with
  `trusted_proxies_strict` and `client_ip_headers X-Forwarded-For` in its global
  options, so Caddy resolves the client from the right of the header, skipping the
  trusted front proxy (a value a client prepends cannot become its address), and
  `header_up X-Forwarded-For {client_ip}` passes that single address on. This
  assumes the front proxy is on a private address; change `trusted_proxies` if not.
  These Caddy directives were written against the Caddy documentation and could not
  be run here (no Caddy or Docker daemon in the build environment): confirm with
  `caddy validate` and a request through the stack that `/api` sees the real client
  address.
- **API exposed directly (no proxy):** a client can send any `X-Forwarded-For`. Put a
  proxy in front, or set `CLOUD_AGENTS_TRUSTED_PROXY_HOPS=0` (the header is then
  ignored: no source is identified and only the global backstop applies) or
  `CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE=0`.
- Behind more than one trusted proxy that each append an address, raise
  `CLOUD_AGENTS_TRUSTED_PROXY_HOPS` to match.

Unidentifiable and forged sources are bounded rather than ignored:

- **Unknown sources have no bucket.** A header that is absent, empty, shorter than
  the hop count, not shaped like an IPv4/IPv6 address (hex digits, `.` and `:`, 2 to
  45 characters), or over 1000 characters yields no key. Such requests are never
  throttled by this mechanism and are limited only by the global backstop. A shared
  "unknown" bucket would let one anonymous flood lock out every other anonymous
  caller, so there is none.
- **Table entries cannot be made from arbitrary text** (the address-shape check), and
  the table is bounded: 4096 sources per generation, two generations. A source
  found in either generation is always charged (and carried forward). A source in
  neither is not tracked while the current generation is full: it falls back to the
  global backstop. Live buckets are never cleared or evicted early, so filling the
  table cannot reset anyone's budget. A generation can briefly exceed the bound by
  the sources carried forward from the previous one, so memory is at most twice it.
- **Rotating the header** (a different address on each request) escapes the
  per-source budget and falls back to the global backstop, the position before this
  limiter existed.

## Rate limiting in Caddy

Caddy's `rate_limit` is not part of the stock `caddy:2` image the compose files use:
it is the third-party `mholt/caddy-ratelimit` module and needs a custom build with
`xcaddy`. The deployment does not build Caddy, so the limit is kept in the
application. An operator who builds a Caddy with that module can add a coarse
per-address request limit in front of the API; it complements this throttle and does
not replace it, which knows which requests were credential guesses.
