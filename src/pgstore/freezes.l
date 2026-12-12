//! CloudAgents.PgStore.Freezes — storage for the kill switch (docs/kill-switch.md)
//! and the one question every run and credential path asks: `gate`.
//!
//! `freezes` (current state, one row per scope) and `freeze_history` (append-only)
//! are GLOBAL tables (no row-level security: a global freeze has no tenant), so
//! this package takes no tenant from a request: the handler authorises, then
//! passes a validated `FreezeKey`.
//!
//! Every function here is one unscoped unit of work on its own connection,
//! committed before it returns, so a freeze is durable and visible to every
//! instance the moment `setFreeze` returns.
//!
//! `gate` is the single choke point. It reads the active freezes that could apply
//! to a tenant and a user (one query), hands them to the pure
//! `CloudAgents.Freeze.firstMatch`, and FAILS CLOSED: if the state cannot be read
//! the answer is "refused", never "allowed".
@runtime_checked
package CloudAgents.PgStore.Freezes

import Std.Core
import Db
import CloudAgents.Db
import CloudAgents.Freeze
import CloudAgents.PgStore
import CloudAgents.PgStore.RunModelTokens
import CloudAgents.PgStore.Sessions
import CloudAgents.RunModelTokens
import CloudAgents.Pg

/// The answer to "may this tenant and user start a run or take a credential?".
/// `allowed` is false when a freeze applies (`frozen` true) or when the state could
/// not be read (`frozen` false); `message` is what the caller tells the client.
pub record Gate {
  pub allowed: Bool
  pub frozen: Bool
  pub message: String
}

/// A session a freeze must stop: scope keys and the container, if any.
pub record SessionRef {
  pub tenantId: String
  pub id: String
  pub userId: String
  pub containerId: String
  pub status: String
  pub cancelRequested: Bool
  /// Seconds since the session's last activity (a run's claim sets it): how long a
  /// RUNNING session has been running.
  pub ageSeconds: Int
}

/// What `clearFreeze` did: `lifted` when it was active and is now lifted; `refused`
/// when it is active but was placed by a higher role than the caller's (nothing
/// changed); both false when there was nothing to lift.
pub record LiftResult {
  pub lifted: Bool
  pub refused: Bool
}

func parseCount(s: in String): Int {
  var n = 0
  var i = 0
  while i < s.length.toInt() and i < 9 {
    val c = s.codeUnitAt(i)
    if c >= 48 and c <= 57 {
      n = n * 10 + (c - 48)
    }
    i = i + 1
  }
  return n
}

/// The SQL form of `CloudAgents.Freeze.roleRank` for a column or parameter.
func rankSql(expr: in String): String {
  return "(CASE " + expr + " WHEN 'operator' THEN 3 WHEN 'owner' THEN 2 WHEN 'admin' THEN 1 ELSE 0 END)"
}

func col(r: in DbRow, name: in String): String {
  return CloudAgents.PgStore.col(r, name)
}

func isoOf(column: in String): String {
  return "to_char(" + column + " AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.MS\"Z\"')"
}

func activeCols(): String {
  return "scope_kind, tenant_id, user_id, reason, frozen_by, frozen_by_role AS placed_by, " +
    isoOf("frozen_at") +
    " AS frozen_at"
}

func toActive(r: in DbRow): CloudAgents.Freeze.ActiveFreeze {
  return CloudAgents.Freeze.ActiveFreeze(
    kind = col(r, "scope_kind"),
    tenantId = col(r, "tenant_id"),
    userId = col(r, "user_id"),
    reason = col(r, "reason"),
    frozenBy = col(r, "frozen_by"),
    frozenAt = col(r, "frozen_at"),
    byOperator = col(r, "placed_by") == "operator",
    placedByRole = col(r, "placed_by")
  )
}

func keyParams(k: in CloudAgents.Freeze.FreezeKey): slice[String] {
  return [k.kind, k.tenantId, k.userId]
}

// ─── Reads ───────────────────────────────────────────────────────────────────
/// Every active freeze, oldest first.
pub func listActive(): Result[slice[CloudAgents.Freeze.ActiveFreeze], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT " + activeCols() + " FROM freezes WHERE active ORDER BY frozen_at, scope_kind, tenant_id, user_id", [])?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[CloudAgents.Freeze.ActiveFreeze] = []
  for r in rows {
    acc = acc.append(toActive(r))
  }
  return Ok(value = acc)
}

/// The active freezes that could apply to `tenantId` and `userId`: one query.
pub func activeFor(
  tenantId: in String, userId: in String
): Result[slice[CloudAgents.Freeze.ActiveFreeze], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT " + activeCols() + " FROM freezes WHERE active AND (scope_kind = 'global' " + "OR (scope_kind = 'tenant' AND tenant_id = @p0) " + "OR (scope_kind = 'user' AND user_id = @p1 AND (tenant_id = '' OR tenant_id = @p0)))", [tenantId, userId])?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[CloudAgents.Freeze.ActiveFreeze] = []
  for r in rows {
    acc = acc.append(toActive(r))
  }
  return Ok(value = acc)
}

/// The decision, from rows already read. Pure; exposed so tests pin it.
pub func gateFrom(actives: in slice[CloudAgents.Freeze.ActiveFreeze], tenantId: in String, userId: in String): Gate {
  return match CloudAgents.Freeze.firstMatch(actives, tenantId, userId) {
    case Some(f) -> Gate(allowed = false, frozen = true, message = CloudAgents.Freeze.refusalMessage(f))
    case None -> Gate(allowed = true, frozen = false, message = "")
  }
}

/// The decision from a read of the active freezes: allowed when none applies,
/// refused when one does, and REFUSED when the read failed (`frozen` is false then:
/// the state is unknown, not known frozen). Pure; exposed so the fail-closed branch
/// is tested.
pub func gateOutcome(
  read: in Result[slice[CloudAgents.Freeze.ActiveFreeze], CloudAgents.Db.DbError], tenantId: in String, userId: in String
): Gate {
  return match read {
    case Ok(actives) -> gateFrom(actives, tenantId, userId)
    case Err(e) -> {
      println("ERROR: kill switch state unreadable, refusing: " + CloudAgents.Db.dbErrorMessage(e))
      Gate(allowed = false, frozen = false, message = CloudAgents.Freeze.unknownStateMessage())
    }
  }
}

/// THE choke point: may a run start, or a credential be delivered, for `tenantId`
/// and `userId`? Fails closed on a read error.
pub func gate(tenantId: in String, userId: in String): Gate {
  return gateOutcome(activeFor(tenantId, userId), tenantId, userId)
}

/// Why a run must not start (or must not go on to start its container): "" when it
/// may. Checked three times on the start path (`CloudAgents.Docker`): before any
/// credential is read, just before the container is created, and after it exists
/// and before it is started, so a freeze or a cancel that lands at any point in
/// between still wins (docs/kill-switch.md). Both reads fail closed: an unreadable
/// kill-switch state or cancel marker refuses the run.
pub func startRefusal(sessionId: in String, sc: in CloudAgents.Pg.TenantScope): String {
  val g = gate(sc.tenantId, sc.userId)
  if not g.allowed {
    return g.message
  }
  return match CloudAgents.PgStore.Sessions.cancelRequested(sessionId, sc) {
    case Ok(true) -> "the run was cancelled before it started"
    case Ok(false) -> ""
    case Err(e) -> "could not read the cancel marker, refusing to start: " + CloudAgents.Db.dbErrorMessage(e)
  }
}

/// `startRefusal` for a session known only by id: its tenant and owner come from its route.
pub func startRefusalFor(sessionId: in String): String {
  return match CloudAgents.PgStore.Sessions.sessionRouteScope(sessionId) {
    case Ok(Some(sc)) -> startRefusal(sessionId, sc)
    case Ok(None) -> "no route for session " + sessionId + ", refusing to start"
    case Err(e) -> "could not resolve the session's tenant, refusing to start: " + CloudAgents.Db.dbErrorMessage(e)
  }
}

/// The active freeze for exactly this key, if any.
pub func currentState(
  key: in CloudAgents.Freeze.FreezeKey
): Result[Option[CloudAgents.Freeze.ActiveFreeze], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT " + activeCols() + " FROM freezes WHERE active AND scope_kind = @p0 AND tenant_id = @p1 AND user_id = @p2", keyParams(key))?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(value = Some(value = toActive(rows[0])))
}

/// The sessions a freeze in `key`'s scope must stop (any tenant), at most `limit`,
/// those not yet handled by a freeze first (so a repeated call makes progress).
pub func sessionsInScope(
  key: in CloudAgents.Freeze.FreezeKey, limit: in Int
): Result[slice[SessionRef], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT tenant_id, id, user_id, container_id, status, cancel_requested::text AS cancel_requested, age_seconds::text AS age_seconds " + "FROM public.list_container_sessions(@p0, @p1, @p2, @p3::integer)", [key.kind, key.tenantId, key.userId, toString(limit)])?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[SessionRef] = []
  for r in rows {
    acc = acc.append(
      SessionRef(
        tenantId = col(r, "tenant_id"),
        id = col(r, "id"),
        userId = col(r, "user_id"),
        containerId = col(r, "container_id"),
        status = col(r, "status"),
        cancelRequested = col(r, "cancel_requested") == "true",
        ageSeconds = parseCount(col(r, "age_seconds"))
      )
    )
  }
  return Ok(value = acc)
}

// ─── Writes ──────────────────────────────────────────────────────────────────
/// Record the freeze, durably, in one transaction (the history row is written by a
/// trigger on `freezes`). `placerRole` is `operator`, `owner` or `admin`. `Ok(true)`
/// when the scope was already frozen (nothing changes but a higher role re-freezing
/// takes over as the placer, so only that role or the operator can lift it),
/// `Ok(false)` when this call froze it. The state is written BEFORE any container is
/// stopped (docs/kill-switch.md): a failure to stop one never leaves the scope
/// unfrozen.
pub func setFreeze(
  key: in CloudAgents.Freeze.FreezeKey, actor: in String, placerRole: in String, reason: in String
): Result[Bool, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val cur = CloudAgents.PgStore.q(u, "SELECT active::text AS a FROM freezes WHERE scope_kind = @p0 AND tenant_id = @p1 AND user_id = @p2 FOR UPDATE", keyParams(key))?
  val wasActive = cur.length > 0 and col(cur[0], "a") == "true"
  if wasActive {
    CloudAgents.PgStore.ex(u, "UPDATE freezes SET frozen_by_role = @p3 WHERE scope_kind = @p0 AND tenant_id = @p1 AND user_id = @p2 " + "AND " + rankSql("frozen_by_role") + " < " + rankSql("@p3::text"), [key.kind, key.tenantId, key.userId, placerRole])?
    CloudAgents.PgStore.commit(u)?
    return Ok(value = true)
  }
  CloudAgents.PgStore.ex(u, "INSERT INTO freezes (scope_kind, tenant_id, user_id, active, reason, frozen_by, frozen_by_role, frozen_at, unfrozen_by, unfrozen_at) " + "VALUES (@p0, @p1, @p2, true, @p3, @p4, @p5, now(), '', NULL) " + "ON CONFLICT (scope_kind, tenant_id, user_id) DO UPDATE SET active = true, reason = EXCLUDED.reason, " + "frozen_by = EXCLUDED.frozen_by, frozen_by_role = EXCLUDED.frozen_by_role, frozen_at = now(), " + "unfrozen_by = '', unfrozen_at = NULL", [key.kind, key.tenantId, key.userId, reason, actor, placerRole])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = false)
}

/// Lift the freeze on `key` as `callerRole` (`operator`, `owner` or `admin`). The
/// rule "only the placer's role or a higher one" is part of the UPDATE itself, in
/// the same transaction as the row lock, so it cannot be raced by a concurrent
/// re-freeze: when the caller outranks nobody the UPDATE matches no row and the
/// result is `refused`.
pub func clearFreeze(
  key: in CloudAgents.Freeze.FreezeKey, actor: in String, callerRole: in String
): Result[LiftResult, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val cur = CloudAgents.PgStore.q(u, "SELECT active::text AS a FROM freezes WHERE scope_kind = @p0 AND tenant_id = @p1 AND user_id = @p2 FOR UPDATE", keyParams(key))?
  if cur.length == 0 or col(cur[0], "a") != "true" {
    CloudAgents.PgStore.commit(u)?
    return Ok(value = LiftResult(lifted = false, refused = false))
  }
  val n = CloudAgents.PgStore.ex(u, "UPDATE freezes SET active = false, unfrozen_by = @p3, unfrozen_at = now() " + "WHERE scope_kind = @p0 AND tenant_id = @p1 AND user_id = @p2 AND active " + "AND " + rankSql("frozen_by_role") + " <= " + rankSql("@p4::text"), [key.kind, key.tenantId, key.userId, actor, callerRole])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = LiftResult(lifted = n > 0, refused = n == 0))
}

/// Invalidate every callback token in `key`'s scope (a freeze stops the agents'
/// access to the API, not only their containers). Returns how many sessions had
/// a live token.
pub func invalidateTokensInScope(key: in CloudAgents.Freeze.FreezeKey): Result[Int, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  var n = 0
  if key.kind == CloudAgents.Freeze.scopeGlobal {
    n = CloudAgents.PgStore.ex(u, "UPDATE session_routes SET callback_token_hash = '' WHERE callback_token_hash <> ''", [])?
  } else if key.kind == CloudAgents.Freeze.scopeTenant {
    n = CloudAgents.PgStore.ex(u, "UPDATE session_routes SET callback_token_hash = '' WHERE callback_token_hash <> '' AND tenant_id = @p0", [key.tenantId])?
  } else {
    n = CloudAgents.PgStore.ex(u, "UPDATE session_routes SET callback_token_hash = '' WHERE callback_token_hash <> '' " + "AND user_id = @p0 AND (@p1 = '' OR tenant_id = @p1)", [key.userId, key.tenantId])?
  }
  CloudAgents.PgStore.commit(u)?
  // A run's model proxy token is an access token too (docs/org-model-credentials.md 2.11.4): the same
  // scope loses it. The count returned stays the sessions that had a live callback token.
  CloudAgents.PgStore.RunModelTokens.revokeInScope(key, CloudAgents.RunModelTokens.reasonFreeze)?
  return Ok(value = n)
}
