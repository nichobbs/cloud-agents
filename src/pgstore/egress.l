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
  "first_at = LEAST(c.first_at, excluded.first_at), last_at = GREATEST(c.last_at, excluded.last_at) RETURNING 1 AS ok"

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
