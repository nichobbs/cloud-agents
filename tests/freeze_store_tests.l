//! The kill switch's store over live Postgres (docs/kill-switch.md): freeze and
//! unfreeze state with its append-only history, the gate every run and credential
//! path asks, the sessions a freeze must stop, callback-token invalidation at run
//! end and at freeze, and the cancel marker. Every test uses its own tenant, user
//! and session ids, so it passes on a database holding other suites' rows; the one
//! global freeze is lifted again before its test ends.
@test_module
package CloudAgents.FreezeStoreTests

import Std.Core
import Db as LyricDb
import Std.Environment
import Std.Testing
import Std.Uuid
import CloudAgents.Auth
import CloudAgents.Db
import CloudAgents.Freeze
import CloudAgents.Pg
import CloudAgents.Scope
import CloudAgents.Pg.Migrate
import CloudAgents.Pg.SelfCheck
import CloudAgents.PgStore.Freezes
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
  println("SKIP: kill switch store tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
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

func ensureTenant(tenantId: in String): Unit {
  val conn = match CloudAgents.Pg.connectService() {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  defer {
    conn.close()
  }
  match conn.execute(LyricDb.sql("INSERT INTO tenants (id, name, kind) VALUES (@p0, @p0, 'personal') ON CONFLICT (id) DO NOTHING"), [tenantId]) {
    case Ok(_) -> ()
    case Err(e) -> panic("tenant insert failed: " + e.message)
  }
}

/// A fresh tenant and user acting in it.
func fresh(): CloudAgents.Pg.TenantScope {
  val sc = CloudAgents.Pg.personalScope("gh-fz-" + uid())
  ensureTenant(sc.tenantId)
  return sc
}

func sameTenantOtherUser(sc: in CloudAgents.Pg.TenantScope): CloudAgents.Pg.TenantScope {
  return CloudAgents.Scope.TenantScope(tenantId = sc.tenantId, userId = "gh-fz-other-" + uid())
}

func mk(id: in String): AgentSession {
  return makeAgentSession(
    sessionId = id,
    repoUrl = "https://github.com/acme/" + id,
    branch = "main",
    containerId = "",
    harness = "claude",
    model = "m1",
    nativeSessionId = id
  )
}

func add(sc: in CloudAgents.Pg.TenantScope, id: in String): Unit {
  match CloudAgents.SessionStore.addSession(mk(id), sc) {
    case Ok(_) -> ()
    case Err(e) -> panic("addSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func setContainer(sc: in CloudAgents.Pg.TenantScope, id: in String, container: in String): Unit {
  match CloudAgents.SessionStore.updateSessionContainerFor(id, sc, container) {
    case Ok(_) -> ()
    case Err(e) -> panic("container update failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func begin(sc: in CloudAgents.Pg.TenantScope, id: in String): Bool {
  return match CloudAgents.SessionStore.tryBeginRun(id, sc) {
    case Ok(b) -> b
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func key(kind: in String, tenantId: in String, userId: in String): FreezeKey {
  return match validateKey(kind, tenantId, userId) {
    case Ok(k) -> k
    case Err(e) -> panic("bad key: " + e)
  }
}

func freeze(k: in FreezeKey, role: in String): Bool {
  return match CloudAgents.PgStore.Freezes.setFreeze(k, "tester", role, "test " + uid()) {
    case Ok(was) -> was
    case Err(e) -> panic("setFreeze failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func lift(k: in FreezeKey): Bool {
  return liftAs(k, "operator").lifted
}

func liftAs(k: in FreezeKey, role: in String): CloudAgents.PgStore.Freezes.LiftResult {
  return match CloudAgents.PgStore.Freezes.clearFreeze(k, "tester", role) {
    case Ok(b) -> b
    case Err(e) -> panic("clearFreeze failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func allowed(sc: in CloudAgents.Pg.TenantScope): Bool {
  return CloudAgents.PgStore.Freezes.gate(sc.tenantId, sc.userId).allowed
}

func scopeSessions(k: in FreezeKey): slice[CloudAgents.PgStore.Freezes.SessionRef] {
  return match CloudAgents.PgStore.Freezes.sessionsInScope(k, 5000) {
    case Ok(v) -> v
    case Err(e) -> panic("sessionsInScope failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func hasSession(refs: in slice[CloudAgents.PgStore.Freezes.SessionRef], id: in String): Bool {
  for r in refs {
    if r.id == id {
      return true
    }
  }
  return false
}

func tokenHash(id: in String): String {
  return match CloudAgents.SessionStore.callbackTokenHashForSession(id) {
    case Ok(Some(h)) -> h
    case Ok(None) -> "<none>"
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func mint(sc: in CloudAgents.Pg.TenantScope, id: in String): String {
  return match CloudAgents.SessionStore.mintCallbackToken(id, sc) {
    case Ok(t) -> t
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

// ─── State and history ───────────────────────────────────────────────────────
test "freeze and unfreeze are durable, idempotent, and leave a history" {
  if not live() {
    return
  }
  val sc = fresh()
  val k = key("tenant", sc.tenantId, "")
  assertFalse(freeze(k, "owner"), "the first freeze changes state")
  assertTrue(freeze(k, "owner"), "freezing again reports it was already frozen")
  match CloudAgents.PgStore.Freezes.currentState(k) {
    case Ok(Some(f)) -> {
      assertEqual(f.frozenBy, "tester", "who froze it is recorded")
      assertFalse(f.byOperator, "placed by a tenant admin")
      assertTrue(f.frozenAt.length > 0, "when is recorded")
    }
    case Ok(None) -> assertTrue(false, "the freeze must be active")
    case Err(e) -> assertTrue(false, CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(freeze(k, "operator"), "an operator re-freeze reports already frozen")
  match CloudAgents.PgStore.Freezes.currentState(k) {
    case Ok(Some(f)) -> assertTrue(f.byOperator, "an operator re-freeze marks it operator-placed")
    case _ -> assertTrue(false, "still active")
  }
  assertTrue(lift(k), "the first unfreeze lifts it")
  assertFalse(lift(k), "unfreezing twice is a no-op")
  match CloudAgents.PgStore.Freezes.currentState(k) {
    case Ok(None) -> assertTrue(true, "no active freeze after the lift")
    case _ -> assertTrue(false, "the freeze must be gone")
  }
  assertFalse(freeze(k, "owner"), "a lifted scope can be frozen again")
  assertTrue(lift(k), "and lifted again")
}

test "the service role can append to the freeze history but not change it" {
  if not live() {
    return
  }
  val sc = fresh()
  val k = key("tenant", sc.tenantId, "")
  freeze(k, "owner")
  lift(k)
  val conn = match CloudAgents.Pg.connectService() {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  defer {
    conn.close()
  }
  val mine: slice[String] = [sc.tenantId]
  val rows = match conn.query(LyricDb.sql("SELECT action FROM freeze_history WHERE tenant_id = @p0 ORDER BY id"), mine) {
    case Ok(r) -> r
    case Err(e) -> panic("SELECT must work: " + e.message)
  }
  assertEqualInt(rows.length.toInt(), 2, "a freeze and an unfreeze are in the history")
  assertEqual(LyricDb.dbGetString(rows[0], "action"), "freeze", "freeze first")
  assertEqual(LyricDb.dbGetString(rows[1], "action"), "unfreeze", "then unfreeze")
  match conn.execute(LyricDb.sql("UPDATE freeze_history SET actor = 'x' WHERE tenant_id = @p0"), mine) {
    case Ok(_) -> assertTrue(false, "UPDATE must be denied")
    case Err(e) -> assertTrue(e.message.contains("permission denied"), "UPDATE denied, got: " + e.message)
  }
  match conn.execute(LyricDb.sql("DELETE FROM freeze_history WHERE tenant_id = @p0"), mine) {
    case Ok(_) -> assertTrue(false, "DELETE must be denied")
    case Err(e) -> assertTrue(e.message.contains("permission denied"), "DELETE denied, got: " + e.message)
  }
  match conn.execute(LyricDb.sql("DELETE FROM freezes WHERE tenant_id = @p0"), mine) {
    case Ok(_) -> assertTrue(false, "DELETE on the state table must be denied")
    case Err(e) -> assertTrue(e.message.contains("permission denied"), "state rows are never deleted, got: " + e.message)
  }
}

test "the startup self-check passes with the kill-switch tables in place" {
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
    case Ok(_) -> assertTrue(true, "self-check passes")
    case Err(m) -> assertTrue(false, "self-check failed: " + m)
  }
}

// ─── The gate ────────────────────────────────────────────────────────────────
test "a tenant freeze refuses that tenant's users and nobody else" {
  if not live() {
    return
  }
  val a = fresh()
  val a2 = sameTenantOtherUser(a)
  val b = fresh()
  assertTrue(allowed(a), "open before the freeze")
  val k = key("tenant", a.tenantId, "")
  freeze(k, "owner")
  defer {
    lift(k)
  }
  assertFalse(allowed(a), "the tenant's user is refused")
  assertFalse(allowed(a2), "another user of the tenant is refused")
  assertTrue(allowed(b), "another tenant is not")
  val g = CloudAgents.PgStore.Freezes.gate(a.tenantId, a.userId)
  assertTrue(g.frozen, "reported as frozen, not as an unreadable state")
  assertTrue(g.message.startsWith("frozen:"), "the refusal names the kill switch")
  lift(k)
  assertTrue(allowed(a), "open again after the unfreeze")
}

test "a user freeze in a tenant refuses that user there and only there" {
  if not live() {
    return
  }
  val a = fresh()
  val org = "org-" + uid()
  val inOrg = CloudAgents.Scope.TenantScope(tenantId = org, userId = a.userId)
  val otherInOrg = CloudAgents.Scope.TenantScope(tenantId = org, userId = "gh-fz-other-" + uid())
  val k = key("user", org, a.userId)
  freeze(k, "owner")
  defer {
    lift(k)
  }
  assertFalse(allowed(inOrg), "the frozen user is refused in the tenant")
  assertTrue(allowed(otherInOrg), "another user of the tenant is not")
  assertTrue(allowed(a), "the same user in their personal tenant is not (a tenant-bound freeze)")
}

test "a user freeze with no tenant refuses that user in every tenant" {
  if not live() {
    return
  }
  val a = fresh()
  val elsewhere = CloudAgents.Scope.TenantScope(tenantId = "org-" + uid(), userId = a.userId)
  val k = key("user", "", a.userId)
  freeze(k, "operator")
  defer {
    lift(k)
  }
  assertFalse(allowed(a), "refused in the personal tenant")
  assertFalse(allowed(elsewhere), "refused in another tenant")
  assertTrue(allowed(sameTenantOtherUser(a)), "another user is not")
}

test "a global freeze refuses everyone until lifted" {
  if not live() {
    return
  }
  val a = fresh()
  val b = fresh()
  val k = key("global", "", "")
  freeze(k, "operator")
  defer {
    lift(k)
  }
  assertFalse(allowed(a), "tenant A refused")
  assertFalse(allowed(b), "tenant B refused")
  assertTrue(lift(k), "lifted")
  assertTrue(allowed(a), "tenant A open again")
  assertTrue(allowed(b), "tenant B open again")
}

test "gateFrom is the pure decision over the rows read" {
  val none: slice[ActiveFreeze] = []
  assertTrue(CloudAgents.PgStore.Freezes.gateFrom(none, "t", "u").allowed, "no freezes: allowed")
  val one: slice[ActiveFreeze] = [
    ActiveFreeze(kind = "tenant", tenantId = "t", userId = "", reason = "", frozenBy = "x", frozenAt = "", byOperator = false, placedByRole = "owner")
  ]
  assertFalse(CloudAgents.PgStore.Freezes.gateFrom(one, "t", "u").allowed, "a matching freeze refuses")
  assertTrue(CloudAgents.PgStore.Freezes.gateFrom(one, "other", "u").allowed, "a non-matching one does not")
}

// ─── What a freeze must stop ─────────────────────────────────────────────────
test "sessionsInScope finds RUNNING sessions and no idle ones, by scope" {
  if not live() {
    return
  }
  val a = fresh()
  val a2 = sameTenantOtherUser(a)
  val b = fresh()
  val running = "s-run-" + uid()
  val starting = "s-start-" + uid()
  val idle = "s-idle-" + uid()
  val otherUser = "s-ou-" + uid()
  val otherTenant = "s-ot-" + uid()
  add(a, running)
  add(a, starting)
  add(a, idle)
  add(a2, otherUser)
  add(b, otherTenant)
  assertTrue(begin(a, running), "claim")
  setContainer(a, running, "ctr-" + uid())
  assertTrue(begin(a, starting), "claim a run that has no container yet")
  assertTrue(begin(a2, otherUser), "claim")
  setContainer(a2, otherUser, "ctr-" + uid())
  assertTrue(begin(b, otherTenant), "claim")
  setContainer(b, otherTenant, "ctr-" + uid())
  val tenantRefs = scopeSessions(key("tenant", a.tenantId, ""))
  assertTrue(hasSession(tenantRefs, running), "the running session is listed")
  assertTrue(hasSession(tenantRefs, starting), "a run with no container yet is listed too")
  assertFalse(hasSession(tenantRefs, idle), "an idle session is not")
  assertTrue(hasSession(tenantRefs, otherUser), "another user of the tenant is")
  assertFalse(hasSession(tenantRefs, otherTenant), "another tenant is not")
  for r in tenantRefs {
    if r.id == running {
      assertTrue(r.containerId.startsWith("ctr-"), "the container id is returned")
      assertEqual(r.tenantId, a.tenantId, "with its tenant")
      assertEqual(r.userId, a.userId, "and its owner")
    }
    if r.id == starting {
      assertEqual(r.containerId, "", "no container yet")
    }
  }
  val userRefs = scopeSessions(key("user", a.tenantId, a.userId))
  assertTrue(hasSession(userRefs, running), "a user freeze lists that user's session")
  assertFalse(hasSession(userRefs, otherUser), "and not another user's")
  val everywhere = scopeSessions(key("user", "", a.userId))
  assertTrue(hasSession(everywhere, running), "a user freeze in every tenant lists their sessions")
  val global = scopeSessions(key("global", "", ""))
  assertTrue(hasSession(global, running), "global: tenant A")
  assertTrue(hasSession(global, otherTenant), "global: tenant B")
  assertFalse(hasSession(global, idle), "global: still no idle session")
  unit(CloudAgents.SessionStore.endRun(running, a))
  assertFalse(hasSession(scopeSessions(key("tenant", a.tenantId, "")), running), "a finished run is not listed")
}

func unit(r: in Result[Unit, CloudAgents.Db.DbError]): Unit {
  match r {
    case Ok(_) -> ()
    case Err(e) -> panic("store call failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

// ─── Callback tokens ─────────────────────────────────────────────────────────
test "a callback token dies when its run ends" {
  if not live() {
    return
  }
  val sc = fresh()
  val id = "s-tok-" + uid()
  add(sc, id)
  assertTrue(begin(sc, id), "claim")
  val token = mint(sc, id)
  assertTrue(authorizeCallback("Bearer " + token, tokenHash(id)), "the token works during the run")
  unit(CloudAgents.SessionStore.endRun(id, sc))
  assertFalse(authorizeCallback("Bearer " + token, tokenHash(id)), "the same token is refused once the run ended")
  assertEqual(tokenHash(id), "", "the stored hash is cleared")
  assertTrue(begin(sc, id), "the next run claims")
  val next = mint(sc, id)
  assertTrue(authorizeCallback("Bearer " + next, tokenHash(id)), "a new run gets a working token")
  assertFalse(authorizeCallback("Bearer " + token, tokenHash(id)), "and the old token still does not")
}

test "invalidating a session's token clears it, and only for its owner" {
  if not live() {
    return
  }
  val sc = fresh()
  val id = "s-inv-" + uid()
  add(sc, id)
  val token = mint(sc, id)
  val intruder = sameTenantOtherUser(sc)
  unit(CloudAgents.SessionStore.invalidateCallbackToken(id, intruder))
  assertTrue(authorizeCallback("Bearer " + token, tokenHash(id)), "another user's call changes nothing")
  unit(CloudAgents.SessionStore.invalidateCallbackToken(id, sc))
  assertFalse(authorizeCallback("Bearer " + token, tokenHash(id)), "the owner's call clears it")
  unit(CloudAgents.SessionStore.invalidateCallbackToken(id, sc))
  assertEqual(tokenHash(id), "", "twice is safe")
}

test "a freeze invalidates the callback tokens in its scope only" {
  if not live() {
    return
  }
  val a = fresh()
  val b = fresh()
  val ia = "s-fa-" + uid()
  val ib = "s-fb-" + uid()
  add(a, ia)
  add(b, ib)
  val ta = mint(a, ia)
  val tb = mint(b, ib)
  match CloudAgents.PgStore.Freezes.invalidateTokensInScope(key("tenant", a.tenantId, "")) {
    case Ok(n) -> assertEqualInt(n, 1, "one live token in the tenant")
    case Err(e) -> assertTrue(false, CloudAgents.Db.dbErrorMessage(e))
  }
  assertFalse(authorizeCallback("Bearer " + ta, tokenHash(ia)), "tenant A's token is dead")
  assertTrue(authorizeCallback("Bearer " + tb, tokenHash(ib)), "tenant B's token is untouched")
  match CloudAgents.PgStore.Freezes.invalidateTokensInScope(key("user", "", b.userId)) {
    case Ok(n) -> assertEqualInt(n, 1, "a user scope reaches that user's token")
    case Err(e) -> assertTrue(false, CloudAgents.Db.dbErrorMessage(e))
  }
  assertFalse(authorizeCallback("Bearer " + tb, tokenHash(ib)), "tenant B's token is dead after the user scope")
}

// ─── The cancel marker ───────────────────────────────────────────────────────
test "a cancel request marks the run in progress, and the next run starts clean" {
  if not live() {
    return
  }
  val sc = fresh()
  val id = "s-can-" + uid()
  add(sc, id)
  match CloudAgents.SessionStore.requestCancel(id, sc) {
    case Ok(b) -> assertFalse(b, "nothing to cancel while idle")
    case Err(e) -> assertTrue(false, CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(begin(sc, id), "claim")
  match CloudAgents.SessionStore.cancelRequested(id, sc) {
    case Ok(b) -> assertFalse(b, "not cancelled yet")
    case Err(e) -> assertTrue(false, CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.SessionStore.requestCancel(id, sc) {
    case Ok(b) -> assertTrue(b, "a run in progress can be cancelled before it has a container")
    case Err(e) -> assertTrue(false, CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.SessionStore.cancelRequested(id, sc) {
    case Ok(b) -> assertTrue(b, "the start path sees the cancel")
    case Err(e) -> assertTrue(false, CloudAgents.Db.dbErrorMessage(e))
  }
  val intruder = sameTenantOtherUser(sc)
  match CloudAgents.SessionStore.cancelRequested(id, intruder) {
    case Ok(b) -> assertFalse(b, "another user cannot read it")
    case Err(e) -> assertTrue(false, CloudAgents.Db.dbErrorMessage(e))
  }
  unit(CloudAgents.SessionStore.endRun(id, sc))
  assertTrue(begin(sc, id), "next run")
  match CloudAgents.SessionStore.cancelRequested(id, sc) {
    case Ok(b) -> assertFalse(b, "a new run is not born cancelled")
    case Err(e) -> assertTrue(false, CloudAgents.Db.dbErrorMessage(e))
  }
}

// ─── Fail closed, role-ranked lifting, history, run numbers ──────────────────
test "an unreadable kill-switch state refuses, and is not reported as frozen" {
  val failed: Result[slice[ActiveFreeze], CloudAgents.Db.DbError] = Err(error = CloudAgents.Db.ExecFailed(sql = "x", message = "connection lost"))
  val g = CloudAgents.PgStore.Freezes.gateOutcome(failed, "t", "u")
  assertFalse(g.allowed, "a read error refuses")
  assertFalse(g.frozen, "and does not claim a freeze")
  assertTrue(g.message.startsWith("frozen:"), "with the kill-switch message")
  val none: slice[ActiveFreeze] = []
  assertTrue(CloudAgents.PgStore.Freezes.gateOutcome(Ok(value = none), "t", "u").allowed, "a good empty read allows")
}

test "a freeze is lifted only by the role that placed it or a higher one, decided in the UPDATE" {
  if not live() {
    return
  }
  val sc = fresh()
  val k = key("user", sc.tenantId, "gh-fz-t-" + uid())
  freeze(k, "admin")
  val adminFirst = liftAs(k, "admin")
  assertTrue(adminFirst.lifted, "an admin lifts an admin's freeze")
  freeze(k, "admin")
  assertTrue(freeze(k, "owner"), "an owner freezing again reports already frozen")
  val byAdmin = liftAs(k, "admin")
  assertFalse(byAdmin.lifted, "the admin can no longer lift it: the owner took over as the placer")
  assertTrue(byAdmin.refused, "and is told so")
  freeze(k, "operator")
  assertTrue(liftAs(k, "owner").refused, "an owner cannot lift an operator's")
  assertTrue(liftAs(k, "operator").lifted, "the operator can")
  assertFalse(liftAs(k, "operator").lifted, "lifting twice is a no-op")
  assertFalse(liftAs(k, "operator").refused, "and not a refusal")
}

test "a lower role's freeze does not downgrade the placer" {
  if not live() {
    return
  }
  val sc = fresh()
  val k = key("tenant", sc.tenantId, "")
  freeze(k, "owner")
  assertTrue(freeze(k, "admin"), "already frozen")
  assertTrue(liftAs(k, "admin").refused, "still an owner's freeze: an admin cannot lift it")
  assertTrue(liftAs(k, "owner").lifted, "the owner can")
}

test "a direct UPDATE of freezes as the service role still leaves a history row" {
  if not live() {
    return
  }
  val sc = fresh()
  val k = key("tenant", sc.tenantId, "")
  freeze(k, "owner")
  val conn = match CloudAgents.Pg.connectService() {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  defer {
    conn.close()
  }
  val mine: slice[String] = [sc.tenantId]
  match conn.execute(LyricDb.sql("UPDATE freezes SET active = false, unfrozen_by = 'sneaky' WHERE tenant_id = @p0"), mine) {
    case Ok(_) -> assertTrue(true, "the grant allows the update")
    case Err(e) -> panic("direct update must be allowed to prove the trigger: " + e.message)
  }
  val rows = match conn.query(LyricDb.sql("SELECT action, actor FROM freeze_history WHERE tenant_id = @p0 ORDER BY id"), mine) {
    case Ok(r) -> r
    case Err(e) -> panic(e.message)
  }
  assertEqualInt(rows.length.toInt(), 2, "the freeze and the direct unfreeze are both in the history")
  assertEqual(LyricDb.dbGetString(rows[1], "action"), "unfreeze", "the second row is the unfreeze")
  assertEqual(LyricDb.dbGetString(rows[1], "actor"), "sneaky", "naming whoever the update claimed")
}

func ownerSql(stmtText: in String): Unit {
  val conn = match CloudAgents.Pg.connectDsn(Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "")) {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  defer {
    conn.close()
  }
  val none: slice[String] = []
  match conn.execute(LyricDb.unsafeRawSql(stmtText), none) {
    case Ok(_) -> ()
    case Err(e) -> panic(stmtText + ": " + e.message)
  }
}

test "the startup self-check refuses a service role that could change freeze_history" {
  if not live() {
    return
  }
  // The owner grants the privilege for the length of this test only (fixture DDL).
  ownerSql("GRANT UPDATE ON public.freeze_history TO cloudagents_app")
  defer {
    ownerSql("REVOKE UPDATE ON public.freeze_history FROM cloudagents_app")
  }
  val conn = match CloudAgents.Pg.connectService() {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  defer {
    conn.close()
  }
  match CloudAgents.Pg.SelfCheck.check(conn) {
    case Ok(_) -> assertTrue(false, "the self-check must refuse an updatable freeze_history")
    case Err(m) -> assertTrue(m.contains("freeze_history"), "names the table: " + m)
  }
}

test "a cancel aimed at one run cannot cancel the next" {
  if not live() {
    return
  }
  val sc = fresh()
  val id = "s-seq-" + uid()
  add(sc, id)
  assertTrue(begin(sc, id), "run A")
  val a = match CloudAgents.SessionStore.currentRunSeq(id, sc) {
    case Ok(Some(n)) -> n
    case _ -> panic("run A has a number")
  }
  unit(CloudAgents.SessionStore.endRun(id, sc))
  assertTrue(begin(sc, id), "run B")
  val b = match CloudAgents.SessionStore.currentRunSeq(id, sc) {
    case Ok(Some(n)) -> n
    case _ -> panic("run B has a number")
  }
  assertTrue(b > a, "the run number grows")
  match CloudAgents.SessionStore.requestCancelRun(id, sc, a) {
    case Ok(hit) -> assertFalse(hit, "a stale cancel for run A matches nothing")
    case Err(e) -> assertTrue(false, CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.SessionStore.cancelRequested(id, sc) {
    case Ok(c) -> assertFalse(c, "run B is untouched")
    case Err(e) -> assertTrue(false, CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.SessionStore.requestCancelRun(id, sc, b) {
    case Ok(hit) -> assertTrue(hit, "a cancel for the current run lands")
    case Err(e) -> assertTrue(false, CloudAgents.Db.dbErrorMessage(e))
  }
}

func execInScope(sc: in CloudAgents.Pg.TenantScope, stmtText: in String, params: in slice[String]): Unit {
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
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  match CloudAgents.Pg.commitUnit(tx) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
}

test "a recovered stranded run loses its callback token" {
  if not live() {
    return
  }
  val sc = fresh()
  val id = "s-str-" + uid()
  add(sc, id)
  assertTrue(begin(sc, id), "claim")
  val t = mint(sc, id)
  assertTrue(authorizeCallback("Bearer " + t, tokenHash(id)), "the token works during the run")
  execInScope(sc, "UPDATE sessions SET run_instance = 'sweeper-x' WHERE id = @p0", [id])
  val run = CloudAgents.SessionStore.StrandedRun(
    tenantScope = sc, sessionId = id, containerId = "", previousInstance = "gone", sweeper = "sweeper-x"
  )
  match CloudAgents.SessionStore.releaseStrandedRun(run) {
    case Ok(freed) -> assertTrue(freed, "the sweep frees the run")
    case Err(e) -> assertTrue(false, CloudAgents.Db.dbErrorMessage(e))
  }
  assertFalse(authorizeCallback("Bearer " + t, tokenHash(id)), "and its token is dead")
}

test "sessionsInScope lists sessions not yet handled by a freeze first, with their age" {
  if not live() {
    return
  }
  val sc = fresh()
  val handled = "s-h-" + uid()
  val fresh1 = "s-f-" + uid()
  add(sc, handled)
  add(sc, fresh1)
  assertTrue(begin(sc, handled), "claim")
  assertTrue(begin(sc, fresh1), "claim")
  match CloudAgents.SessionStore.requestCancel(handled, sc) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  execInScope(sc, "UPDATE sessions SET last_message_at = now() - interval '1 hour' WHERE id = @p0", [fresh1])
  val refs = scopeSessions(key("tenant", sc.tenantId, ""))
  assertEqualInt(refs.length.toInt(), 2, "two running sessions")
  assertEqual(refs[0].id, fresh1, "the unhandled one comes first")
  assertFalse(refs[0].cancelRequested, "and is not marked")
  assertTrue(refs[0].ageSeconds >= 3500, "its age is about an hour")
  assertTrue(refs[1].cancelRequested, "the handled one is marked and last")
}
