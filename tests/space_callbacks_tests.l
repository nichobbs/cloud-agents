//! Agent-side space callbacks (`/api/sessions/{id}/callbacks/space/{op}`):
//! authentication by the session's callback token, the session -> space
//! resolution under the session's own tenant scope and its OWNER's membership,
//! attribution of a proposal to the calling session, and the rule that agents
//! only propose (no approve/decide/withdraw op exists). Live Postgres; runs iff
//! the DSNs are set and fails rather than skips under CLOUD_AGENTS_REQUIRE_LIVE_PG=1.
@test_module
package CloudAgents.SpaceCallbacksTests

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
import CloudAgents.Repository
import CloudAgents.Scope
import CloudAgents.PgStore
import CloudAgents.Spaces.Model
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.Spaces
import CloudAgents.PgStore.Tenancy
import CloudAgents.LedgerHandlers
import CloudAgents.SessionStore
import CloudAgents.SpaceCallbacks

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
  println("SKIP: space callback tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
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
  val u = "t-spcb-" + tag + "-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return u
}

func newOrg(ownerId: in String): String {
  return match CloudAgents.PgStore.Orgs.createNativeOrg(ownerId, "spcb-" + uid().substring(0, 8)) {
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

/// An organisation with a space owner and two members: `a` (the contributor
/// who owns the agent's session) and `b`.
record World {
  org: String
  owner: String
  a: String
  b: String
  space: String
  ownerSc: CloudAgents.Scope.TenantScope
  aSc: CloudAgents.Scope.TenantScope
}

func world(): World {
  migrate()
  val owner = newUser("owner")
  val a = newUser("a")
  val b = newUser("b")
  val org = newOrg(owner)
  joinOrg(org, a)
  joinOrg(org, b)
  val ownerSc = CloudAgents.Scope.TenantScope(tenantId = org, userId = owner)
  val aSc = CloudAgents.Scope.TenantScope(tenantId = org, userId = a)
  val sp = match CloudAgents.PgStore.Spaces.createSpace("cb-" + uid().substring(0, 8), "gh:nic/repo", ownerSc) {
    case Ok(s) -> s
    case Err(e) -> panic("createSpace failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  addMemberAs(sp.id, a, "contributor", ownerSc)
  addMemberAs(sp.id, b, "viewer", ownerSc)
  return World(org = org, owner = owner, a = a, b = b, space = sp.id, ownerSc = ownerSc, aSc = aSc)
}

func addMemberAs(spaceId: in String, userId: in String, role: in String, sc: in CloudAgents.Scope.TenantScope): Unit {
  match CloudAgents.PgStore.Spaces.addMember(spaceId, userId, role, sc) {
    case Ok(added) -> assertTrue(added, "member added")
    case Err(e) -> panic("addMember failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

/// A session owned by `sc.userId` in `sc`'s tenant, with callback token
/// "tok-" + its id (stored as its hash, like a real session).
func seedSession(sc: in CloudAgents.Scope.TenantScope): String {
  val id = "s-" + uid()
  val s = makeAgentSession(
    sessionId = id,
    repoUrl = "https://github.com/nic/repo",
    branch = "main",
    containerId = "",
    harness = "claude",
    model = "",
    nativeSessionId = id
  )
  match addSession(s, sc) {
    case Ok(_) -> ()
    case Err(e) -> panic("addSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  val u = match CloudAgents.PgStore.open(sc) {
    case Ok(x) -> x
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  defer {
    CloudAgents.PgStore.release(u)
  }
  match CloudAgents.PgStore.ex(u, "UPDATE session_routes SET callback_token_hash = @p1 WHERE session_id = @p0 AND tenant_id = @p2", [id, CloudAgents.Auth.hashCallbackToken("tok-" + id), sc.tenantId]) {
    case Ok(n) -> assertEqualInt(n, 1, "token stored on the session's route")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.commit(u) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  return id
}

/// A session of `w.a` attached to the world's space under `area`.
func attachedSession(w: in World, area: in String): String {
  val sid = seedSession(w.aSc)
  match CloudAgents.PgStore.Spaces.attachSession(w.space, sid, area, w.aSc) {
    case Ok(attached) -> assertTrue(attached, "session attached")
    case Err(e) -> panic("attachSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return sid
}

func call(sid: in String, op: in String, body: in String): LedgerToolEnvelope {
  match spaceCallbackHandler(sid, op, "Bearer tok-" + sid, body) {
    case Ok(env) -> return env
    case Err(e) -> panic(op + " returned HTTP " + toString(e.status) + ": " + e.message)
  }
}

func callOk(sid: in String, op: in String, body: in String): String {
  val env = call(sid, op, body)
  assertEqual(env.ok, "true", op + " should succeed; error: " + env.error)
  return env.reply
}

func callErr(sid: in String, op: in String, body: in String): String {
  val env = call(sid, op, body)
  assertEqual(env.ok, "false", op + " should be refused; reply: " + env.reply)
  assertEqual(env.reply, "", "a refusal carries no reply data")
  return env.error
}

func proposeBody(kind: in String, title: in String, proposedBody: in String): String {
  return "{\"kind\":\"" + kind + "\",\"title\":\"" + title + "\",\"detail\":\"why\",\"optionsConsidered\":[\"A\",\"B\"]," +
    "\"recommendation\":\"A\",\"proposedBody\":\"" + proposedBody + "\"}"
}

func proposalsOf(w: in World): slice[CloudAgents.Spaces.Model.Proposal] {
  return match CloudAgents.PgStore.Spaces.listProposals(w.space, "", w.ownerSc) {
    case Ok(ps) -> ps
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func decide(w: in World, proposalId: in String, decision: in String): Unit {
  match CloudAgents.PgStore.Spaces.decideProposal(w.space, proposalId, decision, "ok", w.owner, w.ownerSc) {
    case Ok(Some(_)) -> ()
    case Ok(None) -> panic("proposal was not open")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func approvedPlan(w: in World, body: in String): Unit {
  val draft = match CloudAgents.PgStore.Spaces.savePlanDraft(w.space, body, w.owner, w.ownerSc) {
    case Ok(p) -> p
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.Spaces.approvePlan(w.space, draft.version, w.owner, w.ownerSc) {
    case Ok(ok) -> assertTrue(ok, "plan approved")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

// ── The named behaviours ─────────────────────────────────────────────────────
test "Test space_get_context is ok=false for a session outside a space" {
  if not live() {
    return
  }
  val w = world()
  val sid = seedSession(w.aSc)
  assertEqual(callErr(sid, "get-context", "{}"), "session is not in a space", "get-context")
  assertEqual(callErr(sid, "propose", proposeBody("question", "Q?", "")), "session is not in a space", "propose")
  assertEqual(callErr(sid, "check-decisions", "{\"sinceVersion\":0}"), "session is not in a space", "check-decisions")
  assertEqualInt(proposalsOf(w).length, 0, "nothing written")
}

test "Test space_propose creates an open proposal attributed to the calling session" {
  if not live() {
    return
  }
  val w = world()
  val sid = attachedSession(w, "api")
  val reply = callOk(sid, "propose", proposeBody("question", "Which queue?", ""))
  assertTrue(reply.contains("\"status\":\"open\""), reply)
  val ps = proposalsOf(w)
  assertEqualInt(ps.length, 1, "one proposal")
  assertEqual(ps[0].status, "open", "open")
  assertEqual(ps[0].raisedBySession, sid, "raised by the calling session")
  assertEqual(ps[0].raisedByUser, "", "the agent is not a user: raisedByUser stays empty")
  assertEqual(ps[0].title, "Which queue?", "title")
  assertEqual(ps[0].recommendation, "A", "recommendation")
  assertTrue(ps[0].optionsJson.contains("\"A\"") and ps[0].optionsJson.contains("\"B\""), ps[0].optionsJson)
}

test "Test space_propose cannot spoof raisedBySession or raisedByUser" {
  if not live() {
    return
  }
  val w = world()
  val sid = attachedSession(w, "api")
  val other = attachedSession(w, "ui")
  val body = "{\"kind\":\"question\",\"title\":\"Spoof?\",\"detail\":\"\",\"optionsConsidered\":[],\"recommendation\":\"\"," +
    "\"proposedBody\":\"\",\"raisedBySession\":\"" + other + "\",\"raisedByUser\":\"" + w.owner + "\",\"status\":\"decided\",\"decision\":\"approved\"}"
  val _ = callOk(sid, "propose", body)
  val ps = proposalsOf(w)
  assertEqualInt(ps.length, 1, "one proposal")
  assertEqual(ps[0].raisedBySession, sid, "from the token's session, not the argument")
  assertEqual(ps[0].raisedByUser, "", "no user attribution from the agent")
  assertEqual(ps[0].status, "open", "an agent cannot decide its own proposal")
  assertEqual(ps[0].decision, "", "no decision")
}

test "Test space_propose rejects a contract_change without proposedBody" {
  if not live() {
    return
  }
  val w = world()
  val sid = attachedSession(w, "api")
  assertTrue(callErr(sid, "propose", proposeBody("contract_change", "Add endpoint", "")).contains("proposedBody"), "contract_change")
  assertTrue(callErr(sid, "propose", proposeBody("plan_change", "Replan", "  ")).contains("proposedBody"), "plan_change")
  assertTrue(callErr(sid, "propose", proposeBody("decide_it", "x", "y")).contains("kind"), "unknown kind")
  assertTrue(callErr(sid, "propose", proposeBody("question", "", "")).contains("title"), "empty title")
  assertEqualInt(proposalsOf(w).length, 0, "nothing written by a refused proposal")
}

test "Test space_propose refuses oversize and malformed arguments" {
  if not live() {
    return
  }
  val w = world()
  val sid = attachedSession(w, "api")
  var big = ""
  var i = 0
  while i < 100001 {
    big = big + "x"
    i = i + 1
  }
  assertTrue(callErr(sid, "propose", proposeBody("contract_change", "Big", big)).contains("proposedBody"), "oversize body")
  var longTitle = ""
  i = 0
  while i < 201 {
    longTitle = longTitle + "t"
    i = i + 1
  }
  assertTrue(callErr(sid, "propose", proposeBody("question", longTitle, "")).contains("title"), "oversize title")
  assertTrue(callErr(sid, "propose", "not json").contains("JSON"), "malformed body")
  assertTrue(callErr(sid, "propose", "{\"kind\":\"question\",\"title\":\"t\",\"optionsConsidered\":{}}").contains("optionsConsidered"), "options not a list")
  assertEqualInt(proposalsOf(w).length, 0, "nothing written")
}

test "Test space callbacks are 401 without the session token" {
  if not live() {
    return
  }
  val w = world()
  val sid = attachedSession(w, "api")
  val ops: slice[String] = ["get-context", "propose", "check-decisions"]
  var i = 0
  while i < ops.length {
    match spaceCallbackHandler(sid, ops[i], "", "{}") {
      case Ok(_) -> assertTrue(false, ops[i] + " without a token must be rejected")
      case Err(e) -> assertEqualInt(e.status, 401, ops[i] + " no header")
    }
    match spaceCallbackHandler(sid, ops[i], "Bearer wrong", "{}") {
      case Ok(_) -> assertTrue(false, ops[i] + " with a wrong token must be rejected")
      case Err(e) -> assertEqualInt(e.status, 401, ops[i] + " wrong token")
    }
    i = i + 1
  }
  // Another session's valid token is not this session's token.
  val other = attachedSession(w, "ui")
  match spaceCallbackHandler(sid, "get-context", "Bearer tok-" + other, "{}") {
    case Ok(_) -> assertTrue(false, "another session's token must be rejected")
    case Err(e) -> assertEqualInt(e.status, 401, "other session's token")
  }
  match spaceCallbackHandler("no-such-" + uid(), "get-context", "Bearer tok-x", "{}") {
    case Ok(_) -> assertTrue(false, "an unknown session must be rejected")
    case Err(e) -> assertEqualInt(e.status, 404, "unknown session")
  }
  assertEqualInt(proposalsOf(w).length, 0, "nothing written")
}

test "agents have no approve, decide or withdraw operation" {
  if not live() {
    return
  }
  val w = world()
  val sid = attachedSession(w, "api")
  val p = callOk(sid, "propose", proposeBody("question", "Open one", ""))
  val ops: slice[String] = ["approve", "decide", "withdraw", "reject", "approve-plan", "decide-proposal", "create-space"]
  var i = 0
  while i < ops.length {
    assertFalse(isSpaceOp(ops[i]), ops[i] + " is not a space op")
    match spaceCallbackHandler(sid, ops[i], "Bearer tok-" + sid, "{\"decision\":\"approved\"}") {
      case Ok(_) -> assertTrue(false, ops[i] + " must not exist")
      case Err(e) -> assertEqualInt(e.status, 404, ops[i] + " is 404")
    }
    i = i + 1
  }
  assertTrue(isSpaceOp("get-context") and isSpaceOp("propose") and isSpaceOp("check-decisions"), "the three ops")
  assertEqual(proposalsOf(w)[0].status, "open", "still open: " + p)
}

test "Test space_get_context shows the area, plan, contract and proposals" {
  if not live() {
    return
  }
  val w = world()
  val sid = attachedSession(w, "billing-api")
  approvedPlan(w, "PLAN-BODY-ONE")
  // A decided contract_change gives contract v1.
  val _ = callOk(sid, "propose", proposeBody("contract_change", "Contract one", "CONTRACT-BODY-ONE"))
  decide(w, proposalsOf(w)[0].id, "approved")
  val _o = callOk(sid, "propose", proposeBody("question", "Still open", ""))
  val ctx = callOk(sid, "get-context", "{}")
  assertTrue(ctx.contains("\"area\":\"billing-api\""), ctx)
  assertTrue(ctx.contains("PLAN-BODY-ONE"), "approved plan: " + ctx)
  assertTrue(ctx.contains("CONTRACT-BODY-ONE"), "current contract: " + ctx)
  assertTrue(ctx.contains("\"contractVersion\":\"1\""), "contract version: " + ctx)
  assertTrue(ctx.contains("Still open"), "open proposal: " + ctx)
  assertTrue(ctx.contains("Contract one"), "decided proposal: " + ctx)
  assertTrue(ctx.contains("\"spaceId\":\"" + w.space + "\""), ctx)
}

test "space_get_context for a space with no plan or contract yet is still ok" {
  if not live() {
    return
  }
  val w = world()
  val sid = attachedSession(w, "planner")
  val ctx = callOk(sid, "get-context", "{}")
  assertTrue(ctx.contains("\"area\":\"planner\""), ctx)
  assertTrue(ctx.contains("\"contractVersion\":\"0\""), "no contract yet: " + ctx)
}

test "Test space_check_decisions returns only decided items after sinceVersion" {
  if not live() {
    return
  }
  val w = world()
  val sid = attachedSession(w, "api")
  // v1 via a decided contract_change
  val _a = callOk(sid, "propose", proposeBody("contract_change", "First", "BODY-V1"))
  decide(w, proposalsOf(w)[0].id, "approved")
  // later: a rejected proposal, a v2 contract, and a proposal left open
  val _b = callOk(sid, "propose", proposeBody("question", "Rejected one", ""))
  val _c = callOk(sid, "propose", proposeBody("contract_change", "Second", "BODY-V2"))
  val _d = callOk(sid, "propose", proposeBody("question", "Left open", ""))
  val ps = proposalsOf(w)
  decide(w, ps[1].id, "rejected")
  decide(w, ps[2].id, "approved")

  val fromZero = callOk(sid, "check-decisions", "{\"sinceVersion\":0}")
  assertTrue(fromZero.contains("BODY-V1") and fromZero.contains("BODY-V2"), "both contracts: " + fromZero)
  assertTrue(fromZero.contains("First") and fromZero.contains("Rejected one") and fromZero.contains("Second"), "all decided: " + fromZero)
  assertFalse(fromZero.contains("Left open"), "an open proposal is not a decision: " + fromZero)

  val afterOne = callOk(sid, "check-decisions", "{\"sinceVersion\":1}")
  assertFalse(afterOne.contains("BODY-V1"), "v1 is not after 1: " + afterOne)
  assertTrue(afterOne.contains("BODY-V2"), "v2 is after 1: " + afterOne)
  assertFalse(afterOne.contains("\"title\":\"First\""), "the decision behind v1 is not new: " + afterOne)
  assertFalse(afterOne.contains("Left open"), afterOne)

  val afterTwo = callOk(sid, "check-decisions", "{\"sinceVersion\":\"2\"}")
  assertFalse(afterTwo.contains("BODY-V"), "nothing after the latest version: " + afterTwo)
  assertTrue(afterTwo.contains("\"contractVersion\":\"2\""), "reports the current version: " + afterTwo)
}

test "space_check_decisions refuses a malformed sinceVersion" {
  if not live() {
    return
  }
  val w = world()
  val sid = attachedSession(w, "api")
  assertTrue(callErr(sid, "check-decisions", "{\"sinceVersion\":\"abc\"}").contains("sinceVersion"), "text")
  assertTrue(callErr(sid, "check-decisions", "{\"sinceVersion\":-1}").contains("sinceVersion"), "negative")
  assertTrue(callErr(sid, "check-decisions", "{\"sinceVersion\":1.5}").contains("sinceVersion"), "fraction")
  assertTrue(callErr(sid, "check-decisions", "{\"sinceVersion\":[1]}").contains("sinceVersion"), "array")
  assertTrue(callErr(sid, "check-decisions", "nope").contains("JSON"), "not JSON")
  // Absent means "everything".
  val _ = callOk(sid, "check-decisions", "{}")
}

test "a session whose owner was removed from the space gets ok=false and writes nothing" {
  if not live() {
    return
  }
  val w = world()
  val sid = attachedSession(w, "api")
  approvedPlan(w, "SECRET-PLAN-BODY")
  val before = callOk(sid, "get-context", "{}")
  assertTrue(before.contains("SECRET-PLAN-BODY"), "member sees the plan")
  // The space owner removes the session owner `a`; the session stays attached.
  match CloudAgents.PgStore.Spaces.removeMember(w.space, w.a, w.ownerSc) {
    case Ok(removed) -> assertTrue(removed, "member removed")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val msg = callErr(sid, "get-context", "{}")
  assertEqual(msg, "session is not in a space", "no leak that the space exists")
  assertFalse(msg.contains("SECRET"), "no data leaked")
  assertEqual(callErr(sid, "propose", proposeBody("question", "After removal", "")), "session is not in a space", "propose")
  assertEqual(callErr(sid, "check-decisions", "{}"), "session is not in a space", "check-decisions")
  assertEqualInt(proposalsOf(w).length, 0, "nothing written after removal")
}

test "a session whose owner is only a viewer may read but not propose" {
  if not live() {
    return
  }
  val w = world()
  // `b` is a viewer; the space owner attaches b's session (the store only needs the caller to be a member).
  val sid = seedSession(CloudAgents.Scope.TenantScope(tenantId = w.org, userId = w.b))
  match CloudAgents.PgStore.Spaces.attachSession(w.space, sid, "docs", w.ownerSc) {
    case Ok(attached) -> assertTrue(attached, "attached")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val ctx = callOk(sid, "get-context", "{}")
  assertTrue(ctx.contains("\"area\":\"docs\""), ctx)
  val _ = callOk(sid, "check-decisions", "{}")
  assertTrue(callErr(sid, "propose", proposeBody("question", "May I?", "")).contains("cannot propose"), "viewer propose")
  assertEqualInt(proposalsOf(w).length, 0, "nothing written")
}

test "a session in another space never sees this space's data" {
  if not live() {
    return
  }
  val w = world()
  val other = world()
  val mine = attachedSession(w, "api")
  val theirs = attachedSession(other, "api")
  approvedPlan(other, "OTHER-SPACE-PLAN")
  val ctx = callOk(mine, "get-context", "{}")
  assertFalse(ctx.contains("OTHER-SPACE-PLAN"), ctx)
  val _ = callOk(theirs, "propose", proposeBody("question", "Theirs", ""))
  assertEqualInt(proposalsOf(w).length, 0, "my space has none of their proposals")
  assertEqualInt(proposalsOf(other).length, 1, "their space has it")
}
