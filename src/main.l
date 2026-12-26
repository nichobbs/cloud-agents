package CloudAgents

import Std.Core
import Std.File
import Web
import CloudAgents.Auth
import CloudAgents.Callbacks
import CloudAgents.Credentials
import CloudAgents.Crypto
import CloudAgents.Docker
import CloudAgents.EgressCollectorHandlers
import CloudAgents.EgressReports
import CloudAgents.GraphIngestDrain
import CloudAgents.Groups
import CloudAgents.Spaces
import CloudAgents.SpaceCallbacks
import CloudAgents.Handlers
import CloudAgents.Highlights
import CloudAgents.Interactions
import CloudAgents.Jobs
import CloudAgents.LedgerHandlers
import CloudAgents.Library
import CloudAgents.OAuth
import CloudAgents.OpenPr
import CloudAgents.Pg.Startup
import CloudAgents.PgStore.Tenancy
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.Imports
import CloudAgents.PgStore.HandoffTokens
import CloudAgents.Handoff
import CloudAgents.HandoffHandlers
import CloudAgents.OrgModelCredentialHandlers
import CloudAgents.OrgProxyStart
import CloudAgents.ModelAuth
import CloudAgents.ModelProxy
import CloudAgents.HandoffSummaryHandlers
import CloudAgents.HandoffPushDocker
import CloudAgents.PgStore.Reencrypt
import CloudAgents.ImportHandlers
import CloudAgents.Orgs
import CloudAgents.OrgSync
import CloudAgents.Audit
import CloudAgents.SecurityEvents
import CloudAgents.SourceThrottle
import CloudAgents.IngressRegistry
import CloudAgents.NetworkPolicy
import CloudAgents.RunnerEnv
import CloudAgents.RunnerBroker
import CloudAgents.CredentialGrantHandlers
import CloudAgents.Scope
import CloudAgents.Profiles
import CloudAgents.Prompts
import CloudAgents.Proxy
import CloudAgents.Repository
import CloudAgents.Search
import CloudAgents.SessionStore
import CloudAgents.Db
import CloudAgents.Streaming
import CloudAgents.Webhooks
import CloudAgents.WorkspaceHandlers
import CloudAgents.ObserverHandlers
import CloudAgents.ObserverDocker
import CloudAgents.FreezeHandlers
import CloudAgents.WebSession
import CloudAgents.WebSessionHandlers
import CloudAgents.FreezeDocker
import CloudAgents.Ledger.ObserverPolicy
import CloudAgents.Ledger.Model
import CloudAgents.Ledger.Service
import extern System.Environment as Env
import extern System.String as DotNetString

@generate(Json)
pub record HealthStatus {
  pub status: String
}

// Lyric.Web 0.4.26 dispatches to a Handler object per route ("addGet(router,
// pattern, handler: Handler)") rather than a handler-name string. This adapter
// bridges checkHealth() into that shape — see "Handler-adapter plumbing" below
// for the pattern all ~39 routes follow.
pub record HealthHandler {
}

impl Web.Handler for HealthHandler {
  func handle(req: in Web.Request): Web.Response {
    match CloudAgents.Handlers.checkHealth() {
      case Ok(msg) -> return jsonResp(200, HealthStatus(status = msg).toJson())
      case Err(e) -> return Web.errorResponse(e)
    }
  }
}

// Auth-enforcement middleware — the seam the whole 0.4.26 adoption is for
// (#78/#211/#76). Reads the Authorization header (now exposed by Lyric.Web)
// and runs it through CloudAgents.OAuth.authenticateRequest: a bearer
// matching the static CLOUD_AGENTS_API_TOKEN authenticates as the operator
// (unchanged); any other bearer, when GitHub OAuth is configured, is
// validated as a GitHub token (cached, whitelisted) and resolves a real
// per-tenant identity, and a request with no bearer is refused; without
// OAuth, a configured static token is required, and with none configured
// requests are refused unless CLOUD_AGENTS_ALLOW_UNAUTHENTICATED=1
// (credential routes always refuse to run unauthenticated — #347). The resolved identity is stamped into the
// request thread before dispatch so Auth.currentUserId() scopes every
// query to the caller.
//
// /api/health is excluded so liveness checks don't need a token, and
// /api/auth/* is excluded because those endpoints exist to *obtain* a token.
pub record AuthMiddleware {
}

impl Web.Middleware for AuthMiddleware {
  func wrap(req: in Web.Request, next: in Web.Handler): Web.Response {
    val forwardedFor = match Web.header(req, "X-Forwarded-For") { case Some(h) -> h; case None -> "" }
    val userAgent = match Web.header(req, "User-Agent") { case Some(h) -> h; case None -> "" }
    val authHeader = match Web.header(req, "Authorization") { case Some(h) -> h; case None -> "" }
    val orgHeader = match Web.header(req, CloudAgents.Auth.orgHeaderName()) { case Some(h) -> h; case None -> "" }
    return match admitRequestFull(req.method, req.path, authHeader, orgHeader, forwardedFor, userAgent, factsOf(req)) {
      case Some(e) -> refusalResponse(e)
      case None -> next.handle(req)
    }
  }
}

/// The response for a refused request. A 429 from the per-source throttle carries
/// `Retry-After` (seconds, stamped on the request thread by the throttle).
pub func refusalResponse(e: in Web.ApiError): Web.Response {
  val resp = responseWithCode(e, CloudAgents.Auth.currentErrorCode())
  val wait = retryAfterValue(e.status, CloudAgents.Auth.currentRetryAfterText())
  if wait.length > 0 {
    return Web.withResponseHeader(resp, "Retry-After", wait)
  }
  return resp
}

/// The response for `e`, with the machine-readable `code` (when there is one) added to the body beside `message` and
/// `detail` (`{"message":...,"detail":[...],"code":"..."}`). An integrator matches `code`, not the wording of the message.
/// With no code the response is exactly `Web.errorResponse(e)`, so every existing refusal is byte for byte what it was.
pub func responseWithCode(e: in Web.ApiError, code: in String): Web.Response {
  if code.length == 0 {
    return Web.errorResponse(e)
  }
  return jsonResp(e.status, errorBodyWithCode(e, code))
}

/// The JSON body of a refusal that carries a machine-readable `code`: `{"message":...,"detail":[...],"code":"..."}`.
/// Pure, so a test can read the exact text (a `Web.Response` exposes no body).
pub func errorBodyWithCode(e: in Web.ApiError, code: in String): String {
  var details = ""
  for d in e.detail {
    val item = "\"" + CloudAgents.Streaming.jsonEscape(d) + "\""
    details = if details.length == 0 { item } else { details + "," + item }
  }
  return "{\"message\":\"" + CloudAgents.Streaming.jsonEscape(e.message) + "\",\"detail\":[" + details + "],\"code\":\"" +
    CloudAgents.Streaming.jsonEscape(code) + "\"}"
}

/// The `Retry-After` value for a refusal with `status` when the throttle stamped
/// `stamped` seconds on the request thread: the stamp for a 429 (60 if somehow
/// missing), nothing for any other status.
pub func retryAfterValue(status: in Int, stamped: in String): String {
  if status != 429 {
    return ""
  }
  if stamped.length > 0 {
    return stamped
  }
  return "60"
}

/// The refusal for a failed authentication from `mechanism`.
///
/// Credential GUESSING (`guess`: a bad, unknown or revoked credential, see
/// `SourceThrottle.isGuessFailure`) is charged to the request's source and answered
/// 429 once that source is over its failed-attempt budget; that refusal is recorded as
/// `auth_throttled`, at most once per source per minute, and writes no failure event.
/// Everything else (a guess still within budget, a missing bearer, a policy refusal of
/// a valid identity, an unconfigured deployment) is recorded as a failure event and
/// answered 401 with `unauthorizedMessage`. So a hammering source writes one row a
/// minute, not one per request.
func failedAuthRefusal(
  mechanism: in CloudAgents.Audit.Mechanism,
  reason: in CloudAgents.Audit.Reason,
  actor: in String,
  path: in String,
  unauthorizedMessage: in String,
  guess: in Bool
): Option[Web.ApiError] {
  if guess and CloudAgents.SourceThrottle.onAuthFailure() > 0 {
    CloudAgents.Auth.setErrorCode("auth_throttled")
    CloudAgents.SecurityEvents.recordAuthThrottled(mechanism, path)
    return Some(value = Web.tooManyRequests(CloudAgents.Auth.authErrorMessage(CloudAgents.Auth.Throttled)))
  }
  CloudAgents.SecurityEvents.recordAuthFailure(mechanism, reason, actor, "", path)
  return Some(value = Web.unauthorized(unauthorizedMessage))
}

/// The auth middleware's decision for one request, over plain values so it can be
/// tested without a `Web.Request`: `None` admits the request (the caller then
/// dispatches it, with the identity, organisation and mechanism of this request
/// stamped on the thread), `Some(error)` refuses it. Every authentication
/// outcome is recorded in the security audit trail (docs/security-events.md).
pub func admitRequest(
  method: in String, path: in String, authHeader: in String, orgHeader: in String, forwardedFor: in String, userAgent: in String
): Option[Web.ApiError] {
  return admitRequestFull(method, path, authHeader, orgHeader, forwardedFor, userAgent, CloudAgents.WebSessionHandlers.emptyFacts())
}

/// The request facts the browser-session path reads (cookie, Origin, Referer,
/// Sec-Fetch-Site, the CSRF header, Host, X-Forwarded-Proto), from the request.
pub func factsOf(req: in Web.Request): CloudAgents.WebSessionHandlers.RequestFacts {
  val cookie = headerOf(req, "Cookie")
  val origin = headerOf(req, "Origin")
  val referer = headerOf(req, "Referer")
  val site = headerOf(req, "Sec-Fetch-Site")
  val csrf = headerOf(req, CloudAgents.WebSession.csrfHeaderName)
  val host = headerOf(req, "Host")
  val proto = headerOf(req, "X-Forwarded-Proto")
  return CloudAgents.WebSessionHandlers.RequestFacts(
    method = req.method, path = req.path, cookieHeader = cookie, originHeader = origin, refererHeader = referer,
    secFetchSite = site, csrfHeader = csrf, host = host, forwardedProto = proto,
    contentType = headerOf(req, "Content-Type")
  )
}

func headerOf(req: in Web.Request, name: in String): String {
  return match Web.header(req, name) {
    case Some(h) -> h
    case None -> ""
  }
}

/// An environment variable's value, or "" when unset.
func envText(name: in String): String {
  val v = Env.GetEnvironmentVariable(name)
  if DotNetString.IsNullOrEmpty(v) {
    return ""
  }
  return v
}

/// `admitRequest` with the request's cookie, Origin and CSRF facts. A request with no
/// `Authorization` bearer and a browser-session cookie is authenticated by the session
/// (docs/browser-sessions.md); every request that carries a bearer is exactly as it was.
pub func admitRequestFull(
  method: in String,
  path: in String,
  authHeader: in String,
  orgHeader: in String,
  forwardedFor: in String,
  userAgent: in String,
  facts: in CloudAgents.WebSessionHandlers.RequestFacts
): Option[Web.ApiError] {
  // The client address text (X-Forwarded-For, UNVERIFIED: Lyric.Web's request has
  // no peer address) and user agent, for the security audit trail
  // (docs/security-events.md). Stamped before anything else so every event
  // recorded during this request, here or in a handler, carries them.
  CloudAgents.Auth.setRequestMeta(forwardedFor, userAgent)
  // A re-cased or re-slashed spelling of the maintenance prefix is refused outright, before any
  // authentication, so the app does not depend only on Caddy for that guarantee (#1410).
  if CloudAgents.Auth.isMaintenanceLookalike(path) {
    return Some(value = Web.notFound("not found"))
  }
  if path == "/api/health" or path.startsWith("/api/auth/") or CloudAgents.Auth.isContainerCallbackRoute(path) {
    // These handlers never read the per-request identity, but stamp the
    // operator id anyway so a pooled thread can't carry a previous
    // request's identity into any future code on these paths (#420).
    // Container-originated MCP-callback routes (docs/phase6-mcp-callbacks.md
    // §5) authenticate themselves against the session's own callback
    // bearer token in CloudAgents.Callbacks — they carry no user
    // OAuth/static token to check here at all.
    CloudAgents.Auth.setCurrentUserId(CloudAgents.Auth.operatorUserId())
    return None
  }
  var apiToken = Env.GetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN")
  if DotNetString.IsNullOrEmpty(apiToken) {
    apiToken = ""
  }
  // The previous operator value, honoured only for the rotation overlap window
  // (docs/secret-rotation.md): a second way to present the same credential.
  val apiPrevious = CloudAgents.Auth.effectiveOperatorPrevious(apiToken, envText("CLOUD_AGENTS_API_TOKEN_PREVIOUS"))
  // /api/maintenance/* is the operator control plane the maintenance poller
  // calls: it has its own scoped credential and never admits an OAuth
  // identity or open mode (CloudAgents.Auth.authorizeMaintenance).
  // The egress log collector's own endpoint: it takes only the collector's token, which its
  // handler checks. Under /api/maintenance/ so the public listener never serves it.
  if path == CloudAgents.EgressCollectorHandlers.route {
    CloudAgents.Auth.setCurrentUserId(CloudAgents.Auth.operatorUserId())
    return None
  }
  if CloudAgents.Auth.isMaintenanceRoute(path) {
    var maintToken = Env.GetEnvironmentVariable("CLOUD_AGENTS_MAINTENANCE_TOKEN")
    if DotNetString.IsNullOrEmpty(maintToken) {
      maintToken = ""
    }
    var operatorSetting = Env.GetEnvironmentVariable("CLOUD_AGENTS_MAINTENANCE_ALLOW_OPERATOR_TOKEN")
    if DotNetString.IsNullOrEmpty(operatorSetting) {
      operatorSetting = ""
    }
    val maintBearer = match CloudAgents.Auth.extractBearerToken(authHeader) { case Some(t) -> t; case None -> "" }
    val maintPrevious = envText("CLOUD_AGENTS_MAINTENANCE_TOKEN_PREVIOUS")
    match CloudAgents.Auth.authorizeMaintenanceRotating(authHeader, maintToken, maintPrevious, apiToken, apiPrevious, operatorSetting) {
      case Allowed(userId) -> {
        match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(userId) {
          case Ok(_) -> ()
          case Err(e) -> {
            println("ERROR: could not provision the personal tenant for " + userId + ": " + CloudAgents.Db.dbErrorMessage(e))
            return Some(value = Web.internalError("database unavailable"))
          }
        }
        CloudAgents.Auth.setCurrentUserId(userId)
        // The label says WHICH configured value matched (never the value): `maintenance`,
        // `maintenance:previous`, `operator` or `operator:previous`.
        val matched = CloudAgents.Auth.maintenanceMatchLabel(maintBearer, maintToken, maintPrevious, apiToken, apiPrevious, operatorSetting)
        if matched.startsWith("maintenance") {
          CloudAgents.Auth.setCurrentMechanism(CloudAgents.Audit.mechanismName(CloudAgents.Audit.MechMaintenanceToken))
          CloudAgents.SecurityEvents.recordAuthSuccess(CloudAgents.Audit.MechMaintenanceToken, matched, "", path)
        } else {
          CloudAgents.Auth.setCurrentMechanism(CloudAgents.Audit.mechanismName(CloudAgents.Audit.MechOperatorToken))
          CloudAgents.SecurityEvents.recordAuthSuccess(CloudAgents.Audit.MechOperatorToken, matched, "", path)
        }
        return None
      }
      case Denied(e) -> {
        return failedAuthRefusal(
          CloudAgents.Audit.MechMaintenanceToken,
          CloudAgents.SecurityEvents.reasonOfAuthError(e, authHeader.length > 0),
          "",
          path,
          CloudAgents.Auth.authErrorMessage(e),
          CloudAgents.SourceThrottle.isGuessFailure(e)
        )
      }
    }
  }
  // An import token (docs/claude-session-import.md §5) acts for one user in
  // one tenant, and only on the import routes: a leaked token cannot read
  // sessions or start runs.
  val bearer = if authHeader.startsWith("Bearer ") then authHeader.substring(7, authHeader.length.toInt() - 7).trim() else ""
  if bearer.startsWith(CloudAgents.PgStore.Imports.importTokenPrefix) {
    if not CloudAgents.Auth.isImportRoute(path) {
      CloudAgents.SecurityEvents.recordAuthFailure(
        CloudAgents.Audit.MechImportToken, CloudAgents.Audit.RsNotAllowed, "", "", path
      )
      return Some(value = Web.forbidden("an import token can only call /api/imports/claude/*"))
    }
    match CloudAgents.PgStore.Imports.resolveImportTokenState(bearer) {
      case Ok(TokenResolved(p)) -> {
        CloudAgents.Auth.setCurrentUserId(p.userId)
        CloudAgents.Auth.setCurrentTenantId(p.tenantId)
        CloudAgents.Auth.setCurrentImportTokenId(p.tokenId)
        CloudAgents.Auth.setCurrentMechanism(CloudAgents.Audit.mechanismName(CloudAgents.Audit.MechImportToken))
        CloudAgents.SecurityEvents.recordAuthSuccess(CloudAgents.Audit.MechImportToken, p.userId, p.tenantId, "token:" + p.tokenId)
        return None
      }
      case Ok(TokenExpired(tokenId)) -> {
        // A genuine credential whose lifetime ended, like an ended browser session: refused and
        // recorded, but not a credential-guessing failure, so the source is not charged.
        return failedAuthRefusal(
          CloudAgents.Audit.MechImportToken,
          CloudAgents.Audit.RsNotAllowed,
          "token:" + tokenId + ":expired",
          path,
          "this import token has expired; create a new one",
          false
        )
      }
      case Ok(TokenUnknown) -> {
        return failedAuthRefusal(
          CloudAgents.Audit.MechImportToken, CloudAgents.Audit.RsInvalid, "", path, "unknown or revoked import token", true
        )
      }
      case Err(e) -> {
        println("ERROR: could not resolve an import token: " + CloudAgents.Db.dbErrorMessage(e))
        return Some(value = Web.internalError("database unavailable"))
      }
    }
  }
  // A hand-off token (docs/handoff-token.md) acts in one organisation as no user, and only on the
  // session routes `CloudAgents.Handoff.classifyRoute` lists. The tenant comes from the token alone: an
  // `X-CloudAgents-Org` header is never read for it. Resolved first, so a guess on any route is a
  // credential-guessing failure (charged to the source), and a genuine token used off its routes is
  // attributable to it in the audit trail.
  if bearer.startsWith(CloudAgents.Handoff.tokenPrefix) {
    match CloudAgents.PgStore.HandoffTokens.resolveHandoffTokenState(bearer) {
      case Ok(HandoffResolved(p)) -> {
        val handoffUser = CloudAgents.Handoff.userIdFor(p.tokenId)
        CloudAgents.Auth.setCurrentUserId(handoffUser)
        CloudAgents.Auth.setCurrentTenantId(p.tenantId)
        CloudAgents.Auth.setCurrentHandoffTokenId(p.tokenId)
        CloudAgents.Auth.setCurrentMechanism(CloudAgents.Audit.mechanismName(CloudAgents.Audit.MechHandoffToken))
        match CloudAgents.HandoffHandlers.requestRefusal(method, path, p.tokenId, p.tenantId, p.createdBy) {
          case Some(e) -> return Some(value = e)
          case None -> ()
        }
        CloudAgents.SecurityEvents.recordAuthSuccess(CloudAgents.Audit.MechHandoffToken, handoffUser, p.tenantId, "token:" + p.tokenId)
        return None
      }
      case Ok(HandoffExpired(tokenId)) -> {
        // A genuine credential whose lifetime ended: refused and recorded, but not a guess, so the
        // source is not charged.
        CloudAgents.Auth.setErrorCode("handoff_token_expired")
        return failedAuthRefusal(
          CloudAgents.Audit.MechHandoffToken,
          CloudAgents.Audit.RsNotAllowed,
          "token:" + tokenId + ":expired",
          path,
          "this hand-off token has expired; ask an organisation owner or admin for a new one",
          false
        )
      }
      case Ok(HandoffRevoked(tokenId)) -> {
        CloudAgents.Auth.setErrorCode("handoff_token_revoked")
        return failedAuthRefusal(
          CloudAgents.Audit.MechHandoffToken,
          CloudAgents.Audit.RsNotAllowed,
          "token:" + tokenId + ":revoked",
          path,
          "this hand-off token has been revoked; ask an organisation owner or admin for a new one",
          false
        )
      }
      case Ok(HandoffMinterInactive(tokenId)) -> {
        // A genuine, live token whose minter is no longer an active owner or admin of its
        // organisation: refused with its own audit reason, and not charged as a guess.
        CloudAgents.Auth.setErrorCode("handoff_minter_inactive")
        return failedAuthRefusal(
          CloudAgents.Audit.MechHandoffToken,
          CloudAgents.Audit.RsMinterInactive,
          "token:" + tokenId + ":minter_inactive",
          path,
          "the person who minted this hand-off token is no longer an owner or admin of the organisation; ask an owner or admin for a new one",
          false
        )
      }
      case Ok(HandoffUnknown) -> {
        return failedAuthRefusal(
          CloudAgents.Audit.MechHandoffToken, CloudAgents.Audit.RsInvalid, "", path, "unknown hand-off token", true
        )
      }
      case Err(e) -> {
        println("ERROR: could not resolve a hand-off token: " + CloudAgents.Db.dbErrorMessage(e))
        return Some(value = Web.internalError("database unavailable"))
      }
    }
  }
  val oauthOn = CloudAgents.OAuth.oauthConfigured()
  // A browser session (docs/browser-sessions.md): no bearer, a session cookie.
  if bearer.length.toInt() == 0 and oauthOn and authHeader.trim().length.toInt() == 0 {
    match CloudAgents.WebSessionHandlers.authenticate(facts) {
      case WebNone -> ()
      case WebAllowed(userId, tokenHash) -> {
        CloudAgents.Auth.setCurrentWebSessionHash(tokenHash)
        return admitAuthenticated(userId, CloudAgents.Audit.MechWebSession, method, path, orgHeader, "")
      }
      case WebDenied(e, actor) -> {
        return failedAuthRefusal(
          CloudAgents.Audit.MechWebSession,
          CloudAgents.SecurityEvents.reasonOfAuthError(e, true),
          actor,
          path,
          CloudAgents.Auth.authErrorMessage(e),
          CloudAgents.SourceThrottle.isGuessFailure(e)
        )
      }
      case WebCsrf(reason, userId) -> {
        CloudAgents.WebSessionHandlers.recordCsrfRefusal(userId, path)
        return Some(value = Web.forbidden("cross-site request refused: " + reason))
      }
      case WebUnavailable(message) -> return Some(value = Web.internalError(message))
    }
  }
  // GitHub bearers can be closed to API clients (CLOUD_AGENTS_ACCEPT_GITHUB_BEARER=0): the
  // operator token (matched below) and every other mechanism are separate and unaffected.
  if oauthOn and bearer.length.toInt() > 0 and not CloudAgents.WebSessionHandlers.acceptGitHubBearer() and
    CloudAgents.Auth.matchGeneration(bearer, apiToken, apiPrevious) == CloudAgents.Auth.generationNone() {
    CloudAgents.SecurityEvents.recordAuthFailure(
      CloudAgents.Audit.MechGitHubOAuth, CloudAgents.Audit.RsNotAllowed, "", "", path
    )
    return Some(value = Web.unauthorized("GitHub bearer tokens are not accepted on this server; sign in through the app"))
  }
  match CloudAgents.OAuth.authenticateRequestPrevious(path, authHeader, apiToken, apiPrevious) {
    case Allowed(userId) -> {
      val generation = if bearer.length > 0 {
        CloudAgents.Auth.matchGeneration(bearer, apiToken, apiPrevious)
      } else {
        CloudAgents.Auth.generationNone()
      }
      val mechanism = CloudAgents.Audit.successMechanism(
        userId, CloudAgents.Auth.operatorUserId(), generation != CloudAgents.Auth.generationNone()
      )
      return admitAuthenticated(userId, mechanism, method, path, orgHeader, CloudAgents.Auth.generationActorSuffix(generation))
    }
    case Denied(e) -> {
      return failedAuthRefusal(
        CloudAgents.Audit.attemptedMechanism(false, bearer, CloudAgents.PgStore.Imports.importTokenPrefix, oauthOn),
        CloudAgents.SecurityEvents.reasonOfAuthError(e, authHeader.length > 0),
        "",
        path,
        CloudAgents.Auth.authErrorMessage(e),
        CloudAgents.SourceThrottle.isGuessFailure(e)
      )
    }
  }
}

/// What follows a successful authentication, whichever mechanism produced it: the
/// personal tenant, the identity and mechanism stamps, the active-organisation
/// membership check, the security event and the read-only guard for imported sessions.
func admitAuthenticated(
  userId: in String,
  mechanism: in CloudAgents.Audit.Mechanism,
  method: in String,
  path: in String,
  orgHeader: in String,
  actorSuffix: in String
): Option[Web.ApiError] {
  // Tenant-owned rows reference the user's personal tenant, so it must
  // exist before the request writes anything (cached per process).
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(userId) {
    case Ok(_) -> ()
    case Err(e) -> {
      println("ERROR: could not provision the personal tenant for " + userId + ": " + CloudAgents.Db.dbErrorMessage(e))
      return Some(value = Web.internalError("database unavailable"))
    }
  }
  CloudAgents.Auth.setCurrentUserId(userId)
  CloudAgents.Auth.setCurrentMechanism(CloudAgents.Audit.mechanismName(mechanism))
  // The active organisation (spec §5.2): the header's tenant if the
  // user is an active member of it, otherwise refuse. No header, or the
  // user's own personal tenant, leaves the personal scope in place.
  val org = orgHeader.trim()
  if org.length > 0 and org != CloudAgents.Scope.personalTenantId(userId) {
    match CloudAgents.PgStore.Orgs.isActiveMemberCached(userId, org) {
      case Ok(true) -> CloudAgents.Auth.setCurrentTenantId(org)
      case Ok(false) -> {
        CloudAgents.SecurityEvents.record(
          "", CloudAgents.SecurityEvents.actorLabel(userId), CloudAgents.Audit.ActAuthFailure, "org:" + org,
          CloudAgents.Audit.OutFailure, CloudAgents.Audit.RsNotAllowed
        )
        return Some(
          value = Web.forbidden(
            "you are not an active member of the organisation named in " + CloudAgents.Auth.orgHeaderName()
          )
        )
      }
      case Err(e) -> {
        println("ERROR: could not check organisation membership for " + userId + ": " + CloudAgents.Db.dbErrorMessage(e))
        return Some(value = Web.internalError("database unavailable"))
      }
    }
  }
  CloudAgents.SecurityEvents.recordAuthSuccess(
    mechanism, CloudAgents.SecurityEvents.actorLabel(userId) + actorSuffix, CloudAgents.Auth.requestScope().tenantId, ""
  )
  // A session imported from Claude Code is a read-only record
  // (docs/claude-session-import.md §7.1).
  match CloudAgents.ImportHandlers.readOnlyRefusal(method, path) {
    case Some(e) -> return Some(value = e)
    case None -> ()
  }
  return None
}

// ─── Handler-adapter plumbing ───────────────────────────────────────────────
//
// Lyric.Web 0.4.26 dispatches to a `Handler` object (`func handle(req): Response`)
// per route rather than a string handler name. The handler functions in
// src/handlers/*.l are untouched — each adapter below just extracts path
// params / decodes the request-body record, calls the existing function, and maps its
// `Result[T, Web.ApiError]` to a `Response`. One response-mapping helper per
// distinct T (shared across routes that return the same type); one small
// stateless adapter record per route.
//
// badBody() and every *Resp helper below are `pub` (#351) so tests/main_tests.l
// can cover the Result -> Response mapping directly: they take/return only
// application records and Web.Response/Web.ApiError, none of which need a
// constructed Web.Request, unlike the RouteX.handle()/AuthMiddleware.wrap()
// adapters themselves — those need a hand-constructed Web.Request, which used
// to crash (nichobbs/cloud-agents#354, see the NOTE in main_tests.l); that
// construction crash is confirmed fixed as of Lyric.Web 0.7.0, this project's
// current pin, so the remaining gap is just that the end-to-end test itself
// hasn't been written yet, not that it's still blocked. pparam() is NOT
// exposed the same way — it takes a Web.Request, so it has the same gap.
func pparam(req: in Web.Request, name: in String): String {
  return match Web.pathParam(req, name) { case Some(s) -> s; case None -> "" }
}

func qparam(req: in Web.Request, name: in String): String {
  return match Web.queryParam(req, name) { case Some(s) -> s; case None -> "" }
}

pub func badBody(): Web.Response {
  return Web.errorResponse(Web.badRequest("invalid JSON body"))
}

pub func unitResp(r: in Result[Unit, Web.ApiError]): Web.Response {
  return match r { case Ok(_) -> Web.noContent(); case Err(e) -> Web.errorResponse(e) }
}

pub func jsonResp(status: Int, body: String): Web.Response {
  val resp = Web.text(status, body)
  return Web.withResponseHeader(Web.withResponseHeader(resp, "Content-Type", "application/json"), "X-Content-Type-Options", "nosniff")
}

// listSessions / reapContainers / getRunOutput already build a complete JSON
// string themselves (see their bodies in sessions.l) — pass it through as-is.
pub func jsonStringResp(r: in Result[String, Web.ApiError]): Web.Response {
  return match r { case Ok(s) -> jsonResp(200, s); case Err(e) -> Web.errorResponse(e) }
}

pub func createSessionResp(r: in Result[CreateSessionResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func sessionProfileResp(r: in Result[SessionProfileRef, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func runListResp(r: in Result[RunList, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func sessionRepoResp(r: in Result[SessionRepo, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func sessionRepoListResp(r: in Result[SessionRepoList, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

/// Shared per-message JSON shape — used by both messageListToJson (a
/// session's own transcript) and searchMessagesToJson (search results
/// across transcripts), since both render the exact same Message fields.
func messageToJson(m: in CloudAgents.Repository.Message): String {
  return "{\"id\":\"" + CloudAgents.Streaming.jsonEscape(m.id) + "\",\"sessionId\":\"" +
    CloudAgents.Streaming.jsonEscape(m.sessionId) +
    "\",\"role\":\"" +
    CloudAgents.Streaming.jsonEscape(m.role) +
    "\",\"content\":\"" +
    CloudAgents.Streaming.jsonEscape(m.content) +
    "\",\"seq\":\"" +
    CloudAgents.Streaming.jsonEscape(m.seq) +
    "\",\"createdAt\":\"" +
    CloudAgents.Streaming.jsonEscape(m.createdAt) +
    "\"}"
}

pub func messageListToJson(v: in CloudAgents.Repository.MessageList): String {
  var json = "{\"messages\":["
  var i = 0
  while i < v.messages.length {
    if i > 0 {
      json = json + ","
    }
    json = json + messageToJson(v.messages[i])
    i = i + 1
  }
  json = json + "]}"
  return json
}

pub func messageListResp(r: in Result[MessageList, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, messageListToJson(v)); case Err(e) -> Web.errorResponse(e) }
}

/// Same message-array shape as messageListToJson, plus a `truncated` flag
/// (#908) so the frontend can distinguish "these are all the matches" from
/// "there were more than maxSearchResults — refine your search."
pub func searchMessagesToJson(v: in CloudAgents.Search.SearchMessagesResult): String {
  var json = "{\"messages\":["
  var i = 0
  while i < v.messages.length {
    if i > 0 {
      json = json + ","
    }
    json = json + messageToJson(v.messages[i])
    i = i + 1
  }
  val truncatedStr = if v.truncated { "true" } else { "false" }
  json = json + "],\"truncated\":" + truncatedStr + "}"
  return json
}

pub func searchMessagesResp(r: in Result[CloudAgents.Search.SearchMessagesResult, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, searchMessagesToJson(v)); case Err(e) -> Web.errorResponse(e) }
}

pub func openPrResultToJson(v: in CloudAgents.OpenPr.OpenPrResult): String {
  val createdStr = if v.created { "true" } else { "false" }
  return "{\"url\":\"" + CloudAgents.Streaming.jsonEscape(v.url) + "\",\"created\":" + createdStr + "}"
}

pub func openPrResp(r: in Result[CloudAgents.OpenPr.OpenPrResult, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, openPrResultToJson(v)); case Err(e) -> Web.errorResponse(e) }
}

pub func commentResp(r: in Result[Comment, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func commentListResp(r: in Result[CommentList, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func todoResp(r: in Result[Todo, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func todoListResp(r: in Result[TodoList, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func promptListResp(r: in Result[PromptList, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func renderedPromptResp(r: in Result[RenderedPrompt, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func promptResp(r: in Result[Prompt, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func credentialNameListResp(r: in Result[CredentialNameList, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func profileListResp(r: in Result[ProfileList, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func profileResp(r: in Result[Profile, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func skillListResp(r: in Result[SkillList, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func skillResp(r: in Result[Skill, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func subagentListResp(r: in Result[SubagentList, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func subagentResp(r: in Result[Subagent, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func mcpServerListResp(r: in Result[McpServerList, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func mcpServerResp(r: in Result[McpServer, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func webhookResp(r: in Result[Webhook, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func webhookListResp(r: in Result[WebhookList, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func webhookEventListResp(r: in Result[WebhookEventList, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func createPermissionRequestResp(r: in Result[CreatePermissionRequestResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func permissionDecisionResp(r: in Result[PermissionDecision, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func createUserQuestionResp(r: in Result[CreateUserQuestionResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func userQuestionAnswerResp(r: in Result[UserQuestionAnswer, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func createSecretRequestResp(r: in Result[CreateSecretRequestResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func secretDecisionResp(r: in Result[SecretDecision, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func uploadArtifactResp(r: in Result[UploadArtifactResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func artifactListResp(r: in Result[ArtifactListResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func attachmentListResp(r: in Result[AttachmentListResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func rememberResp(r: in Result[RememberResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func memoryListResp(r: in Result[MemoryListResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func forgetResp(r: in Result[ForgetResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func highlightListResp(r: in Result[HighlightList, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

// ─── Phase 8: scheduled jobs (jobs.l) ───────────────────────────────────────
func jobSummaryResp(r: in Result[JobSummary, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func jobListResp(r: in Result[JobListResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func scheduleJobCallbackResp(r: in Result[ScheduleJobCallbackResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func refreshHighlightsResp(r: in Result[RefreshHighlightsResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func createTaskResp(r: in Result[CreateTaskResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func taskListResp(r: in Result[TaskListResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func completeTaskResp(r: in Result[CompleteTaskResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func notifyResp(r: in Result[NotifyResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func notificationListResp(r: in Result[NotificationListResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

func pendingCallbacksResp(r: in Result[PendingCallbacksResponse, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

// ─── CloudAgents.Handlers routes (sessions.l) ───────────────────────────────
record RouteCreateSession {
}

impl Web.Handler for RouteCreateSession {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CreateSessionRequest.fromJson(CloudAgents.Handlers.patchMissingSpaceFields(req.body)) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return createSessionResp(CloudAgents.Handlers.createSession(decoded))
  }
}

record RouteBranchSession {
}

impl Web.Handler for RouteBranchSession {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val body = if req.body.length == 0 { "{}" } else { req.body }
    val decoded = match BranchSessionRequest.fromJson(body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return createSessionResp(CloudAgents.Handlers.branchSession(id, decoded))
  }
}

record RouteSetSessionProfile {
}

impl Web.Handler for RouteSetSessionProfile {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val decoded = match SetProfileRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return unitResp(CloudAgents.Handlers.setSessionProfileHandler(id, decoded))
  }
}

record RouteGetSessionProfile {
}

impl Web.Handler for RouteGetSessionProfile {
  func handle(req: in Web.Request): Web.Response {
    return sessionProfileResp(CloudAgents.Handlers.getSessionProfileHandler(pparam(req, "id")))
  }
}

record RouteListSessions {
}

impl Web.Handler for RouteListSessions {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Handlers.listSessions())
  }
}

// POST /api/sessions/{id}/messages is a STREAMING route (Lyric.Web 0.4.34): the
// handler writes SSE `data:` frames to the ResponseWriter as the container
// produces output, instead of buffering the whole run and returning one body.
// Registered in the separate StreamingRoutes table in main(), not the Router.
record SendMessageStreamHandler {
}

impl Web.StreamingHandler for SendMessageStreamHandler {
  func streamHandle(req: in Web.Request, w: in Web.ResponseWriter): Unit {
    val id = pparam(req, "id")
    val decoded = match SendMessageRequest.fromJson(CloudAgents.Handlers.patchMissingAttachmentsField(req.body)) {
      case Ok(d) -> d
      case Err(_) -> {
        // No chunk written yet, so a real 400 is still possible — reuse the
        // handler's shared pre-stream error writer (#490).
        CloudAgents.Handlers.writeStreamError(w, 400, "invalid JSON body")
        return ()
      }
    }
    CloudAgents.Handlers.streamSendMessage(id, decoded.text, decoded.attachments, w)
    return ()
  }
}

record RouteCancelRun {
}

impl Web.Handler for RouteCancelRun {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Handlers.cancelRun(pparam(req, "id")))
  }
}

record RouteGetRuns {
}

impl Web.Handler for RouteGetRuns {
  func handle(req: in Web.Request): Web.Response {
    return runListResp(CloudAgents.Handlers.getRuns(pparam(req, "id")))
  }
}

record RouteReapContainers {
}

impl Web.Handler for RouteReapContainers {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Handlers.reapContainers())
  }
}

record RouteGetRunOutput {
}

impl Web.Handler for RouteGetRunOutput {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Handlers.getRunOutput(pparam(req, "id")))
  }
}

record RouteGetRunOutputFrom {
}

impl Web.Handler for RouteGetRunOutputFrom {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Handlers.getRunOutputFrom(pparam(req, "id"), pparam(req, "offset")))
  }
}

record RouteDeleteSession {
}

impl Web.Handler for RouteDeleteSession {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Handlers.deleteSession(pparam(req, "id")))
  }
}

record RouteRestartSessionContainer {
}

impl Web.Handler for RouteRestartSessionContainer {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Handlers.restartSessionContainer(pparam(req, "id")))
  }
}

record RouteUpdateSessionModel {
}

impl Web.Handler for RouteUpdateSessionModel {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val decoded = match UpdateSessionRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return unitResp(CloudAgents.Handlers.updateSessionModel(id, decoded))
  }
}

record RouteArchiveSession {
}

impl Web.Handler for RouteArchiveSession {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Handlers.archiveSession(pparam(req, "id")))
  }
}

record RouteUnarchiveSession {
}

impl Web.Handler for RouteUnarchiveSession {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Handlers.unarchiveSession(pparam(req, "id")))
  }
}

record RouteListSessionRepos {
}

impl Web.Handler for RouteListSessionRepos {
  func handle(req: in Web.Request): Web.Response {
    return sessionRepoListResp(CloudAgents.Handlers.listSessionReposHandler(pparam(req, "id")))
  }
}

record RouteAddSessionRepo {
}

impl Web.Handler for RouteAddSessionRepo {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val decoded = match AddRepoRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return sessionRepoResp(CloudAgents.Handlers.addSessionRepoHandler(id, decoded))
  }
}

record RouteDeleteSessionRepo {
}

impl Web.Handler for RouteDeleteSessionRepo {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Handlers.deleteSessionRepoHandler(pparam(req, "id"), pparam(req, "rid")))
  }
}

// ─── CloudAgents.Groups routes (groups.l): session groups (tree), viewed ────
//
// Adapters and response mappers for the session-group CRUD, the
// session-to-group assignment, and the viewed stamp — kept together in one
// section (mappers + route records here, registrations grouped the same way
// in main()).
pub func sessionGroupResp(r: in Result[SessionGroup, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

pub func sessionGroupListResp(r: in Result[SessionGroupList, Web.ApiError]): Web.Response {
  return match r { case Ok(v) -> jsonResp(200, v.toJson()); case Err(e) -> Web.errorResponse(e) }
}

record RouteListGroups {
}

impl Web.Handler for RouteListGroups {
  func handle(req: in Web.Request): Web.Response {
    return sessionGroupListResp(CloudAgents.Groups.listGroupsHandler())
  }
}

record RouteCreateGroup {
}

impl Web.Handler for RouteCreateGroup {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match SaveGroupRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return sessionGroupResp(CloudAgents.Groups.createGroupHandler(decoded))
  }
}

record RouteUpdateGroup {
}

impl Web.Handler for RouteUpdateGroup {
  func handle(req: in Web.Request): Web.Response {
    val gid = pparam(req, "gid")
    val decoded = match SaveGroupRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return sessionGroupResp(CloudAgents.Groups.updateGroupHandler(gid, decoded))
  }
}

record RouteDeleteGroup {
}

impl Web.Handler for RouteDeleteGroup {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Groups.deleteGroupHandler(pparam(req, "gid")))
  }
}

record RouteSetSessionGroup {
}

impl Web.Handler for RouteSetSessionGroup {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val decoded = match SetSessionGroupRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return unitResp(CloudAgents.Groups.setSessionGroupHandler(id, decoded))
  }
}

// POST /api/sessions/{id}/viewed has NO body by design — never JSON-decode it
// (an empty body would fail decode and turn every viewed stamp into a 400).
record RouteMarkSessionViewed {
}

impl Web.Handler for RouteMarkSessionViewed {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Groups.markSessionViewedHandler(pparam(req, "id")))
  }
}

// ─── CloudAgents.Interactions routes (interactions.l) ───────────────────────
record RouteGetMessages {
}

impl Web.Handler for RouteGetMessages {
  func handle(req: in Web.Request): Web.Response {
    return messageListResp(CloudAgents.Interactions.getMessages(pparam(req, "id")))
  }
}

// GET /api/sessions/{id}/events?after=seq — durable capture chain for the audit
// fetch-client (docs/session-events-endpoint.md). Handler builds the JSON
// envelope itself, so it passes through jsonStringResp unchanged.
record RouteGetSessionEvents {
}

impl Web.Handler for RouteGetSessionEvents {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Interactions.getSessionEvents(pparam(req, "id"), qparam(req, "after")))
  }
}

// ─── CloudAgents.Search routes (search.l) ───────────────────────────────────
record RouteSearchMessages {
}

impl Web.Handler for RouteSearchMessages {
  func handle(req: in Web.Request): Web.Response {
    return searchMessagesResp(CloudAgents.Search.searchMessagesHandler(qparam(req, "q")))
  }
}

// ─── CloudAgents.OpenPr routes (open_pr.l) ───────────────────────────────────
record RouteOpenPr {
}

impl Web.Handler for RouteOpenPr {
  func handle(req: in Web.Request): Web.Response {
    return openPrResp(CloudAgents.OpenPr.openPrHandler(pparam(req, "id")))
  }
}

record RouteAddComment {
}

impl Web.Handler for RouteAddComment {
  func handle(req: in Web.Request): Web.Response {
    val mid = pparam(req, "mid")
    val decoded = match AddCommentRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return commentResp(CloudAgents.Interactions.addCommentHandler(mid, decoded))
  }
}

record RouteGetComments {
}

impl Web.Handler for RouteGetComments {
  func handle(req: in Web.Request): Web.Response {
    return commentListResp(CloudAgents.Interactions.getComments(pparam(req, "mid")))
  }
}

record RouteGetTodos {
}

impl Web.Handler for RouteGetTodos {
  func handle(req: in Web.Request): Web.Response {
    return todoListResp(CloudAgents.Interactions.getTodos(pparam(req, "id")))
  }
}

record RouteAddTodo {
}

impl Web.Handler for RouteAddTodo {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val decoded = match AddTodoRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return todoResp(CloudAgents.Interactions.addTodoHandler(id, decoded))
  }
}

record RouteToggleTodo {
}

impl Web.Handler for RouteToggleTodo {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Interactions.toggleTodoHandler(pparam(req, "tid")))
  }
}

record RouteSetTodoStatus {
}

impl Web.Handler for RouteSetTodoStatus {
  func handle(req: in Web.Request): Web.Response {
    val tid = pparam(req, "tid")
    val decoded = match SetTodoStatusRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return unitResp(CloudAgents.Interactions.setTodoStatusHandler(tid, decoded))
  }
}

record RouteDeleteTodo {
}

impl Web.Handler for RouteDeleteTodo {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Interactions.deleteTodoHandler(pparam(req, "tid")))
  }
}

// ─── CloudAgents.Prompts routes (prompts.l) ─────────────────────────────────
record RouteListPrompts {
}

impl Web.Handler for RouteListPrompts {
  func handle(req: in Web.Request): Web.Response {
    return promptListResp(CloudAgents.Prompts.listPromptsHandler())
  }
}

record RouteListPopularPrompts {
}

impl Web.Handler for RouteListPopularPrompts {
  func handle(req: in Web.Request): Web.Response {
    return promptListResp(CloudAgents.Prompts.listPopularPromptsHandler())
  }
}

record RouteListPromptsByTag {
}

impl Web.Handler for RouteListPromptsByTag {
  func handle(req: in Web.Request): Web.Response {
    return promptListResp(CloudAgents.Prompts.listPromptsByTagHandler(pparam(req, "tag")))
  }
}

record RouteRenderPrompt {
}

impl Web.Handler for RouteRenderPrompt {
  func handle(req: in Web.Request): Web.Response {
    val pid = pparam(req, "pid")
    val decoded = match RenderPromptRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return renderedPromptResp(CloudAgents.Prompts.renderPromptHandler(pid, decoded))
  }
}

record RouteAddPrompt {
}

impl Web.Handler for RouteAddPrompt {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match SavePromptRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return promptResp(CloudAgents.Prompts.addPromptHandler(decoded))
  }
}

record RouteUpdatePrompt {
}

impl Web.Handler for RouteUpdatePrompt {
  func handle(req: in Web.Request): Web.Response {
    val pid = pparam(req, "pid")
    val decoded = match SavePromptRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return promptResp(CloudAgents.Prompts.updatePromptHandler(pid, decoded))
  }
}

record RouteUsePrompt {
}

impl Web.Handler for RouteUsePrompt {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Prompts.usePromptHandler(pparam(req, "pid")))
  }
}

record RouteDeletePrompt {
}

impl Web.Handler for RouteDeletePrompt {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Prompts.deletePromptHandler(pparam(req, "pid")))
  }
}

// ─── CloudAgents.ImportHandlers routes (imports.l) ──────────────────────────
record RouteImportState {
}

impl Web.Handler for RouteImportState {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.ImportHandlers.importStateHandler())
  }
}

record RouteImportPrompt {
}

impl Web.Handler for RouteImportPrompt {
  func handle(req: in Web.Request): Web.Response {
    return match CloudAgents.ImportHandlers.importPromptHandler() {
      case Ok(body) -> Web.text(200, body)
      case Err(e) -> Web.errorResponse(e)
    }
  }
}

record RouteImportFindings {
}

impl Web.Handler for RouteImportFindings {
  func handle(req: in Web.Request): Web.Response {
    val r = CloudAgents.ImportHandlers.importFindingsHandler(pparam(req, "ccr"), req.body)
    return jsonResp(r.status, r.body)
  }
}

record RouteListImportTokens {
}

impl Web.Handler for RouteListImportTokens {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.ImportHandlers.listImportTokensHandler())
  }
}

record RouteCreateImportToken {
}

impl Web.Handler for RouteCreateImportToken {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.ImportHandlers.CreateImportTokenRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.ImportHandlers.createImportTokenHandler(decoded))
  }
}

record RouteRevokeImportToken {
}

impl Web.Handler for RouteRevokeImportToken {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.ImportHandlers.revokeImportTokenHandler(pparam(req, "tid")))
  }
}

// ─── CloudAgents.HandoffHandlers routes (handoff.l) ─────────────────────────
record RouteListHandoffTokens {
}

impl Web.Handler for RouteListHandoffTokens {
  func handle(req: in Web.Request): Web.Response {
    return noStore(jsonStringResp(CloudAgents.HandoffHandlers.listHandoffTokensHandler(pparam(req, "oid"))))
  }
}

record RouteCreateHandoffToken {
}

impl Web.Handler for RouteCreateHandoffToken {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.HandoffHandlers.CreateHandoffTokenRequest.fromJson(CloudAgents.HandoffHandlers.patchMissingUseOrgModelCredentials(CloudAgents.HandoffHandlers.patchMissingTtlDays(req.body))) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return noStore(jsonStringResp(CloudAgents.HandoffHandlers.createHandoffTokenHandler(pparam(req, "oid"), decoded)))
  }
}

record RouteRevokeHandoffToken {
}

impl Web.Handler for RouteRevokeHandoffToken {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.HandoffHandlers.revokeHandoffTokenHandler(pparam(req, "oid"), pparam(req, "tid")))
  }
}

record RouteListOrgModelCredentials {
}

impl Web.Handler for RouteListOrgModelCredentials {
  func handle(req: in Web.Request): Web.Response {
    return noStore(jsonStringResp(CloudAgents.OrgModelCredentialHandlers.listModelCredentialsHandler(pparam(req, "oid"))))
  }
}

record RoutePutOrgModelCredential {
}

impl Web.Handler for RoutePutOrgModelCredential {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.OrgModelCredentialHandlers.PutModelCredentialRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return noStore(jsonStringResp(CloudAgents.OrgModelCredentialHandlers.putModelCredentialHandler(pparam(req, "oid"), pparam(req, "name"), decoded)))
  }
}

record RouteRevokeOrgModelCredential {
}

impl Web.Handler for RouteRevokeOrgModelCredential {
  func handle(req: in Web.Request): Web.Response {
    return noStore(unitResp(CloudAgents.OrgModelCredentialHandlers.revokeModelCredentialHandler(pparam(req, "oid"), pparam(req, "name"))))
  }
}

record RouteGetSession {
}

impl Web.Handler for RouteGetSession {
  func handle(req: in Web.Request): Web.Response {
    return noStore(jsonStringResp(CloudAgents.Handlers.getSessionHandler(pparam(req, "id"))))
  }
}

record RouteClearImportTombstone {
}

impl Web.Handler for RouteClearImportTombstone {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.ImportHandlers.clearImportTombstoneHandler(pparam(req, "ccr")))
  }
}

// ─── CloudAgents.SecurityEvents routes (security_events.l) ─────────────────
// Reads of the security audit trail (docs/security-events.md). Authorisation is
// inside the handlers: the operator token reads every tenant, an owner or admin
// of the active organisation reads that organisation's rows.
record RouteListSecurityEvents {
}

impl Web.Handler for RouteListSecurityEvents {
  func handle(req: in Web.Request): Web.Response {
    val q = CloudAgents.SecurityEvents.EventsQuery(
      action = qparam(req, "action"),
      outcome = qparam(req, "outcome"),
      actor = qparam(req, "actor"),
      before = qparam(req, "before"),
      limit = qparam(req, "limit"),
      tenant = qparam(req, "tenant")
    )
    return jsonStringResp(CloudAgents.SecurityEvents.listEventsHandler(q))
  }
}

record RouteSecurityEventDetections {
}

impl Web.Handler for RouteSecurityEventDetections {
  func handle(req: in Web.Request): Web.Response {
    val q = CloudAgents.SecurityEvents.DetectionsQuery(
      tenant = qparam(req, "tenant"),
      lookbackHours = qparam(req, "lookbackHours"),
      windowHours = qparam(req, "windowHours"),
      minPriorSources = qparam(req, "minPriorSources"),
      burstThreshold = qparam(req, "burstThreshold"),
      burstMinutes = qparam(req, "burstMinutes"),
      horizonHours = qparam(req, "horizonHours")
    )
    return jsonStringResp(CloudAgents.SecurityEvents.detectionsHandler(q))
  }
}

// ─── The kill switch (docs/kill-switch.md) ──────────────────────────────────
// Authorisation is inside the handlers: the operator token for any scope; an
// owner or admin of the active organisation for that organisation and its members.
record RouteFreeze {
}

impl Web.Handler for RouteFreeze {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.FreezeHandlers.parseFreezeRequest(req.body) {
      case Ok(d) -> d
      case Err(m) -> return Web.errorResponse(Web.badRequest(m))
    }
    return jsonStringResp(CloudAgents.FreezeHandlers.freezeHandler(decoded, CloudAgents.FreezeDocker.dockerStopper()))
  }
}

record RouteUnfreeze {
}

impl Web.Handler for RouteUnfreeze {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.FreezeHandlers.parseFreezeRequest(req.body) {
      case Ok(d) -> d
      case Err(m) -> return Web.errorResponse(Web.badRequest(m))
    }
    return jsonStringResp(CloudAgents.FreezeHandlers.unfreezeHandler(decoded))
  }
}

record RouteFreezeStatus {
}

impl Web.Handler for RouteFreezeStatus {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.FreezeHandlers.statusHandler())
  }
}

// ─── CloudAgents.Orgs routes (orgs.l) ───────────────────────────────────────
record RouteListOrgs {
}

impl Web.Handler for RouteListOrgs {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Orgs.listOrgsHandler())
  }
}

record RouteCreateOrg {
}

impl Web.Handler for RouteCreateOrg {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Orgs.CreateOrgRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.Orgs.createOrgHandler(decoded))
  }
}

record RouteListOrgMembers {
}

impl Web.Handler for RouteListOrgMembers {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Orgs.listMembersHandler(pparam(req, "oid")))
  }
}

record RouteSetOrgMemberRole {
}

impl Web.Handler for RouteSetOrgMemberRole {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Orgs.SetRoleRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.Orgs.setRoleHandler(pparam(req, "oid"), pparam(req, "uid"), decoded))
  }
}

record RouteRemoveOrgMember {
}

impl Web.Handler for RouteRemoveOrgMember {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Orgs.removeMemberHandler(pparam(req, "oid"), pparam(req, "uid")))
  }
}

record RouteListOrgInvitations {
}

impl Web.Handler for RouteListOrgInvitations {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Orgs.listInvitationsHandler(pparam(req, "oid")))
  }
}

record RouteCreateOrgInvitation {
}

impl Web.Handler for RouteCreateOrgInvitation {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Orgs.CreateInvitationRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.Orgs.createInvitationHandler(pparam(req, "oid"), decoded))
  }
}

record RouteRevokeOrgInvitation {
}

impl Web.Handler for RouteRevokeOrgInvitation {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Orgs.revokeInvitationHandler(pparam(req, "oid"), pparam(req, "iid")))
  }
}

record RouteGetIngressKey {
}

impl Web.Handler for RouteGetIngressKey {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Orgs.getIngressKeyHandler(pparam(req, "oid")))
  }
}

record RouteSetIngressKey {
}

impl Web.Handler for RouteSetIngressKey {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Orgs.SetIngressKeyRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.Orgs.setIngressKeyHandler(pparam(req, "oid"), decoded))
  }
}

record RouteClearIngressKey {
}

impl Web.Handler for RouteClearIngressKey {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Orgs.clearIngressKeyHandler(pparam(req, "oid")))
  }
}

record RouteGetPlatformMintKey {
}

impl Web.Handler for RouteGetPlatformMintKey {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Orgs.getPlatformMintKeyHandler(pparam(req, "oid")))
  }
}

record RouteSetPlatformMintKey {
}

impl Web.Handler for RouteSetPlatformMintKey {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Orgs.SetPlatformMintKeyRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.Orgs.setPlatformMintKeyHandler(pparam(req, "oid"), decoded))
  }
}

record RouteClearPlatformMintKey {
}

impl Web.Handler for RouteClearPlatformMintKey {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Orgs.clearPlatformMintKeyHandler(pparam(req, "oid")))
  }
}

record RouteGetGraphIngestToken {
}

impl Web.Handler for RouteGetGraphIngestToken {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Orgs.getGraphIngestTokenHandler(pparam(req, "oid")))
  }
}

record RouteSetGraphIngestToken {
}

impl Web.Handler for RouteSetGraphIngestToken {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Orgs.SetGraphIngestTokenRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.Orgs.setGraphIngestTokenHandler(pparam(req, "oid"), decoded))
  }
}

record RouteClearGraphIngestToken {
}

impl Web.Handler for RouteClearGraphIngestToken {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Orgs.clearGraphIngestTokenHandler(pparam(req, "oid")))
  }
}

record RouteGetGithubApp {
}

impl Web.Handler for RouteGetGithubApp {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Orgs.getGithubAppHandler(pparam(req, "oid")))
  }
}

record RouteSetGithubApp {
}

impl Web.Handler for RouteSetGithubApp {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Orgs.SetGithubAppRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.Orgs.setGithubAppHandler(pparam(req, "oid"), decoded))
  }
}

record RouteGetMyGithubApp {
}

impl Web.Handler for RouteGetMyGithubApp {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Orgs.getMyGithubAppHandler())
  }
}

record RouteSetMyGithubApp {
}

impl Web.Handler for RouteSetMyGithubApp {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Orgs.SetGithubAppRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.Orgs.setMyGithubAppHandler(decoded))
  }
}

record RouteClearMyGithubApp {
}

impl Web.Handler for RouteClearMyGithubApp {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Orgs.clearMyGithubAppHandler())
  }
}

record RouteClearGithubApp {
}

impl Web.Handler for RouteClearGithubApp {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Orgs.clearGithubAppHandler(pparam(req, "oid")))
  }
}

record RouteAcceptInvitation {
}

impl Web.Handler for RouteAcceptInvitation {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Orgs.AcceptInvitationRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.Orgs.acceptInvitationHandler(decoded))
  }
}

record RouteConnectGitHubOrg {
}

impl Web.Handler for RouteConnectGitHubOrg {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.OrgSync.ConnectGitHubOrgRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.OrgSync.connectGitHubOrgHandler(decoded))
  }
}

record RouteMembershipSync {
}

impl Web.Handler for RouteMembershipSync {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.OrgSync.membershipSyncHandler())
  }
}

// ─── CloudAgents.Credentials routes (credentials.l) ─────────────────────────
record RouteListCredentials {
}

impl Web.Handler for RouteListCredentials {
  func handle(req: in Web.Request): Web.Response {
    return credentialNameListResp(CloudAgents.Credentials.listCredentialsHandler())
  }
}

record RoutePutCredential {
}

impl Web.Handler for RoutePutCredential {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match PutCredentialRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return unitResp(CloudAgents.Credentials.putCredentialHandler(decoded))
  }
}

record RouteDeleteCredential {
}

impl Web.Handler for RouteDeleteCredential {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Credentials.deleteCredentialHandler(pparam(req, "name")))
  }
}

// ─── CloudAgents.Profiles routes (profiles.l) ───────────────────────────────
record RouteListProfiles {
}

impl Web.Handler for RouteListProfiles {
  func handle(req: in Web.Request): Web.Response {
    return profileListResp(CloudAgents.Profiles.listProfilesHandler())
  }
}

record RouteAddProfile {
}

impl Web.Handler for RouteAddProfile {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match SaveProfileRequest.fromJson(CloudAgents.Profiles.patchMissingToolFields(req.body)) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return profileResp(CloudAgents.Profiles.addProfileHandler(decoded))
  }
}

record RouteUpdateProfile {
}

impl Web.Handler for RouteUpdateProfile {
  func handle(req: in Web.Request): Web.Response {
    val pid = pparam(req, "pid")
    val decoded = match SaveProfileRequest.fromJson(CloudAgents.Profiles.patchMissingToolFields(req.body)) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    // An older frontend omits the runner settings; keep the stored values then.
    return profileResp(
      CloudAgents.Profiles.updateProfileHandlerWith(
        pid,
        decoded,
        CloudAgents.Profiles.bodyHasField(req.body, "setupScript"),
        CloudAgents.Profiles.bodyHasField(req.body, "delegateAllow")
      )
    )
  }
}

record RouteGetDetectCancel {
}

impl Web.Handler for RouteGetDetectCancel {
  func handle(req: in Web.Request): Web.Response {
    return match CloudAgents.Profiles.getDetectCancel(pparam(req, "pid")) {
      case Ok(body) -> jsonResp(200, body)
      case Err(e) -> Web.errorResponse(e)
    }
  }
}

record RouteSetDetectCancel {
}

impl Web.Handler for RouteSetDetectCancel {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match DetectCancelRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return match CloudAgents.Profiles.setDetectCancel(pparam(req, "pid"), decoded) {
      case Ok(body) -> jsonResp(200, body)
      case Err(e) -> Web.errorResponse(e)
    }
  }
}

record RouteDeleteProfile {
}

impl Web.Handler for RouteDeleteProfile {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Profiles.deleteProfileHandler(pparam(req, "pid")))
  }
}

// ─── CloudAgents.Library routes (library.l) ─────────────────────────────────
record RouteListSkills {
}

impl Web.Handler for RouteListSkills {
  func handle(req: in Web.Request): Web.Response {
    return skillListResp(CloudAgents.Library.listSkillsHandler())
  }
}

record RouteAddSkill {
}

impl Web.Handler for RouteAddSkill {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match SaveSkillRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return skillResp(CloudAgents.Library.addSkillHandler(decoded))
  }
}

record RouteUpdateSkill {
}

impl Web.Handler for RouteUpdateSkill {
  func handle(req: in Web.Request): Web.Response {
    val sid = pparam(req, "sid")
    val decoded = match SaveSkillRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return skillResp(CloudAgents.Library.updateSkillHandler(sid, decoded))
  }
}

record RouteDeleteSkill {
}

impl Web.Handler for RouteDeleteSkill {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Library.deleteSkillHandler(pparam(req, "sid")))
  }
}

record RouteListSubagents {
}

impl Web.Handler for RouteListSubagents {
  func handle(req: in Web.Request): Web.Response {
    return subagentListResp(CloudAgents.Library.listSubagentsHandler())
  }
}

record RouteAddSubagent {
}

impl Web.Handler for RouteAddSubagent {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match SaveSubagentRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return subagentResp(CloudAgents.Library.addSubagentHandler(decoded))
  }
}

record RouteUpdateSubagent {
}

impl Web.Handler for RouteUpdateSubagent {
  func handle(req: in Web.Request): Web.Response {
    val aid = pparam(req, "aid")
    val decoded = match SaveSubagentRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return subagentResp(CloudAgents.Library.updateSubagentHandler(aid, decoded))
  }
}

record RouteDeleteSubagent {
}

impl Web.Handler for RouteDeleteSubagent {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Library.deleteSubagentHandler(pparam(req, "aid")))
  }
}

record RouteListMcpServers {
}

impl Web.Handler for RouteListMcpServers {
  func handle(req: in Web.Request): Web.Response {
    return mcpServerListResp(CloudAgents.Library.listMcpServersHandler())
  }
}

record RouteAddMcpServer {
}

impl Web.Handler for RouteAddMcpServer {
  func handle(req: in Web.Request): Web.Response {
    val patched = CloudAgents.Library.patchMissingMcpServerHeaders(
      CloudAgents.Library.patchMissingMcpServerEnabled(req.body)
    )
    val decoded = match SaveMcpServerRequest.fromJson(patched) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return mcpServerResp(CloudAgents.Library.addMcpServerHandler(decoded))
  }
}

record RouteUpdateMcpServer {
}

impl Web.Handler for RouteUpdateMcpServer {
  func handle(req: in Web.Request): Web.Response {
    val mid = pparam(req, "mid")
    val patched = CloudAgents.Library.patchMissingMcpServerHeadersForUpdate(
      CloudAgents.Library.patchMissingMcpServerEnabledForUpdate(req.body, mid),
      mid
    )
    val decoded = match SaveMcpServerRequest.fromJson(patched) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return mcpServerResp(CloudAgents.Library.updateMcpServerHandler(mid, decoded))
  }
}

record RouteDeleteMcpServer {
}

impl Web.Handler for RouteDeleteMcpServer {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Library.deleteMcpServerHandler(pparam(req, "mid")))
  }
}

// ─── CloudAgents.Webhooks routes (webhooks.l) ───────────────────────────────
record RouteRegisterWebhook {
}

impl Web.Handler for RouteRegisterWebhook {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match RegisterWebhookRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return webhookResp(CloudAgents.Webhooks.registerWebhookHandler(decoded))
  }
}

record RouteListWebhooks {
}

impl Web.Handler for RouteListWebhooks {
  func handle(req: in Web.Request): Web.Response {
    return webhookListResp(CloudAgents.Webhooks.listWebhooksHandler())
  }
}

record RouteDeleteWebhook {
}

impl Web.Handler for RouteDeleteWebhook {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Webhooks.deleteWebhookHandler(pparam(req, "id")))
  }
}

record RoutePendingWebhookEvents {
}

impl Web.Handler for RoutePendingWebhookEvents {
  func handle(req: in Web.Request): Web.Response {
    return webhookEventListResp(CloudAgents.Webhooks.pendingWebhookEventsHandler())
  }
}

record RouteMarkWebhookDelivered {
}

impl Web.Handler for RouteMarkWebhookDelivered {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Webhooks.markWebhookDeliveredHandler(pparam(req, "id")))
  }
}

// ─── CloudAgents.Callbacks routes (callbacks.l) ─────────────────────────────
//
// docs/phase6-mcp-callbacks.md. Create/poll routes are container-originated
// (callback-bearer-token authenticated, exempt from AuthMiddleware's normal
// check — see CloudAgents.Auth.isContainerCallbackRoute above); the
// `.../answer` routes are user-originated and flow through normal auth like
// every other route in this file.
func callbackAuthHeader(req: in Web.Request): String {
  return match Web.header(req, "Authorization") { case Some(h) -> h; case None -> "" }
}

record RouteCreatePermissionRequest {
}

impl Web.Handler for RouteCreatePermissionRequest {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val decoded = match CreatePermissionRequestRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return createPermissionRequestResp(
      CloudAgents.Callbacks.createPermissionRequestHandler(id, callbackAuthHeader(req), decoded)
    )
  }
}

record RouteGetPermissionRequest {
}

impl Web.Handler for RouteGetPermissionRequest {
  func handle(req: in Web.Request): Web.Response {
    return permissionDecisionResp(
      CloudAgents.Callbacks.getPermissionRequestHandler(
        pparam(req, "id"),
        pparam(req, "rid"),
        callbackAuthHeader(req)
      )
    )
  }
}

record RouteAnswerPermissionRequest {
}

impl Web.Handler for RouteAnswerPermissionRequest {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val rid = pparam(req, "rid")
    val decoded = match AnswerPermissionRequestRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return unitResp(CloudAgents.Callbacks.answerPermissionRequestHandler(id, rid, decoded))
  }
}

record RouteCreateUserQuestion {
}

impl Web.Handler for RouteCreateUserQuestion {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val decoded = match CreateUserQuestionRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return createUserQuestionResp(CloudAgents.Callbacks.createUserQuestionHandler(id, callbackAuthHeader(req), decoded))
  }
}

record RouteGetUserQuestion {
}

impl Web.Handler for RouteGetUserQuestion {
  func handle(req: in Web.Request): Web.Response {
    return userQuestionAnswerResp(
      CloudAgents.Callbacks.getUserQuestionHandler(pparam(req, "id"), pparam(req, "rid"), callbackAuthHeader(req))
    )
  }
}

record RouteAnswerUserQuestion {
}

impl Web.Handler for RouteAnswerUserQuestion {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val rid = pparam(req, "rid")
    val decoded = match AnswerUserQuestionRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return unitResp(CloudAgents.Callbacks.answerUserQuestionHandler(id, rid, decoded))
  }
}

record RouteReportProgress {
}

impl Web.Handler for RouteReportProgress {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val decoded = match ReportProgressRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return unitResp(CloudAgents.Callbacks.reportProgressHandler(id, callbackAuthHeader(req), decoded))
  }
}

record RouteGithubToken {
}

impl Web.Handler for RouteGithubToken {
  func handle(req: in Web.Request): Web.Response {
    return match CloudAgents.Callbacks.renewGithubTokenHandler(pparam(req, "id"), callbackAuthHeader(req)) {
      case Ok(body) -> Web.withResponseHeader(jsonResp(200, body), "Cache-Control", "no-store")
      case Err(e) -> refusalResponse(e)
    }
  }
}

// ─── Phase 6 §7 v2 tools: request_secret / report_artifact routes
// (callbacks.l) ────────────────────────────────────────────────────────────────
record RouteCreateSecretRequest {
}

impl Web.Handler for RouteCreateSecretRequest {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val decoded = match CreateSecretRequestRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return createSecretRequestResp(CloudAgents.Callbacks.createSecretRequestHandler(id, callbackAuthHeader(req), decoded))
  }
}

record RouteGetSecretRequest {
}

impl Web.Handler for RouteGetSecretRequest {
  func handle(req: in Web.Request): Web.Response {
    return secretDecisionResp(
      CloudAgents.Callbacks.getSecretRequestHandler(pparam(req, "id"), pparam(req, "rid"), callbackAuthHeader(req))
    )
  }
}

record RouteAnswerSecretRequest {
}

impl Web.Handler for RouteAnswerSecretRequest {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val rid = pparam(req, "rid")
    val decoded = match AnswerSecretRequestRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return unitResp(CloudAgents.Callbacks.answerSecretRequestHandler(id, rid, decoded))
  }
}

// ─── Session ledger (src/handlers/ledger.l, docs/session-ledger.md) ──────────
pub func ledgerJsonResp(r: in Result[String, Web.ApiError]): Web.Response {
  return match r { case Ok(s) -> jsonResp(200, s); case Err(e) -> Web.errorResponse(e) }
}

func ledgerEnvelopeJson(r: in Result[LedgerToolEnvelope, Web.ApiError]): Result[String, Web.ApiError] {
  return match r { case Ok(v) -> Ok(value = v.toJson()); case Err(e) -> Err(error = e) }
}

func ledgerSnapshotJson(
  r: in Result[CloudAgents.Ledger.Service.LedgerSnapshot, Web.ApiError]
): Result[String, Web.ApiError] {
  return match r { case Ok(v) -> Ok(value = v.toJson()); case Err(e) -> Err(error = e) }
}

func ledgerEntryDetailJson(
  r: in Result[CloudAgents.Ledger.Service.EntryDetail, Web.ApiError]
): Result[String, Web.ApiError] {
  return match r { case Ok(v) -> Ok(value = v.toJson()); case Err(e) -> Err(error = e) }
}

func ledgerFeedbackJson(r: in Result[CloudAgents.Ledger.Model.Feedback, Web.ApiError]): Result[String, Web.ApiError] {
  return match r { case Ok(v) -> Ok(value = v.toJson()); case Err(e) -> Err(error = e) }
}

func ledgerRegisterJson(
  r: in Result[CloudAgents.Ledger.Service.RegisterReply, Web.ApiError]
): Result[String, Web.ApiError] {
  return match r { case Ok(v) -> Ok(value = v.toJson()); case Err(e) -> Err(error = e) }
}

func ledgerItemJson(r: in Result[CloudAgents.Ledger.Model.WorkItem, Web.ApiError]): Result[String, Web.ApiError] {
  return match r { case Ok(v) -> Ok(value = v.toJson()); case Err(e) -> Err(error = e) }
}

func ledgerInboxJson(r: in Result[CloudAgents.Ledger.Service.InboxView, Web.ApiError]): Result[String, Web.ApiError] {
  return match r { case Ok(v) -> Ok(value = v.toJson()); case Err(e) -> Err(error = e) }
}

record RouteLedgerCallback {
}

impl Web.Handler for RouteLedgerCallback {
  func handle(req: in Web.Request): Web.Response {
    return ledgerJsonResp(
      ledgerEnvelopeJson(
        CloudAgents.LedgerHandlers.ledgerCallbackHandler(
          pparam(req, "id"),
          pparam(req, "op"),
          callbackAuthHeader(req),
          req.body
        )
      )
    )
  }
}

record RouteSpaceCallback {
}

// Agent-side feature-space tools (src/handlers/space_callbacks.l): the same
// session-callback-token auth and {ok, error, reply} envelope as the ledger.
impl Web.Handler for RouteSpaceCallback {
  func handle(req: in Web.Request): Web.Response {
    return ledgerJsonResp(
      ledgerEnvelopeJson(
        CloudAgents.SpaceCallbacks.spaceCallbackHandler(
          pparam(req, "id"),
          pparam(req, "op"),
          callbackAuthHeader(req),
          req.body
        )
      )
    )
  }
}

// Feature spaces (part 1): spaces, members and attached sessions. Every
// response is JSON text built by the handler; a non-member always gets 404.
record RouteCreateSpace {
}

impl Web.Handler for RouteCreateSpace {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Spaces.CreateSpaceRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.Spaces.createSpaceHandler(decoded))
  }
}

record RouteListSpaces {
}

impl Web.Handler for RouteListSpaces {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Spaces.listSpacesHandler())
  }
}

record RouteGetSpace {
}

impl Web.Handler for RouteGetSpace {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Spaces.getSpaceHandler(pparam(req, "id")))
  }
}

record RouteAddSpaceMember {
}

impl Web.Handler for RouteAddSpaceMember {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Spaces.AddMemberRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.Spaces.addMemberHandler(pparam(req, "id"), decoded))
  }
}

record RouteRemoveSpaceMember {
}

impl Web.Handler for RouteRemoveSpaceMember {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Spaces.removeSpaceMemberHandler(pparam(req, "id"), pparam(req, "userId")))
  }
}

record RouteSetSpaceMemberRole {
}

impl Web.Handler for RouteSetSpaceMemberRole {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Spaces.SetMemberRoleRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.Spaces.setSpaceMemberRoleHandler(pparam(req, "id"), pparam(req, "userId"), decoded))
  }
}

record RouteSetSpaceStatus {
}

impl Web.Handler for RouteSetSpaceStatus {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Spaces.SetSpaceStatusRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.Spaces.setSpaceStatusHandler(pparam(req, "id"), decoded))
  }
}

record RouteAttachSpaceSession {
}

impl Web.Handler for RouteAttachSpaceSession {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Spaces.AttachSessionRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.Spaces.attachSessionHandler(pparam(req, "id"), decoded))
  }
}

record RouteListSpaceSessions {
}

impl Web.Handler for RouteListSpaceSessions {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Spaces.listSpaceSessionsHandler(pparam(req, "id")))
  }
}

record RouteSaveSpacePlan {
}

impl Web.Handler for RouteSaveSpacePlan {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Spaces.SavePlanRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.Spaces.savePlanDraftHandler(pparam(req, "id"), decoded))
  }
}

record RouteApproveSpacePlan {
}

impl Web.Handler for RouteApproveSpacePlan {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Spaces.approvePlanHandler(pparam(req, "id"), pparam(req, "version")))
  }
}

record RouteGetSpacePlan {
}

impl Web.Handler for RouteGetSpacePlan {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Spaces.getPlanHandler(pparam(req, "id")))
  }
}

record RouteGetSpaceContract {
}

impl Web.Handler for RouteGetSpaceContract {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Spaces.getContractHandler(pparam(req, "id")))
  }
}

record RouteListSpaceProposals {
}

impl Web.Handler for RouteListSpaceProposals {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Spaces.listProposalsHandler(pparam(req, "id"), qparam(req, "status")))
  }
}

record RouteDecideSpaceProposal {
}

impl Web.Handler for RouteDecideSpaceProposal {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Spaces.DecideProposalRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.Spaces.decideProposalHandler(pparam(req, "id"), pparam(req, "pid"), decoded))
  }
}

record RouteWithdrawSpaceProposal {
}

impl Web.Handler for RouteWithdrawSpaceProposal {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Spaces.withdrawProposalHandler(pparam(req, "id"), pparam(req, "pid")))
  }
}

record RouteSpaceNeedsYou {
}

impl Web.Handler for RouteSpaceNeedsYou {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Spaces.needsYouHandler(pparam(req, "id")))
  }
}

record RouteSpaceMessages {
}

impl Web.Handler for RouteSpaceMessages {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Spaces.spaceMessagesHandler(pparam(req, "id"), pparam(req, "sid")))
  }
}

// Pause is two steps: the space handler does the owner/membership checks and sets
// the cancel marker (sync, testable); only when it says a run was active does the
// route call the Docker half (CloudAgents.Handlers.stopPausedRun), which a handler
// package cannot import. A pause of a session that is not running stops nothing.
record RoutePauseSpaceSession {
}

impl Web.Handler for RoutePauseSpaceSession {
  func handle(req: in Web.Request): Web.Response {
    val sid = pparam(req, "sid")
    val marked = CloudAgents.Spaces.pauseSessionMarker(pparam(req, "id"), sid)
    match marked {
      case Err(e) -> return Web.errorResponse(e)
      case Ok(false) -> return jsonResp(200, CloudAgents.Spaces.pauseAnswerJson(sid, false))
      case Ok(true) -> {
        match CloudAgents.Handlers.stopPausedRun(sid) {
          case Err(e) -> return Web.errorResponse(e)
          case Ok(_) -> return jsonResp(200, CloudAgents.Spaces.pauseAnswerJson(sid, true))
        }
      }
    }
  }
}

record RouteRedirectSpaceSession {
}

impl Web.Handler for RouteRedirectSpaceSession {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Spaces.RedirectRequest.fromJson(req.body) {
      case Ok(r) -> r
      case Err(_) -> return badBody()
    }
    return jsonStringResp(CloudAgents.Spaces.redirectSessionHandler(pparam(req, "id"), pparam(req, "sid"), decoded))
  }
}

record RouteGetLedger {
}

impl Web.Handler for RouteGetLedger {
  func handle(req: in Web.Request): Web.Response {
    return ledgerJsonResp(
      ledgerSnapshotJson(CloudAgents.LedgerHandlers.getLedgerHandler(pparam(req, "id"), qparam(req, "after")))
    )
  }
}

record RouteGetLedgerEntry {
}

impl Web.Handler for RouteGetLedgerEntry {
  func handle(req: in Web.Request): Web.Response {
    return ledgerJsonResp(
      ledgerEntryDetailJson(
        CloudAgents.LedgerHandlers.getLedgerEntryHandler(pparam(req, "id"), pparam(req, "eid"))
      )
    )
  }
}

record RouteReviewLedgerEntry {
}

impl Web.Handler for RouteReviewLedgerEntry {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.LedgerHandlers.decodeReviewBody(req.body) {
      case Some(d) -> d
      case None -> return badBody()
    }
    return ledgerJsonResp(
      ledgerFeedbackJson(
        CloudAgents.LedgerHandlers.reviewLedgerEntryHandler(pparam(req, "id"), pparam(req, "eid"), decoded)
      )
    )
  }
}

record RouteLedgerFeedback {
}

impl Web.Handler for RouteLedgerFeedback {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.LedgerHandlers.decodeFeedbackBody(req.body) {
      case Some(d) -> d
      case None -> return badBody()
    }
    return ledgerJsonResp(
      ledgerFeedbackJson(CloudAgents.LedgerHandlers.ledgerFeedbackHandler(pparam(req, "id"), decoded))
    )
  }
}

record RouteAddLedgerItems {
}

impl Web.Handler for RouteAddLedgerItems {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.LedgerHandlers.decodeAddItemsBody(req.body) {
      case Some(d) -> d
      case None -> return badBody()
    }
    return ledgerJsonResp(
      ledgerRegisterJson(CloudAgents.LedgerHandlers.addLedgerItemsHandler(pparam(req, "id"), decoded))
    )
  }
}

record RouteLedgerItemState {
}

impl Web.Handler for RouteLedgerItemState {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.LedgerHandlers.decodeItemStateBody(req.body) {
      case Some(d) -> d
      case None -> return badBody()
    }
    return ledgerJsonResp(ledgerItemJson(CloudAgents.LedgerHandlers.ledgerItemStateHandler(pparam(req, "id"), decoded)))
  }
}

record RouteLedgerSync {
}

impl Web.Handler for RouteLedgerSync {
  func handle(req: in Web.Request): Web.Response {
    return ledgerJsonResp(CloudAgents.LedgerHandlers.ledgerSyncHandler())
  }
}

// ─── Ledger observer (src/handlers/observer.l, docs/session-ledger.md §10) ───
record RouteObserverCallback {
}

impl Web.Handler for RouteObserverCallback {
  func handle(req: in Web.Request): Web.Response {
    return ledgerJsonResp(
      ledgerEnvelopeJson(
        CloudAgents.ObserverHandlers.observerCallbackHandler(
          pparam(req, "id"),
          pparam(req, "op"),
          callbackAuthHeader(req),
          req.body,
          CloudAgents.ObserverDocker.dockerObserverRunner()
        )
      )
    )
  }
}

func observerSettingsJson(
  r: in Result[CloudAgents.Ledger.ObserverPolicy.ObserverSettings, Web.ApiError]
): Result[String, Web.ApiError] {
  return match r { case Ok(v) -> Ok(value = v.toJson()); case Err(e) -> Err(error = e) }
}

record RouteGetObserverSettings {
}

impl Web.Handler for RouteGetObserverSettings {
  func handle(req: in Web.Request): Web.Response {
    return ledgerJsonResp(
      observerSettingsJson(CloudAgents.ObserverHandlers.getObserverSettingsHandler(pparam(req, "pid")))
    )
  }
}

record RouteSaveObserverSettings {
}

impl Web.Handler for RouteSaveObserverSettings {
  func handle(req: in Web.Request): Web.Response {
    return ledgerJsonResp(
      observerSettingsJson(CloudAgents.ObserverHandlers.saveObserverSettingsHandler(pparam(req, "pid"), req.body))
    )
  }
}

record RouteObserveNow {
}

impl Web.Handler for RouteObserveNow {
  func handle(req: in Web.Request): Web.Response {
    val r = CloudAgents.ObserverHandlers.observeNowHandler(pparam(req, "id"))
    return ledgerJsonResp(match r { case Ok(v) -> Ok(value = v.toJson()); case Err(e) -> Err(error = e) })
  }
}

record RouteObserverStatus {
}

impl Web.Handler for RouteObserverStatus {
  func handle(req: in Web.Request): Web.Response {
    val r = CloudAgents.ObserverHandlers.observerStatusHandler(pparam(req, "id"))
    return ledgerJsonResp(match r { case Ok(v) -> Ok(value = v.toJson()); case Err(e) -> Err(error = e) })
  }
}

record RouteObserverMaintenance {
}

impl Web.Handler for RouteObserverMaintenance {
  func handle(req: in Web.Request): Web.Response {
    val r = CloudAgents.ObserverHandlers.observerMaintenanceHandler(CloudAgents.ObserverDocker.dockerObserverRunner())
    return ledgerJsonResp(match r { case Ok(v) -> Ok(value = v.toJson()); case Err(e) -> Err(error = e) })
  }
}

record RouteLedgerSessionSync {
}

impl Web.Handler for RouteLedgerSessionSync {
  func handle(req: in Web.Request): Web.Response {
    return ledgerJsonResp(CloudAgents.LedgerHandlers.ledgerSessionSyncHandler(pparam(req, "id")))
  }
}

record RouteLedgerInbox {
}

impl Web.Handler for RouteLedgerInbox {
  func handle(req: in Web.Request): Web.Response {
    return ledgerJsonResp(ledgerInboxJson(CloudAgents.LedgerHandlers.ledgerInboxHandler()))
  }
}

record RouteUploadArtifact {
}

impl Web.Handler for RouteUploadArtifact {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val decoded = match UploadArtifactRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return uploadArtifactResp(CloudAgents.Callbacks.uploadArtifactHandler(id, callbackAuthHeader(req), decoded))
  }
}

record RouteListArtifacts {
}

impl Web.Handler for RouteListArtifacts {
  func handle(req: in Web.Request): Web.Response {
    return artifactListResp(CloudAgents.Callbacks.listArtifactsHandler(pparam(req, "id")))
  }
}

record RouteDownloadArtifact {
}

impl Web.Handler for RouteDownloadArtifact {
  func handle(req: in Web.Request): Web.Response {
    return match CloudAgents.Callbacks.downloadArtifactHandler(pparam(req, "id"), pparam(req, "aid")) {
      case Ok(resp) -> resp
      case Err(e) -> Web.errorResponse(e)
    }
  }
}

// ─── Chat attachments (uploads) ─────────────────────────────────────────────
record RouteListAttachments {
}

impl Web.Handler for RouteListAttachments {
  func handle(req: in Web.Request): Web.Response {
    return attachmentListResp(CloudAgents.Handlers.listAttachmentsHandler(pparam(req, "id")))
  }
}

record RouteDownloadAttachment {
}

impl Web.Handler for RouteDownloadAttachment {
  func handle(req: in Web.Request): Web.Response {
    return match CloudAgents.Handlers.downloadAttachmentHandler(pparam(req, "id"), pparam(req, "aid")) {
      case Ok(resp) -> resp
      case Err(e) -> Web.errorResponse(e)
    }
  }
}

// ─── Phase 7 §4: repo-scoped memory (callbacks.l) ───────────────────────────
record RouteRemember {
}

impl Web.Handler for RouteRemember {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val decoded = match RememberRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return rememberResp(CloudAgents.Callbacks.rememberHandler(id, callbackAuthHeader(req), decoded))
  }
}

record RouteRecall {
}

impl Web.Handler for RouteRecall {
  func handle(req: in Web.Request): Web.Response {
    val keyFilter = Web.queryParam(req, "key")
    return memoryListResp(CloudAgents.Callbacks.recallHandler(pparam(req, "id"), callbackAuthHeader(req), keyFilter))
  }
}

record RouteListMemory {
}

impl Web.Handler for RouteListMemory {
  func handle(req: in Web.Request): Web.Response {
    return memoryListResp(CloudAgents.Callbacks.listMemoryHandler(pparam(req, "id")))
  }
}

record RouteForget {
}

impl Web.Handler for RouteForget {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val decoded = match ForgetRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return forgetResp(CloudAgents.Callbacks.forgetHandler(id, callbackAuthHeader(req), decoded))
  }
}

// ─── Phase 7 §8: repo-scoped task list (callbacks.l) ────────────────────────
record RouteCreateTask {
}

impl Web.Handler for RouteCreateTask {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val decoded = match CreateTaskRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return createTaskResp(CloudAgents.Callbacks.createTaskHandler(id, callbackAuthHeader(req), decoded))
  }
}

record RouteListTasks {
}

impl Web.Handler for RouteListTasks {
  func handle(req: in Web.Request): Web.Response {
    val statusFilter = Web.queryParam(req, "status")
    return taskListResp(CloudAgents.Callbacks.listTasksHandler(pparam(req, "id"), callbackAuthHeader(req), statusFilter))
  }
}

record RouteCompleteTask {
}

impl Web.Handler for RouteCompleteTask {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val tid = pparam(req, "tid")
    return completeTaskResp(CloudAgents.Callbacks.completeTaskHandler(id, callbackAuthHeader(req), tid))
  }
}

record RouteListSessionTasks {
}

impl Web.Handler for RouteListSessionTasks {
  func handle(req: in Web.Request): Web.Response {
    return taskListResp(CloudAgents.Callbacks.listSessionTasksHandler(pparam(req, "id")))
  }
}

// ─── Phase 7 §5: notify (callbacks.l) ───────────────────────────────────────
record RouteCreateNotification {
}

impl Web.Handler for RouteCreateNotification {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val decoded = match NotifyRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return notifyResp(CloudAgents.Callbacks.createNotificationHandler(id, callbackAuthHeader(req), decoded))
  }
}

record RouteListNotifications {
}

impl Web.Handler for RouteListNotifications {
  func handle(req: in Web.Request): Web.Response {
    return notificationListResp(CloudAgents.Callbacks.listNotificationsHandler(pparam(req, "id")))
  }
}

// ─── Phase 8: scheduled jobs (jobs.l) ───────────────────────────────────────
//
// docs/phase8-scheduling.md. User-originated CRUD + the maintenance trigger
// endpoint (auth-enforced like every other route in this file, mirroring
// reapContainers/webhooks); the /callbacks/jobs routes are container-
// originated (the schedule_job/list_jobs/update_job/cancel_job MCP tools),
// callback-bearer-token authenticated exactly like every other
// /callbacks/ route (CloudAgents.Auth.isContainerCallbackRoute).
record RouteCreateJob {
}

impl Web.Handler for RouteCreateJob {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CreateJobRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return jobSummaryResp(CloudAgents.Jobs.createJobHandler(CloudAgents.Auth.requestScope(), decoded))
  }
}

record RouteListJobs {
}

impl Web.Handler for RouteListJobs {
  func handle(req: in Web.Request): Web.Response {
    return jobListResp(CloudAgents.Jobs.listJobsHandler(CloudAgents.Auth.requestScope()))
  }
}

record RouteGetJob {
}

impl Web.Handler for RouteGetJob {
  func handle(req: in Web.Request): Web.Response {
    return jobSummaryResp(CloudAgents.Jobs.getJobHandler(CloudAgents.Auth.requestScope(), pparam(req, "jid")))
  }
}

record RouteUpdateJob {
}

impl Web.Handler for RouteUpdateJob {
  func handle(req: in Web.Request): Web.Response {
    val jid = pparam(req, "jid")
    val decoded = match UpdateJobRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return jobSummaryResp(CloudAgents.Jobs.updateJobHandler(CloudAgents.Auth.requestScope(), jid, decoded))
  }
}

record RouteDeleteJob {
}

impl Web.Handler for RouteDeleteJob {
  func handle(req: in Web.Request): Web.Response {
    return unitResp(CloudAgents.Jobs.deleteJobHandler(CloudAgents.Auth.requestScope(), pparam(req, "jid")))
  }
}

record RouteTriggerDueJobs {
}

impl Web.Handler for RouteTriggerDueJobs {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Jobs.triggerDueJobsHandler())
  }
}

record RouteDrainGraphIngestOutbox {
}

impl Web.Handler for RouteDrainGraphIngestOutbox {
  func handle(req: in Web.Request): Web.Response {
    // Reports due while the collector is down go out (as partial) from this poll.
    CloudAgents.EgressReports.flush()
    return jsonStringResp(CloudAgents.GraphIngestDrain.drainGraphIngestHandler())
  }
}

record RouteDrainHandoffPush {
}

impl Web.Handler for RouteDrainHandoffPush {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.HandoffPushDocker.drainHandler())
  }
}

record RouteEgressLines {
}

impl Web.Handler for RouteEgressLines {
  func handle(req: in Web.Request): Web.Response {
    val auth = match Web.header(req, "Authorization") { case Some(h) -> h; case None -> "" }
    val response = CloudAgents.EgressCollectorHandlers.handle(auth, req.body)
    // The collector posts every few seconds, which is what makes reports due.
    if CloudAgents.EgressCollectorHandlers.authorised(auth, envText("CLOUD_AGENTS_EGRESS_COLLECTOR_TOKEN")) {
      CloudAgents.EgressReports.flush()
    }
    return response
  }
}

record RoutePruneSecurityEvents {
}

impl Web.Handler for RoutePruneSecurityEvents {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.SecurityEvents.pruneHandler())
  }
}

record RouteScheduleJobCallback {
}

impl Web.Handler for RouteScheduleJobCallback {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val decoded = match ScheduleJobCallbackRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return scheduleJobCallbackResp(CloudAgents.Jobs.scheduleJobCallbackHandler(id, callbackAuthHeader(req), decoded))
  }
}

record RouteListJobsCallback {
}

impl Web.Handler for RouteListJobsCallback {
  func handle(req: in Web.Request): Web.Response {
    return jobListResp(CloudAgents.Jobs.listJobsCallbackHandler(pparam(req, "id"), callbackAuthHeader(req)))
  }
}

record RouteUpdateJobCallback {
}

impl Web.Handler for RouteUpdateJobCallback {
  func handle(req: in Web.Request): Web.Response {
    val id = pparam(req, "id")
    val jid = pparam(req, "jid")
    val decoded = match UpdateJobRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return jobSummaryResp(CloudAgents.Jobs.updateJobCallbackHandler(id, jid, callbackAuthHeader(req), decoded))
  }
}

record RouteCancelJobCallback {
}

impl Web.Handler for RouteCancelJobCallback {
  func handle(req: in Web.Request): Web.Response {
    return jobSummaryResp(
      CloudAgents.Jobs.cancelJobCallbackHandler(pparam(req, "id"), pparam(req, "jid"), callbackAuthHeader(req))
    )
  }
}

// ─── Session highlights (highlights.l) ──────────────────────────────────────
record RouteListHighlights {
}

impl Web.Handler for RouteListHighlights {
  func handle(req: in Web.Request): Web.Response {
    return highlightListResp(CloudAgents.Highlights.listHighlightsHandler(pparam(req, "id")))
  }
}

record RouteRefreshHighlights {
}

impl Web.Handler for RouteRefreshHighlights {
  func handle(req: in Web.Request): Web.Response {
    return refreshHighlightsResp(CloudAgents.Highlights.refreshHighlightsHandler(pparam(req, "id")))
  }
}

// ─── Workspace inspector routes (handlers/workspace.l) ──────────────────────
//
// All three handlers hand-build their JSON (CloudAgents.Workspace's
// jsonEscape-based assemblers) and return Result[String, Web.ApiError], so
// they all share the existing jsonStringResp passthrough.
record RouteWorkspaceDiff {
}

impl Web.Handler for RouteWorkspaceDiff {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.WorkspaceHandlers.getWorkspaceDiffHandler(pparam(req, "id")))
  }
}

record RouteWorkspaceFiles {
}

impl Web.Handler for RouteWorkspaceFiles {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.WorkspaceHandlers.listWorkspaceFilesHandler(pparam(req, "id")))
  }
}

record RouteWorkspaceFile {
}

impl Web.Handler for RouteWorkspaceFile {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.WorkspaceHandlers.getWorkspaceFileHandler(pparam(req, "id"), qparam(req, "path")))
  }
}

record RouteListPendingCallbacks {
}

impl Web.Handler for RouteListPendingCallbacks {
  func handle(req: in Web.Request): Web.Response {
    return pendingCallbacksResp(CloudAgents.Callbacks.listPendingCallbacksHandler(pparam(req, "id")))
  }
}

// ─── Phase 7 §6: repo-scoped artifacts (callbacks.l) ────────────────────────
//
// repoKey (host/owner/repo) contains literal '/' characters, so it is a
// query parameter rather than a path segment — Lyric.Web's `{name}` path
// params match a single segment only (its `{*name}` catch-all must be the
// FINAL segment, which doesn't fit "…/artifacts" following it). See
// docs/phase7-autonomy.md §6.
record RouteListRepoArtifacts {
}

impl Web.Handler for RouteListRepoArtifacts {
  func handle(req: in Web.Request): Web.Response {
    return artifactListResp(CloudAgents.Callbacks.listRepoArtifactsHandler(qparam(req, "repoKey")))
  }
}

/// Session-independent download for a repo-scoped artifact (#619): `aid` is
/// a single path segment (no '/' characters), so unlike the repoKey-scoped
/// listing route above, a plain `{aid}` path param is fine here.
record RouteDownloadRepoArtifact {
}

impl Web.Handler for RouteDownloadRepoArtifact {
  func handle(req: in Web.Request): Web.Response {
    return match CloudAgents.Callbacks.downloadRepoArtifactHandler(pparam(req, "aid")) {
      case Ok(resp) -> resp
      case Err(e) -> Web.errorResponse(e)
    }
  }
}

// ─── CloudAgents.Proxy routes (proxy.l) ─────────────────────────────────────
//
// Server-side provider proxies (ADR-006): every handler returns a complete
// passthrough JSON body as a String, so all five map through jsonStringResp.
record RouteProxyGithubRepos {
}

impl Web.Handler for RouteProxyGithubRepos {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Proxy.githubReposHandler(pparam(req, "page")))
  }
}

record RouteProxyGithubRepo {
}

impl Web.Handler for RouteProxyGithubRepo {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Proxy.githubRepoHandler(pparam(req, "owner"), pparam(req, "repo")))
  }
}

record RouteProxyGithubPulls {
}

impl Web.Handler for RouteProxyGithubPulls {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(
      CloudAgents.Proxy.githubPullsHandler(pparam(req, "owner"), pparam(req, "repo"), pparam(req, "branch"))
    )
  }
}

// The query forms carry a branch with a '/' (feature/x), which the path-segment
// forms above cannot: `?branch=` for pulls, `?ref=` for checks. Same handlers, same
// validation, same allowlist.
record RouteProxyGithubPullsQuery {
}

impl Web.Handler for RouteProxyGithubPullsQuery {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(
      CloudAgents.Proxy.githubPullsHandler(pparam(req, "owner"), pparam(req, "repo"), qparam(req, "branch"))
    )
  }
}

record RouteProxyGithubChecksQuery {
}

impl Web.Handler for RouteProxyGithubChecksQuery {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(
      CloudAgents.Proxy.githubChecksHandler(pparam(req, "owner"), pparam(req, "repo"), qparam(req, "ref"))
    )
  }
}

record RouteProxyGithubChecks {
}

impl Web.Handler for RouteProxyGithubChecks {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(
      CloudAgents.Proxy.githubChecksHandler(pparam(req, "owner"), pparam(req, "repo"), pparam(req, "branch"))
    )
  }
}

record RouteProxyModels {
}

impl Web.Handler for RouteProxyModels {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.Proxy.modelsHandler(pparam(req, "harness")))
  }
}

record RouteProxyValidateKey {
}

impl Web.Handler for RouteProxyValidateKey {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Proxy.ValidateKeyRequest.fromJson(req.body) {
      case Ok(d) -> d
      case Err(_) -> return badBody()
    }
    match CloudAgents.Proxy.validateKeyHandler(decoded.provider, decoded.key) {
      case Ok(body) -> {
        val escaped = CloudAgents.SessionStore.jsonEscapeField(body)
        return jsonResp(200, "{\"provider\":\"" + decoded.provider + "\",\"body\":\"" + escaped + "\"}")
      }
      case Err(e) -> return Web.errorResponse(e)
    }
  }
}

// GET /api/harnesses (#523): which harnesses have a runner image on this
// deployment. Always succeeds — no Result to unwrap, unlike the other Proxy
// routes above.
record RouteHarnesses {
}

impl Web.Handler for RouteHarnesses {
  func handle(req: in Web.Request): Web.Response {
    return jsonResp(200, CloudAgents.Proxy.harnessesHandler())
  }
}

// ─── CloudAgents.OAuth routes (oauth.l) ─────────────────────────────────────
record RouteOAuthConfig {
}

impl Web.Handler for RouteOAuthConfig {
  func handle(req: in Web.Request): Web.Response {
    return jsonResp(200, CloudAgents.OAuth.configJson())
  }
}

record RouteOAuthExchange {
}

impl Web.Handler for RouteOAuthExchange {
  func handle(req: in Web.Request): Web.Response {
    // Before the body is even parsed: a cross-site form must not reach the exchange
    // (login CSRF: it would sign the victim in as the attacker; docs/browser-sessions.md).
    CloudAgents.Auth.setRequestMeta(headerOf(req, "X-Forwarded-For"), headerOf(req, "User-Agent"))
    match CloudAgents.WebSessionHandlers.guardAuthPost(factsOf(req), true) {
      case Some(e) -> return noStore(Web.errorResponse(e))
      case None -> ()
    }
    val decoded = match ExchangeRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    // A browser session (docs/browser-sessions.md): the GitHub token stays on the
    // server; the response carries a cookie and a CSRF token, never the token.
    return match CloudAgents.WebSessionHandlers.exchange(decoded, factsOf(req)) {
      case Ok(r) -> noStore(Web.withResponseHeader(jsonResp(200, r.body), "Set-Cookie", r.setCookie))
      case Err(e) -> Web.errorResponse(e)
    }
  }
}

/// Responses that carry or mint a credential are never cached by a browser or a proxy.
func noStore(resp: in Web.Response): Web.Response {
  return Web.withResponseHeader(resp, "Cache-Control", "no-store")
}

// GET /api/auth/session: who the cookie says I am, and the CSRF token to send. Under
// the auth-exempt /api/auth/ prefix because the handler authenticates the cookie itself.
record RouteWebSession {
}

impl Web.Handler for RouteWebSession {
  func handle(req: in Web.Request): Web.Response {
    val facts = factsOf(req)
    CloudAgents.Auth.setRequestMeta(headerOf(req, "X-Forwarded-For"), headerOf(req, "User-Agent"))
    return match CloudAgents.WebSessionHandlers.currentSession(facts) {
      case Ok(body) -> noStore(jsonResp(200, body))
      case Err(e) -> noStore(Web.errorResponse(e))
    }
  }
}

// POST /api/auth/session/logout: end the session and clear the cookie.
record RouteWebSessionLogout {
}

impl Web.Handler for RouteWebSessionLogout {
  func handle(req: in Web.Request): Web.Response {
    val facts = factsOf(req)
    CloudAgents.Auth.setRequestMeta(headerOf(req, "X-Forwarded-For"), headerOf(req, "User-Agent"))
    return match CloudAgents.WebSessionHandlers.logout(facts) {
      case Ok(body) -> noStore(Web.withResponseHeader(jsonResp(200, body), "Set-Cookie", CloudAgents.WebSessionHandlers.clearCookie(facts)))
      case Err(e) -> noStore(Web.errorResponse(e))
    }
  }
}

// GET /api/sessions/{id}/credential-grants: which credentials each run received
// (docs/runner-credentials.md D5). Read-only; the owner's runs, or every member's for an
// organisation owner or admin.
// GET /api/sessions/{id}/handoff-summary: one bounded response for Rangefinder (docs/handoff-token.md
// "The hand-off summary"). Read-only; the session owner (a hand-off token or an ordinary user).
record RouteHandoffSummary {
}

impl Web.Handler for RouteHandoffSummary {
  func handle(req: in Web.Request): Web.Response {
    return noStore(jsonStringResp(CloudAgents.HandoffSummaryHandlers.handoffSummaryHandler(pparam(req, "id"))))
  }
}

record RouteCredentialGrants {
}

impl Web.Handler for RouteCredentialGrants {
  func handle(req: in Web.Request): Web.Response {
    return noStore(jsonStringResp(CloudAgents.CredentialGrantHandlers.listGrantsHandler(pparam(req, "id"))))
  }
}

record RouteGetRepoMcpTrust {
}

impl Web.Handler for RouteGetRepoMcpTrust {
  func handle(req: in Web.Request): Web.Response {
    return noStore(jsonStringResp(CloudAgents.Profiles.getRepoMcpTrustHandler(pparam(req, "pid"))))
  }
}

record RouteSetRepoMcpTrust {
}

impl Web.Handler for RouteSetRepoMcpTrust {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.Profiles.RepoMcpTrustRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return noStore(jsonStringResp(CloudAgents.Profiles.setRepoMcpTrustHandler(pparam(req, "pid"), decoded)))
  }
}

record RouteListWebSessions {
}

impl Web.Handler for RouteListWebSessions {
  func handle(req: in Web.Request): Web.Response {
    return noStore(jsonStringResp(CloudAgents.WebSessionHandlers.listHandler()))
  }
}

record RouteRevokeWebSession {
}

impl Web.Handler for RouteRevokeWebSession {
  func handle(req: in Web.Request): Web.Response {
    return jsonStringResp(CloudAgents.WebSessionHandlers.revokeOwnHandler(pparam(req, "wid")))
  }
}

record RouteRevokeUserWebSessions {
}

impl Web.Handler for RouteRevokeUserWebSessions {
  func handle(req: in Web.Request): Web.Response {
    val decoded = match CloudAgents.WebSessionHandlers.RevokeUserRequest.fromJson(req.body) { case Ok(d) -> d; case Err(_) -> return badBody() }
    return jsonStringResp(CloudAgents.WebSessionHandlers.revokeUserHandler(decoded))
  }
}

// Server-side logout: reads the Authorization header exactly as
// AuthMiddleware does and invalidates that bearer's validation-cache row.
// Lives under the auth-exempt /api/auth/ prefix, which is correct here:
// invalidating a cache row requires knowing the token itself.
record RouteOAuthLogout {
}

impl Web.Handler for RouteOAuthLogout {
  func handle(req: in Web.Request): Web.Response {
    match CloudAgents.WebSessionHandlers.bearerEndpointRefusal() {
      case Some(e) -> return Web.errorResponse(e)
      case None -> ()
    }
    val authHeader = match Web.header(req, "Authorization") { case Some(h) -> h; case None -> "" }
    return unitResp(CloudAgents.OAuth.logout(authHeader))
  }
}

record RouteOAuthRefresh {
}

impl Web.Handler for RouteOAuthRefresh {
  func handle(req: in Web.Request): Web.Response {
    // The one endpoint that returns a GitHub token: only to a bearer holder of that
    // same token, and not at all once GitHub bearers are closed.
    match CloudAgents.WebSessionHandlers.bearerEndpointRefusal() {
      case Some(e) -> return noStore(Web.errorResponse(e))
      case None -> ()
    }
    val authHeader = match Web.header(req, "Authorization") { case Some(h) -> h; case None -> "" }
    return match CloudAgents.OAuth.refreshOAuthToken(authHeader) {
      case Ok(grant) -> noStore(jsonResp(200, grant.toJson()))
      case Err(e) -> Web.errorResponse(e)
    }
  }
}


// ─── The model proxy's authorisation service (`--model-auth`) ────────────────
// docs/org-model-credentials.md 2.11.1 and 2.11.5. A separate, two-route server in the API image: Caddy's
// `forward_auth` calls `GET /authorize` for every model request and `model-proxy`'s healthcheck calls
// `GET /healthz`. No AuthMiddleware (no user is signed in; the front secret is the credential), no other route.
// The decision is `CloudAgents.ModelAuth.authorizeRequest`; this only reads the request and writes the response.

/// The `forward_auth` subrequest as `CloudAgents.ModelAuth.AuthInput`.
func modelAuthInputOf(req: in Web.Request): CloudAgents.ModelAuth.AuthInput {
  val provider = headerOf(req, "X-Model-Provider")
  var present: slice[String] = []
  for name in CloudAgents.ModelProxy.probeHeaderNames() {
    if headerOf(req, name).length.toInt() > 0 {
      present = present.append(name)
    }
  }
  val credentialName = CloudAgents.ModelProxy.credentialHeader(provider)
  return CloudAgents.ModelAuth.AuthInput(
    frontSecret = headerOf(req, "X-Front-Secret"),
    provider = provider,
    method = headerOf(req, "X-Forwarded-Method"),
    uri = headerOf(req, "X-Forwarded-Uri"),
    credential = headerOf(req, credentialName),
    presentHeaders = present
  )
}

/// The response for an outcome: 200 with the key in one header and `Cache-Control: no-store`, or the refusal in the
/// provider's error shape with `x-should-retry` and (when positive) an integer `retry-after`.
pub func modelAuthResponse(o: in CloudAgents.ModelAuth.ModelAuthOutcome): Web.Response {
  if o.allowed {
    val ok = Web.withResponseHeader(Web.text(200, ""), CloudAgents.ModelProxy.upstreamKeyHeader(), o.upstreamKey)
    return Web.withResponseHeader(ok, "Cache-Control", "no-store")
  }
  // `Web.json`, not the API's own JSON helper: that one adds a second Content-Type header, and an SDK parsing a provider error reads it.
  var resp = Web.json(o.status, o.body)
  resp = Web.withResponseHeader(resp, "X-Content-Type-Options", "nosniff")
  resp = Web.withResponseHeader(resp, "Cache-Control", "no-store")
  resp = Web.withResponseHeader(resp, "x-should-retry", if o.shouldRetry { "true" } else { "false" })
  if o.retryAfterSeconds > 0 {
    resp = Web.withResponseHeader(resp, "retry-after", toString(o.retryAfterSeconds))
  }
  return resp
}

record RouteModelAuthorize {
}

impl Web.Handler for RouteModelAuthorize {
  func handle(req: in Web.Request): Web.Response {
    // The source the throttle and the audit rows use: the address Caddy replaced X-Forwarded-For with.
    CloudAgents.Auth.setRequestMeta(headerOf(req, "X-Forwarded-For"), headerOf(req, "User-Agent"))
    return modelAuthResponse(CloudAgents.ModelAuth.authorizeRequest(modelAuthInputOf(req)))
  }
}

record RouteModelAuthHealth {
}

impl Web.Handler for RouteModelAuthHealth {
  func handle(req: in Web.Request): Web.Response {
    val problem = CloudAgents.ModelAuth.healthProblem()
    if problem.length.toInt() > 0 {
      println("WARNING: model-auth unhealthy: " + problem)
      return jsonResp(503, "{\"status\":\"unhealthy\"}")
    }
    return jsonResp(200, "{\"status\":\"ok\"}")
  }
}

/// Serve `--model-auth`: the authorisation service for the model proxy, on `--port` or
/// LYRIC_CONFIG_WEB_SERVER_PORT (default 8090). Refuses to start without Postgres, as the API does.
func runModelAuth(args: in StringArray): Unit {
  match CloudAgents.Pg.Startup.checkServiceRole() {
    case Ok(_) -> ()
    case Err(m) -> {
      println("FATAL: Postgres self-check failed: " + m)
      Env.Exit(1)
      return
    }
  }
  println(CloudAgents.SourceThrottle.banner())
  for line in CloudAgents.Crypto.keyBannerLines(envText("ENCRYPTION_KEY"), envText("ENCRYPTION_KEY_PREVIOUS")) {
    println(line)
  }
  println(CloudAgents.ModelAuth.startupBanner(envText(CloudAgents.ModelAuth.frontSecretVar)))
  var router = Web.create()
  router = Web.addGet(router, "/authorize", RouteModelAuthorize())
  router = Web.addGet(router, "/healthz", RouteModelAuthHealth())
  var portStr = ""
  var idx = 1
  while idx < getStringArrayLength(args) {
    if getStringArrayValue(args, idx) == "--port" and idx + 1 < getStringArrayLength(args) {
      portStr = getStringArrayValue(args, idx + 1)
    }
    idx = idx + 1
  }
  if DotNetString.IsNullOrEmpty(portStr) {
    portStr = envText("LYRIC_CONFIG_WEB_SERVER_PORT")
  }
  if DotNetString.IsNullOrEmpty(portStr) {
    portStr = "8090"
  }
  if not isValidPort(portStr) {
    println("WARNING: '" + portStr + "' is not a valid TCP port (1-65535); using 8090")
    portStr = "8090"
  }
  Env.SetEnvironmentVariable("LYRIC_CONFIG_WEB_SERVER_PORT", portStr)
  println("Starting the model proxy authorisation service on port " + portStr + "...")
  Web.start(router)
}

// pub: dist/CloudAgents.Native/Program.cs (a separate assembly) calls into
// this entry point directly (global::CloudAgents.Program.main()). Without
// pub this is package-private per Lyric's documented visibility rules
// ("Package = visibility unit", docs/lyric/reference.md "Visibility") and
// only worked so far because .NET codegen doesn't yet enforce that across
// assembly boundaries — see nichobbs/cloud-agents#397.
pub func main(): Unit {
  // `--migrate` applies the Postgres schema (docs/phase11-postgres-tenancy.md
  // §8) and exits without serving.
  if hasFlag(parseCommandLine(Env.get_CommandLine()), "--migrate") {
    Env.Exit(CloudAgents.Pg.Startup.runMigrateCommand())
    return
  }
  // `--reencrypt [--dry-run] [--limit N]` rewrites every stored ciphertext under the current
  // ENCRYPTION_KEY (docs/secret-rotation.md) and exits without serving.
  val cmdArgs = parseCommandLine(Env.get_CommandLine())
  if hasFlag(cmdArgs, "--reencrypt") {
    val limitArg = flagIntValue(cmdArgs, "--limit")
    if limitArg < 0 {
      println("ERROR: --limit needs a whole number of at most 9 digits (0 or absent = no limit)")
      Env.Exit(2)
      return
    }
    Env.Exit(CloudAgents.PgStore.Reencrypt.runCommand(hasFlag(cmdArgs, "--dry-run"), limitArg))
    return
  }
  // `--model-auth` serves the model proxy's authorisation service instead of the API
  // (docs/org-model-credentials.md 2.11.1).
  if hasFlag(cmdArgs, "--model-auth") {
    runModelAuth(cmdArgs)
    return
  }
  // Refuse to serve without Postgres, or under a role that could bypass
  // row-level security (spec §5.1).
  match CloudAgents.Pg.Startup.checkServiceRole() {
    case Ok(_) -> ()
    case Err(m) -> {
      println("FATAL: Postgres self-check failed: " + m)
      Env.Exit(1)
      return
    }
  }

  // Sessions left RUNNING by a crash or restart are not reset here: another
  // instance may be driving them (docs/phase11-postgres-tenancy.md §5.3a).
  // Once their heartbeat stops, the maintenance sweep
  // (POST /api/maintenance/reap) stops their containers and frees them.

  // Fail loudly at startup — not at first credential use — if ENCRYPTION_KEY
  // is set but unusable (wrong length, bad base64). A configured-but-broken
  // key would otherwise only surface when a user first stores a credential.
  if CloudAgents.Crypto.isConfigured() {
    match CloudAgents.Crypto.encrypt("startup-self-check") {
      case Ok(_) -> ()
      case Err(e) -> println(
        "WARNING: ENCRYPTION_KEY is set but invalid — credential storage will fail: " +
          CloudAgents.Crypto.cryptoErrorMessage(e)
      )
    }
  } else {
    println("NOTE: ENCRYPTION_KEY is not set — the credential store is disabled")
  }

  // How GitHub sign-in is gated (whitelist, closed, or explicitly open).
  val signupLine = CloudAgents.OAuth.signupBanner()
  if signupLine.length > 0 {
    println(signupLine)
  }

  println(CloudAgents.SourceThrottle.banner())
  println(CloudAgents.WebSessionHandlers.acceptBearerBanner())
  println(CloudAgents.WebSessionHandlers.cookieModeBanner())
  println(CloudAgents.NetworkPolicy.dockerTransportBannerNow())
  println(CloudAgents.NetworkPolicy.fullNetworkBanner())
  val ingressProblem = CloudAgents.IngressRegistry.configProblem()
  if ingressProblem.length > 0 {
    println("WARNING: " + ingressProblem)
  }
  val npmBanner = CloudAgents.IngressRegistry.npmProxyOnlyBannerFor(
    CloudAgents.IngressRegistry.npmProxyOnly(), CloudAgents.IngressRegistry.configuredUrl()
  )
  if npmBanner.length > 0 {
    println(npmBanner)
  }
  println(CloudAgents.RunnerEnv.repoMcpTrustBannerNow())
  for line in CloudAgents.OrgProxyStart.modelProxyBannersNow() {
    println(line)
  }
  for line in CloudAgents.RunnerBroker.startupBanners() {
    println(line)
  }

  for line in CloudAgents.Crypto.keyBannerLines(envText("ENCRYPTION_KEY"), envText("ENCRYPTION_KEY_PREVIOUS")) {
    println(line)
  }
  // Rotation: say whether a previous value is configured and honoured, never the value.
  for line in CloudAgents.Auth.rotationBannerLines(
    envText("CLOUD_AGENTS_API_TOKEN"),
    envText("CLOUD_AGENTS_API_TOKEN_PREVIOUS"),
    envText("CLOUD_AGENTS_MAINTENANCE_TOKEN"),
    envText("CLOUD_AGENTS_MAINTENANCE_TOKEN_PREVIOUS")
  ) {
    println(line)
  }

  // Maintenance routes: say whether the scoped credential is usable.
  val maintTokenEnv = Env.GetEnvironmentVariable("CLOUD_AGENTS_MAINTENANCE_TOKEN")
  if not DotNetString.IsNullOrEmpty(maintTokenEnv) {
    val apiTokenEnv = Env.GetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN")
    val apiTokenForCheck = if DotNetString.IsNullOrEmpty(apiTokenEnv) then "" else apiTokenEnv
    if not CloudAgents.Auth.maintenanceTokenUsable(maintTokenEnv, apiTokenForCheck) {
      println(
        "WARNING: CLOUD_AGENTS_MAINTENANCE_TOKEN is too short (minimum 32 characters) or equals CLOUD_AGENTS_API_TOKEN — it is ignored and /api/maintenance/* refuses it"
      )
    }
  }

  // Say at startup how the API authenticates, so a deployment that refuses
  // every request because nothing is configured is diagnosable from the log.
  if not CloudAgents.OAuth.oauthConfigured() and DotNetString.IsNullOrEmpty(Env.GetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN")) {
    if CloudAgents.OAuth.allowUnauthenticatedConfigured() {
      println(
        "WARNING: CLOUD_AGENTS_ALLOW_UNAUTHENTICATED=1 and no CLOUD_AGENTS_API_TOKEN or GitHub OAuth is configured — every API request runs as the operator, unauthenticated"
      )
    } else {
      println(
        "WARNING: no CLOUD_AGENTS_API_TOKEN or GitHub OAuth is configured — API requests are refused (set CLOUD_AGENTS_ALLOW_UNAUTHENTICATED=1 to run open)"
      )
    }
  }

  var router = Web.create()

  // Register session routes. NOTE: POST /api/sessions/{id}/messages is NOT here
  // — it's a streaming route registered in the StreamingRoutes table below.
  router = Web.addGet(router, "/api/sessions", RouteListSessions())
  router = Web.addGet(router, "/api/sessions/{id}", RouteGetSession())
  router = Web.addPost(router, "/api/sessions", RouteCreateSession())
  router = Web.addPost(router, "/api/sessions/{id}/branch", RouteBranchSession())
  router = Web.addDelete(router, "/api/sessions/{id}", RouteDeleteSession())
  router = Web.addPost(router, "/api/sessions/{id}/model", RouteUpdateSessionModel())
  router = Web.addPost(router, "/api/sessions/{id}/restart", RouteRestartSessionContainer())
  router = Web.addPost(router, "/api/sessions/{id}/profile", RouteSetSessionProfile())
  router = Web.addGet(router, "/api/sessions/{id}/profile", RouteGetSessionProfile())
  router = Web.addPost(router, "/api/sessions/{id}/archive", RouteArchiveSession())
  router = Web.addPost(router, "/api/sessions/{id}/unarchive", RouteUnarchiveSession())

  // Live output polling for an in-progress run. The offset-suffixed route
  // returns only the log bytes past {offset} (incremental polling — see
  // getRunOutputFrom); the plain route returns the full log each tick and is
  // kept untouched for older clients.
  //
  // NOTE (#442): the offset route is this codebase's first multi-path-param
  // pattern (the proxy routes below add more). @test_module suites can't
  // exercise it (Web.Request can't be constructed in a test, #354), so
  // scripts/e2e-http.sh now starts the built server in CI and curls this exact
  // route (expecting a 404 for an unknown session) to prove multi-param
  // dispatch works. Clients also degrade gracefully if it ever regresses:
  // useStreamMessage falls back to the plain full-log route on any delta
  // error, and the proxy clients fall back to direct GitHub/provider calls.
  router = Web.addGet(router, "/api/sessions/{id}/output", RouteGetRunOutput())
  router = Web.addGet(router, "/api/sessions/{id}/output/{offset}", RouteGetRunOutputFrom())

  // Linked repositories (multi-repo sessions): list, add, and remove extra
  // repositories an agent works across in one run. The DELETE route is a
  // two-path-param pattern ({id} and {rid}); multi-param dispatch is now
  // covered in CI by scripts/e2e-http.sh via the /output/{offset} route
  // (#442). The frontend also degrades gracefully (hides the panel) if the
  // routes 404 on an older backend.
  router = Web.addGet(router, "/api/sessions/{id}/repos", RouteListSessionRepos())
  router = Web.addPost(router, "/api/sessions/{id}/repos", RouteAddSessionRepo())
  router = Web.addDelete(router, "/api/sessions/{id}/repos/{rid}", RouteDeleteSessionRepo())

  // ─── Session groups (tree) + viewed tracking (groups.l) ────────────────────
  // Group CRUD, session-to-group assignment, and the "viewed" stamp the
  // session list's attention states derive from. POST /viewed carries no
  // body (see RouteMarkSessionViewed). The frontend hides the grouping UI
  // entirely when these routes 404 on an older backend.
  router = Web.addGet(router, "/api/groups", RouteListGroups())
  router = Web.addPost(router, "/api/groups", RouteCreateGroup())
  router = Web.addPost(router, "/api/groups/{gid}", RouteUpdateGroup())
  router = Web.addDelete(router, "/api/groups/{gid}", RouteDeleteGroup())
  router = Web.addPost(router, "/api/sessions/{id}/group", RouteSetSessionGroup())
  router = Web.addPost(router, "/api/sessions/{id}/viewed", RouteMarkSessionViewed())

  // Session lifecycle: cancel an in-flight run, run history, container reaping.
  router = Web.addPost(router, "/api/sessions/{id}/cancel", RouteCancelRun())
  router = Web.addGet(router, "/api/sessions/{id}/runs", RouteGetRuns())
  router = Web.addPost(router, "/api/maintenance/reap", RouteReapContainers())

  // Transcript: addressable agent/user messages for a session
  router = Web.addGet(router, "/api/sessions/{id}/messages", RouteGetMessages())

  // Durable per-event capture chain for the provenance audit fetch-client
  // (docs/session-events-endpoint.md), over the session_events store.
  router = Web.addGet(router, "/api/sessions/{id}/events", RouteGetSessionEvents())

  // Full-text search across every message in the caller's own sessions
  // (docs/phase9-message-search.md), backed by the Postgres full-text index on messages.search_vector.
  router = Web.addGet(router, "/api/search/messages", RouteSearchMessages())

  // Comments anchored to a specific message
  router = Web.addPost(router, "/api/messages/{mid}/comments", RouteAddComment())
  router = Web.addGet(router, "/api/messages/{mid}/comments", RouteGetComments())

  // Todos / bookmarks, optionally linked back to a message
  router = Web.addGet(router, "/api/sessions/{id}/todos", RouteGetTodos())
  router = Web.addPost(router, "/api/sessions/{id}/todos", RouteAddTodo())
  router = Web.addPost(router, "/api/todos/{tid}/toggle", RouteToggleTodo())
  router = Web.addPost(router, "/api/todos/{tid}/status", RouteSetTodoStatus())
  router = Web.addDelete(router, "/api/todos/{tid}", RouteDeleteTodo())

  // Prompt library: saved, reusable prompts
  router = Web.addGet(router, "/api/prompts", RouteListPrompts())
  router = Web.addGet(router, "/api/prompts/popular", RouteListPopularPrompts())
  router = Web.addGet(router, "/api/prompts/tag/{tag}", RouteListPromptsByTag())
  router = Web.addPost(router, "/api/prompts", RouteAddPrompt())
  router = Web.addPost(router, "/api/prompts/{pid}", RouteUpdatePrompt())
  router = Web.addPost(router, "/api/prompts/{pid}/use", RouteUsePrompt())
  router = Web.addPost(router, "/api/prompts/{pid}/render", RouteRenderPrompt())
  router = Web.addDelete(router, "/api/prompts/{pid}", RouteDeletePrompt())

  // Organisations (docs/phase11-postgres-tenancy.md §6.3, §6.4).
  router = Web.addGet(router, "/api/imports/claude/state", RouteImportState())
  router = Web.addGet(router, "/api/imports/claude/prompt", RouteImportPrompt())
  router = Web.addPost(router, "/api/imports/claude/sessions/{ccr}/findings", RouteImportFindings())
  router = Web.addGet(router, "/api/imports/tokens", RouteListImportTokens())
  router = Web.addPost(router, "/api/imports/tokens", RouteCreateImportToken())
  router = Web.addDelete(router, "/api/imports/tokens/{tid}", RouteRevokeImportToken())
  router = Web.addDelete(router, "/api/imports/tombstones/{ccr}", RouteClearImportTombstone())
  router = Web.addGet(router, "/api/orgs/{oid}/handoff-tokens", RouteListHandoffTokens())
  router = Web.addPost(router, "/api/orgs/{oid}/handoff-tokens", RouteCreateHandoffToken())
  router = Web.addDelete(router, "/api/orgs/{oid}/handoff-tokens/{tid}", RouteRevokeHandoffToken())
  router = Web.addGet(router, "/api/orgs/{oid}/model-credentials", RouteListOrgModelCredentials())
  router = Web.addPut(router, "/api/orgs/{oid}/model-credentials/{name}", RoutePutOrgModelCredential())
  router = Web.addDelete(router, "/api/orgs/{oid}/model-credentials/{name}", RouteRevokeOrgModelCredential())
  router = Web.addGet(router, "/api/security-events", RouteListSecurityEvents())
  router = Web.addGet(router, "/api/security-events/detections", RouteSecurityEventDetections())
  router = Web.addGet(router, "/api/admin/freeze", RouteFreezeStatus())
  router = Web.addPost(router, "/api/admin/freeze", RouteFreeze())
  router = Web.addPost(router, "/api/admin/unfreeze", RouteUnfreeze())
  router = Web.addGet(router, "/api/orgs", RouteListOrgs())
  router = Web.addPost(router, "/api/orgs", RouteCreateOrg())
  router = Web.addPost(router, "/api/orgs/github", RouteConnectGitHubOrg())
  router = Web.addGet(router, "/api/orgs/{oid}/members", RouteListOrgMembers())
  router = Web.addPost(router, "/api/orgs/{oid}/members/{uid}", RouteSetOrgMemberRole())
  router = Web.addDelete(router, "/api/orgs/{oid}/members/{uid}", RouteRemoveOrgMember())
  router = Web.addGet(router, "/api/orgs/{oid}/invitations", RouteListOrgInvitations())
  router = Web.addPost(router, "/api/orgs/{oid}/invitations", RouteCreateOrgInvitation())
  router = Web.addDelete(router, "/api/orgs/{oid}/invitations/{iid}", RouteRevokeOrgInvitation())
  router = Web.addGet(router, "/api/orgs/{oid}/graph-ingest-token", RouteGetGraphIngestToken())
  router = Web.addPost(router, "/api/orgs/{oid}/graph-ingest-token", RouteSetGraphIngestToken())
  router = Web.addDelete(router, "/api/orgs/{oid}/graph-ingest-token", RouteClearGraphIngestToken())
  router = Web.addGet(router, "/api/orgs/{oid}/ingress-key", RouteGetIngressKey())
  router = Web.addPost(router, "/api/orgs/{oid}/ingress-key", RouteSetIngressKey())
  router = Web.addDelete(router, "/api/orgs/{oid}/ingress-key", RouteClearIngressKey())
  router = Web.addGet(router, "/api/orgs/{oid}/platform-mint-key", RouteGetPlatformMintKey())
  router = Web.addPost(router, "/api/orgs/{oid}/platform-mint-key", RouteSetPlatformMintKey())
  router = Web.addDelete(router, "/api/orgs/{oid}/platform-mint-key", RouteClearPlatformMintKey())
  router = Web.addGet(router, "/api/orgs/{oid}/github-app", RouteGetGithubApp())
  router = Web.addPost(router, "/api/orgs/{oid}/github-app", RouteSetGithubApp())
  router = Web.addDelete(router, "/api/orgs/{oid}/github-app", RouteClearGithubApp())
  router = Web.addGet(router, "/api/me/github-app", RouteGetMyGithubApp())
  router = Web.addPost(router, "/api/me/github-app", RouteSetMyGithubApp())
  router = Web.addDelete(router, "/api/me/github-app", RouteClearMyGithubApp())
  router = Web.addPost(router, "/api/invitations/accept", RouteAcceptInvitation())

  // Credential store: per-user secrets injected into runner containers.
  // Write-only — values are never read back, only their names.
  router = Web.addGet(router, "/api/credentials", RouteListCredentials())
  router = Web.addPost(router, "/api/credentials", RoutePutCredential())
  router = Web.addDelete(router, "/api/credentials/{name}", RouteDeleteCredential())

  // Profiles: per-container policy (harness, network access, injected creds).
  router = Web.addGet(router, "/api/profiles", RouteListProfiles())
  router = Web.addPost(router, "/api/profiles", RouteAddProfile())
  router = Web.addPost(router, "/api/profiles/{pid}", RouteUpdateProfile())
  router = Web.addDelete(router, "/api/profiles/{pid}", RouteDeleteProfile())
  router = Web.addGet(router, "/api/profiles/{pid}/repo-mcp-trust", RouteGetRepoMcpTrust())
  router = Web.addPost(router, "/api/profiles/{pid}/repo-mcp-trust", RouteSetRepoMcpTrust())
  router = Web.addGet(router, "/api/profiles/{pid}/detect-cancel", RouteGetDetectCancel())
  router = Web.addPost(router, "/api/profiles/{pid}/detect-cancel", RouteSetDetectCancel())
  router = Web.addGet(router, "/api/profiles/{pid}/observer", RouteGetObserverSettings())
  router = Web.addPost(router, "/api/profiles/{pid}/observer", RouteSaveObserverSettings())

  // Library: skills, subagents, and MCP servers a profile can grant to a
  // session — rendered into each harness's own native config at container
  // start (CloudAgents.Docker / docker/inject-library.sh).
  router = Web.addGet(router, "/api/library/skills", RouteListSkills())
  router = Web.addPost(router, "/api/library/skills", RouteAddSkill())
  router = Web.addPost(router, "/api/library/skills/{sid}", RouteUpdateSkill())
  router = Web.addDelete(router, "/api/library/skills/{sid}", RouteDeleteSkill())
  router = Web.addGet(router, "/api/library/subagents", RouteListSubagents())
  router = Web.addPost(router, "/api/library/subagents", RouteAddSubagent())
  router = Web.addPost(router, "/api/library/subagents/{aid}", RouteUpdateSubagent())
  router = Web.addDelete(router, "/api/library/subagents/{aid}", RouteDeleteSubagent())
  router = Web.addGet(router, "/api/library/mcp-servers", RouteListMcpServers())
  router = Web.addPost(router, "/api/library/mcp-servers", RouteAddMcpServer())
  router = Web.addPost(router, "/api/library/mcp-servers/{mid}", RouteUpdateMcpServer())
  router = Web.addDelete(router, "/api/library/mcp-servers/{mid}", RouteDeleteMcpServer())

  // Webhooks: run-completion notifications (outbox delivered by an external
  // worker that polls /pending and marks events delivered).
  router = Web.addGet(router, "/api/webhooks", RouteListWebhooks())
  router = Web.addPost(router, "/api/webhooks", RouteRegisterWebhook())
  router = Web.addGet(router, "/api/webhooks/pending", RoutePendingWebhookEvents())
  router = Web.addPost(router, "/api/webhooks/events/{id}/delivered", RouteMarkWebhookDelivered())
  router = Web.addDelete(router, "/api/webhooks/{id}", RouteDeleteWebhook())

  // MCP callbacks (docs/phase6-mcp-callbacks.md): permission requests, user
  // questions, and progress reports from the in-container MCP shim (stage 3;
  // CLOUD_AGENTS_MCP_CALLBACKS is on by default as of stage 4, §8 — an
  // operator opts out with =0). Create/poll routes are container-originated
  // (callback-bearer-token auth, exempt from AuthMiddleware — see
  // isContainerCallbackRoute); the .../answer routes are user-originated and
  // auth-enforced like every other route below.
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/permission", RouteCreatePermissionRequest())
  router = Web.addGet(router, "/api/sessions/{id}/callbacks/permission/{rid}", RouteGetPermissionRequest())
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/permission/{rid}/answer", RouteAnswerPermissionRequest())
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/question", RouteCreateUserQuestion())
  router = Web.addGet(router, "/api/sessions/{id}/callbacks/question/{rid}", RouteGetUserQuestion())
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/question/{rid}/answer", RouteAnswerUserQuestion())
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/progress", RouteReportProgress())
  // Runner GitHub token renewal: the git credential helper in the container asks for a fresh
  // App installation token before the run's current one expires (docs/runner-credentials.md).
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/github-token", RouteGithubToken())
  router = Web.addGet(router, "/api/sessions/{id}/callbacks/pending", RouteListPendingCallbacks())

  // Phase 6 §7 v2 tools: request_secret (create/poll/answer), report_artifact
  // (upload) + user-facing artifact list/download.
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/secret", RouteCreateSecretRequest())
  router = Web.addGet(router, "/api/sessions/{id}/callbacks/secret/{rid}", RouteGetSecretRequest())
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/secret/{rid}/answer", RouteAnswerSecretRequest())
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/artifact", RouteUploadArtifact())
  router = Web.addGet(router, "/api/sessions/{id}/artifacts", RouteListArtifacts())
  router = Web.addGet(router, "/api/sessions/{id}/artifacts/{aid}", RouteDownloadArtifact())
  router = Web.addGet(router, "/api/sessions/{id}/attachments", RouteListAttachments())
  router = Web.addGet(router, "/api/sessions/{id}/attachments/{aid}", RouteDownloadAttachment())
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/memory", RouteRemember())
  router = Web.addGet(router, "/api/sessions/{id}/callbacks/memory", RouteRecall())
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/memory/forget", RouteForget())
  router = Web.addGet(router, "/api/sessions/{id}/memory", RouteListMemory())
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/notify", RouteCreateNotification())
  router = Web.addGet(router, "/api/sessions/{id}/notifications", RouteListNotifications())

  // Phase 8 (docs/phase8-scheduling.md): scheduled jobs. User-facing CRUD +
  // the maintenance trigger endpoint an external scheduler polls (Lyric.Web
  // has no in-process timer — same idiom as /api/maintenance/reap above and
  // the webhook outbox below); the /callbacks/jobs routes are the
  // schedule_job/list_jobs/update_job/cancel_job MCP tools.
  router = Web.addPost(router, "/api/jobs", RouteCreateJob())
  router = Web.addGet(router, "/api/jobs", RouteListJobs())
  router = Web.addGet(router, "/api/jobs/{jid}", RouteGetJob())
  router = Web.addPost(router, "/api/jobs/{jid}", RouteUpdateJob())
  router = Web.addDelete(router, "/api/jobs/{jid}", RouteDeleteJob())
  router = Web.addPost(router, "/api/maintenance/trigger-jobs", RouteTriggerDueJobs())
  router = Web.addPost(router, "/api/maintenance/drain-graph-ingest", RouteDrainGraphIngestOutbox())
  router = Web.addPost(router, "/api/maintenance/egress-lines", RouteEgressLines())
  // The queued end-of-run push of hand-off sessions (docs/runner-credentials.md "The push is queued").
  router = Web.addPost(router, "/api/maintenance/drain-handoff-push", RouteDrainHandoffPush())
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/jobs", RouteScheduleJobCallback())
  router = Web.addGet(router, "/api/sessions/{id}/callbacks/jobs", RouteListJobsCallback())
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/jobs/{jid}/update", RouteUpdateJobCallback())
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/jobs/{jid}/cancel", RouteCancelJobCallback())
  router = Web.addGet(router, "/api/repos/artifacts", RouteListRepoArtifacts())
  router = Web.addGet(router, "/api/repos/artifacts/{aid}", RouteDownloadRepoArtifact())

  // Phase 7 §8 v2 tools: add_task (create) / list_tasks (list, optional
  // ?status= filter) / complete_task (mark done) + user-facing task list.
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/tasks", RouteCreateTask())
  router = Web.addGet(router, "/api/sessions/{id}/callbacks/tasks", RouteListTasks())
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/tasks/{tid}/complete", RouteCompleteTask())
  router = Web.addGet(router, "/api/sessions/{id}/tasks", RouteListSessionTasks())

  // Session ledger (docs/session-ledger.md): the agent's ledger_* tools
  // (container callback auth, one route dispatching on {op}), the owner's
  // review/feedback API, and the cross-session inbox.
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/ledger/{op}", RouteLedgerCallback())
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/space/{op}", RouteSpaceCallback())
  router = Web.addGet(router, "/api/sessions/{id}/ledger", RouteGetLedger())
  router = Web.addGet(router, "/api/sessions/{id}/ledger/entries/{eid}", RouteGetLedgerEntry())
  router = Web.addPost(router, "/api/sessions/{id}/ledger/entries/{eid}/review", RouteReviewLedgerEntry())
  router = Web.addPost(router, "/api/sessions/{id}/ledger/feedback", RouteLedgerFeedback())
  router = Web.addPost(router, "/api/sessions/{id}/ledger/items", RouteAddLedgerItems())
  router = Web.addPost(router, "/api/sessions/{id}/ledger/item-state", RouteLedgerItemState())
  router = Web.addGet(router, "/api/ledger/inbox", RouteLedgerInbox())

  // Feature spaces (part 1).
  router = Web.addPost(router, "/api/spaces", RouteCreateSpace())
  router = Web.addGet(router, "/api/spaces", RouteListSpaces())
  router = Web.addGet(router, "/api/spaces/{id}", RouteGetSpace())
  router = Web.addPost(router, "/api/spaces/{id}/members", RouteAddSpaceMember())
  router = Web.addDelete(router, "/api/spaces/{id}/members/{userId}", RouteRemoveSpaceMember())
  router = Web.addPost(router, "/api/spaces/{id}/members/{userId}/role", RouteSetSpaceMemberRole())
  router = Web.addPost(router, "/api/spaces/{id}/status", RouteSetSpaceStatus())
  router = Web.addPost(router, "/api/spaces/{id}/sessions", RouteAttachSpaceSession())
  router = Web.addGet(router, "/api/spaces/{id}/sessions", RouteListSpaceSessions())
  router = Web.addPost(router, "/api/spaces/{id}/plan", RouteSaveSpacePlan())
  router = Web.addPost(router, "/api/spaces/{id}/plan/{version}/approve", RouteApproveSpacePlan())
  router = Web.addGet(router, "/api/spaces/{id}/plan", RouteGetSpacePlan())
  router = Web.addGet(router, "/api/spaces/{id}/contract", RouteGetSpaceContract())
  router = Web.addGet(router, "/api/spaces/{id}/proposals", RouteListSpaceProposals())
  router = Web.addPost(router, "/api/spaces/{id}/proposals/{pid}/decide", RouteDecideSpaceProposal())
  router = Web.addPost(router, "/api/spaces/{id}/proposals/{pid}/withdraw", RouteWithdrawSpaceProposal())
  router = Web.addGet(router, "/api/spaces/{id}/needs-you", RouteSpaceNeedsYou())
  router = Web.addGet(router, "/api/spaces/{id}/sessions/{sid}/messages", RouteSpaceMessages())
  router = Web.addPost(router, "/api/spaces/{id}/sessions/{sid}/pause", RoutePauseSpaceSession())
  router = Web.addPost(router, "/api/spaces/{id}/sessions/{sid}/redirect", RouteRedirectSpaceSession())
  router = Web.addPost(router, "/api/sessions/{id}/ledger/sync", RouteLedgerSessionSync())
  router = Web.addPost(router, "/api/sessions/{id}/ledger/observe", RouteObserveNow())
  router = Web.addGet(router, "/api/sessions/{id}/ledger/observer", RouteObserverStatus())
  router = Web.addPost(router, "/api/sessions/{id}/callbacks/observer/{op}", RouteObserverCallback())
  router = Web.addPost(router, "/api/maintenance/observe", RouteObserverMaintenance())
  router = Web.addPost(router, "/api/maintenance/ledger-sync", RouteLedgerSync())
  // GitHub organisation memberships older than an hour are re-checked
  // (docs/phase11-postgres-tenancy.md §6.2); operator-polled like the rest.
  router = Web.addPost(router, "/api/maintenance/membership-sync", RouteMembershipSync())
  router = Web.addPost(router, "/api/maintenance/prune-security-events", RoutePruneSecurityEvents())

  // Session highlights: the summarizer-extracted notable items feed
  // (CloudAgents.Highlights) — list + user-triggered refresh.
  router = Web.addGet(router, "/api/sessions/{id}/highlights", RouteListHighlights())
  router = Web.addPost(router, "/api/sessions/{id}/highlights/refresh", RouteRefreshHighlights())

  // Workspace inspector (handlers/workspace.l): read-only diff / file-tree /
  // file-content views of the session's workspace volume via short-lived,
  // credential-free, network-isolated inspect containers. The file route
  // reads its repo-relative path from the `path` query param (URL-encoded by
  // the frontend), validated server-side before any container is spawned.
  router = Web.addGet(router, "/api/sessions/{id}/workspace/diff", RouteWorkspaceDiff())
  router = Web.addGet(router, "/api/sessions/{id}/workspace/files", RouteWorkspaceFiles())
  router = Web.addGet(router, "/api/sessions/{id}/workspace/file", RouteWorkspaceFile())

  // Opt-in, user-triggered "Open PR" action (docs/phase10-auto-open-pr.md) —
  // never fires automatically on run completion.
  router = Web.addPost(router, "/api/sessions/{id}/open-pr", RouteOpenPr())

  // Server-side provider proxies (ADR-006): GitHub listings and model
  // discovery with vault credentials, so the browser needs no local keys.
  // NOTE: a branch name containing '/' cannot match the single {branch}
  // segment below — an accepted limitation; the frontend falls back to
  // direct GitHub calls when the proxy 404s/errors on such branches.
  router = Web.addGet(router, "/api/github/repos/{page}", RouteProxyGithubRepos())
  router = Web.addGet(router, "/api/github/repos/{owner}/{repo}", RouteProxyGithubRepo())
  router = Web.addGet(router, "/api/github/pulls/{owner}/{repo}/{branch}", RouteProxyGithubPulls())
  router = Web.addGet(router, "/api/github/pulls/{owner}/{repo}", RouteProxyGithubPullsQuery())
  router = Web.addGet(router, "/api/github/checks/{owner}/{repo}/{branch}", RouteProxyGithubChecks())
  router = Web.addGet(router, "/api/github/checks/{owner}/{repo}", RouteProxyGithubChecksQuery())
  router = Web.addGet(router, "/api/models/{harness}", RouteProxyModels())
  router = Web.addPost(router, "/api/models/validate", RouteProxyValidateKey())
  router = Web.addGet(router, "/api/harnesses", RouteHarnesses())

  // GitHub OAuth: public login configuration, the code-for-token exchange,
  // and logout (all exempt from auth enforcement — config/exchange exist to
  // obtain a token, and logout only ever invalidates the cache row of the
  // exact token presented).
  router = Web.addGet(router, "/api/auth/github/config", RouteOAuthConfig())
  router = Web.addPost(router, "/api/auth/github/exchange", RouteOAuthExchange())
  router = Web.addPost(router, "/api/auth/github/logout", RouteOAuthLogout())
  router = Web.addPost(router, "/api/auth/github/refresh", RouteOAuthRefresh())
  router = Web.addGet(router, "/api/sessions/{id}/credential-grants", RouteCredentialGrants())
  router = Web.addGet(router, "/api/sessions/{id}/handoff-summary", RouteHandoffSummary())
  router = Web.addGet(router, "/api/auth/session", RouteWebSession())
  router = Web.addPost(router, "/api/auth/session/logout", RouteWebSessionLogout())
  router = Web.addGet(router, "/api/web-sessions", RouteListWebSessions())
  router = Web.addDelete(router, "/api/web-sessions/{wid}", RouteRevokeWebSession())
  router = Web.addPost(router, "/api/admin/web-sessions/revoke", RouteRevokeUserWebSessions())

  // Register health route
  router = Web.addGet(router, "/api/health", HealthHandler())

  router = Web.withMiddleware(router, AuthMiddleware())

  // Streaming routes (Lyric.Web 0.4.33), served alongside the Router by
  // startStreaming below. A request that doesn't match a streaming route falls
  // through to the Router unchanged; router.middlewares (AuthMiddleware) run
  // first for BOTH tables, so the streaming send endpoint is auth-enforced and
  // identity-stamped exactly like every other route.
  var streaming = Web.emptyStreamingRoutes()
  streaming = Web.addStreamingPost(streaming, "/api/sessions/{id}/messages", SendMessageStreamHandler())

  // Parse command line arguments for --port or -p
  val cmdLine = Env.get_CommandLine()
  val args = parseCommandLine(cmdLine)
  val argsLen = getStringArrayLength(args)
  var portStr = ""

  var idx = 1
  while idx < argsLen {
    val arg = getStringArrayValue(args, idx)
    if arg == "--port" or arg == "-p" {
      if idx + 1 < argsLen {
        portStr = getStringArrayValue(args, idx + 1)
      }
    }
    idx = idx + 1
  }

  // CLI takes precedence; otherwise read from env var
  if DotNetString.IsNullOrEmpty(portStr) {
    portStr = Env.GetEnvironmentVariable("LYRIC_CONFIG_WEB_SERVER_PORT")
  }

  // Fallback to default port if not set
  if DotNetString.IsNullOrEmpty(portStr) {
    portStr = "8080"
  }

  // The Web.Server config range-checks this env var at startup and panics on
  // violation; validating here turns a typo into a warning instead of a crash.
  if not isValidPort(portStr) {
    println("WARNING: '" + portStr + "' is not a valid TCP port (1-65535); using 8080")
    portStr = "8080"
  }
  Env.SetEnvironmentVariable("LYRIC_CONFIG_WEB_SERVER_PORT", portStr)

  println("Starting Cloud Agents API Server on port " + portStr + "...")
  // The deployed image records the compiler and library versions it was built
  // with (scripts/write-build-info.sh); they float to the latest release, so this
  // is where an operator reads what is actually running. Absent in a dev build.
  val banner = buildInfoBanner(buildInfoPath())
  if banner.length > 0 {
    println(banner)
  }
  Web.startStreaming(router, streaming)
}

/// Where the build-info file lives: CLOUDAGENTS_BUILD_INFO if set, else
/// "build-info.txt" next to the API (the image's WORKDIR is /app, like seed/).
pub func buildInfoPath(): String {
  val fromEnv = Env.GetEnvironmentVariable("CLOUDAGENTS_BUILD_INFO")
  if DotNetString.IsNullOrEmpty(fromEnv) {
    return "build-info.txt"
  }
  return fromEnv
}

/// The startup banner for the build-info file at `path`, or "" when the file is
/// absent or unreadable (a dev build has none; never fatal).
pub func buildInfoBanner(path: in String): String {
  match Std.File.readText(path) {
    case Ok(info) -> return "build-info:\n" + info
    case Err(_) -> return ""
  }
}

func digitValue(c: in String): Int {
  if c == "0" {
    return 0
  }
  if c == "1" {
    return 1
  }
  if c == "2" {
    return 2
  }
  if c == "3" {
    return 3
  }
  if c == "4" {
    return 4
  }
  if c == "5" {
    return 5
  }
  if c == "6" {
    return 6
  }
  if c == "7" {
    return 7
  }
  if c == "8" {
    return 8
  }
  if c == "9" {
    return 9
  }
  return -1
}

/// Whether `s` is a decimal TCP port in 1..65535.
pub func isValidPort(s: in String): Bool {
  if s.length == 0 or s.length > 5 {
    return false
  }
  var n = 0
  var i = 0
  while i < s.length {
    val d = digitValue(s.substring(i, 1))
    if d < 0 {
      return false
    }
    n = n * 10 + d
    i = i + 1
  }
  return n >= 1 and n <= 65535
}

/// Whether `flag` appears among the command-line arguments (after argv[0]).
func hasFlag(args: in StringArray, flag: in String): Bool {
  var idx = 1
  while idx < getStringArrayLength(args) {
    if getStringArrayValue(args, idx) == flag {
      return true
    }
    idx = idx + 1
  }
  return false
}

/// The integer after `flag` (`--limit 5`): 0 when the flag is absent, -1 when it is present but its
/// value is missing, not a plain number or longer than 9 digits (callers refuse rather than guess).
func flagIntValue(args: in StringArray, flag: in String): Int {
  var idx = 1
  while idx < getStringArrayLength(args) {
    if getStringArrayValue(args, idx) == flag {
      if idx + 1 >= getStringArrayLength(args) {
        return -1
      }
      val raw = getStringArrayValue(args, idx + 1)
      if raw.length.toInt() == 0 or raw.length.toInt() > 9 {
        return -1
      }
      var n = 0
      var i = 0
      while i < raw.length.toInt() {
        val c = raw.codeUnitAt(i)
        if c < 48 or c > 57 {
          return -1
        }
        n = n * 10 + (c - 48)
        i = i + 1
      }
      return n
    }
    idx = idx + 1
  }
  return 0
}

pub func parseCommandLine(cmdLine: in String): StringArray {
  var entries = createEmptyStringArray()
  var current = ""
  var i = 0
  while i < cmdLine.length {
    val c = cmdLine.substring(i, 1)
    if c == " " {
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

extern type Type = "System.Type"

extern type StringArray = "System.String[]"

@externInstance
@externTarget("System.Array.get_Length")
func getStringArrayLength(arr: in StringArray): Int = ()

@externInstance
@externTarget("System.Array.GetValue")
func getStringArrayValue(arr: in StringArray, index: in Int): String = ()

@externInstance
@externTarget("System.Array.SetValue")
func setStringArrayValue(arr: in StringArray, value: in String, index: in Int): Unit = ()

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

// Static Type.GetType(string), not an @externInstance-bound Object.GetType()
// on a boxed argument (#513) — the same instance-bound GetType() shape that
// crashed the process with an uncatchable AccessViolationException for a
// boxed Byte (docs/lyric/gotchas.md), migrated here as defense-in-depth even
// though String is a reference type and the specific boxing-mismatch
// mechanism described there is scoped to value-type arguments.
@externTarget("System.Type.GetType")
func stringType(name: in String): Type = ()
