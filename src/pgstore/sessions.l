//! CloudAgents.PgStore.Sessions — the Postgres store for sessions
//! (`sessions`, plus the global `session_routes`), behind the
//! `CloudAgents.SessionStore` facade (docs/phase11-postgres-tenancy.md §4.2,
//! §9 slices B/C).
//!
//! Semantics:
//! - every read and write is filtered by the caller's user within the tenant
//!   (creator-only visibility, spec §5.4); observer sessions never appear in
//!   the lists;
//! - lists are most recently active first;
//! - `tryBeginRun` is a single guarded UPDATE, so two concurrent sends cannot
//!   both win;
//! - the container compare-and-clear only clears a still-matching id (#45);
//! - text forms are stable: timestamps as epoch milliseconds,
//!   `is_archived` as "0"/"1", and "0" for a session never viewed.
//!
//! `session_routes` is the one global table here (spec §4.2). It maps a
//! session id to its tenant and owner so the container callback path, which
//! has no user identity, can find the session's scope before any tenant is
//! set. It is written in the same unit as the session row it routes, holds
//! the callback-token hash (moved out of `sessions`), and is removed with
//! the session.
@runtime_checked
package CloudAgents.PgStore.Sessions

import Std.Core
import Std.Uuid
import Db
import CloudAgents.Auth
import CloudAgents.Pg
import CloudAgents.Scope.{TenantScope}
import CloudAgents.PgStore
import CloudAgents.PgStore.RunModelTokens
import CloudAgents.RunModelTokens
import CloudAgents.Repository.Types
import CloudAgents.SessionStore.Types
import CloudAgents.Db

func sessionCols(): String {
  return "id, user_id, repo_url, branch, container_id, harness, model, native_session_id, status, " +
    CloudAgents.Pg.msOut("created_at") +
    " AS created_at, " +
    CloudAgents.Pg.msOut("last_message_at") +
    " AS last_message_at, CASE WHEN is_archived THEN '1' ELSE '0' END AS is_archived, group_id, " +
    "coalesce(" +
    CloudAgents.Pg.msOut("last_viewed_at") +
    ", '0') AS last_viewed_at, parent_session_id, forked_from_message_id"
}

func toSession(r: in DbRow): CloudAgents.SessionStore.Types.AgentSession {
  return CloudAgents.SessionStore.Types.AgentSession(
    sessionId = CloudAgents.PgStore.col(r, "id"),
    repoUrl = CloudAgents.PgStore.col(r, "repo_url"),
    branch = CloudAgents.PgStore.col(r, "branch"),
    containerId = CloudAgents.PgStore.col(r, "container_id"),
    harness = CloudAgents.PgStore.col(r, "harness"),
    model = CloudAgents.PgStore.col(r, "model"),
    nativeSessionId = CloudAgents.PgStore.col(r, "native_session_id"),
    status = CloudAgents.PgStore.col(r, "status"),
    isArchived = CloudAgents.PgStore.col(r, "is_archived"),
    groupId = CloudAgents.PgStore.col(r, "group_id"),
    lastViewedAt = CloudAgents.PgStore.col(r, "last_viewed_at"),
    parentSessionId = CloudAgents.PgStore.col(r, "parent_session_id"),
    forkedFromMessageId = CloudAgents.PgStore.col(r, "forked_from_message_id")
  )
}

func ownedWhere(): String {
  return " WHERE id = @p0 AND user_id = @p1"
}

/// Run one owner-scoped UPDATE on a session, `@p0` = id, `@p1` = user.
func updateOwned(
  sc: in CloudAgents.Pg.TenantScope, set: in String, params: in slice[String]
): Result[Int, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val n = CloudAgents.PgStore.ex(u, "UPDATE sessions SET " + set + ownedWhere(), params)?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n)
}

/// `updateOwned` with an extra guard appended to the WHERE clause.
func updateOwnedWhen(
  sc: in CloudAgents.Pg.TenantScope, set: in String, guard: in String, params: in slice[String]
): Result[Int, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  // Every guarded write here changes run state, which an imported session
  // (a read-only record with no container) never has.
  val n = CloudAgents.PgStore.ex(u, "UPDATE sessions SET " + set + ownedWhere() + guard + " AND imported_from = ''", params)?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n)
}

/// The session-list projection as `{"sessions":[...]}`, most recently active
/// first, observer sessions excluded.
pub func sessionSummariesJson(sc: in CloudAgents.Pg.TenantScope): Result[String, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val sql = "SELECT " + sessionCols() +
    ", ((SELECT count(*) FROM permission_requests p WHERE p.session_id = s.id AND p.status = 'pending')" +
    " + (SELECT count(*) FROM user_questions q WHERE q.session_id = s.id AND q.status = 'pending')" +
    " + (SELECT count(*) FROM secret_requests r WHERE r.session_id = s.id AND r.status = 'pending'))::text AS pending_count" +
    ", (SELECT count(*) FROM ledger_entries l WHERE l.session_id = s.id AND l.review_state = 'pending' " +
    "AND l.severity IN ('review', 'blocking'))::text AS ledger_attention" +
    ", s.imported_from, CASE WHEN s.imported_from <> '' THEN s.native_session_id ELSE '' END AS ccr_session_id" +
    " FROM sessions s WHERE s.user_id = @p0 AND s.observes_session_id = '' ORDER BY s.last_message_at DESC"
  val rows = CloudAgents.PgStore.q(u, sql, [sc.userId])?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[CloudAgents.SessionStore.Types.SessionSummaryRow] = []
  for r in rows {
    acc = acc.append(
      CloudAgents.SessionStore.Types.SessionSummaryRow(
        sessionId = CloudAgents.PgStore.col(r, "id"),
        repoUrl = CloudAgents.PgStore.col(r, "repo_url"),
        branch = CloudAgents.PgStore.col(r, "branch"),
        harness = CloudAgents.PgStore.col(r, "harness"),
        model = CloudAgents.PgStore.col(r, "model"),
        status = CloudAgents.PgStore.col(r, "status"),
        createdAt = CloudAgents.PgStore.col(r, "created_at"),
        lastMessageAt = CloudAgents.PgStore.col(r, "last_message_at"),
        isArchived = CloudAgents.PgStore.col(r, "is_archived"),
        groupId = CloudAgents.PgStore.col(r, "group_id"),
        lastViewedAt = CloudAgents.PgStore.col(r, "last_viewed_at"),
        parentSessionId = CloudAgents.PgStore.col(r, "parent_session_id"),
        forkedFromMessageId = CloudAgents.PgStore.col(r, "forked_from_message_id"),
        pendingCount = CloudAgents.PgStore.col(r, "pending_count"),
        ledgerAttention = CloudAgents.PgStore.col(r, "ledger_attention"),
        importedFrom = CloudAgents.PgStore.col(r, "imported_from"),
        ccrSessionId = CloudAgents.PgStore.col(r, "ccr_session_id")
      )
    )
  }
  return Ok(value = CloudAgents.SessionStore.Types.sessionSummariesToJson(acc))
}

/// All of the caller's sessions, most recently active first, observer
/// sessions excluded.
pub func getSessions(
  sc: in CloudAgents.Pg.TenantScope
): Result[slice[CloudAgents.SessionStore.Types.AgentSession], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT " + sessionCols() + " FROM sessions WHERE user_id = @p0 AND observes_session_id = '' " + "ORDER BY last_message_at DESC", [sc.userId])?
  CloudAgents.PgStore.commit(u)?
  var list: slice[CloudAgents.SessionStore.Types.AgentSession] = []
  for r in rows {
    list = list.append(toSession(r))
  }
  return Ok(value = list)
}

/// How many sessions the caller has created in the last `hours` hours, against the database
/// clock (`now()`). `created_at` is written from the app's clock at creation, so any skew between the
/// two shifts the edge of the window by that much. Observer
/// sessions are not counted. Used for the hand-off token's daily creation cap.
pub func countCreatedWithinHours(
  userId: in String, sc: in CloudAgents.Pg.TenantScope, hours: in Int
): Result[Int, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT count(*)::text AS n FROM sessions WHERE user_id = @p0 AND observes_session_id = '' " + "AND created_at > now() - @p1::integer * interval '1 hour'", [userId, toString(hours)])?
  CloudAgents.PgStore.commit(u)?
  var n = 0
  if rows.length > 0 {
    val t = CloudAgents.PgStore.col(rows[0], "n")
    var i = 0
    while i < t.length.toInt() and i < 9 {
      val c = t.codeUnitAt(i)
      if c >= 48 and c <= 57 {
        n = n * 10 + (c - 48)
      }
      i = i + 1
    }
  }
  return Ok(value = n)
}

/// Persist a new session owned by the caller, and its route, in one unit.
/// `last_message_at` starts at `created_at`.
pub func addSession(
  session: in CloudAgents.SessionStore.Types.AgentSession, sc: in CloudAgents.Pg.TenantScope
): Result[Unit, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val ts = CloudAgents.Repository.Types.nowMillis()
  CloudAgents.PgStore.ex(u, "INSERT INTO sessions (id, user_id, repo_url, branch, container_id, harness, model, native_session_id, status, " + "created_at, last_message_at) VALUES (@p0, @p1, @p2, @p3, @p4, @p5, @p6, @p7, @p8, " + CloudAgents.Pg.msIn(9) + ", " + CloudAgents.Pg.msIn(9) + ")", [session.sessionId, sc.userId, session.repoUrl, session.branch, session.containerId, session.harness, session.model, session.nativeSessionId, session.status, ts])?
  CloudAgents.PgStore.ex(u, "INSERT INTO session_routes (session_id, tenant_id, user_id) VALUES (@p0, @p1, @p2)", [session.sessionId, sc.tenantId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = ())
}

/// One column of one of the caller's sessions, or None.
func ownedColumn(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, column: in String
): Result[Option[String], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT " + column + " AS v FROM sessions" + ownedWhere(), [sessionId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(value = Some(value = CloudAgents.PgStore.col(rows[0], "v")))
}

/// A session's status, or None when it does not exist or is not the caller's.
pub func sessionStatus(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[String], CloudAgents.Db.DbError] {
  return ownedColumn(sessionId, sc, "status")
}

/// Associate a session with a profile ("" clears it).
pub func setSessionProfile(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, profileId: in String
): Result[Unit, CloudAgents.Db.DbError] {
  updateOwned(sc, "profile_id = @p2", [sessionId, sc.userId, profileId])?
  return Ok(value = ())
}

/// A session's profile id ("" when none), or None.
pub func sessionProfileId(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[String], CloudAgents.Db.DbError] {
  return ownedColumn(sessionId, sc, "profile_id")
}

/// One of the caller's sessions, or None.
pub func getSession(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[CloudAgents.SessionStore.Types.AgentSession], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT " + sessionCols() + " FROM sessions" + ownedWhere(), [sessionId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(value = Some(value = toSession(rows[0])))
}

/// Whether `sessionId` is one of the caller's own ordinary sessions: owned by
/// the caller and neither a hidden observer session (`observes_session_id`)
/// nor a read-only imported one (`imported_from`). Used to decide whether a
/// session may be shared into a space; `getSession` is unchanged.
pub func isOwnShareableSession(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Bool, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT 1 AS one FROM sessions" + ownedWhere() + " AND observes_session_id = '' AND imported_from = ''", [sessionId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = rows.length > 0)
}

/// A session attached to the space, for a caller who is a member of that
/// space, or None. Not owner-filtered: any member reads any session in the
/// space. The gate is in the SQL: the session must have a `space_sessions`
/// row for `spaceId` AND the caller must have a `space_members` row for it, so
/// a non-member, a removed member, a guessed id or a session attached to a
/// different space all read None. Row mapping is shared with `getSession`.
pub func getSessionInSpace(
  spaceId: in String, sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[CloudAgents.SessionStore.Types.AgentSession], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT " + sessionCols() + " FROM sessions WHERE id = @p1 " + "AND EXISTS (SELECT 1 FROM space_sessions x WHERE x.tenant_id = sessions.tenant_id " + "AND x.session_id = sessions.id AND x.space_id = @p0 " + "AND EXISTS (SELECT 1 FROM space_members me WHERE me.tenant_id = x.tenant_id " + "AND me.space_id = x.space_id AND me.user_id = @p2))", [spaceId, sessionId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(value = Some(value = toSession(rows[0])))
}

pub func updateSessionContainerFor(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, containerId: in String
): Result[Unit, CloudAgents.Db.DbError] {
  updateOwned(sc, "container_id = @p2", [sessionId, sc.userId, containerId])?
  return Ok(value = ())
}

/// Clear the container id only if it still equals `containerId` (#45).
pub func clearSessionContainerIfMatchesFor(
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  containerId: in String,
): Result[Unit, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  CloudAgents.PgStore.ex(u, "UPDATE sessions SET container_id = ''" + ownedWhere() + " AND container_id = @p2", [sessionId, sc.userId, containerId])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = ())
}

pub func updateSessionModel(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, model: in String
): Result[Unit, CloudAgents.Db.DbError] {
  updateOwned(sc, "model = @p2", [sessionId, sc.userId, model])?
  return Ok(value = ())
}

/// Set the archived flag from its text form ("1" archives, anything else
/// unarchives; callers pass "1" or "0").
pub func updateSessionArchived(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, isArchived: in String
): Result[Unit, CloudAgents.Db.DbError] {
  updateOwned(sc, "is_archived = (@p2 = '1')", [sessionId, sc.userId, isArchived])?
  return Ok(value = ())
}

pub func setSessionGroup(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, groupId: in String
): Result[Unit, CloudAgents.Db.DbError] {
  updateOwned(sc, "group_id = @p2", [sessionId, sc.userId, groupId])?
  return Ok(value = ())
}

/// Stamp "the user looked at this session just now".
pub func markSessionViewed(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Unit, CloudAgents.Db.DbError] {
  updateOwned(sc, "last_viewed_at = " + CloudAgents.Pg.msIn(2), [sessionId, sc.userId, CloudAgents.Repository.Types.nowMillis()])?
  return Ok(value = ())
}

/// Delete one of the caller's sessions and its route; rows deleted.
func deleteOwned(sessionId: in String, sc: in CloudAgents.Pg.TenantScope): Result[Int, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val n = CloudAgents.PgStore.ex(u, "DELETE FROM sessions" + ownedWhere(), [sessionId, sc.userId])?
  if n > 0 {
    CloudAgents.PgStore.ex(u, "DELETE FROM session_routes WHERE session_id = @p0 AND tenant_id = @p1", [sessionId, sc.tenantId])?
    // An imported session leaves a tombstone, so the importer never brings
    // it back (docs/claude-session-import.md §7.1).
    CloudAgents.PgStore.ex(u, "UPDATE claude_session_imports SET deleted_at = now(), session_id = '', updated_at = now() " + "WHERE session_id = @p0", [sessionId])?
  }
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n)
}

/// Remove a session, returning the record removed (None when it did not
/// exist or is not the caller's).
pub func removeSession(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[CloudAgents.SessionStore.Types.AgentSession], CloudAgents.Db.DbError] {
  val existing = getSession(sessionId, sc)?
  match existing {
    case None -> return Ok(value = None)
    case Some(_) -> ()
  }
  deleteOwned(sessionId, sc)?
  return Ok(value = existing)
}

/// Delete a session row without re-reading it; a no-op if already gone.
pub func deleteSessionRecord(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Unit, CloudAgents.Db.DbError] {
  deleteOwned(sessionId, sc)?
  return Ok(value = ())
}

/// Atomically claim a session for a run: false when a run is already in
/// progress (or the session is not the caller's). The claim records this
/// instance and the run's first heartbeat (spec §5.3a).
pub func tryBeginRun(sessionId: in String, sc: in CloudAgents.Pg.TenantScope): Result[Bool, CloudAgents.Db.DbError] {
  val n = updateOwnedWhen(sc, "status = 'RUNNING', cancel_requested = false, run_seq = run_seq + 1, last_message_at = " + CloudAgents.Pg.msIn(2) + ", run_instance = @p3, run_heartbeat_at = now()", " AND status <> 'RUNNING'", [sessionId, sc.userId, CloudAgents.Repository.Types.nowMillis(), CloudAgents.SessionStore.Types.instanceId()])?
  return Ok(value = n > 0)
}

/// Renew the heartbeat of a run this instance drives; false once the run has
/// ended or a sweep has taken it over. The heartbeat is the database's clock,
/// the same one `claim_stranded_runs` judges staleness by, so clock skew
/// between an instance and the database cannot make a live run look stranded
/// (#1198).
pub func heartbeatRun(sessionId: in String, sc: in CloudAgents.Pg.TenantScope): Result[Bool, CloudAgents.Db.DbError] {
  val n = updateOwnedWhen(sc, "run_heartbeat_at = now()", " AND status = 'RUNNING' AND run_instance = @p2", [sessionId, sc.userId, CloudAgents.SessionStore.Types.instanceId()])?
  return Ok(value = n > 0)
}

/// Return a session to IDLE after a run and record the activity time. A
/// RUNNING session is only ended by the instance driving it: once a sweep
/// has taken the run over (and perhaps another run has started), the
/// original instance's late endRun changes nothing (#1199).
///
/// The run's callback token dies with it: once this instance has ended the run
/// the session's token hash is cleared, so the last token no longer stays valid
/// until the next run mints another (docs/kill-switch.md). Not when a sweep has
/// taken the run over (nothing changed) or another run holds the session.
pub func endRun(sessionId: in String, sc: in CloudAgents.Pg.TenantScope): Result[Unit, CloudAgents.Db.DbError] {
  val n = updateOwnedWhen(sc, "status = 'IDLE', last_message_at = " + CloudAgents.Pg.msIn(2), " AND (status <> 'RUNNING' OR run_instance = @p3)", [sessionId, sc.userId, CloudAgents.Repository.Types.nowMillis(), CloudAgents.SessionStore.Types.instanceId()])?
  if n > 0 {
    invalidateCallbackToken(sessionId, sc)?
  }
  // The run's model proxy token dies with it (docs/org-model-credentials.md 2.11.4). Done WHETHER OR NOT this call changed the
  // session, so an `endRun` repeated after a failed revoke (the session already IDLE, `n == 0`) revokes what is left; it
  // spares the token of the session's running run, so it can never end a newer run (#1465). The callback token is not
  // treated this way: clearing it unconditionally could kill the newer run's.
  CloudAgents.PgStore.RunModelTokens.revokeEndedRunsOfSession(sc, sessionId, CloudAgents.RunModelTokens.reasonRunEnd)?
  return Ok(value = ())
}

/// Clear a session's callback-token hash: every callback with the old token is
/// then refused (`CloudAgents.Auth.authorizeCallback` rejects an empty hash). A
/// no-op for a session that is not the caller's.
pub func invalidateCallbackToken(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Unit, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  CloudAgents.PgStore.ex(u, "UPDATE session_routes SET callback_token_hash = '' WHERE session_id = @p0 AND tenant_id = @p1 AND user_id = @p2 AND callback_token_hash <> ''", [sessionId, sc.tenantId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = ())
}

/// Ask whatever run is in progress on one of the caller's sessions to stop: sets
/// the cancel marker the run's start path checks. False when no run is in progress.
/// For a sweep that means to stop every run (a freeze); a cancel aimed at ONE run
/// uses `requestCancelRun`. A WARM session that holds a container is marked too:
/// the freeze sweep lists those next to the RUNNING ones and orders by this marker
/// ("handled" sorts last), so without it a repeated sweep would keep re-handling the
/// same WARM sessions and never reach the RUNNING ones behind them. Harmless there:
/// `tryBeginRun` clears the marker when the session next runs.
pub func requestCancel(sessionId: in String, sc: in CloudAgents.Pg.TenantScope): Result[Bool, CloudAgents.Db.DbError] {
  val n = updateOwnedWhen(sc, "cancel_requested = true", " AND (status = 'RUNNING' OR (status = 'WARM' AND container_id <> ''))", [sessionId, sc.userId])?
  return Ok(value = n > 0)
}

/// `requestCancel` for a session attached to a space, for a space member other
/// than the session's owner (the owner-filtered original is unchanged). Sets the
/// same cancel marker on the run in progress and answers whether a run was in
/// progress. The gate is in the SQL: the session must have a `space_sessions` row
/// for `spaceId` AND the caller a `space_members` row for it, so a non-member, a
/// removed member, a guessed id or a session of another space changes nothing.
/// The caller's ROLE is not checked here: handlers must require `mayApprove`
/// first. Imported sessions never match, like every other run-state write.
pub func requestCancelInSpace(
  spaceId: in String, sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Bool, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val n = CloudAgents.PgStore.ex(u, "UPDATE sessions SET cancel_requested = true WHERE id = @p1 AND status = 'RUNNING' AND imported_from = '' " + "AND EXISTS (SELECT 1 FROM space_sessions x WHERE x.tenant_id = sessions.tenant_id " + "AND x.session_id = sessions.id AND x.space_id = @p0 " + "AND EXISTS (SELECT 1 FROM space_members me WHERE me.tenant_id = x.tenant_id " + "AND me.space_id = x.space_id AND me.user_id = @p2))", [spaceId, sessionId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n > 0)
}

/// The number of the run now in progress on one of the caller's sessions (bumped by
/// every `tryBeginRun`), or None when it is not running or not the caller's.
pub func currentRunSeq(sessionId: in String, sc: in CloudAgents.Pg.TenantScope): Result[Option[Int], CloudAgents.Db.DbError] {
  return runSeqWhere(sessionId, sc, " AND status = 'RUNNING'")
}

/// The number of the session's most recent run whatever its status (0 before the first), or None
/// when the session is not the caller's.
pub func latestRunSeq(sessionId: in String, sc: in CloudAgents.Pg.TenantScope): Result[Option[Int], CloudAgents.Db.DbError] {
  return runSeqWhere(sessionId, sc, "")
}

func runSeqWhere(sessionId: in String, sc: in CloudAgents.Pg.TenantScope, extra: in String): Result[Option[Int], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT run_seq::text AS v FROM sessions" + ownedWhere() + extra, [sessionId, sc.userId])?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  val t = CloudAgents.PgStore.col(rows[0], "v")
  var n = 0
  var i = 0
  while i < t.length.toInt() and i < 9 {
    val c = t.codeUnitAt(i)
    if c >= 48 and c <= 57 {
      n = n * 10 + (c - 48)
    }
    i = i + 1
  }
  return Ok(value = Some(value = n))
}

/// Cancel run number `runSeq` only: a cancel that observed run A and lands after run
/// B began matches nothing (B's number differs), so it cannot cancel B. False when
/// that run is no longer the one in progress.
pub func requestCancelRun(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, runSeq: in Int
): Result[Bool, CloudAgents.Db.DbError] {
  val n = updateOwnedWhen(sc, "cancel_requested = true", " AND status = 'RUNNING' AND run_seq = @p2::integer", [sessionId, sc.userId, toString(runSeq)])?
  return Ok(value = n > 0)
}

/// Whether a cancel was requested for the run now in progress (cleared by the
/// next `tryBeginRun`). False for an unknown session.
pub func cancelRequested(sessionId: in String, sc: in CloudAgents.Pg.TenantScope): Result[Bool, CloudAgents.Db.DbError] {
  val v = ownedColumn(sessionId, sc, "cancel_requested::text")?
  return match v {
    case Some(t) -> Ok(value = t == "true")
    case None -> Ok(value = false)
  }
}

/// Take over up to `limit` stranded runs in every tenant through
/// `claim_stranded_runs`, then read each one's container under its owner's
/// scope. A run whose read-back fails stays held by this sweep until its
/// renewed heartbeat goes stale again, when a later sweep takes it.
pub func claimStrandedRuns(limit: in Int): Result[slice[CloudAgents.SessionStore.Types.StrandedRun], CloudAgents.Db.DbError] {
  val sweeper = CloudAgents.SessionStore.Types.sweeperId()
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val keys = CloudAgents.PgStore.q(u, "SELECT tenant_id, id, user_id, previous_instance FROM public.claim_stranded_runs(@p0::integer, @p1::integer, @p2)", [toString(limit), toString(CloudAgents.SessionStore.Types.strandedRunAfterMs / 1000), sweeper])?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[CloudAgents.SessionStore.Types.StrandedRun] = []
  for k in keys {
    val id = CloudAgents.PgStore.col(k, "id")
    val sc = CloudAgents.Scope.TenantScope(
      tenantId = CloudAgents.PgStore.col(k, "tenant_id"),
      userId = CloudAgents.PgStore.col(k, "user_id")
    )
    match getSession(id, sc) {
      case Ok(found) -> {
        val containerId = match found { case Some(sess) -> sess.containerId; case None -> "" }
        acc = acc.append(
          CloudAgents.SessionStore.Types.StrandedRun(
            tenantScope = sc,
            sessionId = id,
            containerId = containerId,
            previousInstance = CloudAgents.PgStore.col(k, "previous_instance"),
            sweeper = sweeper
          )
        )
      }
      case Err(e) -> println("WARNING: could not read stranded session " + id + ": " + CloudAgents.Db.dbErrorMessage(e))
    }
  }
  return Ok(value = acc)
}

/// Return a stranded session to IDLE once its container is gone; false when
/// the sweep no longer holds it.
pub func releaseStrandedRun(r: in CloudAgents.SessionStore.Types.StrandedRun): Result[Bool, CloudAgents.Db.DbError] {
  val n = updateOwnedWhen(r.tenantScope, "status = 'IDLE', container_id = '', last_message_at = " + CloudAgents.Pg.msIn(2), " AND status = 'RUNNING' AND run_instance = @p3", [r.sessionId, r.tenantScope.userId, CloudAgents.Repository.Types.nowMillis(), r.sweeper])?
  if n > 0 {
    // The run is over (its container is gone): so is its callback token.
    invalidateCallbackToken(r.sessionId, r.tenantScope)?
  }
  // And its model proxy token, whether or not this call changed the session (a repeat after a failed revoke finds
  // `n == 0`); only tokens of runs that are no longer the running run are touched (#1465).
  CloudAgents.PgStore.RunModelTokens.revokeEndedRunsOfSession(r.tenantScope, r.sessionId, CloudAgents.RunModelTokens.reasonTakeover)?
  return Ok(value = n > 0)
}

/// How long a reaper holds a WARM session it has found.
val warmReapLeaseSeconds = 300

/// Lease up to 100 WARM sessions past the warm window in every tenant through
/// `claim_warm_sessions`, and read each one's container under its owner's
/// scope.
pub func reapableWarmContainers(): Result[slice[CloudAgents.SessionStore.Types.ReapTarget], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val keys = CloudAgents.PgStore.q(u, "SELECT tenant_id, id, user_id FROM public.claim_warm_sessions(100, @p0::integer, @p1::integer)", [toString(warmReapLeaseSeconds), CloudAgents.SessionStore.Types.warmWindowSeconds()])?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[CloudAgents.SessionStore.Types.ReapTarget] = []
  for k in keys {
    val id = CloudAgents.PgStore.col(k, "id")
    val sc = CloudAgents.Scope.TenantScope(
      tenantId = CloudAgents.PgStore.col(k, "tenant_id"),
      userId = CloudAgents.PgStore.col(k, "user_id")
    )
    match getSession(id, sc) {
      case Ok(Some(sess)) -> {
        if sess.containerId.length > 0 {
          acc = acc.append(
            CloudAgents.SessionStore.Types.ReapTarget(tenantScope = sc, sessionId = id, containerId = sess.containerId)
          )
        }
      }
      case Ok(None) -> ()
      case Err(e) -> println("WARNING: could not read warm session " + id + ": " + CloudAgents.Db.dbErrorMessage(e))
    }
  }
  return Ok(value = acc)
}

/// Free a reap target's session: true when it was still WARM on the same
/// container, in which case the caller stops the container.
pub func reapWarmSession(t: in CloudAgents.SessionStore.Types.ReapTarget): Result[Bool, CloudAgents.Db.DbError] {
  val n = updateOwnedWhen(t.tenantScope, "status = 'IDLE', container_id = '', reap_claimed_until = NULL", " AND status = 'WARM' AND container_id = @p2", [t.sessionId, t.tenantScope.userId, t.containerId])?
  return Ok(value = n > 0)
}

/// Return one of the caller's sessions to IDLE and drop its container
/// reference; a no-op while a run is in progress.
pub func resetSessionContainer(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Unit, CloudAgents.Db.DbError] {
  updateOwnedWhen(sc, "status = 'IDLE', container_id = ''", " AND status <> 'RUNNING'", [sessionId, sc.userId])?
  return Ok(value = ())
}

// ─── Session routes (global) ────────────────────────────────────────────────
/// Mint a fresh callback token for one of the caller's sessions, store only
/// its hash on the session's route, and return the raw token. A session
/// that is not the caller's gets no hash written (the token is still
/// returned and authorises nothing).
pub func mintCallbackToken(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[String, CloudAgents.Db.DbError] {
  val token = Std.Uuid.uuidToString(Std.Uuid.newUuid()) + Std.Uuid.uuidToString(Std.Uuid.newUuid())
  val tokenHash = CloudAgents.Auth.hashCallbackToken(token)
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  CloudAgents.PgStore.ex(u, "UPDATE session_routes SET callback_token_hash = @p2 WHERE session_id = @p0 AND tenant_id = @p3 " + "AND user_id = @p1 AND EXISTS (SELECT 1 FROM sessions s WHERE s.id = @p0 AND s.user_id = @p1)", [sessionId, sc.userId, tokenHash, sc.tenantId])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = token)
}

/// One column of a session's route by id only, or None when there is no
/// such session. Deliberately unscoped: it is read before any tenant is
/// known.
func routeColumn(sessionId: in String, column: in String): Result[Option[String], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT " + column + " AS v FROM session_routes WHERE session_id = @p0", [sessionId])?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(value = Some(value = CloudAgents.PgStore.col(rows[0], "v")))
}

/// A session's stored callback-token hash by id only: None for an unknown
/// session, "" for one that never minted a token. Comparing a presented
/// token's hash against it (CloudAgents.Auth.authorizeCallback) is the
/// authentication.
pub func callbackTokenHashForSession(sessionId: in String): Result[Option[String], CloudAgents.Db.DbError] {
  return routeColumn(sessionId, "callback_token_hash")
}

/// A session's owning user id by id only, or None.
pub func sessionOwnerUserId(sessionId: in String): Result[Option[String], CloudAgents.Db.DbError] {
  return routeColumn(sessionId, "user_id")
}

/// The scope a session's container callbacks run under: its tenant and
/// owner, from the route (spec §5.2's callback-token resolver). None for an
/// unknown session. Callers authenticate the presented token against
/// `callbackTokenHashForSession` before acting in this scope.
pub func sessionRouteScope(sessionId: in String): Result[Option[CloudAgents.Pg.TenantScope], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT tenant_id, user_id FROM session_routes WHERE session_id = @p0", [sessionId])?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(
    value = Some(
      value = CloudAgents.Scope.TenantScope(
        tenantId = CloudAgents.PgStore.col(rows[0], "tenant_id"),
        userId = CloudAgents.PgStore.col(rows[0], "user_id")
      )
    )
  )
}
