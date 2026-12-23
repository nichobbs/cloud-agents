//! The run credential grant record over live Postgres (docs/runner-credentials.md D5):
//! append-only by privilege, the startup self-check, the fail-closed write, what the
//! endpoint shows to whom, and that nothing secret can be stored in a row.
@test_module
package CloudAgents.CredentialGrantsTests

import Std.Core
import Db as LyricDb
import Std.Environment
import Std.Testing
import Std.Uuid
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.CredentialGrantHandlers
import CloudAgents.Db
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.Pg.Schema
import CloudAgents.Pg.SelfCheck
import CloudAgents.PgStore.CredentialGrants
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.SecurityEvents
import CloudAgents.PgStore.Tenancy
import CloudAgents.RunnerBroker
import CloudAgents.RunnerCredentials
import CloudAgents.Scope
import extern System.Environment as Env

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
  println("SKIP: credential grant tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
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

func ownerSql(stmtText: in String): Unit {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val none: slice[String] = []
  match conn.execute(LyricDb.unsafeRawSql(stmtText), none) {
    case Ok(_) -> ()
    case Err(e) -> panic(stmtText + ": " + e.message)
  }
}

func uid(): String {
  return Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

func newUser(): String {
  val u = "t-grants-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return u
}

func grant(sessionId: in String, runSeq: in Int, tenantId: in String, userId: in String, names: in slice[String]): CloudAgents.RunnerCredentials.GrantRecord {
  val repos: slice[String] = ["acme/web"]
  return CloudAgents.RunnerCredentials.GrantRecord(
    sessionId = sessionId, runSeq = runSeq, tenantId = tenantId, userId = userId, harness = "claude", mode = "default",
    credentialNames = names, repoSource = "app_token", appRepos = repos, appPermissions = permissionsJson(),
    appTokenExpiresAt = "2026-12-03T10:00:00Z", installationId = "42", appFallback = "", modelSource = ""
  )
}

func mustList(sessionId: in String, tenantId: in String): slice[CloudAgents.PgStore.CredentialGrants.StoredGrant] {
  return match CloudAgents.PgStore.CredentialGrants.listForSession(sessionId, tenantId) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

test "a grant is stored with its names, source, repositories, expiry and a digest, and read back in order" {
  if not live() {
    return
  }
  val u = newUser()
  val t = CloudAgents.Scope.personalTenantId(u)
  val s = "s-" + uid()
  val names: slice[String] = ["OPENAI_API_KEY", "ANTHROPIC_API_KEY"]
  match CloudAgents.PgStore.CredentialGrants.record(grant(s, 1, t, u, names)) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.CredentialGrants.record(grant(s, 2, t, u, names)) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val rows = mustList(s, t)
  assertEqualInt(rows.length.toInt(), 2, "two runs, two rows")
  assertEqualInt(rows[0].runSeq, 1, "oldest first")
  assertEqualInt(rows[1].runSeq, 2, "then the next")
  assertEqual(rows[0].credentialNames, "[\"ANTHROPIC_API_KEY\",\"OPENAI_API_KEY\"]", "names, sorted, as JSON")
  assertEqual(rows[0].repoSource, "app_token", "the source")
  assertEqual(rows[0].appRepos, "[\"acme/web\"]", "the repositories")
  assertEqual(rows[0].appTokenExpiresAt, "2026-12-03T10:00:00Z", "the expiry")
  assertEqual(rows[0].installationId, "42", "the installation")
  assertEqual(rows[0].grantDigest, grantDigest(grant(s, 1, t, u, names)), "the digest is the digest of the canonical record")
  assertEqual(toString(rows[0].grantDigest.length.toInt()), "64", "sha-256 hex")
}

test "another tenant's session id lists nothing: reads are tenant-scoped" {
  if not live() {
    return
  }
  val u = newUser()
  val other = newUser()
  val s = "s-" + uid()
  val names: slice[String] = ["ANTHROPIC_API_KEY"]
  match CloudAgents.PgStore.CredentialGrants.record(grant(s, 1, CloudAgents.Scope.personalTenantId(u), u, names)) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(mustList(s, CloudAgents.Scope.personalTenantId(other)).length.toInt(), 0, "the other tenant sees nothing")
  assertEqualInt(mustList(s, CloudAgents.Scope.personalTenantId(u)).length.toInt(), 1, "the owner's tenant does")
}

test "the service role can append and read grants but UPDATE, DELETE and TRUNCATE are denied" {
  if not live() {
    return
  }
  val u = newUser()
  val t = CloudAgents.Scope.personalTenantId(u)
  val s = "s-" + uid()
  val names: slice[String] = ["ANTHROPIC_API_KEY"]
  match CloudAgents.PgStore.CredentialGrants.record(grant(s, 1, t, u, names)) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val conn = match CloudAgents.Pg.connectService() {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  defer {
    conn.close()
  }
  val mine: slice[String] = [s]
  val none: slice[String] = []
  match conn.execute(LyricDb.sql("UPDATE run_credential_grants SET mode = 'all' WHERE session_id = @p0"), mine) {
    case Ok(_) -> assertTrue(false, "UPDATE must be denied")
    case Err(e) -> assertTrue(e.message.contains("permission denied"), "UPDATE: " + e.message)
  }
  match conn.execute(LyricDb.sql("DELETE FROM run_credential_grants WHERE session_id = @p0"), mine) {
    case Ok(_) -> assertTrue(false, "DELETE must be denied")
    case Err(e) -> assertTrue(e.message.contains("permission denied"), "DELETE: " + e.message)
  }
  match conn.execute(LyricDb.unsafeRawSql("TRUNCATE run_credential_grants"), none) {
    case Ok(_) -> assertTrue(false, "TRUNCATE must be denied")
    case Err(e) -> assertTrue(e.message.contains("permission denied"), "TRUNCATE: " + e.message)
  }
  assertEqualInt(mustList(s, t).length.toInt(), 1, "the row survived")
}

test "the startup self-check refuses a service role that could change run_credential_grants" {
  if not live() {
    return
  }
  ownerSql("GRANT UPDATE ON public.run_credential_grants TO cloudagents_app")
  defer {
    ownerSql("REVOKE UPDATE ON public.run_credential_grants FROM cloudagents_app")
  }
  val conn = match CloudAgents.Pg.connectService() {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  defer {
    conn.close()
  }
  match CloudAgents.Pg.SelfCheck.check(conn) {
    case Ok(_) -> assertTrue(false, "the self-check must refuse an updatable grants table")
    case Err(m) -> assertTrue(m.contains("run_credential_grants"), "names the table: " + m)
  }
}

test "the table has no column that could hold a value, a token or a key" {
  if not live() {
    return
  }
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val none: slice[String] = []
  val rows = match conn.query(LyricDb.sql("SELECT column_name FROM information_schema.columns WHERE table_name = 'run_credential_grants' ORDER BY ordinal_position"), none) {
    case Ok(r) -> r
    case Err(e) -> panic(e.message)
  }
  var all = ""
  for r in rows {
    all = all + LyricDb.dbGetString(r, "column_name") + ","
  }
  for forbidden in ["token,", "value", "secret", "key,", "password", "jwt"] {
    assertFalse(all.contains(forbidden), "no column named like " + forbidden + ": " + all)
  }
  assertTrue(all.contains("credential_names"), "names are there: " + all)
}

test "a run whose grant cannot be recorded is not started: the write fails closed" {
  if not live() {
    return
  }
  val u = newUser()
  val t = CloudAgents.Scope.personalTenantId(u)
  val names: slice[String] = ["ANTHROPIC_API_KEY"]
  val repo = VaultFallback(kind = "no_installation", reason = "test")
  ownerSql("REVOKE INSERT ON public.run_credential_grants FROM cloudagents_app")
  var refused = false
  match recordRunGrant("s-" + uid(), 1, t, u, "claude", "default", names, repo) {
    case Ok(_) -> {
      refused = false
    }
    case Err(m) -> {
      refused = m.contains("was not started")
    }
  }
  ownerSql("GRANT INSERT ON public.run_credential_grants TO cloudagents_app")
  assertTrue(refused, "an unwritable record refuses the run")
}

test "recordRunGrant writes the row and a runner_credentials event naming names only" {
  if not live() {
    return
  }
  val u = newUser()
  val t = CloudAgents.Scope.personalTenantId(u)
  val s = "s-" + uid()
  val names: slice[String] = ["ANTHROPIC_API_KEY", "GITHUB_TOKEN"]
  val repos: slice[String] = ["acme/web"]
  val repo = AppToken(token = "ghs_MUSTNEVERBESTORED", expiresAt = "2026-12-03T10:00:00Z", installationId = "42", permissions = permissionsJson(), repos = repos, source = "app_token")
  match recordRunGrant(s, 3, t, u, "claude", "default", names, repo) {
    case Ok(_) -> ()
    case Err(m) -> panic(m)
  }
  val rows = mustList(s, t)
  assertEqualInt(rows.length.toInt(), 1, "one row")
  assertEqual(rows[0].repoSource, "app_token", "an App token")
  assertEqual(rows[0].appRepos, "[\"acme/web\"]", "its repositories")
  assertEqualInt(rows[0].runSeq, 3, "the run")
  var seen = false
  match CloudAgents.PgStore.SecurityEvents.listEvents(
    VisOperator(tenantFilter = ""),
    EventFilter(action = "runner_credentials", outcome = "", actor = u, before = "", limit = 10)
  ) {
    case Ok(evs) -> {
      for e in evs {
        if e.target.contains(s) {
          seen = true
          assertTrue(e.target.contains("ANTHROPIC_API_KEY,GITHUB_TOKEN"), "names: " + e.target)
          assertTrue(e.target.contains("source:app_token"), "source: " + e.target)
          assertFalse(e.target.contains("ghs_MUSTNEVERBESTORED"), "never the token")
        }
      }
    }
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(seen, "the security event exists")
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = [s]
  val dump = match conn.query(LyricDb.sql("SELECT run_credential_grants::text AS whole FROM run_credential_grants WHERE session_id = @p0"), params) {
    case Ok(r) -> LyricDb.dbGetString(r[0], "whole")
    case Err(e) -> panic(e.message)
  }
  assertFalse(dump.contains("ghs_MUSTNEVERBESTORED"), "the token is nowhere in the row")
}

// ─── The endpoint ────────────────────────────────────────────────────────────
func asUser(userId: in String, tenantId: in String): Unit {
  CloudAgents.Auth.setCurrentUserId(userId)
  CloudAgents.Auth.setCurrentTenantId(tenantId)
}

func listFor(sessionId: in String): String {
  return match CloudAgents.CredentialGrantHandlers.listGrantsHandler(sessionId) {
    case Ok(j) -> j
    case Err(e) -> "ERR " + toString(e.status)
  }
}

test "the endpoint shows a user their own runs, an organisation owner everyone's, and a member of nothing else's" {
  if not live() {
    return
  }
  val owner = newUser()
  val member = newUser()
  val stranger = newUser()
  val org = match CloudAgents.PgStore.Orgs.createNativeOrg(owner, "Grants " + uid().substring(0, 6)) {
    case Ok(o) -> o
    case Err(f) -> panic(CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
  val s = "s-" + uid()
  val names: slice[String] = ["ANTHROPIC_API_KEY"]
  match CloudAgents.PgStore.CredentialGrants.record(grant(s, 1, org.id, member, names)) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.CredentialGrants.record(grant(s, 2, org.id, owner, names)) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  asUser(member, org.id)
  val asMember = listFor(s)
  assertTrue(asMember.contains("\"runSeq\":1"), "the member sees their own run: " + asMember)
  assertFalse(asMember.contains("\"runSeq\":2"), "but not the owner's: " + asMember)
  asUser(owner, org.id)
  val asOwner = listFor(s)
  assertTrue(asOwner.contains("\"runSeq\":1") and asOwner.contains("\"runSeq\":2"), "the owner sees both: " + asOwner)
  assertTrue(asOwner.contains("\"credentialNames\":[\"ANTHROPIC_API_KEY\"]"), "names as an array: " + asOwner)
  assertTrue(asOwner.contains("\"repoSource\":\"app_token\""), "the source: " + asOwner)
  assertTrue(asOwner.contains("\"appPermissions\":{"), "permissions as an object: " + asOwner)
  assertTrue(asOwner.contains("\"digest\":\""), "the digest: " + asOwner)
  asUser(stranger, CloudAgents.Scope.personalTenantId(stranger))
  assertEqual(listFor(s), "{\"grants\":[]}", "a user in another tenant sees nothing")
  asUser("", "")
}

test "only an owner or admin may see other members' runs" {
  assertTrue(mayViewOthers("owner"), "owner")
  assertTrue(mayViewOthers("admin"), "admin")
  assertFalse(mayViewOthers("member"), "member")
  assertFalse(mayViewOthers(""), "no membership")
  assertFalse(mayViewOthers("viewer"), "anything else")
}

// ─── Review round ────────────────────────────────────────────────────────────
func allSql(migration: in CloudAgents.Pg.Schema.PgMigration): String {
  var acc = ""
  for stmt in migration.statements {
    acc = acc + stmt + "\n"
  }
  return acc
}

test "the migrations that create and change run_credential_grants grant the service role INSERT and SELECT only" {
  var seen = 0
  for m in CloudAgents.Pg.Schema.migrations() {
    val text = allSql(m)
    if text.contains("run_credential_grants") {
      seen = seen + 1
      val upper = text.replace("\n", " ")
      assertFalse(upper.contains("GRANT UPDATE"), m.version + ": no UPDATE grant")
      assertFalse(upper.contains("GRANT DELETE"), m.version + ": no DELETE grant")
      assertFalse(upper.contains("TRUNCATE"), m.version + ": no TRUNCATE")
      assertFalse(upper.contains("GRANT ALL"), m.version + ": no blanket grant")
      assertFalse(upper.contains("SELECT, INSERT, UPDATE"), m.version + ": not the read-write grant the other tables get")
      assertFalse(upper.contains("ENABLE ROW LEVEL"), m.version + ": a global table, like security_events")
    }
  }
  assertEqual(toString(seen), "7", "migrations 0010, 0011, 0016, 0022, 0026, 0028 (two partial indexes) and 0032")
  var creates = ""
  for m in CloudAgents.Pg.Schema.migrations() {
    if m.version == "0010_run_credential_grants" {
      creates = allSql(m)
    }
  }
  assertTrue(creates.contains("GRANT SELECT, INSERT ON public.run_credential_grants TO cloudagents_app"), "the one grant it makes")
}

test "on a migrated database the service role holds INSERT and SELECT on the grants and nothing that changes a row" {
  if not live() {
    return
  }
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val none: slice[String] = []
  val rows = match conn.query(
    LyricDb.sql(
      "SELECT has_table_privilege('cloudagents_app', 'public.run_credential_grants', 'INSERT')::text AS ins, has_table_privilege('cloudagents_app', 'public.run_credential_grants', 'SELECT')::text AS sel, (has_table_privilege('cloudagents_app', 'public.run_credential_grants', 'UPDATE') OR has_table_privilege('cloudagents_app', 'public.run_credential_grants', 'DELETE') OR has_table_privilege('cloudagents_app', 'public.run_credential_grants', 'TRUNCATE'))::text AS bad"
    ),
    none
  ) {
    case Ok(r) -> r
    case Err(e) -> panic(e.message)
  }
  assertEqual(LyricDb.dbGetString(rows[0], "ins"), "true", "INSERT")
  assertEqual(LyricDb.dbGetString(rows[0], "sel"), "true", "SELECT")
  assertEqual(LyricDb.dbGetString(rows[0], "bad"), "false", "no UPDATE, DELETE or TRUNCATE")
}

func baseGrant(
  sessionId: in String, runSeq: in Int, tenantId: in String, userId: in String, mode: in String, names: in slice[String], source: in String, fallback: in String
): CloudAgents.RunnerCredentials.GrantRecord {
  val none: slice[String] = []
  return CloudAgents.RunnerCredentials.GrantRecord(
    sessionId = sessionId, runSeq = runSeq, tenantId = tenantId, userId = userId, harness = "claude", mode = mode,
    credentialNames = names, repoSource = source, appRepos = none, appPermissions = "", appTokenExpiresAt = "",
    installationId = "", appFallback = fallback, modelSource = ""
  )
}

func put(g: in CloudAgents.RunnerCredentials.GrantRecord): Unit {
  match CloudAgents.PgStore.CredentialGrants.record(g) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

test "the reason a configured App fell back is stored and shown" {
  if not live() {
    return
  }
  val u = newUser()
  val t = CloudAgents.Scope.personalTenantId(u)
  val s = "s-" + uid()
  val names: slice[String] = ["ANTHROPIC_API_KEY", "GITHUB_TOKEN"]
  put(baseGrant(s, 1, t, u, "default", names, "vault", "no_installation"))
  val rows = mustList(s, t)
  assertEqual(rows[0].appFallback, "no_installation", "stored")
  assertEqual(rows[0].repoSource, "vault", "the source")
  asUser(u, t)
  assertTrue(listFor(s).contains("\"appFallback\":\"no_installation\""), "and returned by the endpoint: " + listFor(s))
  asUser("", "")
}

test "recordRunGrant records the fallback reason of a vault fallback" {
  if not live() {
    return
  }
  val u = newUser()
  val t = CloudAgents.Scope.personalTenantId(u)
  val s = "s-" + uid()
  val names: slice[String] = ["GITHUB_TOKEN"]
  match recordRunGrant(s, 2, t, u, "claude", "default", names, VaultFallback(kind = "repos_not_covered", reason = "two owners")) {
    case Ok(_) -> ()
    case Err(m) -> panic(m)
  }
  assertEqual(mustList(s, t)[0].appFallback, "repos_not_covered", "the reason")
}

test "request_secret policy reads the run's grant: GitHub names, selected profiles, unreadable state" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_REQUIRE_APP_TOKENS", "")
  val u = newUser()
  val t = CloudAgents.Scope.personalTenantId(u)
  val none: slice[String] = []
  val noRows = "s-" + uid()
  assertEqual(CloudAgents.RunnerBroker.secretRequestRefusal(noRows, t, "NPM_TOKEN"), "", "no grant yet: a default run, a human decides")
  assertEqual(CloudAgents.RunnerBroker.secretRequestRefusal(noRows, t, "GITHUB_TOKEN"), "", "and GITHUB_TOKEN is allowed with no App in play, as before")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_REQUIRE_APP_TOKENS", "1")
  assertTrue(CloudAgents.RunnerBroker.secretRequestRefusal(noRows, t, "gh_token").length.toInt() > 0, "required: a GitHub token under any case is refused")
  assertEqual(CloudAgents.RunnerBroker.secretRequestRefusal(noRows, t, "NPM_TOKEN"), "", "required: other names are not")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_REQUIRE_APP_TOKENS", "")

  val appSession = "s-" + uid()
  put(baseGrant(appSession, 1, t, u, "default", none, "app_token", ""))
  assertTrue(CloudAgents.RunnerBroker.secretRequestRefusal(appSession, t, "COPILOT_GITHUB_TOKEN").length.toInt() > 0, "an App token is in use: no GitHub token")
  assertEqual(CloudAgents.RunnerBroker.secretRequestRefusal(appSession, t, "NPM_TOKEN"), "", "other names pass")

  val profileSession = "s-" + uid()
  val granted: slice[String] = ["ANTHROPIC_API_KEY", "CLOUD_AGENTS_CALLBACK_TOKEN"]
  put(baseGrant(profileSession, 1, t, u, "profile", granted, "none", ""))
  assertEqual(CloudAgents.RunnerBroker.secretRequestRefusal(profileSession, t, "ANTHROPIC_API_KEY"), "", "a granted name")
  assertTrue(CloudAgents.RunnerBroker.secretRequestRefusal(profileSession, t, "NPM_TOKEN").length.toInt() > 0, "a selected profile's run cannot ask for more")
  // A request_secret row of an earlier delivery does not become the run's mode.
  val extra: slice[String] = ["NPM_TOKEN"]
  put(baseGrant(profileSession, 1, t, u, "default", extra, "request_secret", ""))
  assertTrue(CloudAgents.RunnerBroker.secretRequestRefusal(profileSession, t, "NPM_TOKEN").length.toInt() > 0, "the base grant still decides")

  val legacySession = "s-" + uid()
  put(baseGrant(legacySession, 1, t, u, "legacy", none, "vault", ""))
  assertEqual(CloudAgents.RunnerBroker.secretRequestRefusal(legacySession, t, "NPM_TOKEN"), "", "legacy and all runs may ask, with an approval")
}

test "a credential delivered through request_secret is recorded as a grant of the run, names only" {
  if not live() {
    return
  }
  val u = newUser()
  val t = CloudAgents.Scope.personalTenantId(u)
  val s = "s-" + uid()
  val none: slice[String] = []
  put(baseGrant(s, 4, t, u, "default", none, "none", ""))
  match recordSecretGrant(s, t, u, "NPM_TOKEN") {
    case Ok(_) -> ()
    case Err(m) -> panic(m)
  }
  val rows = mustList(s, t)
  assertEqual(toString(rows.length.toInt()), "2", "the run's grant and the delivery")
  assertEqual(rows[1].repoSource, "request_secret", "source")
  assertEqual(rows[1].credentialNames, "[\"NPM_TOKEN\"]", "the one name")
  assertEqualInt(rows[1].runSeq, 4, "the same run")
  assertEqual(rows[1].mode, "default", "the run's mode")
  assertEqual(rows[1].harness, "claude", "the run's harness")
  assertEqual(toString(rows[1].grantDigest.length.toInt()), "64", "attestable like any other row")
}
