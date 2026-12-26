//! CloudAgents.EgressReports: sends each ended run's connections to the platform
//! (docs/egress-policy.md "Reporting"), through the graph-ingest outbox, so delivery is
//! retried and uses the organisation's ingest token.
@runtime_checked
package CloudAgents.EgressReports

import Std.Core
import Std.Collections
import Std.Environment
import CloudAgents.Db
import CloudAgents.Pg
import CloudAgents.Repository
import CloudAgents.EgressAuth
import CloudAgents.EgressReport
import CloudAgents.GraphIngestDrain
import CloudAgents.PgStore.Egress as Store

val batchLimit = 20

/// Where reports go, `None` when reporting is off: attribution must be on and a graph ingest
/// URL configured.
pub func destination(): Option[String] {
  if not CloudAgents.EgressAuth.isUsableSecret(CloudAgents.EgressAuth.configuredSecret()) {
    return None
  }
  return CloudAgents.EgressReport.egressUrl(Std.Environment.getVarOrDefault("CLOUDAGENTS_GRAPH_INGEST_URL", ""))
}

// Destinations past the per-run bounds were only counted.
func overflowed(contacts: in List[CloudAgents.EgressReport.Contact]): Bool {
  var i = 0
  while i < contacts.count {
    if contacts[i].host == Store.overflowHost {
      return true
    }
    i = i + 1
  }
  return false
}

func send(url: in String, due: in Store.DueReport): Unit {
  val data = match Store.loadReport(due) {
    case Ok(Some(d)) -> d
    case Ok(None) -> return ()
    case Err(e) -> {
      println("WARNING: egress report not built for " + due.sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
      return ()
    }
  }
  // A previous report of this run still waiting to be delivered: a newer one sent now could be
  // overtaken by the older, which replaces it.
  match Store.outboxPending(due.owner, data.outboxId) {
    case Ok(false) -> ()
    case Ok(true) -> return ()
    case Err(e) -> {
      println("WARNING: egress report delayed for " + due.sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
      return ()
    }
  }
  val cover = CloudAgents.EgressReport.coverage(
    data.run.policy, data.run.otherPaths, data.readPastEnd, data.lostData,
    data.contacts.count > CloudAgents.EgressReport.maxDestinations or overflowed(data.contacts),
  )
  val body = CloudAgents.EgressReport.document(data.run, data.contacts, cover)
  val row = match CloudAgents.Repository.enqueueGraphIngest(due.sessionId, body, url, due.owner) {
    case Ok(r) -> r
    case Err(e) -> {
      println("WARNING: egress report not queued for " + due.sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
      return ()
    }
  }
  match Store.markReported(due, data.readAt, row.id) {
    case Ok(_) -> ()
    case Err(e) -> println("WARNING: egress report not marked for " + due.sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.Repository.claimGraphIngest(row.id, due.owner) {
    case Ok(true) -> {
      val delivered = CloudAgents.GraphIngestDrain.attemptDeliverRow(row, due.owner)
    }
    case Ok(false) -> ()
    case Err(e) -> println("WARNING: egress report left for the drain: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

/// Send the reports that are due. Never fails the caller.
pub func flush(): Unit {
  val url = match destination() {
    case Some(u) -> u
    case None -> return ()
  }
  match Store.claimDueReports(batchLimit) {
    case Ok(due) -> {
      var i = 0
      while i < due.count {
        send(url, due[i])
        i = i + 1
      }
    }
    case Err(e) -> println("WARNING: egress reports not claimed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}
