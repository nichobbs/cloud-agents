//! Live-Postgres tests for the spaces tables (migration 0012_spaces): the
//! migration applies and records its version, and every space table is
//! tenant-isolated by forced row-level security. Runs iff the Postgres DSNs are
//! set (see tests/pg_live_tests.l). Per-run unique ids keep it re-runnable.
@test_module
package CloudAgents.PgStoreSpacesTests

import Std.Core
import Db as LyricDb
import Std.Environment
import Std.Testing
import Std.Uuid
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.Pg.Schema
import CloudAgents.Scope.{TenantScope}
import CloudAgents.Spaces.Model
import CloudAgents.PgStore.Spaces
import CloudAgents.Db

func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    return true
  }
  assertTrue(
    Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1",
    "CLOUD_AGENTS_REQUIRE_LIVE_PG=1 but LYRIC_CONFIG_DB_CONNECTION_URL or CLOUD_AGENTS_MIGRATE_DATABASE_URL is not set"
  )
  println("SKIP: PgStore spaces tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
  return false
}

func migrate(): Unit {
  val conn = match CloudAgents.Pg.connectDsn(Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "")) {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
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

func fresh(): CloudAgents.Pg.TenantScope {
  return CloudAgents.Pg.personalScope("gh-spc-" + uid())
}

func serviceConn(): LyricDb.DbConnection {
  return match CloudAgents.Pg.connectService() {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
}

/// Run one statement in a unit scoped to `sc`, committing it.
func execScoped(sc: in CloudAgents.Pg.TenantScope, stmtText: in String, params: in slice[String]): Int {
  val conn = serviceConn()
  defer {
    conn.close()
  }
  val tx = match CloudAgents.Pg.beginTenantUnit(conn, sc) {
    case Ok(t) -> t
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  val n = match CloudAgents.Pg.execIn(tx, stmtText, params) {
    case Ok(n) -> n
    case Err(e) -> {
      CloudAgents.Pg.rollbackUnit(tx)
      panic("exec failed: " + CloudAgents.Pg.pgErrorMessage(e))
    }
  }
  match CloudAgents.Pg.commitUnit(tx) {
    case Ok(_) -> ()
    case Err(e) -> panic("commit failed: " + CloudAgents.Pg.pgErrorMessage(e))
  }
  return n
}

/// Does a statement the table's CHECK constraints should refuse fail?
func execFails(sc: in CloudAgents.Pg.TenantScope, stmtText: in String, params: in slice[String]): Bool {
  val conn = serviceConn()
  defer {
    conn.close()
  }
  val tx = match CloudAgents.Pg.beginTenantUnit(conn, sc) {
    case Ok(t) -> t
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  val failed = match CloudAgents.Pg.execIn(tx, stmtText, params) {
    case Ok(_) -> false
    case Err(_) -> true
  }
  CloudAgents.Pg.rollbackUnit(tx)
  return failed
}

func countScoped(sc: in CloudAgents.Pg.TenantScope, table: in String): String {
  val conn = serviceConn()
  defer {
    conn.close()
  }
  val tx = match CloudAgents.Pg.beginTenantUnit(conn, sc) {
    case Ok(t) -> t
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  val rows = match CloudAgents.Pg.queryIn(tx, "SELECT count(*)::text AS n FROM public." + table, []) {
    case Ok(r) -> r
    case Err(e) -> {
      CloudAgents.Pg.rollbackUnit(tx)
      panic("count failed: " + CloudAgents.Pg.pgErrorMessage(e))
    }
  }
  CloudAgents.Pg.rollbackUnit(tx)
  return LyricDb.dbGetString(rows[0], "n")
}

test "Test migration 0012 applies and records its version" {
  if not live() {
    return
  }
  migrate()
  assertEqual(CloudAgents.Pg.Schema.latestVersion(), "0012_spaces", "0012 is the latest migration")
  val conn = serviceConn()
  defer {
    conn.close()
  }
  val rows = match conn.query(LyricDb.sql("SELECT version FROM public.schema_migrations WHERE version = @p0"), ["0012_spaces"]) {
    case Ok(r) -> r
    case Err(e) -> panic("query failed: " + e.message)
  }
  assertEqual(toString(rows.length), "1", "0012_spaces is recorded once")
  // Applying again is a no-op: migrate() is idempotent.
  migrate()
}

test "Test space tables are isolated between tenants" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val b = fresh()
  val id = uid()
  execScoped(
    a,
    "INSERT INTO public.spaces (id, name, owner_user_id, status, created_at, updated_at) " +
      "VALUES (@p0, 'Checkout rewrite', @p1, 'planning', now(), now())",
    [id, a.userId]
  )
  execScoped(a, "INSERT INTO public.space_members (space_id, user_id, role) VALUES (@p0, @p1, 'owner')", [id, a.userId])
  execScoped(a, "INSERT INTO public.space_sessions (space_id, session_id) VALUES (@p0, @p1)", [id, "s-" + id])
  execScoped(
    a,
    "INSERT INTO public.space_plans (space_id, version, body, status, created_by, created_at) " +
      "VALUES (@p0, 1, 'plan', 'draft', @p1, now())",
    [id, a.userId]
  )
  execScoped(
    a,
    "INSERT INTO public.space_contracts (space_id, version, body, created_at) VALUES (@p0, 1, 'contract', now())",
    [id]
  )
  execScoped(
    a,
    "INSERT INTO public.space_proposals (id, space_id, kind, status, title, created_at) " +
      "VALUES (@p0, @p1, 'question', 'open', 'Which db?', now())",
    ["p-" + id, id]
  )
  for table in ["spaces", "space_members", "space_sessions", "space_plans", "space_contracts", "space_proposals"] {
    assertEqual(countScoped(a, table), "1", table + ": the owning tenant sees its row")
    assertEqual(countScoped(b, table), "0", table + ": another tenant sees none")
  }
  // WITH CHECK: a tenant cannot write a row stamped for another tenant.
  assertTrue(
    execFails(
      b,
      "INSERT INTO public.spaces (tenant_id, id, name, owner_user_id, status, created_at, updated_at) " +
        "VALUES (@p0, @p1, 'x', 'u', 'planning', now(), now())",
      [a.tenantId, uid()]
    ),
    "a tenant cannot insert into another tenant"
  )
}

test "Test space tables refuse values outside the model vocabularies" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  assertTrue(
    execFails(
      a,
      "INSERT INTO public.spaces (id, name, owner_user_id, status, created_at, updated_at) " +
        "VALUES (@p0, 'n', 'u', 'bogus', now(), now())",
      [uid()]
    ),
    "unknown space status"
  )
  assertTrue(
    execFails(
      a,
      "INSERT INTO public.space_members (space_id, user_id, role) VALUES (@p0, 'u', 'admin')",
      [uid()]
    ),
    "unknown member role"
  )
  assertTrue(
    execFails(
      a,
      "INSERT INTO public.space_proposals (id, space_id, kind, status, title, created_at) " +
        "VALUES (@p0, 's', 'rewrite', 'open', 't', now())",
      [uid()]
    ),
    "unknown proposal kind"
  )
  // A session is in at most one space: the key is (tenant, session).
  val sid = "s-" + uid()
  execScoped(a, "INSERT INTO public.space_sessions (space_id, session_id) VALUES ('sp1', @p0)", [sid])
  assertTrue(
    execFails(a, "INSERT INTO public.space_sessions (space_id, session_id) VALUES ('sp2', @p0)", [sid]),
    "a session cannot join two spaces"
  )
}

/// A second user in the same tenant as `sc`.
func otherUser(sc: in CloudAgents.Pg.TenantScope): CloudAgents.Pg.TenantScope {
  return CloudAgents.Scope.TenantScope(tenantId = sc.tenantId, userId = "gh-spc-" + uid())
}

func okSpace(r: in Result[CloudAgents.Spaces.Model.Space, CloudAgents.Db.DbError]): CloudAgents.Spaces.Model.Space {
  return match r {
    case Ok(v) -> v
    case Err(e) -> panic("store error: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func has(xs: in slice[String], x: in String): Bool {
  for v in xs {
    if v == x {
      return true
    }
  }
  return false
}

test "Test createSpace makes the caller owner and status planning" {
  if not live() {
    return
  }
  migrate()
  val sc = fresh()
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("Checkout", "owner/repo", sc))
  assertEqual(sp.status, "planning", "status")
  assertEqual(sp.ownerUserId, sc.userId, "owner")
  assertEqual(sp.sourceRef, "owner/repo", "source ref")
  val role = match CloudAgents.PgStore.Spaces.memberRole(sp.id, sc) {
    case Ok(r) -> r
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(match role { case Some(r) -> r; case None -> "none" }, "owner", "caller is owner member")
  val members = match CloudAgents.PgStore.Spaces.listMembers(sp.id, sc) {
    case Ok(m) -> m
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(toString(members.length), "1", "one member")
}

test "Test listSpaces returns only spaces the caller belongs to" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val b = otherUser(a)
  val mine = okSpace(CloudAgents.PgStore.Spaces.createSpace("Mine", "", a))
  val theirs = okSpace(CloudAgents.PgStore.Spaces.createSpace("Theirs", "", b))
  val shared = okSpace(CloudAgents.PgStore.Spaces.createSpace("Shared", "", b))
  match CloudAgents.PgStore.Spaces.addMember(shared.id, a.userId, "viewer", b) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val rows = match CloudAgents.PgStore.Spaces.listSpaces(a) {
    case Ok(r) -> r
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  var ids: slice[String] = []
  for s in rows {
    ids = ids.append(s.id)
  }
  assertEqual(toString(rows.length), "2", "own + shared")
  assertTrue(has(ids, mine.id), "has mine")
  assertTrue(has(ids, shared.id), "has shared")
  assertTrue(not has(ids, theirs.id), "no theirs")
}

test "Test removeMember refuses the last owner" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val b = otherUser(a)
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  val refused = match CloudAgents.PgStore.Spaces.removeMember(sp.id, a.userId, a) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(not refused, "last owner cannot be removed")
  match CloudAgents.PgStore.Spaces.addMember(sp.id, b.userId, "contributor", a) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val removed = match CloudAgents.PgStore.Spaces.removeMember(sp.id, b.userId, a) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(removed, "a contributor can be removed")
  val gone = match CloudAgents.PgStore.Spaces.memberRole(sp.id, b) {
    case Ok(r) -> r
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(isNone(gone), "removed member has no role")
}

test "Test attachSession refuses a session already attached to a space" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val s1 = okSpace(CloudAgents.PgStore.Spaces.createSpace("One", "", a))
  val s2 = okSpace(CloudAgents.PgStore.Spaces.createSpace("Two", "", a))
  val sid = "sess-" + uid()
  val first = match CloudAgents.PgStore.Spaces.attachSession(s1.id, sid, "backend", a) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(first, "first attach succeeds")
  val second = match CloudAgents.PgStore.Spaces.attachSession(s2.id, sid, "", a) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(not second, "second attach refused")
  val of = match CloudAgents.PgStore.Spaces.spaceOfSession(sid, a) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(match of { case Some(v) -> v; case None -> "none" }, s1.id, "still in first space")
  val list = match CloudAgents.PgStore.Spaces.listSpaceSessions(s1.id, a) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(toString(list.length), "1", "one session")
  assertEqual(list[0].area, "backend", "area kept")
}

test "Test getSpace returns None for a non-member in the same tenant" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val b = otherUser(a)
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  val seen = match CloudAgents.PgStore.Spaces.getSpace(sp.id, b) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(isNone(seen), "non-member sees nothing")
  match CloudAgents.PgStore.Spaces.setSpaceStatus(sp.id, "active", a) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val mine = match CloudAgents.PgStore.Spaces.getSpace(sp.id, a) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(match mine { case Some(v) -> v.status; case None -> "none" }, "active", "status updated")
}

/// Concurrency: the harness has no threads, so this pins the lock path.
/// removeMember serialises on lockSpaceSql(); a second unit asking for the same
/// lock while the first holds it must be blocked (lock_timeout makes it fail).
test "Test removeMember's space lock blocks a concurrent holder" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  val c1 = serviceConn()
  val c2 = serviceConn()
  defer {
    c1.close()
    c2.close()
  }
  val t1 = match CloudAgents.Pg.beginTenantUnit(c1, a) {
    case Ok(t) -> t
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  val t2 = match CloudAgents.Pg.beginTenantUnit(c2, a) {
    case Ok(t) -> t
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  match CloudAgents.Pg.queryIn(t1, CloudAgents.PgStore.Spaces.lockSpaceSql(), [sp.id]) {
    case Ok(r) -> assertEqual(toString(r.length), "1", "first unit locks the space")
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  match CloudAgents.Pg.execIn(t2, "SET LOCAL lock_timeout = '300ms'", []) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  val blocked = match CloudAgents.Pg.queryIn(t2, CloudAgents.PgStore.Spaces.lockSpaceSql(), [sp.id]) {
    case Ok(_) -> false
    case Err(_) -> true
  }
  CloudAgents.Pg.rollbackUnit(t2)
  CloudAgents.Pg.rollbackUnit(t1)
  assertTrue(blocked, "a second holder of the space lock waits")
}
