//! Space handler tests (spaces, members, attached sessions): the role and
//! membership rules, run against live Postgres. Runs iff the Postgres DSNs are
//! set and fails rather than skips under CLOUD_AGENTS_REQUIRE_LIVE_PG=1.
//! Each test creates its own users and organisation, so tests and repeated
//! runs never see each other's rows. Spaces live in an organisation tenant,
//! the only place two users share data; the request identity is set with
//! `actAs` exactly as the auth middleware does.
@test_module
package CloudAgents.SpacesHandlersTests

import Std.Core
import Db as LyricDb
import Std.Environment
import Std.Testing
import Std.Uuid
import Web
import CloudAgents.Auth
import CloudAgents.Db
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.Spaces
import CloudAgents.PgStore.Tenancy
import CloudAgents.SessionStore
import CloudAgents.Spaces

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
  println("SKIP: space handler tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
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
  val u = "t-sp-" + tag + "-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return u
}

func newOrg(ownerId: in String): String {
  return match CloudAgents.PgStore.Orgs.createNativeOrg(ownerId, "sp-" + uid().substring(0, 8)) {
    case Ok(o) -> o.id
    case Err(f) -> panic("createNativeOrg failed: " + CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
}

func joinOrg(orgId: in String, userId: in String): Unit {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = [orgId, userId]
  match conn.execute(LyricDb.sql("INSERT INTO memberships (tenant_id, user_id, role, source) VALUES (@p0, @p1, 'member', 'native')"), params) {
    case Ok(_) -> ()
    case Err(e) -> panic("membership insert failed: " + e.message)
  }
}

func actAs(userId: in String, tenantId: in String): Unit {
  CloudAgents.Auth.setCurrentUserId(userId)
  CloudAgents.Auth.setCurrentTenantId(tenantId)
}

/// An organisation with an owner and two further members.
record World {
  org: String
  owner: String
  a: String
  b: String
}

func world(): World {
  migrate()
  val owner = newUser("owner")
  val a = newUser("a")
  val b = newUser("b")
  val org = newOrg(owner)
  joinOrg(org, a)
  joinOrg(org, b)
  actAs(owner, org)
  return World(org = org, owner = owner, a = a, b = b)
}

func mkSession(id: in String): Unit {
  val s = makeAgentSession(
    sessionId = id,
    repoUrl = "https://github.com/nic/repo",
    branch = "main",
    containerId = "",
    harness = "claude",
    model = "claude-opus-4-8",
    nativeSessionId = id
  )
  match addSession(s, CloudAgents.Auth.requestScope()) {
    case Ok(_) -> ()
    case Err(e) -> panic("addSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

/// Create a space as the current identity; returns its id.
func mustCreate(name: in String): String {
  val j = match createSpaceHandler(CreateSpaceRequest(name = name, sourceRef = "gh:nic/repo")) {
    case Ok(j) -> j
    case Err(e) -> panic("createSpaceHandler failed with status " + toString(e.status))
  }
  val marker = "\"id\":\""
  val at = j.indexOf(marker)
  assertTrue(at >= 0, "the response carries an id: " + j)
  val start = at + marker.length
  val rest = j.substring(start, j.length - start)
  return rest.substring(0, rest.indexOf("\""))
}

func longName(n: in Int): String {
  var acc = ""
  var i = 0
  while i < n {
    acc = acc + "n"
    i = i + 1
  }
  return acc
}

func mustAddMember(spaceId: in String, userId: in String, role: in String): Unit {
  match addMemberHandler(spaceId, AddMemberRequest(userId = userId, role = role)) {
    case Ok(_) -> ()
    case Err(e) -> panic("addMemberHandler failed with status " + toString(e.status) + ": " + e.message)
  }
}

func statusOf(r: in Result[String, Web.ApiError]): Int {
  return match r {
    case Ok(_) -> 200
    case Err(e) -> e.status
  }
}

func okBody(r: in Result[String, Web.ApiError]): String {
  return match r {
    case Ok(j) -> j
    case Err(e) -> panic("expected Ok, got status " + toString(e.status) + ": " + e.message)
  }
}

// ── The five named behaviours ────────────────────────────────────────────────
test "Test createSpaceHandler rejects an empty name" {
  if not live() {
    return
  }
  val w = world()
  assertEqualInt(statusOf(createSpaceHandler(CreateSpaceRequest(name = "", sourceRef = "x"))), 400, "empty name")
  assertEqualInt(statusOf(createSpaceHandler(CreateSpaceRequest(name = "   ", sourceRef = "x"))), 400, "blank name")
  assertEqualInt(
    statusOf(createSpaceHandler(CreateSpaceRequest(name = longName(201), sourceRef = "x"))),
    400,
    "overlong name"
  )
  assertFalse(okBody(listSpacesHandler()).contains("\"id\""), "nothing was created")
}

test "Test getSpaceHandler is 404 for a non-member" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Secret space")
  actAs(w.a, w.org)
  assertEqualInt(statusOf(getSpaceHandler(id)), 404, "an organisation member who is not in the space")
  assertEqualInt(statusOf(getSpaceHandler("no-such-space")), 404, "an unknown id answers the same")
  assertEqualInt(statusOf(listSpaceSessionsHandler(id)), 404, "its session list is hidden too")
  assertEqualInt(
    statusOf(addMemberHandler(id, AddMemberRequest(userId = w.a, role = "viewer"))),
    404,
    "a non-member cannot add themselves"
  )
  actAs(w.owner, w.org)
  assertTrue(okBody(listSpacesHandler()).contains(id), "the owner still sees it")
}

test "Test addMemberHandler is 403 for a contributor" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Team space")
  mustAddMember(id, w.a, "contributor")
  mustAddMember(id, w.b, "viewer")
  actAs(w.a, w.org)
  assertEqualInt(statusOf(addMemberHandler(id, AddMemberRequest(userId = w.owner, role = "owner"))), 403, "contributor")
  actAs(w.b, w.org)
  assertEqualInt(statusOf(addMemberHandler(id, AddMemberRequest(userId = w.owner, role = "owner"))), 403, "viewer")
  actAs(w.owner, w.org)
  val members = match CloudAgents.PgStore.Spaces.listMembers(id, CloudAgents.Auth.requestScope()) {
    case Ok(m) -> m
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(members.length.toInt(), 3, "nothing was added by the refused calls")
}

test "Test attachSessionHandler is 403 when the caller does not own the session" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Attach space")
  mustAddMember(id, w.a, "contributor")
  val sid = "sess-sp-own-" + uid()
  mkSession(sid)
  actAs(w.a, w.org)
  assertEqualInt(statusOf(attachSessionHandler(id, AttachSessionRequest(sessionId = sid, area = "api"))), 403, "someone else's session")
  assertEqualInt(
    statusOf(attachSessionHandler(id, AttachSessionRequest(sessionId = "no-such-" + uid(), area = "api"))),
    403,
    "an unknown session answers the same (no existence oracle)"
  )
  actAs(w.owner, w.org)
  assertFalse(okBody(listSpaceSessionsHandler(id)).contains(sid), "nothing was attached")
}

test "Test attachSessionHandler is 409 for a session already in a space" {
  if not live() {
    return
  }
  val w = world()
  val first = mustCreate("First")
  val second = mustCreate("Second")
  val sid = "sess-sp-dup-" + uid()
  mkSession(sid)
  assertEqualInt(statusOf(attachSessionHandler(first, AttachSessionRequest(sessionId = sid, area = "api"))), 200, "first attach")
  assertEqualInt(statusOf(attachSessionHandler(second, AttachSessionRequest(sessionId = sid, area = "ui"))), 409, "other space")
  assertEqualInt(statusOf(attachSessionHandler(first, AttachSessionRequest(sessionId = sid, area = "api"))), 409, "same space")
  assertFalse(okBody(listSpaceSessionsHandler(second)).contains(sid), "second space has none")
}

// ── More behaviours ──────────────────────────────────────────────────────────
test "list returns only the caller's own spaces" {
  if not live() {
    return
  }
  val w = world()
  val mine = mustCreate("Owner space")
  actAs(w.a, w.org)
  val theirs = mustCreate("A space")
  val listA = okBody(listSpacesHandler())
  assertTrue(listA.contains(theirs), "A sees their own")
  assertFalse(listA.contains(mine), "A does not see the owner's")
  actAs(w.owner, w.org)
  val listO = okBody(listSpacesHandler())
  assertTrue(listO.contains(mine), "owner sees theirs")
  assertFalse(listO.contains(theirs), "owner does not see A's")
}

test "getSpaceHandler returns the role and status" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Detail space")
  mustAddMember(id, w.a, "viewer")
  val asOwner = okBody(getSpaceHandler(id))
  assertTrue(asOwner.contains("\"role\":\"owner\""), "owner role: " + asOwner)
  assertTrue(asOwner.contains("\"status\":\"planning\""), "status: " + asOwner)
  assertTrue(asOwner.contains("\"name\":\"Detail space\""), "name: " + asOwner)
  actAs(w.a, w.org)
  assertTrue(okBody(getSpaceHandler(id)).contains("\"role\":\"viewer\""), "viewer role")
}

test "addMemberHandler by the owner succeeds for an organisation member only" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Members space")
  val added = okBody(addMemberHandler(id, AddMemberRequest(userId = w.a, role = "contributor")))
  assertTrue(added.contains("\"role\":\"contributor\""), "added: " + added)
  assertEqualInt(
    statusOf(addMemberHandler(id, AddMemberRequest(userId = w.a, role = "viewer"))),
    409,
    "an existing member is never re-roled"
  )
  assertEqualInt(
    statusOf(addMemberHandler(id, AddMemberRequest(userId = "outsider-" + uid(), role = "viewer"))),
    400,
    "not in the organisation"
  )
  assertEqualInt(statusOf(addMemberHandler(id, AddMemberRequest(userId = w.b, role = "admin"))), 400, "unknown role")
  assertEqualInt(statusOf(addMemberHandler(id, AddMemberRequest(userId = "", role = "viewer"))), 400, "empty user")
  actAs(w.a, w.org)
  assertTrue(okBody(getSpaceHandler(id)).contains("\"role\":\"contributor\""), "role stayed contributor")
}

test "attachSessionHandler attaches the owner's own session, and lists it with status and harness" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Sessions space")
  mustAddMember(id, w.a, "contributor")
  mustAddMember(id, w.b, "viewer")
  val sid = "sess-sp-ok-" + uid()
  mkSession(sid)
  val attached = okBody(attachSessionHandler(id, AttachSessionRequest(sessionId = sid, area = "backend")))
  assertTrue(attached.contains(sid), "attached: " + attached)
  // Any member reads the list, including a viewer and a non-owner of the session.
  actAs(w.b, w.org)
  val listed = okBody(listSpaceSessionsHandler(id))
  assertTrue(listed.contains("\"sessionId\":\"" + sid + "\""), "listed: " + listed)
  assertTrue(listed.contains("\"area\":\"backend\""), "area")
  assertTrue(listed.contains("\"harness\":\"claude\""), "harness")
  assertTrue(listed.contains("\"status\":"), "status")
  assertTrue(listed.contains("\"lastActivity\":\""), "last activity")
  // A viewer may not attach, and a non-member gets 404, before anything is written.
  val mine = "sess-sp-viewer-" + uid()
  mkSession(mine)
  assertEqualInt(statusOf(attachSessionHandler(id, AttachSessionRequest(sessionId = mine, area = "x"))), 403, "viewer")
  val outsider = newUser("outsider")
  joinOrg(w.org, outsider)
  actAs(outsider, w.org)
  val theirs = "sess-sp-out-" + uid()
  mkSession(theirs)
  assertEqualInt(statusOf(attachSessionHandler(id, AttachSessionRequest(sessionId = theirs, area = "x"))), 404, "non-member")
  actAs(w.owner, w.org)
  val after = okBody(listSpaceSessionsHandler(id))
  assertFalse(after.contains(mine) or after.contains(theirs), "refused attaches wrote nothing")
}

func execScoped(sc: in CloudAgents.Pg.TenantScope, stmtText: in String, params: in slice[String]): Unit {
  val conn = match CloudAgents.Pg.connectService() {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  defer {
    conn.close()
  }
  val tx = match CloudAgents.Pg.beginTenantUnit(conn, sc) {
    case Ok(t) -> t
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  match CloudAgents.Pg.execIn(tx, stmtText, params) {
    case Ok(_) -> ()
    case Err(e) -> {
      CloudAgents.Pg.rollbackUnit(tx)
      panic("exec failed: " + CloudAgents.Pg.pgErrorMessage(e))
    }
  }
  match CloudAgents.Pg.commitUnit(tx) {
    case Ok(_) -> ()
    case Err(e) -> panic("commit failed: " + CloudAgents.Pg.pgErrorMessage(e))
  }
}

test "attachSessionHandler refuses observer and imported sessions like a session that is not yours" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Hidden sessions")
  val plain = "sess-sp-plain-" + uid()
  val observer = "sess-sp-obs-" + uid()
  val imported = "sess-sp-imp-" + uid()
  mkSession(plain)
  mkSession(observer)
  mkSession(imported)
  val sc = CloudAgents.Auth.requestScope()
  execScoped(sc, "UPDATE sessions SET observes_session_id = @p1 WHERE id = @p0", [observer, plain])
  execScoped(sc, "UPDATE sessions SET imported_from = 'claude-cloud' WHERE id = @p0", [imported])
  assertEqualInt(statusOf(attachSessionHandler(id, AttachSessionRequest(sessionId = observer, area = "x"))), 403, "observer")
  assertEqualInt(statusOf(attachSessionHandler(id, AttachSessionRequest(sessionId = imported, area = "x"))), 403, "imported")
  val listed = okBody(listSpaceSessionsHandler(id))
  assertFalse(listed.contains(observer) or listed.contains(imported), "nothing was attached")
  assertEqualInt(statusOf(attachSessionHandler(id, AttachSessionRequest(sessionId = plain, area = "x"))), 200, "plain still works")
}

test "addMemberHandler refuses to grant owner and changes nothing" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("One owner")
  assertEqualInt(statusOf(addMemberHandler(id, AddMemberRequest(userId = w.a, role = "owner"))), 400, "owner role")
  val members = match CloudAgents.PgStore.Spaces.listMembers(id, CloudAgents.Auth.requestScope()) {
    case Ok(m) -> m
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(members.length.toInt(), 1, "only the creator is a member")
}
