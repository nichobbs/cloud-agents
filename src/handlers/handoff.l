//! HTTP handlers for hand-off service tokens (docs/handoff-token.md): the owner/admin routes
//! that mint, list and revoke them under `/api/orgs/{id}/handoff-tokens`, and the per-request
//! rules the auth middleware applies to a request that carries one (`requestRefusal`).
//!
//! A hand-off token (`rf_...`) lets a separate product start and read sessions in one organisation
//! with no browser session and no operator token. It authenticates only the routes listed in
//! `CloudAgents.Handoff.classifyRoute`, acts as no user (its sessions belong to the synthetic owner
//! `CloudAgents.Handoff.userIdFor`), and can touch only sessions it created. Everything a session
//! start already goes through (`Freezes.gate`, `RunnerCredentials.selectCredentials`) is unchanged.
package CloudAgents.HandoffHandlers

import Std.Core
import Std.Json
import Std.Environment
import Web
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.SecurityEvents
import CloudAgents.Streaming
import CloudAgents.Db
import CloudAgents.Handoff
import CloudAgents.Orgs
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.Freezes
import CloudAgents.PgStore.HandoffTokens
import CloudAgents.SessionStore
import CloudAgents.PgStore.Sessions

@generate(Json)
pub record CreateHandoffTokenRequest {
  pub label: String
  /// Lifetime in days, 1 to 90; 0 (or absent) is 30.
  pub ttlDays: Int
}

// ── Config ───────────────────────────────────────────────────────────────────
/// The per-organisation cap on live tokens (`CLOUDAGENTS_HANDOFF_MAX_TOKENS_PER_ORG`, default 5).
pub func maxLiveTokens(): Int {
  return CloudAgents.Handoff.maxLiveTokensFrom(Std.Environment.getVarOrDefault("CLOUDAGENTS_HANDOFF_MAX_TOKENS_PER_ORG", ""))
}

/// The per-token cap on sessions created in a rolling 24 hours
/// (`CLOUDAGENTS_HANDOFF_MAX_SESSIONS_PER_TOKEN_PER_DAY`, default 100).
pub func sessionsPerDayCap(): Int {
  return CloudAgents.Handoff.maxSessionsPerDayFrom(Std.Environment.getVarOrDefault("CLOUDAGENTS_HANDOFF_MAX_SESSIONS_PER_TOKEN_PER_DAY", ""))
}

// ── JSON ─────────────────────────────────────────────────────────────────────
func str(s: in String): String {
  return "\"" + CloudAgents.Streaming.jsonEscape(s) + "\""
}

func boolJson(b: in Bool): String {
  return if b then "true" else "false"
}

func commaJoin(parts: in slice[String]): String {
  var acc = ""
  var i = 0
  while i < parts.length.toInt() {
    if i > 0 {
      acc = acc + ","
    }
    acc = acc + parts[i]
    i = i + 1
  }
  return acc
}

func dbError(e: in CloudAgents.Db.DbError): Web.ApiError {
  println("ERROR: hand-off token store: " + CloudAgents.Db.dbErrorMessage(e))
  return Web.internalError("database unavailable")
}

/// A token as the API shows it: never its value.
pub func tokenJson(t: in HandoffTokenInfo): String {
  return "{\"id\":" + str(t.id) + ",\"label\":" + str(t.label) + ",\"createdBy\":" + str(t.createdBy) + ",\"createdAt\":" +
    str(t.createdAt) +
    ",\"lastUsedAt\":" +
    str(t.lastUsedAt) +
    ",\"revoked\":" +
    boolJson(t.revoked) +
    ",\"expiresAt\":" +
    str(t.expiresAt) +
    ",\"expired\":" +
    boolJson(t.expired) +
    "}"
}

func lastIndexOfChar(s: in String, target: in String): Int {
  var i = s.length - 1
  while i >= 0 {
    if s.substring(i, 1) == target {
      return i
    }
    i = i - 1
  }
  return -1
}

/// `@generate(Json)` decoders need every field present (docs/lyric/gotchas.md), but a mint request
/// may leave `ttlDays` out to take the default: this adds `"ttlDays":0` to an object body that lacks
/// it, and returns anything else (including a body that has it) unchanged.
pub func patchMissingTtlDays(body: in String): String {
  val doc = match Std.Json.tryParseJson(body) { case Ok(d) -> d; case Err(_) -> return body }
  defer {
    Std.Json.disposeJson(doc)
  }
  val root = Std.Json.rootElement(doc)
  if Std.Json.valueKind(root) != 1 {
    return body
  }
  match Std.Json.tryGetProperty(root, "ttlDays") {
    case Some(_) -> return body
    case None -> ()
  }
  val closeIdx = lastIndexOfChar(body, "}")
  if closeIdx < 0 {
    return body
  }
  val before = body.substring(0, closeIdx).trim()
  val sep = if before.endsWith("{") then "" else ","
  return body.substring(0, closeIdx) + sep + "\"ttlDays\":0" + body.substring(closeIdx, body.length - closeIdx)
}

// ── Owner and admin routes ───────────────────────────────────────────────────
/// Authorise the current caller to manage `orgId`'s hand-off tokens.
func requireManager(orgId: in String): Result[Unit, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  match CloudAgents.PgStore.Orgs.requireHandoffTokenManager(userId, orgId, CloudAgents.SecurityEvents.isOperatorRequest()) {
    case Ok(_) -> return Ok(value = ())
    case Err(f) -> return Err(error = CloudAgents.Orgs.apiErrorOf(f))
  }
}

/// `requireManager` for a change, recording a permission refusal as `action` (so permission
/// probing of the mint and revoke routes leaves a trail, like the other organisation routes).
func requireManagerAudited(orgId: in String, action: in CloudAgents.Audit.Action): Result[Unit, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  match CloudAgents.PgStore.Orgs.requireHandoffTokenManager(userId, orgId, CloudAgents.SecurityEvents.isOperatorRequest()) {
    case Ok(_) -> return Ok(value = ())
    case Err(f) -> {
      if CloudAgents.SecurityEvents.isPermissionRefusal(f) {
        CloudAgents.SecurityEvents.recordOrgRefusal(orgId, action, "org:" + orgId, f)
      }
      return Err(error = CloudAgents.Orgs.apiErrorOf(f))
    }
  }
}

/// `GET /api/orgs/{id}/handoff-tokens`: every token the organisation was issued, without values.
pub func listHandoffTokensHandler(orgId: in String): Result[String, Web.ApiError] {
  requireManager(orgId)?
  val tokens = match listHandoffTokens(orgId) {
    case Ok(v) -> v
    case Err(e) -> return Err(error = dbError(e))
  }
  var parts: slice[String] = []
  for t in tokens {
    parts = parts.append(tokenJson(t))
  }
  return Ok(value = "{\"tokens\":[" + commaJoin(parts) + "]}")
}

/// `POST /api/orgs/{id}/handoff-tokens`: mint a token, shown once. Owner or admin of the
/// organisation, or the operator.
pub func createHandoffTokenHandler(orgId: in String, req: in CreateHandoffTokenRequest): Result[String, Web.ApiError] {
  requireManagerAudited(orgId, CloudAgents.Audit.ActHandoffTokenCreate)?
  val label = req.label.trim()
  val problem = CloudAgents.Handoff.labelProblem(label)
  if problem.length > 0 {
    return Err(error = Web.badRequest(problem))
  }
  val ttl = match CloudAgents.Handoff.ttlDaysFor(req.ttlDays) {
    case Ok(d) -> d
    case Err(m) -> return Err(error = Web.badRequest(m))
  }
  val actor = CloudAgents.SecurityEvents.actorLabel(CloudAgents.Auth.currentUserId())
  val made = match createHandoffToken(orgId, actor, label, ttl, maxLiveTokens()) {
    case Ok(v) -> v
    case Err(e) -> return Err(error = dbError(e))
  }
  return match made {
    case HandoffCreated(c) -> {
      // The token's id and label are recorded; its secret never is.
      CloudAgents.SecurityEvents.recordOrgOk(orgId, CloudAgents.Audit.ActHandoffTokenCreate, "token:" + c.info.id + " label:" + label)
      Ok(value = "{\"token\":" + tokenJson(c.info) + ",\"secret\":" + str(c.token) + "}")
    }
    case HandoffCapReached(live) -> {
      CloudAgents.SecurityEvents.record(
        orgId, actor, CloudAgents.Audit.ActHandoffTokenCreate, "label:" + label + " cap:" + toString(live),
        CloudAgents.Audit.OutFailure, CloudAgents.Audit.RsInvalid
      )
      Err(
        error = Web.conflict(
          "this organisation already has " + toString(live) + " live hand-off tokens (the limit is " + toString(maxLiveTokens()) +
            "); revoke one first"
        )
      )
    }
  }
}

/// `DELETE /api/orgs/{id}/handoff-tokens/{tid}`: revoke a token. Sessions it started keep running; it
/// can no longer start or read anything.
pub func revokeHandoffTokenHandler(orgId: in String, tokenId: in String): Result[Unit, Web.ApiError] {
  requireManagerAudited(orgId, CloudAgents.Audit.ActHandoffTokenRevoke)?
  return match revokeHandoffToken(orgId, tokenId) {
    case Ok(true) -> {
      CloudAgents.SecurityEvents.recordOrgOk(orgId, CloudAgents.Audit.ActHandoffTokenRevoke, "token:" + tokenId)
      Ok(value = ())
    }
    case Ok(false) -> Err(error = Web.notFound("no such hand-off token"))
    case Err(e) -> Err(error = dbError(e))
  }
}

// ── Per-request rules ────────────────────────────────────────────────────────
/// The messages of the refusals below.
pub func notAllowedMessage(): String {
  return "a hand-off token can only call the session routes it is for (docs/handoff-token.md)"
}

/// What the auth middleware applies to a request already authenticated by the hand-off token
/// `tokenId` for organisation `tenantId`, with its identity stamped on the thread. `None` lets the
/// request through to its handler; `Some(refusal)` stops it:
///
/// - a route outside the allowlist is 403, recorded (`auth_failure`, `not_allowed`, mechanism
///   `handoff_token`, the token's synthetic identity as actor);
/// - a route that starts work (a new session, a new run) while the kill switch holds the token's
///   organisation or the token's own scope is 403, recorded (`frozen`); an unreadable freeze state
///   refuses too. Reads stay open so the caller can still see what happened;
/// - a route naming a session the token did not create (or one that does not exist, or is in
///   another organisation) is 404, so a token cannot tell them apart.
///
/// The freeze check here is an earlier refusal, not a replacement: the run start path still asks
/// `Freezes.gate` and `Freezes.startRefusal` itself.
pub func requestRefusal(
  method: in String, path: in String, tokenId: in String, tenantId: in String, createdBy: in String
): Option[Web.ApiError] {
  val userId = CloudAgents.Handoff.userIdFor(tokenId)
  val matched = CloudAgents.Handoff.classifyRoute(method, path)
  if not CloudAgents.Handoff.isAllowedRoute(matched.route) {
    CloudAgents.SecurityEvents.recordAuthFailure(
      CloudAgents.Audit.MechHandoffToken, CloudAgents.Audit.RsNotAllowed, userId, tenantId, path
    )
    return Some(value = Web.forbidden(notAllowedMessage()))
  }
  if CloudAgents.Handoff.startsWork(matched.route) {
    val g = CloudAgents.PgStore.Freezes.gate(tenantId, userId)
    if not g.allowed {
      CloudAgents.SecurityEvents.recordAuthFailure(
        CloudAgents.Audit.MechHandoffToken, CloudAgents.Audit.RsFrozen, userId, tenantId, path
      )
      return Some(value = Web.forbidden(g.message))
    }
    // A freeze on the person who minted the token stops the token's new work too (#1436): the
    // token is that person's delegated access. The same choke point, asked for the minter. A
    // token the operator minted has no minter to ask about.
    val minter = CloudAgents.Handoff.minterUserId(createdBy)
    if minter.length > 0 {
      val mg = CloudAgents.PgStore.Freezes.gate(tenantId, minter)
      if not mg.allowed {
        CloudAgents.SecurityEvents.recordAuthFailure(
          CloudAgents.Audit.MechHandoffToken, CloudAgents.Audit.RsFrozen, userId, tenantId, path
        )
        return Some(value = Web.forbidden(mg.message))
      }
    }
    if CloudAgents.Handoff.isCreateRoute(matched.route) {
      val sc = CloudAgents.Auth.requestScope()
      val cap = sessionsPerDayCap()
      match CloudAgents.PgStore.Sessions.countCreatedWithinHours(userId, sc, 24) {
        case Ok(n) -> {
          if CloudAgents.Handoff.sessionCapReached(n, cap) {
            CloudAgents.SecurityEvents.recordAuthFailure(
              CloudAgents.Audit.MechHandoffToken, CloudAgents.Audit.RsThrottled, userId, tenantId, path
            )
            return Some(
              value = Web.tooManyRequests(
                "this hand-off token has created " + toString(n) + " sessions in the last 24 hours (the limit is " + toString(cap) +
                  "); wait, or ask an owner or admin to raise it"
              )
            )
          }
        }
        case Err(e) -> return Some(value = dbError(e))
      }
    }
  }
  if matched.sessionId.length > 0 {
    val sc = CloudAgents.Auth.requestScope()
    return match CloudAgents.SessionStore.getSession(matched.sessionId, sc) {
      case Ok(Some(_)) -> None
      case Ok(None) -> Some(value = Web.notFound("Session not found"))
      case Err(e) -> Some(value = dbError(e))
    }
  }
  return None
}
