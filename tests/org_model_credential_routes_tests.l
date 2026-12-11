//! The organisation model key routes over live Postgres (docs/org-model-credentials.md sections
//! 2.2, 2.3 and 2.8): who may set, list and revoke (owner and admin yes; member, stranger,
//! suspended member, operator and personal tenant no), that no response, event or log row ever
//! carries a value, that tenants are isolated, that a freeze does not block set or revoke, the audit
//! rows, and the admission paths (a browser cookie with its CSRF and Origin rules, a bearer, the
//! operator token, and a hand-off `rf_` token that must stay out). Every test makes its own users
//! and organisations, so it is re-runnable.
@test_module
package CloudAgents.OrgModelCredentialRoutesTests

import Std.Core
import Std.Environment
import Std.Testing
import Std.Uuid
import Db as LyricDb
import Web
import CloudAgents
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.Crypto
import CloudAgents.Db
import CloudAgents.Freeze
import CloudAgents.Handoff
import CloudAgents.OrgModelCredentialHandlers
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.PgStore
import CloudAgents.PgStore.Freezes
import CloudAgents.PgStore.HandoffTokens
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.SecurityEvents
import CloudAgents.PgStore.Tenancy
import CloudAgents.PgStore.TenantModelCredentials as Store
import CloudAgents.Repository
import CloudAgents.Scope
import CloudAgents.WebSession
import CloudAgents.WebSessionHandlers
import extern System.Environment as Env

val testKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    Env.SetEnvironmentVariable("ENCRYPTION_KEY", testKey)
    Env.SetEnvironmentVariable("ENCRYPTION_KEY_PREVIOUS", "")
    migrate()
    resetEnv()
    return true
  }
  assertTrue(
    Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1",
    "CLOUD_AGENTS_REQUIRE_LIVE_PG=1 but LYRIC_CONFIG_DB_CONNECTION_URL or CLOUD_AGENTS_MIGRATE_DATABASE_URL is not set"
  )
  println("SKIP: organisation model credential route tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
  return false
}

/// OAuth on with open sign-up (the cookie tests), plain-HTTP cookies, no operator token.
func resetEnv(): Unit {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MAINTENANCE_TOKEN", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "fixture-client-id")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "fixture-client-secret")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_WHITELIST", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "1")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_TRUSTED_PROXY_HOPS", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_COOKIE_SECURE", "0")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ACCEPT_GITHUB_BEARER", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ALLOWED_ORIGINS", "")
  Env.SetEnvironmentVariable("CLOUDAGENTS_IMPORTS_ENABLED", "")
  Env.SetEnvironmentVariable("CLOUDAGENTS_HANDOFF_MAX_TOKENS_PER_ORG", "")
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

func unscopedExec(statement: in String, params: in slice[String]): Unit {
  val u = match CloudAgents.PgStore.openUnscoped() {
    case Ok(x) -> x
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  defer {
    CloudAgents.PgStore.release(u)
  }
  match CloudAgents.PgStore.ex(u, statement, params) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.commit(u) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func newUser(tag: in String): String {
  val u = "t-omc-" + tag + "-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  val login = "omc" + uid().substring(0, 12)
  match CloudAgents.PgStore.Orgs.recordGitHubLogin(u, "", login) {
    case Ok(_) -> ()
    case Err(e) -> panic("recording login failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return u
}

func loginOf(userId: in String): String {
  val ms = match CloudAgents.PgStore.Orgs.listMembers(userId, CloudAgents.Scope.personalTenantId(userId)) {
    case Ok(v) -> v
    case Err(f) -> panic(CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
  return ms[0].githubLogin
}

func newOrg(owner: in String): String {
  return match CloudAgents.PgStore.Orgs.createNativeOrg(owner, "omc-" + uid().substring(0, 8)) {
    case Ok(o) -> o.id
    case Err(f) -> panic("createNativeOrg failed: " + CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
}

/// `member` joins `orgId` (owned by `owner`) at `role`.
func join(owner: in String, orgId: in String, member: in String, role: in String): Unit {
  val inv = match CloudAgents.PgStore.Orgs.createInvitation(owner, orgId, loginOf(member), role) {
    case Ok(c) -> c
    case Err(f) -> panic(CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
  match CloudAgents.PgStore.Orgs.acceptInvitation(member, inv.token) {
    case Ok(_) -> ()
    case Err(f) -> panic(CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
}

/// Act as `userId` the way the auth middleware leaves a request (the request metadata first, then
/// the identity, then the mechanism).
func actAs(userId: in String, mechanism: in String): Unit {
  CloudAgents.Auth.setRequestMeta("203.0.113.9", "omc-routes-test/1.0")
  CloudAgents.Auth.setCurrentUserId(userId)
  CloudAgents.Auth.setCurrentMechanism(mechanism)
}

func actAsOperator(): Unit {
  actAs(CloudAgents.Auth.operatorUserId(), "operator_token")
}

func statusOf(r: in Result[String, Web.ApiError]): Int {
  return match r { case Ok(_) -> 200; case Err(e) -> e.status }
}

func unitStatusOf(r: in Result[Unit, Web.ApiError]): Int {
  return match r { case Ok(_) -> 204; case Err(e) -> e.status }
}

func textOf(r: in Result[String, Web.ApiError]): String {
  return match r { case Ok(b) -> b; case Err(e) -> "ERR " + toString(e.status) + " " + e.message }
}

func unitText(r: in Result[Unit, Web.ApiError]): String {
  return match r { case Ok(_) -> "ok"; case Err(e) -> "ERR " + toString(e.status) + " " + e.message }
}

func put(orgId: in String, name: in String, value: in String): Result[String, Web.ApiError] {
  return CloudAgents.OrgModelCredentialHandlers.putModelCredentialHandler(
    orgId, name, CloudAgents.OrgModelCredentialHandlers.PutModelCredentialRequest(value = value)
  )
}

func list(orgId: in String): Result[String, Web.ApiError] {
  return CloudAgents.OrgModelCredentialHandlers.listModelCredentialsHandler(orgId)
}

func revoke(orgId: in String, name: in String): Result[Unit, Web.ApiError] {
  return CloudAgents.OrgModelCredentialHandlers.revokeModelCredentialHandler(orgId, name)
}

/// The stored rows of `actor` with `action`, as "tenant|outcome|reason|mechanism|target;" text.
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
    acc = acc + r.tenantId + "|" + r.outcome + "|" + r.reason + "|" + r.mechanism + "|" + r.target + ";"
  }
  return acc
}

/// The rows of `action` across all actors in `orgId`'s trail (the success and member-refusal rows).
func orgRowsCount(orgId: in String, action: in String): String {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = [orgId, action]
  val rows = match conn.query(LyricDb.sql("SELECT count(*)::text AS n FROM security_events WHERE tenant_id = @p0 AND action = @p1"), params) {
    case Ok(r) -> r
    case Err(e) -> panic(e.message)
  }
  return LyricDb.dbGetString(rows[0], "n")
}

/// Whether any stored security event mentions `needle` in any column (1) or none does (0).
func rowsMentioning(needle: in String): Int {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = [needle]
  val rows = match conn.query(LyricDb.sql("SELECT count(*)::text AS n FROM security_events WHERE security_events::text LIKE '%' || @p0 || '%'"), params) {
    case Ok(r) -> r
    case Err(e) -> panic(e.message)
  }
  return if LyricDb.dbGetString(rows[0], "n") == "0" then 0 else 1
}

func scopeOf(orgId: in String, userId: in String): CloudAgents.Pg.TenantScope {
  return CloudAgents.Scope.TenantScope(tenantId = orgId, userId = userId)
}

/// Overwrite every stored blob of the organisation with text that is not ciphertext.
func corrupt(orgId: in String, userId: in String): Unit {
  val u = match CloudAgents.PgStore.open(scopeOf(orgId, userId)) {
    case Ok(x) -> x
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  defer {
    CloudAgents.PgStore.release(u)
  }
  match CloudAgents.PgStore.ex(u, "UPDATE tenant_model_credentials SET value_encrypted = 'not a blob at all'", []) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.commit(u) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func storedNames(orgId: in String, userId: in String): String {
  val xs = match Store.listNames(scopeOf(orgId, userId)) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  var acc = ""
  for x in xs {
    acc = acc + x.name + ","
  }
  return acc
}

func storedValue(orgId: in String, userId: in String, name: in String): String {
  return match Store.modelCredentialValue(scopeOf(orgId, userId), name) {
    case Ok(Some(v)) -> v
    case Ok(None) -> "<none>"
    case Err(_) -> "<error>"
  }
}

// ─── Who may do what ─────────────────────────────────────────────────────────
test "role matrix: owner and admin manage the keys; member forbidden; stranger, suspended member and unknown organisation not found" {
  if not live() {
    return
  }
  val owner = newUser("owner")
  val admin = newUser("admin")
  val member = newUser("member")
  val stranger = newUser("stranger")
  val suspended = newUser("suspended")
  val org = newOrg(owner)
  join(owner, org, admin, "admin")
  join(owner, org, member, "member")
  join(owner, org, suspended, "admin")
  unscopedExec("UPDATE memberships SET suspended = true WHERE tenant_id = @p0 AND user_id = @p1", [org, suspended])

  actAs(owner, "github_oauth")
  assertEqual(textOf(list(org)), "{\"credentials\":[]}", "an empty listing at first")
  val set1 = textOf(put(org, "ANTHROPIC_API_KEY", "sk-ant-OWNER-FIXTURE-1"))
  assertTrue(set1.startsWith("{\"name\":\"ANTHROPIC_API_KEY\",\"updatedAt\":\""), "the owner sets: " + set1)
  assertTrue(set1.contains("\"updatedBy\":\"" + owner + "\""), "updatedBy is the owner: " + set1)
  assertEqualInt(statusOf(list(org)), 200, "the owner lists")

  actAs(admin, "github_oauth")
  assertEqualInt(statusOf(list(org)), 200, "the admin lists")
  assertEqualInt(statusOf(put(org, "GEMINI_API_KEY", "gemini-ADMIN-FIXTURE-1")), 200, "the admin sets")
  assertEqual(storedNames(org, admin), "ANTHROPIC_API_KEY,GEMINI_API_KEY,", "both names stored")
  assertEqualInt(unitStatusOf(revoke(org, "GEMINI_API_KEY")), 204, "the admin revokes")

  actAs(member, "github_oauth")
  assertEqualInt(statusOf(list(org)), 403, "a member may not list")
  assertEqualInt(statusOf(put(org, "ANTHROPIC_API_KEY", "sk-ant-MEMBER-FIXTURE")), 403, "a member may not set")
  assertEqualInt(unitStatusOf(revoke(org, "ANTHROPIC_API_KEY")), 403, "a member may not revoke")
  assertEqual(storedValue(org, owner, "ANTHROPIC_API_KEY"), "sk-ant-OWNER-FIXTURE-1", "the refused member changed nothing")

  actAs(stranger, "github_oauth")
  assertEqualInt(statusOf(list(org)), 404, "a stranger may not list")
  assertEqualInt(statusOf(put(org, "ANTHROPIC_API_KEY", "sk-ant-STRANGER-FIXTURE")), 404, "a stranger may not set")
  assertEqualInt(unitStatusOf(revoke(org, "ANTHROPIC_API_KEY")), 404, "a stranger may not revoke")

  actAs(suspended, "github_oauth")
  assertEqualInt(statusOf(list(org)), 404, "a suspended admin may not list")
  assertEqualInt(statusOf(put(org, "ANTHROPIC_API_KEY", "sk-ant-SUSPENDED-FIXTURE")), 404, "a suspended admin may not set")
  assertEqualInt(unitStatusOf(revoke(org, "ANTHROPIC_API_KEY")), 404, "a suspended admin may not revoke")

  actAs(owner, "github_oauth")
  assertEqualInt(statusOf(list("native:no-such-org-" + uid())), 404, "an unknown organisation is not found")
  assertEqual(storedValue(org, owner, "ANTHROPIC_API_KEY"), "sk-ant-OWNER-FIXTURE-1", "still the owner's value")
  assertEqual(storedNames(org, owner), "ANTHROPIC_API_KEY,", "nothing else was written")
}

test "the operator token is refused on every route, even for an organisation it could otherwise administer" {
  if not live() {
    return
  }
  val owner = newUser("op-owner")
  val org = newOrg(owner)
  actAs(owner, "github_oauth")
  assertEqualInt(statusOf(put(org, "ANTHROPIC_API_KEY", "sk-ant-OP-FIXTURE-1")), 200, "the owner stores a key")

  actAsOperator()
  assertEqualInt(statusOf(list(org)), 403, "the operator may not list")
  assertEqualInt(statusOf(put(org, "ANTHROPIC_API_KEY", "sk-ant-OP-FIXTURE-REPLACED")), 403, "the operator may not replace")
  assertEqualInt(unitStatusOf(revoke(org, "ANTHROPIC_API_KEY")), 403, "the operator may not revoke")
  assertEqual(storedValue(org, owner, "ANTHROPIC_API_KEY"), "sk-ant-OP-FIXTURE-1", "the operator changed nothing")
  assertEqual(storedNames(org, owner), "ANTHROPIC_API_KEY,", "and removed nothing")
  assertTrue(rowsOf("operator", "org_model_credential_set").contains(org + "|failure|not_allowed|operator_token|org:" + org + " name:ANTHROPIC_API_KEY;"), "the refused operator attempt is recorded")
  assertEqualInt(rowsMentioning("sk-ant-OP-FIXTURE-REPLACED"), 0, "the refused value is never recorded")
}

test "a personal tenant is not an organisation: not found for its own user, on every route" {
  if not live() {
    return
  }
  val me = newUser("personal")
  val personal = CloudAgents.Scope.personalTenantId(me)
  actAs(me, "github_oauth")
  assertEqualInt(statusOf(list(personal)), 404, "list")
  assertEqualInt(statusOf(put(personal, "ANTHROPIC_API_KEY", "sk-ant-PERSONAL-FIXTURE")), 404, "set")
  assertEqualInt(unitStatusOf(revoke(personal, "ANTHROPIC_API_KEY")), 404, "revoke")
  assertEqual(storedNames(personal, me), "", "nothing was stored in the personal tenant")
  actAsOperator()
  assertEqualInt(statusOf(list(personal)), 404, "the operator sees not found too")
  assertEqualInt(rowsMentioning("sk-ant-PERSONAL-FIXTURE"), 0, "the value is never recorded")
}

// ─── Values never leave ──────────────────────────────────────────────────────
test "a value is never in a response, a listing, an audit row or an error message, and a listing never decrypts" {
  if not live() {
    return
  }
  val owner = newUser("secret")
  val org = newOrg(owner)
  actAs(owner, "github_oauth")
  val secret = "sk-ant-NEVER-ECHO-" + uid()
  val first12 = secret.substring(0, 12)
  val tail = secret.substring(secret.length.toInt() - 12, 12)
  val set1 = textOf(put(org, "ANTHROPIC_API_KEY", "  " + secret + "  "))
  assertFalse(set1.contains(secret) or set1.contains(tail), "the set response does not echo the value: " + set1)
  val listed = textOf(list(org))
  assertFalse(listed.contains(secret) or listed.contains(tail), "the listing does not carry the value")
  assertFalse(listed.contains("k1:"), "nor the ciphertext")
  assertEqual(storedValue(org, owner, "ANTHROPIC_API_KEY"), secret, "the value is stored trimmed")
  assertEqualInt(rowsMentioning(secret), 0, "no audit row carries the value")
  assertEqualInt(rowsMentioning(tail), 0, "nor its tail")
  assertEqual(first12, "sk-ant-NEVER", "the prefix fixture is as expected")

  // Refusals never echo what was sent.
  val longSecret = "x" + secret
  var padded = longSecret
  while padded.length.toInt() <= 4096 {
    padded = padded + longSecret
  }
  val tooLong = textOf(put(org, "ANTHROPIC_API_KEY", padded))
  assertTrue(tooLong.startsWith("ERR 400"), "an over-long value is a 400: " + tooLong.substring(0, 20))
  assertFalse(tooLong.contains(secret), "the refusal does not echo the value")
  assertEqual(storedValue(org, owner, "ANTHROPIC_API_KEY"), secret, "a refused write changes nothing")
  assertTrue(textOf(put(org, "ANTHROPIC_API_KEY", "   ")).startsWith("ERR 400"), "an empty value is a 400")
  assertTrue(textOf(put(org, "ANTHROPIC_API_KEY", "bad\u{0001}value-" + secret)).startsWith("ERR 400"), "a control character is a 400")
  assertEqualInt(rowsMentioning(secret), 0, "still no audit row carries the value after the refusals")

  // A listing does not decrypt: a corrupted blob still lists.
  corrupt(org, owner)
  val after = textOf(list(org))
  assertTrue(after.contains("\"name\":\"ANTHROPIC_API_KEY\""), "a corrupted value still lists, so the listing never decrypts: " + after)
  assertFalse(after.contains("not a blob"), "and never shows the stored text")
  assertEqualInt(statusOf(put(org, "ANTHROPIC_API_KEY", "sk-ant-REPLACED-" + uid())), 200, "a fresh write replaces an unreadable value")
}

test "names: only the allowlist is accepted, a refusal names no input, and a pasted key in the URL never reaches a row" {
  if not live() {
    return
  }
  val owner = newUser("names")
  val org = newOrg(owner)
  actAs(owner, "github_oauth")
  val pasted = "sk-ant-PASTED-IN-URL-" + uid()
  val badNames: slice[String] = [
    "CLAUDE_CODE_OAUTH_TOKEN",
    "CLAUDE_CREDENTIALS_JSON",
    "GITHUB_TOKEN",
    "GH_TOKEN",
    "anthropic_api_key",
    "OPENAI_API_KEY",
    "GOOGLE_API_KEY",
    "ANTIGRAVITY_API_KEY",
    pasted
  ]
  for n in badNames {
    val setText = textOf(put(org, n, "fixture-value-123"))
    assertTrue(setText.startsWith("ERR 400"), "set refused for " + n.substring(0, 5) + ": " + setText)
    assertFalse(setText.contains(n), "the refusal does not echo the name")
    val revokeText = unitText(revoke(org, n))
    assertTrue(revokeText.startsWith("ERR 400"), "revoke refused for " + n.substring(0, 5) + ": " + revokeText)
  }
  assertTrue(textOf(put(org, "CLAUDE_CODE_OAUTH_TOKEN", "x")).contains("subscription login"), "a subscription login says why")
  assertEqual(storedNames(org, owner), "", "nothing was stored")
  assertEqualInt(rowsMentioning(pasted), 0, "a name typed into the URL is never recorded")
  assertTrue(rowsOf(owner, "org_model_credential_set").contains(org + "|failure|invalid|github_oauth|org:" + org + ";"), "a refused name is a failure row naming the organisation only: " + rowsOf(owner, "org_model_credential_set"))
  assertTrue(rowsOf(owner, "org_model_credential_revoke").contains(org + "|failure|invalid|github_oauth|org:" + org + ";"), "and so is a refused revoke")
}

// ─── Behaviour of the three routes ───────────────────────────────────────────
test "set replaces atomically (rotation), revoke deletes, a second revoke is 404, and listings are sorted" {
  if not live() {
    return
  }
  val owner = newUser("rot")
  val admin = newUser("rot-admin")
  val org = newOrg(owner)
  join(owner, org, admin, "admin")
  actAs(owner, "github_oauth")
  assertEqualInt(statusOf(put(org, "GEMINI_API_KEY", "gemini-v1")), 200, "gemini stored")
  assertEqualInt(statusOf(put(org, "ANTHROPIC_API_KEY", "anthropic-v1")), 200, "anthropic stored")
  val listed = textOf(list(org))
  assertTrue(listed.indexOf("ANTHROPIC_API_KEY") < listed.indexOf("GEMINI_API_KEY"), "byte-ordered: " + listed)

  actAs(admin, "github_oauth")
  val replaced = textOf(put(org, "ANTHROPIC_API_KEY", "anthropic-v2"))
  assertTrue(replaced.contains("\"updatedBy\":\"" + admin + "\""), "the replacement is attributed to the admin: " + replaced)
  assertEqual(storedValue(org, owner, "ANTHROPIC_API_KEY"), "anthropic-v2", "the next read sees the new value")
  assertEqual(storedNames(org, owner), "ANTHROPIC_API_KEY,GEMINI_API_KEY,", "a replace adds no row")

  assertEqualInt(unitStatusOf(revoke(org, "ANTHROPIC_API_KEY")), 204, "revoked")
  assertEqual(storedValue(org, owner, "ANTHROPIC_API_KEY"), "<none>", "the value is gone")
  assertEqual(storedNames(org, owner), "GEMINI_API_KEY,", "the other name stays")
  assertEqualInt(unitStatusOf(revoke(org, "ANTHROPIC_API_KEY")), 404, "revoking it again is 404")
  assertEqual(orgRowsCount(org, "org_model_credential_revoke"), "1", "the second revoke wrote no success row")
}

test "tenant isolation: one organisation's keys are invisible and untouchable from another's routes" {
  if not live() {
    return
  }
  val a = newUser("iso-a")
  val b = newUser("iso-b")
  val orgA = newOrg(a)
  val orgB = newOrg(b)
  actAs(a, "github_oauth")
  assertEqualInt(statusOf(put(orgA, "ANTHROPIC_API_KEY", "tenant-a-value")), 200, "A stores")
  actAs(b, "github_oauth")
  assertEqualInt(statusOf(put(orgB, "ANTHROPIC_API_KEY", "tenant-b-value")), 200, "B stores the same name")
  assertEqualInt(statusOf(list(orgA)), 404, "B cannot list A's names through A's route")
  assertEqualInt(unitStatusOf(revoke(orgA, "ANTHROPIC_API_KEY")), 404, "B cannot revoke A's name")
  assertEqualInt(statusOf(put(orgA, "ANTHROPIC_API_KEY", "tenant-b-overwrite")), 404, "B cannot overwrite A's name")
  assertEqual(storedValue(orgA, a, "ANTHROPIC_API_KEY"), "tenant-a-value", "A's value is unchanged")
  assertEqual(storedValue(orgB, b, "ANTHROPIC_API_KEY"), "tenant-b-value", "B's value is its own")
  val listedB = textOf(list(orgB))
  assertFalse(listedB.contains(a), "B's listing names only B's own writers")
}

// ─── The kill switch ─────────────────────────────────────────────────────────
test "a freeze does not block set, list or revoke, for the organisation or the caller" {
  if not live() {
    return
  }
  val owner = newUser("frz")
  val org = newOrg(owner)
  actAs(owner, "github_oauth")
  assertEqualInt(statusOf(put(org, "ANTHROPIC_API_KEY", "frozen-before")), 200, "stored before the freeze")

  val tenantKey = CloudAgents.Freeze.FreezeKey(kind = CloudAgents.Freeze.scopeTenant, tenantId = org, userId = "")
  match CloudAgents.PgStore.Freezes.setFreeze(tenantKey, "operator", "operator", "model credential route test") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val userKey = CloudAgents.Freeze.FreezeKey(kind = CloudAgents.Freeze.scopeUser, tenantId = org, userId = owner)
  match CloudAgents.PgStore.Freezes.setFreeze(userKey, "operator", "operator", "model credential route test") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertFalse(CloudAgents.PgStore.Freezes.gate(org, owner).allowed, "the gate is closed for this caller in this organisation, so the freeze is in force")

  assertEqualInt(statusOf(list(org)), 200, "listing works during a freeze")
  assertEqualInt(statusOf(put(org, "ANTHROPIC_API_KEY", "frozen-rotated")), 200, "a rotation works during a freeze")
  assertEqual(storedValue(org, owner, "ANTHROPIC_API_KEY"), "frozen-rotated", "and took effect")
  assertEqualInt(unitStatusOf(revoke(org, "ANTHROPIC_API_KEY")), 204, "a revoke works during a freeze: it is a brake")
  assertEqual(storedNames(org, owner), "", "and took effect")
  assertTrue(rowsOf(owner, "org_model_credential_revoke").contains(org + "|success||github_oauth|org:" + org + " name:ANTHROPIC_API_KEY;"), "the revoke is audited")
}

// ─── Audit ───────────────────────────────────────────────────────────────────
test "each change writes one event naming the organisation and the key name, and refusals are failure rows" {
  if not live() {
    return
  }
  val owner = newUser("aud-owner")
  val member = newUser("aud-member")
  val stranger = newUser("aud-stranger")
  val org = newOrg(owner)
  join(owner, org, member, "member")
  actAs(owner, "github_oauth")
  val value = "sk-ant-AUDIT-FIXTURE-" + uid()
  assertEqualInt(statusOf(put(org, "ANTHROPIC_API_KEY", value)), 200, "set")
  assertEqualInt(statusOf(put(org, "ANTHROPIC_API_KEY", value + "-2")), 200, "replace")
  assertEqualInt(unitStatusOf(revoke(org, "ANTHROPIC_API_KEY")), 204, "revoke")
  val sets = rowsOf(owner, "org_model_credential_set")
  assertEqual(sets, org + "|success||github_oauth|org:" + org + " name:ANTHROPIC_API_KEY;" + org + "|success||github_oauth|org:" + org + " name:ANTHROPIC_API_KEY;", "one row per write, newest first: " + sets)
  assertEqual(rowsOf(owner, "org_model_credential_revoke"), org + "|success||github_oauth|org:" + org + " name:ANTHROPIC_API_KEY;", "one revoke row")

  actAs(member, "github_oauth")
  assertEqualInt(statusOf(put(org, "ANTHROPIC_API_KEY", "sk-ant-MEMBER-ROW")), 403, "member refused")
  assertEqual(rowsOf(member, "org_model_credential_set"), org + "|failure|not_allowed|github_oauth|org:" + org + " name:ANTHROPIC_API_KEY;", "a member's refusal is in the organisation's trail")
  actAs(stranger, "github_oauth")
  assertEqualInt(unitStatusOf(revoke(org, "ANTHROPIC_API_KEY")), 404, "stranger refused")
  assertEqual(rowsOf(stranger, "org_model_credential_revoke"), "|failure|not_allowed|github_oauth|org:" + org + " name:ANTHROPIC_API_KEY;", "a stranger's refusal has no tenant (the attempted organisation is only in the target)")
  assertEqualInt(rowsMentioning(value), 0, "no row carries a value")
  assertEqualInt(rowsMentioning("sk-ant-MEMBER-ROW"), 0, "nor a refused one")
}

// ─── Admission: bearer, operator token, cookie, hand-off token ───────────────
func mintHandoff(orgId: in String): CreatedHandoffToken {
  return match createHandoffToken(orgId, CloudAgents.Handoff.operatorMinter, "model-credential-routes", 30, 5) {
    case Ok(HandoffCreated(c)) -> c
    case Ok(HandoffCapReached(n)) -> panic("cap reached at " + toString(n))
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func refusalOf(r: in Option[Web.ApiError]): Int {
  return match r { case None -> 0; case Some(e) -> e.status }
}

func source(): String {
  return "203.0.113.88-" + uid().substring(0, 8)
}

test "a hand-off rf_ token is refused 403 on every model credential route and nothing is stored" {
  if not live() {
    return
  }
  val owner = newUser("rf")
  val org = newOrg(owner)
  val c = mintHandoff(org)
  val src = source()
  val base = "/api/orgs/" + org + "/model-credentials"
  val routes: slice[String] = [
    "GET " + base,
    "PUT " + base + "/ANTHROPIC_API_KEY",
    "DELETE " + base + "/ANTHROPIC_API_KEY",
    "POST " + base + "/ANTHROPIC_API_KEY",
    "GET " + base + "/ANTHROPIC_API_KEY",
    "PUT " + base,
    "PUT " + base + "/GEMINI_API_KEY"
  ]
  for entry in routes {
    val sp = entry.indexOf(" ")
    val method = entry.substring(0, sp)
    val path = entry.substring(sp + 1, entry.length.toInt() - sp - 1)
    val r = CloudAgents.admitRequest(method, path, "Bearer " + c.token, "", src, "rangefinder/1")
    assertEqualInt(refusalOf(r), 403, "an rf_ token is refused: " + entry)
  }
  assertEqual(storedNames(org, owner), "", "nothing was stored")
  assertEqualInt(rowsMentioning(c.token), 0, "the token is never recorded")
}

test "the operator token passes admission like any bearer and is then refused by the handler; an owner's bearer is admitted" {
  if not live() {
    return
  }
  val owner = newUser("bearer")
  val org = newOrg(owner)
  val opToken = "OP-OMC-FIXTURE-" + uid()
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", opToken)
  val src = source()
  val path = "/api/orgs/" + org + "/model-credentials/ANTHROPIC_API_KEY"
  val admitted = CloudAgents.admitRequest("PUT", path, "Bearer " + opToken, "", src, "ua")
  assertEqualInt(refusalOf(admitted), 0, "admission accepts the operator token on this route")
  assertEqual(CloudAgents.Auth.currentMechanism(), "operator_token", "as the operator")
  assertEqualInt(statusOf(put(org, "ANTHROPIC_API_KEY", "sk-ant-OP-BEARER")), 403, "and the handler refuses it")
  assertEqualInt(statusOf(list(org)), 403, "for the listing too")
  assertEqual(storedNames(org, owner), "", "nothing stored")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", "")

  // An owner's GitHub bearer: admitted, and the handler accepts.
  val ghOwner = ghUser()
  val ghOrg = newOrg(ghOwner)
  val ghPath = "/api/orgs/" + ghOrg + "/model-credentials/ANTHROPIC_API_KEY"
  val ghToken = "ghp_OMC_FIXTURE_" + uid()
  match CloudAgents.Repository.cacheGitHubToken(CloudAgents.Crypto.sha256Base64(ghToken), ghOwner, "omc-login") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val viaBearer = CloudAgents.admitRequest("PUT", ghPath, "Bearer " + ghToken, "", src, "ua")
  assertEqualInt(refusalOf(viaBearer), 0, "an owner's bearer is admitted")
  assertEqual(CloudAgents.Auth.currentUserId(), ghOwner, "as the owner")
  assertEqualInt(statusOf(put(ghOrg, "ANTHROPIC_API_KEY", "sk-ant-OWNER-BEARER")), 200, "and the handler stores")
  assertEqual(storedValue(ghOrg, ghOwner, "ANTHROPIC_API_KEY"), "sk-ant-OWNER-BEARER", "stored")
}

func ghUser(): String {
  val a = uid().replace("-", "")
  val u = "gh-7" + a.substring(0, 8).replace("a", "1").replace("b", "2").replace("c", "3").replace("d", "4").replace("e", "5").replace("f", "6")
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.Orgs.recordGitHubLogin(u, "", "omc" + a.substring(8, 20)) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  return u
}

func facts(method: in String, path: in String, cookieValue: in String, csrf: in String, origin: in String, site: in String): CloudAgents.WebSessionHandlers.RequestFacts {
  return CloudAgents.WebSessionHandlers.RequestFacts(
    method = method,
    path = path,
    cookieHeader = if cookieValue.length.toInt() > 0 { "cloud_agents_session=" + cookieValue } else { "" },
    originHeader = origin,
    refererHeader = "",
    secFetchSite = site,
    csrfHeader = csrf,
    host = "app.example.org",
    forwardedProto = "http",
    contentType = ""
  )
}

func cookieIdOf(setCookie: in String): String {
  val eq = setCookie.indexOf("=")
  val semi = setCookie.indexOf(";")
  return setCookie.substring(eq + 1, semi - eq - 1)
}

test "a browser session reaches the routes: GET with the cookie, PUT and DELETE only with the CSRF token and a same-origin request" {
  if not live() {
    return
  }
  val u = ghUser()
  val org = newOrg(u)
  val src = source()
  CloudAgents.Auth.setRequestMeta(src, "omc-routes-test/1.0")
  val ghToken = "gho_FIXTURE_" + uid()
  val started = match CloudAgents.WebSessionHandlers.startSession(ghToken, "login-" + u, u, facts("POST", "/api/auth/session", "", "", "", "")) {
    case Ok(v) -> v
    case Err(e) -> panic("startSession failed: " + e.message)
  }
  val id = cookieIdOf(started.setCookie)
  val csrf = CloudAgents.WebSession.csrfTokenOf(id)
  val base = "/api/orgs/" + org + "/model-credentials"
  val path = base + "/ANTHROPIC_API_KEY"

  assertEqualInt(refusalOf(CloudAgents.admitRequestFull("GET", base, "", "", src, "ua", facts("GET", base, id, "", "", ""))), 0, "GET needs only the cookie")
  assertEqual(CloudAgents.Auth.currentMechanism(), "web_session", "the mechanism is the browser session")
  assertEqualInt(statusOf(list(org)), 200, "and the owner lists")

  assertEqualInt(refusalOf(CloudAgents.admitRequestFull("PUT", path, "", "", src, "ua", facts("PUT", path, id, "", "", ""))), 403, "PUT without the CSRF token")
  assertEqualInt(refusalOf(CloudAgents.admitRequestFull("PUT", path, "", "", src, "ua", facts("PUT", path, id, "WRONG", "", ""))), 403, "PUT with the wrong CSRF token")
  assertEqualInt(refusalOf(CloudAgents.admitRequestFull("DELETE", path, "", "", src, "ua", facts("DELETE", path, id, "", "", ""))), 403, "DELETE without the CSRF token")
  assertEqualInt(refusalOf(CloudAgents.admitRequestFull("PUT", path, "", "", src, "ua", facts("PUT", path, id, csrf, "https://evil.example", ""))), 403, "PUT from a foreign Origin")
  assertEqualInt(refusalOf(CloudAgents.admitRequestFull("DELETE", path, "", "", src, "ua", facts("DELETE", path, id, csrf, "", "cross-site"))), 403, "DELETE cross-site")
  assertEqual(storedNames(org, u), "", "none of the refused requests stored anything")

  assertEqualInt(refusalOf(CloudAgents.admitRequestFull("PUT", path, "", "", src, "ua", facts("PUT", path, id, csrf, "http://app.example.org", "same-origin"))), 0, "PUT with the token and the right origin")
  assertEqualInt(statusOf(put(org, "ANTHROPIC_API_KEY", "sk-ant-COOKIE-FIXTURE")), 200, "the handler stores for the cookie's user")
  assertEqualInt(refusalOf(CloudAgents.admitRequestFull("DELETE", path, "", "", src, "ua", facts("DELETE", path, id, csrf, "http://app.example.org", "same-origin"))), 0, "DELETE with the token and the right origin")
  assertEqualInt(unitStatusOf(revoke(org, "ANTHROPIC_API_KEY")), 204, "and revokes")
  assertEqualInt(rowsMentioning(csrf), 0, "the CSRF token is never recorded")
  assertEqualInt(rowsMentioning("sk-ant-COOKIE-FIXTURE"), 0, "nor the value")
}
