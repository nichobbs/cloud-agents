//! The kill switch's routes, sweep and enforcement points over live Postgres
//! (docs/kill-switch.md): who may freeze and unfreeze what (operator, owner, admin,
//! member, stranger), the audit trail of every attempt, the stop sweep against a
//! fake container stopper (best-effort per session, idempotent, scoped), the status
//! read, and the decisions at the enforcement points that can run offline: the
//! scheduled-job start, the secret request and delivery callbacks, and the start
//! path's refusal. The Docker stop itself is a live check (docs/kill-switch.md).
//! Every test uses its own users, organisations and sessions.
@test_module
package CloudAgents.FreezeHandlersTests

import Std.Core
import Db as LyricDb
import Std.Environment
import Std.Testing
import Std.Uuid
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.Callbacks
import CloudAgents.Db
import CloudAgents.Handlers
import CloudAgents.Freeze
import CloudAgents.FreezeHandlers
import CloudAgents.Jobs
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.PgStore.Freezes
import CloudAgents.PgStore.RunModelTokens
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.SecurityEvents
import CloudAgents.PgStore.Tenancy
import CloudAgents.Repository
import CloudAgents.Scope
import CloudAgents.SecurityEvents
import CloudAgents.SessionStore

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
  println("SKIP: kill switch handler tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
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
  val u = "t-fz-" + tag + "-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return u
}

func newOrg(ownerId: in String): String {
  return match CloudAgents.PgStore.Orgs.createNativeOrg(ownerId, "fz-" + uid().substring(0, 8)) {
    case Ok(o) -> o.id
    case Err(f) -> panic("createNativeOrg failed: " + CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
}

func addMember(orgId: in String, userId: in String, role: in String): Unit {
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

func actAs(userId: in String, tenantId: in String, mechanism: in String): Unit {
  CloudAgents.Auth.setCurrentUserId(userId)
  CloudAgents.Auth.setCurrentTenantId(tenantId)
  CloudAgents.Auth.setCurrentMechanism(mechanism)
}

func actAsOperator(): Unit {
  actAs(CloudAgents.Auth.operatorUserId(), "", "operator_token")
}

/// A fake container world: every stop succeeds except the container named `failOn`.
pub record FakeStopper {
  pub failOn: String
}

impl ContainerStopper for FakeStopper {
  func stopContainer(containerId: in String): Result[Unit, String] {
    if containerId == self.failOn {
      return Err(error = "docker refused")
    }
    return Ok(value = ())
  }
}

func req(kind: in String, tenantId: in String, userId: in String): FreezeRequest {
  return FreezeRequest(scopeKind = kind, tenantId = tenantId, userId = userId, reason = "incident")
}

func freezeOk(r: in FreezeRequest): String {
  return match CloudAgents.FreezeHandlers.freezeHandler(r, FakeStopper(failOn = "")) {
    case Ok(body) -> body
    case Err(e) -> panic("freeze refused: " + e.message)
  }
}

func freezeCode(r: in FreezeRequest): Int {
  return match CloudAgents.FreezeHandlers.freezeHandler(r, FakeStopper(failOn = "")) {
    case Ok(_) -> 200
    case Err(e) -> e.status
  }
}

func unfreezeCode(r: in FreezeRequest): Int {
  return match CloudAgents.FreezeHandlers.unfreezeHandler(r) {
    case Ok(_) -> 200
    case Err(e) -> e.status
  }
}

func open(tenantId: in String, userId: in String): Bool {
  return CloudAgents.PgStore.Freezes.gate(tenantId, userId).allowed
}

func eventsFor(actor: in String, action: in String): slice[CloudAgents.PgStore.SecurityEvents.StoredEvent] {
  return match CloudAgents.PgStore.SecurityEvents.listEvents(
    VisOperator(tenantFilter = ""),
    EventFilter(action = action, outcome = "", actor = actor, before = "", limit = 50)
  ) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func session(sc: in CloudAgents.Pg.TenantScope, id: in String): Unit {
  val s = makeAgentSession(
    sessionId = id, repoUrl = "https://github.com/acme/" + id, branch = "main", containerId = "",
    harness = "claude", model = "m1", nativeSessionId = id
  )
  match CloudAgents.SessionStore.addSession(s, sc) {
    case Ok(_) -> ()
    case Err(e) -> panic("addSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func runWith(sc: in CloudAgents.Pg.TenantScope, id: in String, container: in String): Unit {
  session(sc, id)
  match CloudAgents.SessionStore.tryBeginRun(id, sc) {
    case Ok(true) -> ()
    case _ -> panic("could not claim " + id)
  }
  if container.length > 0 {
    match CloudAgents.SessionStore.updateSessionContainerFor(id, sc, container) {
      case Ok(_) -> ()
      case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
    }
  }
}

func token(sc: in CloudAgents.Pg.TenantScope, id: in String): String {
  return match CloudAgents.SessionStore.mintCallbackToken(id, sc) {
    case Ok(t) -> t
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func tokenLive(id: in String, t: in String): Bool {
  return match CloudAgents.SessionStore.callbackTokenHashForSession(id) {
    case Ok(Some(h)) -> authorizeCallback("Bearer " + t, h)
    case _ -> false
  }
}

func cancelled(sc: in CloudAgents.Pg.TenantScope, id: in String): Bool {
  return match CloudAgents.SessionStore.cancelRequested(id, sc) {
    case Ok(b) -> b
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func runStatus(sc: in CloudAgents.Pg.TenantScope, id: in String): String {
  return match CloudAgents.Repository.listRuns(id, sc) {
    case Ok(runs) -> if runs.length > 0 { runs[0].status } else { "<none>" }
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func record(sc: in CloudAgents.Pg.TenantScope, id: in String): Unit {
  match CloudAgents.Repository.recordRunStart(id, sc, "p", "claude", "m1") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

// ─── The request body ────────────────────────────────────────────────────────
test "parseFreezeRequest reads the wire form and never throws" {
  match parseFreezeRequest("{\"scope\":\"tenant\",\"tenantId\":\"org-1\",\"reason\":\"x\"}") {
    case Ok(r) -> {
      assertEqual(r.scopeKind, "tenant", "scope")
      assertEqual(r.tenantId, "org-1", "tenant")
      assertEqual(r.userId, "", "an absent field is empty")
    }
    case Err(m) -> assertTrue(false, "must parse: " + m)
  }
  assertTrue(parseFailed("not json at all"), "invalid JSON")
  assertTrue(parseFailed("[1,2]"), "not an object")
  assertTrue(parseFailed("{}"), "scope required")
  assertTrue(parseFailed("{\"scope\":5}"), "scope must be a string")
  assertTrue(parseFailed("{\"scope\":\"tenant\",\"tenantId\":7}"), "tenantId must be a string")
  assertTrue(parseFailed(""), "empty body")
}

func parseFailed(body: in String): Bool {
  return match parseFreezeRequest(body) {
    case Ok(_) -> false
    case Err(_) -> true
  }
}

// ─── Who may freeze what ─────────────────────────────────────────────────────
test "the operator freezes and unfreezes a tenant; the sweep runs and the attempt is audited" {
  if not live() {
    return
  }
  val owner = newUser("op-owner")
  val org = newOrg(owner)
  actAsOperator()
  val body = freezeOk(req("tenant", org, ""))
  assertTrue(body.contains("\"frozen\":true"), "frozen: " + body)
  assertTrue(body.contains("\"alreadyFrozen\":false"), "first time")
  assertFalse(open(org, owner), "the organisation is frozen")
  assertTrue(freezeOk(req("tenant", org, "")).contains("\"alreadyFrozen\":true"), "freezing twice is safe")
  assertEqualInt(unfreezeCode(req("tenant", org, "")), 200, "the operator lifts it")
  assertTrue(open(org, owner), "open again")
  val frozen = eventsFor("operator", "freeze")
  var seen = false
  for e in frozen {
    if e.target == "tenant:" + org and e.outcome == "success" and e.tenantId == org {
      seen = true
    }
  }
  assertTrue(seen, "a successful freeze is recorded against the organisation")
  var lifted = false
  for e in eventsFor("operator", "unfreeze") {
    if e.target == "tenant:" + org and e.outcome == "success" {
      lifted = true
    }
  }
  assertTrue(lifted, "the unfreeze is recorded")
}

test "an organisation owner freezes their own organisation, defaulting to the active one" {
  if not live() {
    return
  }
  val owner = newUser("own")
  val org = newOrg(owner)
  actAs(owner, org, "github_oauth")
  val body = freezeOk(req("tenant", "", ""))
  assertTrue(body.contains("\"tenantId\":\"" + org + "\""), "the active organisation was used: " + body)
  assertFalse(open(org, owner), "frozen")
  assertTrue(open("personal:" + owner, owner), "their personal tenant is not touched")
  assertEqualInt(unfreezeCode(req("tenant", "", "")), 403, "a frozen owner cannot lift a freeze that covers them")
  actAsOperator()
  assertEqualInt(unfreezeCode(req("tenant", org, "")), 200, "the operator lifts it")
  assertTrue(open(org, owner), "open again")
}

test "an admin may freeze a member but not an owner; a member may freeze nothing" {
  if not live() {
    return
  }
  val owner = newUser("o")
  val admin = newUser("a")
  val member = newUser("m")
  val org = newOrg(owner)
  addMember(org, admin, "admin")
  addMember(org, member, "member")
  actAs(admin, org, "github_oauth")
  assertEqualInt(freezeCode(req("user", "", member)), 200, "an admin freezes a member")
  assertFalse(open(org, member), "the member is frozen")
  assertTrue(open(org, admin), "the admin is not")
  assertTrue(open(org, owner), "the owner is not")
  assertEqualInt(freezeCode(req("user", "", owner)), 403, "an admin cannot freeze an owner")
  assertEqualInt(unfreezeCode(req("user", "", member)), 200, "the admin lifts the member's freeze")
  actAs(member, org, "github_oauth")
  assertEqualInt(freezeCode(req("tenant", "", "")), 403, "a member cannot freeze the organisation")
  assertEqualInt(unfreezeCode(req("tenant", "", "")), 403, "or unfreeze it")
  assertTrue(open(org, member), "and nothing changed")
  var refused = false
  for e in eventsFor(member, "freeze") {
    if e.outcome == "failure" and e.reason == "not_allowed" and e.tenantId == org {
      refused = true
    }
  }
  assertTrue(refused, "the refused attempt is recorded, under the organisation the member belongs to")
}

test "a user freeze needs an active member of the organisation" {
  if not live() {
    return
  }
  val owner = newUser("uo")
  val outsider = newUser("out")
  val org = newOrg(owner)
  actAs(owner, org, "github_oauth")
  assertEqualInt(freezeCode(req("user", "", outsider)), 403, "a user who is not a member")
  assertTrue(open(org, outsider), "nothing was frozen")
}

test "nobody but the operator may freeze everything, another organisation, or a user in every tenant" {
  if not live() {
    return
  }
  val owner = newUser("po")
  val other = newUser("po2")
  val org = newOrg(owner)
  val otherOrg = newOrg(other)
  actAs(owner, org, "github_oauth")
  assertEqualInt(freezeCode(req("global", "", "")), 403, "global")
  assertEqualInt(freezeCode(req("tenant", otherOrg, "")), 403, "another organisation")
  assertEqualInt(freezeCode(FreezeRequest(scopeKind = "user", tenantId = otherOrg, userId = other, reason = "")), 403, "a user of another organisation")
  assertTrue(open(otherOrg, other), "the other organisation is untouched")
  assertTrue(open(org, owner), "and so is this one")
}

test "a stranger learns nothing, and their attempt is filed under no organisation" {
  if not live() {
    return
  }
  val owner = newUser("so")
  val stranger = newUser("st")
  val org = newOrg(owner)
  actAs(stranger, org, "github_oauth")
  assertEqualInt(freezeCode(req("tenant", "", "")), 404, "not found, as the organisation routes answer")
  assertTrue(open(org, owner), "nothing frozen")
  for e in eventsFor(stranger, "freeze") {
    assertEqual(e.tenantId, "", "a stranger's attempt is never written into the organisation's trail")
  }
}

test "a freeze the operator placed cannot be lifted by an owner" {
  if not live() {
    return
  }
  val owner = newUser("lo")
  val org = newOrg(owner)
  actAsOperator()
  freezeOk(req("tenant", org, ""))
  actAs(owner, org, "github_oauth")
  assertEqualInt(unfreezeCode(req("tenant", "", "")), 403, "the owner cannot lift it")
  assertFalse(open(org, owner), "still frozen")
  actAsOperator()
  assertEqualInt(unfreezeCode(req("tenant", org, "")), 200, "the operator can")
  assertTrue(open(org, owner), "open")
}

test "a malformed scope is a 400, an unfreeze with nothing to lift is a no-op" {
  if not live() {
    return
  }
  actAsOperator()
  assertEqualInt(freezeCode(req("galaxy", "", "")), 400, "unknown scope")
  assertEqualInt(freezeCode(req("tenant", "", "")), 400, "the operator must name the tenant")
  assertEqualInt(freezeCode(req("global", "x", "")), 400, "global names no tenant")
  val org = "org-" + uid()
  match CloudAgents.FreezeHandlers.unfreezeHandler(req("tenant", org, "")) {
    case Ok(b) -> assertTrue(b.contains("\"unfrozen\":false"), "nothing to lift: " + b)
    case Err(e) -> assertTrue(false, "must succeed: " + e.message)
  }
}

// ─── The status read ─────────────────────────────────────────────────────────
test "the status read tells a member they are frozen and shows detail only to those who manage it" {
  if not live() {
    return
  }
  val owner = newUser("sto")
  val member = newUser("stm")
  val org = newOrg(owner)
  addMember(org, member, "member")
  actAs(owner, org, "github_oauth")
  freezeOk(req("tenant", "", ""))
  val asOwner = match CloudAgents.FreezeHandlers.statusHandler() {
    case Ok(b) -> b
    case Err(e) -> panic(e.message)
  }
  assertTrue(asOwner.contains("\"frozen\":true"), "frozen: " + asOwner)
  assertTrue(asOwner.contains("\"canManage\":true"), "the owner can manage")
  assertTrue(asOwner.contains("\"reason\":\"incident\""), "the owner sees the reason")
  actAs(member, org, "github_oauth")
  val asMember = match CloudAgents.FreezeHandlers.statusHandler() {
    case Ok(b) -> b
    case Err(e) -> panic(e.message)
  }
  assertTrue(asMember.contains("\"frozen\":true"), "a member is told they are frozen")
  assertTrue(asMember.contains("\"canManage\":false"), "but cannot manage")
  assertFalse(asMember.contains("incident"), "and sees no detail")
  assertTrue(asMember.contains("\"freezes\":[]"), "an empty list")
  actAs(owner, org, "github_oauth")
  val _ = unfreezeCode(req("tenant", "", ""))
}

// ─── The sweep ───────────────────────────────────────────────────────────────
test "the sweep cancels and stops what runs in scope, best-effort per session, and leaves other tenants alone" {
  if not live() {
    return
  }
  val a = CloudAgents.Pg.personalScope(newUser("sw-a"))
  val b = CloudAgents.Pg.personalScope(newUser("sw-b"))
  val ok = "sw-ok-" + uid()
  val bad = "sw-bad-" + uid()
  val starting = "sw-start-" + uid()
  val idle = "sw-idle-" + uid()
  val other = "sw-other-" + uid()
  runWith(a, ok, "ctr-ok-" + uid())
  val badContainer = "ctr-bad-" + uid()
  runWith(a, bad, badContainer)
  runWith(a, starting, "")
  session(a, idle)
  runWith(b, other, "ctr-other-" + uid())
  record(a, ok)
  record(a, starting)
  val tOk = token(a, ok)
  val tBad = token(a, bad)
  val tOther = token(b, other)
  val key = match validateKey("tenant", a.tenantId, "") {
    case Ok(k) -> k
    case Err(e) -> panic(e)
  }
  val r = CloudAgents.FreezeHandlers.sweep(key, FakeStopper(failOn = badContainer))
  assertEqualInt(r.summary.stopped, 1, "one container stopped")
  assertEqualInt(r.summary.failed, 1, "one could not be stopped")
  assertEqualInt(r.summary.noContainer, 1, "one had no container yet")
  assertEqualInt(r.summary.listed, 3, "the idle session and the other tenant are not listed")
  assertEqual(r.listError, "", "no listing error")
  assertTrue(cancelled(a, ok), "stopped session: cancel marker set")
  assertTrue(cancelled(a, bad), "the session whose stop failed is still marked cancelled")
  assertTrue(cancelled(a, starting), "a run with no container is marked, so its start path refuses it")
  assertFalse(cancelled(a, idle), "an idle session is untouched")
  assertFalse(cancelled(b, other), "another tenant's run is untouched")
  assertFalse(tokenLive(ok, tOk), "callback tokens in scope are dead")
  assertFalse(tokenLive(bad, tBad), "including the one whose container would not stop")
  assertTrue(tokenLive(other, tOther), "another tenant's token still works")
  assertEqual(runStatus(a, ok), "cancelled", "the stopped run's history says cancelled")
  assertEqual(runStatus(a, starting), "cancelled", "so does the run that never got a container")
  val again = CloudAgents.FreezeHandlers.sweep(key, FakeStopper(failOn = badContainer))
  assertEqualInt(again.summary.listed, 3, "a second sweep sees the same sessions (their handlers have not ended them here)")
  assertEqualInt(again.summary.failed, 1, "and retries the one that failed")
}

test "a freeze is recorded even when every container fails to stop" {
  if not live() {
    return
  }
  val owner = newUser("fail")
  val org = newOrg(owner)
  val sc = CloudAgents.Scope.TenantScope(tenantId = org, userId = owner)
  val c = "ctr-" + uid()
  runWith(sc, "sw-f-" + uid(), c)
  actAs(owner, org, "github_oauth")
  val body = match CloudAgents.FreezeHandlers.freezeHandler(req("tenant", "", ""), FakeStopper(failOn = c)) {
    case Ok(b) -> b
    case Err(e) -> panic(e.message)
  }
  assertTrue(body.contains("\"failed\":1"), "the failure is reported: " + body)
  assertFalse(open(org, owner), "yet the organisation is frozen")
  val _ = unfreezeCode(req("tenant", "", ""))
}

// ─── Enforcement points ──────────────────────────────────────────────────────
test "the start path refuses a frozen tenant and a cancelled run, and allows neither otherwise" {
  if not live() {
    return
  }
  val sc = CloudAgents.Pg.personalScope(newUser("start"))
  val id = "st-" + uid()
  runWith(sc, id, "")
  assertEqual(CloudAgents.PgStore.Freezes.startRefusal(id, sc), "", "a fresh run may start")
  assertEqual(CloudAgents.PgStore.Freezes.startRefusalFor(id), "", "also by id")
  match CloudAgents.SessionStore.requestCancel(id, sc) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(CloudAgents.PgStore.Freezes.startRefusal(id, sc).contains("cancelled"), "a cancel before the container exists refuses the start")
  assertTrue(CloudAgents.PgStore.Freezes.startRefusalFor(id).contains("cancelled"), "also by id")
  val id2 = "st2-" + uid()
  runWith(sc, id2, "")
  val k = match validateKey("tenant", sc.tenantId, "") {
    case Ok(v) -> v
    case Err(e) -> panic(e)
  }
  match CloudAgents.PgStore.Freezes.setFreeze(k, "tester", "owner", "t") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(CloudAgents.PgStore.Freezes.startRefusal(id2, sc).startsWith("frozen:"), "a frozen tenant refuses")
  assertTrue(CloudAgents.PgStore.Freezes.startRefusalFor(id2).startsWith("frozen:"), "also by id")
  assertTrue(CloudAgents.PgStore.Freezes.startRefusalFor("no-such-" + uid()).contains("refusing"), "an unknown session is refused, not allowed")
  match CloudAgents.PgStore.Freezes.clearFreeze(k, "tester", "operator") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(CloudAgents.PgStore.Freezes.startRefusal(id2, sc), "", "allowed again after the unfreeze")
}

test "a scheduled job in a frozen tenant is skipped, not run" {
  if not live() {
    return
  }
  val sc = CloudAgents.Pg.personalScope(newUser("job"))
  val k = match validateKey("tenant", sc.tenantId, "") {
    case Ok(v) -> v
    case Err(e) -> panic(e)
  }
  match CloudAgents.PgStore.Freezes.setFreeze(k, "tester", "owner", "t") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  defer {
    val _ = CloudAgents.PgStore.Freezes.clearFreeze(k, "tester", "operator")
  }
  val job = CloudAgents.Repository.ScheduledJob(
    id = "job-" + uid(), userId = sc.userId, name = "n", prompt = "p", profileId = "", repoUrl = "https://github.com/a/b",
    branch = "main", harness = "claude", model = "m", runAt = "", intervalSeconds = "60", nextRunAt = "", lastRunAt = "",
    sessionId = "", status = "active", createdAt = ""
  )
  val claim = CloudAgents.Repository.ClaimedJob(tenantScope = sc, job = job, claimedAt = "", claimedNextRunAt = "", claimedStatus = "active")
  match CloudAgents.Jobs.runOneJob(claim) {
    case JobSkipped(reason) -> assertTrue(reason.startsWith("frozen:"), "skipped with the kill-switch reason: " + reason)
    case JobSucceeded -> assertTrue(false, "a frozen tenant's job must not run")
    case JobFailed(m) -> assertTrue(false, "must be skipped, not failed: " + m)
  }
}

test "a secret request is refused while frozen, audited, and works again after the unfreeze" {
  if not live() {
    return
  }
  val sc = CloudAgents.Pg.personalScope(newUser("sec"))
  val id = "sec-" + uid()
  runWith(sc, id, "ctr-" + uid())
  val t = token(sc, id)
  val k = match validateKey("tenant", sc.tenantId, "") {
    case Ok(v) -> v
    case Err(e) -> panic(e)
  }
  match CloudAgents.PgStore.Freezes.setFreeze(k, "tester", "owner", "t") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val asked = CloudAgents.Callbacks.CreateSecretRequestRequest(name = "SOME_KEY", reason = "need it")
  match CloudAgents.Callbacks.createSecretRequestHandler(id, "Bearer " + t, asked) {
    case Ok(_) -> assertTrue(false, "a frozen tenant must get no secret request")
    case Err(e) -> {
      assertEqualInt(e.status, 403, "forbidden")
      assertTrue(e.message.startsWith("frozen:"), "names the kill switch: " + e.message)
    }
  }
  var recorded = false
  for e in eventsFor(sc.userId, "secret_delivery") {
    if e.outcome == "failure" and e.reason == "frozen" and e.target.contains("credential:SOME_KEY") {
      recorded = true
    }
  }
  assertTrue(recorded, "the refusal is a failed secret_delivery event naming the credential, never a value")
  val sr = match CloudAgents.Repository.createSecretRequest(id, sc, "SOME_KEY", "r") {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.Callbacks.getSecretRequestHandler(id, sr.id, "Bearer " + t) {
    case Ok(_) -> assertTrue(false, "delivery must be refused while frozen")
    case Err(e) -> assertEqualInt(e.status, 403, "delivery refused with 403")
  }
  match CloudAgents.PgStore.Freezes.clearFreeze(k, "tester", "operator") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.Callbacks.getSecretRequestHandler(id, sr.id, "Bearer " + t) {
    case Ok(d) -> assertEqual(d.status, "pending", "after the unfreeze the request is simply still pending")
    case Err(e) -> assertTrue(false, "must work after the unfreeze: " + e.message)
  }
}

// ─── Role-ranked lifting, frozen callers, tenant-wide freezes ────────────────
test "a frozen owner or admin cannot lift their own freeze, and an admin cannot lift an owner's" {
  if not live() {
    return
  }
  val owner = newUser("rk-o")
  val admin = newUser("rk-a")
  val member = newUser("rk-m")
  val org = newOrg(owner)
  addMember(org, admin, "admin")
  addMember(org, member, "member")
  actAs(owner, org, "github_oauth")
  assertEqualInt(freezeCode(req("user", "", admin)), 200, "an owner freezes the admin")
  actAs(admin, org, "github_oauth")
  assertFalse(open(org, admin), "the admin is frozen")
  assertEqualInt(unfreezeCode(req("user", "", admin)), 403, "a frozen admin cannot lift their own freeze")
  assertFalse(open(org, admin), "still frozen")
  actAs(owner, org, "github_oauth")
  assertEqualInt(freezeCode(req("user", "", member)), 200, "an owner freezes a member")
  actAs(admin, org, "github_oauth")
  assertEqualInt(unfreezeCode(req("user", "", member)), 403, "and even if the admin were not frozen, an owner's freeze is not theirs to lift")
  actAs(owner, org, "github_oauth")
  assertEqualInt(unfreezeCode(req("user", "", member)), 200, "the owner lifts it")
  assertEqualInt(unfreezeCode(req("user", "", admin)), 200, "and the admin's")
  assertTrue(open(org, admin), "the admin is free again")
}

test "an admin cannot freeze or unfreeze the whole organisation, but an owner can; a frozen owner cannot lift it" {
  if not live() {
    return
  }
  val owner = newUser("tw-o")
  val admin = newUser("tw-a")
  val org = newOrg(owner)
  addMember(org, admin, "admin")
  actAs(admin, org, "github_oauth")
  assertEqualInt(freezeCode(req("tenant", "", "")), 403, "an admin may not freeze the organisation")
  assertTrue(open(org, owner), "the owners' runs are not killed by an admin")
  actAs(owner, org, "github_oauth")
  assertEqualInt(freezeCode(req("tenant", "", "")), 200, "an owner may")
  assertEqualInt(unfreezeCode(req("tenant", "", "")), 403, "but a frozen owner cannot lift a freeze that covers them")
  actAsOperator()
  assertEqualInt(unfreezeCode(req("tenant", org, "")), 200, "the operator does")
  assertTrue(open(org, owner), "open again")
}

test "refusal events are capped per actor, so one looping account cannot blind everyone else" {
  if not live() {
    return
  }
  val owner = newUser("cap-o")
  val looper = newUser("cap-l")
  val other = newUser("cap-x")
  val org = newOrg(owner)
  addMember(org, looper, "member")
  addMember(org, other, "member")
  actAs(looper, org, "github_oauth")
  var i = 0
  while i < 14 {
    val _ = freezeCode(req("tenant", "", ""))
    i = i + 1
  }
  var rows = 0
  for e in eventsFor(looper, "freeze") {
    if e.outcome == "failure" {
      rows = rows + 1
    }
  }
  assertTrue(rows <= CloudAgents.FreezeHandlers.refusalRowsPerActorPerMinute, "at most the per-actor cap of rows: " + toString(rows))
  assertTrue(rows >= 1, "but the first refusals are recorded")
  actAs(other, org, "github_oauth")
  val _ = freezeCode(req("tenant", "", ""))
  var otherRows = 0
  for e in eventsFor(other, "freeze") {
    if e.outcome == "failure" {
      otherRows = otherRows + 1
    }
  }
  assertEqualInt(otherRows, 1, "another account's refusal is still recorded")
}

test "isOperatorRequest needs the operator mechanism AND the operator identity" {
  CloudAgents.Auth.setCurrentUserId(CloudAgents.Auth.operatorUserId())
  CloudAgents.Auth.setCurrentMechanism("github_oauth")
  assertFalse(CloudAgents.SecurityEvents.isOperatorRequest(), "the operator's user id under another mechanism is not the operator")
  CloudAgents.Auth.setCurrentMechanism("open_mode")
  assertFalse(CloudAgents.SecurityEvents.isOperatorRequest(), "open mode is not the operator token")
  CloudAgents.Auth.setCurrentMechanism("operator_token")
  assertTrue(CloudAgents.SecurityEvents.isOperatorRequest(), "the operator token with the operator identity is")
  CloudAgents.Auth.setCurrentUserId("someone-else")
  assertFalse(CloudAgents.SecurityEvents.isOperatorRequest(), "the operator mechanism with another identity is not")
}

// ─── The sweep on organisation sessions, paging and unknown containers ──────
test "an organisation session's container id is recorded in its own tenant and the sweep stops it" {
  if not live() {
    return
  }
  val owner = newUser("orgc")
  val org = newOrg(owner)
  val sc = CloudAgents.Scope.TenantScope(tenantId = org, userId = owner)
  val id = "orgc-" + uid()
  runWith(sc, id, "")
  // What the runner used to do: update through the owner's PERSONAL scope.
  match CloudAgents.SessionStore.updateSessionContainerFor(id, CloudAgents.Pg.personalScope(owner), "ctr-wrong-scope") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(containerOf(sc, id), "", "a personal-scope update matches no row of an organisation session")
  // What the runner does now: the scope on the session's route.
  val route = match CloudAgents.SessionStore.sessionRouteScope(id) {
    case Ok(Some(r)) -> r
    case _ -> panic("the session has a route")
  }
  assertEqual(route.tenantId, org, "the route names the organisation")
  match CloudAgents.SessionStore.updateSessionContainerFor(id, route, "ctr-org-" + id) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(containerOf(sc, id), "ctr-org-" + id, "recorded through the route's scope")
  val key = match validateKey("tenant", org, "") {
    case Ok(k) -> k
    case Err(e) -> panic(e)
  }
  val stopped = CloudAgents.FreezeHandlers.sweep(key, FakeStopper(failOn = ""))
  assertEqualInt(stopped.summary.stopped, 1, "the organisation's container is found and stopped")
  assertEqualInt(stopped.summary.noContainer, 0, "not mistaken for a run with no container")
  val failing = CloudAgents.FreezeHandlers.sweep(key, FakeStopper(failOn = "ctr-org-" + id))
  assertEqualInt(failing.summary.failed, 1, "and a failure to stop it is a failure, not a quiet cancel")
}

func containerOf(sc: in CloudAgents.Pg.TenantScope, id: in String): String {
  return match CloudAgents.SessionStore.getSession(id, sc) {
    case Ok(Some(s)) -> s.containerId
    case _ -> "<none>"
  }
}

func ageSession(sc: in CloudAgents.Pg.TenantScope, id: in String, interval: in String): Unit {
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
  match CloudAgents.Pg.execIn(tx, "UPDATE sessions SET last_message_at = now() - @p1::interval WHERE id = @p0", [id, interval]) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  match CloudAgents.Pg.commitUnit(tx) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
}

test "a session running long with no container on record is reported unknown, not stopped or cancelled" {
  if not live() {
    return
  }
  val sc = CloudAgents.Pg.personalScope(newUser("unk"))
  val lost = "unk-lost-" + uid()
  val young = "unk-young-" + uid()
  runWith(sc, lost, "")
  runWith(sc, young, "")
  record(sc, lost)
  record(sc, young)
  ageSession(sc, lost, "1 hour")
  val key = match validateKey("tenant", sc.tenantId, "") {
    case Ok(k) -> k
    case Err(e) -> panic(e)
  }
  val r = CloudAgents.FreezeHandlers.sweep(key, FakeStopper(failOn = ""))
  assertEqualInt(r.summary.unknown, 1, "the long-running one with no container is unknown")
  assertEqualInt(r.summary.noContainer, 1, "the young one is mid-start")
  assertEqualInt(r.summary.stopped, 0, "nothing was stopped")
  assertTrue(r.unknownSessions.length.toInt() == 1 and r.unknownSessions[0] == lost, "the unknown session is named")
  assertEqual(runStatus(sc, lost), "running", "its history is NOT claimed cancelled")
  assertTrue(cancelled(sc, lost), "but its cancel marker is set, so it cannot start a container")
  assertEqual(runStatus(sc, young), "cancelled", "the mid-start one is cancelled")
}

test "the sweep pages: a capped call reports truncated and the next call reaches the rest" {
  if not live() {
    return
  }
  val sc = CloudAgents.Pg.personalScope(newUser("page"))
  val a = "pg-a-" + uid()
  val b = "pg-b-" + uid()
  val c = "pg-c-" + uid()
  runWith(sc, a, "ctr-" + uid())
  runWith(sc, b, "ctr-" + uid())
  runWith(sc, c, "ctr-" + uid())
  val key = match validateKey("tenant", sc.tenantId, "") {
    case Ok(k) -> k
    case Err(e) -> panic(e)
  }
  val first = CloudAgents.FreezeHandlers.sweepWith(key, FakeStopper(failOn = ""), 2, CloudAgents.Freeze.stopBudgetMs)
  assertEqualInt(first.summary.listed, 2, "a cap of two handles two")
  assertTrue(first.truncated, "and says something was left")
  val second = CloudAgents.FreezeHandlers.sweepWith(key, FakeStopper(failOn = ""), 2, CloudAgents.Freeze.stopBudgetMs)
  assertTrue(cancelled(sc, a) and cancelled(sc, b) and cancelled(sc, c), "two calls reach all three: the unhandled one sorts first")
  assertTrue(second.truncated, "still three matches for a cap of two")
  val all = CloudAgents.FreezeHandlers.sweepWith(key, FakeStopper(failOn = ""), 3, CloudAgents.Freeze.stopBudgetMs)
  assertFalse(all.truncated, "a cap that fits everything is not truncated")
  assertEqualInt(all.summary.listed, 3, "and handles all three")
}

/// Put a session the freeze lists as WARM (idle, container kept) without running it.
func makeWarm(sc: in CloudAgents.Pg.TenantScope, id: in String): Unit {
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
  match CloudAgents.Pg.execIn(tx, "UPDATE sessions SET status = 'WARM' WHERE id = @p0", [id]) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  match CloudAgents.Pg.commitUnit(tx) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
}

test "repeated sweeps make progress past more WARM sessions than the cap (#1365)" {
  if not live() {
    return
  }
  val sc = CloudAgents.Pg.personalScope(newUser("warmpg"))
  val sfx = uid()
  // WARM ids sort before the RUNNING ones, so a sweep that cannot mark a WARM
  // session handled would re-list the same three forever and never reach the rest.
  val warm = ["a-warm1-" + sfx, "a-warm2-" + sfx, "a-warm3-" + sfx]
  val running = ["z-run1-" + sfx, "z-run2-" + sfx]
  for w in warm {
    runWith(sc, w, "ctr-" + uid())
    makeWarm(sc, w)
  }
  for r in running {
    runWith(sc, r, "ctr-" + uid())
  }
  val key = match validateKey("tenant", sc.tenantId, "") {
    case Ok(k) -> k
    case Err(e) -> panic(e)
  }
  // Five matches, a cap of two: three calls must reach every one of them.
  val s1 = CloudAgents.FreezeHandlers.sweepWith(key, FakeStopper(failOn = ""), 2, CloudAgents.Freeze.stopBudgetMs)
  val s2 = CloudAgents.FreezeHandlers.sweepWith(key, FakeStopper(failOn = ""), 2, CloudAgents.Freeze.stopBudgetMs)
  val s3 = CloudAgents.FreezeHandlers.sweepWith(key, FakeStopper(failOn = ""), 2, CloudAgents.Freeze.stopBudgetMs)
  assertTrue(s1.truncated and s2.truncated, "five matches for a cap of two stay truncated")
  assertEqualInt(s3.summary.listed, 2, "the third call still lists a full page")
  for r in running {
    assertTrue(cancelled(sc, r), "a RUNNING session behind the WARM ones is reached")
  }
  for w in warm {
    assertTrue(cancelled(sc, w), "a WARM session is marked handled too")
  }
}

test "a sweep out of time budget skips the rest and says so" {
  if not live() {
    return
  }
  val sc = CloudAgents.Pg.personalScope(newUser("budget"))
  runWith(sc, "bd-" + uid(), "ctr-" + uid())
  val key = match validateKey("tenant", sc.tenantId, "") {
    case Ok(k) -> k
    case Err(e) -> panic(e)
  }
  val r = CloudAgents.FreezeHandlers.sweepWith(key, FakeStopper(failOn = ""), 10, (-1).toLong())
  assertEqualInt(r.summary.skipped, 1, "skipped, not stopped")
  assertEqualInt(r.summary.stopped, 0, "nothing stopped")
}

// ─── Enforcement and cancel, from the real handlers ──────────────────────────
test "a secret delivery poll is refused while frozen even when the request cannot be read" {
  if not live() {
    return
  }
  val sc = CloudAgents.Pg.personalScope(newUser("sec2"))
  val id = "sec2-" + uid()
  runWith(sc, id, "ctr-" + uid())
  val t = token(sc, id)
  val k = match validateKey("tenant", sc.tenantId, "") {
    case Ok(v) -> v
    case Err(e) -> panic(e)
  }
  match CloudAgents.PgStore.Freezes.setFreeze(k, "tester", "owner", "t") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  defer {
    val _ = CloudAgents.PgStore.Freezes.clearFreeze(k, "tester", "operator")
  }
  match CloudAgents.Callbacks.getSecretRequestHandler(id, "no-such-request-" + uid(), "Bearer " + t) {
    case Ok(_) -> assertTrue(false, "must not deliver")
    case Err(e) -> assertEqualInt(e.status, 403, "403 from the gate, not a 404 from the missing request")
  }
}

test "cancelling a run before its container exists marks it, clears its token and cancels its history" {
  if not live() {
    return
  }
  val owner = newUser("cx")
  val sc = CloudAgents.Pg.personalScope(owner)
  val id = "cx-" + uid()
  runWith(sc, id, "")
  record(sc, id)
  val t = token(sc, id)
  actAs(owner, sc.tenantId, "github_oauth")
  match CloudAgents.Handlers.cancelRun(id) {
    case Ok(_) -> assertTrue(true, "cancel works with no container")
    case Err(e) -> assertTrue(false, "cancel refused: " + e.message)
  }
  assertTrue(cancelled(sc, id), "the cancel marker is set")
  assertFalse(tokenLive(id, t), "the callback token is dead")
  assertEqual(runStatus(sc, id), "cancelled", "the run history says cancelled")
  assertTrue(CloudAgents.PgStore.Freezes.startRefusal(id, sc).contains("cancelled"), "and the start path refuses to start it")
}

test "cancelling a run also revokes its model proxy token" {
  if not live() {
    return
  }
  val owner = newUser("cm")
  val sc = CloudAgents.Pg.personalScope(owner)
  val id = "cm-" + uid()
  runWith(sc, id, "")
  record(sc, id)
  val minted = match CloudAgents.PgStore.RunModelTokens.mint(sc.tenantId, id, 1, owner, "claude", "anthropic", ["ANTHROPIC_API_KEY"]) {
    case Ok(m) -> m
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(minted.refusal, "", "minted")
  actAs(owner, sc.tenantId, "github_oauth")
  match CloudAgents.Handlers.cancelRun(id) {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "cancel refused: " + e.message)
  }
  val info = match CloudAgents.PgStore.RunModelTokens.lookup(minted.token) {
    case Ok(Some(i)) -> i
    case _ -> panic("the token exists")
  }
  assertEqual(info.state, "revoked", "the model token is dead")
  assertEqual(info.revokedReason, "cancel", "with the cancel reason")
}
