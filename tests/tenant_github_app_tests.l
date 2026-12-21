//! Per-organisation GitHub App (docs/tenant-github-apps.md) over live Postgres: the key is
//! stored encrypted, reported as present but never returned, the handlers are owner/admin-only
//! and validate the id and key, and tenants are isolated. Per-run unique users keep it re-runnable.
@test_module
package CloudAgents.TenantGithubAppTests

import Std.Core
import Std.Environment
import Std.Testing
import Std.Uuid
import Web
import CloudAgents.Auth
import CloudAgents.GitHubApp
import CloudAgents.PgStore.TenantGithubApps
import CloudAgents.Orgs
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.PgStore
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.Tenancy
import CloudAgents.Repository
import CloudAgents.Scope
import CloudAgents.Db
import extern System.Environment as Env

val testKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    Env.SetEnvironmentVariable("ENCRYPTION_KEY", testKey)
    return true
  }
  assertTrue(
    Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1",
    "CLOUD_AGENTS_REQUIRE_LIVE_PG=1 but LYRIC_CONFIG_DB_CONNECTION_URL or CLOUD_AGENTS_MIGRATE_DATABASE_URL is not set"
  )
  println("SKIP: tenant GitHub App tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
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

func newUser(): String {
  val u = "t-git-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  val login = "git" + uid().substring(0, 8)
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

/// An org owned by `owner` with `member` joined at role `role`.
func orgWith(owner: in String, member: in String, role: in String): String {
  val org = match CloudAgents.PgStore.Orgs.createNativeOrg(owner, "Tok " + uid().substring(0, 6)) {
    case Ok(o) -> o
    case Err(f) -> panic(CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
  val inv = match CloudAgents.PgStore.Orgs.createInvitation(owner, org.id, loginOf(member), role) {
    case Ok(c) -> c
    case Err(f) -> panic(CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
  match CloudAgents.PgStore.Orgs.acceptInvitation(member, inv.token) {
    case Ok(_) -> ()
    case Err(f) -> panic(CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
  return org.id
}

func scopeOf(orgId: in String, userId: in String): CloudAgents.Pg.TenantScope {
  return CloudAgents.Scope.TenantScope(tenantId = orgId, userId = userId)
}

func asUser(userId: in String): Unit {
  CloudAgents.Auth.setCurrentUserId(userId)
}

func httpStatus(r: in Result[String, Web.ApiError]): Int {
  return match r { case Ok(_) -> 200; case Err(e) -> e.status }
}

func body(r: in Result[String, Web.ApiError]): String {
  return match r { case Ok(b) -> b; case Err(e) -> panic("expected Ok, got " + e.message) }
}

val pemKey: String = generateKeyPem()

/// A GitHub that answers `GET /app` as `mode` says: "ok" (App 123456), "other" (a different
/// App), "401", or "down" (a 503).
record FakeApp {
  mode: String
}

impl GitHubPort for FakeApp {
  func get(path: in String, jwt: in String): Result[String, String] {
    if self.mode == "ok" {
      return Ok(value = "{\"id\":123456,\"client_id\":\"Iv1.abc\"}")
    }
    if self.mode == "other" {
      return Ok(value = "{\"id\":999999,\"client_id\":\"Iv1.zzz\"}")
    }
    if self.mode == "401" {
      return Err(error = "GET https://api.github.com/app failed: (401) unexpected status")
    }
    return Err(error = "GET https://api.github.com/app failed: (503) unexpected status")
  }
  func post(path: in String, jwt: in String, body: in String): Result[String, String] {
    return Err(error = "not used")
  }
  func delete(path: in String, bearer: in String): Result[String, String] {
    return Ok(value = "")
  }
}

func setApp(orgId: in String, req: in CloudAgents.Orgs.SetGithubAppRequest): Result[String, Web.ApiError] {
  return CloudAgents.Orgs.setGithubAppHandlerWith(orgId, req, FakeApp(mode = "ok"))
}

func request(appId: in String, key: in String, requireTokens: in Bool): CloudAgents.Orgs.SetGithubAppRequest {
  return CloudAgents.Orgs.SetGithubAppRequest(appId = appId, privateKey = key, requireTokens = requireTokens, strictIsolation = false)
}

test "the request states both flags: a body that omits one is refused, never defaulted" {
  val full = CloudAgents.Orgs.SetGithubAppRequest.fromJson("{\"appId\":\"1\",\"privateKey\":\"k\",\"requireTokens\":false,\"strictIsolation\":true}")
  assertTrue(match full { case Ok(r) -> r.strictIsolation and not r.requireTokens; case Err(_) -> false }, "a complete body decodes")
  val noStrict = CloudAgents.Orgs.SetGithubAppRequest.fromJson("{\"appId\":\"1\",\"privateKey\":\"k\",\"requireTokens\":false}")
  assertTrue(match noStrict { case Ok(_) -> false; case Err(_) -> true }, "a missing strictIsolation is a decode error")
  val noRequire = CloudAgents.Orgs.SetGithubAppRequest.fromJson("{\"appId\":\"1\",\"privateKey\":\"k\",\"strictIsolation\":false}")
  assertTrue(match noRequire { case Ok(_) -> false; case Err(_) -> true }, "a missing requireTokens is a decode error")
}

test "the stored App round-trips with its key decrypted, and tenants are isolated" {
  if not live() {
    return
  }
  migrate()
  val owner = newUser()
  val sc = scopeOf(CloudAgents.Scope.personalTenantId(owner), owner)
  match CloudAgents.Repository.putTenantGithubApp("123456", pemKey, true, true, sc) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Repository.credentialErrorMessage(e))
  }
  match CloudAgents.Repository.tenantGithubApp(sc) {
    case Ok(Some(a)) -> {
      assertEqual(a.appId, "123456", "the id")
      assertEqual(a.keyPem, pemKey, "the key decrypts to what was stored")
      assertTrue(a.requireTokens, "the flag")
      assertTrue(a.strictIsolation, "the isolation flag round-trips")
    }
    case _ -> assertTrue(false, "an App was expected")
  }
  val other = newUser()
  match CloudAgents.Repository.tenantGithubApp(scopeOf(CloudAgents.Scope.personalTenantId(other), other)) {
    case Ok(None) -> ()
    case _ -> assertTrue(false, "another tenant sees nothing")
  }
  match CloudAgents.Repository.putTenantGithubApp("654321", pemKey, false, false, sc) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Repository.credentialErrorMessage(e))
  }
  match CloudAgents.Repository.tenantGithubAppStatus(sc) {
    case Ok(Some(s)) -> {
      assertEqual(s.appId, "654321", "replaced")
      assertTrue(not s.requireTokens, "flag replaced")
    }
    case _ -> assertTrue(false, "status expected")
  }
  match CloudAgents.Repository.deleteTenantGithubApp(sc) {
    case Ok(n) -> assertEqualInt(n, 1, "one row cleared")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.Repository.tenantGithubApp(sc) {
    case Ok(None) -> ()
    case _ -> assertTrue(false, "cleared")
  }
}

test "the key is stored as ciphertext" {
  if not live() {
    return
  }
  migrate()
  val owner = newUser()
  val sc = scopeOf(CloudAgents.Scope.personalTenantId(owner), owner)
  match CloudAgents.Repository.putTenantGithubApp("123456", pemKey, false, false, sc) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Repository.credentialErrorMessage(e))
  }
  val u = match CloudAgents.PgStore.open(sc) { case Ok(x) -> x; case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = match CloudAgents.PgStore.q(u, "SELECT key_encrypted FROM tenant_github_apps", []) {
    case Ok(r) -> r
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(rows.length, 1, "one row")
  val raw = CloudAgents.PgStore.col(rows[0], "key_encrypted")
  assertTrue(raw.length > 0 and not raw.contains("BEGIN"), "stored value is ciphertext")
}

test "handlers authorise owner/admin only, validate input, and never return the key" {
  if not live() {
    return
  }
  migrate()
  val owner = newUser()
  val admin = newUser()
  val member = newUser()
  val stranger = newUser()
  val orgId = orgWith(owner, admin, "admin")
  match CloudAgents.PgStore.Orgs.acceptInvitation(member, match CloudAgents.PgStore.Orgs.createInvitation(owner, orgId, loginOf(member), "member") { case Ok(c) -> c.token; case Err(f) -> panic("invite") }) {
    case Ok(_) -> ()
    case Err(f) -> panic(CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }

  asUser(owner)
  assertEqual(body(CloudAgents.Orgs.getGithubAppHandler(orgId)), "{\"configured\":false}", "absent at first")
  assertEqualInt(httpStatus(setApp(orgId, request("bad id!", pemKey, false))), 400, "bad app id")
  assertEqualInt(httpStatus(setApp(orgId, request("123456", "", false))), 400, "no key")
  assertEqualInt(httpStatus(setApp(orgId, request("123456", "-----BEGIN RSA PRIVATE KEY-----\nnope\n-----END RSA PRIVATE KEY-----", false))), 400, "unusable key")
  val setBody = body(setApp(orgId, request("  123456  ", pemKey, true)))
  assertTrue(setBody.startsWith("{\"configured\":true,\"appId\":\"123456\",\"requireTokens\":true,\"strictIsolation\":false"), "set reports the App: " + setBody)
  assertTrue(not setBody.contains("BEGIN") and not setBody.contains("PRIVATE"), "set never echoes the key")
  assertTrue(not body(CloudAgents.Orgs.getGithubAppHandler(orgId)).contains("PRIVATE"), "get never returns the key")

  asUser(admin)
  assertEqualInt(httpStatus(CloudAgents.Orgs.getGithubAppHandler(orgId)), 200, "admin may read")

  asUser(member)
  assertEqualInt(httpStatus(CloudAgents.Orgs.getGithubAppHandler(orgId)), 403, "member may not read")
  assertEqualInt(httpStatus(setApp(orgId, request("123456", pemKey, false))), 403, "member may not set")
  assertEqualInt(httpStatus(CloudAgents.Orgs.clearGithubAppHandler(orgId)), 403, "member may not clear")

  asUser(stranger)
  assertEqualInt(httpStatus(CloudAgents.Orgs.getGithubAppHandler(orgId)), 404, "non-member sees not found")
  assertEqualInt(httpStatus(CloudAgents.Orgs.clearGithubAppHandler(orgId)), 404, "non-member cannot clear")

  asUser(owner)
  assertTrue(body(CloudAgents.Orgs.clearGithubAppHandler(orgId)).contains("ok"), "owner clears")
  assertEqual(body(CloudAgents.Orgs.getGithubAppHandler(orgId)), "{\"configured\":false}", "gone")
}

test "setting an App checks it against GitHub: a rejection or mismatch stores nothing, an outage stores it unverified" {
  if not live() {
    return
  }
  migrate()
  val owner = newUser()
  val orgId = orgWith(owner, newUser(), "admin")
  asUser(owner)
  val rejected = CloudAgents.Orgs.setGithubAppHandlerWith(orgId, request("123456", pemKey, false), FakeApp(mode = "401"))
  assertEqualInt(httpStatus(rejected), 400, "401 from GitHub is a 400")
  val other = CloudAgents.Orgs.setGithubAppHandlerWith(orgId, request("123456", pemKey, false), FakeApp(mode = "other"))
  assertEqualInt(httpStatus(other), 400, "a key for a different App is a 400")
  assertEqual(body(CloudAgents.Orgs.getGithubAppHandler(orgId)), "{\"configured\":false}", "nothing stored by either")
  val down = body(CloudAgents.Orgs.setGithubAppHandlerWith(orgId, request("123456", pemKey, false), FakeApp(mode = "down")))
  assertTrue(down.contains("\"verified\":false") and down.contains("503"), "stored, unverified, with the reason: " + down)
  val ok = body(CloudAgents.Orgs.setGithubAppHandlerWith(orgId, request("Iv1.abc", pemKey, false), FakeApp(mode = "ok")))
  assertTrue(ok.contains("\"verified\":true"), "a client id that matches verifies: " + ok)
  assertTrue(not ok.contains("PRIVATE") and not ok.contains("BEGIN"), "never echoes the key")
}

test "a user's personal App is theirs alone, and the broker sees it under the personal tenant" {
  if not live() {
    return
  }
  migrate()
  val me = newUser()
  val other = newUser()
  asUser(me)
  assertEqual(body(CloudAgents.Orgs.getMyGithubAppHandler()), "{\"configured\":false}", "none at first")
  assertEqualInt(httpStatus(CloudAgents.Orgs.setMyGithubAppHandlerWith(request("bad id!", pemKey, false), FakeApp(mode = "ok"))), 400, "validated like an organisation's")
  val set = body(CloudAgents.Orgs.setMyGithubAppHandlerWith(request("123456", pemKey, false), FakeApp(mode = "ok")))
  assertTrue(set.startsWith("{\"configured\":true,\"appId\":\"123456\""), "set: " + set)
  match CloudAgents.Repository.tenantGithubApp(CloudAgents.Pg.personalScope(me)) {
    case Ok(Some(t)) -> assertEqual(t.appId, "123456", "stored under the personal tenant")
    case _ -> panic("expected the personal App")
  }
  asUser(other)
  assertEqual(body(CloudAgents.Orgs.getMyGithubAppHandler()), "{\"configured\":false}", "another user sees none")
  match CloudAgents.Repository.tenantGithubApp(CloudAgents.Pg.personalScope(other)) {
    case Ok(None) -> ()
    case _ -> panic("another user's personal tenant must have no App")
  }
  asUser(me)
  assertTrue(body(CloudAgents.Orgs.clearMyGithubAppHandler()).contains("ok"), "clears")
  assertEqual(body(CloudAgents.Orgs.getMyGithubAppHandler()), "{\"configured\":false}", "gone")
}
