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
import CloudAgents.Repository
import CloudAgents.Scope
import CloudAgents.Ledger.Service
import CloudAgents.LedgerHandlers
import CloudAgents.PgStore.Ledger as LedgerPg
import CloudAgents.Ledger.Model
import CloudAgents.Spaces.Model
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.Spaces
import CloudAgents.PgStore.Tenancy
import CloudAgents.SessionStore
import CloudAgents.Spaces
import CloudAgents.Handlers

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

// ── Part 2: plan, contract, proposals, needs-you ─────────────────────────────
func raise(spaceId: in String, kind: in String, title: in String, body: in String): String {
  val p = CloudAgents.Spaces.Model.Proposal(
    id = "", spaceId = spaceId, kind = kind, status = "", title = title, detail = "d", optionsJson = "[]",
    recommendation = "", proposedBody = body, raisedBySession = "", raisedByUser = CloudAgents.Auth.requestScope().userId,
    decision = "", decidedBy = "", reason = "", createdAt = "", decidedAt = "", contentHash = ""
  )
  return match CloudAgents.PgStore.Spaces.raiseProposal(p, CloudAgents.Auth.requestScope()) {
    case Ok(r) -> r.id
    case Err(e) -> panic("raiseProposal failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func plans(spaceId: in String): slice[CloudAgents.Spaces.Model.PlanVersion] {
  return match CloudAgents.PgStore.Spaces.listPlans(spaceId, CloudAgents.Auth.requestScope()) {
    case Ok(l) -> l
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func contracts(spaceId: in String): slice[CloudAgents.Spaces.Model.ContractVersion] {
  return match CloudAgents.PgStore.Spaces.listContracts(spaceId, CloudAgents.Auth.requestScope()) {
    case Ok(l) -> l
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func proposals(spaceId: in String): slice[CloudAgents.Spaces.Model.Proposal] {
  return match CloudAgents.PgStore.Spaces.listProposals(spaceId, "", CloudAgents.Auth.requestScope()) {
    case Ok(l) -> l
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func mustSaveDraft(spaceId: in String, body: in String): Unit {
  assertEqualInt(statusOf(savePlanDraftHandler(spaceId, SavePlanRequest(body = body))), 200, "save draft")
}

func ledgerEntry(sid: in String, severity: in String, summary: in String): LedgerEntry {
  return LedgerEntry(
    id = "", sessionId = sid, itemId = "", kind = "decision", severity = severity, declaredSeverity = "",
    summary = summary, detail = "", optionsConsidered = [], chosen = "", rationale = "", recommendation = "",
    proceedingWith = "", reversible = "", files = [], tags = [], source = "declared", undeclared = "false",
    matchedEntryId = "", origin = "", supersedes = "", transcriptSeq = "", reviewState = "pending", reviewBy = "",
    reviewAt = "", reviewComment = "", createdAt = "", createdSeq = "", updatedSeq = "", observedFrom = "",
    confidence = "", evidence = "", provisional = ""
  )
}

func addLedger(sid: in String, severity: in String, summary: in String): Unit {
  match LedgerPg.insertEntry(CloudAgents.Auth.requestScope(), ledgerEntry(sid, severity, summary)) {
    case Ok(_) -> ()
    case Err(e) -> panic("insertEntry failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

test "Test approvePlanHandler is 403 for a contributor and changes nothing" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Plan space")
  mustAddMember(id, w.a, "contributor")
  mustAddMember(id, w.b, "viewer")
  actAs(w.a, w.org)
  assertEqualInt(statusOf(savePlanDraftHandler(id, SavePlanRequest(body = "v1 by contributor"))), 200, "a contributor may save a draft")
  actAs(w.b, w.org)
  assertEqualInt(statusOf(savePlanDraftHandler(id, SavePlanRequest(body = "viewer draft"))), 403, "a viewer may not")
  actAs(w.a, w.org)
  assertEqualInt(statusOf(approvePlanHandler(id, "1")), 403, "contributor approve")
  actAs(w.b, w.org)
  assertEqualInt(statusOf(approvePlanHandler(id, "1")), 403, "viewer approve")
  val outsider = newUser("outsider")
  joinOrg(w.org, outsider)
  actAs(outsider, w.org)
  assertEqualInt(statusOf(approvePlanHandler(id, "1")), 404, "non-member approve")
  assertEqualInt(statusOf(savePlanDraftHandler(id, SavePlanRequest(body = "x"))), 404, "non-member save")
  actAs(w.owner, w.org)
  val ps = plans(id)
  assertEqualInt(ps.length.toInt(), 1, "only the contributor's draft exists")
  assertEqual(ps[0].status, "draft", "still a draft")
  assertTrue(okBody(getSpaceHandler(id)).contains("\"status\":\"planning\""), "space still planning")
  assertEqualInt(statusOf(approvePlanHandler(id, "1")), 200, "the owner approves")
  assertEqual(plans(id)[0].status, "approved", "approved")
}

test "Test approvePlanHandler is 409 for a non-draft and for a stale draft" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Stale space")
  mustSaveDraft(id, "one")
  mustSaveDraft(id, "two")
  assertEqualInt(statusOf(approvePlanHandler(id, "2")), 200, "approve v2")
  assertEqualInt(statusOf(approvePlanHandler(id, "2")), 409, "already approved")
  assertEqualInt(statusOf(approvePlanHandler(id, "1")), 409, "stale draft v1 under approved v2")
  assertEqualInt(statusOf(approvePlanHandler(id, "9")), 409, "no such version")
  assertEqualInt(statusOf(approvePlanHandler(id, "abc")), 409, "malformed version")
  val ps = plans(id)
  assertEqual(ps[0].status, "draft", "v1 untouched")
  assertEqual(ps[1].status, "approved", "v2 still approved")
}

test "Test getPlanHandler and getContractHandler return latest plus history for members only" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("History space")
  mustAddMember(id, w.b, "viewer")
  mustSaveDraft(id, "first body")
  mustSaveDraft(id, "second body")
  assertEqualInt(statusOf(approvePlanHandler(id, "1")), 200, "approve v1")
  val cp = raise(id, "contract_change", "c1", "contract one")
  assertEqualInt(statusOf(decideProposalHandler(id, cp, DecideProposalRequest(decision = "approved", reason = "ok", reviewedHash = ack(id, cp)))), 200, "contract approved")
  actAs(w.b, w.org)
  val plan = okBody(getPlanHandler(id))
  assertTrue(plan.contains("first body") and plan.contains("second body"), "history carries both versions: " + plan)
  assertTrue(plan.contains("\"latest\":") and plan.contains("\"approved\":"), "latest and approved: " + plan)
  val contract = okBody(getContractHandler(id))
  assertTrue(contract.contains("contract one") and contract.contains("\"latest\":") and contract.contains("\"versions\":["), "contract: " + contract)
  actAs(w.a, w.org)
  assertEqualInt(statusOf(getPlanHandler(id)), 404, "non-member plan")
  assertEqualInt(statusOf(getContractHandler(id)), 404, "non-member contract")
  assertEqualInt(statusOf(listProposalsHandler(id, "")), 404, "non-member proposals")
  assertEqualInt(statusOf(needsYouHandler(id)), 404, "non-member needs-you")
}

test "Test decideProposalHandler requires a reason" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Reason space")
  val pid = raise(id, "contract_change", "c", "body")
  assertEqualInt(statusOf(decideProposalHandler(id, pid, DecideProposalRequest(decision = "approved", reason = "", reviewedHash = ack(id, pid)))), 400, "empty reason")
  assertEqualInt(statusOf(decideProposalHandler(id, pid, DecideProposalRequest(decision = "approved", reason = "   ", reviewedHash = ack(id, pid)))), 400, "blank reason")
  assertEqualInt(statusOf(decideProposalHandler(id, pid, DecideProposalRequest(decision = "maybe", reason = "why", reviewedHash = ack(id, pid)))), 400, "unknown decision")
  assertEqual(proposals(id)[0].status, "open", "still open")
  assertEqualInt(contracts(id).length.toInt(), 0, "no contract written")
  val ok = okBody(decideProposalHandler(id, pid, DecideProposalRequest(decision = "approved", reason = "because the API needs it", reviewedHash = ack(id, pid))))
  assertTrue(ok.contains("because the API needs it"), "the reason is echoed: " + ok)
  assertEqual(proposals(id)[0].reason, "because the API needs it", "the reason is stored")
}

/// A string of exactly `n` copies of "x" (built by doubling, not n concatenations).
func xs(n: in Int): String {
  var acc = "x"
  while acc.length < n {
    acc = acc + acc
  }
  return acc.substring(0, n)
}

test "Test savePlanDraftHandler caps the body at 100000 characters" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Plan cap")
  mustAddMember(id, w.a, "viewer")
  assertEqualInt(statusOf(savePlanDraftHandler(id, SavePlanRequest(body = xs(100001)))), 400, "just over")
  assertEqualInt(plans(id).length.toInt(), 0, "nothing saved")
  assertEqualInt(statusOf(savePlanDraftHandler(id, SavePlanRequest(body = xs(100000)))), 200, "exactly at the cap")
  assertEqualInt(plans(id).length.toInt(), 1, "saved")
  // The role check still comes first.
  actAs(w.a, w.org)
  assertEqualInt(statusOf(savePlanDraftHandler(id, SavePlanRequest(body = xs(100001)))), 403, "viewer over the cap is 403, not 400")
}

test "Test decideProposalHandler caps the reason at 8000 characters" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Reason cap")
  mustAddMember(id, w.a, "contributor")
  val pid = raise(id, "contract_change", "c", "body")
  assertEqualInt(statusOf(decideProposalHandler(id, pid, DecideProposalRequest(decision = "approved", reason = xs(8001), reviewedHash = ack(id, pid)))), 400, "just over")
  assertEqual(proposals(id)[0].status, "open", "still open after the refusal")
  assertEqualInt(contracts(id).length.toInt(), 0, "no contract written")
  actAs(w.a, w.org)
  assertEqualInt(statusOf(decideProposalHandler(id, pid, DecideProposalRequest(decision = "approved", reason = xs(8001), reviewedHash = ack(id, pid)))), 403, "contributor over the cap is 403, not 400")
  actAs(w.owner, w.org)
  assertEqualInt(statusOf(decideProposalHandler(id, pid, DecideProposalRequest(decision = "approved", reason = xs(8000), reviewedHash = ack(id, pid)))), 200, "exactly at the cap")
  assertEqualInt(proposals(id)[0].reason.length.toInt(), 8000, "the whole reason stored")
}

test "Test decideProposalHandler is 409 the second time" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Twice space")
  val pid = raise(id, "contract_change", "c", "the contract")
  assertEqualInt(statusOf(decideProposalHandler(id, pid, DecideProposalRequest(decision = "approved", reason = "first", reviewedHash = ack(id, pid)))), 200, "winner")
  assertEqualInt(statusOf(decideProposalHandler(id, pid, DecideProposalRequest(decision = "approved", reason = "second", reviewedHash = ack(id, pid)))), 409, "loser approve")
  assertEqualInt(statusOf(decideProposalHandler(id, pid, DecideProposalRequest(decision = "rejected", reason = "third", reviewedHash = ack(id, pid)))), 409, "loser reject")
  assertEqualInt(statusOf(decideProposalHandler(id, "no-such", DecideProposalRequest(decision = "approved", reason = "x", reviewedHash = ack(id, "no-such")))), 404, "unknown proposal approval is 404 (the proposal is fetched for its hash)")
  assertEqualInt(statusOf(decideProposalHandler(id, "no-such", DecideProposalRequest(decision = "rejected", reason = "x", reviewedHash = ""))), 409, "unknown proposal rejection stays 409")
  assertEqualInt(contracts(id).length.toInt(), 1, "exactly one contract version")
  val p = proposals(id)[0]
  assertEqual(p.decision, "approved", "decision kept")
  assertEqual(p.reason, "first", "the first reason kept")
}

test "Test decideProposalHandler and withdrawProposalHandler are owner only" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Owner only")
  mustAddMember(id, w.a, "contributor")
  mustAddMember(id, w.b, "viewer")
  val pid = raise(id, "contract_change", "c", "body")
  actAs(w.a, w.org)
  assertEqualInt(statusOf(decideProposalHandler(id, pid, DecideProposalRequest(decision = "approved", reason = "r", reviewedHash = ack(id, pid)))), 403, "contributor decide")
  assertEqualInt(statusOf(withdrawProposalHandler(id, pid)), 403, "contributor withdraw")
  actAs(w.b, w.org)
  assertEqualInt(statusOf(decideProposalHandler(id, pid, DecideProposalRequest(decision = "approved", reason = "r", reviewedHash = ack(id, pid)))), 403, "viewer decide")
  val outsider = newUser("outsider")
  joinOrg(w.org, outsider)
  actAs(outsider, w.org)
  assertEqualInt(statusOf(decideProposalHandler(id, pid, DecideProposalRequest(decision = "approved", reason = "r", reviewedHash = ack(id, pid)))), 404, "non-member decide")
  assertEqualInt(statusOf(withdrawProposalHandler(id, pid)), 404, "non-member withdraw")
  actAs(w.owner, w.org)
  assertEqual(proposals(id)[0].status, "open", "nothing changed")
  assertEqualInt(contracts(id).length.toInt(), 0, "no contract written")
  assertEqualInt(statusOf(withdrawProposalHandler(id, pid)), 200, "owner withdraws")
  assertEqual(proposals(id)[0].status, "withdrawn", "withdrawn")
  assertEqualInt(statusOf(withdrawProposalHandler(id, pid)), 409, "withdrawing twice is 409")
  assertEqualInt(statusOf(decideProposalHandler(id, pid, DecideProposalRequest(decision = "approved", reason = "r", reviewedHash = ack(id, pid)))), 409, "cannot decide a withdrawn one")
}

test "Test listProposalsHandler filters by status" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Filter space")
  val open = raise(id, "question", "still-open-q", "")
  val done = raise(id, "question", "decided-q", "")
  val gone = raise(id, "question", "withdrawn-q", "")
  assertEqualInt(statusOf(decideProposalHandler(id, done, DecideProposalRequest(decision = "rejected", reason = "no", reviewedHash = ack(id, done)))), 200, "decide")
  assertEqualInt(statusOf(withdrawProposalHandler(id, gone)), 200, "withdraw")
  val all = okBody(listProposalsHandler(id, ""))
  assertTrue(all.contains("still-open-q") and all.contains("decided-q") and all.contains("withdrawn-q"), "all: " + all)
  val o = okBody(listProposalsHandler(id, "open"))
  assertTrue(o.contains("still-open-q") and not o.contains("decided-q") and not o.contains("withdrawn-q"), "open: " + o)
  val d = okBody(listProposalsHandler(id, "decided"))
  assertTrue(d.contains("decided-q") and not d.contains("still-open-q"), "decided: " + d)
  assertEqualInt(statusOf(listProposalsHandler(id, "bogus")), 400, "unknown status")
}

test "Test needsYouHandler marks items actionable only for the owner" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Needs space")
  mustAddMember(id, w.a, "contributor")
  mustSaveDraft(id, "draft plan")
  raise(id, "question", "open-question", "")
  val ownerView = okBody(needsYouHandler(id))
  assertTrue(ownerView.contains("\"kind\":\"plan_draft\"") and ownerView.contains("\"kind\":\"proposal\""), "kinds: " + ownerView)
  assertTrue(ownerView.contains("\"actionable\":\"true\"") and not ownerView.contains("\"actionable\":\"false\""), "owner: " + ownerView)
  actAs(w.a, w.org)
  val contribView = okBody(needsYouHandler(id))
  assertTrue(contribView.contains("open-question"), "contributor sees the items")
  assertTrue(contribView.contains("\"actionable\":\"false\"") and not contribView.contains("\"actionable\":\"true\""), "contributor: " + contribView)
}

test "Test needsYouHandler lists blocking ledger entries before open proposals" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Blocking space")
  mustAddMember(id, w.a, "contributor")
  raise(id, "question", "older-proposal", "")
  // The contributor's own session carries a blocking and a review entry; the owner never owned it.
  actAs(w.a, w.org)
  val sid = "sess-sp-ny-" + uid()
  mkSession(sid)
  assertEqualInt(statusOf(attachSessionHandler(id, AttachSessionRequest(sessionId = sid, area = "api"))), 200, "attach")
  addLedger(sid, "blocking", "blocking-entry")
  addLedger(sid, "review", "review-entry")
  addLedger(sid, "info", "info-entry")
  // An unattached session of the same user never shows up.
  val loose = "sess-sp-loose-" + uid()
  mkSession(loose)
  addLedger(loose, "blocking", "loose-blocking")
  actAs(w.owner, w.org)
  val v = okBody(needsYouHandler(id))
  assertTrue(v.contains("blocking-entry") and v.contains("review-entry") and v.contains("older-proposal"), "all present: " + v)
  assertFalse(v.contains("info-entry") or v.contains("loose-blocking"), "info and unattached are not queued: " + v)
  assertTrue(v.indexOf("blocking-entry") < v.indexOf("older-proposal"), "blocking before the proposal: " + v)
  assertTrue(v.contains("\"sessionId\":\"" + sid + "\""), "the entry names its session")
  // Security: another organisation member who is not in the space sees nothing, and the
  // owner's general inbox does not include the contributor's entries (unchanged semantics).
  val outsider = newUser("outsider")
  joinOrg(w.org, outsider)
  actAs(outsider, w.org)
  assertEqualInt(statusOf(needsYouHandler(id)), 404, "outsider")
  actAs(w.owner, w.org)
  val inbox = match LedgerPg.inboxForUser(CloudAgents.Auth.requestScope()) {
    case Ok(l) -> l
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(inbox.length.toInt(), 0, "the original inbox still shows only the caller's own sessions")
  // An outsider's direct call into the space-scoped query returns nothing.
  actAs(outsider, w.org)
  val direct = match LedgerPg.inboxForSpace(id, CloudAgents.Auth.requestScope()) {
    case Ok(l) -> l
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(direct.length.toInt(), 0, "membership gate in SQL")
}

/// The proposal's current content hash as the caller sees it ("" when it cannot be read).
func ack(spaceId: in String, proposalId: in String): String {
  return match CloudAgents.PgStore.Spaces.getProposal(spaceId, proposalId, CloudAgents.Auth.requestScope()) {
    case Ok(Some(p)) -> p.contentHash
    case _ -> ""
  }
}

// ── Task 8: transcript read, pause and redirect ──────────────────────────────

/// Create a session as the CURRENT identity and attach it to `spaceId`.
func attached(spaceId: in String, tag: in String): String {
  val sid = "sess-sp-" + tag + "-" + uid()
  mkSession(sid)
  assertEqualInt(statusOf(attachSessionHandler(spaceId, AttachSessionRequest(sessionId = sid, area = "api"))), 200, "attach " + tag)
  return sid
}

func addMsg(sid: in String, role: in String, content: in String): Unit {
  match CloudAgents.Repository.addMessage(sid, CloudAgents.Auth.requestScope(), role, content) {
    case Ok(_) -> ()
    case Err(e) -> panic("addMessage failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

/// Mark the session RUNNING exactly as the start path does (as the current identity, its owner).
func startRun(sid: in String): Unit {
  match CloudAgents.SessionStore.tryBeginRun(sid, CloudAgents.Auth.requestScope()) {
    case Ok(true) -> ()
    case Ok(false) -> panic("session was already running")
    case Err(e) -> panic("tryBeginRun failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func cancelFlag(sid: in String, ownerId: in String, orgId: in String): Bool {
  val sc = CloudAgents.Scope.TenantScope(tenantId = orgId, userId = ownerId)
  return match CloudAgents.SessionStore.cancelRequested(sid, sc) {
    case Ok(b) -> b
    case Err(e) -> panic("cancelRequested failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func feedbackFor(sid: in String): slice[CloudAgents.Ledger.Model.Feedback] {
  return match LedgerPg.listFeedback(sid, CloudAgents.Auth.requestScope()) {
    case Ok(l) -> l
    case Err(e) -> panic("listFeedback failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

test "Test spaceMessagesHandler is 404 for a non-member" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Transcript space")
  mustAddMember(id, w.a, "viewer")
  actAs(w.a, w.org)
  val sid = "sess-sp-msg-" + uid()
  actAs(w.owner, w.org)
  mkSession(sid)
  assertEqualInt(statusOf(attachSessionHandler(id, AttachSessionRequest(sessionId = sid, area = "x"))), 200, "attach")
  addMsg(sid, "user", "secret-transcript-text")
  // A member (even a viewer) reads it.
  actAs(w.a, w.org)
  val seen = okBody(spaceMessagesHandler(id, sid))
  assertTrue(seen.contains("secret-transcript-text"), "a viewer reads the transcript: " + seen)
  // An organisation member outside the space gets 404 and no data.
  actAs(w.b, w.org)
  val denied = spaceMessagesHandler(id, sid)
  assertEqualInt(statusOf(denied), 404, "non-member")
  match denied {
    case Ok(_) -> assertTrue(false, "no body")
    case Err(e) -> assertFalse(e.message.contains("secret-transcript-text"), "no data in the refusal")
  }
  // A removed member is a non-member again.
  actAs(w.owner, w.org)
  match CloudAgents.PgStore.Spaces.removeMember(id, w.a, CloudAgents.Auth.requestScope()) {
    case Ok(true) -> ()
    case _ -> panic("removeMember failed")
  }
  actAs(w.a, w.org)
  assertEqualInt(statusOf(spaceMessagesHandler(id, sid)), 404, "removed member")
}

test "Test spaceMessagesHandler is 404 for a session in another space" {
  if not live() {
    return
  }
  val w = world()
  val one = mustCreate("Space one")
  val two = mustCreate("Space two")
  val inTwo = attached(two, "two")
  addMsg(inTwo, "user", "two-only-text")
  val loose = "sess-sp-loose2-" + uid()
  mkSession(loose)
  addMsg(loose, "user", "loose-text")
  // The owner is a member of both spaces, yet the session is not in `one`.
  assertEqualInt(statusOf(spaceMessagesHandler(one, inTwo)), 404, "session of another space")
  assertEqualInt(statusOf(spaceMessagesHandler(two, inTwo)), 200, "its own space")
  assertEqualInt(statusOf(spaceMessagesHandler(two, loose)), 404, "unattached session")
  assertEqualInt(statusOf(spaceMessagesHandler(two, "no-such-session")), 404, "unknown session")
}

test "Test pauseSessionHandler is 403 for a contributor" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Pause space")
  mustAddMember(id, w.a, "contributor")
  mustAddMember(id, w.b, "viewer")
  val sid = attached(id, "pause")
  startRun(sid)
  actAs(w.a, w.org)
  assertEqualInt(statusOf(pauseSessionHandler(id, sid)), 403, "contributor")
  actAs(w.b, w.org)
  assertEqualInt(statusOf(pauseSessionHandler(id, sid)), 403, "viewer")
  val outsider = newUser("outsider")
  joinOrg(w.org, outsider)
  actAs(outsider, w.org)
  assertEqualInt(statusOf(pauseSessionHandler(id, sid)), 404, "non-member")
  assertFalse(cancelFlag(sid, w.owner, w.org), "no refused pause set the cancel marker")
  // The owner pauses the run: it was active, and the marker is set.
  actAs(w.owner, w.org)
  val ok = okBody(pauseSessionHandler(id, sid))
  assertTrue(ok.contains("\"paused\":\"true\"") and ok.contains("\"active\":\"true\""), "owner pause: " + ok)
  assertTrue(cancelFlag(sid, w.owner, w.org), "the cancel marker is set")
}

test "Test pauseSessionHandler retried while the run is still live stays active, so the stop is retried" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Pause retry space")
  val sid = attached(id, "pretry")
  startRun(sid)
  actAs(w.owner, w.org)
  val first = okBody(pauseSessionHandler(id, sid))
  assertTrue(first.contains("\"active\":\"true\""), "first pause: " + first)
  // The container stop failed in the route (simulated: the session is still RUNNING with the
  // marker set). A retry must report the run active again, so the route calls the stop again.
  val again = okBody(pauseSessionHandler(id, sid))
  assertTrue(again.contains("\"active\":\"true\""), "retry while still RUNNING: " + again)
}

test "Test listSpacesHandler reports the caller's role for each space in one read" {
  if not live() {
    return
  }
  val w = world()
  val a = mustCreate("List role A")
  val b = mustCreate("List role B")
  mustAddMember(b, w.a, "viewer")
  actAs(w.a, w.org)
  val body = okBody(listSpacesHandler())
  assertTrue(body.contains("\"role\":\"viewer\""), "member of B sees viewer: " + body)
  assertFalse(body.contains("List role A"), "a space the caller is not in is absent: " + body)
  actAs(w.owner, w.org)
  val mine = okBody(listSpacesHandler())
  assertTrue(mine.contains("\"role\":\"owner\""), "owner sees owner: " + mine)
}

test "Test pauseSessionHandler answers paused false for a session that is not running" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Idle pause space")
  val sid = attached(id, "idle")
  val body = okBody(pauseSessionHandler(id, sid))
  assertTrue(body.contains("\"paused\":\"false\"") and body.contains("\"active\":\"false\""), "idle: " + body)
  assertFalse(cancelFlag(sid, w.owner, w.org), "nothing to cancel, nothing marked")
  assertEqualInt(statusOf(pauseSessionHandler(id, "no-such-session")), 404, "unknown session")
  val other = mustCreate("Other pause space")
  assertEqualInt(statusOf(pauseSessionHandler(other, sid)), 404, "session of another space")
}

test "Test the original cancel and feedback paths still refuse a space member who is not the session owner" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Original paths space")
  mustAddMember(id, w.a, "contributor")
  actAs(w.a, w.org)
  val sid = attached(id, "orig")
  startRun(sid)
  // The space owner is a member but not the session's owner.
  actAs(w.owner, w.org)
  val cancelled = match CloudAgents.SessionStore.requestCancel(sid, CloudAgents.Auth.requestScope()) {
    case Ok(b) -> b
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertFalse(cancelled, "requestCancel is still owner-filtered")
  assertFalse(cancelFlag(sid, w.a, w.org), "the marker is untouched")
  match CloudAgents.LedgerHandlers.ledgerFeedbackHandler(sid, CloudAgents.LedgerHandlers.LedgerFeedbackRequest(item = "", kind = "directive", body = "do x")) {
    case Ok(_) -> assertTrue(false, "the owner-scoped feedback path must refuse a non-owner")
    case Err(e) -> assertEqualInt(e.status, 404, "ledgerFeedbackHandler 404")
  }
  actAs(w.a, w.org)
  assertEqualInt(feedbackFor(sid).length.toInt(), 0, "no feedback row")
}

test "Test redirectSessionHandler stores a directive feedback for the session" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Redirect space")
  mustAddMember(id, w.a, "contributor")
  mustAddMember(id, w.b, "viewer")
  actAs(w.a, w.org)
  val sid = attached(id, "redir")
  actAs(w.owner, w.org)
  val reply = okBody(redirectSessionHandler(id, sid, RedirectRequest(body = "Switch to the v2 API")))
  assertTrue(reply.contains("\"kind\":\"directive\"") and reply.contains("Switch to the v2 API"), "reply: " + reply)
  // The row lives on the contributor's session and is undelivered, so the next run picks it up.
  actAs(w.a, w.org)
  val rows = feedbackFor(sid)
  assertEqualInt(rows.length.toInt(), 1, "one feedback row")
  assertEqual(rows[0].kind, "directive", "kind")
  assertEqual(rows[0].body, "Switch to the v2 API", "body")
  assertEqual(rows[0].createdBy, w.owner, "attributed to the space owner")
  assertEqualInt(CloudAgents.Ledger.Service.undeliveredFeedbackCount(sid, CloudAgents.Auth.requestScope()), 1, "pending for the next run")
}

test "Test redirectSessionHandler is 403 for a contributor and 404 outside the space and changes nothing" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Redirect guard space")
  mustAddMember(id, w.a, "contributor")
  mustAddMember(id, w.b, "viewer")
  val sid = attached(id, "rguard")
  val other = mustCreate("Another space")
  actAs(w.a, w.org)
  assertEqualInt(statusOf(redirectSessionHandler(id, sid, RedirectRequest(body = "go left"))), 403, "contributor")
  actAs(w.b, w.org)
  assertEqualInt(statusOf(redirectSessionHandler(id, sid, RedirectRequest(body = "go left"))), 403, "viewer")
  val outsider = newUser("outsider")
  joinOrg(w.org, outsider)
  actAs(outsider, w.org)
  assertEqualInt(statusOf(redirectSessionHandler(id, sid, RedirectRequest(body = "go left"))), 404, "non-member")
  actAs(w.owner, w.org)
  assertEqualInt(feedbackFor(sid).length.toInt(), 0, "no refused redirect stored anything")
  assertEqualInt(statusOf(redirectSessionHandler(other, sid, RedirectRequest(body = "go left"))), 404, "session of another space")
  assertEqualInt(statusOf(redirectSessionHandler(id, "no-such-session", RedirectRequest(body = "go left"))), 404, "unknown session")
  assertEqualInt(statusOf(redirectSessionHandler(id, sid, RedirectRequest(body = "   "))), 400, "blank body")
  assertEqualInt(statusOf(redirectSessionHandler(id, sid, RedirectRequest(body = longName(8001)))), 400, "over-long body")
  assertEqualInt(feedbackFor(sid).length.toInt(), 0, "validation failures stored nothing")
  assertEqualInt(statusOf(redirectSessionHandler(id, sid, RedirectRequest(body = "go left"))), 200, "the owner can")
  assertEqualInt(feedbackFor(sid).length.toInt(), 1, "exactly one row")
}

test "Test pauseSessionHandler by the space owner marks another member's running session" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Cross-owner pause space")
  mustAddMember(id, w.a, "contributor")
  // The contributor owns the session: creates, attaches and starts it.
  actAs(w.a, w.org)
  val sid = attached(id, "xpause")
  startRun(sid)
  // The contributor pausing their own session is still 403 and changes nothing.
  assertEqualInt(statusOf(pauseSessionHandler(id, sid)), 403, "contributor pausing own session")
  assertFalse(cancelFlag(sid, w.a, w.org), "refused pause set no marker")
  // The space owner (not the session owner) pauses it.
  actAs(w.owner, w.org)
  val body = okBody(pauseSessionHandler(id, sid))
  assertTrue(body.contains("\"paused\":\"true\"") and body.contains("\"active\":\"true\""), "cross-owner pause: " + body)
  assertTrue(cancelFlag(sid, w.a, w.org), "marker set, read under the session owner's scope")
  // The owner-filtered original still cannot be used by the space owner on it.
  assertFalse(match CloudAgents.SessionStore.requestCancel(sid, CloudAgents.Auth.requestScope()) { case Ok(b) -> b; case Err(_) -> true }, "original stays owner-filtered")
}

// ── Plan gate on session creation (task 9) ───────────────────────────────────
func newReq(spaceId: in String, area: in String): CloudAgents.Handlers.CreateSessionRequest {
  return CloudAgents.Handlers.CreateSessionRequest(
    repoUrl = "https://github.com/nic/repo",
    branch = "main",
    harness = "claude",
    model = "claude-opus-4-8",
    spaceId = spaceId,
    area = area
  )
}

func createdId(r: in Result[CloudAgents.Handlers.CreateSessionResponse, Web.ApiError]): String {
  return match r {
    case Ok(v) -> v.sessionId
    case Err(e) -> panic("createSession failed with status " + toString(e.status) + ": " + e.message)
  }
}

func createStatus(r: in Result[CloudAgents.Handlers.CreateSessionResponse, Web.ApiError]): Int {
  return match r {
    case Ok(_) -> 200
    case Err(e) -> e.status
  }
}

/// The caller's session list as text (changes iff a session row is created).
func sessionList(): String {
  return match CloudAgents.SessionStore.sessionSummariesJson(CloudAgents.Auth.requestScope()) {
    case Ok(j) -> j
    case Err(e) -> panic("list failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func spaceOf(sid: in String): Option[String] {
  return match CloudAgents.PgStore.Spaces.spaceOfSession(sid, CloudAgents.Auth.requestScope()) {
    case Ok(o) -> o
    case Err(e) -> panic("spaceOfSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func isNone(o: in Option[String]): Bool {
  return match o {
    case Some(_) -> false
    case None -> true
  }
}

func activeSpace(name: in String): String {
  val id = mustCreate(name)
  mustSaveDraft(id, "plan")
  assertEqualInt(statusOf(approvePlanHandler(id, "1")), 200, "approve")
  assertTrue(okBody(getSpaceHandler(id)).contains("\"status\":\"active\""), "space is active")
  return id
}

test "Test createSession without spaceId behaves as before" {
  if not live() {
    return
  }
  val w = world()
  val sid = createdId(CloudAgents.Handlers.createSession(newReq("", "")))
  assertTrue(sid.length > 0, "a session id is returned")
  assertTrue(isNone(spaceOf(sid)), "the session is in no space")
  assertTrue(sessionList().contains(sid), "the session row exists")
  // An area with no space is a client mistake, not a silent no-op, and writes nothing.
  val before = sessionList()
  assertEqualInt(createStatus(CloudAgents.Handlers.createSession(newReq("", "frontend"))), 400, "area without space")
  assertEqual(sessionList(), before, "nothing created")
  // Existing validation still answers first and unchanged.
  val bad = CloudAgents.Handlers.CreateSessionRequest(repoUrl = "", branch = "main", harness = "claude", model = "m")
  assertEqualInt(createStatus(CloudAgents.Handlers.createSession(bad)), 400, "empty repoUrl")
}

test "Test createSession decodes a body that omits spaceId and area" {
  val body = "{\"repoUrl\":\"https://github.com/nic/repo\",\"branch\":\"main\",\"harness\":\"claude\",\"model\":\"m\"}"
  // Evidence: the raw derived decoder rejects the old body (no per-field defaults).
  match CloudAgents.Handlers.CreateSessionRequest.fromJson(body) {
    case Ok(_) -> assertTrue(false, "raw decoder unexpectedly accepted; the patch would be unnecessary")
    case Err(_) -> ()
  }
  // The real boundary (src/main.l) patches the absent keys in first.
  match CloudAgents.Handlers.CreateSessionRequest.fromJson(CloudAgents.Handlers.patchMissingSpaceFields(body)) {
    case Ok(r) -> {
      assertEqual(r.spaceId, "", "spaceId defaults to empty")
      assertEqual(r.area, "", "area defaults to empty")
      assertEqual(r.repoUrl, "https://github.com/nic/repo", "other fields decoded")
    }
    case Err(_) -> assertTrue(false, "a body without spaceId/area must still decode once patched")
  }
  val full = "{\"repoUrl\":\"https://github.com/nic/repo\",\"branch\":\"main\",\"harness\":\"claude\",\"model\":\"m\",\"spaceId\":\"sp1\",\"area\":\"planner\"}"
  assertEqual(CloudAgents.Handlers.patchMissingSpaceFields(full), full, "a complete body is passed through unchanged")
  match CloudAgents.Handlers.CreateSessionRequest.fromJson(CloudAgents.Handlers.patchMissingSpaceFields(full)) {
    case Ok(r) -> {
      assertEqual(r.spaceId, "sp1", "spaceId decoded")
      assertEqual(r.area, "planner", "area decoded")
    }
    case Err(_) -> assertTrue(false, "a body with spaceId/area decodes")
  }
}

test "Test patchMissingSpaceFields returns a non-object body unchanged and the decoder rejects it" {
  val bodies: slice[String] = ["null", "[]", "\"x\"", "1", "[{\"repoUrl\":\"r\"}]", "", "{"]
  for b in bodies {
    assertEqual(CloudAgents.Handlers.patchMissingSpaceFields(b), b, "unchanged: " + b)
    match CloudAgents.Handlers.CreateSessionRequest.fromJson(CloudAgents.Handlers.patchMissingSpaceFields(b)) {
      case Ok(_) -> assertTrue(false, "decoder must reject: " + b)
      case Err(_) -> ()
    }
  }
  // Key present (null): only the absent `area` is patched in, and the decoder rejects the null spaceId.
  val nullKey = "{\"spaceId\":null}"
  match CloudAgents.Handlers.CreateSessionRequest.fromJson(CloudAgents.Handlers.patchMissingSpaceFields(nullKey)) {
    case Ok(_) -> assertTrue(false, "decoder must reject a null spaceId")
    case Err(_) -> ()
  }
}

test "Test createSession in a planning space is 409 for a non-planner area" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Gate space")
  val before = sessionList()
  val r = CloudAgents.Handlers.createSession(newReq(id, "frontend"))
  assertEqualInt(createStatus(r), 409, "non-planner area in a planning space")
  match r {
    case Err(e) -> assertEqual(e.message, "space plan not approved", "exact message")
    case Ok(_) -> assertTrue(false, "must be refused")
  }
  assertEqual(sessionList(), before, "a refused request leaves no session row")
  assertFalse(okBody(listSpaceSessionsHandler(id)).contains("session_id") or okBody(listSpaceSessionsHandler(id)).contains("sessionId"), "nothing attached")
}

test "Test createSession in a planning space allows the planner area" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Planner space")
  val sid = createdId(CloudAgents.Handlers.createSession(newReq(id, "planner")))
  assertTrue(spaceOf(sid) == Some(value = id), "attached to the space")
  assertTrue(okBody(listSpaceSessionsHandler(id)).contains(sid), "listed in the space")
}

test "Test createSession is allowed for a non-planner area once a plan_change proposal is approved" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Plan change gate")
  assertEqualInt(createStatus(CloudAgents.Handlers.createSession(newReq(id, "frontend"))), 409, "planning: refused")
  val pid = raise(id, "plan_change", "the plan", "plan body")
  assertEqualInt(statusOf(decideProposalHandler(id, pid, DecideProposalRequest(decision = "approved", reason = "ok", reviewedHash = ack(id, pid)))), 200, "approve")
  assertTrue(okBody(getSpaceHandler(id)).contains("\"status\":\"active\""), "space is active")
  val sid = createdId(CloudAgents.Handlers.createSession(newReq(id, "frontend")))
  assertTrue(spaceOf(sid) == Some(value = id), "attached after the plan_change approval")
}

test "Test createSession in an active space attaches the session" {
  if not live() {
    return
  }
  val w = world()
  val id = activeSpace("Active gate")
  val s1 = createdId(CloudAgents.Handlers.createSession(newReq(id, "frontend")))
  assertTrue(spaceOf(s1) == Some(value = id), "attached")
  assertTrue(okBody(listSpaceSessionsHandler(id)).contains("\"area\":\"frontend\""), "area stored")
  // A planner session in an active space is allowed too.
  val s2 = createdId(CloudAgents.Handlers.createSession(newReq(id, "planner")))
  assertTrue(spaceOf(s2) == Some(value = id), "planner attached")
  // A contributor may create too.
  mustAddMember(id, w.a, "contributor")
  actAs(w.a, w.org)
  val s3 = createdId(CloudAgents.Handlers.createSession(newReq(id, "api")))
  assertTrue(spaceOf(s3) == Some(value = id), "contributor attached")
  // Two spaces: the session is in exactly the one it was created in.
  actAs(w.owner, w.org)
  val other = activeSpace("Other space")
  assertFalse(okBody(listSpaceSessionsHandler(other)).contains(s1), "not in a second space")
  val second = CloudAgents.PgStore.Spaces.attachSession(other, s1, "x", CloudAgents.Auth.requestScope())
  assertTrue(second == Ok(value = false), "the store refuses a second space")
}

test "Test createSession in a space is 404 for a non-member and 403 for a viewer and creates nothing" {
  if not live() {
    return
  }
  val w = world()
  val id = activeSpace("Role gate")
  mustAddMember(id, w.a, "viewer")
  actAs(w.a, w.org)
  val before = sessionList()
  assertEqualInt(createStatus(CloudAgents.Handlers.createSession(newReq(id, "frontend"))), 403, "viewer")
  assertEqual(sessionList(), before, "viewer created nothing")
  actAs(w.b, w.org)
  val beforeB = sessionList()
  assertEqualInt(createStatus(CloudAgents.Handlers.createSession(newReq(id, "frontend"))), 404, "non-member")
  assertEqual(sessionList(), beforeB, "non-member created nothing")
  assertEqualInt(createStatus(CloudAgents.Handlers.createSession(newReq("no-such-space", "x"))), 404, "unknown space")
}

test "Test createSession with a spaceId needs a sane area" {
  if not live() {
    return
  }
  val w = world()
  val id = activeSpace("Area gate")
  val before = sessionList()
  assertEqualInt(createStatus(CloudAgents.Handlers.createSession(newReq(id, ""))), 400, "empty area")
  assertEqualInt(createStatus(CloudAgents.Handlers.createSession(newReq(id, "   "))), 400, "blank area")
  assertEqualInt(createStatus(CloudAgents.Handlers.createSession(newReq(id, longName(101)))), 400, "overlong area")
  assertEqual(sessionList(), before, "nothing created")
}

// ── Member removal, role change, space status ───────────────────────────────
func roleIn(spaceId: in String, userId: in String): String {
  val members = match CloudAgents.PgStore.Spaces.listMembers(spaceId, CloudAgents.Auth.requestScope()) {
    case Ok(m) -> m
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  for m in members {
    if m.userId == userId {
      return m.role
    }
  }
  return "none"
}

func statusIs(spaceId: in String, expected: in String, why: in String): Unit {
  assertTrue(okBody(getSpaceHandler(spaceId)).contains("\"status\":\"" + expected + "\""), why)
}

func errMessage(r: in Result[String, Web.ApiError]): String {
  return match r {
    case Ok(_) -> ""
    case Err(e) -> e.message
  }
}

test "Test removeSpaceMemberHandler is 404 for a non-member and 403 for contributor and viewer, changing nothing" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Remove gate")
  mustAddMember(id, w.a, "contributor")
  mustAddMember(id, w.b, "viewer")
  actAs(w.a, w.org)
  assertEqualInt(statusOf(removeSpaceMemberHandler(id, w.b)), 403, "contributor")
  actAs(w.b, w.org)
  assertEqualInt(statusOf(removeSpaceMemberHandler(id, w.a)), 403, "viewer")
  val outsider = newUser("out")
  joinOrg(w.org, outsider)
  actAs(outsider, w.org)
  assertEqualInt(statusOf(removeSpaceMemberHandler(id, w.a)), 404, "non-member")
  assertEqualInt(statusOf(removeSpaceMemberHandler("no-such-space", w.a)), 404, "unknown space")
  actAs(w.owner, w.org)
  assertEqual(roleIn(id, w.a), "contributor", "contributor still a member")
  assertEqual(roleIn(id, w.b), "viewer", "viewer still a member")
}

test "Test removeSpaceMemberHandler removes a member but keeps their attached sessions" {
  if not live() {
    return
  }
  val w = world()
  val id = activeSpace("Remove ok")
  mustAddMember(id, w.a, "contributor")
  actAs(w.a, w.org)
  val sid = createdId(CloudAgents.Handlers.createSession(newReq(id, "api")))
  assertTrue(spaceOf(sid) == Some(value = id), "attached while a member")
  actAs(w.owner, w.org)
  val body = okBody(removeSpaceMemberHandler(id, w.a))
  assertTrue(body.contains("\"spaceId\":\"" + id + "\"") and body.contains("\"userId\":\"" + w.a + "\""), "answer names space and user: " + body)
  assertEqual(roleIn(id, w.a), "none", "member list shrank")
  assertEqual(roleIn(id, w.owner), "owner", "owner remains")
  assertTrue(okBody(listSpaceSessionsHandler(id)).contains(sid), "the removed member's session stays attached")
  actAs(w.a, w.org)
  assertEqualInt(statusOf(getSpaceHandler(id)), 404, "the removed member lost access")
  assertTrue(isNone(spaceOf(sid)), "their agent now resolves to no space")
  actAs(w.owner, w.org)
  assertEqualInt(statusOf(removeSpaceMemberHandler(id, w.a)), 404, "removing again is 404 (not a member)")
}

test "Test removeSpaceMemberHandler refuses to remove the owner, including self, and a non-member target is 404" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Remove owner")
  assertEqualInt(statusOf(removeSpaceMemberHandler(id, w.owner)), 409, "owner cannot remove themself")
  assertEqual(roleIn(id, w.owner), "owner", "still owner")
  assertEqualInt(statusOf(removeSpaceMemberHandler(id, w.a)), 404, "target who is not a member")
}

test "Test setSpaceMemberRoleHandler changes a role and it takes effect" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Role change")
  mustAddMember(id, w.a, "contributor")
  actAs(w.a, w.org)
  assertEqualInt(statusOf(savePlanDraftHandler(id, SavePlanRequest(body = "p1"))), 200, "contributor saves a plan")
  actAs(w.owner, w.org)
  val body = okBody(setSpaceMemberRoleHandler(id, w.a, SetMemberRoleRequest(role = "viewer")))
  assertTrue(
    body.contains("\"spaceId\":\"" + id + "\"") and body.contains("\"userId\":\"" + w.a + "\"") and body.contains("\"role\":\"viewer\""),
    "answer: " + body
  )
  assertEqual(roleIn(id, w.a), "viewer", "stored")
  actAs(w.a, w.org)
  assertEqualInt(statusOf(savePlanDraftHandler(id, SavePlanRequest(body = "p2"))), 403, "a demoted contributor is now refused")
  actAs(w.owner, w.org)
  assertEqualInt(statusOf(setSpaceMemberRoleHandler(id, w.a, SetMemberRoleRequest(role = "contributor"))), 200, "promote back")
  actAs(w.a, w.org)
  assertEqualInt(statusOf(savePlanDraftHandler(id, SavePlanRequest(body = "p3"))), 200, "contributor again")
}

test "Test setSpaceMemberRoleHandler validation and refusals" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Role refusals")
  mustAddMember(id, w.a, "contributor")
  mustAddMember(id, w.b, "viewer")
  // 404 and 403 come before the body is looked at.
  val outsider = newUser("out")
  joinOrg(w.org, outsider)
  actAs(outsider, w.org)
  assertEqualInt(statusOf(setSpaceMemberRoleHandler(id, w.a, SetMemberRoleRequest(role = "viewer"))), 404, "non-member")
  actAs(w.a, w.org)
  assertEqualInt(statusOf(setSpaceMemberRoleHandler(id, w.b, SetMemberRoleRequest(role = "contributor"))), 403, "contributor")
  actAs(w.b, w.org)
  assertEqualInt(statusOf(setSpaceMemberRoleHandler(id, w.b, SetMemberRoleRequest(role = "contributor"))), 403, "viewer cannot promote themself")
  actAs(w.owner, w.org)
  assertEqual(roleIn(id, w.a), "contributor", "unchanged after refusals")
  assertEqual(roleIn(id, w.b), "viewer", "unchanged after refusals")
  assertEqualInt(statusOf(setSpaceMemberRoleHandler(id, w.a, SetMemberRoleRequest(role = "owner"))), 400, "owner is not grantable")
  assertEqualInt(statusOf(setSpaceMemberRoleHandler(id, w.a, SetMemberRoleRequest(role = "admin"))), 400, "unknown role")
  assertEqualInt(statusOf(setSpaceMemberRoleHandler(id, w.a, SetMemberRoleRequest(role = ""))), 400, "empty role")
  assertEqual(roleIn(id, w.a), "contributor", "unchanged after 400s")
  assertEqualInt(statusOf(setSpaceMemberRoleHandler(id, w.owner, SetMemberRoleRequest(role = "viewer"))), 409, "target is an owner")
  assertEqual(roleIn(id, w.owner), "owner", "owner kept")
  assertEqualInt(statusOf(setSpaceMemberRoleHandler(id, outsider, SetMemberRoleRequest(role = "viewer"))), 404, "target not a member")
  assertEqualInt(statusOf(setSpaceMemberRoleHandler(id, outsider, SetMemberRoleRequest(role = "owner"))), 400, "validation before target lookup")
}

test "Test setSpaceStatusHandler is 404 for a non-member and 403 for contributor and viewer, changing nothing" {
  if not live() {
    return
  }
  val w = world()
  val id = activeSpace("Status gate")
  mustAddMember(id, w.a, "contributor")
  mustAddMember(id, w.b, "viewer")
  actAs(w.a, w.org)
  assertEqualInt(statusOf(setSpaceStatusHandler(id, SetSpaceStatusRequest(status = "done"))), 403, "contributor")
  actAs(w.b, w.org)
  assertEqualInt(statusOf(setSpaceStatusHandler(id, SetSpaceStatusRequest(status = "archived"))), 403, "viewer")
  val outsider = newUser("out")
  joinOrg(w.org, outsider)
  actAs(outsider, w.org)
  assertEqualInt(statusOf(setSpaceStatusHandler(id, SetSpaceStatusRequest(status = "done"))), 404, "non-member")
  assertEqualInt(statusOf(setSpaceStatusHandler("no-such-space", SetSpaceStatusRequest(status = "done"))), 404, "unknown space")
  actAs(w.owner, w.org)
  statusIs(id, "active", "status unchanged by refused calls")
}

test "Test setSpaceStatusHandler moves active to done to active to archived, and nothing leaves archived" {
  if not live() {
    return
  }
  val w = world()
  val id = activeSpace("Status moves")
  val done = okBody(setSpaceStatusHandler(id, SetSpaceStatusRequest(status = "done")))
  assertTrue(done.contains("\"spaceId\":\"" + id + "\"") and done.contains("\"status\":\"done\""), "answer: " + done)
  statusIs(id, "done", "done")
  assertEqualInt(createStatus(CloudAgents.Handlers.createSession(newReq(id, "frontend"))), 409, "a done space refuses new sessions")
  assertEqualInt(statusOf(setSpaceStatusHandler(id, SetSpaceStatusRequest(status = "active"))), 200, "done -> active")
  statusIs(id, "active", "reopened")
  assertTrue(createdId(CloudAgents.Handlers.createSession(newReq(id, "frontend"))).length > 0, "a reopened space accepts sessions")
  assertEqualInt(statusOf(setSpaceStatusHandler(id, SetSpaceStatusRequest(status = "archived"))), 200, "active -> archived")
  statusIs(id, "archived", "archived")
  assertEqualInt(createStatus(CloudAgents.Handlers.createSession(newReq(id, "frontend"))), 409, "an archived space refuses new sessions")
  assertEqualInt(statusOf(setSpaceStatusHandler(id, SetSpaceStatusRequest(status = "active"))), 409, "archived -> active")
  assertEqualInt(statusOf(setSpaceStatusHandler(id, SetSpaceStatusRequest(status = "done"))), 409, "archived -> done")
  assertEqualInt(statusOf(setSpaceStatusHandler(id, SetSpaceStatusRequest(status = "archived"))), 409, "archived -> archived")
  statusIs(id, "archived", "still archived")
  // done -> archived is allowed too.
  val id2 = activeSpace("Status done archived")
  assertEqualInt(statusOf(setSpaceStatusHandler(id2, SetSpaceStatusRequest(status = "done"))), 200, "to done")
  assertEqualInt(statusOf(setSpaceStatusHandler(id2, SetSpaceStatusRequest(status = "archived"))), 200, "done -> archived")
  // A planning space can be archived directly.
  val id3 = mustCreate("Status planning archived")
  assertEqualInt(statusOf(setSpaceStatusHandler(id3, SetSpaceStatusRequest(status = "archived"))), 200, "planning -> archived")
}

test "Test setSpaceStatusHandler cannot leave planning without a plan approval" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Plan gate stays")
  val r = setSpaceStatusHandler(id, SetSpaceStatusRequest(status = "active"))
  assertEqualInt(statusOf(r), 409, "planning -> active")
  assertEqual(errMessage(r), "approve a plan first", "exact message")
  assertEqualInt(statusOf(setSpaceStatusHandler(id, SetSpaceStatusRequest(status = "done"))), 409, "planning -> done")
  statusIs(id, "planning", "still planning")
  assertEqualInt(createStatus(CloudAgents.Handlers.createSession(newReq(id, "frontend"))), 409, "the plan gate still refuses")
  mustSaveDraft(id, "plan")
  assertEqualInt(statusOf(approvePlanHandler(id, "1")), 200, "approving is the way out")
  statusIs(id, "active", "active after approval")
}

test "Test setSpaceStatusHandler validation: invalid value 400 and same status 409" {
  if not live() {
    return
  }
  val w = world()
  val id = activeSpace("Status validation")
  assertEqualInt(statusOf(setSpaceStatusHandler(id, SetSpaceStatusRequest(status = "paused"))), 400, "unknown value")
  assertEqualInt(statusOf(setSpaceStatusHandler(id, SetSpaceStatusRequest(status = ""))), 400, "empty value")
  assertEqualInt(statusOf(setSpaceStatusHandler(id, SetSpaceStatusRequest(status = "active"))), 409, "same status")
  statusIs(id, "active", "unchanged")
}

test "Test decideProposalHandler approval needs the proposal's current contentHash" {
  if not live() {
    return
  }
  val w = world()
  val id = mustCreate("Ack space")
  actAs(w.owner, w.org)
  val pid = raise(id, "contract_change", "Needs ack", "body v1")
  assertEqualInt(statusOf(decideProposalHandler(id, pid, DecideProposalRequest(decision = "approved", reason = "ok", reviewedHash = ""))), 409, "no hash")
  assertEqualInt(statusOf(decideProposalHandler(id, pid, DecideProposalRequest(decision = "approved", reason = "ok", reviewedHash = "deadbeef"))), 409, "wrong hash")
  assertEqualInt(statusOf(decideProposalHandler(id, "no-such-proposal", DecideProposalRequest(decision = "approved", reason = "ok", reviewedHash = "x"))), 404, "unknown proposal")
  val h = ack(id, pid)
  assertTrue(h.length == 64, "the list and get carry a sha-256 hex hash: " + h)
  // A rejection needs no acknowledgement.
  val other = raise(id, "contract_change", "Reject me", "body v2")
  assertEqualInt(statusOf(decideProposalHandler(id, other, DecideProposalRequest(decision = "rejected", reason = "no", reviewedHash = ""))), 200, "reject without hash")
  assertEqualInt(statusOf(decideProposalHandler(id, pid, DecideProposalRequest(decision = "approved", reason = "ok", reviewedHash = h))), 200, "right hash")
  assertTrue(okBody(listProposalsHandler(id, "")).contains("\"contentHash\":\"" + h + "\""), "the list shows the hash")
}
