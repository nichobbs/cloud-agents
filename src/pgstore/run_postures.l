//! CloudAgents.PgStore.RunPostures — storage for `run_postures` (migration 0035):
//! what network and oversight a run was STARTED with, and the read that gathers a
//! finished run's facts for its provenance ingest (testamur#375).
//!
//! `run_postures` is global (no row-level security) and append-only, like
//! `run_credential_grants`. The decision counts read the tenant tables through the
//! caller's scope.
@runtime_checked
package CloudAgents.PgStore.RunPostures

import Std.Core
import Std.Collections
import Db
import CloudAgents.Pg
import CloudAgents.Db
import CloudAgents.PgStore
import CloudAgents.PgStore.CredentialGrants
import CloudAgents.Repository.Types
import CloudAgents.RunPosture

/// Record how one run was started. Its own committed connection, like the grant.
pub func record(
  sessionId: in String, runSeq: in Int, tenantId: in String, networkPolicy: in String, oversightMode: in String
): Result[Unit, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  // `started_at` is the application clock, as the request rows' `created_at` is.
  val params: slice[String] = [
    sessionId, toString(runSeq), tenantId, networkPolicy, oversightMode, CloudAgents.Repository.Types.nowMillis()
  ]
  CloudAgents.PgStore.ex(
    u,
    "INSERT INTO run_postures (session_id, run_seq, tenant_id, network_policy, oversight_mode, started_at) " +
      "VALUES (@p0, @p1::integer, @p2, @p3, @p4, " + CloudAgents.Pg.msIn(5) + ")",
    params
  )?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = ())
}

func toInt(s: in String): Int {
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

/// The facts of run `runSeq`. A run with no posture row (started before 0035, or
/// whose row could not be written) has unknown network, mode and decision counts;
/// its grants are still reported. Decisions are those requested since the run started:
/// a timed-out secret request counts as denied, a pending one as neither (E3).
pub func factsFor(
  sessionId: in String, runSeq: in Int, sc: in CloudAgents.Pg.TenantScope, harness: in String
): Result[CloudAgents.RunPosture.RunFacts, CloudAgents.Db.DbError] {
  val all = CloudAgents.PgStore.CredentialGrants.listForSession(sessionId, sc.tenantId)?
  val grants: List[CloudAgents.RunPosture.RunGrantRow] = newList()
  for g in all {
    // A handoff push's credential never reaches the agent's container.
    if g.runSeq == runSeq and g.repoSource != "handoff_push" {
      grants.add(CloudAgents.RunPosture.RunGrantRow(
        credentialNames = g.credentialNames, repoSource = g.repoSource, appRepos = g.appRepos, modelSource = g.modelSource))
    }
  }

  var network = ""
  var mode = ""
  var startedAt = ""
  val unscoped = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(unscoped)
  }
  val postureParams: slice[String] = [sessionId, sc.tenantId, toString(runSeq)]
  val postures = CloudAgents.PgStore.q(
    unscoped,
    "SELECT network_policy, oversight_mode, started_at::text AS started_at FROM run_postures " +
      "WHERE session_id = @p0 AND tenant_id = @p1 AND run_seq = @p2::integer ORDER BY id DESC LIMIT 1",
    postureParams
  )?
  CloudAgents.PgStore.commit(unscoped)?
  if postures.length > 0 {
    network = CloudAgents.PgStore.col(postures[0], "network_policy")
    mode = CloudAgents.PgStore.col(postures[0], "oversight_mode")
    startedAt = CloudAgents.PgStore.col(postures[0], "started_at")
  }

  var approved = 0
  var denied = 0
  var prompts = 0
  if startedAt.length > 0 {
    val u = CloudAgents.PgStore.open(sc)?
    defer {
      CloudAgents.PgStore.release(u)
    }
    val params: slice[String] = [sessionId, startedAt]
    val rows = CloudAgents.PgStore.q(
      u,
      "SELECT count(*) FILTER (WHERE d.status IN ('allowed', 'approved'))::text AS approved, " +
        "count(*) FILTER (WHERE d.status IN ('denied', 'timed_out'))::text AS denied, " +
        "count(*) FILTER (WHERE d.prompt AND d.status <> 'pending')::text AS prompts FROM (" +
        "SELECT status, true AS prompt FROM permission_requests WHERE session_id = @p0 AND created_at >= @p1::timestamptz " +
        "UNION ALL SELECT status, false FROM secret_requests WHERE session_id = @p0 AND created_at >= @p1::timestamptz) d",
      params
    )?
    CloudAgents.PgStore.commit(u)?
    if rows.length > 0 {
      approved = toInt(CloudAgents.PgStore.col(rows[0], "approved"))
      denied = toInt(CloudAgents.PgStore.col(rows[0], "denied"))
      prompts = toInt(CloudAgents.PgStore.col(rows[0], "prompts"))
    }
  }

  return Ok(value = CloudAgents.RunPosture.RunFacts(
    runRef = sessionId + "/" + toString(runSeq), harness = harness, networkPolicy = network, oversightMode = mode,
    grants = grants, decisionsKnown = startedAt.length > 0, approved = approved, denied = denied,
    promptDecisions = prompts))
}
