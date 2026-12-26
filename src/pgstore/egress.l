//! CloudAgents.PgStore.Egress: what each run connected to, from the egress proxy's log
//! (docs/egress-policy.md "Collection"; migration 0036).
@runtime_checked
package CloudAgents.PgStore.Egress

import Std.Core
import Std.Collections
import Db
import CloudAgents.Db
import CloudAgents.Pg
import CloudAgents.PgStore
import CloudAgents.Scope
import CloudAgents.EgressLines
import CloudAgents.EgressReport

/// Distinct destinations kept per run before further ones are folded into `overflowHost`.
/// Allowed destinations have their own, far larger, bound: a run that floods refused junk
/// first must not push a real connection out of the record.
pub val maxRefusedPerRun = 1000

pub val maxAllowedPerRun = 5000

/// Where destinations beyond the bounds are counted.
pub val overflowHost = "egress-overflow.invalid"

/// The tenant and owner of a session, `None` when there is no such session.
pub func sessionScope(sessionId: in String): Result[Option[CloudAgents.Scope.TenantScope], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT tenant_id, user_id FROM public.egress_session_scope(@p0)", [sessionId])?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(
    value = Some(
      CloudAgents.Scope.TenantScope(
        tenantId = CloudAgents.PgStore.col(rows[0], "tenant_id"),
        userId = CloudAgents.PgStore.col(rows[0], "user_id")
      )
    )
  )
}

val upsert = "INSERT INTO egress_contacts AS c (session_id, run_seq, host, port, decision, failed, attempts, bytes, " +
  "first_at, last_at) SELECT @p0, @p1::integer, @p2, @p3::integer, @p4, @p8 = '1', @p9::bigint, @p5::bigint, " +
  "@p6::timestamptz, @p10::timestamptz WHERE EXISTS (SELECT 1 FROM egress_contacts e WHERE e.session_id = @p0 " +
  "AND e.run_seq = @p1::integer AND e.host = @p2 AND e.port = @p3::integer AND e.decision = @p4 " +
  "AND e.failed = (@p8 = '1')) OR (SELECT count(*) FROM egress_contacts n WHERE n.session_id = @p0 " +
  "AND n.run_seq = @p1::integer AND (n.decision = 'allow' AND NOT n.failed) = (@p4 = 'allow' AND @p8 <> '1')) " +
  "< @p7::integer ON CONFLICT (tenant_id, session_id, run_seq, host, port, decision, failed) DO UPDATE SET " +
  "attempts = c.attempts + excluded.attempts, bytes = c.bytes + excluded.bytes, " +
  "first_at = LEAST(c.first_at, excluded.first_at), last_at = GREATEST(c.last_at, excluded.last_at) " +
  "RETURNING 1 AS ok"

// One upsert per destination, not per line, so a flood of one request costs one statement.
func groupLines(lines: in List[CloudAgents.EgressLines.EgressLine]): List[Group] {
  val index: Map[String, Int] = newMap()
  val groups: List[Group] = newList()
  var i = 0
  while i < lines.count {
    val l = lines[i]
    // Space cannot occur in a session id or a normalised host.
    val key = l.sessionId + " " + toString(l.runSeq) + " " + l.host + " " + toString(l.port) + " " + l.decision + " " +
      toString(l.failed)
    if index.containsKey(key) {
      val slot: Int = index[key]
      val g = groups[slot]
      groups[slot] = Group(
        line = g.line, attempts = g.attempts + 1, bytes = g.bytes + l.bytes,
        lastAt = if l.at > g.lastAt { l.at } else { g.lastAt },
      )
    } else {
      index.add(key, groups.count)
      groups.add(Group(line = l, attempts = 1, bytes = l.bytes, lastAt = l.at))
    }
    i = i + 1
  }
  return groups
}

record Group {
  line: CloudAgents.EgressLines.EgressLine
  attempts: Int
  bytes: Long
  lastAt: String
}

/// Add one tenant's lines of a batch, once: a batch name already recorded for this tenant
/// changes nothing. Returns whether the batch was new.
pub func addLines(
  sc: in CloudAgents.Pg.TenantScope, batch: in String, lines: in List[CloudAgents.EgressLines.EgressLine],
): Result[Bool, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val fresh = CloudAgents.PgStore.q(
    u, "INSERT INTO egress_batches (batch) VALUES (@p0) ON CONFLICT (tenant_id, batch) DO NOTHING RETURNING 1 AS ok", [batch]
  )?
  if fresh.length == 0 {
    return Ok(value = false)
  }
  val groups = groupLines(lines)
  var i = 0
  while i < groups.count {
    val g = groups[i]
    val l = g.line
    val bound = if l.decision == "allow" and not l.failed { maxAllowedPerRun } else { maxRefusedPerRun }
    val failed = if l.failed { "1" } else { "0" }
    val params: slice[String] = [
      l.sessionId, toString(l.runSeq), l.host, toString(l.port), l.decision, toString(g.bytes), l.at, toString(bound),
      failed, toString(g.attempts), g.lastAt
    ]
    val rows = CloudAgents.PgStore.q(u, upsert, params)?
    if rows.length == 0 {
      // Over the bound: counted, under one name, so it cannot grow further.
      val over: slice[String] = [
        l.sessionId, toString(l.runSeq), overflowHost, "0", "invalid", toString(g.bytes), l.at, toString(2147483647),
        "0", toString(g.attempts), g.lastAt
      ]
      val ignored = CloudAgents.PgStore.q(u, upsert, over)?
    }
    // Last, so a report that read before this commit sees an older revision and is sent again.
    if i + 1 == groups.count or groups[i + 1].line.sessionId != l.sessionId or groups[i + 1].line.runSeq != l.runSeq {
      val run: slice[String] = [l.sessionId, toString(l.runSeq)]
      val bumped = CloudAgents.PgStore.q(
        u, "UPDATE egress_runs SET revision = revision + 1 WHERE session_id = @p0 AND run_seq = @p1::integer RETURNING 1 AS ok", run
      )?
    }
    i = i + 1
  }
  CloudAgents.PgStore.commit(u)?
  return Ok(value = true)
}

/// Record how far the collector has read and whether it lost log data.
pub func recordProgress(readThrough: in String, gap: in Bool): Result[Unit, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [readThrough, if gap { "1" } else { "0" }]
  val rows = CloudAgents.PgStore.q(
    u,
    "INSERT INTO egress_collector AS c (id, read_through, gap_at, seen_at) VALUES (1, NULLIF(@p0, '')::timestamptz, " +
      "CASE WHEN @p1 = '1' THEN now() END, now()) ON CONFLICT (id) DO UPDATE SET " +
      "read_through = COALESCE(excluded.read_through, c.read_through), gap_at = COALESCE(excluded.gap_at, c.gap_at), " +
      "seen_at = now() RETURNING 1 AS ok",
    params,
  )?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = ())
}

/// Forget batch names older than a day: a collector retries within seconds.
pub func pruneBatches(sc: in CloudAgents.Pg.TenantScope): Result[Unit, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val none: slice[String] = []
  val rows = CloudAgents.PgStore.q(u, "DELETE FROM egress_batches WHERE received_at < now() - interval '1 day' RETURNING 1 AS ok", none)?
  // Nothing is kept beyond 30 days.
  val stale = CloudAgents.PgStore.q(u, "DELETE FROM egress_contacts WHERE last_at < now() - interval '30 days' RETURNING 1 AS ok", none)?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = ())
}

/// Note a run that started, so its connections are reported however it ends.
pub func recordRunStart(sc: in CloudAgents.Pg.TenantScope, run: in CloudAgents.EgressReport.ReportRun): Result[Unit, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [
    run.sessionId, toString(run.runSeq), sc.userId, run.harness, run.repoUrl, run.policy, if run.otherPaths { "1" } else { "0" }
  ]
  val rows = CloudAgents.PgStore.q(
    u,
    "INSERT INTO egress_runs (session_id, run_seq, user_id, harness, repo_url, policy, other_paths) " +
      "VALUES (@p0, @p1::integer, @p2, @p3, @p4, @p5, @p6 = '1') ON CONFLICT (tenant_id, session_id, run_seq) " +
      "DO NOTHING RETURNING 1 AS ok",
    params,
  )?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = ())
}

/// A run whose report is due.
pub record DueReport {
  pub owner: CloudAgents.Scope.TenantScope
  pub sessionId: String
  pub runSeq: Int
}

/// Lease up to `limit` due reports, in every tenant.
pub func claimDueReports(limit: in Int): Result[List[DueReport], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(
    u,
    "SELECT tenant_id, session_id, run_seq::text AS run_seq, user_id FROM public.claim_egress_reports(@p0::integer, 120)",
    [toString(limit)],
  )?
  CloudAgents.PgStore.commit(u)?
  val acc: List[DueReport] = newList()
  var i = 0
  while i < rows.length {
    acc.add(
      DueReport(
        owner = CloudAgents.Scope.TenantScope(
          tenantId = CloudAgents.PgStore.col(rows[i], "tenant_id"), userId = CloudAgents.PgStore.col(rows[i], "user_id")
        ),
        sessionId = CloudAgents.PgStore.col(rows[i], "session_id"),
        runSeq = digitsOf(CloudAgents.PgStore.col(rows[i], "run_seq"))
      )
    )
    i = i + 1
  }
  return Ok(value = acc)
}

func digitsOf(s: in String): Int {
  var acc = 0
  var i = 0
  while i < s.length {
    acc = acc * 10 + (s.codeUnitAt(i) - 48)
    i = i + 1
  }
  return acc
}

/// What one report is built from. `readAt` is the database time the rows were read, recorded
/// as the send time so that lines arriving after it cause another send.
pub record ReportData {
  pub run: CloudAgents.EgressReport.ReportRun
  pub contacts: List[CloudAgents.EgressReport.Contact]
  pub readPastEnd: Bool
  pub lostData: Bool
  pub outboxId: String
  pub readAt: String
  pub revision: String    // read before the contacts
}

val utc = "'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"'"

pub func loadReport(due: in DueReport): Result[Option[ReportData], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(due.owner)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val key: slice[String] = [due.sessionId, toString(due.runSeq)]
  val heads = CloudAgents.PgStore.q(
    u,
    "SELECT r.harness, r.repo_url, r.policy, CASE WHEN r.other_paths THEN '1' ELSE '0' END AS other_paths, " +
      "to_char(r.started_at AT TIME ZONE 'UTC', " + utc + ") AS started_at, r.outbox_id, now()::text AS read_at, r.revision::text AS revision, " +
      "CASE WHEN EXISTS (SELECT 1 FROM egress_collector c WHERE c.read_through > r.ended_at + interval '5 seconds') " +
      "THEN '1' ELSE '0' END AS past_end, " +
      "CASE WHEN EXISTS (SELECT 1 FROM egress_collector c WHERE c.gap_at >= r.started_at) " +
      // Another run's credential may have been usable during this one (docs/egress-policy.md "Revocation").
      "OR public.egress_stale_credential(r.user_id, r.harness, r.session_id, r.run_seq, r.started_at, " +
      "COALESCE(r.ended_at, now())) THEN '1' ELSE '0' END AS lost " +
      "FROM egress_runs r WHERE r.session_id = @p0 AND r.run_seq = @p1::integer",
    key,
  )?
  if heads.length == 0 {
    return Ok(value = None)
  }
  // One entry per (host, port, decision), which is what the platform takes. Connections that got
  // through come first, most data first: only the first 1000 are sent.
  val rows = CloudAgents.PgStore.q(
    u,
    "SELECT host, port::text AS port, decision, sum(attempts)::bigint::text AS attempts, sum(bytes)::bigint::text AS bytes, " +
      "to_char(min(first_at) AT TIME ZONE 'UTC', " + utc + ") AS first_at, " +
      "to_char(max(last_at) AT TIME ZONE 'UTC', " + utc + ") AS last_at FROM egress_contacts " +
      "WHERE session_id = @p0 AND run_seq = @p1::integer GROUP BY host, port, decision " +
      "ORDER BY bool_or(decision = 'allow' AND NOT failed) DESC, sum(bytes) DESC, sum(attempts) DESC, host, port, decision " +
      "LIMIT 1001",
    key,
  )?
  CloudAgents.PgStore.commit(u)?
  val contacts: List[CloudAgents.EgressReport.Contact] = newList()
  var i = 0
  while i < rows.length {
    contacts.add(
      CloudAgents.EgressReport.Contact(
        host = CloudAgents.PgStore.col(rows[i], "host"),
        port = CloudAgents.PgStore.col(rows[i], "port"),
        decision = CloudAgents.PgStore.col(rows[i], "decision"),
        attempts = CloudAgents.PgStore.col(rows[i], "attempts"),
        bytes = CloudAgents.PgStore.col(rows[i], "bytes"),
        firstAt = CloudAgents.PgStore.col(rows[i], "first_at"),
        lastAt = CloudAgents.PgStore.col(rows[i], "last_at")
      )
    )
    i = i + 1
  }
  val h = heads[0]
  return Ok(
    value = Some(
      ReportData(
        run = CloudAgents.EgressReport.ReportRun(
          sessionId = due.sessionId,
          runSeq = due.runSeq,
          harness = CloudAgents.PgStore.col(h, "harness"),
          repoUrl = CloudAgents.PgStore.col(h, "repo_url"),
          policy = CloudAgents.PgStore.col(h, "policy"),
          otherPaths = CloudAgents.PgStore.col(h, "other_paths") == "1",
          startedAt = CloudAgents.PgStore.col(h, "started_at")
        ),
        contacts = contacts,
        readPastEnd = CloudAgents.PgStore.col(h, "past_end") == "1",
        lostData = CloudAgents.PgStore.col(h, "lost") == "1",
        outboxId = CloudAgents.PgStore.col(h, "outbox_id"),
        readAt = CloudAgents.PgStore.col(h, "read_at"),
        revision = CloudAgents.PgStore.col(h, "revision")
      )
    )
  )
}

pub func markReported(due: in DueReport, data: in ReportData, outboxId: in String): Result[Unit, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(due.owner)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [due.sessionId, toString(due.runSeq), data.readAt, outboxId, data.revision]
  val rows = CloudAgents.PgStore.q(
    u,
    "UPDATE egress_runs SET sent_at = @p2::timestamptz, outbox_id = @p3, sent_revision = @p4::bigint, claimed_until = NULL " +
      "WHERE session_id = @p0 AND run_seq = @p1::integer RETURNING 1 AS ok",
    params,
  )?
  val expired = CloudAgents.PgStore.q(
    u, "DELETE FROM egress_credentials WHERE expires_at < now() - interval '30 days' RETURNING 1 AS ok", emptyParams()
  )?
  // Reported runs are kept 30 days, in case late lines change them.
  val none: slice[String] = []
  val gone = CloudAgents.PgStore.q(
    u,
    "WITH r AS (DELETE FROM egress_runs WHERE sent_at < now() - interval '30 days' RETURNING session_id, run_seq) " +
      "DELETE FROM egress_contacts c USING r WHERE c.session_id = r.session_id AND c.run_seq = r.run_seq RETURNING 1 AS ok",
    none,
  )?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = ())
}

/// Whether the outbox row is neither delivered nor given up.
pub func outboxPending(sc: in CloudAgents.Pg.TenantScope, outboxId: in String): Result[Bool, CloudAgents.Db.DbError] {
  if outboxId.length == 0 {
    return Ok(value = false)
  }
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(
    u, "SELECT 1 AS ok FROM graph_ingest_outbox WHERE id = @p0 AND delivered_at IS NULL AND given_up_at IS NULL", [outboxId]
  )?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = rows.length > 0)
}

/// The tenant and owner recorded for a session's runs: for lines that arrive after the session
/// itself was deleted.
pub func runScopeOf(sessionId: in String): Result[Option[CloudAgents.Scope.TenantScope], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT tenant_id, user_id FROM public.egress_run_scope(@p0)", [sessionId])?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(
    value = Some(
      CloudAgents.Scope.TenantScope(
        tenantId = CloudAgents.PgStore.col(rows[0], "tenant_id"),
        userId = CloudAgents.PgStore.col(rows[0], "user_id")
      )
    )
  )
}

func emptyParams(): slice[String] {
  val none: slice[String] = []
  return none
}

/// Note a credential about to be given to a container, so it can be revoked. `ref` is its
/// proxy user name.
pub func recordCredential(
  sc: in CloudAgents.Pg.TenantScope, ref: in String, harness: in String, sessionId: in String, runSeq: in Int,
  lifetimeSeconds: in Int,
): Result[Unit, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [ref, sc.userId, harness, sessionId, toString(runSeq), toString(lifetimeSeconds)]
  val rows = CloudAgents.PgStore.q(
    u,
    "INSERT INTO egress_credentials (ref, user_id, harness, session_id, run_seq, expires_at) " +
      "VALUES (@p0, @p1, @p2, @p3, @p4::integer, now() + make_interval(secs => @p5::integer)) " +
      "ON CONFLICT (tenant_id, ref) DO NOTHING RETURNING 1 AS ok",
    params,
  )?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = ())
}

/// Revoke the credentials of a session's pushes and observer passes: their container is gone.
pub func revokeUnnumbered(sessionId: in String): Result[Unit, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT 1 AS ok FROM public.egress_revoke_unnumbered(@p0)", [sessionId])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = ())
}

/// Revoke what has ended, mark `applied` (the refs the collector has written to the proxy's
/// list) as confirmed, and return the list it should write.
pub func revocations(applied: in List[String]): Result[List[String], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  var joined = ""
  var i = 0
  while i < applied.count {
    joined = if i == 0 { applied[i] } else { joined + "," + applied[i] }
    i = i + 1
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT ref FROM public.egress_revocations(@p0)", [joined])?
  CloudAgents.PgStore.commit(u)?
  val refs: List[String] = newList()
  var r = 0
  while r < rows.length {
    refs.add(CloudAgents.PgStore.col(rows[r], "ref"))
    r = r + 1
  }
  return Ok(value = refs)
}
