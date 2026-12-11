//! CloudAgents.HandoffPushDrain: the queued end-of-run push of hand-off sessions, from the end of the
//! run that queues it to the drain that makes it (docs/runner-credentials.md "The push is queued").
//!
//! Two entry points, both plain sync functions (no `await`, so this package is importable from a
//! `@test_module` and lyric-lang#6249 does not apply):
//!
//!  - `enqueueRun`, called by the end of a SUCCESSFUL run: one row for the run, then the run's result is
//!    returned at once. Nothing here mints a token, calls GitHub or runs a container.
//!  - `drain`, behind the operator-polled `POST /api/maintenance/drain-handoff-push`: claims due rows
//!    (`CloudAgents.PgStore.HandoffPushQueue.claimDue`, which counts the attempt before any token exists),
//!    makes the push through a `PushAttempter` (the real one runs Docker and GitHub, see
//!    `CloudAgents.HandoffPushDocker`; the tests use a scripted one), and settles each row by
//!    `CloudAgents.HandoffPushQueue.disposition`: closed with its outcome in one transaction, or
//!    scheduled for a bounded retry. A row whose worker was lost mid-attempt is closed as interrupted and
//!    NEVER attempted again, because its result is unknown and a second token for a push that may have
//!    succeeded is what the queue exists not to mint.
//!
//! Every row ends in an outcome the hand-off summary already understands (`draft_opened`,
//! `draft_exists`, `pushed_no_pr`, `nothing_to_push`, `refused`, `failed`), and while it has not, the
//! summary says `pending`, never "not pushed".
@runtime_checked
package CloudAgents.HandoffPushDrain

import Std.Core
import CloudAgents.Db
import CloudAgents.Handoff
import CloudAgents.HandoffPushFlow
import CloudAgents.HandoffPushQueue
import CloudAgents.HandoffSummary
import CloudAgents.Pg
import CloudAgents.PgStore.HandoffPushQueue
import CloudAgents.PgStore.Sessions

/// Makes one attempt of one queued push and says how it ended. The real one is
/// `CloudAgents.HandoffPushDocker.DockerPushAttempter`.
pub interface PushAttempter {
  func attempt(job: in CloudAgents.PgStore.HandoffPushQueue.QueuedPush): CloudAgents.HandoffPushFlow.PushOutcome
}

/// What one drain call did. `closed` rows ended with the branch on GitHub or nothing to push, `retried`
/// went back to the queue, `gaveUp` ended without the branch pushed, `interrupted` were left by a lost
/// worker, `lost` are rows whose claim was gone when the attempt ended (someone else settled them) and
/// `failedWrites` could not be settled because the database failed (they end as interrupted later).
pub record DrainReport {
  pub claimed: Int
  pub closed: Int
  pub retried: Int
  pub gaveUp: Int
  pub interrupted: Int
  pub lost: Int
  pub failedWrites: Int
}

pub func reportJson(r: in DrainReport): String {
  return "{\"claimed\":" + toString(r.claimed) + ",\"closed\":" + toString(r.closed) + ",\"retried\":" + toString(r.retried) +
    ",\"gave_up\":" +
    toString(r.gaveUp) +
    ",\"interrupted\":" +
    toString(r.interrupted) +
    ",\"lost\":" +
    toString(r.lost) +
    ",\"failed_writes\":" +
    toString(r.failedWrites) +
    "}"
}

/// Queue the push of the run now ending on `sessionId`. Called by the end of a SUCCESSFUL run, and only
/// does anything for a session owned by an `rf_` token's synthetic owner. The run is the session's
/// current run (the run that is ending), else its latest. Never fails the run: a failure is logged, and
/// the summary then reads `not_recorded` for the run (the push was never queued), never "pushed".
pub func enqueueRun(
  sc: in CloudAgents.Pg.TenantScope, sessionId: in String, repoUrl: in String, branch: in String, harness: in String, profileId: in String
): Unit {
  if not CloudAgents.Handoff.isHandoffUserId(sc.userId) {
    return ()
  }
  val runSeq = match CloudAgents.PgStore.Sessions.currentRunSeq(sessionId, sc) {
    case Ok(Some(n)) -> n
    case _ -> match CloudAgents.PgStore.Sessions.latestRunSeq(sessionId, sc) {
      case Ok(Some(n)) -> n
      case _ -> {
        println("WARNING: hand-off push not queued for session " + sessionId + ": its run number could not be read")
        return ()
      }
    }
  }
  match CloudAgents.PgStore.HandoffPushQueue.enqueue(sc, sessionId, runSeq, repoUrl, branch, harness, profileId) {
    case Ok(inserted) -> {
      if inserted {
        println("hand-off push queued: session=" + sessionId + " run=" + toString(runSeq))
      } else {
        println("hand-off push already queued: session=" + sessionId + " run=" + toString(runSeq))
      }
    }
    case Err(e) -> println("WARNING: hand-off push not queued for session " + sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func keepsOutcome(o: in CloudAgents.HandoffPushFlow.PushOutcome): Bool {
  return CloudAgents.HandoffSummary.shouldRecordOutcome(o.status, o.code)
}

func finalOutcomeOf(o: in CloudAgents.HandoffPushFlow.PushOutcome, message: in String): CloudAgents.PgStore.HandoffPushQueue.FinalOutcome {
  return FinalOutcome(
    keep = keepsOutcome(o), status = o.status, code = o.code, message = message, prNumber = o.prNumber, prUrl = o.prUrl, sha = o.sha,
    commits = o.commits
  )
}

/// A database write that is tried twice: the push has already happened by now, and a transient database
/// error is the one thing that would turn a finished push into an "interrupted" one.
func finishTwice(
  job: in CloudAgents.PgStore.HandoffPushQueue.QueuedPush, finalState: in String, outcome: in CloudAgents.PgStore.HandoffPushQueue.FinalOutcome
): Result[Bool, CloudAgents.Db.DbError] {
  match CloudAgents.PgStore.HandoffPushQueue.finish(job.tenant, job.id, job.sessionId, job.runSeq, job.branch, finalState, outcome) {
    case Ok(b) -> return Ok(value = b)
    case Err(_) -> return CloudAgents.PgStore.HandoffPushQueue.finish(job.tenant, job.id, job.sessionId, job.runSeq, job.branch, finalState, outcome)
  }
}

func retryTwice(
  job: in CloudAgents.PgStore.HandoffPushQueue.QueuedPush, delaySeconds: in Int, code: in String, message: in String
): Result[Bool, CloudAgents.Db.DbError] {
  match CloudAgents.PgStore.HandoffPushQueue.scheduleRetry(job.tenant, job.id, delaySeconds, code, message) {
    case Ok(b) -> return Ok(value = b)
    case Err(_) -> return CloudAgents.PgStore.HandoffPushQueue.scheduleRetry(job.tenant, job.id, delaySeconds, code, message)
  }
}

/// How one claimed row was settled.
val settledClosed: String = "closed"
val settledRetried: String = "retried"
val settledGaveUp: String = "gave_up"
val settledInterrupted: String = "interrupted"
val settledLost: String = "lost"
val settledWriteFailed: String = "write_failed"

func settleWrite(r: in Result[Bool, CloudAgents.Db.DbError], what: in String, job: in CloudAgents.PgStore.HandoffPushQueue.QueuedPush, ok: in String): String {
  match r {
    case Ok(closedHere) -> return if closedHere { ok } else { settledLost }
    case Err(e) -> {
      println(
        "ERROR: could not settle the hand-off push of session " + job.sessionId + " (" + what + "): " + CloudAgents.Db.dbErrorMessage(e) +
          "; the row ends as interrupted when its lease runs out"
      )
      return settledWriteFailed
    }
  }
}

/// Settle a row whose worker was lost: closed as interrupted, an outcome the summary understands
/// (`failed`, code `interrupted`). Nothing is attempted.
func settleInterrupted(job: in CloudAgents.PgStore.HandoffPushQueue.QueuedPush): String {
  println("WARNING: hand-off push of session " + job.sessionId + " run " + toString(job.runSeq) + " was interrupted; it is not attempted again")
  val outcome = FinalOutcome(
    keep = true, status = "failed", code = CloudAgents.HandoffPushQueue.interruptedCode,
    message = CloudAgents.HandoffPushQueue.interruptedMessage(job.attempts), prNumber = "", prUrl = "", sha = "", commits = -1
  )
  val r = settleWrite(finishTwice(job, CloudAgents.HandoffPushQueue.stateGivenUp, outcome), "interrupted", job, settledInterrupted)
  return r
}

/// Settle a row after the attempt that made it `job.attempts` attempts in all.
func settleAttempt(job: in CloudAgents.PgStore.HandoffPushQueue.QueuedPush, o: in CloudAgents.HandoffPushFlow.PushOutcome): String {
  val d = CloudAgents.HandoffPushQueue.disposition(o.status, o.code, job.attempts)
  if d == CloudAgents.HandoffPushQueue.dispositionDone {
    return settleWrite(finishTwice(job, CloudAgents.HandoffPushQueue.stateDone, finalOutcomeOf(o, o.message)), "done", job, settledClosed)
  }
  if d == CloudAgents.HandoffPushQueue.dispositionRetry {
    val delay = CloudAgents.HandoffPushQueue.retryDelaySeconds(job.attempts)
    println(
      "hand-off push of session " + job.sessionId + " failed (" + o.code + "), attempt " + toString(job.attempts) + " of " +
        toString(CloudAgents.HandoffPushQueue.maxAttempts) +
        "; retrying in " +
        toString(delay) +
        "s"
    )
    return settleWrite(retryTwice(job, delay, o.code, o.message), "retry", job, settledRetried)
  }
  val message = CloudAgents.HandoffPushQueue.exhaustedMessage(o.message, job.attempts, CloudAgents.HandoffPushQueue.isRetryable(o.status, o.code))
  return settleWrite(
    finishTwice(job, CloudAgents.HandoffPushQueue.stateGivenUp, finalOutcomeOf(o, message)), "given up", job, settledGaveUp
  )
}

/// Make the push of ONE claimed row and settle it: what `drain` does for each row it claims. A row whose
/// worker was lost (`priorState` `pushing`) is closed as interrupted, not attempted. Returns how it was
/// settled (`closed`, `retried`, `gave_up`, `interrupted`, `lost`, `write_failed`).
pub func settleClaimed(attempter: in PushAttempter, job: in CloudAgents.PgStore.HandoffPushQueue.QueuedPush): String {
  if job.priorState == CloudAgents.HandoffPushQueue.statePushing {
    return settleInterrupted(job)
  }
  return settleAttempt(job, attempter.attempt(job))
}

/// Claim up to `limit` due rows and make each one's push. Safe to call repeatedly and from several
/// instances at once: a claim leases its rows, a row not yet due is untouched, and a closed row is never
/// claimed.
pub func drain(attempter: in PushAttempter, limit: in Int): Result[DrainReport, CloudAgents.Db.DbError] {
  val rows = clampedLimit(limit)
  val jobs = CloudAgents.PgStore.HandoffPushQueue.claimDue(rows, CloudAgents.HandoffPushQueue.leaseSeconds(rows))?
  var closed = 0
  var retried = 0
  var gaveUp = 0
  var interrupted = 0
  var lost = 0
  var failedWrites = 0
  for job in jobs {
    val how = settleClaimed(attempter, job)
    if how == settledClosed {
      closed = closed + 1
    } else if how == settledRetried {
      retried = retried + 1
    } else if how == settledGaveUp {
      gaveUp = gaveUp + 1
    } else if how == settledInterrupted {
      interrupted = interrupted + 1
    } else if how == settledLost {
      lost = lost + 1
    } else {
      failedWrites = failedWrites + 1
    }
  }
  return Ok(
    value = DrainReport(
      claimed = jobs.length.toInt(), closed = closed, retried = retried, gaveUp = gaveUp, interrupted = interrupted, lost = lost,
      failedWrites = failedWrites
    )
  )
}

func clampedLimit(limit: in Int): Int {
  return CloudAgents.HandoffPushQueue.clampDrainLimit(limit)
}
