//! The security audit trail's store, read endpoint and detections over live
//! Postgres (docs/security-events.md): append-only by privilege, tenant
//! isolation of reads (including crafted parameters), the failure cap, paging,
//! the read authorisation matrix and the three detections on seeded data.
//! Every test creates its own users, organisations and unique marker strings and
//! filters to them, so the suite passes on a database that already holds other
//! suites' rows.
@test_module
package CloudAgents.SecurityEventsStoreTests

import Std.Core
import Db as LyricDb
import Std.Environment
import Std.Testing
import Std.Uuid
import Web
import CloudAgents
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.Db
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.Pg.SelfCheck
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.SecurityEvents
import CloudAgents.PgStore.Tenancy
import CloudAgents.SecurityEvents
import extern System.Environment as Env

func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    migrate()
    return true
  }
  assertTrue(
    Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1",
    "CLOUD_AGENTS_REQUIRE_LIVE_PG=1 but LYRIC_CONFIG_DB_CONNECTION_URL or CLOUD_AGENTS_MIGRATE_DATABASE_URL is not set"
  )
  println("SKIP: security event tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
  return false
}

func ownerConn(): LyricDb.DbConnection {
  return match CloudAgents.Pg.connectDsn(Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "")) {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
}

func migrate(): Unit {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  match CloudAgents.Pg.Migrate.migrate(conn) {
    case Ok(_) -> ()
    case Err(e) -> panic("migrate failed: " + CloudAgents.Pg.pgErrorMessage(e))
  }
}

func uid(): String {
  return Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

func newUser(tag: in String): String {
  val u = "t-se-" + tag + "-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return u
}

func newOrg(ownerId: in String): String {
  return match CloudAgents.PgStore.Orgs.createNativeOrg(ownerId, "se-" + uid().substring(0, 8)) {
    case Ok(o) -> o.id
    case Err(f) -> panic("createNativeOrg failed: " + CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
}

func addMember(ownerId: in String, orgId: in String, userId: in String, role: in String): Unit {
  // Seed a membership directly: invitations need GitHub logins, which this suite
  // does not need to exercise.
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = [orgId, userId, role]
  match conn.execute(LyricDb.sql("INSERT INTO memberships (tenant_id, user_id, role, source) VALUES (@p0, @p1, @p2, 'native')"), params) {
    case Ok(_) -> ()
    case Err(e) -> panic("membership insert failed: " + e.message)
  }
}

/// Act as `userId` in `tenantId` with `mechanism` (what the middleware stamps).
func actAs(userId: in String, tenantId: in String, mechanism: in String): Unit {
  CloudAgents.Auth.setCurrentUserId(userId)
  if tenantId.length > 0 {
    CloudAgents.Auth.setCurrentTenantId(tenantId)
  }
  CloudAgents.Auth.setCurrentMechanism(mechanism)
}

func ev(
  tenant: in String, actor: in String, action: in Action, target: in String, outcome: in Outcome, source: in String
): SecurityEvent {
  return newEvent(tenant, actor, action, target, outcome, if isFailure(outcome) { RsInvalid } else { RsNone }, MechGitHubOAuth, source, "test-agent")
}

func isFailure(o: in Outcome): Bool {
  return outcomeName(o) == "failure"
}

func store(e: in SecurityEvent, cap: in Int): Bool {
  return storeCaps(e, cap, 1000000)
}

func storeCaps(e: in SecurityEvent, failureCap: in Int, successCap: in Int): Bool {
  return match CloudAgents.PgStore.SecurityEvents.insertEvent(e, failureCap, successCap) {
    case Ok(b) -> b
    case Err(err) -> panic("insertEvent failed: " + CloudAgents.Db.dbErrorMessage(err))
  }
}

/// Seed a row with an explicit age, as the owner role (the service role cannot
/// choose a timestamp).
func seed(
  tenant: in String, actor: in String, action: in String, outcome: in String, mechanism: in String, source: in String, minutesAgo: in Int
): Unit {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = [tenant, actor, action, source, outcome, mechanism, toString(minutesAgo)]
  match conn.execute(LyricDb.sql("INSERT INTO security_events (occurred_at, tenant_id, actor, action, outcome, mechanism, source_xff_unverified) " + "VALUES (now() - (@p6::int * interval '1 minute'), NULLIF(@p0, ''), @p1, @p2, @p4, @p5, @p3)"), params) {
    case Ok(_) -> ()
    case Err(e) -> panic("seed failed: " + e.message)
  }
}

func query(
  action: in String, outcome: in String, actor: in String, before: in String, limit: in String, tenant: in String
): EventsQuery {
  return EventsQuery(action = action, outcome = outcome, actor = actor, before = before, limit = limit, tenant = tenant)
}

func anyQuery(): EventsQuery {
  return query("", "", "", "", "", "")
}

func listBody(q: in EventsQuery): String {
  return match CloudAgents.SecurityEvents.listEventsHandler(q) {
    case Ok(b) -> b
    case Err(e) -> panic("list refused: " + toString(e.status))
  }
}

func listStatus(q: in EventsQuery): Int {
  return match CloudAgents.SecurityEvents.listEventsHandler(q) {
    case Ok(_) -> 200
    case Err(e) -> e.status
  }
}

func detectionsBody(tenant: in String): String {
  val q = DetectionsQuery(
    tenant = tenant, lookbackHours = "", windowHours = "", minPriorSources = "", burstThreshold = "", burstMinutes = "", horizonHours = ""
  )
  return match CloudAgents.SecurityEvents.detectionsHandler(q) {
    case Ok(b) -> b
    case Err(e) -> panic("detections refused: " + toString(e.status))
  }
}

func countAll(): Int {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = []
  return match conn.query(LyricDb.sql("SELECT count(*)::text AS n FROM security_events"), params) {
    case Ok(rows) -> if rows.length > 0 then parseCount(LyricDb.dbGetString(rows[0], "n")) else 0
    case Err(e) -> panic("count failed: " + e.message)
  }
}

func parseCount(s: in String): Int {
  var n = 0
  var i = 0
  while i < s.length.toInt() {
    n = n * 10 + (s.codeUnitAt(i) - 48)
    i = i + 1
  }
  return n
}

/// The value of the string field `"name":"..."` in a flat JSON object text, "" if absent.
func jsonString(body: in String, name: in String): String {
  val key = "\"" + name + "\":\""
  val i = body.indexOf(key)
  if i < 0 {
    return ""
  }
  val rest = body.substring(i + key.length.toInt(), body.length.toInt() - i - key.length.toInt())
  val j = rest.indexOf("\"")
  return rest.substring(0, j)
}

/// The `page-N` markers in a listing body, in the order they appear.
func pageTargets(body: in String): String {
  val key = "\"target\":\"page-"
  var acc = ""
  var rest = body
  var guard = 0
  while guard < 50 {
    val i = rest.indexOf(key)
    if i < 0 {
      return acc
    }
    val after = i + key.length.toInt()
    acc = acc + "[" + rest.substring(after, 1) + "]"
    rest = rest.substring(after, rest.length.toInt() - after)
    guard = guard + 1
  }
  return acc
}

// ─── Append-only by privilege ────────────────────────────────────────────────
test "the service role can append and read events but UPDATE, DELETE and TRUNCATE are denied" {
  if not live() {
    return
  }
  val marker = "append-only-" + uid()
  assertTrue(store(ev("", marker, ActAuthSuccess, "t", OutSuccess, "1.1.1.1"), 600), "INSERT works for the service role")
  val conn = match CloudAgents.Pg.connectService() {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  defer {
    conn.close()
  }
  val none: slice[String] = []
  val rows = match conn.query(LyricDb.sql("SELECT count(*)::text AS n FROM security_events"), none) {
    case Ok(r) -> r
    case Err(e) -> panic("SELECT must work: " + e.message)
  }
  assertTrue(parseCount(LyricDb.dbGetString(rows[0], "n")) > 0, "SELECT works for the service role")
  val mine: slice[String] = [marker]
  match conn.execute(LyricDb.sql("UPDATE security_events SET target = 'tampered' WHERE actor = @p0"), mine) {
    case Ok(_) -> assertTrue(false, "UPDATE must be denied")
    case Err(e) -> assertTrue(e.message.contains("permission denied"), "UPDATE is permission denied, got: " + e.message)
  }
  match conn.execute(LyricDb.sql("DELETE FROM security_events WHERE actor = @p0"), mine) {
    case Ok(_) -> assertTrue(false, "DELETE must be denied")
    case Err(e) -> assertTrue(e.message.contains("permission denied"), "DELETE is permission denied, got: " + e.message)
  }
  match conn.execute(LyricDb.sql("DELETE FROM security_events"), none) {
    case Ok(_) -> assertTrue(false, "a bulk DELETE must be denied")
    case Err(e) -> assertTrue(e.message.contains("permission denied"), "bulk DELETE is permission denied, got: " + e.message)
  }
  match conn.execute(LyricDb.unsafeRawSql("TRUNCATE security_events"), none) {
    case Ok(_) -> assertTrue(false, "TRUNCATE must be denied")
    case Err(e) -> assertTrue(e.message.contains("permission denied"), "TRUNCATE is permission denied, got: " + e.message)
  }
  // The row survived all of it.
  val after = match CloudAgents.PgStore.SecurityEvents.listEvents(
    VisOperator(tenantFilter = ""),
    EventFilter(action = "", outcome = "", actor = marker, before = "", limit = 10)
  ) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(after.length.toInt(), 1, "the event is still there and unchanged")
  assertEqual(after[0].target, "t", "unchanged")
}

test "the startup self-check passes for the provisioned service role, which holds no way to change the trail" {
  if not live() {
    return
  }
  val conn = match CloudAgents.Pg.connectService() {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  defer {
    conn.close()
  }
  match CloudAgents.Pg.SelfCheck.check(conn) {
    case Ok(_) -> assertTrue(true, "the provisioned service role passes the self-check")
    case Err(m) -> assertTrue(false, "self-check failed: " + m)
  }
}

// ─── Storing and shaping ─────────────────────────────────────────────────────
test "a stored event round-trips with its sanitised fields" {
  if not live() {
    return
  }
  val marker = "rt-" + uid()
  val e = newEvent("", marker, ActCredentialCreate, "credential:NAME\r\n=\"x", OutSuccess, RsNone, MechGitHubOAuth, "9.9.9.9\r\n, 8.8.8.8", "ua\r\n=\"y\"")
  assertTrue(store(e, 600), "stored")
  val rows = match CloudAgents.PgStore.SecurityEvents.listEvents(
    VisOperator(tenantFilter = ""),
    EventFilter(action = "", outcome = "", actor = marker, before = "", limit = 10)
  ) {
    case Ok(v) -> v
    case Err(err) -> panic(CloudAgents.Db.dbErrorMessage(err))
  }
  assertEqualInt(rows.length.toInt(), 1, "one row")
  assertEqual(rows[0].action, "credential_create", "action name")
  assertEqual(rows[0].outcome, "success", "outcome")
  assertEqual(rows[0].mechanism, "github_oauth", "mechanism")
  assertEqual(rows[0].tenantId, "", "no tenant is empty text")
  assertEqual(rows[0].target, "credential:NAME____x", "target sanitised")
  assertEqual(rows[0].source, "9.9.9.9__, 8.8.8.8", "source as given, sanitised")
  assertEqual(rows[0].userAgent, "ua____y_", "user agent sanitised")
  assertTrue(rows[0].occurredAt.endsWith("Z") and rows[0].occurredAt.length.toInt() == 24, "UTC ISO timestamp: " + rows[0].occurredAt)
}

// ─── The failure cap ─────────────────────────────────────────────────────────
test "failure events are capped per minute, successes are not, and the cap is database-side" {
  if not live() {
    return
  }
  val before = match CloudAgents.PgStore.SecurityEvents.recentFailureCount() {
    case Ok(n) -> n
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val cap = before + 3
  val tag = "cap-" + uid()
  var stored = 0
  var i = 0
  while i < 8 {
    if store(ev("", tag, ActAuthFailure, "p" + toString(i), OutFailure, "3.3.3.3"), cap) {
      stored = stored + 1
    }
    i = i + 1
  }
  assertEqualInt(stored, 3, "exactly the room under the cap was used")
  // A success event is never refused, even with the failure cap exhausted.
  assertTrue(store(ev("", tag, ActAuthSuccess, "ok", OutSuccess, "3.3.3.3"), cap), "a success is not capped")
  val rows = match CloudAgents.PgStore.SecurityEvents.listEvents(
    VisOperator(tenantFilter = ""),
    EventFilter(action = "", outcome = "", actor = tag, before = "", limit = 50)
  ) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(rows.length.toInt(), 4, "3 failures and 1 success are stored")
  // The handler-level writer reports the capped outcome and still returns.
  val outcome = CloudAgents.SecurityEvents.recordEventCapped(ev("", tag, ActAuthFailure, "extra", OutFailure, "3.3.3.3"), cap, 1000000)
  assertEqual(outcome, "rate_capped", "the writer reports a capped event")
  val under = CloudAgents.SecurityEvents.recordEventCapped(ev("", tag, ActAuthSuccess, "extra", OutSuccess, "3.3.3.3"), cap, 1000000)
  assertEqual(under, "stored", "a success under any cap is stored")
}

/// An address-shaped, run-unique IPv6 text (the cap keys on an address-shaped
/// trusted-hop entry; the first 12 hex digits of a UUID make it unique per run, so
/// rows left by an earlier run inside the same minute never count).
func addr(prefix: in String): String {
  val u = uid()
  return prefix + ":" + u.substring(0, 4) + ":" + u.substring(4, 4) + ":" + u.substring(9, 4) + ":" + u.substring(14, 4)
}

func insertedWith(e: in SecurityEvent, globalCap: in Int, sourceCap: in Int, hops: in Int): Bool {
  return match CloudAgents.PgStore.SecurityEvents.insertEventWithSourceCapHops(e, globalCap, 1000000, sourceCap, hops) {
    case Ok(b) -> b
    case Err(err) -> panic(CloudAgents.Db.dbErrorMessage(err))
  }
}

func recentFailuresNow(): Int {
  return match CloudAgents.PgStore.SecurityEvents.recentFailureCount() {
    case Ok(n) -> n
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

test "the insert's per-source cap keys on the trusted-hop entry, not the raw header (offline shape)" {
  val sqlText = CloudAgents.PgStore.SecurityEvents.insertSql()
  var n = 0
  while n <= 12 {
    assertTrue(sqlText.contains("@p" + toString(n)), "placeholder @p" + toString(n) + " is used")
    n = n + 1
  }
  assertFalse(sqlText.contains("source_xff_unverified = @p7"), "no equality on the raw, client-controlled header text")
  assertTrue(sqlText.contains("string_to_array(source_xff_unverified"), "stored rows are reduced to their trusted-hop entry")
  assertTrue(sqlText.contains("src.k IS NULL"), "an unidentifiable source is charged to the global budget only")
  assertTrue(sqlText.contains("outcome = 'failure' AND occurred_at > now() - interval '1 minute'"), "the count is the failure partial index's range scan")
}

test "one flooding source cannot use up the failure budget other sources need" {
  if not live() {
    return
  }
  val before = recentFailuresNow()
  val tag = "src-" + uid()
  val flooder = addr("fd10")
  val honest = addr("fd11")
  // Global room for 5 more rows; per-source cap of 2.
  val globalCap = before + 5
  var stored = 0
  var i = 0
  while i < 6 {
    if insertedWith(ev("", tag, ActAuthFailure, "f" + toString(i), OutFailure, flooder), globalCap, 2, 1) {
      stored = stored + 1
    }
    i = i + 1
  }
  assertEqualInt(stored, 2, "the flooding source stops at its own cap, not the global one")
  assertTrue(insertedWith(ev("", tag, ActAuthFailure, "honest", OutFailure, honest), globalCap, 2, 1), "another source's failure is still recorded")
  // An event with no source is charged to the global budget only.
  var noSource = 0
  var j = 0
  while j < 3 {
    if insertedWith(ev("", tag, ActAuthFailure, "n" + toString(j), OutFailure, ""), globalCap, 2, 1) {
      noSource = noSource + 1
    }
    j = j + 1
  }
  assertEqualInt(noSource, 2, "sourceless events are limited only by the 5-row global room (3 used so far)")
}

test "a forged X-Forwarded-For cannot spend another source's failure budget or mint a fresh one (#1415)" {
  if not live() {
    return
  }
  val tag = "forge-" + uid()
  val victim = addr("fd20")
  val attacker = addr("fd21")
  val globalCap = recentFailuresNow() + 100
  // The victim reaches the proxy directly: the stored header is its own address.
  assertTrue(insertedWith(ev("", tag, ActAuthFailure, "v1", OutFailure, victim), globalCap, 2, 1), "the victim's first failure is recorded")
  // The attacker sends the victim's address as the client-controlled part of the chain; the proxy appends the
  // attacker's real address, which is the entry the cap counts. Far more attempts than the per-source cap of 2:
  var attackerStored = 0
  var i = 0
  while i < 6 {
    if insertedWith(ev("", tag, ActAuthFailure, "a" + toString(i), OutFailure, victim + ", " + attacker), globalCap, 2, 1) {
      attackerStored = attackerStored + 1
    }
    i = i + 1
  }
  assertEqualInt(attackerStored, 2, "the attacker is capped on its own trusted-hop address, whatever it forges in front")
  assertTrue(insertedWith(ev("", tag, ActAuthFailure, "v2", OutFailure, victim), globalCap, 2, 1), "the victim still has budget left: nothing was spent on its behalf")
  assertFalse(insertedWith(ev("", tag, ActAuthFailure, "v3", OutFailure, victim), globalCap, 2, 1), "the victim's own cap still holds")
  // Varying the forged prefix does not mint a new budget.
  assertFalse(insertedWith(ev("", tag, ActAuthFailure, "a-new-prefix", OutFailure, addr("fd22") + ", " + attacker), globalCap, 2, 1), "a fresh prefix shares the attacker's trusted-hop budget")
  // Padding the front past the stored length keeps the proxy-appended tail (CloudAgents.Audit.sourceFromForwarded).
  val pad = "1111:1111:1111:1111:1111:1111:1111:1111, 1111:1111:1111:1111:1111:1111:1111:1111, 1111:1111:1111:1111:1111:1111:1111:1111, "
  assertFalse(insertedWith(ev("", tag, ActAuthFailure, "a-padded", OutFailure, pad + attacker), globalCap, 2, 1), "padding cannot push the trusted entry out of the stored text")
}

test "the per-source cap needs a trusted hop: with hops 0 no source is identified (global budget only)" {
  if not live() {
    return
  }
  val tag = "hops0-" + uid()
  val src = addr("fd30")
  val globalCap = recentFailuresNow() + 100
  var stored = 0
  var i = 0
  while i < 5 {
    if insertedWith(ev("", tag, ActAuthFailure, "h" + toString(i), OutFailure, src), globalCap, 2, 0) {
      stored = stored + 1
    }
    i = i + 1
  }
  assertEqualInt(stored, 5, "with CLOUD_AGENTS_TRUSTED_PROXY_HOPS=0 the header is not trusted, so there is no per-source key")
  // With two trusted hops the second entry from the right is the key.
  val chain = src + ", " + addr("fd31") + ", 203.0.113.99"
  var two = 0
  var j = 0
  while j < 4 {
    if insertedWith(ev("", tag, ActAuthFailure, "t" + toString(j), OutFailure, chain), globalCap, 2, 2) {
      two = two + 1
    }
    j = j + 1
  }
  assertEqualInt(two, 2, "hops 2 keys on the second entry from the right")
}

// ─── Reads: authorisation matrix and isolation ──────────────────────────────
test "an org owner reads only their own org's events, however the request is shaped" {
  if not live() {
    return
  }
  val ownerA = newUser("ownerA")
  val ownerB = newUser("ownerB")
  val orgA = newOrg(ownerA)
  val orgB = newOrg(ownerB)
  val markA = "markerA" + uid().substring(0, 8)
  val markB = "markerB" + uid().substring(0, 8)
  assertTrue(store(ev(orgA, ownerA, ActOrgMemberRemove, markA, OutSuccess, "4.4.4.4"), 600), "A row")
  assertTrue(store(ev(orgB, ownerB, ActOrgMemberRemove, markB, OutSuccess, "4.4.4.4"), 600), "B row")
  assertTrue(store(ev("", ownerB, ActAuthFailure, "global-" + markB, OutFailure, "4.4.4.4"), 600), "tenantless row")

  actAs(ownerA, orgA, "github_oauth")
  val mine = listBody(anyQuery())
  assertTrue(mine.contains(markA), "owner A sees A's row")
  assertFalse(mine.contains(markB), "owner A does not see B's row")
  assertFalse(mine.contains("global-" + markB), "owner A does not see tenantless rows")

  assertEqualInt(listStatus(query("", "", "", "", "", orgB)), 403, "naming another org in the tenant parameter is refused")
  assertEqualInt(listStatus(query("", "", "", "", "", "")), 200, "no tenant parameter is fine")
  assertEqualInt(listStatus(query("", "", "", "", "", orgA)), 200, "naming one's own org is fine")
  // Crafted values are bound parameters, never SQL.
  val tricky = listBody(query("", "", ownerB, "", "", ""))
  assertFalse(tricky.contains(markB), "filtering by B's owner as actor still shows no B rows")
  val inject = listBody(query("", "", "x' OR '1'='1", "", "", ""))
  assertFalse(inject.contains(markB), "an injection-shaped actor matches nothing")
  assertFalse(inject.contains(markA), "and nothing else either")
  assertEqualInt(listStatus(query("bogus_action", "", "", "", "", "")), 400, "unknown action is a 400")
  assertEqualInt(listStatus(query("", "maybe", "", "", "", "")), 400, "unknown outcome is a 400")
  assertEqualInt(listStatus(query("", "", "", "1 OR 1=1", "", "")), 400, "a non-numeric cursor is a 400")
  assertEqualInt(listStatus(query("", "", "", "", "abc", "")), 200, "a non-numeric limit falls back to the default")

  // The mirror image for B.
  actAs(ownerB, orgB, "github_oauth")
  val theirs = listBody(anyQuery())
  assertTrue(theirs.contains(markB), "owner B sees B's row")
  assertFalse(theirs.contains(markA), "owner B does not see A's row")
}

test "the read authorisation matrix: operator, owner, admin, member, non-member, open mode" {
  if not live() {
    return
  }
  val owner = newUser("owner")
  val admin = newUser("admin")
  val member = newUser("member")
  val outsider = newUser("outsider")
  val org = newOrg(owner)
  addMember(owner, org, admin, "admin")
  addMember(owner, org, member, "member")
  val mark = "matrix" + uid().substring(0, 8)
  assertTrue(store(ev(org, owner, ActOrgCreate, mark, OutSuccess, "5.5.5.5"), 600), "org row")
  val otherOrg = newOrg(newUser("other"))
  val otherMark = "matrixother" + uid().substring(0, 8)
  assertTrue(store(ev(otherOrg, "someone", ActOrgCreate, otherMark, OutSuccess, "5.5.5.5"), 600), "other org row")
  val tenantless = "matrixglobal" + uid().substring(0, 8)
  assertTrue(store(ev("", "operator", ActOperatorTokenUse, tenantless, OutSuccess, "5.5.5.5"), 600), "tenantless row")

  // The operator token sees everything, and may narrow to one tenant.
  actAs("default", "", "operator_token")
  val all = listBody(query("", "", "", "", "200", ""))
  assertTrue(all.contains(mark) and all.contains(otherMark) and all.contains(tenantless), "operator sees every tenant and tenantless rows")
  val narrowed = listBody(query("", "", "", "", "200", org))
  assertTrue(narrowed.contains(mark), "operator narrowed to the org sees its row")
  assertFalse(narrowed.contains(otherMark) or narrowed.contains(tenantless), "and only its rows")

  // Owner and admin read the org's events.
  actAs(owner, org, "github_oauth")
  assertTrue(listBody(anyQuery()).contains(mark), "owner reads")
  actAs(admin, org, "github_oauth")
  assertTrue(listBody(anyQuery()).contains(mark), "admin reads")

  // A plain member is refused (403); someone with no membership gets 404.
  actAs(member, org, "github_oauth")
  assertEqualInt(listStatus(anyQuery()), 403, "member is refused")
  actAs(outsider, org, "github_oauth")
  assertEqualInt(listStatus(anyQuery()), 404, "a non-member is told the organisation does not exist")

  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant("default") {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning default failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  // The operator identity in open mode (not the operator token) is an ordinary
  // caller in its personal tenant: it must not read other tenants' rows.
  actAs("default", "", "open_mode")
  val open = listBody(anyQuery())
  assertFalse(open.contains(mark) or open.contains(otherMark) or open.contains(tenantless), "open mode is not the operator")
  assertEqualInt(listStatus(query("", "", "", "", "", org)), 403, "open mode cannot name another tenant")

  // An import-token request never reaches here (the middleware refuses it), but
  // if it did it would be an ordinary user, not the operator.
  actAs(owner, org, "import_token")
  assertTrue(listBody(anyQuery()).contains(mark), "an import-token stamp carries no operator power (owner scope only)")
  assertFalse(listBody(anyQuery()).contains(otherMark), "and sees no other org")
}

// ─── Paging ──────────────────────────────────────────────────────────────────
test "cursor pagination walks every row once, newest first, within the hard limit" {
  if not live() {
    return
  }
  val owner = newUser("pager")
  val org = newOrg(owner)
  var i = 0
  while i < 5 {
    assertTrue(store(ev(org, owner, ActCredentialUpdate, "page-" + toString(i), OutSuccess, "6.6.6.6"), 600), "seed " + toString(i))
    i = i + 1
  }
  actAs(owner, org, "github_oauth")
  var seen = ""
  var cursor = ""
  var pages = 0
  var done = false
  while not done and pages < 10 {
    val body = listBody(query("credential_update", "", "", cursor, "2", ""))
    pages = pages + 1
    seen = seen + pageTargets(body)
    val next = jsonString(body, "next")
    if next.length == 0 {
      done = true
    } else {
      cursor = next
    }
  }
  assertEqualInt(pages, 3, "5 rows at 2 per page is 3 pages (2 + 2 + 1)")
  assertEqual(seen, "[4][3][2][1][0]", "newest first, each exactly once, in order across pages")
  // The page size is capped hard.
  var many = 0
  while many < 3 {
    store(ev(org, owner, ActCredentialUpdate, "bulk", OutSuccess, "6.6.6.6"), 600)
    many = many + 1
  }
  assertEqualInt(CloudAgents.Audit.clampLimit(1000000), 200, "the hard limit")
  assertEqualInt(listStatus(query("", "", "", "", "1000000", "")), 200, "an absurd limit is accepted and clamped")
}

// ─── Detections ──────────────────────────────────────────────────────────────
test "first-seen source: a known identity on a new address is reported, a known address is not" {
  if not live() {
    return
  }
  val tag = uid().substring(0, 8)
  val orgOwner = newUser("det1")
  val org = newOrg(orgOwner)
  val otherOrg = newOrg(newUser("det1o"))
  val actor = "alice-" + tag
  val known = "src-known-" + tag
  val fresh = "src-new-" + tag
  seed(org, actor, "auth_success", "success", "github_oauth", known, 60 * 24 * 10)
  seed(org, actor, "auth_success", "success", "github_oauth", known, 30)
  seed(org, actor, "auth_success", "success", "github_oauth", fresh, 20)
  // A brand-new identity has no history: not reported at the default minPrior of 1.
  val newcomer = "newcomer-" + tag
  seed(org, newcomer, "auth_success", "success", "github_oauth", "src-newcomer-" + tag, 10)
  // The same actor name in another org, with its own history, must not leak in.
  val leak = "src-leak-" + tag
  seed(otherOrg, actor, "auth_success", "success", "github_oauth", "src-oldother-" + tag, 60 * 24 * 10)
  seed(otherOrg, actor, "auth_success", "success", "github_oauth", leak, 5)

  actAs(orgOwner, org, "github_oauth")
  val mine = detectionsBody("")
  assertTrue(mine.contains("\"sourceXffUnverified\":\"" + fresh + "\""), "the new address is reported: " + mine)
  assertFalse(mine.contains(known), "the known address is not")
  assertFalse(mine.contains("src-newcomer-" + tag), "an identity with no history is not reported by default")
  assertFalse(mine.contains(leak), "another org's rows never enter an org's detections")
  assertTrue(mine.contains("\"priorSources\":\"1\""), "the report says how many sources the identity had before")

  actAs("default", "", "operator_token")
  val op = detectionsBody("")
  assertTrue(op.contains(fresh) and op.contains(leak), "the operator sees both orgs")
  val opNarrow = detectionsBody(org)
  assertTrue(opNarrow.contains(fresh) and not opNarrow.contains(leak), "and can narrow by tenant")
}

test "failed-auth burst: more than N failures from one source or against one identity within M minutes" {
  if not live() {
    return
  }
  val tag = uid().substring(0, 8)
  val hot = "src-hot-" + tag
  val cool = "src-cool-" + tag
  val slow = "src-slow-" + tag
  var i = 0
  while i < 12 {
    seed("", "anonymous", "auth_failure", "failure", "github_oauth", hot, 1 + i / 6)
    i = i + 1
  }
  var k = 0
  while k < 8 {
    seed("", "anonymous", "auth_failure", "failure", "github_oauth", cool, 1 + k / 4)
    k = k + 1
  }
  // 12 failures, but spread over hours: never more than a few in any 5 minutes.
  var s = 0
  while s < 12 {
    seed("", "anonymous", "auth_failure", "failure", "github_oauth", slow, 30 + s * 60)
    s = s + 1
  }
  val victim = "victim-" + tag
  var v = 0
  while v < 11 {
    seed("", victim, "auth_failure", "failure", "github_oauth", "src-v" + toString(v) + "-" + tag, 2)
    v = v + 1
  }
  actAs("default", "", "operator_token")
  val body = detectionsBody("")
  assertTrue(body.contains("\"dimension\":\"source\",\"key\":\"" + hot + "\",\"maxInWindow\":\"12\""), "12 from one source in a few minutes is a burst: " + body)
  assertFalse(body.contains(cool), "8 is below the default threshold of 10")
  assertFalse(body.contains(slow), "failures spread over hours are not a burst")
  assertTrue(body.contains("\"dimension\":\"actor\",\"key\":\"" + victim + "\""), "failures against one identity from many sources are a burst")
  // The thresholds are parameters.
  val q = DetectionsQuery(tenant = "", lookbackHours = "", windowHours = "", minPriorSources = "", burstThreshold = "5", burstMinutes = "5", horizonHours = "")
  val lowered = match CloudAgents.SecurityEvents.detectionsHandler(q) {
    case Ok(b) -> b
    case Err(e) -> panic("refused " + toString(e.status))
  }
  assertTrue(lowered.contains(cool), "with N = 5 the 8-failure source is a burst too")
  assertFalse(lowered.contains(slow), "the spread-out source still is not")

  // Failed authentication has no tenant: an org owner's detections never show it.
  val owner = newUser("det2")
  val org = newOrg(owner)
  actAs(owner, org, "github_oauth")
  assertFalse(detectionsBody("").contains(hot), "tenantless failures are operator-only")
}

test "operator-token use from a source never seen using it before" {
  if not live() {
    return
  }
  val tag = uid().substring(0, 8)
  val home = "src-home-" + tag
  val away = "src-away-" + tag
  seed("", "operator", "operator_token_use", "success", "operator_token", home, 60 * 24 * 20)
  seed("", "operator", "operator_token_use", "success", "operator_token", home, 15)
  seed("", "operator", "operator_token_use", "success", "operator_token", away, 10)
  actAs("default", "", "operator_token")
  val body = detectionsBody("")
  val i = body.indexOf("\"operatorNewSources\":[")
  assertTrue(i >= 0, "the key is present")
  val section = body.substring(i, body.length.toInt() - i)
  assertTrue(section.contains(away), "a new address using the operator token is reported: " + section)
  assertFalse(section.contains(home), "the usual address is not")
  // An org owner sees none of it.
  val owner = newUser("det3")
  val org = newOrg(owner)
  actAs(owner, org, "github_oauth")
  assertFalse(detectionsBody("").contains(away), "operator-token use is operator-only")
}

test "detection parameters are clamped and a member is refused" {
  if not live() {
    return
  }
  val owner = newUser("det4")
  val member = newUser("det4m")
  val org = newOrg(owner)
  addMember(owner, org, member, "member")
  actAs(member, org, "github_oauth")
  val q = DetectionsQuery(tenant = "", lookbackHours = "", windowHours = "", minPriorSources = "", burstThreshold = "", burstMinutes = "", horizonHours = "")
  match CloudAgents.SecurityEvents.detectionsHandler(q) {
    case Ok(_) -> assertTrue(false, "a member must not read detections")
    case Err(e) -> assertEqualInt(e.status, 403, "member refused")
  }
  actAs(owner, org, "github_oauth")
  val wild = DetectionsQuery(
    tenant = "", lookbackHours = "-5", windowHours = "99999999", minPriorSources = "x", burstThreshold = "0", burstMinutes = "-1", horizonHours = ""
  )
  match CloudAgents.SecurityEvents.detectionsHandler(wild) {
    case Ok(b) -> {
      assertTrue(b.contains("\"lookbackHours\":1"), "lookback floored: " + b)
      assertTrue(b.contains("\"windowHours\":720"), "window capped")
      assertTrue(b.contains("\"minPriorSources\":1"), "unparseable falls back to the default")
      assertTrue(b.contains("\"burstThreshold\":1"), "threshold floored")
      assertTrue(b.contains("\"burstMinutes\":1"), "minutes floored")
    }
    case Err(e) -> assertTrue(false, "owner refused: " + toString(e.status))
  }
}

// ─── Review fixes: success budget, de-duplication, self-check, global bucket ──
func successCount(): Int {
  return match CloudAgents.PgStore.SecurityEvents.recentSuccessCount() {
    case Ok(n) -> n
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func rowsForActor(actor: in String, action: in String): Int {
  val rows = match CloudAgents.PgStore.SecurityEvents.listEvents(
    VisOperator(tenantFilter = ""),
    EventFilter(action = action, outcome = "", actor = actor, before = "", limit = 200)
  ) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  return rows.length.toInt()
}

test "success events have their own per-minute budget, separate from failures" {
  if not live() {
    return
  }
  val cap = successCount() + 2
  val tag = "scap-" + uid()
  var stored = 0
  var i = 0
  while i < 5 {
    if storeCaps(ev("", tag, ActCredentialCreate, "c" + toString(i), OutSuccess, "7.7.7.7"), 1000000, cap) {
      stored = stored + 1
    }
    i = i + 1
  }
  assertEqualInt(stored, 2, "exactly the room under the success cap was used")
  assertTrue(storeCaps(ev("", tag, ActAuthFailure, "f", OutFailure, "7.7.7.7"), 1000000, cap), "an exhausted success budget does not block failures")
  assertEqual(CloudAgents.SecurityEvents.recordEventCapped(ev("", tag, ActAuthSuccess, "x", OutSuccess, "7.7.7.7"), 1000000, cap), "rate_capped", "the writer reports it")
}

test "one identity with many spoofed sources writes one success row, and a capped write does not suppress later rows" {
  if not live() {
    return
  }
  val actor = "dd-" + uid()
  val tenant = "personal:" + actor
  CloudAgents.Auth.setRequestMeta("1.1.1.1", "ua")
  assertEqual(CloudAgents.SecurityEvents.recordAuthSuccess(MechGitHubOAuth, actor, tenant, ""), "stored", "first request recorded")
  var i = 0
  while i < 6 {
    CloudAgents.Auth.setRequestMeta("2.2.2." + toString(i), "ua")
    assertEqual(CloudAgents.SecurityEvents.recordAuthSuccess(MechGitHubOAuth, actor, tenant, ""), "", "a spoofed source is a repeat")
    i = i + 1
  }
  assertEqualInt(rowsForActor(actor, "auth_success"), 1, "exactly one row however many sources")
  // The row keeps the first-seen source.
  val rows = match CloudAgents.PgStore.SecurityEvents.listEvents(
    VisOperator(tenantFilter = ""), EventFilter(action = "", outcome = "", actor = actor, before = "", limit = 5)
  ) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(rows[0].source, "1.1.1.1", "first source recorded")
  // The same identity in another tenant is a different key.
  assertEqual(CloudAgents.SecurityEvents.recordAuthSuccess(MechGitHubOAuth, actor, tenant + "-other", ""), "stored", "tenant is part of the key")
  // A write the success cap refuses must not reserve the key.
  val actor2 = "dd2-" + uid()
  CloudAgents.Auth.setRequestMeta("3.3.3.3", "ua")
  assertEqual(CloudAgents.SecurityEvents.recordAuthSuccessWith(MechGitHubOAuth, actor2, "t", "", 1000000, successCount()), "rate_capped", "refused by the budget")
  assertEqual(CloudAgents.SecurityEvents.recordAuthSuccessWith(MechGitHubOAuth, actor2, "t", "", 1000000, 1000000), "stored", "the next request is still recorded")
  assertEqual(CloudAgents.SecurityEvents.recordAuthSuccessWith(MechGitHubOAuth, actor2, "t", "", 1000000, 1000000), "", "and then de-duplicated")
}

test "the de-duplication table refuses new keys when full instead of resetting live ones" {
  if not live() {
    return
  }
  val keys = CloudAgents.SecurityEvents.newRecentKeys()
  val t0 = 1000000.toLong()
  assertEqualInt(keys.reserve("a", t0, 1000.toLong(), 2), 1, "a reserved")
  assertEqualInt(keys.reserve("b", t0, 1000.toLong(), 2), 1, "b reserved")
  assertEqualInt(keys.reserve("c", t0, 1000.toLong(), 2), 2, "c refused: full")
  assertEqualInt(keys.reserve("a", t0 + 10.toLong(), 1000.toLong(), 2), 0, "a is still live after the refusal: nothing was cleared")
  assertEqualInt(keys.reserve("b", t0 + 10.toLong(), 1000.toLong(), 2), 0, "so is b")
  keys.forget("a")
  assertEqualInt(keys.reserve("c", t0 + 20.toLong(), 1000.toLong(), 2), 1, "a given-back reservation frees room")
  assertEqualInt(keys.reserve("b", t0 + 1500.toLong(), 1000.toLong(), 2), 1, "after the ttl a key can be reserved again")
}

test "the self-check fails when the service role holds a column-level UPDATE on the trail" {
  if not live() {
    return
  }
  val owner = ownerConn()
  val none: slice[String] = []
  match owner.execute(LyricDb.unsafeRawSql("GRANT UPDATE (target) ON public.security_events TO cloudagents_app"), none) {
    case Ok(_) -> ()
    case Err(e) -> panic("grant failed: " + e.message)
  }
  val svc = match CloudAgents.Pg.connectService() {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  val withGrant = CloudAgents.Pg.SelfCheck.check(svc)
  match owner.execute(LyricDb.unsafeRawSql("REVOKE UPDATE (target) ON public.security_events FROM cloudagents_app"), none) {
    case Ok(_) -> ()
    case Err(e) -> panic("revoke failed: " + e.message)
  }
  val without = CloudAgents.Pg.SelfCheck.check(svc)
  svc.close()
  owner.close()
  match withGrant {
    case Ok(_) -> assertTrue(false, "a column-level UPDATE grant must fail the self-check")
    case Err(m) -> assertTrue(m.contains("security_events"), "names the table: " + m)
  }
  match without {
    case Ok(_) -> assertTrue(true, "passes again once revoked")
    case Err(m) -> assertTrue(false, "should pass after the revoke: " + m)
  }
}

test "failed-auth burst: a global bucket catches rotating or absent sources and the shared anonymous actor" {
  if not live() {
    return
  }
  val tag = uid().substring(0, 8)
  val owner = newUser("burstg")
  val org = newOrg(owner)
  var i = 0
  while i < 12 {
    seed(org, "anonymous", "auth_failure", "failure", "github_oauth", "rot-" + toString(i) + "-" + tag, 1)
    i = i + 1
  }
  var j = 0
  while j < 12 {
    seed(org, "anonymous", "auth_failure", "failure", "github_oauth", "", 1)
    j = j + 1
  }
  actAs(owner, org, "github_oauth")
  val body = detectionsBody("")
  assertTrue(body.contains("\"dimension\":\"global\""), "the global bucket reports the flood: " + body)
  assertFalse(body.contains("\"dimension\":\"source\",\"key\":\"rot-"), "no single rotating source is a burst by itself")
}

test "an operator narrowed to a tenant still sees the operator-token detection, an org owner never does" {
  if not live() {
    return
  }
  val tag = uid().substring(0, 8)
  val owner = newUser("opnarrow")
  val org = newOrg(owner)
  val home = "src-nhome-" + tag
  val away = "src-naway-" + tag
  seed("", "operator", "operator_token_use", "success", "operator_token", home, 60 * 24 * 20)
  seed("", "operator", "operator_token_use", "success", "operator_token", away, 10)
  actAs("default", "", "operator_token")
  val narrowed = detectionsBody(org)
  assertTrue(narrowed.contains(away), "the tenant filter does not hide tenant-less operator rows: " + narrowed)
  actAs(owner, org, "github_oauth")
  assertFalse(detectionsBody("").contains(away), "an org owner never sees it")
}

// ─── Retention (migration 0017) ──────────────────────────────────────────────
func daysAgoMinutes(days: in Int): Int {
  return days * 24 * 60
}

func markerRows(marker: in String): Int {
  val rows = match CloudAgents.PgStore.SecurityEvents.listEvents(
    VisOperator(tenantFilter = ""),
    EventFilter(action = "", outcome = "", actor = marker, before = "", limit = 100)
  ) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  return rows.length.toInt()
}

func prune(days: in Int, limit: in Int): Int {
  return match CloudAgents.PgStore.SecurityEvents.pruneOlderThan(days, limit) {
    case Ok(n) -> n
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

test "retention deletes only rows past the window and never rows younger than 30 days" {
  if not live() {
    return
  }
  val marker = "ret-" + uid()
  seed("", marker, "auth_failure", "failure", "github_oauth", "", daysAgoMinutes(500))
  seed("", marker, "auth_failure", "failure", "github_oauth", "", daysAgoMinutes(40))
  seed("", marker, "auth_failure", "failure", "github_oauth", "", daysAgoMinutes(10))
  assertEqualInt(markerRows(marker), 3, "three rows seeded")
  // A 1-day window is below the floor: it behaves as 30 days, so the 10-day-old row survives.
  assertTrue(prune(1, 100) >= 2, "the 500-day and 40-day rows go")
  assertEqualInt(markerRows(marker), 1, "only the 10-day-old row is left")
  val ignored = prune(0, 100)
  assertEqualInt(markerRows(marker), 1, "a zero window is also floored at 30 days: " + toString(ignored))
}

test "retention honours a longer window and a batch limit, oldest first" {
  if not live() {
    return
  }
  val marker = "ret2-" + uid()
  seed("", marker, "auth_failure", "failure", "github_oauth", "", daysAgoMinutes(900))
  seed("", marker, "auth_failure", "failure", "github_oauth", "", daysAgoMinutes(100))
  assertEqualInt(prune(200, 0), 0, "a zero limit deletes nothing")
  assertEqualInt(markerRows(marker), 2, "both rows still present")
  assertEqualInt(prune(200, 1), 1, "limit 1 deletes one row")
  assertEqualInt(markerRows(marker), 1, "the oldest (900 days) went first")
  assertEqualInt(prune(200, 100), 0, "the 100-day row is inside a 200-day window")
  assertEqualInt(markerRows(marker), 1, "the 100-day row is kept")
}

test "the prune function is hardened and the service role still cannot delete directly" {
  if not live() {
    return
  }
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val noParams: slice[String] = []
  // Catalog query: the `@>` array operator is not a placeholder, which Db.sql rejects, so raw text (fixed, no parameters).
  val rows = match conn.query(LyricDb.unsafeRawSql("SELECT (p.prosecdef AND pg_get_userbyid(p.proowner) = 'cloudagents_owner' " + "AND p.proconfig @> ARRAY['search_path=pg_catalog, pg_temp'] " + "AND NOT EXISTS (SELECT 1 FROM aclexplode(p.proacl) a WHERE a.grantee = 0) " + "AND has_function_privilege('cloudagents_app', p.oid, 'EXECUTE') " + "AND NOT has_table_privilege('cloudagents_app', 'public.security_events', 'DELETE'))::text AS v " + "FROM pg_proc p WHERE p.proname = 'prune_security_events'"), noParams) {
    case Ok(r) -> r
    case Err(e) -> panic("hardening query failed: " + e.message)
  }
  assertEqualInt(rows.length.toInt(), 1, "one function")
  assertEqual(LyricDb.dbGetString(rows[0], "v"), "true", "definer, owner-owned, fixed search_path, no PUBLIC execute, service role cannot DELETE")
}

func pruneEnv(value: in String): Unit {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_SECURITY_EVENTS_RETENTION_DAYS", value)
}

func pruneClearEnv(): Unit {
  pruneEnv("")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MAINTENANCE_TOKEN", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MAINTENANCE_ALLOW_OPERATOR_TOKEN", "")
}

func pruneBody(): String {
  return match CloudAgents.SecurityEvents.pruneHandler() {
    case Ok(b) -> b
    case Err(_) -> panic("the operator may run the retention job")
  }
}

test "the retention endpoint is operator-only; with a window set it prunes, with none set it deletes nothing" {
  if not live() {
    return
  }
  val marker = "ret3-" + uid()
  seed("", marker, "auth_failure", "failure", "github_oauth", "", daysAgoMinutes(500))
  seed("", marker, "auth_failure", "failure", "github_oauth", "", daysAgoMinutes(100))
  actAs(newUser("plain"), "", "github_oauth")
  pruneEnv("400")
  match CloudAgents.SecurityEvents.pruneHandler() {
    case Ok(_) -> panic("a non-operator must not run the retention job")
    case Err(_) -> ()
  }
  assertEqualInt(markerRows(marker), 2, "nothing was deleted for a non-operator")
  CloudAgents.Auth.setCurrentUserId(CloudAgents.Auth.operatorUserId())
  // Opt-in: with no window configured (unset, blank, 0, invalid, below the floor) nothing is deleted.
  pruneEnv("")
  assertTrue(pruneBody().contains("\"retention_days\":0,\"pruned\":0"), "unset: pruning is off")
  pruneEnv("   ")
  assertTrue(pruneBody().contains("\"retention_days\":0,\"pruned\":0"), "blank: pruning is off")
  pruneEnv("0")
  assertTrue(pruneBody().contains("\"pruned\":0"), "0: pruning is off")
  pruneEnv("abc")
  assertTrue(pruneBody().contains("\"pruned\":0"), "invalid: nothing deleted")
  pruneEnv("29")
  assertTrue(pruneBody().contains("\"pruned\":0"), "below the floor: nothing deleted")
  assertEqualInt(markerRows(marker), 2, "no row was deleted while pruning was off")
  pruneEnv("400")
  val body = pruneBody()
  pruneClearEnv()
  assertTrue(body.contains("\"retention_days\":400"), "the configured window: " + body)
  assertEqualInt(markerRows(marker), 1, "the 500-day row went, the 100-day row stayed")
}

test "POST /api/maintenance/prune-security-events: admission by credential, then the handler's answer" {
  if not live() {
    return
  }
  val path = "/api/maintenance/prune-security-events"
  val maintToken = "MAINT-TOKEN-FIXTURE-0123456789-" + uid()
  val opToken = "OP-FIXTURE-" + uid()
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", opToken)
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MAINTENANCE_TOKEN", maintToken)
  val src = "203.0.113.230-" + uid().substring(0, 8)
  // Anonymous and wrong credentials are refused before the handler runs.
  assertEqualInt(refusedStatus(CloudAgents.admitRequest("POST", path, "", "", src, "poller/1")), 401, "anonymous refused")
  assertEqualInt(refusedStatus(CloudAgents.admitRequest("POST", path, "Bearer WRONG-FIXTURE", "", src, "poller/1")), 401, "wrong bearer refused")
  // With the scoped token set, the operator token is not accepted on maintenance routes.
  assertEqualInt(refusedStatus(CloudAgents.admitRequest("POST", path, "Bearer " + opToken, "", src, "poller/1")), 401, "operator token refused while a maintenance token is set")
  // The maintenance token (the poller's only credential) is admitted and acts as the operator identity.
  val marker = "ret4-" + uid()
  seed("", marker, "auth_failure", "failure", "github_oauth", "", daysAgoMinutes(500))
  assertEqualInt(refusedStatus(CloudAgents.admitRequest("POST", path, "Bearer " + maintToken, "", src, "poller/1")), 0, "the maintenance token is admitted")
  assertEqual(CloudAgents.Auth.currentUserId(), CloudAgents.Auth.operatorUserId(), "and acts as the operator identity")
  pruneEnv("")
  assertEqual(pruneBody(), "{\"retention_days\":0,\"pruned\":0}", "pruning off: the documented answer")
  assertEqualInt(markerRows(marker), 1, "pruning off deleted nothing")
  pruneEnv("400")
  val on = pruneBody()
  pruneClearEnv()
  assertTrue(on.startsWith("{\"retention_days\":400,\"pruned\":"), "pruning on: the documented shape: " + on)
  assertEqualInt(markerRows(marker), 0, "the 500-day row was pruned")
  // An ordinary identity reaching the handler is refused (a non-operator cannot prune).
  actAs(newUser("plain2"), "", "github_oauth")
  match CloudAgents.SecurityEvents.pruneHandler() {
    case Ok(_) -> panic("a non-operator must not prune")
    case Err(e) -> assertEqualInt(e.status, 401, "a non-operator identity is refused")
  }
}

func refusedStatus(r: in Option[Web.ApiError]): Int {
  return match r {
    case None -> 0
    case Some(e) -> e.status
  }
}
