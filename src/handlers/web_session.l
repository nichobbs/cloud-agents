//! CloudAgents.WebSessionHandlers — browser sessions (docs/browser-sessions.md): the
//! sign-in exchange that issues one, the per-request authentication the middleware
//! asks of it, logout, the user's own list and revocation, and the operator's revoke
//! of everything a user holds.
//!
//! The GitHub token never leaves the server: the exchange stores it (encrypted) in
//! the session row and answers with a cookie and a CSRF token, not the token.
//! `authenticate` is the cookie half of `CloudAgents.admitRequest`: it never reads an
//! `Authorization` header, and a request that carries a bearer is not sent here.
//!
//! Nothing in this package records, returns or logs a session id, a cookie value, a
//! CSRF token or a GitHub token: security events carry user ids and public handles only.
package CloudAgents.WebSessionHandlers

import Std.Core
import Std.Uuid
import Web
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.Db
import CloudAgents.OAuth
import CloudAgents.PgStore.WebSessions
import CloudAgents.Scope
import CloudAgents.SecurityEvents
import CloudAgents.SourceThrottle
import CloudAgents.Streaming
import CloudAgents.WebSession
import extern System.Environment as Env
import extern System.String as DotNetString

/// What the handlers need of a request, as plain values (so they are testable
/// without a `Web.Request`).
pub record RequestFacts {
  pub method: String
  pub path: String
  pub cookieHeader: String
  pub originHeader: String
  pub refererHeader: String
  pub secFetchSite: String
  pub csrfHeader: String
  pub host: String
  pub forwardedProto: String
  pub contentType: String
}

pub func emptyFacts(): RequestFacts {
  return RequestFacts(
    method = "GET", path = "", cookieHeader = "", originHeader = "", refererHeader = "", secFetchSite = "",
    csrfHeader = "", host = "", forwardedProto = "", contentType = ""
  )
}

// ─── Settings ────────────────────────────────────────────────────────────────
func envOr(name: in String): String {
  val v = Env.GetEnvironmentVariable(name)
  if DotNetString.IsNullOrEmpty(v) {
    return ""
  }
  return v
}

pub func lifetimes(): CloudAgents.WebSession.Lifetimes {
  return CloudAgents.WebSession.lifetimesFrom(envOr("CLOUD_AGENTS_SESSION_TTL_HOURS"), envOr("CLOUD_AGENTS_SESSION_IDLE_HOURS"))
}

/// Whether a GitHub token presented as `Authorization: Bearer` is still accepted
/// (CLOUD_AGENTS_ACCEPT_GITHUB_BEARER; default on, `0` closes it). Parsed strictly:
/// only exactly `0` closes it.
pub func acceptGitHubBearer(): Bool {
  return envOr("CLOUD_AGENTS_ACCEPT_GITHUB_BEARER") != "0"
}

/// The refusal for the bearer-only `/api/auth/github/{refresh,logout}` endpoints while
/// GitHub bearers are closed (`acceptGitHubBearer`): they are GitHub-bearer paths too.
pub func bearerEndpointRefusal(): Option[Web.ApiError] {
  if acceptGitHubBearer() {
    return None
  }
  return Some(value = Web.unauthorized("GitHub bearer tokens are not accepted on this server"))
}

pub func acceptBearerBanner(): String {
  if acceptGitHubBearer() {
    return "GitHub bearer tokens: ACCEPTED on Authorization (CLOUD_AGENTS_ACCEPT_GITHUB_BEARER=0 closes it; the browser app uses sessions)"
  }
  return "GitHub bearer tokens: REFUSED on Authorization (CLOUD_AGENTS_ACCEPT_GITHUB_BEARER=0); browser sessions, the operator token, import and maintenance tokens only"
}

/// How cookies are issued, for the startup log: forced Secure, forced plain, or decided
/// per request from `X-Forwarded-Proto` (the default).
pub func cookieModeBanner(): String {
  val setting = envOr("CLOUD_AGENTS_COOKIE_SECURE")
  if setting == "1" {
    return "Browser session cookie: Secure forced (CLOUD_AGENTS_COOKIE_SECURE=1), name " + CloudAgents.WebSession.cookieName(true)
  }
  if setting == "0" {
    return "Browser session cookie: NOT Secure forced (CLOUD_AGENTS_COOKIE_SECURE=0), name " + CloudAgents.WebSession.cookieName(false) +
      ": for plain-HTTP development only; set CLOUD_AGENTS_COOKIE_SECURE=1 behind TLS"
  }
  return "Browser session cookie: Secure decided per request from X-Forwarded-Proto (auto), names " + CloudAgents.WebSession.cookieName(true) +
    " over https, " + CloudAgents.WebSession.cookieName(false) + " otherwise; set CLOUD_AGENTS_COOKIE_SECURE=1 behind TLS"
}

func secureFor(facts: in RequestFacts): Bool {
  return CloudAgents.WebSession.secureDecision(envOr("CLOUD_AGENTS_COOKIE_SECURE"), facts.forwardedProto)
}

func str(s: in String): String {
  return "\"" + CloudAgents.Streaming.jsonEscape(s) + "\""
}

func dbFailure(e: in CloudAgents.Db.DbError): Web.ApiError {
  println("ERROR: browser sessions: " + CloudAgents.Db.dbErrorMessage(e))
  return Web.internalError("database unavailable")
}

/// The cross-site rule for the `/api/auth/*` POSTs that set or clear the session cookie
/// (the sign-in exchange, logout): they run before any session exists, so no CSRF token
/// can be demanded, and the origin rule (and, for a JSON body, the JSON content type)
/// is all that stands between a hostile page and a cookie change in the victim's
/// browser. None when the request may proceed; a refusal is recorded and is a 403.
pub func guardAuthPost(facts: in RequestFacts, requireJson: in Bool): Option[Web.ApiError] {
  val d = CloudAgents.WebSession.authPostDecision(
    requireJson, facts.contentType, facts.secFetchSite, facts.originHeader, facts.refererHeader, facts.host, facts.forwardedProto,
    envOr("CLOUD_AGENTS_ALLOWED_ORIGINS")
  )
  if d.ok {
    return None
  }
  val _ = CloudAgents.SecurityEvents.recordAuthFailure(
    CloudAgents.Audit.MechWebSession, CloudAgents.Audit.RsNotAllowed, "", "", "cross-site:" + facts.path
  )
  return Some(value = Web.forbidden("cross-site request refused: " + d.reason))
}

/// The refusal for a session cookie that does not authenticate, on the routes that
/// answer it themselves (`/api/auth/session*`): the same rule as the middleware's. An
/// unknown or malformed id is a guess, charged to the source (429 past its budget); an
/// ended session or a policy refusal is not.
func denialRefusal(e: in CloudAgents.Auth.AuthError, actor: in String, path: in String): Web.ApiError {
  if CloudAgents.SourceThrottle.isGuessFailure(e) and CloudAgents.SourceThrottle.onAuthFailure() > 0 {
    CloudAgents.SecurityEvents.recordAuthThrottled(CloudAgents.Audit.MechWebSession, path)
    return Web.tooManyRequests(CloudAgents.Auth.authErrorMessage(CloudAgents.Auth.Throttled))
  }
  val _ = CloudAgents.SecurityEvents.recordAuthFailure(
    CloudAgents.Audit.MechWebSession, CloudAgents.SecurityEvents.reasonOfAuthError(e, true), actor, "", path
  )
  return Web.unauthorized(CloudAgents.Auth.authErrorMessage(e))
}

// ─── Sign-in ─────────────────────────────────────────────────────────────────
/// What a successful exchange hands the route: the JSON body (no token) and the
/// `Set-Cookie` value.
pub record SignInResult {
  pub body: String
  pub setCookie: String
}

/// POST /api/auth/github/exchange: swap the one-time code for a browser session. The
/// GitHub exchange, identity check and whitelist are exactly `CloudAgents.OAuth`'s; the
/// token it returns goes into the session row and no further.
pub func exchange(req: in CloudAgents.OAuth.ExchangeRequest, facts: in RequestFacts): Result[SignInResult, Web.ApiError] {
  match guardAuthPost(facts, true) {
    case Some(e) -> return Err(error = e)
    case None -> ()
  }
  val grant = CloudAgents.OAuth.exchangeCode(req)?
  return startSession(grant.token, grant.login, grant.userId, facts)
}

/// Create the session for a user whose GitHub token is `githubToken` (already
/// validated by the exchange). Split from `exchange` so it can be exercised without GitHub.
pub func startSession(
  githubToken: in String, login: in String, userId: in String, facts: in RequestFacts
): Result[SignInResult, Web.ApiError] {
  val id = CloudAgents.WebSession.idFromUuids(
    Std.Uuid.uuidToString(Std.Uuid.newUuid()), Std.Uuid.uuidToString(Std.Uuid.newUuid()), Std.Uuid.uuidToString(Std.Uuid.newUuid())
  )
  val publicId = CloudAgents.WebSession.publicIdFromUuid(Std.Uuid.uuidToString(Std.Uuid.newUuid()))
  val life = lifetimes()
  match CloudAgents.PgStore.WebSessions.create(
    CloudAgents.WebSession.hashId(id), publicId, userId, login, githubToken, life.absoluteMs,
    CloudAgents.Audit.sourceFromForwarded(CloudAgents.Auth.currentSource()),
    CloudAgents.Audit.sanitize(CloudAgents.Auth.currentUserAgent(), CloudAgents.Audit.maxUserAgentLen)
  ) {
    case Ok(_) -> ()
    case Err(e) -> {
      println("ERROR: could not create a browser session: " + CloudAgents.Db.dbErrorMessage(e))
      return Err(error = Web.internalError("could not start a session"))
    }
  }
  CloudAgents.SecurityEvents.recordWithMechanism(
    CloudAgents.Scope.personalTenantId(userId), userId, CloudAgents.Audit.ActWebSessionCreate, "public:" + publicId,
    CloudAgents.Audit.OutSuccess, CloudAgents.Audit.RsNone, CloudAgents.Audit.MechGitHubOAuth
  )
  val secure = secureFor(facts)
  val seconds = CloudAgents.WebSession.remainingSeconds(0.toLong(), life.absoluteMs)
  return Ok(
    value = SignInResult(
      body = "{\"login\":" + str(login) + ",\"userId\":" + str(userId) + ",\"csrfToken\":" +
        str(CloudAgents.WebSession.csrfTokenOf(id)) +
        ",\"expiresInSeconds\":" +
        toString(seconds) +
        "}",
      setCookie = CloudAgents.WebSession.setCookieValue(id, seconds, secure)
    )
  )
}

// ─── Per-request authentication ──────────────────────────────────────────────
/// The outcome of looking at a request's session cookie.
pub union WebAuth {
  // No session cookie: the caller goes on to the bearer paths.
  case WebNone
  case WebAllowed(userId: String, tokenHash: String)
  // Refused as an authentication failure (`error` says whether it counts as a guess).
  case WebDenied(error: CloudAgents.Auth.AuthError, userId: String)
  // A genuine session whose unsafe request failed the CSRF/Origin rule.
  case WebCsrf(reason: String, userId: String)
  // The session could not be checked (database, GitHub unreachable): fail closed, not a guess.
  case WebUnavailable(message: String)
}

func authDenied(e: in CloudAgents.Auth.AuthError, userId: in String): WebAuth {
  return WebDenied(error = e, userId = userId)
}

func revokeNow(tokenHash: in String, publicId: in String, userId: in String, reason: in String): Unit {
  match CloudAgents.PgStore.WebSessions.revoke(tokenHash, reason) {
    case Ok(was) -> {
      if was {
        CloudAgents.SecurityEvents.recordWithMechanism(
          CloudAgents.Scope.personalTenantId(userId), userId, CloudAgents.Audit.ActWebSessionRevoke,
          "public:" + publicId + " reason:" + reason, CloudAgents.Audit.OutSuccess, CloudAgents.Audit.RsNone,
          CloudAgents.Audit.MechWebSession
        )
      }
    }
    case Err(e) -> println("ERROR: could not revoke a browser session: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

/// Ask GitHub whether the session's token is still good, refreshing an expiring one.
/// Ok(true): confirmed (or refreshed). Ok(false): GitHub refused it for good: the
/// session must end. Err: could not tell (GitHub unreachable, the stored token cannot
/// be read): fail closed this once, keep the session.
func revalidate(
  fetcher: in CloudAgents.OAuth.IdentityFetcher, s: in CloudAgents.PgStore.WebSessions.StoredSession
): Result[Bool, String] {
  val token = match CloudAgents.PgStore.WebSessions.githubToken(s.tokenHash) {
    case Ok(Some(t)) -> t
    case Ok(None) -> return Ok(value = false)
    case Err(e) -> {
      // A blob that cannot be decrypted (a rotated key) never becomes readable: end it.
      println("NOTE: a browser session's GitHub token cannot be read: " + CloudAgents.Db.dbErrorMessage(e))
      return Ok(value = false)
    }
  }
  match fetcher.fetch(token) {
    case Ok(identity) -> {
      if CloudAgents.Auth.userIdForGitHubId(identity.githubId) != s.userId {
        return Ok(value = false)
      }
      match CloudAgents.PgStore.WebSessions.markValidated(s.tokenHash) {
        case Ok(_) -> ()
        case Err(_) -> ()
      }
      return Ok(value = true)
    }
    case Err(e) -> {
      if not CloudAgents.OAuth.isConfirmedAuthRejection(e) {
        return Err(error = "GitHub could not be reached to confirm your sign-in; retry")
      }
      // GitHub refused the token. An expiring token may be refreshable; anything else ends the session.
      match CloudAgents.OAuth.refreshForSession(s.userId) {
        case Ok(fresh) -> {
          match fetcher.fetch(fresh) {
            case Ok(identity) -> {
              if CloudAgents.Auth.userIdForGitHubId(identity.githubId) != s.userId {
                return Ok(value = false)
              }
              match CloudAgents.PgStore.WebSessions.replaceGitHubToken(s.tokenHash, fresh) {
                case Ok(_) -> return Ok(value = true)
                case Err(_) -> return Err(error = "could not store the refreshed sign-in; retry")
              }
            }
            case Err(_) -> return Ok(value = false)
          }
        }
        case Err(_) -> return Ok(value = false)
      }
    }
  }
}

/// Authenticate the request by its session cookie. `WebNone` when there is none
/// (the caller carries on with the bearer paths). The sequence, in order: an
/// unknown or malformed id is a guess; a revoked, expired or idle one ended; the
/// whitelist is applied on every request; an unsafe method must pass the CSRF
/// rule; GitHub is asked again when the last confirmation is ten minutes old; the
/// idle clock moves forward at most once a minute.
pub func authenticate(facts: in RequestFacts): WebAuth {
  return authenticateWith(CloudAgents.OAuth.RealIdentityFetcher(), facts)
}

/// `authenticate` with the GitHub identity lookup injected.
pub func authenticateWith(fetcher: in CloudAgents.OAuth.IdentityFetcher, facts: in RequestFacts): WebAuth {
  val secure = secureFor(facts)
  val id = CloudAgents.WebSession.cookieValueFrom(facts.cookieHeader, CloudAgents.WebSession.cookieName(secure))
  if id.length.toInt() == 0 {
    return WebNone
  }
  if not CloudAgents.WebSession.isWellFormedId(id) {
    return authDenied(CloudAgents.Auth.InvalidToken, "")
  }
  val hash = CloudAgents.WebSession.hashId(id)
  val stored = match CloudAgents.PgStore.WebSessions.lookup(hash) {
    case Ok(Some(s)) -> s
    case Ok(None) -> return authDenied(CloudAgents.Auth.InvalidToken, "")
    case Err(e) -> {
      println("ERROR: could not look up a browser session: " + CloudAgents.Db.dbErrorMessage(e))
      return WebUnavailable(message = "database unavailable")
    }
  }
  val life = lifetimes()
  val verdict = CloudAgents.WebSession.judge(
    0.toLong(),
    stored.msUntilExpiry,
    0.toLong() - stored.msSinceUsed,
    0.toLong() - stored.msSinceValidated,
    stored.revoked,
    life.idleMs
  )
  match verdict {
    case VerdictRevoked -> return authDenied(CloudAgents.Auth.SessionEnded, stored.userId)
    case VerdictExpired -> return authDenied(CloudAgents.Auth.SessionEnded, stored.userId)
    case VerdictIdle -> return authDenied(CloudAgents.Auth.SessionEnded, stored.userId)
    case _ -> ()
  }
  // The whitelist, on every request: removing a user from it takes effect at once.
  match CloudAgents.OAuth.authorizeIdentity(CloudAgents.Auth.githubIdFromUserId(stored.userId)) {
    case Allowed(_) -> ()
    case Denied(e) -> return authDenied(e, stored.userId)
  }
  if not CloudAgents.WebSession.isSafeMethod(facts.method) {
    val tokenOk = facts.csrfHeader.length.toInt() > 0 and
      CloudAgents.Auth.constantTimeEquals(facts.csrfHeader, CloudAgents.WebSession.csrfTokenOf(id))
    val d = CloudAgents.WebSession.csrfDecision(
      facts.method, tokenOk, facts.secFetchSite, facts.originHeader, facts.refererHeader, facts.host, facts.forwardedProto,
      envOr("CLOUD_AGENTS_ALLOWED_ORIGINS")
    )
    if not d.ok {
      return WebCsrf(reason = d.reason, userId = stored.userId)
    }
  }
  match verdict {
    case VerdictRevalidate -> {
      match revalidate(fetcher, stored) {
        case Ok(true) -> ()
        case Ok(false) -> {
          revokeNow(hash, stored.publicId, stored.userId, "github_revoked")
          return authDenied(CloudAgents.Auth.SessionEnded, stored.userId)
        }
        case Err(m) -> return WebUnavailable(message = m)
      }
    }
    case _ -> ()
  }
  if CloudAgents.WebSession.shouldTouch(stored.msSinceUsed, 0.toLong()) {
    match CloudAgents.PgStore.WebSessions.touch(hash) {
      case Ok(_) -> ()
      case Err(_) -> ()
    }
  }
  return WebAllowed(userId = stored.userId, tokenHash = hash)
}

/// Record a CSRF refusal for a genuine session: a failed authentication of mechanism
/// `web_session`, not charged to the source (the credential was valid).
pub func recordCsrfRefusal(userId: in String, path: in String): Unit {
  val _ = CloudAgents.SecurityEvents.recordAuthFailure(
    CloudAgents.Audit.MechWebSession, CloudAgents.Audit.RsNotAllowed, userId, "", "csrf:" + path
  )
  return ()
}

// ─── Who am I, logout ────────────────────────────────────────────────────────
/// GET /api/auth/session: the signed-in user, for the page to learn it is signed in
/// and to recover its CSRF token after a reload. 401 when there is no live session.
pub func currentSession(facts: in RequestFacts): Result[String, Web.ApiError] {
  match authenticate(facts) {
    case WebAllowed(userId, hash) -> {
      val secure = secureFor(facts)
      val id = CloudAgents.WebSession.cookieValueFrom(facts.cookieHeader, CloudAgents.WebSession.cookieName(secure))
      val login = match CloudAgents.PgStore.WebSessions.lookup(hash) {
        case Ok(Some(s)) -> s.login
        case _ -> ""
      }
      return Ok(value = "{\"login\":" + str(login) + ",\"userId\":" + str(userId) + ",\"csrfToken\":" + str(CloudAgents.WebSession.csrfTokenOf(id)) + "}")
    }
    case WebNone -> return Err(error = Web.unauthorized("not signed in"))
    case WebDenied(e, actor) -> return Err(error = denialRefusal(e, actor, facts.path))
    case WebCsrf(reason, _) -> return Err(error = Web.forbidden(reason))
    case WebUnavailable(m) -> return Err(error = Web.internalError(m))
  }
}

/// POST /api/auth/session/logout: end the session and clear the cookie. Idempotent: no
/// cookie, or one that is not (or no longer) a live session, still answers OK and
/// clears the cookie. A live session needs the CSRF header like any unsafe request.
pub func logout(facts: in RequestFacts): Result[String, Web.ApiError] {
  match guardAuthPost(facts, false) {
    case Some(e) -> return Err(error = e)
    case None -> ()
  }
  match authenticate(facts) {
    case WebAllowed(userId, hash) -> {
      val publicId = match CloudAgents.PgStore.WebSessions.lookup(hash) {
        case Ok(Some(s)) -> s.publicId
        case _ -> ""
      }
      match CloudAgents.PgStore.WebSessions.revoke(hash, "logout") {
        case Ok(was) -> {
          if was {
            CloudAgents.SecurityEvents.recordWithMechanism(
              CloudAgents.Scope.personalTenantId(userId), userId, CloudAgents.Audit.ActWebSessionLogout, "public:" + publicId,
              CloudAgents.Audit.OutSuccess, CloudAgents.Audit.RsNone, CloudAgents.Audit.MechWebSession
            )
          }
        }
        case Err(e) -> return Err(error = dbFailure(e))
      }
      return Ok(value = "{\"ok\":true}")
    }
    case WebCsrf(reason, _) -> return Err(error = Web.forbidden(reason))
    case WebUnavailable(m) -> return Err(error = Web.internalError(m))
    case WebDenied(e, actor) -> {
      // An unknown or malformed id is a guess like any other; an ended session is
      // simply already logged out.
      if CloudAgents.SourceThrottle.isGuessFailure(e) {
        return Err(error = denialRefusal(e, actor, facts.path))
      }
      return Ok(value = "{\"ok\":true}")
    }
    case _ -> return Ok(value = "{\"ok\":true}")
  }
}

/// The `Set-Cookie` that clears the cookie, for the logout response.
pub func clearCookie(facts: in RequestFacts): String {
  return CloudAgents.WebSession.clearCookieValue(secureFor(facts))
}

// ─── The user's own sessions, and the operator's revoke ──────────────────────
func sessionJson(s: in CloudAgents.PgStore.WebSessions.ListedSession, current: in Bool): String {
  return "{\"id\":" + str(s.publicId) + ",\"createdAt\":" + str(s.createdAtMs) + ",\"lastUsedAt\":" + str(s.lastUsedAtMs) +
    ",\"expiresAt\":" +
    str(s.expiresAtMs) +
    ",\"userAgent\":" +
    str(s.userAgent) +
    ",\"source\":" +
    str(s.source) +
    ",\"current\":" +
    (if current { "true" } else { "false" }) +
    "}"
}

/// GET /api/web-sessions: the caller's live sessions (public handles only).
pub func listHandler(): Result[String, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  val rows = match CloudAgents.PgStore.WebSessions.listForUser(userId) {
    case Ok(v) -> v
    case Err(e) -> return Err(error = dbFailure(e))
  }
  val mine = CloudAgents.Auth.currentWebSessionHash()
  var parts = ""
  var first = true
  for r in rows {
    val item = sessionJson(r, mine.length.toInt() > 0 and r.tokenHash == mine)
    parts = if first { item } else { parts + "," + item }
    first = false
  }
  return Ok(value = "{\"sessions\":[" + parts + "]}")
}

/// DELETE /api/web-sessions/{id}: end one of the caller's OWN sessions. 404 for an
/// unknown handle, an ended one, or someone else's (so a handle confirms nothing).
pub func revokeOwnHandler(publicId: in String): Result[String, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  val did = match CloudAgents.PgStore.WebSessions.revokeByPublicId(userId, publicId, "revoked_by_user") {
    case Ok(b) -> b
    case Err(e) -> return Err(error = dbFailure(e))
  }
  if not did {
    CloudAgents.SecurityEvents.record(
      CloudAgents.Scope.personalTenantId(userId), userId, CloudAgents.Audit.ActWebSessionRevoke, "public:" + CloudAgents.Audit.sanitize(publicId, 40),
      CloudAgents.Audit.OutFailure, CloudAgents.Audit.RsInvalid
    )
    return Err(error = Web.notFound("session not found"))
  }
  CloudAgents.SecurityEvents.record(
    CloudAgents.Scope.personalTenantId(userId), userId, CloudAgents.Audit.ActWebSessionRevoke, "public:" + CloudAgents.Audit.sanitize(publicId, 40),
    CloudAgents.Audit.OutSuccess, CloudAgents.Audit.RsNone
  )
  return Ok(value = "{\"ok\":true}")
}

@generate(Json)
pub record RevokeUserRequest {
  pub userId: String
}

/// POST /api/admin/web-sessions/revoke: the operator ends every live session of a
/// user (an incident control). Anyone else is refused (403, recorded).
pub func revokeUserHandler(req: in RevokeUserRequest): Result[String, Web.ApiError] {
  val actor = CloudAgents.SecurityEvents.actorLabel(CloudAgents.Auth.currentUserId())
  if not CloudAgents.SecurityEvents.isOperatorRequest() {
    CloudAgents.SecurityEvents.record(
      "", actor, CloudAgents.Audit.ActWebSessionRevoke, "user:" + CloudAgents.Audit.sanitize(req.userId, 100),
      CloudAgents.Audit.OutFailure, CloudAgents.Audit.RsNotAllowed
    )
    return Err(error = Web.forbidden("only the operator can revoke another user's sessions"))
  }
  if req.userId.length.toInt() == 0 or req.userId.length.toInt() > 100 {
    return Err(error = Web.badRequest("userId is required"))
  }
  val n = match CloudAgents.PgStore.WebSessions.revokeAllForUser(req.userId, "revoked_by_operator") {
    case Ok(count) -> count
    case Err(e) -> return Err(error = dbFailure(e))
  }
  CloudAgents.SecurityEvents.record(
    "", actor, CloudAgents.Audit.ActWebSessionRevoke, "user:" + CloudAgents.Audit.sanitize(req.userId, 100),
    CloudAgents.Audit.OutSuccess, CloudAgents.Audit.RsNone
  )
  return Ok(value = "{\"revoked\":" + toString(n) + "}")
}

// ─── Open streams ────────────────────────────────────────────────────────────
/// Is an open stream's request still admitted? Called every few seconds while a run
/// streams. A request that was not admitted by a browser session is not re-checked here.
/// A web-session stream ends (false) when its session is revoked or past its absolute
/// lifetime, when its user is no longer on the sign-in whitelist, when the session
/// cannot be identified, or when its state cannot be read: it fails CLOSED.
pub func streamStillAdmitted(isWebSession: in Bool, sessionHash: in String, userId: in String): Bool {
  match CloudAgents.WebSession.streamCheckFor(isWebSession, sessionHash) {
    case StreamNotSession -> return true
    case StreamCannotTell -> return false
    case StreamRecheck -> {
      if not CloudAgents.PgStore.WebSessions.isLiveForStream(sessionHash) {
        return false
      }
      match CloudAgents.OAuth.authorizeIdentity(CloudAgents.Auth.githubIdFromUserId(userId)) {
        case Allowed(_) -> return true
        case Denied(_) -> return false
      }
    }
  }
}
