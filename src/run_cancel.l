//! CloudAgents.RunCancel: what cancelling a run does besides stopping its
//! container, shared by the cancel routes (handlers/sessions.l) and a behaviour
//! rule's pre-authorised cancel (docker_manager.l). The caller records the
//! cancel marker first, calls `beforeStop`, stops the container, then
//! `afterStop`. `sc` is always the session owner's scope.
package CloudAgents.RunCancel

import Std.Core
import CloudAgents.Db
import CloudAgents.Ledger.Observer
import CloudAgents.Pg
import CloudAgents.PgStore.RunModelTokens
import CloudAgents.Repository
import CloudAgents.RunModelTokens
import CloudAgents.SessionStore

/// The start of the error a run ends with when a behaviour rule cancelled it.
/// `afterStop` has then already recorded the run, so callers must not record it
/// again as failed.
pub func ruleCancelPrefix(): String {
  return "run cancelled: behaviour rule "
}

/// Take the run's tokens away and return the id of the run being cancelled
/// ("" when it cannot be found).
pub func beforeStop(id: in String, sc: in CloudAgents.Pg.TenantScope): String {
  // The callback token dies with the cancel: a run that is being stopped gets no
  // more API access in the meantime (best-effort; the run's end clears it too).
  val _ = CloudAgents.SessionStore.invalidateCallbackToken(id, sc)
  // So does the run's model proxy token, if it had one (docs/org-model-credentials.md 2.11.4).
  // A failed revoke is logged (never the token or its hash) rather than dropped: the token then lives until the
  // run's end revokes it or its 35-minute expiry, and the proxy refuses a run that is no longer RUNNING (#1463).
  match CloudAgents.PgStore.RunModelTokens.revokeForSession(sc.tenantId, id, CloudAgents.RunModelTokens.reasonCancel) {
    case Ok(_) -> ()
    case Err(e) -> println(
      "WARNING: could not revoke the model proxy token of cancelled session " + id + ": " +
        CloudAgents.Db.dbErrorMessage(e)
    )
  }
  // Capture the active run's id BEFORE it is marked 'cancelled', so the
  // completion webhook can carry the real run id rather than an empty one
  // (#258). Best-effort: on a lookup miss/error we skip the event rather than
  // emit one with an empty run_id (#256). At most one 'running' row per session.
  var runId = ""
  match CloudAgents.Repository.listRuns(id, sc) {
    case Ok(runs) -> {
      var k = 0
      while k < runs.length and runId.length == 0 {
        if runs[k].status == "running" {
          runId = runs[k].id
        }
        k = k + 1
      }
    }
    case Err(_) -> ()
  }
  return runId
}

/// Record the cancel once the container is gone.
pub func afterStop(id: in String, sc: in CloudAgents.Pg.TenantScope, runId: in String): Unit {
  val _ = CloudAgents.Repository.finishSessionRuns(id, sc, "cancelled")
  // A cancel is a run completion too: notify like succeeded/failed (#252), but
  // only with a real run id (#258).
  if runId.length > 0 {
    val _ = CloudAgents.Repository.enqueueWebhookEvent(sc, id, runId, "cancelled")
    // Session ledger observer (docs/session-ledger.md §10): queue an
    // end-of-run pass if this session is observed. Best-effort.
    CloudAgents.Ledger.Observer.onRunFinished(id)
  }
}
