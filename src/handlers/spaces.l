//! HTTP handlers for feature spaces, part 1: spaces, their members and the
//! sessions attached to them (docs/superpowers plan "Feature space MVP").
//! Storage and the membership gate live in CloudAgents.PgStore.Spaces; the
//! role rules live in CloudAgents.Spaces.Model (`mayApprove`, `mayContribute`).
//!
//! Rules every handler follows:
//! - the caller's scope is read once at entry (`CloudAgents.Auth.requestScope()`);
//! - the caller's role comes from `memberRole` BEFORE anything is written, since
//!   the store's writes are silent no-ops for a non-member: a non-member (or an
//!   unknown space) is answered 404, never 403, so existence is not revealed;
//!   a member without the needed role is answered 403;
//! - the status and body of a refusal never depend on whether a resource the
//!   caller may not see exists.
//!
//! Deliberately no async anywhere in this package so @test_module suites can
//! import and invoke every handler directly.
package CloudAgents.Spaces

import Std.Core
import Web
import CloudAgents.Auth
import CloudAgents.Db
import CloudAgents.Pg
import CloudAgents.SessionStore
import CloudAgents.Streaming
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.Spaces
import CloudAgents.PgStore.Sessions
import CloudAgents.Spaces.Model

val maxSpaceNameLen = 200
val maxSourceRefLen = 500
val maxAreaLen = 100

@generate(Json)
pub record CreateSpaceRequest {
  pub name: String
  pub sourceRef: String
}

@generate(Json)
pub record AddMemberRequest {
  pub userId: String
  pub role: String
}

@generate(Json)
pub record AttachSessionRequest {
  pub sessionId: String
  pub area: String
}

func dbError(e: in CloudAgents.Db.DbError): Web.ApiError {
  println("ERROR: spaces store: " + CloudAgents.Db.dbErrorMessage(e))
  return Web.internalError("database unavailable")
}

func str(s: in String): String {
  return "\"" + CloudAgents.Streaming.jsonEscape(s) + "\""
}

func commaJoin(parts: in slice[String]): String {
  var acc = ""
  var first = true
  for p in parts {
    if not first {
      acc = acc + ","
    }
    acc = acc + p
    first = false
  }
  return acc
}

func spaceJson(s: in CloudAgents.Spaces.Model.Space, role: in String): String {
  return "{\"id\":" + str(s.id) + ",\"name\":" + str(s.name) + ",\"ownerUserId\":" + str(s.ownerUserId) +
    ",\"sourceRef\":" +
    str(s.sourceRef) +
    ",\"status\":" +
    str(s.status) +
    ",\"createdAt\":" +
    str(s.createdAt) +
    ",\"updatedAt\":" +
    str(s.updatedAt) +
    ",\"role\":" +
    str(role) +
    "}"
}

/// The caller's role in the space: 404 when they are not a member (or the
/// space does not exist), the same answer for both.
func requireMember(spaceId: in String, sc: in CloudAgents.Pg.TenantScope): Result[String, Web.ApiError] {
  return match CloudAgents.PgStore.Spaces.memberRole(spaceId, sc) {
    case Ok(Some(role)) -> Ok(value = role)
    case Ok(None) -> Err(error = Web.notFound("Space not found"))
    case Err(e) -> Err(error = dbError(e))
  }
}

/// `POST /api/spaces`: create a space in status `planning` with the caller as
/// its owner.
pub func createSpaceHandler(req: in CreateSpaceRequest): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val name = req.name.trim()
  if name.length == 0 {
    return Err(error = Web.badRequest("name is required"))
  }
  if name.length > maxSpaceNameLen {
    return Err(error = Web.badRequest("name is too long (max " + toString(maxSpaceNameLen) + " characters)"))
  }
  if req.sourceRef.length > maxSourceRefLen {
    return Err(error = Web.badRequest("sourceRef is too long (max " + toString(maxSourceRefLen) + " characters)"))
  }
  return match CloudAgents.PgStore.Spaces.createSpace(name, req.sourceRef, sc) {
    case Ok(s) -> Ok(value = spaceJson(s, "owner"))
    case Err(e) -> Err(error = dbError(e))
  }
}

/// `GET /api/spaces`: the spaces the caller belongs to, with their role in each.
pub func listSpacesHandler(): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val spaces = match CloudAgents.PgStore.Spaces.listSpaces(sc) {
    case Ok(l) -> l
    case Err(e) -> return Err(error = dbError(e))
  }
  var parts: slice[String] = []
  for s in spaces {
    val role = match CloudAgents.PgStore.Spaces.memberRole(s.id, sc) {
      case Ok(Some(r)) -> r
      case Ok(None) -> ""
      case Err(e) -> return Err(error = dbError(e))
    }
    parts = parts.append(spaceJson(s, role))
  }
  return Ok(value = "{\"spaces\":[" + commaJoin(parts) + "]}")
}

/// `GET /api/spaces/{id}`: one space with the caller's role and its status;
/// 404 for a non-member.
pub func getSpaceHandler(spaceId: in String): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  return match CloudAgents.PgStore.Spaces.getSpace(spaceId, sc) {
    case Ok(Some(s)) -> Ok(value = spaceJson(s, role))
    case Ok(None) -> Err(error = Web.notFound("Space not found"))
    case Err(e) -> Err(error = dbError(e))
  }
}

/// `POST /api/spaces/{id}/members`: add an organisation member to the space.
/// Owner only (404 non-member, 403 other roles); the role granted is
/// `contributor` or `viewer` (the creator is the space's only owner, so
/// "owner" is 400). The user must already be an
/// active member of the caller's organisation (400 otherwise, so the message
/// is the same for an unknown id and a user outside the organisation); an
/// existing space member is 409 and keeps their role (`addMember` never
/// changes one).
pub func addMemberHandler(spaceId: in String, req: in AddMemberRequest): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  if not CloudAgents.Spaces.Model.mayApprove(role) {
    return Err(error = Web.forbidden("Only a space owner can add members"))
  }
  if req.userId.trim().length == 0 {
    return Err(error = Web.badRequest("userId is required"))
  }
  // One accountable owner per space: the creator. Only contributor and viewer
  // can be granted here ("owner" and anything unknown are 400); the store
  // itself can still hold several owners.
  if not (req.role == "contributor" or req.role == "viewer") {
    return Err(error = Web.badRequest("role must be contributor or viewer"))
  }
  val inOrg = match CloudAgents.PgStore.Orgs.isActiveMember(req.userId, sc.tenantId) {
    case Ok(b) -> b
    case Err(e) -> return Err(error = dbError(e))
  }
  if not inOrg {
    return Err(error = Web.badRequest("User is not a member of this organisation"))
  }
  val members = match CloudAgents.PgStore.Spaces.listMembers(spaceId, sc) {
    case Ok(m) -> m
    case Err(e) -> return Err(error = dbError(e))
  }
  for m in members {
    if m.userId == req.userId {
      return Err(error = Web.conflict("User is already a member of this space"))
    }
  }
  val inserted = match CloudAgents.PgStore.Spaces.addMember(spaceId, req.userId, req.role, sc) {
    case Ok(b) -> b
    case Err(e) -> return Err(error = dbError(e))
  }
  if not inserted {
    return Err(error = Web.conflict("User is already a member of this space"))
  }
  return Ok(
    value = CloudAgents.Spaces.Model.SpaceMember(spaceId = spaceId, userId = req.userId, role = req.role).toJson()
  )
}

/// `POST /api/spaces/{id}/sessions`: attach one of the caller's own sessions.
/// Owner or contributor (404 non-member, 403 viewer). The session must be one
/// the caller owns and that is an ordinary one (`isOwnShareableSession`: owner
/// scoped, and not a hidden observer or read-only imported session): a session
/// that is someone else's, does not exist, or is such a session is the same 403, so the answer is no oracle for
/// other users' session ids. 409 when the session is already in a space.
pub func attachSessionHandler(spaceId: in String, req: in AttachSessionRequest): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  if not CloudAgents.Spaces.Model.mayContribute(role) {
    return Err(error = Web.forbidden("Only an owner or contributor can attach sessions"))
  }
  if req.sessionId.trim().length == 0 {
    return Err(error = Web.badRequest("sessionId is required"))
  }
  if req.area.length > maxAreaLen {
    return Err(error = Web.badRequest("area is too long (max " + toString(maxAreaLen) + " characters)"))
  }
  val owned = match CloudAgents.PgStore.Sessions.isOwnShareableSession(req.sessionId, sc) {
    case Ok(b) -> b
    case Err(e) -> return Err(error = dbError(e))
  }
  if not owned {
    return Err(error = Web.forbidden("You can only attach your own sessions"))
  }
  val attached = match CloudAgents.PgStore.Spaces.attachSession(spaceId, req.sessionId, req.area, sc) {
    case Ok(b) -> b
    case Err(e) -> return Err(error = dbError(e))
  }
  if not attached {
    return Err(error = Web.conflict("Session is already attached to a space"))
  }
  return Ok(
    value = CloudAgents.Spaces.Model.SpaceSession(spaceId = spaceId, sessionId = req.sessionId, area = req.area).toJson()
  )
}

/// `GET /api/spaces/{id}/sessions`: the attached sessions with area, status,
/// harness and last activity; any member may read, a non-member gets 404.
pub func listSpaceSessionsHandler(spaceId: in String): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  val rows = match CloudAgents.PgStore.Spaces.listSpaceSessionRows(spaceId, sc) {
    case Ok(l) -> l
    case Err(e) -> return Err(error = dbError(e))
  }
  var parts: slice[String] = []
  for r in rows {
    parts = parts.append(r.toJson())
  }
  return Ok(value = "{\"sessions\":[" + commaJoin(parts) + "]}")
}
