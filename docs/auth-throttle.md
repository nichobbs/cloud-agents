# Per-source failed-authentication throttle

A source that keeps presenting credentials the server refuses gets `429 Too Many
Requests` with `Retry-After`, without tripping the global flood backstop that
protects everyone else.

Code: `src/throttle/throttle.l` (`CloudAgents.Throttle`, pure: settings parsing,
source key, bucket arithmetic), `src/handlers/source_throttle.l`
(`CloudAgents.SourceThrottle`: the bounded table and the glue), the call sites in
`admitRequest` (`src/main.l`, `failedAuthRefusal`) and
`authenticateGitHubBearer` (`src/handlers/oauth.l`). Tests: `tests/throttle_tests.l`
(pure and table, offline) and three tests at the end of
`tests/security_events_paths_tests.l` (live Postgres).

## Why a second limiter

`CloudAgents.OAuth` already stops validating unrecognised bearers with GitHub once
30 distinct rejected bearers sit in the one-minute negative cache. That counter is
global by design (a per-caller one would have been keyed on an unverified header),
so a single source can fill it and make every other caller's uncached bearer
unvalidatable for a minute. The per-source budget is charged first, so one source
runs out of budget long before it can contribute more than its share of the global
count.

## Behaviour

- Each failed authentication (any mechanism: GitHub bearer, operator token, import
  token, maintenance token) from an identifiable source is charged to that
  source's fixed 60 second window.
- A source with `CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE` failures (default
  **10**) in the window has its next failure answered **429** with `Retry-After`
  (seconds left in the window). It is not charged further, writes no negative-cache
  row, and its uncached GitHub bearers are not validated with GitHub, so it costs
  no outbound round trip and adds nothing to the global backstop.
- A credential the server can recognise without an outbound call still works for a
  throttled source: the operator token, a cached GitHub token, a valid import
  token. The throttle changes how a failure is answered, not whether a valid
  credential is accepted. (An uncached, genuinely valid GitHub token from a
  throttled source is refused until the window passes; users behind a shared
  address share a source.)
- The 429 is recorded in the security events trail as `auth_throttled`
  (`reason = throttled`, `docs/security-events.md`), once per source per minute,
  so a hammering source writes one such row a minute rather than one per request.
  The failures that earned the throttle are recorded as `auth_failure` as before.
- Not covered: the sign-in code exchange (`POST /api/auth/github/exchange`) keeps
  its own separate flood backstop and is not per-source throttled.

## Settings (read on each use, parsed strictly)

| Variable | Default | Meaning |
|---|---|---|
| `CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE` | `10` | failures per source per minute; **exactly `0` disables** the per-source throttle (the global backstop still applies). Anything that is not 1 to 6 digits (garbage, a sign, spaces, a decimal) keeps the default: a typo can never silently disable the limit |
| `CLOUD_AGENTS_TRUSTED_PROXY_HOPS` | `1` | how many `X-Forwarded-For` entries, counted from the right, to skip to find the client. `1` means "the rightmost entry is the client" (one trusted proxy that appends the address it saw: the shipped Caddyfiles). `0` ignores the header entirely. Above 8 or garbage keeps the default |

## Source honesty and unknown sources

`Lyric.Web`'s request has no peer address. The only source information is
`X-Forwarded-For`, which is **unverified**: any client that can reach the service
without a proxy overwriting the header can send any value. The Caddyfiles in
`deploy/` make Caddy overwrite it with the address it saw (Caddy trusts no
incoming `X-Forwarded-For` by default); behind a second proxy declare that proxy
in Caddy's `trusted_proxies` so the real client address survives, and raise
`CLOUD_AGENTS_TRUSTED_PROXY_HOPS` to match the number of trusted proxies appended
after the client.

Because the value is unverified, the throttle is built so that forging it can only
make it less effective:

- **Unknown sources have no bucket.** A header that is absent, empty, shorter than
  the hop count, not shaped like an IPv4/IPv6 address (hex digits, `.` and `:`, 2
  to 45 characters), or over 1000 characters yields no key. Such requests are never
  throttled by this mechanism; they are limited only by the global backstop. A
  shared "unknown" bucket would let one anonymous flood lock out every other
  anonymous caller, so there is none.
- **Table entries cannot be made from arbitrary text** (the address-shape check),
  and the table is bounded: 4096 sources, two generations. When the current
  generation is full, new sources are not tracked (they fall back to the global
  backstop) and existing buckets are never cleared or evicted early, so filling
  the table cannot reset anyone's budget.
- **Rotating the header** (a different address on each request) escapes the
  per-source budget and falls back to the global backstop, exactly the position
  before this limiter existed. It is no new way to hurt others: charging a
  forged address only affects that address's own bucket. The one lever is naming
  somebody else's address on a deployment with no proxy overwriting the header, which
  can make that address's own *failures* answer 429 and keep its uncached GitHub
  bearers from being validated for up to a minute; its valid cached credentials
  still work. Run behind the shipped Caddy configuration, where the header is the
  address Caddy saw.

## Rate limiting in Caddy

Caddy's `rate_limit` is not part of the stock `caddy:2` image the compose files use:
it is the third-party `mholt/caddy-ratelimit` module and needs a custom build with
`xcaddy`. The deployment does not build Caddy, so the limit is kept in the
application. An operator who builds a Caddy with that module can add a coarse
per-address request limit in front of the API; it complements this throttle and
does not replace it, which knows which requests failed authentication.
