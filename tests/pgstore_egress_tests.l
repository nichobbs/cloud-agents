//! Live-Postgres tests for the egress record and the collector endpoint (migration 0036).
//! Runs iff the Postgres DSNs are set (see tests/pg_live_tests.l); every test makes its own
//! tenants and sessions, so it is re-runnable.
@test_module
package CloudAgents.PgStoreEgressTests

import Std.Core
import Std.Collections
import Std.Environment
import Std.Testing
import Std.Time
import Std.Uuid
import Db as LyricDb
import CloudAgents.Db
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.Scope
import CloudAgents.PgStore
import CloudAgents.PgStore.Egress as Store
import CloudAgents.EgressLines
import CloudAgents.EgressReport
import CloudAgents.EgressCollectorHandlers
import CloudAgents.PgStore.Tenancy
import CloudAgents.SessionStore

func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    return true
  }
  assertTrue(
    Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1",
    "CLOUD_AGENTS_REQUIRE_LIVE_PG=1 but the Postgres DSNs are not set"
  )
  println("SKIP: egress store tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
  return false
}

test "authorisation: the exact bearer of a long enough token only" {
  val token = "0123456789abcdef0123456789abcdef"
  assertTrue(authorised("Bearer " + token, token), "right")
  assertTrue(not authorised("Bearer " + token + "x", token), "longer")
  assertTrue(not authorised(token, token), "no scheme")
  assertTrue(not authorised("Bearer short", "short"), "short configured token")
  assertTrue(not authorised("Bearer ", ""), "unset")
}

func uid(): String {
  return Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

// Migrate as the owner, then one user with one session; its scope and session id.
func seeded(tag: in String): (CloudAgents.Scope.TenantScope, String) {
  val conn = match CloudAgents.Pg.connectDsn(Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "")) {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  match CloudAgents.Pg.Migrate.migrate(conn) {
    case Ok(_) -> ()
    case Err(e) -> panic("migrate failed: " + CloudAgents.Pg.pgErrorMessage(e))
  }
  conn.close()
  val user = "t-egress-" + tag + "-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(user) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val sc = CloudAgents.Scope.TenantScope(tenantId = CloudAgents.Pg.personalTenantId(user), userId = user)
  val id = uid()
  val s = makeAgentSession(
    sessionId = id, repoUrl = "https://github.com/acme/" + id, branch = "main", containerId = "",
    harness = "claude", model = "m1", nativeSessionId = id
  )
  match CloudAgents.SessionStore.addSession(s, sc) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  return (sc, id)
}

// The values of one text column `v`, read under the tenant's scope.
func column(sc: in CloudAgents.Scope.TenantScope, statement: in String, sessionId: in String): String {
  val u = match CloudAgents.PgStore.open(sc) {
    case Ok(x) -> x
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = match CloudAgents.PgStore.q(u, statement, [sessionId]) {
    case Ok(r) -> r
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  var acc = ""
  var i = 0
  while i < rows.length {
    acc = acc + CloudAgents.PgStore.col(rows[i], "v") + ";"
    i = i + 1
  }
  return acc
}

val summary = "SELECT host || ' ' || decision || ' ' || attempts || ' ' || bytes AS v FROM egress_contacts " +
  "WHERE session_id = @p0 ORDER BY host, decision"

func line(sessionId: in String, host: in String, decision: in String): String {
  return "{\"run\":\"r1." + sessionId + ".1.1900000000\",\"decision\":\"" + decision + "\",\"host\":\"" + host +
    "\",\"port\":443,\"bytes\":7,\"ts\":\"2026-12-26T10:00:00Z\"}"
}

func post(batch: in String, lines: in String): Unit {
  val body = "{\"batch\":\"" + batch + "\",\"readThrough\":\"2026-12-26T10:00:05Z\",\"gap\":false,\"lines\":[" + lines + "]}"
  val b = match CloudAgents.EgressLines.decodeBatch(body) { case Ok(x) -> x; case Err(m) -> panic(m) }
  match apply(b) {
    case Ok(_) -> ()
    case Err(m) -> panic(m)
  }
}

test "a batch is stored once per tenant, aggregated, and isolated between tenants" {
  if live() {
    val (a, sa) = seeded("a")
    val (b, sb) = seeded("b")
    val name = uid()
    val lines = line(sa, "a.com", "allow") + "," + line(sa, "a.com", "allow") + "," + line(sb, "b.com", "deny") + "," +
      line(uid(), "nobody.com", "allow")
    post(name, lines)
    post(name, lines)
    assertEqual(column(a, summary, sa), "a.com allow 2 14;", "aggregated, and the retry added nothing")
    assertEqual(column(b, summary, sb), "b.com deny 1 7;", "the other tenant's own")
    assertEqual(column(a, summary, sb), "", "A cannot read B's")
    post(uid(), line(sa, "a.com", "allow"))
    assertEqual(column(a, summary, sa), "a.com allow 3 21;", "a new batch adds")
  }
}

test "refused destinations are bounded and allowed ones still recorded" {
  if live() {
    val (a, sa) = seeded("cap")
    var lines = line(sa, "h0.com", "deny")
    var i = 1
    while i < Store.maxRefusedPerRun + 5 {
      lines = lines + "," + line(sa, "h" + toString(i) + ".com", "deny")
      i = i + 1
    }
    post(uid(), lines)
    post(uid(), line(sa, "real.com", "allow"))
    val n = column(a, "SELECT count(*)::text AS v FROM egress_contacts WHERE session_id = @p0", sa)
    assertEqual(n, toString(Store.maxRefusedPerRun + 2) + ";", "the bound, the overflow row and the allowed one")
    assertEqual(
      column(a, "SELECT attempts::text AS v FROM egress_contacts WHERE session_id = @p0 AND host = 'egress-overflow.invalid'", sa),
      "5;",
      "the rest are counted"
    )
  }
}

test "a flood of failed made-up names cannot push a real destination out" {
  if live() {
    val (a, sa) = seeded("junk")
    var lines = ""
    var i = 0
    while i < Store.maxRefusedPerRun + 5 {
      val junk = line(sa, "nx" + toString(i) + ".example.com", "allow")
      val marked = junk.substring(0, junk.length - 1) + ",\"failed\":true}"
      lines = if i == 0 { marked } else { lines + "," + marked }
      i = i + 1
    }
    post(uid(), lines)
    post(uid(), line(sa, "real.example.com", "allow"))
    assertEqual(
      column(a, "SELECT attempts::text AS v FROM egress_contacts WHERE session_id = @p0 AND host = 'real.example.com'", sa),
      "1;",
      "recorded"
    )
  }
}

func dueFor(sessionId: in String): Option[Store.DueReport] {
  val due = match Store.claimDueReports(100) {
    case Ok(d) -> d
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  var i = 0
  while i < due.count {
    if due[i].sessionId == sessionId {
      return Some(due[i])
    }
    i = i + 1
  }
  return None
}

test "an ended run is claimed once the log is past it, merged per destination, and re-sent for late lines" {
  if live() {
    val (a, sa) = seeded("report")
    val run = CloudAgents.EgressReport.ReportRun(
      sessionId = sa, runSeq = 1, harness = "claude", repoUrl = "https://github.com/acme/app", policy = "restricted",
      otherPaths = false, startedAt = ""
    )
    match Store.recordRunStart(a, run) { case Ok(_) -> (); case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
    val ok = line(sa, "a.com", "allow")
    post(uid(), ok + "," + ok.substring(0, ok.length - 1) + ",\"failed\":true}")
    assertTrue(match dueFor(sa) { case Some(_) -> false; case None -> true }, "the log is not yet past the run")
    val past = "{\"batch\":\"" + uid() + "\",\"readThrough\":\"2099-01-01T00:00:00Z\",\"gap\":false,\"lines\":[" + ok + "]}"
    match CloudAgents.EgressLines.decodeBatch(past) {
      case Ok(b) -> match apply(b) { case Ok(_) -> (); case Err(m) -> panic(m) }
      case Err(m) -> panic(m)
    }
    val due = match dueFor(sa) { case Some(d) -> d; case None -> panic("not due") }
    assertTrue(match dueFor(sa) { case Some(_) -> false; case None -> true }, "leased")
    val data = match Store.loadReport(due) {
      case Ok(Some(d)) -> d
      case Ok(None) -> panic("no run")
      case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
    }
    assertEqual(toString(data.contacts.count), "1", "one entry per destination and decision")
    assertEqual(data.contacts[0].attempts, "3", "failed and not, together")
    assertTrue(data.readPastEnd, "read past the end")
    match Store.markReported(due, data, "") { case Ok(_) -> (); case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
    assertTrue(match dueFor(sa) { case Some(_) -> false; case None -> true }, "sent")
    post(uid(), ok)
    assertTrue(match dueFor(sa) { case Some(_) -> true; case None -> false }, "late lines")
    assertTrue(
      match Store.runScopeOf(sa) { case Ok(Some(s)) -> s.tenantId == a.tenantId; case _ -> false }, "owner kept on the run"
    )
  }
}

test "a credential is revoked when its run is over, confirmed by the collector, and only then a later run is clean" {
  if live() {
    val (a, sa) = seeded("revoke")
    val ref = "r1." + sa + ".1.1900000000"
    val push = "r1." + sa + ".-1.1900000000"
    match Store.recordCredential(a, ref, "claude", sa, 1, 3600) { case Ok(_) -> (); case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
    match Store.recordCredential(a, push, "push", sa, -1, 3600) { case Ok(_) -> (); case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
    // The seeded session is not running, so run 1 is over; the push is until its container goes.
    assertTrue(listOf(newList()).contains(ref), "revoked")
    assertTrue(not listOf(newList()).contains(push), "a push is not revoked by the sweep")
    match Store.revokeUnnumbered(sa) { case Ok(_) -> (); case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
    assertTrue(listOf(newList()).contains(push), "revoked with its container")
    val later = CloudAgents.EgressReport.ReportRun(
      sessionId = sa, runSeq = 2, harness = "claude", repoUrl = "https://github.com/acme/app", policy = "restricted",
      otherPaths = false, startedAt = ""
    )
    match Store.recordRunStart(a, later) { case Ok(_) -> (); case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
    assertTrue(staleFor(a, sa), "run 1's credential not yet confirmed")
    val applied: List[String] = newList()
    applied.add(ref)
    val again = listOf(applied)
    assertTrue(again.contains(ref), "still listed until it expires")
    // Confirmed only after run 2 started, so run 2 stays doubtful.
    assertTrue(staleFor(a, sa), "confirmed too late for a run already started")
  }
}

test "a credential confirmed revoked before a run starts does not count against it" {
  if live() {
    val (a, sa) = seeded("clean")
    val ref = "r1." + sa + ".1.1900000000"
    match Store.recordCredential(a, ref, "claude", sa, 1, 3600) { case Ok(_) -> (); case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
    val applied: List[String] = newList()
    val first = listOf(applied)
    applied.add(ref)
    val second = listOf(applied)
    Std.Time.sleepMillis(3000)
    val run = CloudAgents.EgressReport.ReportRun(
      sessionId = sa, runSeq = 2, harness = "claude", repoUrl = "https://github.com/acme/app", policy = "restricted",
      otherPaths = false, startedAt = ""
    )
    match Store.recordRunStart(a, run) { case Ok(_) -> (); case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
    assertTrue(not staleFor(a, sa), "clean")
  }
}

func listOf(applied: in List[String]): List[String] {
  return match Store.revocations(applied) {
    case Ok(l) -> l
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

// What run 2's report says about lost data, which includes a usable stale credential.
func staleFor(sc: in CloudAgents.Scope.TenantScope, sessionId: in String): Bool {
  val data = match Store.loadReport(Store.DueReport(owner = sc, sessionId = sessionId, runSeq = 2)) {
    case Ok(Some(d)) -> d
    case Ok(None) -> panic("no run")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  return data.lostData
}
