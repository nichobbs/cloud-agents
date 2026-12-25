//! CloudAgents.PgStore.Spaces — the Postgres store for feature spaces, their
//! members and the sessions attached to them (migration 0014_spaces).
//!
//! Spaces are tenant-scoped (forced RLS on `tenant_id`); within a tenant a
//! space is visible only to its members. That is enforced here, in SQL, by
//! joining or filtering on `space_members` for the caller (`sc.userId`), never
//! left to a handler:
//! - reads return nothing for a non-member (`getSpace` = None, lists skip it);
//! - writes (`addMember`, `removeMember`, `attachSession`, `setSpaceStatus`)
//!   take effect only when the caller is a member; owner-only rules are the
//!   handler's call through `memberRole`;
//! - `createSpace` writes the space and its owner member in one unit;
//! - `removeMember` never removes the last owner: it first takes a row lock on
//!   the space (`lockSpaceSql`), serialising concurrent removals in that space,
//!   then DELETEs with the owner count evaluated after the lock (a fresh
//!   READ COMMITTED snapshot), so two simultaneous removals cannot both pass;
//! - `setMemberRole` and `moveSpaceStatus` take the same space lock; the first never
//!   rewrites an `owner` row, the second only moves a space still in the stated status;
//! - several members may hold the `owner` role; `spaces.owner_user_id` is the
//!   creator and informational only.
//! - `addMember` (False) and `setSpaceStatus` (Unit) are silent no-ops for a
//!   non-member caller: handlers must gate with `memberRole` first.
@runtime_checked
package CloudAgents.PgStore.Spaces

import Std.Core
import Std.Uuid
import Db
import CloudAgents.Pg
import CloudAgents.PgStore
import CloudAgents.Repository.Types
import CloudAgents.Spaces.Model
import CloudAgents.Db

func newId(): String {
  return Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

func spaceCols(): String {
  return "s.id AS id, s.name AS name, s.owner_user_id AS owner_user_id, s.source_ref AS source_ref, " +
    "s.status AS status, " +
    CloudAgents.Pg.msOut("s.created_at") +
    " AS created_at, " +
    CloudAgents.Pg.msOut("s.updated_at") +
    " AS updated_at"
}

/// The caller is a member of `s`.
func memberOfS(userParam: in String): String {
  return "EXISTS (SELECT 1 FROM space_members m WHERE m.tenant_id = s.tenant_id AND m.space_id = s.id " +
    "AND m.user_id = " + userParam + ")"
}

func toSpace(r: in DbRow): CloudAgents.Spaces.Model.Space {
  return CloudAgents.Spaces.Model.Space(
    id = CloudAgents.PgStore.col(r, "id"),
    name = CloudAgents.PgStore.col(r, "name"),
    ownerUserId = CloudAgents.PgStore.col(r, "owner_user_id"),
    sourceRef = CloudAgents.PgStore.col(r, "source_ref"),
    status = CloudAgents.PgStore.col(r, "status"),
    createdAt = CloudAgents.PgStore.col(r, "created_at"),
    updatedAt = CloudAgents.PgStore.col(r, "updated_at")
  )
}

/// Create a space in status `planning`, with the caller as its owner member,
/// in one transaction. `owner_user_id` records the creator and is informational:
/// authority comes from the `owner` role in `space_members`.
pub func createSpace(
  name: in String, sourceRef: in String, sc: in CloudAgents.Pg.TenantScope
): Result[CloudAgents.Spaces.Model.Space, CloudAgents.Db.DbError] {
  val id = newId()
  val ts = CloudAgents.Repository.Types.nowMillis()
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  CloudAgents.PgStore.ex(u, "INSERT INTO spaces (id, name, owner_user_id, source_ref, status, created_at, updated_at) " + "VALUES (@p0, @p1, @p2, @p3, 'planning', " + CloudAgents.Pg.msIn(4) + ", " + CloudAgents.Pg.msIn(4) + ")", [id, name, sc.userId, sourceRef, ts])?
  CloudAgents.PgStore.ex(u, "INSERT INTO space_members (space_id, user_id, role) VALUES (@p0, @p1, 'owner')", [id, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  return Ok(
    value = CloudAgents.Spaces.Model.Space(
      id = id,
      name = name,
      ownerUserId = sc.userId,
      sourceRef = sourceRef,
      status = "planning",
      createdAt = ts,
      updatedAt = ts
    )
  )
}

/// The spaces the caller is a member of, most recently updated first.
pub func listSpaces(
  sc: in CloudAgents.Pg.TenantScope
): Result[slice[CloudAgents.Spaces.Model.Space], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT " + spaceCols() + " FROM spaces s WHERE " + memberOfS("@p0") + " ORDER BY s.updated_at DESC, s.id COLLATE \"C\"", [sc.userId])?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[CloudAgents.Spaces.Model.Space] = []
  for r in rows {
    acc = acc.append(toSpace(r))
  }
  return Ok(value = acc)
}

/// A space with the caller's role in it.
pub record SpaceWithRole {
  pub space: CloudAgents.Spaces.Model.Space
  pub role: String
}

/// The spaces the caller is a member of with the caller's role in each, most
/// recently updated first, in ONE query (the role comes from the membership join,
/// so a list needs no per-space `memberRole`).
pub func listSpacesWithRole(
  sc: in CloudAgents.Pg.TenantScope
): Result[slice[SpaceWithRole], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT " + spaceCols() + ", me.role AS my_role FROM spaces s JOIN space_members me ON me.tenant_id = s.tenant_id " + "AND me.space_id = s.id AND me.user_id = @p0 ORDER BY s.updated_at DESC, s.id COLLATE \"C\"", [sc.userId])?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[SpaceWithRole] = []
  for r in rows {
    acc = acc.append(SpaceWithRole(space = toSpace(r), role = CloudAgents.PgStore.col(r, "my_role")))
  }
  return Ok(value = acc)
}

/// One space, or None when it does not exist or the caller is not a member.
pub func getSpace(
  spaceId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[CloudAgents.Spaces.Model.Space], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT " + spaceCols() + " FROM spaces s WHERE s.id = @p0 AND " + memberOfS("@p1"), [spaceId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(value = Some(value = toSpace(rows[0])))
}

/// The caller's role in the space, or None when not a member.
pub func memberRole(
  spaceId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[String], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT role FROM space_members WHERE space_id = @p0 AND user_id = @p1", [spaceId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(value = Some(value = CloudAgents.PgStore.col(rows[0], "role")))
}

/// The space's members (empty for a non-member caller), owners first then by user id.
pub func listMembers(
  spaceId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[slice[CloudAgents.Spaces.Model.SpaceMember], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT m.space_id AS space_id, m.user_id AS user_id, m.role AS role FROM space_members m " + "WHERE m.space_id = @p0 AND EXISTS (SELECT 1 FROM space_members me WHERE me.tenant_id = m.tenant_id " + "AND me.space_id = m.space_id AND me.user_id = @p1) " + "ORDER BY (m.role <> 'owner'), m.user_id COLLATE \"C\"", [spaceId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[CloudAgents.Spaces.Model.SpaceMember] = []
  for r in rows {
    acc = acc.append(
      CloudAgents.Spaces.Model.SpaceMember(
        spaceId = CloudAgents.PgStore.col(r, "space_id"),
        userId = CloudAgents.PgStore.col(r, "user_id"),
        role = CloudAgents.PgStore.col(r, "role")
      )
    )
  }
  return Ok(value = acc)
}

/// Add a member (no change if already one). Takes effect only when the caller
/// is a member of the space; whether they may add is the handler's rule. True
/// when a row was inserted, false when the user was already a member (or the
/// caller is not a member): an existing role is never changed.
pub func addMember(
  spaceId: in String, userId: in String, role: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Bool, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val n = CloudAgents.PgStore.ex(u, "INSERT INTO space_members (space_id, user_id, role) " + "SELECT s.id, @p1, @p2 FROM spaces s WHERE s.id = @p0 AND " + memberOfS("@p3") + " ON CONFLICT (tenant_id, space_id, user_id) DO NOTHING", [spaceId, userId, role, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n > 0)
}

/// The statement `removeMember` runs first to serialise removals per space.
pub func lockSpaceSql(): String {
  return "SELECT id FROM spaces WHERE id = @p0 FOR UPDATE"
}

/// Remove a member. False when nothing was removed: the user is not a member,
/// the caller is not one, or it would remove the space's last owner (any role
/// `owner` counts, not just `spaces.owner_user_id`). The space row is locked
/// first so concurrent removals queue and each sees the other's result.
/// Handlers must gate with `memberRole` first.
pub func removeMember(
  spaceId: in String, userId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Bool, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  CloudAgents.PgStore.q(u, lockSpaceSql(), [spaceId])?
  val n = CloudAgents.PgStore.ex(u, "DELETE FROM space_members t WHERE t.space_id = @p0 AND t.user_id = @p1 " + "AND EXISTS (SELECT 1 FROM space_members me WHERE me.tenant_id = t.tenant_id AND me.space_id = t.space_id " + "AND me.user_id = @p2) " + "AND (t.role <> 'owner' OR (SELECT count(*) FROM space_members o WHERE o.tenant_id = t.tenant_id " + "AND o.space_id = t.space_id AND o.role = 'owner') > 1)", [spaceId, userId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n > 0)
}

/// Attach a session to a space under an area label. False when the session is
/// already in a space (the `(tenant, session)` key) or the caller is not a member.
pub func attachSession(
  spaceId: in String, sessionId: in String, area: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Bool, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val n = CloudAgents.PgStore.ex(u, "INSERT INTO space_sessions (space_id, session_id, area) " + "SELECT s.id, @p1, @p2 FROM spaces s WHERE s.id = @p0 AND " + memberOfS("@p3") + " ON CONFLICT (tenant_id, session_id) DO NOTHING", [spaceId, sessionId, area, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n > 0)
}

/// The sessions attached to the space (empty for a non-member caller).
pub func listSpaceSessions(
  spaceId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[slice[CloudAgents.Spaces.Model.SpaceSession], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT x.space_id AS space_id, x.session_id AS session_id, x.area AS area FROM space_sessions x " + "WHERE x.space_id = @p0 AND EXISTS (SELECT 1 FROM space_members me WHERE me.tenant_id = x.tenant_id " + "AND me.space_id = x.space_id AND me.user_id = @p1) ORDER BY x.session_id COLLATE \"C\"", [spaceId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[CloudAgents.Spaces.Model.SpaceSession] = []
  for r in rows {
    acc = acc.append(
      CloudAgents.Spaces.Model.SpaceSession(
        spaceId = CloudAgents.PgStore.col(r, "space_id"),
        sessionId = CloudAgents.PgStore.col(r, "session_id"),
        area = CloudAgents.PgStore.col(r, "area")
      )
    )
  }
  return Ok(value = acc)
}

/// An attached session as the space's session list shows it. `lastActivity` is
/// the session's last message time (epoch millis text), the same value the
/// session list orders by.
@generate(Json)
pub record SpaceSessionRow {
  pub sessionId: String
  pub area: String
  pub status: String
  pub harness: String
  pub lastActivity: String
}

/// The sessions attached to the space with their status, harness and last
/// activity (empty for a non-member caller: the membership test is in the SQL,
/// and the session rows are read through the space link, not by owner).
pub func listSpaceSessionRows(
  spaceId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[slice[SpaceSessionRow], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT x.session_id AS session_id, x.area AS area, s.status AS status, s.harness AS harness, " + CloudAgents.Pg.msOut("s.last_message_at") + " AS last_activity FROM space_sessions x " + "JOIN sessions s ON s.tenant_id = x.tenant_id AND s.id = x.session_id " + "WHERE x.space_id = @p0 AND EXISTS (SELECT 1 FROM space_members me WHERE me.tenant_id = x.tenant_id " + "AND me.space_id = x.space_id AND me.user_id = @p1) ORDER BY s.last_message_at DESC, x.session_id COLLATE \"C\"", [spaceId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[SpaceSessionRow] = []
  for r in rows {
    acc = acc.append(
      SpaceSessionRow(
        sessionId = CloudAgents.PgStore.col(r, "session_id"),
        area = CloudAgents.PgStore.col(r, "area"),
        status = CloudAgents.PgStore.col(r, "status"),
        harness = CloudAgents.PgStore.col(r, "harness"),
        lastActivity = CloudAgents.PgStore.col(r, "last_activity")
      )
    )
  }
  return Ok(value = acc)
}

/// The id of the space the session is attached to, when the caller is a member of it.
pub func spaceOfSession(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[String], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT x.space_id AS space_id FROM space_sessions x WHERE x.session_id = @p0 " + "AND EXISTS (SELECT 1 FROM space_members me WHERE me.tenant_id = x.tenant_id " + "AND me.space_id = x.space_id AND me.user_id = @p1)", [sessionId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(value = Some(value = CloudAgents.PgStore.col(rows[0], "space_id")))
}

/// Where an agent callback's session sits: its space, its area label and the
/// caller's role in that space.
pub record SessionSpace {
  pub spaceId: String
  pub area: String
  pub role: String
}

/// The space of `sessionId`, the session's area and the caller's role, in ONE
/// single-row query, when the caller is a member of that space; None otherwise
/// (not attached, or the caller is not a member: the two are indistinguishable).
/// Replaces `spaceOfSession` + `memberRole` + `listSpaceSessions` on the callback path.
pub func resolveSessionSpace(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[SessionSpace], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT x.space_id AS space_id, x.area AS area, me.role AS my_role FROM space_sessions x " + "JOIN space_members me ON me.tenant_id = x.tenant_id AND me.space_id = x.space_id AND me.user_id = @p1 " + "WHERE x.session_id = @p0", [sessionId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(
    value = Some(
      value = SessionSpace(
        spaceId = CloudAgents.PgStore.col(rows[0], "space_id"),
        area = CloudAgents.PgStore.col(rows[0], "area"),
        role = CloudAgents.PgStore.col(rows[0], "my_role")
      )
    )
  )
}

/// Set a space's status (the caller must be a member; transition rules are
/// `CloudAgents.Spaces.Model.canMoveSpace`, applied by the caller).
pub func setSpaceStatus(
  spaceId: in String, status: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Unit, CloudAgents.Db.DbError] {
  val ts = CloudAgents.Repository.Types.nowMillis()
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  CloudAgents.PgStore.ex(u, "UPDATE spaces s SET status = @p1, updated_at = " + CloudAgents.Pg.msIn(3) + " WHERE s.id = @p0 AND " + memberOfS("@p2"), [spaceId, status, sc.userId, ts])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = ())
}

/// Change a non-owner member's role. True when a row changed; false when the
/// target is not a member, the target's current role is `owner` (an owner row is
/// never rewritten here), or the caller is not a member of the space. The space
/// row is locked first (the same lock `removeMember` takes), so a role change
/// and a removal in one space queue and each sees the other's result. The
/// membership test for the CALLER is in the SQL; who may change a role (an
/// owner) and the vocabulary of `role` are the handler's job: gate with
/// `memberRole` and `validMemberRole` first.
pub func setMemberRole(
  spaceId: in String, userId: in String, role: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Bool, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  CloudAgents.PgStore.q(u, lockSpaceSql(), [spaceId])?
  val n = CloudAgents.PgStore.ex(u, "UPDATE space_members t SET role = @p2 WHERE t.space_id = @p0 AND t.user_id = @p1 " + "AND t.role <> 'owner' AND EXISTS (SELECT 1 FROM space_members me WHERE me.tenant_id = t.tenant_id " + "AND me.space_id = t.space_id AND me.user_id = @p3)", [spaceId, userId, role, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n > 0)
}

/// Move a space from status `from` to `to`, only if it is still in `from`
/// (`UPDATE ... WHERE status = @from`), under the space row lock, so of two
/// concurrent changes the second sees the first's result and loses (false).
/// False as well for an unknown space or a caller who is not a member.
/// Whether `from -> to` is a legal move (`canMoveSpace`) and who may ask are the
/// handler's job; this never bypasses them, it only makes the check-then-write
/// atomic. `setSpaceStatus` (unconditional) is unchanged.
pub func moveSpaceStatus(
  spaceId: in String, from: in String, to: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Bool, CloudAgents.Db.DbError] {
  val ts = CloudAgents.Repository.Types.nowMillis()
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  CloudAgents.PgStore.q(u, lockSpaceSql(), [spaceId])?
  val n = CloudAgents.PgStore.ex(u, "UPDATE spaces s SET status = @p2, updated_at = " + CloudAgents.Pg.msIn(4) + " WHERE s.id = @p0 AND s.status = @p1 AND " + memberOfS("@p3"), [spaceId, from, to, sc.userId, ts])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n > 0)
}

// ── Plans, contract and proposals ────────────────────────────────────────────
//
// Concurrency, stated exactly. Postgres runs READ COMMITTED. Every write below
// that numbers a version or decides something first takes a row lock on the
// space (`lockMemberSpace`, `SELECT ... FOR UPDATE`, in the same unit), so
// concurrent savePlanDraft / approvePlan / decideProposal calls on one space
// queue behind each other and each computes `max(version)+1` after the
// previous holder committed. Guaranteed: writers in one space are serialised,
// a proposal is decided at most once (the `UPDATE ... WHERE status = 'open'`
// row count decides, a second decider gets None), and an approved decision
// adds at most one contract/plan version. The `(tenant, space, version)`
// primary key is the backstop: a violated key is an error, never a duplicate.
// Not guaranteed: anything across spaces (not needed), or against a writer that
// bypasses this package. The harness has no threads, so only the sequential
// double-decide is tested, not a true two-caller race.
// Every function takes the caller's scope and acts only if the caller is a
// member of the space; role rules (who may approve) are the handlers' job.

/// Lock the space row if the caller is a member. False (and nothing locked)
/// for a missing space or a non-member. Same-unit lock; released at commit.
func lockMemberSpace(u: in CloudAgents.PgStore.PgUnit, spaceId: in String, userId: in String): Result[Bool, CloudAgents.Db.DbError] {
  val rows = CloudAgents.PgStore.q(u, "SELECT s.id AS id FROM spaces s WHERE s.id = @p0 AND " + memberOfS("@p1") + " FOR UPDATE", [spaceId, userId])?
  return Ok(value = rows.length > 0)
}

func notMember(): CloudAgents.Db.DbError {
  return CloudAgents.Db.ValidationFailed(message = "space not found or caller is not a member")
}

func planCols(): String {
  return "p.space_id AS space_id, p.version::text AS version, p.body AS body, p.status AS status, " +
    "p.created_by AS created_by, p.approved_by AS approved_by, " +
    CloudAgents.Pg.msOut("p.created_at") +
    " AS created_at, " +
    CloudAgents.Pg.msOut("p.approved_at") +
    " AS approved_at"
}

func toPlan(r: in DbRow): CloudAgents.Spaces.Model.PlanVersion {
  return CloudAgents.Spaces.Model.PlanVersion(
    spaceId = CloudAgents.PgStore.col(r, "space_id"),
    version = CloudAgents.PgStore.col(r, "version"),
    body = CloudAgents.PgStore.col(r, "body"),
    status = CloudAgents.PgStore.col(r, "status"),
    createdBy = CloudAgents.PgStore.col(r, "created_by"),
    approvedBy = CloudAgents.PgStore.col(r, "approved_by"),
    createdAt = CloudAgents.PgStore.col(r, "created_at"),
    approvedAt = CloudAgents.PgStore.col(r, "approved_at")
  )
}

func contractCols(): String {
  return "c.space_id AS space_id, c.version::text AS version, c.body AS body, c.proposal_id AS proposal_id, " +
    CloudAgents.Pg.msOut("c.created_at") +
    " AS created_at"
}

func toContract(r: in DbRow): CloudAgents.Spaces.Model.ContractVersion {
  return CloudAgents.Spaces.Model.ContractVersion(
    spaceId = CloudAgents.PgStore.col(r, "space_id"),
    version = CloudAgents.PgStore.col(r, "version"),
    body = CloudAgents.PgStore.col(r, "body"),
    proposalId = CloudAgents.PgStore.col(r, "proposal_id"),
    createdAt = CloudAgents.PgStore.col(r, "created_at")
  )
}

func proposalCols(): String {
  return "x.id AS id, x.space_id AS space_id, x.kind AS kind, x.status AS status, x.title AS title, " +
    "x.detail AS detail, x.options_json AS options_json, x.recommendation AS recommendation, " +
    "x.proposed_body AS proposed_body, x.raised_by_session AS raised_by_session, " +
    "x.raised_by_user AS raised_by_user, x.decision AS decision, x.decided_by AS decided_by, " +
    "x.reason AS reason, " +
    CloudAgents.Pg.msOut("x.created_at") +
    " AS created_at, " +
    CloudAgents.Pg.msOut("x.decided_at") +
    " AS decided_at"
}

func toProposal(r: in DbRow): CloudAgents.Spaces.Model.Proposal {
  return CloudAgents.Spaces.Model.Proposal(
    id = CloudAgents.PgStore.col(r, "id"),
    spaceId = CloudAgents.PgStore.col(r, "space_id"),
    kind = CloudAgents.PgStore.col(r, "kind"),
    status = CloudAgents.PgStore.col(r, "status"),
    title = CloudAgents.PgStore.col(r, "title"),
    detail = CloudAgents.PgStore.col(r, "detail"),
    optionsJson = CloudAgents.PgStore.col(r, "options_json"),
    recommendation = CloudAgents.PgStore.col(r, "recommendation"),
    proposedBody = CloudAgents.PgStore.col(r, "proposed_body"),
    raisedBySession = CloudAgents.PgStore.col(r, "raised_by_session"),
    raisedByUser = CloudAgents.PgStore.col(r, "raised_by_user"),
    decision = CloudAgents.PgStore.col(r, "decision"),
    decidedBy = CloudAgents.PgStore.col(r, "decided_by"),
    reason = CloudAgents.PgStore.col(r, "reason"),
    createdAt = CloudAgents.PgStore.col(r, "created_at"),
    decidedAt = CloudAgents.PgStore.col(r, "decided_at"),
    contentHash = CloudAgents.Spaces.Model.proposalContentHash(
      CloudAgents.PgStore.col(r, "kind"),
      CloudAgents.PgStore.col(r, "title"),
      CloudAgents.PgStore.col(r, "detail"),
      CloudAgents.PgStore.col(r, "options_json"),
      CloudAgents.PgStore.col(r, "recommendation"),
      CloudAgents.PgStore.col(r, "proposed_body")
    )
  )
}

/// The caller is a member of the space that owns row alias `t`.
func memberOfRow(t: in String, userParam: in String): String {
  return "EXISTS (SELECT 1 FROM space_members me WHERE me.tenant_id = " + t + ".tenant_id AND me.space_id = " + t + ".space_id " +
    "AND me.user_id = " + userParam + ")"
}

/// Save a new draft plan version (max version + 1, under the space lock).
/// Err (ValidationFailed) when the space does not exist or the caller is not a member.
pub func savePlanDraft(
  spaceId: in String, body: in String, createdBy: in String, sc: in CloudAgents.Pg.TenantScope
): Result[CloudAgents.Spaces.Model.PlanVersion, CloudAgents.Db.DbError] {
  val ts = CloudAgents.Repository.Types.nowMillis()
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  if not lockMemberSpace(u, spaceId, sc.userId)? {
    return Err(error = notMember())
  }
  val rows = CloudAgents.PgStore.q(u, "INSERT INTO space_plans (space_id, version, body, status, created_by, created_at) " + "SELECT @p0, coalesce(max(version), 0) + 1, @p1, 'draft', @p2, " + CloudAgents.Pg.msIn(3) + " FROM space_plans WHERE space_id = @p0 " + "RETURNING space_id, version::text AS version, body, status, created_by, approved_by, " + CloudAgents.Pg.msOut("created_at") + " AS created_at, " + CloudAgents.Pg.msOut("approved_at") + " AS approved_at", [spaceId, body, createdBy, ts])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = toPlan(rows[0]))
}

/// Approve a draft plan version: it becomes `approved`, the previously approved
/// version becomes `superseded`, and a `planning` space moves to `active`; all in
/// one unit under the space lock. False (nothing changed) when the version is not
/// a draft (missing, already approved or superseded, malformed), the caller is
/// not a member, or an already-approved version of the space is numerically higher
/// than this draft (a stale draft never replaces a newer approved plan; the handler
/// answers 409). The check runs after the space lock, in the approving UPDATE itself.
pub func approvePlan(
  spaceId: in String, version: in String, approvedBy: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Bool, CloudAgents.Db.DbError] {
  val ts = CloudAgents.Repository.Types.nowMillis()
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  if not lockMemberSpace(u, spaceId, sc.userId)? {
    return Ok(value = false)
  }
  val n = CloudAgents.PgStore.ex(u, "UPDATE space_plans SET status = 'approved', approved_by = @p2, approved_at = " + CloudAgents.Pg.msIn(3) + " WHERE space_id = @p0 AND version::text = @p1 AND status = 'draft' " + "AND NOT EXISTS (SELECT 1 FROM space_plans o WHERE o.tenant_id = space_plans.tenant_id AND o.space_id = space_plans.space_id " + "AND o.status = 'approved' AND o.version > space_plans.version)", [spaceId, version, approvedBy, ts])?
  if n == 0 {
    return Ok(value = false)
  }
  CloudAgents.PgStore.ex(u, "UPDATE space_plans SET status = 'superseded' WHERE space_id = @p0 AND status = 'approved' AND version::text <> @p1", [spaceId, version])?
  CloudAgents.PgStore.ex(u, "UPDATE spaces SET status = 'active', updated_at = " + CloudAgents.Pg.msIn(1) + " WHERE id = @p0 AND status = 'planning'", [spaceId, ts])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = true)
}

/// The newest 500 plan versions, oldest first (empty for a non-member caller).
pub func listPlans(
  spaceId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[slice[CloudAgents.Spaces.Model.PlanVersion], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT * FROM (SELECT " + planCols() + " FROM space_plans p WHERE p.space_id = @p0 AND " + memberOfRow("p", "@p1") + " ORDER BY p.version DESC LIMIT 500) n ORDER BY n.version::bigint", [spaceId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[CloudAgents.Spaces.Model.PlanVersion] = []
  for r in rows {
    acc = acc.append(toPlan(r))
  }
  return Ok(value = acc)
}

/// The approved plan version, if any (None for a non-member caller).
pub func latestApprovedPlan(
  spaceId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[CloudAgents.Spaces.Model.PlanVersion], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT " + planCols() + " FROM space_plans p WHERE p.space_id = @p0 AND p.status = 'approved' AND " + memberOfRow("p", "@p1") + " ORDER BY p.version DESC LIMIT 1", [spaceId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(value = Some(value = toPlan(rows[0])))
}

/// The newest 500 contract versions, oldest first (empty for a non-member caller).
pub func listContracts(
  spaceId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[slice[CloudAgents.Spaces.Model.ContractVersion], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT * FROM (SELECT " + contractCols() + " FROM space_contracts c WHERE c.space_id = @p0 AND " + memberOfRow("c", "@p1") + " ORDER BY c.version DESC LIMIT 500) n ORDER BY n.version::bigint", [spaceId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[CloudAgents.Spaces.Model.ContractVersion] = []
  for r in rows {
    acc = acc.append(toContract(r))
  }
  return Ok(value = acc)
}

/// The newest contract version, if any (None for a non-member caller).
pub func currentContract(
  spaceId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[CloudAgents.Spaces.Model.ContractVersion], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT " + contractCols() + " FROM space_contracts c WHERE c.space_id = @p0 AND " + memberOfRow("c", "@p1") + " ORDER BY c.version DESC LIMIT 1", [spaceId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(value = Some(value = toContract(rows[0])))
}

/// Raise a proposal: assigns the id and `createdAt`, forces status `open` and
/// clears any decision fields. Err (ValidationFailed) when the space does not
/// exist or the caller is not a member; an invalid kind fails the CHECK (Err).
pub func raiseProposal(
  p: in CloudAgents.Spaces.Model.Proposal, sc: in CloudAgents.Pg.TenantScope
): Result[CloudAgents.Spaces.Model.Proposal, CloudAgents.Db.DbError] {
  val id = newId()
  val ts = CloudAgents.Repository.Types.nowMillis()
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val n = CloudAgents.PgStore.ex(u, "INSERT INTO space_proposals (id, space_id, kind, status, title, detail, options_json, recommendation, " + "proposed_body, raised_by_session, raised_by_user, created_at) " + "SELECT @p0, s.id, @p2, 'open', @p3, @p4, @p5, @p6, @p7, @p8, @p9, " + CloudAgents.Pg.msIn(10) + " FROM spaces s WHERE s.id = @p1 AND " + memberOfS("@p11"), [id, p.spaceId, p.kind, p.title, p.detail, p.optionsJson, p.recommendation, p.proposedBody, p.raisedBySession, p.raisedByUser, ts, sc.userId])?
  if n == 0 {
    return Err(error = notMember())
  }
  CloudAgents.PgStore.commit(u)?
  return Ok(
    value = CloudAgents.Spaces.Model.Proposal(
      id = id,
      spaceId = p.spaceId,
      kind = p.kind,
      status = "open",
      title = p.title,
      detail = p.detail,
      optionsJson = p.optionsJson,
      recommendation = p.recommendation,
      proposedBody = p.proposedBody,
      raisedBySession = p.raisedBySession,
      raisedByUser = p.raisedByUser,
      decision = "",
      decidedBy = "",
      reason = "",
      createdAt = toString(ts),
      decidedAt = "",
      contentHash = CloudAgents.Spaces.Model.proposalContentHash(p.kind, p.title, p.detail, p.optionsJson, p.recommendation, p.proposedBody)
    )
  )
}

/// The space's newest 500 proposals, oldest first; `status` "" = all (empty for a non-member caller).
pub func listProposals(
  spaceId: in String, status: in String, sc: in CloudAgents.Pg.TenantScope
): Result[slice[CloudAgents.Spaces.Model.Proposal], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT * FROM (SELECT " + proposalCols() + " FROM space_proposals x WHERE x.space_id = @p0 AND (@p2 = '' OR x.status = @p2) AND " + memberOfRow("x", "@p1") + " ORDER BY x.created_at DESC, x.id COLLATE \"C\" DESC LIMIT 500) n ORDER BY n.created_at::bigint, n.id COLLATE \"C\"", [spaceId, sc.userId, status])?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[CloudAgents.Spaces.Model.Proposal] = []
  for r in rows {
    acc = acc.append(toProposal(r))
  }
  return Ok(value = acc)
}

/// One proposal of the space, or None when it does not exist there or the caller is not a member.
pub func getProposal(
  spaceId: in String, proposalId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[CloudAgents.Spaces.Model.Proposal], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT " + proposalCols() + " FROM space_proposals x WHERE x.space_id = @p0 AND x.id = @p2 AND " + memberOfRow("x", "@p1"), [spaceId, sc.userId, proposalId])?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(value = Some(value = toProposal(rows[0])))
}

/// Decide an open proposal. None (nothing changed, handler answers 409/404) when
/// the proposal is not open in this space or the caller is not a member. Under the
/// space lock, one `UPDATE ... WHERE status = 'open' RETURNING` marks it decided
/// and its row count decides whether to continue, so a proposal is decided once.
/// `approved` + contract_change inserts the next contract version from
/// `proposedBody`; `approved` + plan_change inserts the next plan version as
/// `approved` and supersedes the previous approved one. All in one unit. An
/// approved plan_change also moves a `planning` space to `active` (the same
/// statement `approvePlan` runs; an active space is left alone), so the planner's
/// plan_change is a way to open the plan gate. A rejection changes no space. An
/// invalid decision is an Err.
pub func decideProposal(
  spaceId: in String, proposalId: in String, decision: in String, reason: in String, decidedBy: in String,
  sc: in CloudAgents.Pg.TenantScope
): Result[Option[CloudAgents.Spaces.Model.Proposal], CloudAgents.Db.DbError] {
  if not CloudAgents.Spaces.Model.validDecision(decision) {
    return Err(error = CloudAgents.Db.ValidationFailed(message = "decision must be approved or rejected"))
  }
  val ts = CloudAgents.Repository.Types.nowMillis()
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  if not lockMemberSpace(u, spaceId, sc.userId)? {
    return Ok(value = None)
  }
  val rows = CloudAgents.PgStore.q(u, "UPDATE space_proposals x SET status = 'decided', decision = @p2, reason = @p3, decided_by = @p4, decided_at = " + CloudAgents.Pg.msIn(5) + " WHERE x.id = @p1 AND x.space_id = @p0 AND x.status = 'open' RETURNING " + proposalCols(), [spaceId, proposalId, decision, reason, decidedBy, ts])?
  if rows.length == 0 {
    return Ok(value = None)
  }
  val decided = toProposal(rows[0])
  if decision == "approved" and decided.kind == "contract_change" {
    CloudAgents.PgStore.ex(u, "INSERT INTO space_contracts (space_id, version, body, proposal_id, created_at) " + "SELECT @p0, coalesce(max(version), 0) + 1, @p1, @p2, " + CloudAgents.Pg.msIn(3) + " FROM space_contracts WHERE space_id = @p0", [spaceId, decided.proposedBody, proposalId, ts])?
  }
  if decision == "approved" and decided.kind == "plan_change" {
    CloudAgents.PgStore.ex(u, "UPDATE space_plans SET status = 'superseded' WHERE space_id = @p0 AND status = 'approved'", [spaceId])?
    val author = if decided.raisedByUser.length.toInt() > 0 { decided.raisedByUser } else { decidedBy }
    CloudAgents.PgStore.ex(u, "INSERT INTO space_plans (space_id, version, body, status, created_by, approved_by, created_at, approved_at) " + "SELECT @p0, coalesce(max(version), 0) + 1, @p1, 'approved', @p2, @p3, " + CloudAgents.Pg.msIn(4) + ", " + CloudAgents.Pg.msIn(4) + " FROM space_plans WHERE space_id = @p0", [spaceId, decided.proposedBody, author, decidedBy, ts])?
    CloudAgents.PgStore.ex(u, "UPDATE spaces SET status = 'active', updated_at = " + CloudAgents.Pg.msIn(1) + " WHERE id = @p0 AND status = 'planning'", [spaceId, ts])?
  }
  CloudAgents.PgStore.commit(u)?
  return Ok(value = Some(value = decided))
}

/// Withdraw an open proposal. False when it is not open in this space or the
/// caller is not a member; who may withdraw is the handler's rule.
pub func withdrawProposal(
  spaceId: in String, proposalId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Bool, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val n = CloudAgents.PgStore.ex(u, "UPDATE space_proposals x SET status = 'withdrawn' WHERE x.id = @p1 AND x.space_id = @p0 AND x.status = 'open' AND " + memberOfRow("x", "@p2"), [spaceId, proposalId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n > 0)
}
