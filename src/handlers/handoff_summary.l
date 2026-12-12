//! CloudAgents.HandoffSummaryHandlers: `GET /api/sessions/{id}/handoff-summary`, the one bounded
//! response a separate product (Rangefinder) reads when a hand-off run has ended
//! (docs/handoff-token.md "The hand-off summary", docs/rangefinder-handoff.md build step 3).
//!
//! It gathers, for ONE session the caller owns (a hand-off token's own sessions, or an ordinary
//! user's own): the branch and whether the end-of-run push reached GitHub, the draft pull request
//! if one was opened, the commits ahead of the default branch, the ledger summary
//! (`CloudAgents.Ledger.Summary`), the capture hash-chain check over the stored `session_events`
//! (`CloudAgents.Capture.verifyChain`, paged and capped), the run status and the credential grants
//! (names, source, repositories and expiry only). All of it is labelled "captured by the runner":
//! it shows what happened, verifies nothing and counts for nothing in a ready condition
//! (`CloudAgents.HandoffSummary`). It writes nothing and mints nothing, so a freeze does not stop it.
//!
//! Ownership is the ordinary session rule, so another token, another user and another
//! organisation all get the same 404 as a session that does not exist. The route is also on the
//! `rf_` token's closed allowlist (`CloudAgents.Handoff.classifyRoute`).
package CloudAgents.HandoffSummaryHandlers

import Std.Core
import Web
import CloudAgents.Auth
import CloudAgents.Db
import CloudAgents.HandoffSummary
import CloudAgents.Pg
import CloudAgents.Ledger.Service
import CloudAgents.Ledger.Summary
import CloudAgents.PgStore.CredentialGrants
import CloudAgents.PgStore.HandoffPushOutcomes
import CloudAgents.PgStore.HandoffPushQueue
import CloudAgents.PgStore.SessionEvents
import CloudAgents.RunnerCredentials
import CloudAgents.SessionStore

func dbError(what: in String, e: in CloudAgents.Db.DbError): Web.ApiError {
  println("ERROR: hand-off summary (" + what + "): " + CloudAgents.Db.dbErrorMessage(e))
  return Web.internalError("database unavailable")
}

/// Check the session's captured hash chain page by page, up to `maxChainEvents` events, holding
/// only one page in memory. Stops at the first broken page.
func checkChain(sessionId: in String, sc: in CloudAgents.Pg.TenantScope): Result[CloudAgents.HandoffSummary.ChainView, Web.ApiError] {
  var progress = CloudAgents.HandoffSummary.startChain()
  var more = false
  var finished = false
  while not finished {
    val limit = CloudAgents.HandoffSummary.nextPageLimit(progress.checked)
    if limit == 0 {
      // The cap is reached: say whether anything lies beyond it.
      val beyond = match CloudAgents.PgStore.SessionEvents.sessionEventsAfterSeqLimited(sessionId, sc, progress.lastSeq, 1) {
        case Ok(p) -> p
        case Err(e) -> return Err(error = dbError("events", e))
      }
      more = beyond.length.toInt() > 0
      finished = true
    } else {
      val page = match CloudAgents.PgStore.SessionEvents.sessionEventsAfterSeqLimited(sessionId, sc, progress.lastSeq, limit) {
        case Ok(p) -> p
        case Err(e) -> return Err(error = dbError("events", e))
      }
      progress = CloudAgents.HandoffSummary.advanceChain(progress, page)
      if page.length.toInt() < limit or not progress.intact {
        finished = true
      }
    }
  }
  return Ok(value = CloudAgents.HandoffSummary.chainView(progress, more))
}

/// The grants the caller may see (their own: a session has one owner), as the summary lists them.
func grantViews(
  rows: in slice[CloudAgents.PgStore.CredentialGrants.StoredGrant], callerId: in String
): slice[CloudAgents.HandoffSummary.GrantView] {
  var acc: slice[CloudAgents.HandoffSummary.GrantView] = []
  for r in rows {
    if r.userId == callerId {
      acc = acc.append(
        GrantView(
          runSeq = r.runSeq, source = r.repoSource, mode = r.mode, harness = r.harness,
          names = CloudAgents.HandoffSummary.capNames(CloudAgents.RunnerCredentials.namesFromJsonArray(r.credentialNames)),
          repos = CloudAgents.HandoffSummary.capNames(CloudAgents.RunnerCredentials.namesFromJsonArray(r.appRepos)),
          expiresAt = r.appTokenExpiresAt, modelSource = r.modelSource
        )
      )
    }
  }
  return acc
}

/// GET /api/sessions/{id}/handoff-summary.
pub func handoffSummaryHandler(id: in String): Result[String, Web.ApiError] {
  if id.length == 0 {
    return Err(error = Web.badRequest("id is required"))
  }
  val sc = CloudAgents.Auth.requestScope()
  val callerId = CloudAgents.Auth.currentUserId()
  val session = match CloudAgents.SessionStore.getSession(id, sc) {
    case Ok(Some(s)) -> s
    case Ok(None) -> return Err(error = Web.notFound("Session not found"))
    case Err(e) -> return Err(error = dbError("session", e))
  }
  val ctx = match CloudAgents.Ledger.Service.sessionContext(id) {
    case Ok(c) -> c
    case Err(f) -> return Err(error = if f.status == "not_found" { Web.notFound(f.message) } else { Web.internalError(f.message) })
  }
  val ledger = match CloudAgents.Ledger.Service.summaryFor(ctx) {
    case Ok(s) -> s
    case Err(f) -> return Err(error = Web.internalError(f.message))
  }
  val chain = checkChain(id, sc)?
  val push = match CloudAgents.PgStore.HandoffPushOutcomes.latestOutcome(id, sc) {
    case Ok(p) -> p
    case Err(e) -> return Err(error = dbError("push outcome", e))
  }
  // A push still queued or being made is `pending`, never "not pushed"; only read when no outcome is recorded.
  val queued = if push.recorded {
    CloudAgents.HandoffSummary.noQueued()
  } else {
    match CloudAgents.PgStore.HandoffPushQueue.queueViewForCurrentRun(id, sc) {
      case Ok(q) -> QueuedView(queued = q.isOpen, attempts = q.attempts, lastCode = q.lastCode)
      case Err(e) -> return Err(error = dbError("push queue", e))
    }
  }
  val rows = match CloudAgents.PgStore.CredentialGrants.listForSession(id, sc.tenantId) {
    case Ok(r) -> r
    case Err(e) -> return Err(error = dbError("credential grants", e))
  }
  val grants = grantViews(rows, callerId)
  val input = SummaryInput(
    sessionId = id, repoUrl = session.repoUrl, branch = session.branch, runStatus = session.status, push = push, queued = queued, chain = chain,
    ledgerJson = ledger.toJson(), grants = grants, grantRowCount = grants.length.toInt()
  )
  return Ok(value = CloudAgents.HandoffSummary.renderSummary(input))
}
