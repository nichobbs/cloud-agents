//! The auth middleware's decision for a hand-off service token (docs/handoff-token.md), over live
//! Postgres, through the real `CloudAgents.admitRequest`: admitted on exactly the allowed routes and
//! nowhere else, acting in its own organisation with the synthetic owner, only its own sessions,
//! refused (and recorded) when unknown, expired, revoked or off its routes, throttled when guessed,
//! refused by a freeze, and never stored in an event. Every test uses its own users, organisations
//! and a unique request source.
@test_module
package CloudAgents.HandoffAdmissionTests

import Std.Core
import Db as LyricDb
import Std.Environment
import Std.Testing
import Std.Uuid
import Web
import CloudAgents
import CloudAgents.Auth
import CloudAgents.Db
import CloudAgents.Freeze
import CloudAgents.Handlers
import CloudAgents.Handoff
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.PgStore.Freezes
import CloudAgents.PgStore.HandoffTokens
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.Tenancy
import CloudAgents.Scope
import extern System.Environment as Env

func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    migrate()
    clearAuthEnv()
    return true
  }
  assertTrue(
    Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1",
    "CLOUD_AGENTS_REQUIRE_LIVE_PG=1 but LYRIC_CONFIG_DB_CONNECTION_URL or CLOUD_AGENTS_MIGRATE_DATABASE_URL is not set"
  )
  println("SKIP: hand-off admission tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
  return false
}

func clearAuthEnv(): Unit {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MAINTENANCE_TOKEN", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MAINTENANCE_ALLOW_OPERATOR_TOKEN", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_WHITELIST", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_TRUSTED_PROXY_HOPS", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ALLOW_UNAUTHENTICATED", "")
  Env.SetEnvironmentVariable("CLOUDAGENTS_IMPORTS_ENABLED", "")
  Env.SetEnvironmentVariable("CLOUDAGENTS_HANDOFF_MAX_TOKENS_PER_ORG", "")
  Env.SetEnvironmentVariable("CLOUDAGENTS_HANDOFF_MAX_SESSIONS_PER_TOKEN_PER_DAY", "")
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

func ownerExec(statement: in String, params: in slice[String]): Unit {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  match conn.execute(LyricDb.sql(statement), params) {
    case Ok(_) -> ()
    case Err(e) -> panic("owner statement failed: " + e.message)
  }
}

func ownerScalar(statement: in String, params: in slice[String]): String {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val rows = match conn.query(LyricDb.sql(statement), params) {
    case Ok(r) -> r
    case Err(e) -> panic("owner query failed: " + e.message)
  }
  return LyricDb.dbGetString(rows[0], "v")
}

/// Run one statement as the service role inside a tenant's scope (test set-up on a tenant table).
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

func uid(): String {
  return Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

func newUser(tag: in String): String {
  val u = "t-ha-" + tag + "-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return u
}

func newOrg(ownerId: in String): String {
  return match CloudAgents.PgStore.Orgs.createNativeOrg(ownerId, "ha-" + uid().substring(0, 8)) {
    case Ok(o) -> o.id
    case Err(f) -> panic("createNativeOrg failed: " + CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
}

func mint(orgId: in String): CreatedHandoffToken {
  return match createHandoffToken(orgId, CloudAgents.Handoff.operatorMinter, "admission", 30, 5) {
    case Ok(HandoffCreated(c)) -> c
    case Ok(HandoffCapReached(n)) -> panic("cap reached at " + toString(n))
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

/// A token minted by `createdBy` (a user id: that person is its minter), or by the operator.
func mintAs(orgId: in String, createdBy: in String): CreatedHandoffToken {
  return match createHandoffToken(orgId, createdBy, "admission", 30, 5) {
    case Ok(HandoffCreated(c)) -> c
    case Ok(HandoffCapReached(n)) -> panic("cap reached at " + toString(n))
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func freezeUser(orgId: in String, userId: in String): CloudAgents.Freeze.FreezeKey {
  val key = CloudAgents.Freeze.FreezeKey(kind = CloudAgents.Freeze.scopeUser, tenantId = orgId, userId = userId)
  match CloudAgents.PgStore.Freezes.setFreeze(key, "operator", "operator", "handoff admission test") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  return key
}

func source(): String {
  return "203.0.113.77-" + uid().substring(0, 8)
}

/// A source the throttle can key on (it needs a parseable address; the other tests only read rows by it).
func ipv6Source(): String {
  return "2001:db8:f::" + uid().substring(0, 4) + ":" + uid().substring(0, 4)
}

func rowsBySource(src: in String): String {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = [src]
  val rows = match conn.query(LyricDb.sql("SELECT action || '|' || outcome || '|' || reason || '|' || mechanism || '|' || actor || '|' || COALESCE(tenant_id, '') || '|' || target AS line " + "FROM security_events WHERE source_xff_unverified = @p0 ORDER BY id"), params) {
    case Ok(r) -> r
    case Err(e) -> panic("query failed: " + e.message)
  }
  var acc = ""
  for r in rows {
    acc = acc + LyricDb.dbGetString(r, "line") + ";"
  }
  return acc
}

func rowsMentioning(needle: in String): Int {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = [needle]
  val rows = match conn.query(LyricDb.sql("SELECT count(*)::text AS n FROM security_events WHERE security_events::text LIKE '%' || @p0 || '%'"), params) {
    case Ok(r) -> r
    case Err(e) -> panic("query failed: " + e.message)
  }
  return if LyricDb.dbGetString(rows[0], "n") == "0" then 0 else 1
}

func admit(method: in String, path: in String, token: in String, src: in String): Option[Web.ApiError] {
  return CloudAgents.admitRequest(method, path, "Bearer " + token, "", src, "rangefinder/1")
}

func admitted(r: in Option[Web.ApiError]): Bool {
  return match r {
    case None -> true
    case Some(_) -> false
  }
}

func statusOf(r: in Option[Web.ApiError]): Int {
  return match r {
    case None -> 0
    case Some(e) -> e.status
  }
}

func newReq(branch: in String, spaceId: in String): CloudAgents.Handlers.CreateSessionRequest {
  return CloudAgents.Handlers.CreateSessionRequest(
    repoUrl = "https://github.com/acme/shop",
    branch = branch,
    harness = "claude",
    model = "claude-opus-4-8",
    spaceId = spaceId,
    area = ""
  )
}

/// Admit `token` on POST /api/sessions and create a session on `branch` as the request would.
func createAs(token: in String, branch: in String, src: in String): String {
  assertTrue(admitted(admit("POST", "/api/sessions", token, src)), "admitted on create")
  return match CloudAgents.Handlers.createSession(newReq(branch, "")) {
    case Ok(r) -> r.sessionId
    case Err(e) -> panic("create failed: " + toString(e.status) + " " + e.message)
  }
}

// ─── The allowed routes ──────────────────────────────────────────────────────
test "a token is admitted on exactly its routes, in its own organisation, as its synthetic owner" {
  if not live() {
    return
  }
  val owner = newUser("adm")
  val org = newOrg(owner)
  val c = mint(org)
  val src = source()
  val sid = createAs(c.token, "rf/PROJ-1-first", src)
  assertEqual(CloudAgents.Auth.currentMechanism(), "handoff_token", "mechanism stamped")
  assertEqual(CloudAgents.Auth.currentUserId(), CloudAgents.Handoff.userIdFor(c.info.id), "acts as the synthetic owner, never a user")
  assertEqual(CloudAgents.Auth.requestScope().tenantId, org, "acts in the token's organisation")
  assertEqual(CloudAgents.Auth.currentHandoffTokenId(), c.info.id, "the token id is stamped")
  assertTrue(admitted(admit("POST", "/api/sessions/" + sid + "/messages", c.token, src)), "send a message")
  assertTrue(admitted(admit("GET", "/api/sessions/" + sid, c.token, src)), "get the session")
  assertTrue(admitted(admit("GET", "/api/sessions/" + sid + "/events", c.token, src)), "read events")
  assertTrue(admitted(admit("GET", "/api/sessions/" + sid + "/credential-grants", c.token, src)), "read credential grants")
  assertTrue(admitted(admit("GET", "/api/sessions/" + sid + "/handoff-summary", c.token, src)), "read the hand-off summary")
  assertTrue(admitted(admit("GET", "/api/sessions/" + sid + "/ledger", c.token, src)), "read the ledger")
  val rows = rowsBySource(src)
  assertTrue(rows.contains("auth_success|success||handoff_token|" + CloudAgents.Handoff.userIdFor(c.info.id) + "|" + org + "|token:" + c.info.id), "success is recorded: " + rows)
  assertEqualInt(rowsMentioning(c.token), 0, "the token is never stored")
  assertEqualInt(rowsMentioning(c.token.substring(0, 12)), 0, "nor a prefix of it")
}

test "the request's organisation header is ignored: a token never acts in another organisation" {
  if not live() {
    return
  }
  val owner = newUser("hdr")
  val org = newOrg(owner)
  val other = newOrg(owner)
  val c = mint(org)
  val r = CloudAgents.admitRequest("GET", "/api/sessions/none/events", "Bearer " + c.token, other, source(), "rangefinder/1")
  assertEqual(CloudAgents.Auth.requestScope().tenantId, org, "still the token's organisation")
  // The unknown session is answered as 404 inside that organisation, not allowed through.
  assertEqualInt(statusOf(r), 404, "no such session")
}

// ─── Refused routes ──────────────────────────────────────────────────────────
test "every other route is refused 403 and recorded as not_allowed, never reaching maintenance, admin, orgs, credentials, vault or freeze" {
  if not live() {
    return
  }
  val org = newOrg(newUser("deny"))
  val c = mint(org)
  val src = source()
  val denied: slice[String] = [
    "GET /api/sessions",
    "DELETE /api/sessions/s1",
    "GET /api/sessions/s1/messages",
    "POST /api/sessions/s1/cancel",
    "POST /api/sessions/s1/profile",
    "POST /api/sessions/s1/ledger/feedback",
    "GET /api/ledger/inbox",
    "POST /api/admin/freeze",
    "POST /api/admin/unfreeze",
    "GET /api/orgs",
    "GET /api/orgs/" + org + "/handoff-tokens",
    "POST /api/orgs/" + org + "/handoff-tokens",
    "DELETE /api/orgs/" + org + "/handoff-tokens/" + c.info.id,
    "GET /api/credentials",
    "POST /api/credentials",
    "GET /api/profiles",
    "GET /api/security-events",
    "GET /api/spaces",
    "POST /api/imports/claude/sessions/abc/findings",
    "GET /api/me/github-app",
    "GET /api/orgs/" + org + "/model-credentials",
    "PUT /api/orgs/" + org + "/model-credentials/ANTHROPIC_API_KEY",
    "DELETE /api/orgs/" + org + "/model-credentials/ANTHROPIC_API_KEY",
    "POST /api/sessions/s1/handoff-summary",
    "PUT /api/sessions/s1/handoff-summary",
    "DELETE /api/sessions/s1/handoff-summary",
    "GET /api/sessions/s1/handoff-summary/",
    "GET /api/sessions/s1/handoff-summary/extra",
    "GET /api/sessions/s1/Handoff-Summary",
    "GET /api/sessions/s1/handoff_summary",
    "GET /api/handoff-summary",
    "GET /api/health-not-a-route"
  ]
  for entry in denied {
    val sp = entry.indexOf(" ")
    val method = entry.substring(0, sp)
    val path = entry.substring(sp + 1, entry.length.toInt() - sp - 1)
    assertEqualInt(statusOf(admit(method, path, c.token, src)), 403, "refused: " + entry)
  }
  val rows = rowsBySource(src)
  assertTrue(rows.contains("auth_failure|failure|not_allowed|handoff_token|" + CloudAgents.Handoff.userIdFor(c.info.id) + "|" + org + "|"), "recorded: " + rows)
  assertEqualInt(rowsMentioning(c.token), 0, "never stored")
}

test "maintenance routes answer 401 to a hand-off token and the operator token does not widen it" {
  if not live() {
    return
  }
  val c = mint(newOrg(newUser("mnt")))
  assertEqualInt(statusOf(admit("POST", "/api/maintenance/drain-graph-ingest", c.token, source())), 401, "maintenance")
  assertEqualInt(statusOf(admit("POST", "/api/maintenance/observe", c.token, source())), 401, "maintenance observe")
}

// ─── Unknown, expired, revoked ───────────────────────────────────────────────
test "an unknown token is 401 and a charged guess; once the source is over budget it is 429" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE", "3")
  val src = ipv6Source()
  var first = 0
  var throttled = 0
  var i = 0
  while i < 8 {
    val code = statusOf(admit("GET", "/api/sessions/s1", "rf_" + uid().replace("-", "") + uid().replace("-", ""), src))
    if i == 0 {
      first = code
    }
    if code == 429 {
      throttled = throttled + 1
    }
    i = i + 1
  }
  assertEqualInt(first, 401, "the first guess is an ordinary 401")
  assertTrue(throttled > 0, "a guessing source is throttled")
  val rows = rowsBySource(src)
  assertTrue(rows.contains("auth_failure|failure|invalid|handoff_token|"), "recorded as invalid: " + rows)
  assertTrue(rows.contains("auth_throttled"), "the throttle is recorded: " + rows)
  clearAuthEnv()
}

test "an expired token is refused 401 and recorded, without charging the source" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE", "2")
  val org = newOrg(newUser("expd"))
  val c = mint(org)
  ownerExec("UPDATE handoff_tokens SET expires_at = now() - interval '1 second' WHERE id = @p0", [c.info.id])
  val src = ipv6Source()
  var i = 0
  while i < 6 {
    assertEqualInt(statusOf(admit("GET", "/api/sessions/s1", c.token, src)), 401, "expired is 401, never 429")
    i = i + 1
  }
  val rows = rowsBySource(src)
  assertTrue(rows.contains("handoff_token|"), "recorded: " + rows)
  assertTrue(rows.contains("token:" + c.info.id + ":expired"), "names the token and the reason: " + rows)
  assertFalse(rows.contains("auth_throttled"), "an expired token is not a guess")
  assertEqualInt(rowsMentioning(c.token), 0, "never stored")
  clearAuthEnv()
}

test "a revoked token is refused 401 and recorded, without charging the source" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE", "2")
  val org = newOrg(newUser("revd"))
  val c = mint(org)
  val src = ipv6Source()
  assertTrue(admitted(admit("POST", "/api/sessions", c.token, src)), "works before revocation")
  match revokeHandoffToken(org, c.info.id) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  var i = 0
  while i < 6 {
    assertEqualInt(statusOf(admit("POST", "/api/sessions", c.token, src)), 401, "revoked is 401, never 429")
    i = i + 1
  }
  val rows = rowsBySource(src)
  assertTrue(rows.contains("token:" + c.info.id + ":revoked"), "names the token and the reason: " + rows)
  assertFalse(rows.contains("auth_throttled"), "a revoked token is not a guess")
  clearAuthEnv()
}

// ─── Branch and own sessions ─────────────────────────────────────────────────
test "createSession through a token requires an rf/ branch and refuses a feature space; the session belongs to the token" {
  if not live() {
    return
  }
  val org = newOrg(newUser("br"))
  val c = mint(org)
  val src = source()
  assertTrue(admitted(admit("POST", "/api/sessions", c.token, src)), "admitted")
  match CloudAgents.Handlers.createSession(newReq("main", "")) {
    case Ok(_) -> assertTrue(false, "main must be refused")
    case Err(e) -> assertEqualInt(e.status, 400, "main is 400")
  }
  match CloudAgents.Handlers.createSession(newReq("rf/PROJ-1-x/extra", "")) {
    case Ok(_) -> assertTrue(false, "a nested slug must be refused")
    case Err(e) -> assertEqualInt(e.status, 400, "a malformed branch is 400")
  }
  match CloudAgents.Handlers.createSession(newReq("rf/PROJ-2-ok", "some-space")) {
    case Ok(_) -> assertTrue(false, "a space must be refused")
    case Err(e) -> assertEqualInt(e.status, 400, "a space is 400")
  }
  val sid = match CloudAgents.Handlers.createSession(newReq("rf/PROJ-3-fine", "")) {
    case Ok(r) -> r.sessionId
    case Err(e) -> panic("a valid branch failed: " + e.message)
  }
  assertTrue(admitted(admit("GET", "/api/sessions/" + sid, c.token, src)), "the creator reads it back")
  match CloudAgents.Handlers.getSessionHandler(sid) {
    case Ok(body) -> assertTrue(body.contains("rf/PROJ-3-fine"), "the branch is reported")
    case Err(e) -> assertTrue(false, "own session must be readable: " + e.message)
  }
}

test "a token cannot reach a session created by another token, by a user, or in another organisation: 404 on every read and write" {
  if not live() {
    return
  }
  val owner = newUser("iso")
  val org = newOrg(owner)
  val otherOrg = newOrg(newUser("isoX"))
  val a = mint(org)
  val b = mint(org)
  val x = mint(otherOrg)
  val src = source()
  val sid = createAs(a.token, "rf/PROJ-9-mine", src)
  val paths: slice[String] = [
    "GET /api/sessions/" + sid,
    "GET /api/sessions/" + sid + "/events",
    "GET /api/sessions/" + sid + "/credential-grants",
    "GET /api/sessions/" + sid + "/handoff-summary",
    "GET /api/sessions/" + sid + "/ledger",
    "POST /api/sessions/" + sid + "/messages"
  ]
  for entry in paths {
    val sp = entry.indexOf(" ")
    val method = entry.substring(0, sp)
    val path = entry.substring(sp + 1, entry.length.toInt() - sp - 1)
    assertTrue(admitted(admit(method, path, a.token, src)), "the creator is admitted: " + entry)
    assertEqualInt(statusOf(admit(method, path, b.token, src)), 404, "another token in the same organisation: " + entry)
    assertEqualInt(statusOf(admit(method, path, x.token, src)), 404, "a token of another organisation: " + entry)
  }
}

// ─── Freeze ──────────────────────────────────────────────────────────────────
test "a frozen organisation refuses a token that would start work but still lets it read" {
  if not live() {
    return
  }
  val owner = newUser("frz")
  val org = newOrg(owner)
  val c = mint(org)
  val src = source()
  val sid = createAs(c.token, "rf/PROJ-5-freeze", src)
  val key = CloudAgents.Freeze.FreezeKey(kind = CloudAgents.Freeze.scopeTenant, tenantId = org, userId = "")
  match CloudAgents.PgStore.Freezes.setFreeze(key, "operator", "operator", "handoff admission test") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(statusOf(admit("POST", "/api/sessions", c.token, src)), 403, "create is refused while frozen")
  assertEqualInt(statusOf(admit("POST", "/api/sessions/" + sid + "/messages", c.token, src)), 403, "send is refused while frozen")
  assertTrue(admitted(admit("GET", "/api/sessions/" + sid, c.token, src)), "reading is still allowed")
  assertTrue(admitted(admit("GET", "/api/sessions/" + sid + "/events", c.token, src)), "events are still readable")
  val rows = rowsBySource(src)
  assertTrue(rows.contains("auth_failure|failure|frozen|handoff_token|"), "the refusal is recorded as frozen: " + rows)
  match CloudAgents.PgStore.Freezes.clearFreeze(key, "operator", "operator") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(admitted(admit("POST", "/api/sessions", c.token, src)), "admitted again once lifted")
}

// ─── The minter (#1436) ──────────────────────────────────────────────────────
test "a token whose minter is no longer an owner or admin is refused 401 as minter_inactive, uncharged, and works again when restored" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE", "2")
  val owner = newUser("minter")
  val org = newOrg(owner)
  val c = mintAs(org, owner)
  val src = ipv6Source()
  assertTrue(admitted(admit("POST", "/api/sessions", c.token, src)), "admitted while the minter is the owner")
  ownerExec("UPDATE memberships SET role = 'member' WHERE tenant_id = @p0 AND user_id = @p1", [org, owner])
  var i = 0
  while i < 6 {
    assertEqualInt(statusOf(admit("GET", "/api/sessions/s1", c.token, src)), 401, "refused 401, never 429, once the minter is a plain member")
    i = i + 1
  }
  val rows = rowsBySource(src)
  assertTrue(rows.contains("auth_failure|failure|minter_inactive|handoff_token|token:" + c.info.id + ":minter_inactive"), "its own audit reason: " + rows)
  assertFalse(rows.contains("auth_throttled"), "a genuine token is not a guess")
  assertEqualInt(rowsMentioning(c.token), 0, "never stored")
  // Refused, not revoked: nothing was written to the token, so restoring the role restores it.
  assertEqual(ownerScalar("SELECT CASE WHEN revoked_at IS NULL THEN 'live' ELSE 'revoked' END AS v FROM handoff_tokens WHERE id = @p0", [c.info.id]), "live", "not revoked")
  ownerExec("UPDATE memberships SET role = 'admin' WHERE tenant_id = @p0 AND user_id = @p1", [org, owner])
  assertTrue(admitted(admit("POST", "/api/sessions", c.token, src)), "an admin minter is enough")
  ownerExec("DELETE FROM memberships WHERE tenant_id = @p0 AND user_id = @p1", [org, owner])
  assertEqualInt(statusOf(admit("POST", "/api/sessions", c.token, src)), 401, "a removed minter is refused")
  clearAuthEnv()
}

test "a token the operator minted does not depend on any membership" {
  if not live() {
    return
  }
  val org = newOrg(newUser("opm"))
  val c = mint(org)
  assertTrue(admitted(admit("POST", "/api/sessions", c.token, source())), "operator-minted tokens have no minter to check")
}

test "a user-scope freeze on the minter stops the token's new work, not its reads, and the operator-minted token is unaffected" {
  if not live() {
    return
  }
  val owner = newUser("ufrz")
  val org = newOrg(owner)
  val c = mintAs(org, owner)
  val other = mint(org)
  val src = source()
  val sid = createAs(c.token, "rf/PROJ-6-userfreeze", src)
  val key = freezeUser(org, owner)
  assertEqualInt(statusOf(admit("POST", "/api/sessions", c.token, src)), 403, "create is refused while the minter is frozen")
  assertEqualInt(statusOf(admit("POST", "/api/sessions/" + sid + "/messages", c.token, src)), 403, "send is refused while the minter is frozen")
  assertTrue(admitted(admit("GET", "/api/sessions/" + sid, c.token, src)), "reading is still allowed")
  assertTrue(admitted(admit("POST", "/api/sessions", other.token, src)), "a token nobody minted is not that person's")
  val rows = rowsBySource(src)
  assertTrue(rows.contains("auth_failure|failure|frozen|handoff_token|"), "recorded as frozen: " + rows)
  match CloudAgents.PgStore.Freezes.clearFreeze(key, "operator", "operator") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(admitted(admit("POST", "/api/sessions", c.token, src)), "admitted again once lifted")
}

// ─── The per-token session cap (#1437) ───────────────────────────────────────
test "a token may create at most the configured number of sessions in 24 hours; another token and the reads are unaffected" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUDAGENTS_HANDOFF_MAX_SESSIONS_PER_TOKEN_PER_DAY", "2")
  val org = newOrg(newUser("cap"))
  val c = mint(org)
  val other = mint(org)
  val src = source()
  val first = createAs(c.token, "rf/PROJ-7-one", src)
  val second = createAs(c.token, "rf/PROJ-7-two", src)
  assertEqualInt(statusOf(admit("POST", "/api/sessions", c.token, src)), 429, "the third creation is refused")
  assertTrue(admitted(admit("POST", "/api/sessions/" + first + "/messages", c.token, src)), "sending to an existing session is not counted")
  assertTrue(admitted(admit("GET", "/api/sessions/" + second, c.token, src)), "reading is unaffected")
  assertTrue(admitted(admit("POST", "/api/sessions", other.token, src)), "another token has its own count")
  val rows = rowsBySource(src)
  assertTrue(rows.contains("auth_failure|failure|throttled|handoff_token|"), "the refusal is recorded: " + rows)
  // Sessions older than a day fall out of the window.
  val sc = CloudAgents.Scope.TenantScope(tenantId = org, userId = CloudAgents.Handoff.userIdFor(c.info.id))
  execInScope(sc, "UPDATE sessions SET created_at = now() - interval '25 hours' WHERE user_id = @p0", [sc.userId])
  assertTrue(admitted(admit("POST", "/api/sessions", c.token, src)), "admitted once the old sessions are past 24 hours")
  clearAuthEnv()
}
