//! CloudAgents.WebSession — the pure core of browser sessions
//! (docs/browser-sessions.md): the shape of a session id and what is stored of it,
//! the lifetime arithmetic, the cookie (building and parsing), and the CSRF / Origin
//! decision for cookie-authenticated requests.
//!
//! Nothing here touches the database, the environment or the request thread, so the
//! whole package is unit-testable. `CloudAgents.PgStore.WebSessions` stores sessions,
//! `CloudAgents.WebSessionHandlers` serves them, and `CloudAgents.admitRequest` uses the
//! decisions here.
@runtime_checked
package CloudAgents.WebSession

import Std.Core
import CloudAgents.Crypto

@externInstance
@externTarget("System.String.ToLowerInvariant")
func lowerInvariant(s: in String): String = ()

@externInstance
@externTarget("System.String.ToUpperInvariant")
func upperInvariant(s: in String): String = ()

/// `s` cut at every `sep` (one character), pieces trimmed, empty pieces kept out.
func splitOn(s: in String, sep: in String): slice[String] {
  var result: slice[String] = []
  var start = 0
  var i = 0
  val n = s.length.toInt()
  while i < n {
    if s.substring(i, 1) == sep {
      val piece = s.substring(start, i - start).trim()
      if piece.length.toInt() > 0 {
        result = result.append(piece)
      }
      start = i + 1
    }
    i = i + 1
  }
  val last = s.substring(start, n - start).trim()
  if last.length.toInt() > 0 {
    result = result.append(last)
  }
  return result
}

/// The first value of a possibly comma-separated header (`X-Forwarded-Proto: https, http`).
func firstValue(s: in String): String {
  val parts = splitOn(s, ",")
  if parts.length.toInt() == 0 {
    return ""
  }
  return parts[0]
}

pub val idPrefix = "cas_"

pub val publicIdPrefix = "wsp_"

/// The request header that carries the per-session CSRF token.
pub val csrfHeaderName = "X-CloudAgents-CSRF"

pub val cookieNameSecure = "__Host-cloud_agents_session"

pub val cookieNamePlain = "cloud_agents_session"

// ─── Identifiers ─────────────────────────────────────────────────────────────
func hexOf(uuid: in String): String {
  return lowerInvariant(uuid.replace("-", ""))
}

/// The session id built from three random UUIDs (366 random bits): `cas_` and 96 hex
/// digits. The caller supplies the UUIDs (the randomness), so this stays pure.
pub func idFromUuids(a: in String, b: in String, c: in String): String {
  return idPrefix + hexOf(a) + hexOf(b) + hexOf(c)
}

func isHexChar(c: in Int): Bool {
  return (c >= 48 and c <= 57) or (c >= 97 and c <= 102)
}

/// Whether `id` has exactly the shape `idFromUuids` produces. A cookie that is not
/// well formed is refused without a database lookup.
pub func isWellFormedId(id: in String): Bool {
  if not id.startsWith(idPrefix) {
    return false
  }
  val body = id.length.toInt() - idPrefix.length.toInt()
  if body != 96 {
    return false
  }
  var i = idPrefix.length.toInt()
  while i < id.length.toInt() {
    if not isHexChar(id.codeUnitAt(i)) {
      return false
    }
    i = i + 1
  }
  return true
}

/// What is stored of a session id: its SHA-256, domain-separated from every other
/// hash this service computes.
pub func hashId(id: in String): String {
  return CloudAgents.Crypto.sha256Base64("browser-session:" + id)
}

/// The session's CSRF token: a SHA-256 of the session id under its own domain, so it
/// is derived (nothing about it is stored) and the page can learn it again from
/// `GET /api/auth/session` with the cookie, while knowing it reveals nothing of the
/// id. Only a holder of the cookie can compute it, and a cross-site page can neither
/// read it (no CORS) nor send it (a custom header needs a preflight the server
/// never grants).
pub func csrfTokenOf(id: in String): String {
  return CloudAgents.Crypto.sha256Base64("browser-session-csrf:" + id)
}

/// The public handle of a session (for listing and revoking; not a credential).
pub func publicIdFromUuid(u: in String): String {
  return publicIdPrefix + hexOf(u).substring(0, 24)
}

// ─── Lifetimes ───────────────────────────────────────────────────────────────
pub val defaultTtlHours: Int = 12

pub val defaultIdleHours: Int = 2

/// A GitHub token is re-confirmed with GitHub at most this often (ms): the cadence of
/// the bearer validation cache.
pub val revalidateMs: Long = 600000.toLong()

/// `last_used_at` is moved forward at most this often (ms).
pub val touchMs: Long = 60000.toLong()

/// How long an expired or revoked row is kept before the sweep deletes it (days).
pub val keepEndedDays: Int = 7

/// A whole number of hours from a setting: only plain digits, within `[lo, hi]`;
/// anything else (empty, garbage, out of range, padded) is `fallback`.
pub func hoursSetting(raw: in String, fallback: in Int, lo: in Int, hi: in Int): Int {
  if raw.length.toInt() == 0 or raw.length.toInt() > 4 {
    return fallback
  }
  var n = 0
  var i = 0
  while i < raw.length.toInt() {
    val c = raw.codeUnitAt(i)
    if c < 48 or c > 57 {
      return fallback
    }
    n = n * 10 + (c - 48)
    i = i + 1
  }
  if n < lo or n > hi {
    return fallback
  }
  return n
}

pub record Lifetimes {
  pub absoluteMs: Long
  pub idleMs: Long
}

/// The lifetimes the settings call for. The idle time is never longer than the
/// absolute one.
pub func lifetimesFrom(ttlRaw: in String, idleRaw: in String): Lifetimes {
  val ttl = hoursSetting(ttlRaw, defaultTtlHours, 1, 168)
  var idle = hoursSetting(idleRaw, defaultIdleHours, 1, 24)
  if idle > ttl {
    idle = ttl
  }
  return Lifetimes(absoluteMs = ttl.toLong() * 3600000.toLong(), idleMs = idle.toLong() * 3600000.toLong())
}

pub enum SessionVerdict {
  case VerdictValid
  // Valid, but GitHub has not confirmed the token for `revalidateMs`.
  case VerdictRevalidate
  case VerdictRevoked
  case VerdictExpired
  case VerdictIdle
}

/// What a stored session is worth at `nowMs`. Revoked first, then the absolute
/// lifetime, then the idle clock; only a live session can need revalidation.
pub func judge(
  nowMs: in Long,
  expiresAtMs: in Long,
  lastUsedMs: in Long,
  validatedAtMs: in Long,
  revoked: in Bool,
  idleMs: in Long
): SessionVerdict {
  if revoked {
    return VerdictRevoked
  }
  if nowMs >= expiresAtMs {
    return VerdictExpired
  }
  if nowMs - lastUsedMs >= idleMs {
    return VerdictIdle
  }
  if nowMs - validatedAtMs >= revalidateMs {
    return VerdictRevalidate
  }
  return VerdictValid
}

pub func verdictName(v: in SessionVerdict): String {
  return match v {
    case VerdictValid -> "valid"
    case VerdictRevalidate -> "revalidate"
    case VerdictRevoked -> "revoked"
    case VerdictExpired -> "expired"
    case VerdictIdle -> "idle"
  }
}

/// Whether the idle clock should be moved forward now.
pub func shouldTouch(nowMs: in Long, lastUsedMs: in Long): Bool {
  return nowMs - lastUsedMs >= touchMs
}

/// Seconds of absolute lifetime left, never negative and capped to a week.
pub func remainingSeconds(nowMs: in Long, expiresAtMs: in Long): Int {
  val ms = expiresAtMs - nowMs
  if ms <= 0.toLong() {
    return 0
  }
  val s = ms / 1000.toLong()
  if s > 604800.toLong() {
    return 604800
  }
  return s.toInt()
}

// ─── The cookie ──────────────────────────────────────────────────────────────
/// Whether cookies for this request are Secure. `setting` is
/// CLOUD_AGENTS_COOKIE_SECURE: `1` always, `0` never, anything else (the default,
/// "auto") when the proxy says the request came over HTTPS (`X-Forwarded-Proto`).
pub func secureDecision(setting: in String, forwardedProto: in String): Bool {
  if setting == "1" {
    return true
  }
  if setting == "0" {
    return false
  }
  val first = lowerInvariant(firstValue(forwardedProto))
  return first == "https"
}

/// The only cookie name a request is read under: the `__Host-` form when cookies are
/// Secure, else the plain one. A cookie planted under the other name is ignored.
pub func cookieName(secure: in Bool): String {
  return if secure { cookieNameSecure } else { cookieNamePlain }
}

/// The `Set-Cookie` value for a new session.
pub func setCookieValue(id: in String, maxAgeSeconds: in Int, secure: in Bool): String {
  val base = cookieName(secure) + "=" + id + "; Path=/; Max-Age=" + toString(maxAgeSeconds) + "; HttpOnly; SameSite=Strict"
  return if secure { base + "; Secure" } else { base }
}

/// The `Set-Cookie` value that removes the cookie.
pub func clearCookieValue(secure: in Bool): String {
  val base = cookieName(secure) + "=; Path=/; Max-Age=0; HttpOnly; SameSite=Strict"
  return if secure { base + "; Secure" } else { base }
}

/// The value of cookie `name` in a `Cookie` header, or "" when it is absent or
/// appears more than once (two cookies of one name is how a planted one would
/// shadow the real one; nothing is guessed).
pub func cookieValueFrom(header: in String, name: in String): String {
  if header.length.toInt() == 0 {
    return ""
  }
  var found = ""
  var count = 0
  for p in splitOn(header, ";") {
    val eq = p.indexOf("=")
    if eq > 0 {
      if p.substring(0, eq) == name {
        found = p.substring(eq + 1, p.length.toInt() - eq - 1)
        count = count + 1
      }
    }
  }
  if count != 1 {
    return ""
  }
  return found
}

// ─── CSRF and Origin ─────────────────────────────────────────────────────────
pub func isSafeMethod(method: in String): Bool {
  val m = upperInvariant(method)
  return m == "GET" or m == "HEAD" or m == "OPTIONS"
}

/// `scheme://host[:port]` of an absolute http(s) URL, lower-cased, or "" for anything
/// else (including the literal `null` a sandboxed page sends).
pub func originOf(url: in String): String {
  val u = lowerInvariant(url.trim())
  var rest = ""
  var scheme = ""
  if u.startsWith("https://") {
    scheme = "https"
    rest = u.substring(8, u.length.toInt() - 8)
  } else if u.startsWith("http://") {
    scheme = "http"
    rest = u.substring(7, u.length.toInt() - 7)
  } else {
    return ""
  }
  var stop = rest.length.toInt()
  for sep in ["/", "?", "#"] {
    val at = rest.indexOf(sep)
    if at >= 0 and at < stop {
      stop = at
    }
  }
  val authority = rest.substring(0, stop)
  if authority.length.toInt() == 0 or authority.contains("@") {
    return ""
  }
  return scheme + "://" + authority
}

/// This deployment's own origin for a request: `https` when the proxy says so, else
/// `http`, over the Host header.
pub func expectedOrigin(host: in String, forwardedProto: in String): String {
  if host.trim().length.toInt() == 0 {
    return ""
  }
  val first = lowerInvariant(firstValue(forwardedProto))
  val scheme = if first == "https" { "https" } else { "http" }
  return scheme + "://" + lowerInvariant(host.trim())
}

pub record CsrfDecision {
  pub ok: Bool
  pub reason: String
}

func okDecision(): CsrfDecision {
  return CsrfDecision(ok = true, reason = "")
}

func refused(reason: in String): CsrfDecision {
  return CsrfDecision(ok = false, reason = reason)
}

func originAllowed(origin: in String, expected: in String, allowedCsv: in String): Bool {
  if origin.length.toInt() == 0 {
    return false
  }
  if expected.length.toInt() > 0 and origin == expected {
    return true
  }
  for item in splitOn(allowedCsv, ",") {
    val o = originOf(item)
    if o.length.toInt() > 0 and o == origin {
      return true
    }
  }
  return false
}

/// The origin half of the cross-site rule, for a request that is treated as unsafe
/// whether or not its method is: `Sec-Fetch-Site` must say same-origin (or none: a
/// user-initiated navigation), and `Origin` (or, when it is absent, the `Referer`) must
/// be this deployment's origin or one of `allowedCsv`. A client that volunteers none of
/// them (a script, curl) passes: this rule refuses what a browser says is cross-site,
/// it does not demand that a browser say anything.
pub func originDecision(
  secFetchSite: in String, origin: in String, referer: in String, host: in String, forwardedProto: in String, allowedCsv: in String
): CsrfDecision {
  val site = lowerInvariant(secFetchSite.trim())
  if site.length.toInt() > 0 and site != "same-origin" and site != "none" {
    return refused("the request is not same-origin (Sec-Fetch-Site: " + site + ")")
  }
  val expected = expectedOrigin(host, forwardedProto)
  if origin.trim().length.toInt() > 0 {
    if not originAllowed(originOf(origin), expected, allowedCsv) {
      return refused("the Origin header is not this site")
    }
    return okDecision()
  }
  if referer.trim().length.toInt() > 0 {
    if not originAllowed(originOf(referer), expected, allowedCsv) {
      return refused("the Referer header is not this site")
    }
  }
  return okDecision()
}

/// Is `contentType` JSON (`application/json`, with or without parameters)? A cross-site
/// HTML form can send only `text/plain`, `application/x-www-form-urlencoded` or
/// `multipart/form-data`, so requiring this on a body-carrying route removes the form
/// as a way to reach it.
pub func isJsonContentType(contentType: in String): Bool {
  val ct = lowerInvariant(contentType.trim())
  if ct == "application/json" {
    return true
  }
  return ct.startsWith("application/json;")
}

/// May an `/api/auth/*` POST that sets or clears the session cookie proceed? There is
/// no session (and so no CSRF token) yet, so the rule is the origin rule alone, and,
/// where the route reads a JSON body (`requireJson`), the JSON content type.
pub func authPostDecision(
  requireJson: in Bool,
  contentType: in String,
  secFetchSite: in String,
  origin: in String,
  referer: in String,
  host: in String,
  forwardedProto: in String,
  allowedCsv: in String
): CsrfDecision {
  val d = originDecision(secFetchSite, origin, referer, host, forwardedProto, allowedCsv)
  if not d.ok {
    return d
  }
  if requireJson and not isJsonContentType(contentType) {
    return refused("the body must be sent as application/json")
  }
  return okDecision()
}

/// May a request authenticated by the session cookie proceed? Safe methods always.
/// An unsafe method needs the per-session CSRF token (`tokenOk`: the header matched
/// the one derived from the session id) and the origin rule (`originDecision`).
pub func csrfDecision(
  method: in String,
  tokenOk: in Bool,
  secFetchSite: in String,
  origin: in String,
  referer: in String,
  host: in String,
  forwardedProto: in String,
  allowedCsv: in String
): CsrfDecision {
  if isSafeMethod(method) {
    return okDecision()
  }
  if not tokenOk {
    return refused("a missing or wrong " + csrfHeaderName + " header")
  }
  return originDecision(secFetchSite, origin, referer, host, forwardedProto, allowedCsv)
}

// ─── Open streams ────────────────────────────────────────────────────────────
/// What an open stream's periodic check does, from how its request authenticated.
pub enum StreamCheck {
  // Authenticated some other way (operator token, a bearer): nothing to re-check here.
  case StreamNotSession
  // Opened under a browser session: re-check it.
  case StreamRecheck
  // Opened under a browser session but the session cannot be identified now: end the stream.
  case StreamCannotTell
}

/// `isWebSession`: the request was admitted by a browser session. `sessionHash`: the
/// hash the thread recorded for it ("" when none is visible). A web-session stream
/// whose hash is missing fails CLOSED.
pub func streamCheckFor(isWebSession: in Bool, sessionHash: in String): StreamCheck {
  if not isWebSession {
    return StreamNotSession
  }
  if sessionHash.length.toInt() == 0 {
    return StreamCannotTell
  }
  return StreamRecheck
}
