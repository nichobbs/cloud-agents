//! CloudAgents.PgStore.Spaces — the Postgres store for feature spaces, their
//! members and the sessions attached to them (migration 0012_spaces).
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
//! - several members may hold the `owner` role; `spaces.owner_user_id` is the
//!   creator and informational only.
//! - `addMember` and `setSpaceStatus` return Unit and are silent no-ops for a
//!   non-member caller: handlers must gate with `memberRole` first.
@runtime_checked
package CloudAgents.PgStore.Spaces

import Std.Core
import Std.Uuid
import Db
import CloudAgents.Pg
import CloudAgents.PgStore
import CloudAgents.Repository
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
  val ts = CloudAgents.Repository.nowMillis()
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
/// is a member of the space; whether they may add is the handler's rule.
pub func addMember(
  spaceId: in String, userId: in String, role: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Unit, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  CloudAgents.PgStore.ex(u, "INSERT INTO space_members (space_id, user_id, role) " + "SELECT s.id, @p1, @p2 FROM spaces s WHERE s.id = @p0 AND " + memberOfS("@p3") + " ON CONFLICT (tenant_id, space_id, user_id) DO NOTHING", [spaceId, userId, role, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = ())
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

/// Set a space's status (the caller must be a member; transition rules are
/// `CloudAgents.Spaces.Model.canMoveSpace`, applied by the caller).
pub func setSpaceStatus(
  spaceId: in String, status: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Unit, CloudAgents.Db.DbError] {
  val ts = CloudAgents.Repository.nowMillis()
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  CloudAgents.PgStore.ex(u, "UPDATE spaces s SET status = @p1, updated_at = " + CloudAgents.Pg.msIn(3) + " WHERE s.id = @p0 AND " + memberOfS("@p2"), [spaceId, status, sc.userId, ts])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = ())
}
