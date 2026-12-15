//! CloudAgents.PgStore.HandoffPushQueue: the durable queue of end-of-run pushes of hand-off
//! sessions (`handoff_push_queue`, migration `0024`, docs/runner-credentials.md "The push is
//! queued").
//!
//! The end of a successful run calls `enqueue` and returns; `CloudAgents.HandoffPushDrain` claims
//! due rows (`claimDue`, through `claim_handoff_pushes`, which leases the rows across tenants in one
//! statement and counts the attempt BEFORE any token exists), attempts the push, and ends each row
//! with `scheduleRetry` (a bounded retry) or `finish` (a final state, with the push's outcome in
//! `handoff_push_outcomes` in the SAME transaction, so the two are never one without the other).
//! The state machine is enforced by a trigger; this package only asks for transitions it allows.
//!
//! Times are the database clock (`now()`): a retry is due `delaySeconds` after the statement runs.
//! Everything stored is bounded again here and holds no credential (the flow's messages carry none).
@runtime_checked
package CloudAgents.PgStore.HandoffPushQueue

import Std.Core
import CloudAgents.Db
import CloudAgents.HandoffPushQueue
import CloudAgents.HandoffSummary
import CloudAgents.Pg
import CloudAgents.PgStore
import CloudAgents.PgStore.HandoffPushOutcomes
import CloudAgents.Scope.{TenantScope}

/// A claimed queue row: what to push (`repoUrl`, `branch`, `harness`, `profileId` as the run used them),
/// for whom (`scope`, the session owner's), and where it stands. `attempts` is the attempt this claim
/// is (already counted). `priorState` is `pending` for a fresh claim and `pushing` for a row a lost
/// worker left, which must not be attempted again.
pub record QueuedPush {
  pub id: String
  pub tenant: CloudAgents.Pg.TenantScope
  pub sessionId: String
  pub runSeq: Int
  pub repoUrl: String
  pub branch: String
  pub harness: String
  pub profileId: String
  pub attempts: Int
  pub priorState: String
}

/// How a session's current run's push stands in the queue, for the hand-off summary: `isOpen` while a
/// row for the current run is `pending` or `pushing`.
pub record QueueView {
  pub isOpen: Bool
  pub attempts: Int
  pub lastCode: String
}

pub func noQueue(): QueueView {
  return QueueView(isOpen = false, attempts = 0, lastCode = "")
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

func bounded(text: in String, limit: in Int): String {
  return CloudAgents.HandoffSummary.boundedText(text, limit)
}

/// Queue the push of run `runSeq` of the session. One row per run: a second call for the same run adds
/// nothing and says so (false). `userId` is the session owner (`sc.userId`).
pub func enqueue(
  sc: in CloudAgents.Pg.TenantScope,
  sessionId: in String,
  runSeq: in Int,
  repoUrl: in String,
  branch: in String,
  harness: in String,
  profileId: in String,
): Result[Bool, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [sessionId, toString(runSeq), sc.userId, bounded(repoUrl, 500), bounded(branch, 200), bounded(harness, 64), bounded(profileId, 200)]
  val n = CloudAgents.PgStore.ex(
    u,
    "INSERT INTO handoff_push_queue (session_id, run_seq, user_id, repo_url, branch, harness, profile_id) " +
      "VALUES (@p0, @p1::integer, @p2, @p3, @p4, @p5, @p6) ON CONFLICT (tenant_id, session_id, run_seq) DO NOTHING",
    params
  )?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n == 1)
}

func rowCols(): String {
  return "id::text AS id, session_id, run_seq::text AS run_seq, repo_url, branch, harness, profile_id, attempts::text AS attempts, state"
}

/// One row by id in the scope's tenant, as a claimed push (`priorState` as given).
pub func getQueued(
  id: in String, priorState: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[QueuedPush], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [id]
  val rows = CloudAgents.PgStore.q(u, "SELECT " + rowCols() + " FROM handoff_push_queue WHERE id = @p0::bigint", params)?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  val r = rows[0]
  return Ok(
    value = Some(
      value = QueuedPush(
        id = CloudAgents.PgStore.col(r, "id"), tenant = sc, sessionId = CloudAgents.PgStore.col(r, "session_id"),
        runSeq = parseCount(CloudAgents.PgStore.col(r, "run_seq")), repoUrl = CloudAgents.PgStore.col(r, "repo_url"),
        branch = CloudAgents.PgStore.col(r, "branch"), harness = CloudAgents.PgStore.col(r, "harness"),
        profileId = CloudAgents.PgStore.col(r, "profile_id"), attempts = parseCount(CloudAgents.PgStore.col(r, "attempts")),
        priorState = priorState
      )
    )
  )
}

/// Claim ONE row of the caller's tenant, by session and run: the scoped counterpart of `claimDue` (the same
/// lease, the same attempt counted, only when the row is `pending` and due). It exists so a caller that
/// knows which push it wants (a test; a future immediate attempt) never takes another tenant's rows.
pub func claimOne(
  sc: in CloudAgents.Pg.TenantScope, sessionId: in String, runSeq: in Int, leaseSeconds: in Int
): Result[Option[QueuedPush], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [sessionId, toString(runSeq), toString(leaseSeconds)]
  val rows = CloudAgents.PgStore.q(
    u,
    "UPDATE handoff_push_queue SET state = 'pushing', attempts = attempts + 1, " +
      "claimed_until = now() + make_interval(secs => LEAST(GREATEST(@p2::integer, 1), 7200)), updated_at = now() " +
      "WHERE session_id = @p0 AND run_seq = @p1::integer AND state = 'pending' AND next_attempt_at <= now() RETURNING id::text AS id",
    params
  )?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return getQueued(CloudAgents.PgStore.col(rows[0], "id"), "pending", sc)
}

/// Claim up to `limit` due rows across every tenant, each leased for `leaseSeconds` and (when it was
/// `pending`) with its attempt counted, and read each back under its owner's scope. The lease has
/// committed when this returns: a row that cannot be read back is left for a later drain once its lease
/// runs out, and is then closed as interrupted, never attempted.
pub func claimDue(limit: in Int, leaseSeconds: in Int): Result[slice[QueuedPush], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [toString(limit), toString(leaseSeconds)]
  val keys = CloudAgents.PgStore.q(u, "SELECT tenant_id, id::text AS id, user_id, prior_state FROM public.claim_handoff_pushes(@p0::integer, @p1::integer)", params)?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[QueuedPush] = []
  for k in keys {
    val sc = CloudAgents.Scope.TenantScope(tenantId = CloudAgents.PgStore.col(k, "tenant_id"), userId = CloudAgents.PgStore.col(k, "user_id"))
    match getQueued(CloudAgents.PgStore.col(k, "id"), CloudAgents.PgStore.col(k, "prior_state"), sc) {
      case Ok(Some(row)) -> {
        acc = acc.append(row)
      }
      case Ok(None) -> println("WARNING: claimed hand-off push row " + CloudAgents.PgStore.col(k, "id") + " vanished before it was read")
      case Err(e) -> println(
        "WARNING: could not read claimed hand-off push row " + CloudAgents.PgStore.col(k, "id") + ": " +
          CloudAgents.Db.dbErrorMessage(e)
      )
    }
  }
  return Ok(value = acc)
}

/// A bounded retry: a `pushing` row goes back to `pending`, due `delaySeconds` from now on the database
/// clock, with the failure's code and message kept. False when the row is no longer `pushing` (the
/// attempt's claim was lost, so someone else owns the row's fate).
pub func scheduleRetry(
  sc: in CloudAgents.Pg.TenantScope, id: in String, delaySeconds: in Int, code: in String, message: in String
): Result[Bool, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [id, toString(delaySeconds), bounded(code, 64), bounded(message, CloudAgents.HandoffPushQueue.maxMessageLen)]
  val n = CloudAgents.PgStore.ex(
    u,
    "UPDATE handoff_push_queue SET state = 'pending', claimed_until = NULL, last_code = @p2, last_message = @p3, " +
      "next_attempt_at = now() + make_interval(secs => @p1::integer), updated_at = now() " +
      "WHERE id = @p0::bigint AND state = 'pushing'",
    params
  )?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n == 1)
}

/// The push's outcome as stored: what `CloudAgents.HandoffPushFlow.PushOutcome` says, plus whether it is
/// kept as a row in `handoff_push_outcomes` (a no-op `skipped`, or the refusal of a second push of a run,
/// is not).
pub record FinalOutcome {
  pub keep: Bool
  pub status: String
  pub code: String
  pub message: String
  pub prNumber: String
  pub prUrl: String
  pub sha: String
  pub commits: Int
}

/// End the row: `pushing` to `finalState` (`done` or `given_up`) and, when `outcome.keep`, the push's
/// outcome row, in ONE transaction. The row is closed first and the outcome is written only if this
/// call closed it, so a worker that lost its claim (the row was closed as interrupted meanwhile) writes
/// nothing and the first ending stands. True when this call closed the row.
pub func finish(
  sc: in CloudAgents.Pg.TenantScope,
  id: in String,
  sessionId: in String,
  runSeq: in Int,
  branch: in String,
  finalState: in String,
  outcome: in FinalOutcome,
): Result[Bool, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [id, finalState, bounded(outcome.code, 64), bounded(outcome.message, CloudAgents.HandoffPushQueue.maxMessageLen)]
  val n = CloudAgents.PgStore.ex(
    u,
    "UPDATE handoff_push_queue SET state = @p1, claimed_until = NULL, last_code = @p2, last_message = @p3, updated_at = now(), " +
      "finished_at = now() WHERE id = @p0::bigint AND state = 'pushing'",
    params
  )?
  if n != 1 {
    CloudAgents.PgStore.commit(u)?
    return Ok(value = false)
  }
  if outcome.keep {
    CloudAgents.PgStore.HandoffPushOutcomes.insertOutcomeIn(
      u, sessionId, runSeq, branch, outcome.status, outcome.code, outcome.message, outcome.prNumber, outcome.prUrl, outcome.sha,
      outcome.commits
    )?
  }
  CloudAgents.PgStore.commit(u)?
  return Ok(value = true)
}

/// Whether run `runSeq` of the session has a queue row that still stands for the branch: `pending`, `pushing`
/// or `done`. A `given_up` row does not (its push never reached GitHub, so nothing else covers the branch, #1487),
/// and neither does a run that failed, was cancelled, or whose queueing failed (no row at all). The push
/// flow asks it about a NEWER run before it lets that run's push stand in for an older one (#1449).
pub func hasRowForRun(
  sessionId: in String, runSeq: in Int, sc: in CloudAgents.Pg.TenantScope
): Result[Bool, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [sessionId, toString(runSeq)]
  val rows = CloudAgents.PgStore.q(
    u, "SELECT 1 AS one FROM handoff_push_queue WHERE session_id = @p0 AND run_seq = @p1::integer AND state <> 'given_up' LIMIT 1", params
  )?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = rows.length > 0)
}

/// How the session's CURRENT run's push stands: `isOpen` when the session's `run_seq` has a row that is
/// `pending` or `pushing`. A row of an earlier run is never shown as the current one (the summary shows
/// only the current run's push, like `HandoffPushOutcomes.latestOutcome`).
pub func queueViewForCurrentRun(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[QueueView, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [sessionId]
  val rows = CloudAgents.PgStore.q(
    u,
    "SELECT q.attempts::text AS attempts, q.last_code FROM handoff_push_queue q WHERE q.session_id = @p0 AND q.state IN ('pending', 'pushing') " +
      "AND q.run_seq = (SELECT s.run_seq FROM sessions s WHERE s.tenant_id = q.tenant_id AND s.id = q.session_id) " +
      "ORDER BY q.id DESC LIMIT 1",
    params
  )?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = noQueue())
  }
  return Ok(
    value = QueueView(
      isOpen = true, attempts = parseCount(CloudAgents.PgStore.col(rows[0], "attempts")), lastCode = CloudAgents.PgStore.col(rows[0], "last_code")
    )
  )
}
