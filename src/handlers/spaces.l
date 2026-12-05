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
import Std.Parse
import Web
import CloudAgents.Auth
import CloudAgents.Db
import CloudAgents.Pg
import CloudAgents.SessionStore
import CloudAgents.Streaming
import CloudAgents.PgStore.Ledger
import CloudAgents.PgStore.Messages
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.Spaces
import CloudAgents.PgStore.Sessions
import CloudAgents.Spaces.Model
import CloudAgents.Ledger.Model

val maxSpaceNameLen = 200
val maxSourceRefLen = 500
val maxAreaLen = 100
val maxPlanBodyLen = 100000
val maxDecisionReasonLen = 8000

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
pub record SetMemberRoleRequest {
  pub role: String
}

@generate(Json)
pub record SetSpaceStatusRequest {
  pub status: String
}

@generate(Json)
pub record AttachSessionRequest {
  pub sessionId: String
  pub area: String
}

@generate(Json)
pub record SavePlanRequest {
  pub body: String
}

@generate(Json)
pub record DecideProposalRequest {
  pub decision: String
  pub reason: String
  /// The `contentHash` of the proposal as fetched; required to approve (see `approvalAcknowledged`).
  pub reviewedHash: String
}

@generate(Json)
pub record RedirectRequest {
  pub body: String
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
  val spaces = match CloudAgents.PgStore.Spaces.listSpacesWithRole(sc) {
    case Ok(l) -> l
    case Err(e) -> return Err(error = dbError(e))
  }
  var parts: slice[String] = []
  for s in spaces {
    parts = parts.append(spaceJson(s.space, s.role))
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

/// The role of `userId` in the space, read as the caller (None for a user who is
/// not a member; the caller is already known to be one).
func roleOfMember(spaceId: in String, userId: in String, sc: in CloudAgents.Pg.TenantScope): Result[Option[String], Web.ApiError] {
  val members = match CloudAgents.PgStore.Spaces.listMembers(spaceId, sc) {
    case Ok(m) -> m
    case Err(e) -> return Err(error = dbError(e))
  }
  for m in members {
    if m.userId == userId {
      return Ok(value = Some(value = m.role))
    }
  }
  return Ok(value = None)
}

/// `DELETE /api/spaces/{id}/members/{userId}`: remove a member. Owner only
/// (404 non-member, 403 other roles). The target must be a member (404) and must
/// not be an owner (409: the creator is the only owner in the MVP, so this also
/// refuses an owner removing themself and covers the store's last-owner guard).
/// The removed member's sessions stay attached to the space; they lose access
/// and their agent callbacks answer "session is not in a space".
pub func removeSpaceMemberHandler(spaceId: in String, userId: in String): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  if not CloudAgents.Spaces.Model.mayApprove(role) {
    return Err(error = Web.forbidden("Only a space owner can remove members"))
  }
  val targetRole = match roleOfMember(spaceId, userId, sc)? {
    case Some(r) -> r
    case None -> return Err(error = Web.notFound("User is not a member of this space"))
  }
  if targetRole == "owner" {
    return Err(error = Web.conflict("A space owner cannot be removed"))
  }
  val removed = match CloudAgents.PgStore.Spaces.removeMember(spaceId, userId, sc) {
    case Ok(b) -> b
    case Err(e) -> return Err(error = dbError(e))
  }
  if not removed {
    return Err(error = Web.notFound("User is not a member of this space"))
  }
  return Ok(
    value = CloudAgents.Spaces.Model.SpaceMember(spaceId = spaceId, userId = userId, role = targetRole).toJson()
  )
}

/// `POST /api/spaces/{id}/members/{userId}/role` body `{role}`: change a member's
/// role to `contributor` or `viewer`. Owner only (404 non-member, 403 other
/// roles), then `role` is validated (400 for `owner` or anything unknown) before
/// any lookup or write. The target must be a member (404) and not an owner (409).
pub func setSpaceMemberRoleHandler(
  spaceId: in String, userId: in String, req: in SetMemberRoleRequest
): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  if not CloudAgents.Spaces.Model.mayApprove(role) {
    return Err(error = Web.forbidden("Only a space owner can change roles"))
  }
  if not (req.role == "contributor" or req.role == "viewer") {
    return Err(error = Web.badRequest("role must be contributor or viewer"))
  }
  val targetRole = match roleOfMember(spaceId, userId, sc)? {
    case Some(r) -> r
    case None -> return Err(error = Web.notFound("User is not a member of this space"))
  }
  if targetRole == "owner" {
    return Err(error = Web.conflict("A space owner's role cannot be changed"))
  }
  val changed = match CloudAgents.PgStore.Spaces.setMemberRole(spaceId, userId, req.role, sc) {
    case Ok(b) -> b
    case Err(e) -> return Err(error = dbError(e))
  }
  if not changed {
    return Err(error = Web.conflict("The member's role could not be changed"))
  }
  return Ok(
    value = CloudAgents.Spaces.Model.SpaceMember(spaceId = spaceId, userId = userId, role = req.role).toJson()
  )
}

/// `POST /api/spaces/{id}/status` body `{status}`: move the space to `done`,
/// `active` (reopen) or `archived`. Owner only (404 non-member, 403 other roles),
/// then `status` must be a known status (400). The move is checked with
/// `canMoveSpace` against the status read now and written only if the space is
/// still in it (`moveSpaceStatus`), so a concurrent change loses with 409. A
/// `planning` space cannot be moved to `active` here (409 "approve a plan
/// first"): a plan approval is the only way out of planning, so the plan gate
/// cannot be bypassed. The same status, an invalid transition, and anything out
/// of `archived` are 409.
pub func setSpaceStatusHandler(spaceId: in String, req: in SetSpaceStatusRequest): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  if not CloudAgents.Spaces.Model.mayApprove(role) {
    return Err(error = Web.forbidden("Only a space owner can change the space status"))
  }
  if not CloudAgents.Spaces.Model.validSpaceStatus(req.status) {
    return Err(error = Web.badRequest("status must be planning, active, done or archived"))
  }
  val space = match CloudAgents.PgStore.Spaces.getSpace(spaceId, sc) {
    case Ok(Some(sp)) -> sp
    case Ok(None) -> return Err(error = Web.notFound("Space not found"))
    case Err(e) -> return Err(error = dbError(e))
  }
  if space.status == "planning" and req.status == "active" {
    return Err(error = Web.conflict("approve a plan first"))
  }
  if not CloudAgents.Spaces.Model.canMoveSpace(space.status, req.status) {
    return Err(error = Web.conflict("Cannot move a space from " + space.status + " to " + req.status))
  }
  val moved = match CloudAgents.PgStore.Spaces.moveSpaceStatus(spaceId, space.status, req.status, sc) {
    case Ok(b) -> b
    case Err(e) -> return Err(error = dbError(e))
  }
  if not moved {
    return Err(error = Web.conflict("The space status changed meanwhile"))
  }
  return Ok(value = "{\"spaceId\":" + str(spaceId) + ",\"status\":" + str(req.status) + "}")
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

/// Plan gate for a NEW session (`createSession` with a `spaceId`), sync and
/// side-effect free so it runs before any session row exists. Order of
/// refusals, none of which writes anything: area (400: non-blank, at most
/// `maxAreaLen`, the limit `attachSessionHandler` uses), membership (404
/// non-member or unknown space), role (403 below contributor), space status
/// (409 "space plan not approved" while `planning` unless the area is
/// `planner`). A space that is `done`/`archived` is refused 409 as well.
pub func spaceGateForNewSession(spaceId: in String, area: in String): Result[Unit, Web.ApiError] {
  if area.trim().length == 0 {
    return Err(error = Web.badRequest("area is required when spaceId is set"))
  }
  if area.length > maxAreaLen {
    return Err(error = Web.badRequest("area is too long (max " + toString(maxAreaLen) + " characters)"))
  }
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  if not CloudAgents.Spaces.Model.mayContribute(role) {
    return Err(error = Web.forbidden("Only an owner or contributor can create sessions in a space"))
  }
  val space = match CloudAgents.PgStore.Spaces.getSpace(spaceId, sc) {
    case Ok(Some(sp)) -> sp
    case Ok(None) -> return Err(error = Web.notFound("Space not found"))
    case Err(e) -> return Err(error = dbError(e))
  }
  if space.status == "planning" {
    if area != "planner" {
      return Err(error = Web.conflict("space plan not approved"))
    }
    return Ok(value = ())
  }
  if space.status != "active" {
    return Err(error = Web.conflict("space is not accepting new sessions"))
  }
  return Ok(value = ())
}

/// Attach the session `createSession` just created (the second half of the
/// gate, same request). The session is the caller's own plain session (just
/// made by them, never an observer or imported one), so the ownership and
/// shareable checks `attachSessionHandler` makes are trivially true and are not
/// repeated; the membership check is inside `attachSession` itself. False from
/// the store (already in a space) cannot happen for a fresh id but is an error
/// here, never a success.
pub func attachNewSession(spaceId: in String, sessionId: in String, area: in String): Result[Unit, Web.ApiError] {
  val attached = match CloudAgents.PgStore.Spaces.attachSession(spaceId, sessionId, area, CloudAgents.Auth.requestScope()) {
    case Ok(b) -> b
    case Err(e) -> return Err(error = dbError(e))
  }
  if not attached {
    return Err(error = Web.conflict("Session is already attached to a space"))
  }
  return Ok(value = ())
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

// ── Part 2: plan, contract, proposals, needs-you ─────────────────────────────
// Same rules as part 1: scope read once, `requireMember` first (non-member 404),
// then the role (403), then validation (400), and only then the store; owner-only
// actions use `mayApprove`, saving a draft uses `mayContribute`.

func listJson(parts: in slice[String]): String {
  return "[" + commaJoin(parts) + "]"
}

/// `POST /api/spaces/{id}/plan`: save a new draft plan version. Owner or
/// contributor (404 non-member, 403 viewer); `body` must not be blank and is at
/// most `maxPlanBodyLen` characters (400).
pub func savePlanDraftHandler(spaceId: in String, req: in SavePlanRequest): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  if not CloudAgents.Spaces.Model.mayContribute(role) {
    return Err(error = Web.forbidden("Only an owner or contributor can save a plan draft"))
  }
  if req.body.trim().length == 0 {
    return Err(error = Web.badRequest("body is required"))
  }
  if req.body.length > maxPlanBodyLen {
    return Err(error = Web.badRequest("body is too long (max " + toString(maxPlanBodyLen) + " characters)"))
  }
  return match CloudAgents.PgStore.Spaces.savePlanDraft(spaceId, req.body, sc.userId, sc) {
    case Ok(p) -> Ok(value = p.toJson())
    case Err(e) -> Err(error = dbError(e))
  }
}

/// `POST /api/spaces/{id}/plan/{version}/approve`: approve a draft. Owner only
/// (404 non-member, 403 other roles). 409 when the version is not a draft
/// (missing, malformed, already approved or superseded) or a higher version is
/// already approved (a stale draft); nothing changes in either case.
pub func approvePlanHandler(spaceId: in String, version: in String): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  if not CloudAgents.Spaces.Model.mayApprove(role) {
    return Err(error = Web.forbidden("Only a space owner can approve a plan"))
  }
  val approved = match CloudAgents.PgStore.Spaces.approvePlan(spaceId, version, sc.userId, sc) {
    case Ok(b) -> b
    case Err(e) -> return Err(error = dbError(e))
  }
  if not approved {
    return Err(error = Web.conflict("That plan version is not an approvable draft"))
  }
  return Ok(value = "{\"spaceId\":" + str(spaceId) + ",\"version\":" + str(version) + ",\"status\":\"approved\"}")
}

/// `GET /api/spaces/{id}/plan`: `approved` (the governing version or null),
/// `latest` (the newest version of any status or null) and every version,
/// oldest first. Any member; 404 for a non-member.
pub func getPlanHandler(spaceId: in String): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  val approved = match CloudAgents.PgStore.Spaces.latestApprovedPlan(spaceId, sc) {
    case Ok(Some(p)) -> p.toJson()
    case Ok(None) -> "null"
    case Err(e) -> return Err(error = dbError(e))
  }
  val all = match CloudAgents.PgStore.Spaces.listPlans(spaceId, sc) {
    case Ok(l) -> l
    case Err(e) -> return Err(error = dbError(e))
  }
  var parts: slice[String] = []
  var latest = "null"
  for p in all {
    val j = p.toJson()
    parts = parts.append(j)
    latest = j
  }
  return Ok(value = "{\"approved\":" + approved + ",\"latest\":" + latest + ",\"versions\":" + listJson(parts) + "}")
}

/// `GET /api/spaces/{id}/contract`: `latest` (current contract version or null)
/// and every version, oldest first. Any member; 404 for a non-member.
pub func getContractHandler(spaceId: in String): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  val all = match CloudAgents.PgStore.Spaces.listContracts(spaceId, sc) {
    case Ok(l) -> l
    case Err(e) -> return Err(error = dbError(e))
  }
  var parts: slice[String] = []
  var latest = "null"
  for c in all {
    val j = c.toJson()
    parts = parts.append(j)
    latest = j
  }
  return Ok(value = "{\"latest\":" + latest + ",\"versions\":" + listJson(parts) + "}")
}

/// `GET /api/spaces/{id}/proposals?status=`: the proposals, oldest first; an
/// empty `status` means all, otherwise it must be open, decided or withdrawn
/// (400). Any member; 404 for a non-member.
pub func listProposalsHandler(spaceId: in String, status: in String): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  if status.length > 0 and not CloudAgents.Spaces.Model.validProposalStatus(status) {
    return Err(error = Web.badRequest("status must be open, decided or withdrawn"))
  }
  val all = match CloudAgents.PgStore.Spaces.listProposals(spaceId, status, sc) {
    case Ok(l) -> l
    case Err(e) -> return Err(error = dbError(e))
  }
  var parts: slice[String] = []
  for p in all {
    parts = parts.append(p.toJson())
  }
  return Ok(value = "{\"proposals\":" + listJson(parts) + "}")
}

/// `POST /api/spaces/{id}/proposals/{pid}/decide`: approve or reject an open
/// proposal. Owner only (404 non-member, 403 other roles), checked before the
/// body: `decision` must be approved or rejected and `reason` non-blank and at
/// most `maxDecisionReasonLen` characters (400).
/// The reason is stored with the decision and echoed in the response. 409 when
/// the proposal is not open (already decided or withdrawn, or unknown), so of two
/// racing owners exactly one wins. An approval must quote `reviewedHash`, the proposal's
/// current `contentHash` (404 for an unknown proposal, 409 for a missing or stale hash);
/// a rejection needs none.
pub func decideProposalHandler(
  spaceId: in String, proposalId: in String, req: in DecideProposalRequest
): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  if not CloudAgents.Spaces.Model.mayApprove(role) {
    return Err(error = Web.forbidden("Only a space owner can decide a proposal"))
  }
  if not CloudAgents.Spaces.Model.validDecision(req.decision) {
    return Err(error = Web.badRequest("decision must be approved or rejected"))
  }
  val reason = req.reason.trim()
  if reason.length == 0 {
    return Err(error = Web.badRequest("reason is required"))
  }
  if reason.length > maxDecisionReasonLen {
    return Err(error = Web.badRequest("reason is too long (max " + toString(maxDecisionReasonLen) + " characters)"))
  }
  // An approval must quote the content hash of the proposal as it stands, so it cannot be
  // given without fetching the proposal. 404 for an unknown proposal, 409 for a stale or
  // missing acknowledgement (re-fetch and review), checked before the write.
  if req.decision == "approved" {
    val current = match CloudAgents.PgStore.Spaces.getProposal(spaceId, proposalId, sc) {
      case Ok(Some(p)) -> p
      case Ok(None) -> return Err(error = Web.notFound("Proposal not found"))
      case Err(e) -> return Err(error = dbError(e))
    }
    if not CloudAgents.Spaces.Model.approvalAcknowledged(req.decision, req.reviewedHash, current.contentHash) {
      return Err(error = Web.conflict("Approval must quote the proposal's current contentHash; fetch the proposal and review it first"))
    }
  }
  return match CloudAgents.PgStore.Spaces.decideProposal(spaceId, proposalId, req.decision, reason, sc.userId, sc) {
    case Ok(Some(p)) -> Ok(value = p.toJson())
    case Ok(None) -> Err(error = Web.conflict("Proposal is not open"))
    case Err(e) -> Err(error = dbError(e))
  }
}

/// `POST /api/spaces/{id}/proposals/{pid}/withdraw`: withdraw an open proposal.
/// Owner only (404 non-member, 403 other roles); 409 when it is not open.
pub func withdrawProposalHandler(spaceId: in String, proposalId: in String): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  if not CloudAgents.Spaces.Model.mayApprove(role) {
    return Err(error = Web.forbidden("Only a space owner can withdraw a proposal"))
  }
  val withdrawn = match CloudAgents.PgStore.Spaces.withdrawProposal(spaceId, proposalId, sc) {
    case Ok(b) -> b
    case Err(e) -> return Err(error = dbError(e))
  }
  if not withdrawn {
    return Err(error = Web.conflict("Proposal is not open"))
  }
  return Ok(value = "{\"id\":" + str(proposalId) + ",\"status\":\"withdrawn\"}")
}

func versionNumber(s: in String): Long {
  return match tryParseLong(s) {
    case Ok(v) -> v
    case Err(_) -> 0.toLong()
  }
}

/// `GET /api/spaces/{id}/needs-you`: what is waiting on the caller, as
/// `{"items":[NeedsYouItem...]}`: the newest plan draft not yet superseded by an
/// approved version, every open proposal, and the pending blocking/review ledger
/// entries of the space's sessions (`inboxForSpace`, which tests membership in
/// SQL since an owner reads other members' sessions here; the owner-scoped
/// `/api/ledger/inbox` is unchanged). Blocking entries first, then oldest first.
/// `actionable` is "true" only when the caller may approve (an owner). Any
/// member; 404 for a non-member.
pub func needsYouHandler(spaceId: in String): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  val actionable = if CloudAgents.Spaces.Model.mayApprove(role) { "true" } else { "false" }
  var items: slice[CloudAgents.Spaces.Model.RankedNeedsYou] = []
  val allPlans = match CloudAgents.PgStore.Spaces.listPlans(spaceId, sc) {
    case Ok(l) -> l
    case Err(e) -> return Err(error = dbError(e))
  }
  var approvedVersion = 0.toLong()
  for p in allPlans {
    if p.status == "approved" and versionNumber(p.version) > approvedVersion {
      approvedVersion = versionNumber(p.version)
    }
  }
  var draft: Option[CloudAgents.Spaces.Model.PlanVersion] = None
  var draftVersion = 0.toLong()
  for p in allPlans {
    val v = versionNumber(p.version)
    if p.status == "draft" and v > approvedVersion and v > draftVersion {
      draft = Some(value = p)
      draftVersion = v
    }
  }
  match draft {
    case Some(p) -> {
      items = items.append(
        CloudAgents.Spaces.Model.RankedNeedsYou(
          item = CloudAgents.Spaces.Model.NeedsYouItem(
            kind = "plan_draft",
            id = p.version,
            title = "Plan draft v" + p.version,
            sessionId = "",
            actionable = actionable,
            createdAt = p.createdAt
          ),
          blocking = false
        )
      )
    }
    case None -> ()
  }
  val open = match CloudAgents.PgStore.Spaces.listProposals(spaceId, "open", sc) {
    case Ok(l) -> l
    case Err(e) -> return Err(error = dbError(e))
  }
  for p in open {
    items = items.append(
      CloudAgents.Spaces.Model.RankedNeedsYou(
        item = CloudAgents.Spaces.Model.NeedsYouItem(
          kind = "proposal",
          id = p.id,
          title = p.title,
          sessionId = p.raisedBySession,
          actionable = actionable,
          createdAt = p.createdAt
        ),
        blocking = false
      )
    )
  }
  val entries = match CloudAgents.PgStore.Ledger.inboxForSpace(spaceId, sc) {
    case Ok(l) -> l
    case Err(e) -> return Err(error = dbError(e))
  }
  for e in entries {
    items = items.append(
      CloudAgents.Spaces.Model.RankedNeedsYou(
        item = CloudAgents.Spaces.Model.NeedsYouItem(
          kind = "ledger_entry",
          id = e.ledgerEntry.id,
          title = e.ledgerEntry.summary,
          sessionId = e.ledgerEntry.sessionId,
          actionable = actionable,
          createdAt = e.ledgerEntry.createdAt
        ),
        blocking = e.ledgerEntry.severity == "blocking"
      )
    )
  }
  var parts: slice[String] = []
  for it in CloudAgents.Spaces.Model.orderNeedsYou(items) {
    parts = parts.append(it.toJson())
  }
  return Ok(value = "{\"items\":" + listJson(parts) + "}")
}

// ── Part 3: transcript read, pause and redirect ──────────────────────────────
// A session of the space belongs to whichever member attached it, so these use
// space-scoped store calls (`getSessionInSpace`, `requestCancelInSpace`,
// `addFeedbackInSpace`) whose SQL tests the caller's membership and the session's
// attachment. The owner-scoped originals (`requestCancel`, `giveFeedback`) are not
// loosened. Order is always: `requireMember` (404), role (403), validation (400),
// then the store; a session that is not in this space is 404 whatever else holds.

/// `GET /api/spaces/{id}/sessions/{sid}/messages`: the session's transcript,
/// oldest first, as `{"messages":[...]}`. Any member. `listMessagesInSession` has
/// no gate of its own, so the session is read through `getSessionInSpace` FIRST:
/// a non-member, a removed member, a session of another space or an unknown id
/// all get 404 and no data.
pub func spaceMessagesHandler(spaceId: in String, sessionId: in String): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  val found = match CloudAgents.PgStore.Sessions.getSessionInSpace(spaceId, sessionId, sc) {
    case Ok(s) -> s
    case Err(e) -> return Err(error = dbError(e))
  }
  match found {
    case None -> return Err(error = Web.notFound("Session not found"))
    case Some(_) -> ()
  }
  val msgs = match CloudAgents.PgStore.Messages.listMessagesInSession(sessionId, sc) {
    case Ok(l) -> l
    case Err(e) -> return Err(error = dbError(e))
  }
  var parts: slice[String] = []
  for m in msgs {
    parts = parts.append(m.toJson())
  }
  return Ok(value = "{\"messages\":" + listJson(parts) + "}")
}

/// The DB half of a pause: sets the session's cancel marker when a run is in
/// progress and answers whether one was (true) or not (false). Owner only (404
/// non-member, 403 other roles); 404 for a session that is not in the space.
/// This does NOT stop the container: the cancel marker only keeps a run that has
/// not created its container from starting it. Stopping a running container needs
/// `CloudAgents.Docker`, which a handler package cannot import (no async here, and
/// @test_module suites could not load it), so the `/pause` route in `src/main.l`
/// calls `CloudAgents.Handlers.stopPausedRun` after this returns true.
pub func pauseSessionMarker(spaceId: in String, sessionId: in String): Result[Bool, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  if not CloudAgents.Spaces.Model.mayApprove(role) {
    return Err(error = Web.forbidden("Only a space owner can pause a session"))
  }
  val found = match CloudAgents.PgStore.Sessions.getSessionInSpace(spaceId, sessionId, sc) {
    case Ok(s) -> s
    case Err(e) -> return Err(error = dbError(e))
  }
  match found {
    case None -> return Err(error = Web.notFound("Session not found"))
    case Some(_) -> ()
  }
  return match CloudAgents.PgStore.Sessions.requestCancelInSpace(spaceId, sessionId, sc) {
    case Ok(b) -> Ok(value = b)
    case Err(e) -> Err(error = dbError(e))
  }
}

/// The body of a pause answer: `paused` and `active` are both the string "true" when
/// a run was in progress and is being stopped, both "false" when the session was not
/// running (not an error, nothing changes). Scalars cross JSON as strings.
pub func pauseAnswerJson(sessionId: in String, active: in Bool): String {
  val flag = if active { "true" } else { "false" }
  return "{\"sessionId\":" + str(sessionId) + ",\"paused\":\"" + flag + "\",\"active\":\"" + flag + "\"}"
}

/// `POST /api/spaces/{id}/sessions/{sid}/pause` (see `pauseSessionMarker`).
pub func pauseSessionHandler(spaceId: in String, sessionId: in String): Result[String, Web.ApiError] {
  val active = pauseSessionMarker(spaceId, sessionId)?
  return Ok(value = pauseAnswerJson(sessionId, active))
}

/// `POST /api/spaces/{id}/sessions/{sid}/redirect` body `{body}`: store a ledger
/// feedback of kind `directive` on the session, delivered at its next run start
/// (the prompt nudge) or by `ledger_check_feedback`. Owner only (404 non-member,
/// 403 other roles), checked before the body, which must pass the ledger's own
/// feedback validation (non-blank, at most 8000 characters) (400); 404 for a
/// session that is not in the space. Attributed to the caller.
pub func redirectSessionHandler(
  spaceId: in String, sessionId: in String, req: in RedirectRequest
): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val role = requireMember(spaceId, sc)?
  if not CloudAgents.Spaces.Model.mayApprove(role) {
    return Err(error = Web.forbidden("Only a space owner can redirect a session"))
  }
  match CloudAgents.Ledger.Model.validateFeedback("directive", req.body) {
    case Ok(_) -> ()
    case Err(msg) -> return Err(error = Web.badRequest(msg))
  }
  val stored = match CloudAgents.PgStore.Ledger.addFeedbackInSpace(spaceId, sessionId, sc, "directive", req.body, sc.userId) {
    case Ok(f) -> f
    case Err(e) -> return Err(error = dbError(e))
  }
  return match stored {
    case Some(f) -> Ok(value = f.toJson())
    case None -> Err(error = Web.notFound("Session not found"))
  }
}
