//! Live-Postgres tests for the spaces tables (migration 0014_spaces): the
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
import CloudAgents.PgStore.Sessions
import CloudAgents.PgStore.Messages
import CloudAgents.SessionStore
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

test "Test migration 0014 applies and records its version" {
  if not live() {
    return
  }
  migrate()
  assertEqual(CloudAgents.Pg.Schema.latestVersion(), "0020_tenant_github_app_isolation", "0020 is the latest migration")
  val conn = serviceConn()
  defer {
    conn.close()
  }
  val rows = match conn.query(LyricDb.sql("SELECT version FROM public.schema_migrations WHERE version = @p0"), ["0014_spaces"]) {
    case Ok(r) -> r
    case Err(e) -> panic("query failed: " + e.message)
  }
  assertEqual(toString(rows.length), "1", "0014_spaces is recorded once")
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

// ── Plans, contract and proposals (Task 4) ───────────────────────────────────
func unwrap[T](r: in Result[T, CloudAgents.Db.DbError]): T {
  return match r {
    case Ok(v) -> v
    case Err(e) -> panic("store error: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func draft(sp: in CloudAgents.Spaces.Model.Space, body: in String, sc: in CloudAgents.Pg.TenantScope): CloudAgents.Spaces.Model.PlanVersion {
  return unwrap(CloudAgents.PgStore.Spaces.savePlanDraft(sp.id, body, sc.userId, sc))
}

func proposal(spaceId: in String, kind: in String, body: in String, sc: in CloudAgents.Pg.TenantScope): CloudAgents.Spaces.Model.Proposal {
  return CloudAgents.Spaces.Model.Proposal(
    id = "", spaceId = spaceId, kind = kind, status = "", title = "T " + kind, detail = "d",
    optionsJson = "[]", recommendation = "", proposedBody = body, raisedBySession = "sess-1",
    raisedByUser = sc.userId, decision = "", decidedBy = "", reason = "", createdAt = "", decidedAt = "", contentHash = ""
  )
}

func spaceStatus(spaceId: in String, sc: in CloudAgents.Pg.TenantScope): String {
  return match unwrap(CloudAgents.PgStore.Spaces.getSpace(spaceId, sc)) {
    case Some(s) -> s.status
    case None -> "none"
  }
}

test "Test savePlanDraft numbers versions and approvePlan activates the space and supersedes the previous approved plan" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  val p1 = draft(sp, "plan one", a)
  assertEqual(p1.version, "1", "first version")
  assertEqual(p1.status, "draft", "draft status")
  val p2 = draft(sp, "plan two", a)
  assertEqual(p2.version, "2", "second version")
  assertTrue(isNone(unwrap(CloudAgents.PgStore.Spaces.latestApprovedPlan(sp.id, a))), "nothing approved yet")
  assertTrue(unwrap(CloudAgents.PgStore.Spaces.approvePlan(sp.id, "1", a.userId, a)), "approve v1")
  assertEqual(spaceStatus(sp.id, a), "active", "space moved planning->active")
  assertTrue(unwrap(CloudAgents.PgStore.Spaces.approvePlan(sp.id, "2", a.userId, a)), "approve v2")
  val plans = unwrap(CloudAgents.PgStore.Spaces.listPlans(sp.id, a))
  assertEqual(toString(plans.length), "2", "two versions")
  assertEqual(plans[0].version, "1", "ordered by version")
  assertEqual(plans[0].status, "superseded", "v1 superseded")
  assertEqual(plans[1].status, "approved", "v2 approved")
  assertEqual(plans[1].approvedBy, a.userId, "approver recorded")
  assertTrue(plans[1].approvedAt.length.toInt() > 0, "approvedAt set")
  assertEqual(match unwrap(CloudAgents.PgStore.Spaces.latestApprovedPlan(sp.id, a)) { case Some(v) -> v.version; case None -> "none" }, "2", "latest approved")
}

test "Test approvePlan on a non-draft returns false" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  draft(sp, "plan", a)
  assertTrue(unwrap(CloudAgents.PgStore.Spaces.approvePlan(sp.id, "1", a.userId, a)), "first approval")
  assertTrue(not unwrap(CloudAgents.PgStore.Spaces.approvePlan(sp.id, "1", a.userId, a)), "already approved")
  assertTrue(not unwrap(CloudAgents.PgStore.Spaces.approvePlan(sp.id, "9", a.userId, a)), "no such version")
  assertTrue(not unwrap(CloudAgents.PgStore.Spaces.approvePlan(sp.id, "x", a.userId, a)), "malformed version")
  val plans = unwrap(CloudAgents.PgStore.Spaces.listPlans(sp.id, a))
  assertEqual(toString(plans.length), "1", "no extra plan")
  assertEqual(plans[0].status, "approved", "still approved")
}

test "Test decideProposal approved contract_change creates exactly one new contract version" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  assertTrue(isNone(unwrap(CloudAgents.PgStore.Spaces.currentContract(sp.id, a))), "no contract yet")
  val p = unwrap(CloudAgents.PgStore.Spaces.raiseProposal(proposal(sp.id, "contract_change", "contract v1", a), a))
  assertEqual(p.status, "open", "raised open")
  assertTrue(p.id.length.toInt() > 0, "id assigned")
  assertTrue(p.createdAt.length.toInt() > 0, "createdAt assigned")
  val d = unwrap(CloudAgents.PgStore.Spaces.decideProposal(sp.id, p.id, "approved", "ok", a.userId, a))
  val decided = match d { case Some(v) -> v; case None -> panic("expected a decision") }
  assertEqual(decided.status, "decided", "decided")
  assertEqual(decided.decision, "approved", "decision")
  assertEqual(decided.decidedBy, a.userId, "decider")
  assertEqual(decided.reason, "ok", "reason")
  assertTrue(decided.decidedAt.length.toInt() > 0, "decidedAt")
  val cs = unwrap(CloudAgents.PgStore.Spaces.listContracts(sp.id, a))
  assertEqual(toString(cs.length), "1", "one contract version")
  assertEqual(cs[0].version, "1", "version 1")
  assertEqual(cs[0].body, "contract v1", "body from proposal")
  assertEqual(cs[0].proposalId, p.id, "links the proposal")
  assertEqual(match unwrap(CloudAgents.PgStore.Spaces.currentContract(sp.id, a)) { case Some(c) -> c.version; case None -> "none" }, "1", "current")
  // A second contract change numbers on from the first.
  val p2 = unwrap(CloudAgents.PgStore.Spaces.raiseProposal(proposal(sp.id, "contract_change", "contract v2", a), a))
  unwrap(CloudAgents.PgStore.Spaces.decideProposal(sp.id, p2.id, "approved", "", a.userId, a))
  assertEqual(match unwrap(CloudAgents.PgStore.Spaces.currentContract(sp.id, a)) { case Some(c) -> c.version + ":" + c.body; case None -> "none" }, "2:contract v2", "current is v2")
}

test "Test decideProposal twice returns None the second time and adds no second contract version" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  val p = unwrap(CloudAgents.PgStore.Spaces.raiseProposal(proposal(sp.id, "contract_change", "c", a), a))
  assertTrue(not isNone(unwrap(CloudAgents.PgStore.Spaces.decideProposal(sp.id, p.id, "approved", "", a.userId, a))), "first decides")
  assertTrue(isNone(unwrap(CloudAgents.PgStore.Spaces.decideProposal(sp.id, p.id, "approved", "", a.userId, a))), "second is None")
  assertTrue(isNone(unwrap(CloudAgents.PgStore.Spaces.decideProposal(sp.id, p.id, "rejected", "", a.userId, a))), "a flip is None too")
  assertEqual(toString(unwrap(CloudAgents.PgStore.Spaces.listContracts(sp.id, a)).length), "1", "exactly one contract version")
  assertTrue(not unwrap(CloudAgents.PgStore.Spaces.withdrawProposal(sp.id, p.id, a)), "cannot withdraw a decided proposal")
}

test "Test decideProposal rejected changes no contract or plan" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  val c = unwrap(CloudAgents.PgStore.Spaces.raiseProposal(proposal(sp.id, "contract_change", "c", a), a))
  val pl = unwrap(CloudAgents.PgStore.Spaces.raiseProposal(proposal(sp.id, "plan_change", "p", a), a))
  val q = unwrap(CloudAgents.PgStore.Spaces.raiseProposal(proposal(sp.id, "question", "", a), a))
  val dc = unwrap(CloudAgents.PgStore.Spaces.decideProposal(sp.id, c.id, "rejected", "no", a.userId, a))
  assertEqual(match dc { case Some(v) -> v.decision; case None -> "none" }, "rejected", "rejected")
  unwrap(CloudAgents.PgStore.Spaces.decideProposal(sp.id, pl.id, "rejected", "no", a.userId, a))
  val dq = unwrap(CloudAgents.PgStore.Spaces.decideProposal(sp.id, q.id, "approved", "answered", a.userId, a))
  assertTrue(not isNone(dq), "a question can be decided")
  assertEqual(toString(unwrap(CloudAgents.PgStore.Spaces.listContracts(sp.id, a)).length), "0", "no contract")
  assertEqual(toString(unwrap(CloudAgents.PgStore.Spaces.listPlans(sp.id, a)).length), "0", "no plan")
  assertEqual(toString(unwrap(CloudAgents.PgStore.Spaces.listProposals(sp.id, "open", a)).length), "0", "none open")
  assertEqual(toString(unwrap(CloudAgents.PgStore.Spaces.listProposals(sp.id, "decided", a)).length), "3", "three decided")
  assertEqual(toString(unwrap(CloudAgents.PgStore.Spaces.listProposals(sp.id, "", a)).length), "3", "all")
}

test "Test plan_change approved creates an approved plan version" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  draft(sp, "plan one", a)
  assertTrue(unwrap(CloudAgents.PgStore.Spaces.approvePlan(sp.id, "1", a.userId, a)), "approve v1")
  val p = unwrap(CloudAgents.PgStore.Spaces.raiseProposal(proposal(sp.id, "plan_change", "plan two", a), a))
  assertTrue(not isNone(unwrap(CloudAgents.PgStore.Spaces.decideProposal(sp.id, p.id, "approved", "", a.userId, a))), "decided")
  assertTrue(isNone(unwrap(CloudAgents.PgStore.Spaces.decideProposal(sp.id, p.id, "approved", "", a.userId, a))), "twice is None")
  val plans = unwrap(CloudAgents.PgStore.Spaces.listPlans(sp.id, a))
  assertEqual(toString(plans.length), "2", "exactly one new plan version")
  assertEqual(plans[0].status, "superseded", "v1 superseded")
  assertEqual(plans[1].version + ":" + plans[1].status + ":" + plans[1].body, "2:approved:plan two", "v2 approved from proposal")
  assertEqual(plans[1].approvedBy, a.userId, "approver")
  assertEqual(spaceStatus(sp.id, a), "active", "space already active stays active")
}

test "Test plan_change approved activates a planning space and rejected leaves it planning" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  assertEqual(spaceStatus(sp.id, a), "planning", "starts planning")
  val rej = unwrap(CloudAgents.PgStore.Spaces.raiseProposal(proposal(sp.id, "plan_change", "plan x", a), a))
  assertTrue(not isNone(unwrap(CloudAgents.PgStore.Spaces.decideProposal(sp.id, rej.id, "rejected", "no", a.userId, a))), "rejected")
  assertEqual(spaceStatus(sp.id, a), "planning", "a rejected plan_change leaves the space planning")
  assertEqual(toString(unwrap(CloudAgents.PgStore.Spaces.listPlans(sp.id, a)).length), "0", "no plan from a rejection")
  val ok = unwrap(CloudAgents.PgStore.Spaces.raiseProposal(proposal(sp.id, "plan_change", "plan one", a), a))
  assertTrue(not isNone(unwrap(CloudAgents.PgStore.Spaces.decideProposal(sp.id, ok.id, "approved", "yes", a.userId, a))), "approved")
  assertEqual(spaceStatus(sp.id, a), "active", "an approved plan_change activates the planning space")
  val c = unwrap(CloudAgents.PgStore.Spaces.raiseProposal(proposal(sp.id, "contract_change", "c", a), a))
  assertTrue(not isNone(unwrap(CloudAgents.PgStore.Spaces.decideProposal(sp.id, c.id, "approved", "yes", a.userId, a))), "contract approved")
  assertEqual(spaceStatus(sp.id, a), "active", "still active")
}

test "Test listPlans, listContracts and listProposals return the newest 500, oldest first" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  execScoped(
    a,
    "INSERT INTO public.space_plans (space_id, version, body, status, created_by, created_at) " +
      "SELECT @p0, g, 'plan ' || g, 'superseded', @p1, now() FROM generate_series(1, 502) g",
    [sp.id, a.userId]
  )
  execScoped(
    a,
    "INSERT INTO public.space_contracts (space_id, version, body, created_at) " +
      "SELECT @p0, g, 'contract ' || g, now() FROM generate_series(1, 501) g",
    [sp.id]
  )
  execScoped(
    a,
    "INSERT INTO public.space_proposals (id, space_id, kind, status, title, created_at) " +
      "SELECT @p0 || '-' || lpad(g::text, 4, '0'), @p0, 'question', 'open', 'q ' || g, now() + g * interval '1 second' " +
      "FROM generate_series(1, 501) g",
    [sp.id]
  )
  val plans = unwrap(CloudAgents.PgStore.Spaces.listPlans(sp.id, a))
  assertEqual(toString(plans.length), "500", "plans capped")
  assertEqual(plans[0].version, "3", "oldest returned plan is the 3rd (newest 500 of 502)")
  assertEqual(plans[499].version, "502", "newest plan last (ascending order kept)")
  val cs = unwrap(CloudAgents.PgStore.Spaces.listContracts(sp.id, a))
  assertEqual(toString(cs.length), "500", "contracts capped")
  assertEqual(cs[0].version, "2", "oldest returned contract")
  assertEqual(cs[499].version, "501", "newest contract last")
  val ps = unwrap(CloudAgents.PgStore.Spaces.listProposals(sp.id, "", a))
  assertEqual(toString(ps.length), "500", "proposals capped")
  assertEqual(ps[0].title, "q 2", "oldest returned proposal")
  assertEqual(ps[499].title, "q 501", "newest proposal last")
  assertEqual(toString(unwrap(CloudAgents.PgStore.Spaces.listProposals(sp.id, "decided", a)).length), "0", "status filter still applies")
}

test "Test withdrawProposal only works on an open proposal" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  val p = unwrap(CloudAgents.PgStore.Spaces.raiseProposal(proposal(sp.id, "question", "", a), a))
  assertTrue(unwrap(CloudAgents.PgStore.Spaces.withdrawProposal(sp.id, p.id, a)), "withdrawn")
  assertTrue(not unwrap(CloudAgents.PgStore.Spaces.withdrawProposal(sp.id, p.id, a)), "twice false")
  assertTrue(isNone(unwrap(CloudAgents.PgStore.Spaces.decideProposal(sp.id, p.id, "approved", "", a.userId, a))), "cannot decide a withdrawn one")
  assertEqual(toString(unwrap(CloudAgents.PgStore.Spaces.listProposals(sp.id, "withdrawn", a)).length), "1", "listed as withdrawn")
}

test "Test plans, contracts and proposals are membership-gated" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val b = otherUser(a)
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  draft(sp, "plan", a)
  val p = unwrap(CloudAgents.PgStore.Spaces.raiseProposal(proposal(sp.id, "contract_change", "c", a), a))
  // Non-member: reads are empty, writes are refused or no-ops.
  assertEqual(toString(unwrap(CloudAgents.PgStore.Spaces.listPlans(sp.id, b)).length), "0", "plans hidden")
  assertTrue(isNone(unwrap(CloudAgents.PgStore.Spaces.latestApprovedPlan(sp.id, b))), "no approved plan")
  assertEqual(toString(unwrap(CloudAgents.PgStore.Spaces.listContracts(sp.id, b)).length), "0", "contracts hidden")
  assertTrue(isNone(unwrap(CloudAgents.PgStore.Spaces.currentContract(sp.id, b))), "no contract")
  assertEqual(toString(unwrap(CloudAgents.PgStore.Spaces.listProposals(sp.id, "", b)).length), "0", "proposals hidden")
  assertTrue(not unwrap(CloudAgents.PgStore.Spaces.approvePlan(sp.id, "1", b.userId, b)), "approve refused")
  assertTrue(isNone(unwrap(CloudAgents.PgStore.Spaces.decideProposal(sp.id, p.id, "approved", "", b.userId, b))), "decide refused")
  assertTrue(not unwrap(CloudAgents.PgStore.Spaces.withdrawProposal(sp.id, p.id, b)), "withdraw refused")
  val sd = CloudAgents.PgStore.Spaces.savePlanDraft(sp.id, "evil", b.userId, b)
  assertTrue(match sd { case Ok(_) -> false; case Err(_) -> true }, "draft refused")
  val rp = CloudAgents.PgStore.Spaces.raiseProposal(proposal(sp.id, "question", "", b), b)
  assertTrue(match rp { case Ok(_) -> false; case Err(_) -> true }, "raise refused")
  // Nothing changed for the owner.
  assertEqual(toString(unwrap(CloudAgents.PgStore.Spaces.listPlans(sp.id, a)).length), "1", "still one plan")
  assertEqual(toString(unwrap(CloudAgents.PgStore.Spaces.listProposals(sp.id, "open", a)).length), "1", "still one open proposal")
  assertEqual(toString(unwrap(CloudAgents.PgStore.Spaces.listContracts(sp.id, a)).length), "0", "no contract")
  assertEqual(spaceStatus(sp.id, a), "planning", "space untouched")
}

test "Test approvePlan refuses a stale draft older than the approved plan" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  draft(sp, "one", a)
  draft(sp, "two", a)
  assertTrue(unwrap(CloudAgents.PgStore.Spaces.approvePlan(sp.id, "2", a.userId, a)), "approve v2")
  assertTrue(not unwrap(CloudAgents.PgStore.Spaces.approvePlan(sp.id, "1", a.userId, a)), "stale v1 refused")
  val plans = unwrap(CloudAgents.PgStore.Spaces.listPlans(sp.id, a))
  assertEqual(plans[0].version + ":" + plans[0].status, "1:draft", "v1 still a draft")
  assertEqual(plans[1].version + ":" + plans[1].status, "2:approved", "v2 still approved")
}

test "Test approvePlan sequential v1 then v2 still supersedes, including past version 9" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  var i = 0
  while i < 10 {
    draft(sp, "v", a)
    i = i + 1
  }
  assertTrue(unwrap(CloudAgents.PgStore.Spaces.approvePlan(sp.id, "9", a.userId, a)), "approve v9")
  assertTrue(unwrap(CloudAgents.PgStore.Spaces.approvePlan(sp.id, "10", a.userId, a)), "v10 numerically above v9")
  val plans = unwrap(CloudAgents.PgStore.Spaces.listPlans(sp.id, a))
  assertEqual(plans[8].status, "superseded", "v9 superseded")
  assertEqual(plans[9].status, "approved", "v10 approved")
}

func mkSession(id: in String): CloudAgents.SessionStore.AgentSession {
  return CloudAgents.SessionStore.makeAgentSession(
    sessionId = id,
    repoUrl = "https://github.com/acme/" + id,
    branch = "main",
    containerId = "",
    harness = "claude",
    model = "m1",
    nativeSessionId = id
  )
}

/// A tenant row, as sign-in creates it: `session_routes` references `tenants`.
func ensureTenant(tenantId: in String): Unit {
  val conn = serviceConn()
  defer {
    conn.close()
  }
  match conn.execute(LyricDb.sql("INSERT INTO tenants (id, name, kind) VALUES (@p0, @p0, 'personal') ON CONFLICT (id) DO NOTHING"), [tenantId]) {
    case Ok(_) -> ()
    case Err(e) -> panic("tenant insert failed: " + e.message)
  }
}

func addSess(sc: in CloudAgents.Pg.TenantScope, id: in String): Unit {
  ensureTenant(sc.tenantId)
  match CloudAgents.PgStore.Sessions.addSession(mkSession(id), sc) {
    case Ok(_) -> ()
    case Err(e) -> panic("addSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func inSpace(
  spaceId: in String, sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Option[CloudAgents.SessionStore.AgentSession] {
  return match CloudAgents.PgStore.Sessions.getSessionInSpace(spaceId, sessionId, sc) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func absent[T](o: in Option[T]): Bool {
  return match o {
    case Some(_) -> false
    case None -> true
  }
}

func present[T](o: in Option[T]): Bool {
  return not absent(o)
}

func attachOk(spaceId: in String, sessionId: in String, sc: in CloudAgents.Pg.TenantScope): Unit {
  val ok = match CloudAgents.PgStore.Spaces.attachSession(spaceId, sessionId, "", sc) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(ok, "attached")
}

test "Test getSessionInSpace returns another member's session" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val b = otherUser(a)
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  match CloudAgents.PgStore.Spaces.addMember(sp.id, b.userId, "contributor", a) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val sid = "sess-" + uid()
  addSess(a, sid)
  attachOk(sp.id, sid, a)
  val m = match CloudAgents.PgStore.Messages.addMessage(sid, a, "user", "hello space") {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(m.content, "hello space", "message stored")
  // b is a member but not the owner of the session.
  val seen = inSpace(sp.id, sid, b)
  assertEqual(match seen { case Some(v) -> v.sessionId; case None -> "none" }, sid, "member reads the session")
  val msgs = match CloudAgents.PgStore.Messages.listMessagesInSession(sid, b) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(toString(msgs.length), "1", "member reads the transcript")
  assertEqual(msgs[0].content, "hello space", "transcript content")
  // once removed, the same member reads nothing.
  val removed = match CloudAgents.PgStore.Spaces.removeMember(sp.id, b.userId, a) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(removed, "b removed")
  assertTrue(absent(inSpace(sp.id, sid, b)), "removed member reads nothing")
  assertTrue(present(inSpace(sp.id, sid, a)), "owner still reads it")
}

test "Test getSessionInSpace returns None for a non-member" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val c = otherUser(a)
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  val sid = "sess-" + uid()
  addSess(a, sid)
  attachOk(sp.id, sid, a)
  assertTrue(absent(inSpace(sp.id, sid, c)), "non-member reads nothing")
  assertTrue(absent(inSpace(sp.id, "no-such-" + uid(), a)), "unknown id reads nothing")
}

test "Test getSessionInSpace returns None for a session attached to a different space" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val s1 = okSpace(CloudAgents.PgStore.Spaces.createSpace("One", "", a))
  val s2 = okSpace(CloudAgents.PgStore.Spaces.createSpace("Two", "", a))
  val sid = "sess-" + uid()
  addSess(a, sid)
  attachOk(s1.id, sid, a)
  assertTrue(absent(inSpace(s2.id, sid, a)), "member of s2 cannot read s1's session through s2")
  assertTrue(present(inSpace(s1.id, sid, a)), "reads it through its own space")
  val loose = "sess-" + uid()
  addSess(a, loose)
  assertTrue(absent(inSpace(s1.id, loose, a)), "an unattached session is not in the space")
}

test "Test getSession still refuses another user's session" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val b = otherUser(a)
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  match CloudAgents.PgStore.Spaces.addMember(sp.id, b.userId, "contributor", a) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val sid = "sess-" + uid()
  addSess(a, sid)
  attachOk(sp.id, sid, a)
  val other = match CloudAgents.PgStore.Sessions.getSession(sid, b) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(absent(other), "owner-filtered getSession is unchanged, even for a space member")
  val mine = match CloudAgents.PgStore.Sessions.getSession(sid, a) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(present(mine), "owner still reads it")
}

func roleOf(spaceId: in String, who: in CloudAgents.Pg.TenantScope, asCaller: in CloudAgents.Pg.TenantScope): String {
  for m in unwrap(CloudAgents.PgStore.Spaces.listMembers(spaceId, asCaller)) {
    if m.userId == who.userId {
      return m.role
    }
  }
  return "none"
}

test "Test setMemberRole changes a non-owner role, never an owner row, and is a no-op for a non-member caller" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val b = otherUser(a)
  val c = otherUser(a)
  val outsider = otherUser(a)
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  assertTrue(unwrap(CloudAgents.PgStore.Spaces.addMember(sp.id, b.userId, "contributor", a)), "add b")
  assertTrue(unwrap(CloudAgents.PgStore.Spaces.addMember(sp.id, c.userId, "owner", a)), "add a second owner row")
  assertTrue(unwrap(CloudAgents.PgStore.Spaces.setMemberRole(sp.id, b.userId, "viewer", a)), "contributor -> viewer")
  assertEqual(roleOf(sp.id, b, a), "viewer", "role stored")
  assertTrue(unwrap(CloudAgents.PgStore.Spaces.setMemberRole(sp.id, b.userId, "contributor", a)), "viewer -> contributor")
  assertEqual(roleOf(sp.id, b, a), "contributor", "role stored again")
  assertTrue(not unwrap(CloudAgents.PgStore.Spaces.setMemberRole(sp.id, c.userId, "viewer", a)), "an owner row is refused")
  assertEqual(roleOf(sp.id, c, a), "owner", "owner row unchanged")
  assertTrue(not unwrap(CloudAgents.PgStore.Spaces.setMemberRole(sp.id, a.userId, "viewer", a)), "the caller's own owner row is refused")
  assertEqual(roleOf(sp.id, a, a), "owner", "caller still owner")
  assertTrue(not unwrap(CloudAgents.PgStore.Spaces.setMemberRole(sp.id, "gh-nobody-" + uid(), "viewer", a)), "an unknown target changes nothing")
  assertTrue(not unwrap(CloudAgents.PgStore.Spaces.setMemberRole(sp.id, b.userId, "viewer", outsider)), "a non-member caller is a no-op")
  assertEqual(roleOf(sp.id, b, a), "contributor", "b unchanged by the outsider")
}

test "Test moveSpaceStatus moves only from the stated status and only for a member" {
  if not live() {
    return
  }
  migrate()
  val a = fresh()
  val outsider = otherUser(a)
  val sp = okSpace(CloudAgents.PgStore.Spaces.createSpace("S", "", a))
  assertTrue(unwrap(CloudAgents.PgStore.Spaces.moveSpaceStatus(sp.id, "planning", "active", a)), "planning -> active moves")
  assertEqual(spaceStatus(sp.id, a), "active", "status stored")
  assertTrue(not unwrap(CloudAgents.PgStore.Spaces.moveSpaceStatus(sp.id, "planning", "done", a)), "a stale from loses")
  assertEqual(spaceStatus(sp.id, a), "active", "stale move changed nothing")
  assertTrue(not unwrap(CloudAgents.PgStore.Spaces.moveSpaceStatus(sp.id, "active", "done", outsider)), "a non-member caller is a no-op")
  assertEqual(spaceStatus(sp.id, a), "active", "outsider changed nothing")
  assertTrue(unwrap(CloudAgents.PgStore.Spaces.moveSpaceStatus(sp.id, "active", "done", a)), "active -> done")
  assertEqual(spaceStatus(sp.id, a), "done", "done stored")
  assertTrue(not unwrap(CloudAgents.PgStore.Spaces.moveSpaceStatus("no-such-" + uid(), "active", "done", a)), "an unknown space is false")
}
