package CloudAgents.Auth

import Std.Core
import CloudAgents.Crypto
import CloudAgents.Scope
import CloudAgents.Text
import extern System.String as DotNetString

/// Phase 3 groundwork: GitHub-OAuth-based authentication helpers.
///
/// The full middleware (docs/phase3-multi-tenancy.md) validates the bearer
/// token by calling `https://api.github.com/user` and caches the result for
/// the token lifetime. That network call belongs in the HTTP boundary layer;
/// the pure pieces — extracting the token, parsing the identity, and access
/// control — live here so they can be unit-tested without a network.
/// Authenticated GitHub identity, the stable per-tenant key.
@generate(Json)
pub record GitHubUser {

  pub id: Long
  pub login: String
}

/// Reasons authentication can fail. Shared by the static-token flow
/// (authorize/authorizeSecret) and the future GitHub-OAuth flow, so the
/// messages avoid naming a specific scheme except where one genuinely applies
/// (NotWhitelisted is OAuth-only).
pub enum AuthError {
  case MissingToken
  case InvalidToken
  case AuthNotConfigured
  case NotWhitelisted
  // A source over its failed-attempt budget (CloudAgents.Throttle): answered 429.
  case Throttled
  // A browser session that was genuine but has ended (revoked, expired, idle): not a guess.
  case SessionEnded
}

pub func authErrorMessage(e: in AuthError): String {
  return match e {
    case MissingToken -> "missing Authorization bearer token"
    case InvalidToken -> "invalid or expired token"
    case AuthNotConfigured -> "authentication is not configured; access is disabled"
    case NotWhitelisted -> "user is not on the access whitelist"
    case Throttled -> "too many failed authentication attempts from this address; retry later"
    case SessionEnded -> "your session has ended; sign in again"
  }
}

/// Message for the GitHub-token validation failure (used by the OAuth path).
pub func githubTokenInvalidMessage(): String {
  return "invalid or expired GitHub token"
}

/// Extract the raw token from an `Authorization: Bearer <token>` header value.
/// Returns `None` when the header is absent or not a well-formed bearer header.
pub func extractBearerToken(headerValue: in String): Option[String] {
  val prefix = "Bearer "
  if headerValue.length <= prefix.length {
    return None
  }
  val head = headerValue.substring(0, prefix.length)
  if head != prefix {
    return None
  }
  val token = headerValue.substring(prefix.length, headerValue.length - prefix.length)
  if token.length == 0 {
    return None
  }
  return Some(value = token)
}

extern type Type = "System.Type"

extern type StringArray = "System.String[]"

// Static Type.GetType(string), not an @externInstance-bound Object.GetType()
// on a boxed argument (#513) — the same instance-bound GetType() shape that
// crashed the process with an uncatchable AccessViolationException for a
// boxed Byte (docs/lyric/gotchas.md), migrated here as defense-in-depth even
// though String is a reference type and the specific boxing-mismatch
// mechanism described there is scoped to value-type arguments.
@externTarget("System.Type.GetType")
func stringType(name: in String): Type = ()

@externTarget("System.Array.CreateInstance")
func createStringArray(elementType: in Type, length: in Int): StringArray = ()

@externTarget("System.Array.Copy")
@externStatic
func copyStringArray(
  sourceArray: in StringArray,
  sourceIndex: in Int,
  destinationArray: in StringArray,
  destinationIndex: in Int,
  length: in Int,
): Unit = ()

@externInstance
@externTarget("System.Array.get_Length")
func getStringArrayLength(arr: in StringArray): Int = ()

@externInstance
@externTarget("System.Array.SetValue")
func setStringArrayValue(arr: in StringArray, value: in String, index: in Int): Unit = ()

@externInstance
@externTarget("System.Array.GetValue")
func getStringArrayValue(arr: in StringArray, index: in Int): String = ()

pub func appendString(arr: in StringArray, item: in String): StringArray {
  val oldLen = getStringArrayLength(arr)
  val strType = stringType("System.String")
  val newArr = createStringArray(strType, oldLen + 1)
  if oldLen > 0 {
    copyStringArray(arr, 0, newArr, 0, oldLen)
  }
  setStringArrayValue(newArr, item, oldLen)
  return newArr
}

pub func createEmptyStringArray(): StringArray {
  val strType = stringType("System.String")
  return createStringArray(strType, 0)
}

/// Split a comma-separated whitelist into trimmed, non-empty entries.
/// A whitelist is configured via an environment variable (e.g.
/// `CLOUD_AGENTS_WHITELIST=12345,67890`).
pub func parseWhitelist(csv: in String): StringArray {
  var entries = createEmptyStringArray()
  var current = ""
  var i = 0
  while i < csv.length {
    val c = csv.substring(i, 1)
    if c == "," {
      val trimmed = current.trim()
      if trimmed.length > 0 {
        entries = appendString(entries, trimmed)
      }
      current = ""
    } else {
      current = current + c
    }
    i = i + 1
  }
  val lastTrimmed = current.trim()
  if lastTrimmed.length > 0 {
    entries = appendString(entries, lastTrimmed)
  }
  return entries
}

/// Whether a GitHub user may sign in: a non-empty whitelist decides alone (open
/// sign-up does not widen it); an empty one admits everyone only with the explicit
/// `openSignup` opt-in (CLOUD_AGENTS_OPEN_SIGNUP=1) and no one otherwise.
pub func isAdmitted(githubUserId: in String, csv: in String, openSignup: in Bool): Bool {
  if whitelistSize(csv) == 0 {
    return openSignup
  }
  return isWhitelisted(githubUserId, csv)
}

/// How many entries a whitelist has.
pub func whitelistSize(csv: in String): Int {
  return getStringArrayLength(parseWhitelist(csv))
}

/// Whether a CLOUD_AGENTS_OPEN_SIGNUP value opts in to open sign-up. Only the exact
/// value "1" does; anything else (unset, "0", "true", " 1", a typo) leaves sign-up
/// closed, so the opt-in can't be switched on by accident.
pub func isOpenSignupValue(value: in String): Bool {
  return value == "1"
}

/// How GitHub sign-in is gated, as a word for the startup log: `whitelist` (a
/// non-empty list decides), `open` (empty list and the explicit opt-in: any
/// authenticated GitHub user) or `closed` (empty list, no opt-in: nobody but the
/// operator token).
pub func signupMode(csv: in String, openSignup: in Bool): String {
  if whitelistSize(csv) > 0 {
    return "whitelist"
  }
  if openSignup {
    return "open"
  }
  return "closed"
}

/// Decide whether a GitHub user id is on the whitelist. An EMPTY whitelist admits
/// no one: open sign-up is a separate, explicit decision (`isAdmitted`).
pub func isWhitelisted(githubUserId: in String, csv: in String): Bool {
  val entries = parseWhitelist(csv)
  val len = getStringArrayLength(entries)
  if len == 0 {
    return false
  }
  var i = 0
  while i < len {
    if getStringArrayValue(entries, i) == githubUserId {
      return true
    }
    i = i + 1
  }
  return false
}

/// Cache key for a validated token. Tokens are opaque secrets, so the cache
/// is keyed by the token itself; callers should treat this as sensitive.
pub func tokenCacheKey(token: in String): String {
  return "ghtoken:" + token
}

// ─── Validation cache ─────────────────────────────────────────────────────────
//
// Validating a token means a round-trip to api.github.com/user (~100-200ms),
// so results are cached for the token lifetime (docs/phase3 §1). These helpers
// own the pure expiry arithmetic; the cache store itself lives in the HTTP
// layer.
/// A cached, previously-validated identity.
pub record CachedToken {
  pub userId: String
  pub login: String
  pub expiresAtMillis: Long
}

/// Absolute expiry instant for a freshly validated token.
pub func cacheExpiry(nowMillis: in Long, ttlSeconds: in Long): Long {
  return nowMillis + ttlSeconds * 1000.toLong()
}

/// Whether a cache entry is still valid at `nowMillis`.
pub func isCacheValid(entry: in CachedToken, nowMillis: in Long): Bool {
  return nowMillis < entry.expiresAtMillis
}

// ─── Ownership ────────────────────────────────────────────────────────────────
/// Whether the authenticated user owns the resource. A mismatch is a 403
/// (docs/phase3 §4).
pub func ownsResource(authedUserId: in String, ownerUserId: in String): Bool {
  return authedUserId == ownerUserId
}

// ─── Per-request identity ─────────────────────────────────────────────────────
//
// The middleware authenticates each request and stamps the resolved user id
// into a named thread-data slot before dispatching the handler; everything
// downstream reads it back via currentUserId(). Thread data (not a plain
// package-level var) because Lyric.Web dispatches requests concurrently — a
// shared var would let one request's identity bleed into another's queries.
//
// The whole request pipeline (middleware + handler + repository calls) runs
// synchronously on one thread, so thread data is sound there. It does NOT
// flow onto the worker threads Docker's async runs execute on — which is why
// the container path takes an explicit userId parameter, captured on the
// request thread (see CloudAgents.Docker.streamSessionMessage), instead of
// reading this ambient value.
extern type DataSlot = "System.LocalDataStoreSlot"

@externTarget("System.Threading.Thread.GetNamedDataSlot")
func getNamedDataSlot(name: in String): DataSlot = ()

// Thread.SetData's parameter is object; passing String binds fine — the same
// assignability the other extern bindings here rely on.
@externTarget("System.Threading.Thread.SetData")
func threadSetData(slot: in DataSlot, data: in String): Unit = ()

// Returns null when nothing was stored on this thread; declared String and
// null-checked via DotNetString, the same pattern main.l uses for
// GetEnvironmentVariable.
@externTarget("System.Threading.Thread.GetData")
func threadGetData(slot: in DataSlot): String = ""

/// The single-operator identity: static-token auth and (opted-in)
/// unauthenticated-open deployments resolve to this.
pub func operatorUserId(): String {
  return "default"
}

/// Stamp the authenticated user id for the current request's thread. Called
/// by the middleware on every allowed request (so a pooled thread can never
/// leak the previous request's identity into this one).
pub func setCurrentUserId(userId: in String): Unit {
  threadSetData(getNamedDataSlot("cloud-agents-current-user"), userId)
  // A new identity starts in its personal organisation; the middleware then
  // selects a validated organisation with setCurrentTenantId.
  threadSetData(getNamedDataSlot("cloud-agents-current-tenant"), "")
  threadSetData(getNamedDataSlot("cloud-agents-import-token"), "")
  threadSetData(getNamedDataSlot("cloud-agents-handoff-token"), "")
  threadSetData(getNamedDataSlot("cloud-agents-request-mechanism"), "")
}

/// Stamp the import token that authenticated the current request
/// (docs/claude-session-import.md §5). Only the auth middleware calls this,
/// after resolving the token and stamping its user and tenant.
pub func setCurrentImportTokenId(tokenId: in String): Unit {
  threadSetData(getNamedDataSlot("cloud-agents-import-token"), tokenId)
}

/// The import token behind the current request, or "" when the request was
/// not authenticated by one.
pub func currentImportTokenId(): String {
  val t = threadGetData(getNamedDataSlot("cloud-agents-import-token"))
  if DotNetString.IsNullOrEmpty(t) {
    return ""
  }
  return t
}

/// Stamp the hand-off token (`rf_`, docs/handoff-token.md) that authenticated the current
/// request. Only the auth middleware calls this, after resolving the token and stamping its
/// synthetic user and tenant.
pub func setCurrentHandoffTokenId(tokenId: in String): Unit {
  threadSetData(getNamedDataSlot("cloud-agents-handoff-token"), tokenId)
}

/// The hand-off token behind the current request, or "" when the request was not
/// authenticated by one. Handlers read it to apply the rules that bind only that token
/// (the branch a session must use, no attachments).
pub func currentHandoffTokenId(): String {
  val t = threadGetData(getNamedDataSlot("cloud-agents-handoff-token"))
  if DotNetString.IsNullOrEmpty(t) {
    return ""
  }
  return t
}

/// Stamp the hash of the browser session that authenticated the current request
/// (docs/browser-sessions.md), "" when it was authenticated some other way. Only the
/// auth middleware calls this. A long-lived stream reads it to re-check the session
/// while it is open.
pub func setCurrentWebSessionHash(hash: in String): Unit {
  threadSetData(getNamedDataSlot("cloud-agents-web-session"), hash)
}

pub func currentWebSessionHash(): String {
  val t = threadGetData(getNamedDataSlot("cloud-agents-web-session"))
  if DotNetString.IsNullOrEmpty(t) {
    return ""
  }
  return t
}

/// Stamp the unverified client address text (the `X-Forwarded-For` header, as
/// sent) and `User-Agent` of the current request's thread, for the security audit
/// trail (docs/security-events.md). The auth middleware calls this first on every
/// request, so a pooled thread never carries the previous request's values. Both
/// are recorded as given after sanitising, never used for a decision.
pub func setRequestMeta(source: in String, userAgent: in String): Unit {
  threadSetData(getNamedDataSlot("cloud-agents-request-source"), source)
  threadSetData(getNamedDataSlot("cloud-agents-request-user-agent"), userAgent)
  threadSetData(getNamedDataSlot("cloud-agents-request-mechanism"), "")
  threadSetData(getNamedDataSlot("cloud-agents-web-session"), "")
  threadSetData(getNamedDataSlot("cloud-agents-retry-after"), "")
  threadSetData(getNamedDataSlot("cloud-agents-error-code"), "")
  threadSetData(getNamedDataSlot("cloud-agents-throttle-charged"), "")
}

/// Mark that the current request's source was already charged a failed attempt
/// (before an outbound validation), so the failure path must not charge it again.
pub func setThrottleCharged(charged: in Bool): Unit {
  threadSetData(getNamedDataSlot("cloud-agents-throttle-charged"), if charged { "1" } else { "" })
}

pub func currentThrottleCharged(): Bool {
  return slotText("cloud-agents-throttle-charged") == "1"
}

/// Stamp how many seconds a throttled (429) answer should say to wait.
pub func setRetryAfterSeconds(seconds: in Int): Unit {
  threadSetData(getNamedDataSlot("cloud-agents-retry-after"), toString(seconds))
}

/// The seconds stamped by `setRetryAfterSeconds` for this request, "" when none.
pub func currentRetryAfterText(): String {
  return slotText("cloud-agents-retry-after")
}

/// Stamp the machine-readable `code` of the refusal the auth middleware is about to answer (for example
/// `handoff_token_expired`, `no_model_credential`). `refusalResponse` adds it to the error body as `code`, beside the
/// existing `message`, so an integrator need not match message wording. Cleared at the start of every request.
pub func setErrorCode(code: in String): Unit {
  threadSetData(getNamedDataSlot("cloud-agents-error-code"), code)
}

/// The code stamped by `setErrorCode` for this request, "" when none.
pub func currentErrorCode(): String {
  return slotText("cloud-agents-error-code")
}

func slotText(name: in String): String {
  val v = threadGetData(getNamedDataSlot(name))
  if DotNetString.IsNullOrEmpty(v) {
    return ""
  }
  return v
}

/// The `X-Forwarded-For` text of the current request, UNVERIFIED (see `setRequestMeta`).
pub func currentSource(): String {
  return slotText("cloud-agents-request-source")
}

pub func currentUserAgent(): String {
  return slotText("cloud-agents-request-user-agent")
}

/// Stamp the authentication mechanism that admitted the current request
/// (`CloudAgents.Audit.mechanismName`). The middleware calls it after
/// `setCurrentUserId` on every allowed request; handlers read it to record how
/// an action was authorised and to tell the operator token from open mode.
pub func setCurrentMechanism(name: in String): Unit {
  threadSetData(getNamedDataSlot("cloud-agents-request-mechanism"), name)
}

pub func currentMechanism(): String {
  return slotText("cloud-agents-request-mechanism")
}

/// The routes an import token may call; every other route refuses one.
pub func isImportRoute(path: in String): Bool {
  return path.startsWith("/api/imports/claude/")
}

/// Stamp the active organisation for the current request's thread. Only the
/// auth middleware calls this, after checking that the user (stamped first
/// with setCurrentUserId) is an active member of `tenantId` (spec §5.2).
pub func setCurrentTenantId(tenantId: in String): Unit {
  threadSetData(getNamedDataSlot("cloud-agents-current-tenant"), tenantId)
}

/// The identity that owns per-user data (prompts, credentials, sessions) for
/// the current request: whatever the middleware stamped for this thread, or
/// the operator identity when nothing was (tests, startup code, static-token
/// deployments). Every schema and query is scoped by this value.
pub func currentUserId(): String {
  val v = threadGetData(getNamedDataSlot("cloud-agents-current-user"))
  if DotNetString.IsNullOrEmpty(v) {
    return operatorUserId()
  }
  return v
}

/// The tenant scope of the current request (docs/phase11-postgres-tenancy.md
/// §5.2). Handlers call this ONCE, at entry, before any `await`: it reads the
/// same thread-local slot as `currentUserId`, which is only reliable on the
/// request's own thread. Everything downstream receives the returned value
/// explicitly. The tenant is the organisation the middleware validated from
/// the `X-CloudAgents-Org` header, or the user's personal tenant when the
/// request named none.
pub func requestScope(): CloudAgents.Scope.TenantScope {
  val userId = currentUserId()
  val tenantId = threadGetData(getNamedDataSlot("cloud-agents-current-tenant"))
  if DotNetString.IsNullOrEmpty(tenantId) {
    return CloudAgents.Scope.personalScope(userId)
  }
  return CloudAgents.Scope.TenantScope(tenantId = tenantId, userId = userId)
}

/// The organisation header a request may carry (spec §5.2).
pub func orgHeaderName(): String {
  return "X-CloudAgents-Org"
}

/// The user scope of the current request, for the user-owned vault
/// (credentials, OAuth refresh metadata; spec §4.3a). Same rule as
/// `requestScope`: call once at entry, before any `await`.
pub func requestUserScope(): CloudAgents.Scope.UserScope {
  return CloudAgents.Scope.userScope(currentUserId())
}

// ─── Static-token authentication ──────────────────────────────────────────────
//
// Phase-1 auth: a single shared secret in CLOUD_AGENTS_API_TOKEN. Requests
// present it as `Authorization: Bearer <token>`; the middleware compares it to
// the configured value in constant time. This is the interim scheme the PR
// series wires in ahead of GitHub OAuth (docs/phase3 §1) — `authorize()` is
// the one function OAuth will replace, resolving a real user id instead of the
// fixed operator identity.
//
// NB: enforcement at the HTTP boundary is wired in as of the Lyric.Web 0.4.26
// pin, which exposes the request's Authorization header (docs/BUILD.md
// "Dependencies") — see AuthMiddleware in src/main.l, which calls enforce()
// below via Web.header(req, "Authorization"). The pure decision logic below
// was fully unit-tested before that wiring landed, which is why it was a
// one-line change once the framework supported it.
/// Constant-time string equality. Avoids leaking how many leading characters
/// of a candidate token matched via response timing.
///
/// The loop iterates over the trusted `expected` value's length only, never the
/// candidate's — so the number of comparisons (and thus the running time) does
/// not depend on the attacker-controlled candidate at all. The previous
/// implementation bounded the loop by max(candidate, expected), which produced
/// a timing "elbow" as the candidate grew past `expected` that leaked the
/// configured token's length (#212); now a candidate shorter, equal, or longer
/// than the secret all cost the same. A length mismatch is folded in up front
/// so a right-length-wrong-content and a wrong-length candidate both fail.
///
/// Pass the trusted secret as `expected` (as the sole caller `authorize` does:
/// `constantTimeEquals(token, apiToken)`).
///
/// Thin re-export of CloudAgents.Text.constantTimeEquals (#204) — kept as a
/// named function here (rather than inlining the qualified call at the one
/// caller) so this package's own public API and this file's existing tests
/// don't need to change.
pub func constantTimeEquals(candidate: in String, expected: in String): Bool {
  return CloudAgents.Text.constantTimeEquals(candidate, expected)
}

/// Outcome of authenticating a request.
pub union AuthOutcome {
  case Allowed(userId: String)
  case Denied(error: AuthError)
}

// Constructor helpers for other packages (CloudAgents.OAuth): union-case
// construction from outside the declaring package is in the same risk family
// as the package-qualified record-construction runtime failure documented in
// docs/lyric/gotchas.md, so cross-package callers go through these instead.
pub func allowedOutcome(userId: in String): AuthOutcome {
  return Allowed(userId = userId)
}

pub func deniedOutcome(error: in AuthError): AuthOutcome {
  return Denied(error = error)
}

pub func invalidTokenError(): AuthError {
  return InvalidToken
}

pub func missingTokenError(): AuthError {
  return MissingToken
}

/// Decide whether a request bearing `authHeaderValue` may proceed, given the
/// configured `apiToken`.
///
/// - An empty `apiToken` means no static token is configured. That is only
///   an open deployment when the operator opted in explicitly
///   (`allowUnauthenticated`, from CLOUD_AGENTS_ALLOW_UNAUTHENTICATED=1);
///   otherwise the request is refused with AuthNotConfigured, so a missing
///   env var can never silently expose the API. Credential routes refuse
///   even with the opt-in — see `authorizeSecret`.
/// - A configured token requires a well-formed bearer header whose token
///   matches in constant time; the opt-in has no effect.
pub func authorize(authHeaderValue: in String, apiToken: in String, allowUnauthenticated: in Bool): AuthOutcome {
  // Both Allowed arms resolve the OPERATOR identity explicitly — never
  // currentUserId(). currentUserId() reads the per-thread stamp left by the
  // *previous* request on a pooled thread, so reading it while deciding this
  // request's identity would let an unauthenticated (open-access) or
  // static-token request silently inherit an unrelated OAuth user's identity
  // (#420). The stamp is only ever written from an outcome, after this
  // decision.
  if apiToken.length == 0 {
    if allowUnauthenticated {
      return Allowed(userId = operatorUserId())
    }
    return Denied(error = AuthNotConfigured)
  }
  match extractBearerToken(authHeaderValue) {
    case None -> return Denied(error = MissingToken)
    case Some(token) -> {
      if constantTimeEquals(token, apiToken) {
        return Allowed(userId = operatorUserId())
      }
      return Denied(error = InvalidToken)
    }
  }
}

// ─── Maintenance routes (/api/maintenance/*) ─────────────────────────────────
//
// The maintenance routes are an operator control plane polled by the
// `maintenance` container (deploy/maintenance.sh). They get their own
// credential, CLOUD_AGENTS_MAINTENANCE_TOKEN, so that container does not need
// the operator token, and the token is honoured on these routes ONLY: every
// other route treats it as any other unknown bearer. The decision below is
// pure (configuration is passed in) so it is unit-testable; the auth
// middleware calls it before any other bearer handling, and these routes
// never admit an OAuth identity or open (unauthenticated) mode.
/// The shortest CLOUD_AGENTS_MAINTENANCE_TOKEN accepted. Shorter values are
/// treated as misconfiguration and never match anything.
pub func minMaintenanceTokenLength(): Int {
  return 32
}

/// Whether `path` starts with the exact, case-sensitive prefix "/api/maintenance"
/// (so also the bare prefix and look-alikes such as "/api/maintenancex", which
/// then take the maintenance authentication). A differently-cased or re-slashed
/// path is not matched here; `isMaintenanceLookalike` catches those and the auth
/// middleware answers 404 for them before any authentication (#1410). The public
/// listener's 404 for every spelling is also Caddy's job (scripts/check-caddy-guard.sh).
pub func isMaintenanceRoute(path: in String): Bool {
  return path.startsWith("/api/maintenance")
}

/// One character, folded to lower case for the letters of "/api/maintenance" only (an explicit
/// enumeration: `String.toLowerCase()` does not resolve at runtime, docs/lyric/gotchas.md).
func foldMaintenanceChar(c: in String): String {
  if c == "A" { return "a" }
  if c == "P" { return "p" }
  if c == "I" { return "i" }
  if c == "M" { return "m" }
  if c == "N" { return "n" }
  if c == "T" { return "t" }
  if c == "E" { return "e" }
  if c == "C" { return "c" }
  return c
}

/// `path` with ASCII case folded (for the letters above) and runs of "/" collapsed to one.
pub func foldMaintenancePath(path: in String): String {
  return foldMaintenancePathUpTo(path, path.length)
}

/// As `foldMaintenancePath`, but stops once `limit` folded characters are built, so the cost on
/// an unauthenticated request is bounded by `limit` rather than the path's length (#1423).
pub func foldMaintenancePathUpTo(path: in String, limit: in Int): String {
  var folded = ""
  var prevSlash = false
  var i = 0
  while i < path.length and folded.length < limit {
    val c = path.substring(i, 1)
    if c == "/" {
      if not prevSlash {
        folded = folded + c
      }
      prevSlash = true
    } else {
      folded = folded + foldMaintenanceChar(c)
      prevSlash = false
    }
    i = i + 1
  }
  return folded
}

/// A path that is NOT `isMaintenanceRoute` but would be once case and repeated slashes are
/// normalised (for example "/API/Maintenance/x" or "//api//maintenance/x"). The app refuses these
/// outright (404, before authentication), so a request that reaches the app without passing
/// Caddy (a direct listener, a misconfigured proxy) can never be served a maintenance handler
/// under the ordinary operator or OAuth authentication by way of a spelling `isMaintenanceRoute`
/// does not match (#1410). Percent-encoded and dot-segment spellings are not decoded here: the
/// router matches the raw path, and no handler is registered under such a spelling.
pub func isMaintenanceLookalike(path: in String): Bool {
  if isMaintenanceRoute(path) {
    return false
  }
  // Only the first 16 folded characters decide: "/api/maintenance" is 16 long.
  return foldMaintenancePathUpTo(path, 16).startsWith("/api/maintenance")
}

/// Whether the configured maintenance token is usable: long enough and
/// distinct from the operator token (equal tokens would defeat the scoping).
pub func maintenanceTokenUsable(maintenanceToken: in String, apiToken: in String): Bool {
  if maintenanceToken.length < minMaintenanceTokenLength() {
    return false
  }
  if apiToken.length > 0 and constantTimeEquals(maintenanceToken, apiToken) {
    return false
  }
  return true
}

/// Whether the operator token is also accepted on maintenance routes.
/// `setting` is CLOUD_AGENTS_MAINTENANCE_ALLOW_OPERATOR_TOKEN: "1" allows,
/// "0" denies, unset/empty means "yes only while no maintenance token is
/// configured" (the legacy single-token deployment keeps working; once a
/// maintenance token is set the operator token stops working here), and any
/// other value denies (fail closed).
pub func operatorTokenAllowedOnMaintenance(setting: in String, maintenanceTokenConfigured: in Bool): Bool {
  if setting == "1" {
    return true
  }
  if setting == "" {
    return not maintenanceTokenConfigured
  }
  return false
}

/// The decision for a request to a maintenance route. Allowed carries the
/// identity the handlers run as (the operator).
pub func authorizeMaintenance(
  authHeaderValue: in String,
  maintenanceToken: in String,
  apiToken: in String,
  operatorSetting: in String,
): AuthOutcome {
  val configured = maintenanceToken.length > 0
  val usable = maintenanceTokenUsable(maintenanceToken, apiToken)
  val operatorOk = operatorTokenAllowedOnMaintenance(operatorSetting, configured) and apiToken.length > 0
  if not usable and not operatorOk {
    return Denied(error = AuthNotConfigured)
  }
  match extractBearerToken(authHeaderValue) {
    case None -> return Denied(error = MissingToken)
    case Some(token) -> {
      if usable and constantTimeEquals(token, maintenanceToken) {
        return Allowed(userId = operatorUserId())
      }
      if operatorOk and constantTimeEquals(token, apiToken) {
        return Allowed(userId = operatorUserId())
      }
      return Denied(error = InvalidToken)
    }
  }
}

/// Whether a route that must never run unauthenticated (credential storage)
/// may proceed. Distinct from `authorize`: here a missing/empty configured
/// token is a denial even when the operator opted in to unauthenticated
/// access, so secrets can never be served on an unauthenticated deployment.
pub func authorizeSecret(authHeaderValue: in String, apiToken: in String): AuthOutcome {
  if apiToken.length == 0 {
    return Denied(error = AuthNotConfigured)
  }
  return authorize(authHeaderValue, apiToken, false)
}

// ─── Rotation: a current and a previous value (docs/secret-rotation.md) ──────
//
// Rotating the operator token or the maintenance token without a failed request
// needs an overlap window in which the old value still works. The deployment sets
// CLOUD_AGENTS_API_TOKEN_PREVIOUS / CLOUD_AGENTS_MAINTENANCE_TOKEN_PREVIOUS to the
// value being retired, restarts, moves every client to the new value, then removes
// the previous one. The previous value is a SECOND way to present the SAME
// credential: it is honoured only where, and exactly as, the current value is, and
// it is ignored (never an error that opens something) when it is unusable.
/// Which configured value a presented bearer matched.
pub func generationNone(): Int {
  return 0
}

pub func generationCurrent(): Int {
  return 1
}

pub func generationPrevious(): Int {
  return 2
}

/// The audit label of a generation: appended to the actor (`operator:previous`) so
/// the operator can see in the security events when the retired value stops being
/// used. Empty for the current value (the actor is unchanged) and for no match.
pub func generationActorSuffix(generation: in Int): String {
  if generation == generationPrevious() {
    return ":previous"
  }
  return ""
}

/// Which of `current` / `previous` the candidate equals. BOTH comparisons always
/// run (no early exit), so the time does not say which value, if any, matched; an
/// empty configured value never matches.
pub func matchGeneration(candidate: in String, current: in String, previous: in String): Int {
  val isCurrent = current.length > 0 and constantTimeEquals(candidate, current)
  val isPrevious = previous.length > 0 and constantTimeEquals(candidate, previous)
  if isCurrent {
    return generationCurrent()
  }
  if isPrevious {
    return generationPrevious()
  }
  return generationNone()
}

/// The operator token's previous value as it is honoured: empty unless a current
/// token is configured and the previous one is non-empty and different from it.
pub func effectiveOperatorPrevious(current: in String, previous: in String): String {
  if current.length == 0 or previous.length == 0 {
    return ""
  }
  if constantTimeEquals(previous, current) {
    return ""
  }
  return previous
}

/// Whether the maintenance token's previous value is usable: the current maintenance
/// token must be usable, and the previous one must meet the SAME rules (at least 32
/// characters, different from the operator token and from its previous value) and
/// differ from the current maintenance token.
pub func maintenancePreviousUsable(
  maintenanceToken: in String, maintenancePrevious: in String, apiToken: in String, apiPrevious: in String
): Bool {
  if maintenancePrevious.length == 0 {
    return false
  }
  if not maintenanceTokenUsable(maintenanceToken, apiToken) {
    return false
  }
  if not maintenanceTokenUsable(maintenancePrevious, apiToken) {
    return false
  }
  if constantTimeEquals(maintenancePrevious, maintenanceToken) {
    return false
  }
  if apiPrevious.length > 0 and constantTimeEquals(maintenancePrevious, apiPrevious) {
    return false
  }
  if apiPrevious.length > 0 and constantTimeEquals(maintenanceToken, apiPrevious) {
    return false
  }
  return true
}

/// `authorize` with the operator token's previous value also accepted.
pub func authorizeRotating(
  authHeaderValue: in String, apiToken: in String, apiPrevious: in String, allowUnauthenticated: in Bool
): AuthOutcome {
  val prev = effectiveOperatorPrevious(apiToken, apiPrevious)
  if apiToken.length == 0 {
    if allowUnauthenticated {
      return Allowed(userId = operatorUserId())
    }
    return Denied(error = AuthNotConfigured)
  }
  match extractBearerToken(authHeaderValue) {
    case None -> return Denied(error = MissingToken)
    case Some(token) -> {
      if matchGeneration(token, apiToken, prev) != generationNone() {
        return Allowed(userId = operatorUserId())
      }
      return Denied(error = InvalidToken)
    }
  }
}

/// `authorizeSecret` with the previous operator value also accepted.
pub func authorizeSecretRotating(authHeaderValue: in String, apiToken: in String, apiPrevious: in String): AuthOutcome {
  if apiToken.length == 0 {
    return Denied(error = AuthNotConfigured)
  }
  return authorizeRotating(authHeaderValue, apiToken, apiPrevious, false)
}

/// `enforce` with the previous operator value also accepted.
pub func enforceRotating(
  path: in String, authHeaderValue: in String, apiToken: in String, apiPrevious: in String, allowUnauthenticated: in Bool
): AuthOutcome {
  if routeRequiresSecret(path) {
    return authorizeSecretRotating(authHeaderValue, apiToken, apiPrevious)
  }
  return authorizeRotating(authHeaderValue, apiToken, apiPrevious, allowUnauthenticated)
}

/// Which credential a maintenance-route bearer matched, as an audit actor label:
/// `maintenance`, `maintenance:previous`, `operator`, `operator:previous`, or ""
/// (no match). The previous maintenance value is honoured only when
/// `maintenancePreviousUsable`; the operator values only where
/// `authorizeMaintenanceRotating` lets the operator token in.
pub func maintenanceMatchLabel(
  bearer: in String,
  maintenanceToken: in String,
  maintenancePrevious: in String,
  apiToken: in String,
  apiPrevious: in String,
  operatorSetting: in String,
): String {
  val usable = maintenanceTokenUsable(maintenanceToken, apiToken)
  val prevUsable = maintenancePreviousUsable(maintenanceToken, maintenancePrevious, apiToken, apiPrevious)
  val operatorOk = operatorTokenAllowedOnMaintenance(operatorSetting, maintenanceToken.length > 0) and apiToken.length > 0
  var maintGen = generationNone()
  if usable {
    val prevForMatch: String = if prevUsable { maintenancePrevious } else { "" }
    maintGen = matchGeneration(bearer, maintenanceToken, prevForMatch)
  }
  var opGen = generationNone()
  if operatorOk {
    opGen = matchGeneration(bearer, apiToken, effectiveOperatorPrevious(apiToken, apiPrevious))
  }
  if maintGen != generationNone() {
    return "maintenance" + generationActorSuffix(maintGen)
  }
  if opGen != generationNone() {
    return "operator" + generationActorSuffix(opGen)
  }
  return ""
}

/// `authorizeMaintenance` with previous values (maintenance and operator) accepted.
pub func authorizeMaintenanceRotating(
  authHeaderValue: in String,
  maintenanceToken: in String,
  maintenancePrevious: in String,
  apiToken: in String,
  apiPrevious: in String,
  operatorSetting: in String,
): AuthOutcome {
  val usable = maintenanceTokenUsable(maintenanceToken, apiToken)
  val operatorOk = operatorTokenAllowedOnMaintenance(operatorSetting, maintenanceToken.length > 0) and apiToken.length > 0
  if not usable and not operatorOk {
    return Denied(error = AuthNotConfigured)
  }
  match extractBearerToken(authHeaderValue) {
    case None -> return Denied(error = MissingToken)
    case Some(token) -> {
      if maintenanceMatchLabel(token, maintenanceToken, maintenancePrevious, apiToken, apiPrevious, operatorSetting).length > 0 {
        return Allowed(userId = operatorUserId())
      }
      return Denied(error = InvalidToken)
    }
  }
}

/// The startup lines that say whether a previous value is configured and honoured
/// (never the value). Empty when no previous value is set.
pub func rotationBannerLines(
  apiToken: in String, apiPrevious: in String, maintenanceToken: in String, maintenancePrevious: in String
): slice[String] {
  var lines: slice[String] = []
  if apiPrevious.length > 0 {
    if effectiveOperatorPrevious(apiToken, apiPrevious).length > 0 {
      lines = lines.append("rotation: CLOUD_AGENTS_API_TOKEN_PREVIOUS is set: the previous operator token is accepted (events carry actor operator:previous); remove it once no client uses it")
    } else {
      lines = lines.append("WARNING: CLOUD_AGENTS_API_TOKEN_PREVIOUS is ignored: it is only honoured with a CLOUD_AGENTS_API_TOKEN set and different from it")
    }
  }
  if maintenancePrevious.length > 0 {
    if maintenancePreviousUsable(maintenanceToken, maintenancePrevious, apiToken, apiPrevious) {
      lines = lines.append("rotation: CLOUD_AGENTS_MAINTENANCE_TOKEN_PREVIOUS is set: the previous maintenance token is accepted on /api/maintenance/* only (events carry actor maintenance:previous); remove it once the poller uses the new value")
    } else {
      lines = lines.append("WARNING: CLOUD_AGENTS_MAINTENANCE_TOKEN_PREVIOUS is ignored: it needs a usable CLOUD_AGENTS_MAINTENANCE_TOKEN and must be at least 32 characters and differ from the current and operator values")
    }
  }
  return lines
}

// ─── Import token lifetime (docs/secret-rotation.md) ──────────────────────────
/// The default lifetime of a new import token, in days, when the deployment sets none.
pub func defaultImportTokenTtlDays(): Int {
  return 30
}

/// The longest an import token may live, in days.
pub func maxImportTokenTtlDays(): Int {
  return 365
}

/// The lifetime a new import token gets, from CLOUDAGENTS_IMPORT_TOKEN_TTL_DAYS: a whole number of
/// days from 1 to 365. Unset, empty, malformed, zero, negative or too large all give the default
/// (30), never a longer lifetime than the cap.
pub func importTokenTtlDays(setting: in String): Int {
  val raw = setting.trim()
  if raw.length == 0 or raw.length > 4 {
    return defaultImportTokenTtlDays()
  }
  var n = 0
  var i = 0
  while i < raw.length {
    val c = raw.codeUnitAt(i)
    if c < 48 or c > 57 {
      return defaultImportTokenTtlDays()
    }
    n = n * 10 + (c - 48)
    i = i + 1
  }
  if n < 1 or n > maxImportTokenTtlDays() {
    return defaultImportTokenTtlDays()
  }
  return n
}

// ─── GitHub /user response parsing ────────────────────────────────────────────
//
// The validation call returns a JSON object containing at least `id` (number)
// and `login` (string). These extractors pull those two fields without a full
// JSON parser, so they are pure and runtime-testable. The handler layer turns
// the results into a `GitHubUser` and rejects responses missing either field.
/// Extract a string field's value, or "" if the field is absent. Handles the
/// `"field"` token, the following colon, and a double-quoted value.
pub func parseJsonString(json: in String, field: in String): String {
  val target = "\"" + field + "\""
  val pos = CloudAgents.Text.indexOfFrom(json, target, 0)
  if pos < 0 {
    return ""
  }
  val jsonLen = json.length.toInt()
  var i = pos + target.length.toInt()
  var inValue = false
  var start = 0
  while i < jsonLen {
    val c = json.substring(i, 1)
    if not inValue {
      if c == "\"" {
        inValue = true
        start = i + 1
      }
      i = i + 1
    } else {
      if c == "\"" {
        return json.substring(start, i - start)
      }
      i = i + 1
    }
  }
  return ""
}

/// Extract an unsigned integer field's value as a string of digits, or "" if
/// the field is absent. (GitHub user ids are JSON numbers, not quoted.)
pub func parseJsonNumber(json: in String, field: in String): String {
  val target = "\"" + field + "\""
  val pos = CloudAgents.Text.indexOfFrom(json, target, 0)
  if pos < 0 {
    return ""
  }
  val jsonLen = json.length.toInt()
  var i = pos + target.length.toInt()
  var seenColon = false
  var acc = ""
  while i < jsonLen {
    val c = json.substring(i, 1)
    if not seenColon {
      if c == ":" {
        seenColon = true
      }
      i = i + 1
    } else if c == "0" or c == "1" or c == "2" or c == "3" or c == "4" or c == "5" or c == "6" or c == "7" or c == "8" or c == "9" {
      acc = acc + c
      i = i + 1
    } else if acc.length > 0 {
      return acc
    } else if c == " " {
      i = i + 1
    } else {
      return ""
    }
  }
  return acc
}

// ─── GitHub OAuth authorization (behind the Lyric.Web gate) ─────────────────────
//
// The token->identity network call (GET api.github.com/user) is the
// HTTP-boundary piece Lyric.Web must host; the pure pieces — turning that
// response into a stable user id and applying the whitelist — live here and are
// unit-tested. Kept as strings (the id as its digit form) so no Long parse is
// needed and everything lines up with isWhitelisted's string interface.
/// The GitHub numeric id (digit string, "" if absent) from a /user response.
pub func githubUserIdFromJson(json: in String): String {
  return parseJsonNumber(json, "id")
}

/// The login ("" if absent) from a /user response.
pub func githubLoginFromJson(json: in String): String {
  return parseJsonString(json, "login")
}

/// The stable per-tenant user id for a GitHub numeric id. Prefixed so it can
/// never collide with the static-token "default" identity. This is the value
/// currentUserId() returns once OAuth is wired in — every schema/query is
/// already scoped by it, so the switch stays contained.
pub func userIdForGitHubId(githubId: in String): String {
  return "gh-" + githubId
}

/// Inverse of userIdForGitHubId: the raw GitHub numeric id from a per-tenant
/// user id, or "" when the id is not a GitHub identity. Lets the cached-token
/// path re-apply the whitelist (a pure env check) on every hit, so removing a
/// user from CLOUD_AGENTS_WHITELIST takes effect on their next request
/// instead of after the cache TTL (#424).
pub func githubIdFromUserId(userId: in String): String {
  val prefix = "gh-"
  if userId.length <= prefix.length {
    return ""
  }
  val head = userId.substring(0, prefix.length)
  if head != prefix {
    return ""
  }
  return userId.substring(prefix.length, userId.length - prefix.length)
}

/// Access decision for a validated GitHub identity against the whitelist. A
/// missing id (unparseable /user response) is InvalidToken; an id absent from a
/// non-empty whitelist is NotWhitelisted; otherwise Allowed with the
/// GitHub-derived user id. The caller obtains `githubId` by validating the
/// bearer token at the HTTP boundary — the one gated piece.
pub func authorizeGitHub(githubId: in String, whitelistCsv: in String, openSignup: in Bool): AuthOutcome {
  if githubId.length == 0 {
    return Denied(error = InvalidToken)
  }
  if not isAdmitted(githubId, whitelistCsv, openSignup) {
    return Denied(error = NotWhitelisted)
  }
  return Allowed(userId = userIdForGitHubId(githubId))
}

// ─── Per-request enforcement ──────────────────────────────────────────────────
//
// main.l's AuthMiddleware wires this in as a pre-handler guard (Lyric.Web
// 0.4.26 exposes the request's Authorization header via Web.header). Secret
// routes (credential storage) use authorizeSecret so they refuse when no
// token is configured; all others use authorize (refusing when unconfigured
// unless the operator set CLOUD_AGENTS_ALLOW_UNAUTHENTICATED=1). Both the
// classification and the decision stayed pure and unit-tested throughout, so
// wiring them in was a one-line change once the framework supported it.
/// Whether a request path must never run unauthenticated — the credential
/// routes, which read/write secrets. Matches the /api/credentials prefix.
pub func routeRequiresSecret(path: in String): Bool {
  return path == "/api/credentials" or path.startsWith("/api/credentials/")
}

/// The static-token auth decision for a request: authorizeSecret for secret
/// routes, authorize otherwise.
pub func enforce(
  path: in String, authHeaderValue: in String, apiToken: in String, allowUnauthenticated: in Bool
): AuthOutcome {
  if routeRequiresSecret(path) {
    return authorizeSecret(authHeaderValue, apiToken)
  }
  return authorize(authHeaderValue, apiToken, allowUnauthenticated)
}

/// Whether a CLOUD_AGENTS_ALLOW_UNAUTHENTICATED value opts in to open access.
/// Only the exact value "1" does; anything else (unset, "0", "true", a typo)
/// keeps the API closed, so the opt-in can't be switched on by accident.
pub func isAllowUnauthenticatedValue(value: in String): Bool {
  return value == "1"
}

// ─── Phase 6: MCP-callback authentication ────────────────────────────────────
//
// Container-originated calls (create/poll a permission request or question,
// report progress) authenticate with a per-session callback bearer token —
// never the user's OAuth/static token — so they bypass the normal
// AuthMiddleware bearer check entirely (see isContainerCallbackRoute below)
// and are checked directly against the session's stored token hash by
// CloudAgents.Callbacks. Only the SHA-256 hash of the token is persisted
// (sessions.callback_token_hash, migration 0036): the raw token exists only
// in the container's environment. docs/phase6-mcp-callbacks.md §2/§5.
/// The stored form of a callback bearer token: lowercase hex SHA-256 of its
/// UTF-8 bytes. The token carries ~244 bits of randomness, so an unsalted
/// fast hash is sufficient — there is nothing to brute-force.
pub func hashCallbackToken(token: in String): String {
  return CloudAgents.Crypto.sha256Hex(token)
}

/// Whether `authHeaderValue` carries a bearer token whose hash matches
/// `expectedHash` (the session's stored callback_token_hash). The presented
/// token is hashed first and the two hashes compared in constant time, so the
/// comparison's timing depends only on the fixed hash length. Fails closed:
/// an empty `expectedHash` (no token minted for the session) never matches,
/// whatever the caller presents. Pure so it is unit-testable without a
/// database; CloudAgents.Callbacks supplies the stored hash looked up via
/// CloudAgents.SessionStore.
pub func authorizeCallback(authHeaderValue: in String, expectedHash: in String): Bool {
  if expectedHash.length == 0 {
    return false
  }
  match extractBearerToken(authHeaderValue) {
    case None -> false
    case Some(token) -> constantTimeEquals(hashCallbackToken(token), expectedHash)
  }
}

/// Whether a request path is a container-originated MCP-callback endpoint —
/// the create/poll routes under `/api/sessions/{id}/callbacks/...`. These
/// authenticate themselves (authorizeCallback, above) against the session's
/// own bearer token, so AuthMiddleware must NOT run its normal user-auth
/// check against them (the container has no user token to present). The
/// `.../answer` sub-route is the opposite case — a human answering a pending
/// request/question from the UI — and is deliberately NOT exempt: it flows
/// through normal user auth plus an ownership check in the handler, exactly
/// like every other session sub-resource route.
pub func isContainerCallbackRoute(path: in String): Bool {
  if path.endsWith("/answer") or path.endsWith("/pending") {
    return false
  }
  // Anchored shape: /api/sessions/{id}/callbacks/{something...}. A path that merely
  // CONTAINS "/callbacks/" somewhere (another resource, a later segment) is not exempt.
  val segs = path.split("/")
  if segs.length < 6 {
    return false
  }
  return segs[0] == "" and segs[1] == "api" and segs[2] == "sessions" and segs[3].length > 0 and segs[4] == "callbacks" and segs[5].length > 0
}
