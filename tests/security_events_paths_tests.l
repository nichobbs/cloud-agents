//! Each audited action, from its real code path, over live Postgres
//! (docs/security-events.md): the organisation, credential, import-token and
//! secret handlers, and the auth middleware's decision (`admitRequest`) for every
//! authentication mechanism. Also: no secret value, bearer or token ever lands
//! in a stored row. Every test uses its own users and unique markers.
//!
//! Not covered by a test that reaches the real code path (the writer API only):
//! `org_github_connect` (the handler calls GitHub), `freeze` and `unfreeze`
//! (reserved, nothing writes them yet). See docs/security-events.md "Coverage".
@test_module
package CloudAgents.SecurityEventsPathsTests

import Std.Core
import Db as LyricDb
import Std.Environment
import Std.Testing
import Std.Uuid
import Web
import CloudAgents
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.Callbacks
import CloudAgents.Credentials
import CloudAgents.Crypto
import CloudAgents.Db
import CloudAgents.ImportHandlers
import CloudAgents.Orgs
import CloudAgents.OrgSync
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.PgStore.Imports
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.SecurityEvents
import CloudAgents.PgStore.Tenancy
import CloudAgents.Repository
import CloudAgents.Scope
import CloudAgents.SessionStore
import CloudAgents.SecurityEvents
import extern System.Environment as Env

val testKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    migrate()
    Env.SetEnvironmentVariable("ENCRYPTION_KEY", testKey)
    clearAuthEnv()
    return true
  }
  assertTrue(
    Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1",
    "CLOUD_AGENTS_REQUIRE_LIVE_PG=1 but LYRIC_CONFIG_DB_CONNECTION_URL or CLOUD_AGENTS_MIGRATE_DATABASE_URL is not set"
  )
  println("SKIP: security event path tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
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
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ALLOW_UNAUTHENTICATED", "")
  Env.SetEnvironmentVariable("CLOUDAGENTS_IMPORTS_ENABLED", "")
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

func newUserWithLogin(tag: in String): String {
  val u = newUser(tag)
  val login = "sp" + uid().substring(0, 12)
  match CloudAgents.PgStore.Orgs.recordGitHubLogin(u, "", login) {
    case Ok(_) -> ()
    case Err(e) -> panic("recording login failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return u
}

func loginOf(userId: in String): String {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = [userId]
  val rows = match conn.query(LyricDb.sql("SELECT github_login AS l FROM users WHERE id = @p0"), params) {
    case Ok(r) -> r
    case Err(e) -> panic("login lookup failed: " + e.message)
  }
  return LyricDb.dbGetString(rows[0], "l")
}

/// Act as `userId` (personal tenant unless `tenantId` is given) with `mechanism`.
func actAs(userId: in String, tenantId: in String, mechanism: in String): Unit {
  // The middleware's order: request meta first (it clears the mechanism), then identity.
  CloudAgents.Auth.setRequestMeta("203.0.113.7", "paths-test/1.0")
  CloudAgents.Auth.setCurrentUserId(userId)
  if tenantId.length > 0 {
    CloudAgents.Auth.setCurrentTenantId(tenantId)
  }
  CloudAgents.Auth.setCurrentMechanism(mechanism)
}

/// Every row of the actor with `action`, as "tenant|outcome|reason|mechanism|target;" text.
func rowsOf(actor: in String, action: in String): String {
  val rows = match CloudAgents.PgStore.SecurityEvents.listEvents(
    CloudAgents.Audit.VisOperator(tenantFilter = ""),
    CloudAgents.PgStore.SecurityEvents.EventFilter(action = action, outcome = "", actor = actor, before = "", limit = 200)
  ) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  var acc = ""
  for r in rows {
    acc = acc + r.tenantId + "|" + r.outcome + "|" + r.reason + "|" + r.mechanism + "|" + r.target + "|" + r.source + "|" + r.userAgent + ";"
  }
  return acc
}

/// Every row with `source`, as "action|outcome|reason|mechanism|actor|tenant|target;" text.
func rowsBySource(source: in String): String {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = [source]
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

/// How many stored rows mention `needle` in any column.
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

func bodyOf(r: in Result[String, Web.ApiError], what: in String): String {
  return match r {
    case Ok(b) -> b
    case Err(e) -> panic(what + " failed with " + toString(e.status))
  }
}

func statusOf(r: in Result[String, Web.ApiError]): Int {
  return match r {
    case Ok(_) -> 200
    case Err(e) -> e.status
  }
}

func admitted(r: in Option[Web.ApiError]): Bool {
  return match r {
    case None -> true
    case Some(_) -> false
  }
}

func refusedWith(r: in Option[Web.ApiError]): Int {
  return match r {
    case None -> 0
    case Some(e) -> e.status
  }
}

// ─── Organisations, invitations, graph-ingest token ──────────────────────────
test "organisation actions each write an event from the real handler, and refusals are recorded" {
  if not live() {
    return
  }
  val owner = newUserWithLogin("owner")
  val member = newUserWithLogin("member")
  val intruder = newUserWithLogin("intruder")

  actAs(owner, "", "github_oauth")
  val created = bodyOf(CloudAgents.Orgs.createOrgHandler(CloudAgents.Orgs.CreateOrgRequest(name = "audit-" + uid().substring(0, 8))), "createOrg")
  val org = jsonString(created, "id")
  assertTrue(org.startsWith("native:"), "org id: " + org)
  assertTrue(rowsOf(owner, "org_create").contains(org + "|success||github_oauth|org:" + org), "org_create row: " + rowsOf(owner, "org_create"))

  val invited = bodyOf(
    CloudAgents.Orgs.createInvitationHandler(org, CloudAgents.Orgs.CreateInvitationRequest(githubLogin = loginOf(member), role = "member")),
    "createInvitation"
  )
  val invitationId = jsonString(invited, "id")
  val inviteToken = jsonString(invited, "token")
  assertTrue(inviteToken.length > 20, "an invitation token was issued")
  assertTrue(rowsOf(owner, "org_invitation_create").contains(org + "|success||github_oauth|invitation:" + invitationId), "invitation create row")

  actAs(member, "", "github_oauth")
  val accepted = CloudAgents.Orgs.acceptInvitationHandler(CloudAgents.Orgs.AcceptInvitationRequest(token = inviteToken))
  assertEqualInt(statusOf(accepted), 200, "accepted")
  assertTrue(rowsOf(member, "org_invitation_accept").contains(org + "|success||github_oauth|org:" + org + " role:member"), "accept row")

  // Permission probing: the member may not change roles; an outsider cannot see the org.
  actAs(member, "", "github_oauth")
  assertEqualInt(statusOf(CloudAgents.Orgs.setRoleHandler(org, owner, CloudAgents.Orgs.SetRoleRequest(role = "member"))), 403, "member refused")
  assertTrue(rowsOf(member, "org_member_role_change").contains(org + "|failure|not_allowed|github_oauth|"), "the refused attempt is recorded: " + rowsOf(member, "org_member_role_change"))
  actAs(intruder, "", "github_oauth")
  assertEqualInt(statusOf(CloudAgents.Orgs.removeMemberHandler(org, owner)), 404, "outsider refused")
  // A non-member's refusal is recorded with NO tenant (the attempted org is only in the target),
  // so a stranger cannot write into the victim organisation's trail.
  assertTrue(rowsOf(intruder, "org_member_remove").contains("|failure|not_allowed|github_oauth|user:" + owner + " org:" + org), "outsider attempt recorded without the org's tenant: " + rowsOf(intruder, "org_member_remove"))
  assertTrue(rowsOf(intruder, "org_member_remove").startsWith("|"), "the row has an empty tenant, not the victim org's")
  assertEqualInt(statusOf(CloudAgents.Orgs.setGraphIngestTokenHandler(org, CloudAgents.Orgs.SetGraphIngestTokenRequest(token = "SHOULD-NOT-STORE-FIXTURE"))), 404, "outsider cannot set the token")
  assertTrue(rowsOf(intruder, "graph_ingest_token_set").contains("|failure|not_allowed|github_oauth|org:" + org), "refused token set recorded without the org's tenant")
  assertFalse(rowsOf(intruder, "graph_ingest_token_set").startsWith(org), "no row in the victim org's tenant")

  actAs(owner, "", "github_oauth")
  assertEqualInt(statusOf(CloudAgents.Orgs.setRoleHandler(org, member, CloudAgents.Orgs.SetRoleRequest(role = "admin"))), 200, "promoted")
  assertTrue(rowsOf(owner, "org_member_role_change").contains(org + "|success||github_oauth|user:" + member + " role:admin"), "role change row")

  val tokenFixture = "INGEST-TOKEN-FIXTURE-" + uid()
  assertEqualInt(statusOf(CloudAgents.Orgs.setGraphIngestTokenHandler(org, CloudAgents.Orgs.SetGraphIngestTokenRequest(token = tokenFixture))), 200, "token set")
  assertTrue(rowsOf(owner, "graph_ingest_token_set").contains(org + "|success||github_oauth|org:" + org), "token set row")
  assertEqualInt(statusOf(CloudAgents.Orgs.clearGraphIngestTokenHandler(org)), 200, "token cleared")
  assertTrue(rowsOf(owner, "graph_ingest_token_clear").contains(org + "|success||github_oauth|org:" + org), "token clear row")

  val second = bodyOf(
    CloudAgents.Orgs.createInvitationHandler(org, CloudAgents.Orgs.CreateInvitationRequest(githubLogin = "someone-else", role = "member")),
    "createInvitation 2"
  )
  val secondId = jsonString(second, "id")
  assertEqualInt(statusOf(CloudAgents.Orgs.revokeInvitationHandler(org, secondId)), 200, "revoked")
  assertTrue(rowsOf(owner, "org_invitation_revoke").contains(org + "|success||github_oauth|invitation:" + secondId), "revoke row")

  assertEqualInt(statusOf(CloudAgents.Orgs.removeMemberHandler(org, member)), 200, "removed")
  assertTrue(rowsOf(owner, "org_member_remove").contains(org + "|success||github_oauth|user:" + member), "remove row")

  // The org's owner can read all of this through the read endpoint, scoped to the org.
  actAs(owner, org, "github_oauth")
  val read = CloudAgents.SecurityEvents.listEventsHandler(CloudAgents.SecurityEvents.EventsQuery(action = "", outcome = "", actor = "", before = "", limit = "200", tenant = ""))
  val readBody = bodyOf(read, "owner read")
  assertTrue(readBody.contains("org_member_remove") and readBody.contains("graph_ingest_token_set"), "owner reads the org's trail")
  assertFalse(readBody.contains(intruder), "the stranger's refused attempts are not in the victim org's trail")
  assertTrue(readBody.contains(member), "a refused MEMBER's attempt is (they hold a membership)")

  // No token, invitation token or setting value is in any row.
  assertEqualInt(rowsMentioning(tokenFixture), 0, "the graph ingest token value is never stored")
  assertEqualInt(rowsMentioning(inviteToken), 0, "the invitation token is never stored")
  assertEqualInt(rowsMentioning("SHOULD-NOT-STORE-FIXTURE"), 0, "a refused request's body is never stored")
}

// ─── Credentials ─────────────────────────────────────────────────────────────
test "credential create, update and delete each write an event naming the credential, never its value" {
  if not live() {
    return
  }
  val me = newUser("cred")
  actAs(me, "", "github_oauth")
  val v1 = "CRED-VALUE-ONE-" + uid()
  val v2 = "CRED-VALUE-TWO-" + uid()
  match CloudAgents.Credentials.putCredentialHandler(CloudAgents.Credentials.PutCredentialRequest(name = "AUDIT_CRED", value = v1)) {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "create failed: " + toString(e.status))
  }
  val personal = CloudAgents.Scope.personalTenantId(me)
  assertTrue(rowsOf(me, "credential_create").contains(personal + "|success||github_oauth|credential:AUDIT_CRED"), "create row: " + rowsOf(me, "credential_create"))
  match CloudAgents.Credentials.putCredentialHandler(CloudAgents.Credentials.PutCredentialRequest(name = "AUDIT_CRED", value = v2)) {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "update failed: " + toString(e.status))
  }
  assertTrue(rowsOf(me, "credential_update").contains("credential:AUDIT_CRED"), "an overwrite is an update")
  assertTrue(rowsOf(me, "credential_create").length.toInt() > 0 and rowsOf(me, "credential_update").length.toInt() > 0, "both kinds exist")
  match CloudAgents.Credentials.deleteCredentialHandler("AUDIT_CRED") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "delete failed: " + toString(e.status))
  }
  assertTrue(rowsOf(me, "credential_delete").contains("credential:AUDIT_CRED"), "delete row")
  // A refused write (reserved name) is not a credential change and writes nothing.
  match CloudAgents.Credentials.putCredentialHandler(CloudAgents.Credentials.PutCredentialRequest(name = "PATH", value = "x")) {
    case Ok(_) -> assertTrue(false, "reserved name must be refused")
    case Err(_) -> ()
  }
  assertFalse(rowsOf(me, "credential_create").contains("credential:PATH"), "a refused write leaves no create row")
  assertEqualInt(rowsMentioning(v1), 0, "the first value is never stored in the trail")
  assertEqualInt(rowsMentioning(v2), 0, "the second value is never stored in the trail")
}

// ─── Import tokens ───────────────────────────────────────────────────────────
test "import token mint and revoke each write an event; the secret is never stored" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUDAGENTS_IMPORTS_ENABLED", "1")
  val me = newUser("imp")
  actAs(me, "", "github_oauth")
  val minted = bodyOf(CloudAgents.ImportHandlers.createImportTokenHandler(CloudAgents.ImportHandlers.CreateImportTokenRequest(label = "audit-" + uid().substring(0, 6))), "mint")
  val secret = jsonString(minted, "secret")
  val tokenId = jsonString(minted, "id")
  assertTrue(secret.startsWith("cai_"), "a secret was issued")
  assertTrue(rowsOf(me, "import_token_create").contains("|success||github_oauth|token:" + tokenId), "mint row: " + rowsOf(me, "import_token_create"))
  match CloudAgents.ImportHandlers.revokeImportTokenHandler(tokenId) {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "revoke failed: " + toString(e.status))
  }
  assertTrue(rowsOf(me, "import_token_revoke").contains("|success||github_oauth|token:" + tokenId), "revoke row")
  assertEqualInt(rowsMentioning(secret), 0, "the import token secret is never stored")
  assertEqualInt(rowsMentioning(secret.substring(0, 12)), 0, "nor a prefix of it")
  clearAuthEnv()
}

// ─── Secret delivery ─────────────────────────────────────────────────────────
test "secret decision and delivery write events; the value is never stored; a bad callback token is a failed auth" {
  if not live() {
    return
  }
  val me = newUser("sec")
  actAs(me, "", "github_oauth")
  val sid = "sess-sp-" + uid()
  match CloudAgents.SessionStore.addSession(
    CloudAgents.SessionStore.makeAgentSession(
      sessionId = sid, repoUrl = "https://github.com/nic/repo", branch = "main", containerId = "", harness = "claude", model = "claude-opus-4-8", nativeSessionId = sid
    ),
    CloudAgents.Auth.requestScope()
  ) {
    case Ok(_) -> ()
    case Err(e) -> panic("addSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  val callbackToken = match CloudAgents.SessionStore.mintCallbackToken(sid, CloudAgents.Pg.personalScope(me)) {
    case Ok(t) -> t
    case Err(e) -> panic("mint failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  val secretValue = "SECRET-VALUE-FIXTURE-" + uid()
  match CloudAgents.Repository.putCredential(CloudAgents.Scope.userScope(me), "DELIVER_ME", secretValue) {
    case Ok(_) -> ()
    case Err(e) -> panic("putCredential failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
  val bearer = "Bearer " + callbackToken
  val req = match CloudAgents.Callbacks.createSecretRequestHandler(sid, bearer, CloudAgents.Callbacks.CreateSecretRequestRequest(name = "DELIVER_ME", reason = "push")) {
    case Ok(r) -> r
    case Err(e) -> panic("create failed " + toString(e.status))
  }
  match CloudAgents.Callbacks.answerSecretRequestHandler(sid, req.id, CloudAgents.Callbacks.AnswerSecretRequestRequest(decision = "approve")) {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "answer failed " + toString(e.status))
  }
  val personal = CloudAgents.Scope.personalTenantId(me)
  assertTrue(rowsOf(me, "secret_decision").contains(personal + "|success||github_oauth|credential:DELIVER_ME session:" + sid + " decision:approved"), "decision row: " + rowsOf(me, "secret_decision"))

  // The container polls with the callback bearer; the first poll after approval delivers.
  actAs(CloudAgents.Auth.operatorUserId(), "", "")
  match CloudAgents.Callbacks.getSecretRequestHandler(sid, req.id, bearer) {
    case Ok(d) -> assertEqual(d.value, secretValue, "the value reached the container")
    case Err(e) -> assertTrue(false, "poll failed " + toString(e.status))
  }
  val delivered = rowsOf(me, "secret_delivery")
  assertTrue(delivered.contains(personal + "|success||callback_token|credential:DELIVER_ME session:" + sid), "delivery row: " + delivered)
  // A repeat poll delivers nothing and records nothing more.
  match CloudAgents.Callbacks.getSecretRequestHandler(sid, req.id, bearer) {
    case Ok(d) -> assertEqual(d.value, "", "not delivered twice")
    case Err(e) -> assertTrue(false, "second poll failed " + toString(e.status))
  }
  assertEqualInt(delivered.length.toInt() - rowsOf(me, "secret_delivery").length.toInt(), 0, "no second delivery row")

  // A wrong or missing callback bearer is a failed authentication, never the value.
  val probe = "198.51.100." + uid()
  CloudAgents.Auth.setRequestMeta(probe, "probe/1")
  match CloudAgents.Callbacks.getSecretRequestHandler(sid, req.id, "Bearer WRONG-CALLBACK-FIXTURE") {
    case Ok(_) -> assertTrue(false, "a wrong callback token must be refused")
    case Err(e) -> assertEqualInt(e.status, 401, "401")
  }
  match CloudAgents.Callbacks.getSecretRequestHandler(sid, req.id, "") {
    case Ok(_) -> assertTrue(false, "a missing callback token must be refused")
    case Err(e) -> assertEqualInt(e.status, 401, "401")
  }
  val rows = rowsBySource(probe)
  assertTrue(rows.contains("auth_failure|failure|invalid|callback_token|anonymous||session:" + sid), "wrong callback token: " + rows)
  assertTrue(rows.contains("auth_failure|failure|missing|callback_token|anonymous||session:" + sid), "missing callback token: " + rows)

  assertEqualInt(rowsMentioning(secretValue), 0, "the secret value is never stored")
  assertEqualInt(rowsMentioning("WRONG-CALLBACK-FIXTURE"), 0, "a presented callback bearer is never stored")
  assertEqualInt(rowsMentioning(callbackToken), 0, "the real callback token is never stored")
}

// ─── Authentication: every mechanism, through the middleware's decision ─────
test "the operator token: a failed attempt and a successful use are recorded, with the source as sent" {
  if not live() {
    return
  }
  val opToken = "OP-TOKEN-FIXTURE-" + uid()
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", opToken)
  val src = "203.0.113.200-" + uid().substring(0, 8)
  // No credential, a malformed header, a wrong token.
  assertEqualInt(refusedWith(CloudAgents.admitRequest("GET", "/api/orgs", "", "", src, "ua-missing")), 401, "missing refused")
  assertEqualInt(refusedWith(CloudAgents.admitRequest("GET", "/api/orgs", "Basic abc", "", src, "ua-malformed")), 401, "malformed refused")
  assertEqualInt(refusedWith(CloudAgents.admitRequest("GET", "/api/orgs", "Bearer WRONG-BEARER-FIXTURE", "", src, "ua-invalid")), 401, "invalid refused")
  val failed = rowsBySource(src)
  assertTrue(failed.contains("auth_failure|failure|missing||anonymous||/api/orgs"), "missing, no mechanism: " + failed)
  assertTrue(failed.contains("auth_failure|failure|malformed||anonymous||/api/orgs"), "malformed: " + failed)
  assertTrue(failed.contains("auth_failure|failure|invalid|operator_token|anonymous||/api/orgs"), "invalid, mechanism attempted: " + failed)
  // Success.
  assertTrue(admitted(CloudAgents.admitRequest("GET", "/api/orgs", "Bearer " + opToken, "", src, "ua-ok")), "the operator token is admitted")
  assertEqual(CloudAgents.Auth.currentMechanism(), "operator_token", "the mechanism is stamped for the request")
  assertEqual(CloudAgents.Auth.currentSource(), src, "the source text is stamped for the request")
  val both = rowsBySource(src)
  assertTrue(both.contains("operator_token_use|success||operator_token|operator||"), "operator use row, no tenant: " + both)
  // Repeats within the window are not re-recorded.
  assertTrue(admitted(CloudAgents.admitRequest("GET", "/api/orgs", "Bearer " + opToken, "", src, "ua-ok")), "admitted again")
  assertEqual(rowsBySource(src), both, "a repeat from the same source writes no further row")
  // A new source does NOT make a new row: the source is client-controlled.
  val src2 = src + "-b"
  assertTrue(admitted(CloudAgents.admitRequest("GET", "/api/orgs", "Bearer " + opToken, "", src2, "ua-ok")), "admitted from another source")
  assertEqual(rowsBySource(src2), "", "a new (spoofable) source does not write another row inside the window")
  assertEqualInt(rowsMentioning("WRONG-BEARER-FIXTURE"), 0, "a presented bearer is never stored")
  assertEqualInt(rowsMentioning(opToken), 0, "the operator token is never stored")
  assertEqualInt(rowsMentioning("OP-TOKEN-FIXTURE"), 0, "nor a prefix of it")
  clearAuthEnv()
}

test "open mode and a deployment with auth not configured are recorded" {
  if not live() {
    return
  }
  val src = "203.0.113.201-" + uid().substring(0, 8)
  // Nothing configured: refused as not allowed.
  assertEqualInt(refusedWith(CloudAgents.admitRequest("GET", "/api/orgs", "", "", src, "ua")), 401, "refused when auth is off")
  assertTrue(rowsBySource(src).contains("auth_failure|failure|not_allowed||anonymous||/api/orgs"), "not_allowed: " + rowsBySource(src))
  // Explicit open mode: admitted and recorded as such.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ALLOW_UNAUTHENTICATED", "1")
  val src2 = src + "-open"
  assertTrue(admitted(CloudAgents.admitRequest("GET", "/api/orgs", "", "", src2, "ua")), "open mode admits")
  assertTrue(rowsBySource(src2).contains("auth_success|success||open_mode|operator|"), "open mode row: " + rowsBySource(src2))
  clearAuthEnv()
}

test "the maintenance token: success and failure are recorded against that mechanism" {
  if not live() {
    return
  }
  val maintToken = "MAINT-TOKEN-FIXTURE-0123456789-" + uid()
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", "OP-FIXTURE-" + uid())
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MAINTENANCE_TOKEN", maintToken)
  val src = "203.0.113.202-" + uid().substring(0, 8)
  assertEqualInt(refusedWith(CloudAgents.admitRequest("POST", "/api/maintenance/reap", "Bearer WRONG-MAINT-FIXTURE", "", src, "poller/1")), 401, "wrong maintenance token refused")
  assertEqualInt(refusedWith(CloudAgents.admitRequest("POST", "/api/maintenance/reap", "", "", src, "poller/1")), 401, "no token refused")
  assertTrue(admitted(CloudAgents.admitRequest("POST", "/api/maintenance/reap", "Bearer " + maintToken, "", src, "poller/1")), "the maintenance token is admitted")
  assertEqual(CloudAgents.Auth.currentMechanism(), "maintenance_token", "mechanism stamped")
  val rows = rowsBySource(src)
  assertTrue(rows.contains("auth_failure|failure|invalid|maintenance_token|anonymous||/api/maintenance/reap"), "invalid: " + rows)
  assertTrue(rows.contains("auth_failure|failure|missing|maintenance_token|anonymous||/api/maintenance/reap"), "missing: " + rows)
  assertTrue(rows.contains("auth_success|success||maintenance_token|maintenance||/api/maintenance/reap"), "success: " + rows)
  assertEqualInt(rowsMentioning(maintToken), 0, "the maintenance token is never stored")
  assertEqualInt(rowsMentioning("WRONG-MAINT-FIXTURE"), 0, "a presented maintenance bearer is never stored")
  clearAuthEnv()
}

test "an import token: admitted on its routes and recorded, refused and recorded elsewhere; unknown tokens fail as invalid" {
  if not live() {
    return
  }
  val me = newUser("imptok")
  val created = match CloudAgents.PgStore.Imports.createImportToken(me, CloudAgents.Scope.personalTenantId(me), "audit") {
    case Ok(Some(c)) -> c
    case Ok(None) -> panic("not a member of the personal tenant")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val src = "203.0.113.203-" + uid().substring(0, 8)
  assertTrue(admitted(CloudAgents.admitRequest("POST", "/api/imports/claude/sessions/abc/findings", "Bearer " + created.token, "", src, "importer/1")), "admitted on an import route")
  assertEqual(CloudAgents.Auth.currentMechanism(), "import_token", "mechanism stamped")
  assertEqualInt(refusedWith(CloudAgents.admitRequest("GET", "/api/sessions", "Bearer " + created.token, "", src, "importer/1")), 403, "refused elsewhere")
  assertEqualInt(refusedWith(CloudAgents.admitRequest("POST", "/api/imports/claude/sessions/abc/findings", "Bearer cai_" + uid().replace("-", ""), "", src, "importer/1")), 401, "unknown token refused")
  val rows = rowsBySource(src)
  assertTrue(rows.contains("auth_success|success||import_token|" + me + "|" + CloudAgents.Scope.personalTenantId(me) + "|token:" + created.info.id), "success: " + rows)
  assertTrue(rows.contains("auth_failure|failure|not_allowed|import_token|anonymous||/api/sessions"), "wrong route: " + rows)
  assertTrue(rows.contains("auth_failure|failure|invalid|import_token|anonymous||/api/imports/claude/sessions/abc/findings"), "unknown token: " + rows)
  assertEqualInt(rowsMentioning(created.token), 0, "the import token is never stored")
  assertEqualInt(rowsMentioning(created.token.substring(0, 12)), 0, "nor a prefix of it")
}

test "GitHub OAuth: a user is admitted and recorded in their tenant; an org header for a non-membership is refused and recorded" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "fixture-client-id")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "fixture-client-secret")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "1")
  var digits = ""
  val raw = uid().replace("-", "")
  var di = 0
  while di < raw.length.toInt() {
    val c = raw.substring(di, 1)
    if c >= "0" and c <= "9" {
      digits = digits + c
    }
    di = di + 1
  }
  val userId = "gh-8" + digits.substring(0, 12)
  val token = "ghp_FIXTURE_OAUTH_" + uid()
  match CloudAgents.Repository.cacheGitHubToken(CloudAgents.Crypto.sha256Base64(token), userId, "fixture-login") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val ownerB = newUser("otherorg")
  val foreignOrg = match CloudAgents.PgStore.Orgs.createNativeOrg(ownerB, "sp-" + uid().substring(0, 8)) {
    case Ok(o) -> o.id
    case Err(f) -> panic(CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
  val src = "203.0.113.204-" + uid().substring(0, 8)
  assertTrue(admitted(CloudAgents.admitRequest("GET", "/api/orgs", "Bearer " + token, "", src, "browser/1")), "the cached OAuth identity is admitted")
  assertEqual(CloudAgents.Auth.currentMechanism(), "github_oauth", "mechanism stamped")
  assertEqual(CloudAgents.Auth.currentUserId(), userId, "identity stamped")
  val personal = CloudAgents.Scope.personalTenantId(userId)
  assertTrue(rowsBySource(src).contains("auth_success|success||github_oauth|" + userId + "|" + personal + "|"), "success row: " + rowsBySource(src))

  // Naming an organisation one does not belong to is refused, and the attempt is
  // recorded WITHOUT that organisation's tenant (so a stranger cannot write into its trail).
  val src2 = src + "-probe"
  assertEqualInt(refusedWith(CloudAgents.admitRequest("GET", "/api/security-events", "Bearer " + token, foreignOrg, src2, "browser/1")), 403, "the org header is refused")
  val probe = rowsBySource(src2)
  assertTrue(probe.contains("auth_failure|failure|not_allowed|github_oauth|" + userId + "||org:" + foreignOrg), "org probe recorded: " + probe)
  assertFalse(probe.contains("auth_success"), "a refused request records no success")

  // A user who IS a member gets the org as the request scope, and the success row is in that org.
  val myOrg = match CloudAgents.PgStore.Orgs.createNativeOrg(userId, "sp-" + uid().substring(0, 8)) {
    case Ok(o) -> o.id
    case Err(f) -> panic(CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
  val src3 = src + "-member"
  assertTrue(admitted(CloudAgents.admitRequest("GET", "/api/security-events", "Bearer " + token, myOrg, src3, "browser/1")), "a member's org header is honoured")
  assertEqual(CloudAgents.Auth.requestScope().tenantId, myOrg, "the org is the request scope")
  assertTrue(rowsBySource(src3).contains("auth_success|success||github_oauth|" + userId + "|" + myOrg + "|"), "success row in the org: " + rowsBySource(src3))
  assertEqualInt(rowsMentioning(token), 0, "the OAuth bearer is never stored")
  assertEqualInt(rowsMentioning("ghp_FIXTURE_OAUTH"), 0, "nor a prefix of it")
  clearAuthEnv()
}

test "a request's X-Forwarded-For and User-Agent are stored sanitised, under a column that says unverified" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", "OP-FIXTURE-" + uid())
  val marker = "xff-" + uid().substring(0, 8)
  val hostile = marker + "\r\nAUDIT security_event action=\"freeze\" tenant=\"x\""
  assertEqualInt(refusedWith(CloudAgents.admitRequest("GET", "/api/orgs", "Bearer nope", "", hostile, "ua\r\n=\"evil\"")), 401, "refused")
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = [marker + "%"]
  val rows = match conn.query(LyricDb.sql("SELECT source_xff_unverified AS s, user_agent AS u FROM security_events WHERE source_xff_unverified LIKE @p0"), params) {
    case Ok(r) -> r
    case Err(e) -> panic("query failed: " + e.message)
  }
  assertEqualInt(rows.length.toInt(), 1, "one row")
  val s = LyricDb.dbGetString(rows[0], "s")
  val u = LyricDb.dbGetString(rows[0], "u")
  assertFalse(s.contains("\r") or s.contains("\n") or s.contains("\"") or s.contains("="), "source sanitised: " + s)
  assertFalse(u.contains("\r") or u.contains("\n") or u.contains("\"") or u.contains("="), "user agent sanitised: " + u)
  assertEqualInt(s.length.toInt(), hostile.length.toInt(), "same length: hostile characters were replaced, not dropped")
  clearAuthEnv()
}

// ─── Membership sync and the reserved actions ────────────────────────────────
test "a membership suspension from the sync is recorded; the reserved and GitHub-bound actions go through the writer API" {
  if not live() {
    return
  }
  // The sync's suspend path, driven with a user who has a GitHub-sourced membership
  // and no vaulted token (so no GitHub call is attempted).
  val user = newUser("sync")
  val conn = ownerConn()
  val org = "github:" + uid().replace("-", "").substring(0, 15)
  val p1: slice[String] = [org, "sp-" + uid().substring(0, 8)]
  match conn.execute(LyricDb.sql("INSERT INTO tenants (id, name, kind, github_org_id) VALUES (@p0, @p1, 'github_org', (floor(random() * 900000000) + 100000000)::bigint)"), p1) {
    case Ok(_) -> ()
    case Err(e) -> panic("tenant insert failed: " + e.message)
  }
  val p2: slice[String] = [org, user]
  match conn.execute(LyricDb.sql("INSERT INTO memberships (tenant_id, user_id, role, source) VALUES (@p0, @p1, 'member', 'github')"), p2) {
    case Ok(_) -> ()
    case Err(e) -> panic("membership insert failed: " + e.message)
  }
  conn.close()
  actAs(CloudAgents.Auth.operatorUserId(), "", "maintenance_token")
  val result = CloudAgents.OrgSync.syncUser(user)
  val label = match result {
    case UserSynced -> "synced"
    case UserSuspended -> "suspended"
    case UserSyncFailed -> "failed"
  }
  assertEqual(label, "suspended", "a user with no vaulted token is suspended")
  assertTrue(rowsOf(user, "org_membership_sync").contains("|success||maintenance_token|suspended:1"), "sync row: " + rowsOf(user, "org_membership_sync"))

  // freeze/unfreeze are reserved and org_github_connect needs GitHub: the writer API is the contract.
  val who = "writer-api-" + uid()
  actAs(who, "", "github_oauth")
  CloudAgents.SecurityEvents.recordRequestOk(CloudAgents.Audit.ActFreeze, "tenant:t1")
  CloudAgents.SecurityEvents.recordRequestOk(CloudAgents.Audit.ActUnfreeze, "tenant:t1")
  CloudAgents.SecurityEvents.recordRequestOk(CloudAgents.Audit.ActOrgGitHubConnect, "github:acme")
  assertTrue(rowsOf(who, "freeze").contains("|success||github_oauth|tenant:t1"), "freeze row")
  assertTrue(rowsOf(who, "unfreeze").contains("|success||github_oauth|tenant:t1"), "unfreeze row")
  assertTrue(rowsOf(who, "org_github_connect").contains("|success||github_oauth|github:acme"), "github connect row")
}

// ─── Review fixes: mechanism reset, the refusal matrix ───────────────────────
test "the mechanism slot is reset on every request, including refused and bypassed ones" {
  if not live() {
    return
  }
  val opToken = "OP-RESET-FIXTURE-" + uid()
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", opToken)
  val src = "203.0.113.210-" + uid().substring(0, 8)
  assertTrue(admitted(CloudAgents.admitRequest("GET", "/api/orgs", "Bearer " + opToken, "", src, "ua")), "admitted")
  assertEqual(CloudAgents.Auth.currentMechanism(), "operator_token", "stamped after an admitted request")
  // A refused request on the same thread must not inherit it.
  assertEqualInt(refusedWith(CloudAgents.admitRequest("GET", "/api/orgs", "Bearer nope", "", src, "ua")), 401, "refused")
  assertEqual(CloudAgents.Auth.currentMechanism(), "", "a refused request carries no mechanism")
  assertTrue(admitted(CloudAgents.admitRequest("GET", "/api/orgs", "Bearer " + opToken, "", src, "ua")), "admitted again")
  // A bypassed route (health, auth, container callbacks) must not inherit it either, or a
  // later read of the trail on a reused thread would be treated as the operator.
  assertTrue(admitted(CloudAgents.admitRequest("GET", "/api/health", "", "", src, "ua")), "health bypass")
  assertEqual(CloudAgents.Auth.currentMechanism(), "", "the health bypass carries no mechanism")
  assertFalse(CloudAgents.SecurityEvents.isOperatorRequest(), "and is not the operator")
  assertTrue(admitted(CloudAgents.admitRequest("GET", "/api/orgs", "Bearer " + opToken, "", src, "ua")), "admitted a third time")
  assertTrue(admitted(CloudAgents.admitRequest("POST", "/api/sessions/s1/callbacks/permission", "", "", src, "ua")), "callback bypass")
  assertEqual(CloudAgents.Auth.currentMechanism(), "", "the callback bypass carries no mechanism")
  clearAuthEnv()
}

test "admitRequest refusal matrix: import token off its routes 403, non-member org header 403, maintenance denial 401, no credential 401" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", "OP-MATRIX-FIXTURE-" + uid())
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MAINTENANCE_TOKEN", "MAINT-MATRIX-FIXTURE-0123456789-" + uid())
  val me = newUser("matrix")
  val created = match CloudAgents.PgStore.Imports.createImportToken(me, CloudAgents.Scope.personalTenantId(me), "m") {
    case Ok(Some(c)) -> c
    case Ok(None) -> panic("not a member")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val src = "203.0.113.211-" + uid().substring(0, 8)
  assertEqualInt(refusedWith(CloudAgents.admitRequest("GET", "/api/orgs", "Bearer " + created.token, "", src, "ua")), 403, "import token off its routes")
  assertEqualInt(refusedWith(CloudAgents.admitRequest("POST", "/api/maintenance/reap", "Bearer nope", "", src, "ua")), 401, "maintenance denial")
  assertEqualInt(refusedWith(CloudAgents.admitRequest("GET", "/api/orgs", "", "", src, "ua")), 401, "no credential")
  assertEqualInt(refusedWith(CloudAgents.admitRequest("GET", "/api/orgs", "Bearer nope", "", src, "ua")), 401, "wrong credential")
  // Non-member org header, as an authenticated OAuth identity.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "fixture-client-id")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "fixture-client-secret")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "1")
  val userId = "gh-91234567"
  val token = "ghp_MATRIX_FIXTURE_" + uid()
  match CloudAgents.Repository.cacheGitHubToken(CloudAgents.Crypto.sha256Base64(token), userId, "x") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val foreign = match CloudAgents.PgStore.Orgs.createNativeOrg(me, "sp-" + uid().substring(0, 8)) {
    case Ok(o) -> o.id
    case Err(f) -> panic(CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
  assertEqualInt(refusedWith(CloudAgents.admitRequest("GET", "/api/orgs", "Bearer " + token, foreign, src, "ua")), 403, "org header for a non-member")
  clearAuthEnv()
}
