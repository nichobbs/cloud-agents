//! CloudAgents.PgStore.HandoffPushOutcomes: the durable outcome of the end-of-run push of a
//! hand-off session's branch and its draft pull request (`handoff_push_outcomes`, migration
//! `0023`, docs/handoff-token.md "The hand-off summary").
//!
//! The push flow (`CloudAgents.HandoffPushFlow`) logs and audits its outcome; this keeps it, so
//! `GET /api/sessions/{id}/handoff-summary` can say whether the branch was pushed and which draft
//! pull request was opened. A tenant table with forced RLS, append-only for the service role (a
//! second outcome is a new row, never an update). Everything stored is already free of credentials
//! (the flow's messages never carry a token) and is bounded again here: the message is cut to
//! `CloudAgents.HandoffSummary.maxMessageLen`, a pull request number must be digits.
@runtime_checked
package CloudAgents.PgStore.HandoffPushOutcomes

import Std.Core
import CloudAgents.Db
import CloudAgents.HandoffSummary
import CloudAgents.Pg
import CloudAgents.PgStore

func isDigits(s: in String): Bool {
  if s.length.toInt() == 0 or s.length.toInt() > 9 {
    return false
  }
  var i = 0
  while i < s.length.toInt() {
    val c = s.codeUnitAt(i)
    if c < 48 or c > 57 {
      return false
    }
    i = i + 1
  }
  return true
}

func parseCount(s: in String): Int {
  var negative = false
  var n = 0
  var i = 0
  while i < s.length.toInt() and i < 10 {
    val c = s.codeUnitAt(i)
    if c == 45 and i == 0 {
      negative = true
    } else if c >= 48 and c <= 57 {
      n = n * 10 + (c - 48)
    }
    i = i + 1
  }
  return if negative { -1 } else { n }
}

/// Insert one outcome row inside an open unit (the caller commits). `recordOutcome` is the unit of its
/// own; `CloudAgents.PgStore.HandoffPushQueue.finish` calls this in the same transaction that closes the
/// queue row, so a push's outcome and its end are never one without the other.
pub func insertOutcomeIn(
  u: in CloudAgents.PgStore.PgUnit,
  sessionId: in String,
  runSeq: in Int,
  branch: in String,
  status: in String,
  code: in String,
  message: in String,
  prNumber: in String,
  prUrl: in String,
  sha: in String,
  commits: in Int,
): Result[Int, CloudAgents.Db.DbError] {
  val number = if isDigits(prNumber) { prNumber } else { "" }
  val params: slice[String] = [
    sessionId, toString(runSeq), CloudAgents.HandoffSummary.boundedText(branch, 200), status,
    CloudAgents.HandoffSummary.boundedText(code, 64),
    CloudAgents.HandoffSummary.boundedText(message, CloudAgents.HandoffSummary.maxMessageLen), number,
    CloudAgents.HandoffSummary.boundedText(prUrl, 300), CloudAgents.HandoffSummary.boundedText(sha, 64), toString(commits)
  ]
  return CloudAgents.PgStore.ex(
    u,
    "INSERT INTO handoff_push_outcomes (session_id, run_seq, branch, status, code, message, pr_number, pr_url, sha, commits) " +
      "VALUES (@p0, @p1::integer, @p2, @p3, @p4, @p5, @p6, @p7, @p8, @p9::integer)",
    params
  )
}

/// Record the outcome of one push step for `sessionId`'s run `runSeq` (-1 when the run could not be
/// determined). `status` must be one of the outcomes the table allows (never `skipped`; the caller
/// filters with `CloudAgents.HandoffSummary.shouldRecordOutcome`). `commits` is -1 when unknown.
pub func recordOutcome(
  sc: in CloudAgents.Pg.TenantScope,
  sessionId: in String,
  runSeq: in Int,
  branch: in String,
  status: in String,
  code: in String,
  message: in String,
  prNumber: in String,
  prUrl: in String,
  sha: in String,
  commits: in Int,
): Result[Unit, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  insertOutcomeIn(u, sessionId, runSeq, branch, status, code, message, prNumber, prUrl, sha, commits)?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = ())
}

/// Whether run `runSeq` of the session already has an outcome that says its push ended: the branch
/// reached GitHub (`draft_opened`, `draft_exists`, `pushed_no_pr`) or there was nothing to push. The
/// push flow asks it before it mints anything, so a push that succeeded is never repeated whatever
/// asks for it (the queue never offers a closed row, this is the second lock on the same door).
pub func pushEndedForRun(
  sessionId: in String, runSeq: in Int, sc: in CloudAgents.Pg.TenantScope
): Result[Bool, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [sessionId, toString(runSeq)]
  val rows = CloudAgents.PgStore.q(
    u,
    "SELECT count(*)::text AS n FROM handoff_push_outcomes WHERE session_id = @p0 AND run_seq = @p1::integer " +
      "AND status IN ('draft_opened', 'draft_exists', 'pushed_no_pr', 'nothing_to_push')",
    params
  )?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = false)
  }
  return Ok(value = CloudAgents.PgStore.col(rows[0], "n") != "0")
}

/// The most recent push outcome recorded for the session's CURRENT run, or `noPush()` when that run
/// has none. The run is the session's `run_seq` read in the same statement, so an earlier run's
/// outcome is never returned as the current one (#1443): while a later run is in progress, or when its
/// outcome was not recorded (the write is best-effort), the answer is `noPush()`, not the old row.
/// A row recorded with an unknown run (-1) matches no run and is never returned.
pub func latestOutcome(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[CloudAgents.HandoffSummary.PushView, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(
    u,
    "SELECT run_seq::text AS run_seq, branch, status, code, message, pr_number, pr_url, sha, commits::text AS commits, " +
      "to_char(recorded_at AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"') AS recorded_at " +
      "FROM handoff_push_outcomes WHERE session_id = @p0 AND run_seq = " +
      "(SELECT s.run_seq FROM sessions s WHERE s.tenant_id = handoff_push_outcomes.tenant_id AND s.id = handoff_push_outcomes.session_id) " +
      "ORDER BY handoff_push_outcomes.id DESC LIMIT 1",
    [sessionId]
  )?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = CloudAgents.HandoffSummary.noPush())
  }
  val r = rows[0]
  val seqText = CloudAgents.PgStore.col(r, "run_seq")
  return Ok(
    value = PushView(
      recorded = true, runSeq = if seqText.startsWith("-") { -1 } else { parseCount(seqText) }, branch = CloudAgents.PgStore.col(r, "branch"),
      status = CloudAgents.PgStore.col(r, "status"), code = CloudAgents.PgStore.col(r, "code"),
      message = CloudAgents.PgStore.col(r, "message"), prNumber = CloudAgents.PgStore.col(r, "pr_number"),
      prUrl = CloudAgents.PgStore.col(r, "pr_url"), sha = CloudAgents.PgStore.col(r, "sha"),
      commits = parseCount(CloudAgents.PgStore.col(r, "commits")), recordedAt = CloudAgents.PgStore.col(r, "recorded_at")
    )
  )
}
