//! CloudAgents.ModelProxy: the pure request policy of the model proxy (docs/org-model-credentials.md
//! sections 2.11.5 and 2.11.6).
//!
//! The proxy sits between a run's harness and the model provider and injects an organisation's key, so
//! the agent holds only a per-run token. What a request may be is decided here, without a database,
//! a socket or a clock, and every rule refuses rather than repairs: a request that is close to allowed
//! is refused with a reason, never silently rewritten (the rule `deploy/docker-proxy/policy.py` follows).
//!
//!  - the route table (`checkRoute`): method, path and query, per provider, everything not listed refused;
//!  - the request-target hygiene that comes first (`checkTarget`): no encoding, traversal, repeated
//!    slash, backslash, semicolon or control character, at most 512 bytes, origin-form only;
//!  - the header policy (`checkHeaders`): the one credential header per provider, exactly once, no other
//!    credential, no forwarding, billing-routing or upgrade header, no ambiguous framing;
//!  - the token read from the credential header (`tokenFromHeader`);
//!  - the refusal table (`refusal`) and the error body each provider's client expects (`errorBody`),
//!    with the retry signals that make a well-behaved harness stop.
//!
//! The list of passing headers and Google paths is a starting point to be confirmed against captured
//! traffic when the proxy service lands (section 2.11.6); extending it is a change to the tables here.
//! `CloudAgents.ModelAuth` (the model proxy's authorisation service, PR 5) is the caller: it applies these
//! tables to each request Caddy's `forward_auth` hands it. Nothing sends a run to the proxy yet (PR 6).
@runtime_checked
package CloudAgents.ModelProxy

import Std.Core
import CloudAgents.RunModelTokens
import CloudAgents.Streaming
import CloudAgents.Text

/// The longest request target accepted, in bytes (the Docker proxy's bound).
pub func maxTargetBytes(): Int {
  return 512
}

/// The longest accepted query value.
pub func maxQueryValueBytes(): Int {
  return 200
}

// ─── Request target hygiene ──────────────────────────────────────────────────
func isControl(c: in Int): Bool {
  return c < 32 or c == 127
}

/// Check the request target before anything reads it. `Ok(())` or `Err(code)`: `too_long`, `not_origin_form`
/// (an absolute-form target such as `http://host/...`, or one that does not start with a single `/`),
/// or `bad_character` (a `%`, `\`, `;`, `#`, space, control or non-ASCII character, `..` or `//`).
pub func checkTarget(target: in String): Result[Unit, String] {
  val n = target.length.toInt()
  if n > maxTargetBytes() {
    return Err(error = "too_long")
  }
  if n == 0 or target.codeUnitAt(0) != 47 {
    return Err(error = "not_origin_form")
  }
  if n > 1 and target.codeUnitAt(1) == 47 {
    return Err(error = "not_origin_form")
  }
  var i = 0
  while i < n {
    val c = target.codeUnitAt(i)
    if isControl(c) or c > 126 or c == 37 or c == 92 or c == 59 or c == 35 or c == 32 {
      return Err(error = "bad_character")
    }
    i = i + 1
  }
  if target.contains("..") or target.contains("//") {
    return Err(error = "bad_character")
  }
  return Ok(value = ())
}

// ─── Route policy ────────────────────────────────────────────────────────────
/// A request target split at its first `?`.
record TargetParts {
  path: String
  query: String
}

func splitTarget(target: in String): TargetParts {
  val q = target.indexOf("?")
  if q < 0 {
    return TargetParts(path = target, query = "")
  }
  return TargetParts(path = target.substring(0, q), query = target.substring(q + 1, target.length.toInt() - q - 1))
}

/// ASCII-lowercase (`lower(String)` does not resolve at runtime in this toolchain,
/// docs/lyric/gotchas.md): a letter A to Z is looked up in the alphabet, anything else is kept.
func lower(text: in String): String {
  val alphabet = "abcdefghijklmnopqrstuvwxyz"
  var folded = ""
  var i = 0
  while i < text.length.toInt() {
    val c = text.codeUnitAt(i)
    folded = folded + (if c >= 65 and c <= 90 { alphabet.substring(c - 65, 1) } else { text.substring(i, 1) })
    i = i + 1
  }
  return folded
}

func isMethodKnown(method: in String): Bool {
  return method == "GET" or method == "POST"
}

func isNameChar(c: in Int): Bool {
  return (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 46 or c == 95 or c == 45
}

func isNameText(s: in String): Bool {
  val n = s.length.toInt()
  if n == 0 {
    return false
  }
  var i = 0
  while i < n {
    if not isNameChar(s.codeUnitAt(i)) {
      return false
    }
    i = i + 1
  }
  return true
}

func inList(items: in slice[String], item: in String): Bool {
  for x in items {
    if x == item {
      return true
    }
  }
  return false
}

func credentialQueryKeys(): slice[String] {
  return ["key", "api_key", "access_token"]
}

func queryKeysFor(provider: in String): slice[String] {
  if provider == CloudAgents.RunModelTokens.providerAnthropic {
    return ["beta", "limit", "before_id", "after_id"]
  }
  return ["alt"]
}

/// Check a query string (without the `?`): each key on the provider's list, each value 0 to 200 name
/// characters, no key twice. "" is no query and passes.
func checkQuery(provider: in String, query: in String): Result[Unit, String] {
  if query.length.toInt() == 0 {
    return Ok(value = ())
  }
  val allowed = queryKeysFor(provider)
  var seen: slice[String] = []
  for part in query.split("&") {
    val eq = part.indexOf("=")
    var key = part
    var value = ""
    if eq >= 0 {
      key = part.substring(0, eq)
      value = part.substring(eq + 1, part.length.toInt() - eq - 1)
    }
    val lowered = lower(key)
    if inList(credentialQueryKeys(), lowered) {
      return Err(error = "credential_in_query")
    }
    if not inList(allowed, key) or inList(seen, key) {
      return Err(error = "query_not_allowed")
    }
    if value.length.toInt() > maxQueryValueBytes() or (value.length.toInt() > 0 and not isNameText(value)) {
      return Err(error = "query_not_allowed")
    }
    seen = seen.append(key)
  }
  return Ok(value = ())
}

func googleActions(): slice[String] {
  return ["generateContent", "streamGenerateContent", "countTokens", "embedContent"]
}

/// Which route a path is, per provider: `messages`, `count_tokens`, `models` (Anthropic and Google),
/// `generate` (a Google model action), or "" for a path that is not on the list.
func routeOf(provider: in String, path: in String): String {
  if provider == CloudAgents.RunModelTokens.providerAnthropic {
    if path == "/v1/messages" {
      return "messages"
    }
    if path == "/v1/messages/count_tokens" {
      return "count_tokens"
    }
    if path == "/v1/models" {
      return "models"
    }
    return ""
  }
  if path == "/v1beta/models" {
    return "models"
  }
  val prefix = "/v1beta/models/"
  if path.startsWith(prefix) {
    val rest = path.substring(prefix.length.toInt(), path.length.toInt() - prefix.length.toInt())
    val colon = rest.indexOf(":")
    if colon < 0 {
      return ""
    }
    val model = rest.substring(0, colon)
    val action = rest.substring(colon + 1, rest.length.toInt() - colon - 1)
    if isNameText(model) and inList(googleActions(), action) {
      return "generate"
    }
    return ""
  }
  return ""
}

/// Whether `method` may call `route`: POST on the model calls, GET on the model listing.
func methodFits(route: in String, method: in String): Bool {
  if route == "models" {
    return method == "GET"
  }
  return method == "POST"
}

/// Check the method and request target against the provider's allowlist. `Ok(())` or `Err(code)`:
/// `unknown_provider`, `method_not_allowed` (any method other than the listed one for a listed path,
/// and every other method: OPTIONS, TRACE, PUT, DELETE, PATCH, HEAD answer this), `bad_target`,
/// `path_not_allowed`, `query_not_allowed`, `credential_in_query`.
pub func checkRoute(provider: in String, method: in String, target: in String): Result[Unit, String] {
  if not CloudAgents.RunModelTokens.isProvider(provider) {
    return Err(error = "unknown_provider")
  }
  if not isMethodKnown(method) {
    return Err(error = "method_not_allowed")
  }
  match checkTarget(target) {
    case Ok(_) -> ()
    case Err(_) -> return Err(error = "bad_target")
  }
  val parts = splitTarget(target)
  val route = routeOf(provider, parts.path)
  if route.length.toInt() == 0 {
    return Err(error = "path_not_allowed")
  }
  if not methodFits(route, method) {
    return Err(error = "method_not_allowed")
  }
  return checkQuery(provider, parts.query)
}

// ─── Header policy ───────────────────────────────────────────────────────────
/// The header the provider's CLI puts the token in: `authorization` (a Bearer token) for Anthropic,
/// `x-goog-api-key` for Google.
pub func credentialHeader(provider: in String): String {
  if provider == CloudAgents.RunModelTokens.providerAnthropic {
    return "authorization"
  }
  return "x-goog-api-key"
}

/// Headers that carry a credential in some provider's scheme. Any of them other than the provider's
/// own one is refused.
func credentialHeaders(): slice[String] {
  return ["authorization", "x-api-key", "x-goog-api-key", "api-key", "proxy-authorization", "cookie"]
}

/// Headers refused by name whatever the provider: billing redirection, forwarding, method override and
/// upgrade or expectation headers (`te`, `expect`, `upgrade`).
func forbiddenHeaders(): slice[String] {
  return ["x-goog-user-project", "forwarded", "x-real-ip", "x-http-method-override", "te", "expect", "upgrade"]
}

/// Check the names of the request's headers (as received, one entry per header line, so a repeated
/// header appears repeatedly; compared case-insensitively). `Ok(())` or `Err(code)`:
/// `missing_credential`, `duplicate_credential` (the provider's own credential header twice),
/// `foreign_credential` (any other credential header), `forbidden_header`, `ambiguous_framing`
/// (both `content-length` and `transfer-encoding`).
pub func checkHeaders(provider: in String, headerNames: in slice[String]): Result[Unit, String] {
  if not CloudAgents.RunModelTokens.isProvider(provider) {
    return Err(error = "unknown_provider")
  }
  val own = credentialHeader(provider)
  var ownCount = 0
  var hasLength = false
  var hasEncoding = false
  for raw in headerNames {
    val h = lower(raw)
    if h == own {
      ownCount = ownCount + 1
    } else if inList(credentialHeaders(), h) {
      return Err(error = "foreign_credential")
    } else if inList(forbiddenHeaders(), h) or h.startsWith("x-forwarded-") or h.startsWith("x-amz-") {
      return Err(error = "forbidden_header")
    } else if h == "content-length" {
      hasLength = true
    } else if h == "transfer-encoding" {
      hasEncoding = true
    }
  }
  if ownCount == 0 {
    return Err(error = "missing_credential")
  }
  if ownCount > 1 {
    return Err(error = "duplicate_credential")
  }
  if hasLength and hasEncoding {
    return Err(error = "ambiguous_framing")
  }
  return Ok(value = ())
}

/// The token in the provider's credential header value: `Bearer <token>` (scheme case-insensitive)
/// for Anthropic, the bare value for Google. `Err("bad_credential")` for anything that does not have the
/// token shape, so a malformed value is refused before the database is asked.
pub func tokenFromHeader(provider: in String, value: in String): Result[String, String] {
  var candidate = value.trim()
  if provider == CloudAgents.RunModelTokens.providerAnthropic {
    if candidate.length.toInt() < 7 or lower(candidate.substring(0, 7)) != "bearer " {
      return Err(error = "bad_credential")
    }
    candidate = candidate.substring(7, candidate.length.toInt() - 7).trim()
  }
  if not CloudAgents.RunModelTokens.looksLikeToken(candidate) {
    return Err(error = "bad_credential")
  }
  return Ok(value = candidate)
}

// ─── Refusals ────────────────────────────────────────────────────────────────
/// How a refusal is answered: the HTTP status, a fixed message (never an echo of a header, token or
/// key), whether the harness should retry, and the `retry-after` seconds (0 for none).
pub record Refusal {
  pub status: Int
  pub message: String
  pub shouldRetry: Bool
  pub retryAfterSeconds: Int
}

func refusalOf(status: in Int, message: in String, shouldRetry: in Bool, retryAfter: in Int): Refusal {
  return Refusal(status = status, message = message, shouldRetry = shouldRetry, retryAfterSeconds = retryAfter)
}

/// The refusal for each code the policy and the lifecycle produce. An unknown code is a 403 that does not
/// retry (fail closed).
pub func refusal(code: in String): Refusal {
  if code == "method_not_allowed" {
    return refusalOf(405, "this method is not allowed through the model proxy", false, 0)
  }
  if code == "unauthenticated" or code == "bad_credential" or code == "missing_credential" {
    return refusalOf(401, "the model proxy token is missing, unknown, revoked or expired", false, 0)
  }
  if code == "revoked" or code == "expired" or code == "not_running" or code == "wrong_run" {
    return refusalOf(403, "the run this model proxy token belongs to is over", false, 3600)
  }
  if code == "frozen" {
    return refusalOf(403, "model access is frozen for this organisation or user", false, 3600)
  }
  if code == "throttled" {
    return refusalOf(429, "this run has used its share of the organisation's model access", false, 3600)
  }
  if code == "source_throttled" {
    return refusalOf(429, "too many requests with an unknown model proxy token from this source", true, 60)
  }
  if code == "minter_inactive" {
    return refusalOf(403, "the person who minted the hand-off token for this run is no longer an owner or admin", false, 3600)
  }
  if code == "unavailable" {
    return refusalOf(503, "the model proxy could not check this request, try again shortly", true, 5)
  }
  if code == "no_model_credential" {
    return refusalOf(503, "no model key is stored for this organisation", true, 30)
  }
  if code == "model_credential_unreadable" {
    return refusalOf(503, "the organisation's model key could not be read", true, 30)
  }
  if code == "path_not_allowed" {
    return refusalOf(403, "this path is not available through the model proxy", false, 0)
  }
  if code == "query_not_allowed" or code == "credential_in_query" {
    return refusalOf(403, "this query is not available through the model proxy", false, 0)
  }
  return refusalOf(403, "this request is not allowed through the model proxy", false, 0)
}

// ─── The authorisation service's own rules ───────────────────────────────────
/// The response header `model-auth` returns the organisation's key in; Caddy renames it onto the upstream request
/// (`copy_headers X-Model-Upstream-Key>x-api-key`) and nothing else ever carries it.
pub func upstreamKeyHeader(): String {
  return "X-Model-Upstream-Key"
}

/// The shortest front secret `model-auth` accepts (docs/org-model-credentials.md 2.11.2).
pub func frontSecretMinLength(): Int {
  return 32
}

/// Whether the secret Caddy presented is the configured one: the configured secret must be at least
/// `frontSecretMinLength` characters (an unset or short one authorises nothing), and the comparison is constant time.
pub func frontSecretOk(configured: in String, presented: in String): Bool {
  if configured.length.toInt() < frontSecretMinLength() {
    return false
  }
  return CloudAgents.Text.constantTimeEquals(presented, configured)
}

/// The header names `model-auth` looks for on the request Caddy forwards (the web server hands over a header by
/// name, not the list of names): the credential headers and the headers `forbiddenHeaders` and the policy refuse.
/// `x-forwarded-*` is not probed because Caddy sets those itself on the subrequest; Caddy replaces the agent's
/// own, so the agent's value never reaches `model-auth` or the upstream.
pub func probeHeaderNames(): slice[String] {
  return [
    "authorization", "x-api-key", "x-goog-api-key", "api-key", "proxy-authorization", "cookie", "x-goog-user-project",
    "forwarded", "x-real-ip", "x-http-method-override", "te", "expect", "upgrade", "x-amz-security-token",
    "x-amz-date", "x-amz-content-sha256", "x-amz-target"
  ]
}

/// Whether the key names in a token's stored scope (the JSON array text of `scopeJson`) include `name`.
pub func scopeAllows(scopeText: in String, name: in String): Bool {
  return name.length.toInt() > 0 and scopeText.contains("\"" + name + "\"")
}

/// Whether a refusal code is a failed guess at a credential, the kind charged to the request's source
/// (an unknown token, or a value that is not shaped like one). A genuine token whose run is over, a missing
/// header or a refused route is not.
pub func isGuessCode(code: in String): Bool {
  return code == "unauthenticated" or code == "bad_credential"
}

func googleStatusWord(status: in Int): String {
  if status == 401 {
    return "UNAUTHENTICATED"
  }
  if status == 405 {
    return "INVALID_ARGUMENT"
  }
  if status == 429 {
    return "RESOURCE_EXHAUSTED"
  }
  if status == 503 {
    return "UNAVAILABLE"
  }
  return "PERMISSION_DENIED"
}

func anthropicTypeWord(status: in Int): String {
  if status == 401 {
    return "authentication_error"
  }
  if status == 405 {
    return "invalid_request_error"
  }
  if status == 429 {
    return "rate_limit_error"
  }
  if status == 503 {
    return "overloaded_error"
  }
  return "permission_error"
}

/// The JSON error body in the provider's own shape for `code`, so the harness's client parses it:
/// `{"type":"error","error":{"type":...,"message":...}}` for Anthropic, `{"error":{"code":...,"message":...,
/// "status":...}}` for Google. The message is the fixed one of `refusal`; nothing from the request is echoed.
pub func errorBody(provider: in String, code: in String): String {
  val r = refusal(code)
  val msg = "\"" + CloudAgents.Streaming.jsonEscape(r.message) + "\""
  if provider == CloudAgents.RunModelTokens.providerAnthropic {
    return "{\"type\":\"error\",\"error\":{\"type\":\"" + anthropicTypeWord(r.status) + "\",\"message\":" + msg + "}}"
  }
  return "{\"error\":{\"code\":" + toString(r.status) + ",\"message\":" + msg + ",\"status\":\"" + googleStatusWord(r.status) + "\"}}"
}
