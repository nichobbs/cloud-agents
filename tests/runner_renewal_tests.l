//! Renewal of a run's GitHub App token (docs/runner-credentials.md "Renewal", #1368) over live
//! Postgres, through a fake GitHub: the kill switch refuses, only a RUNNING run renews, the
//! renewal is recorded in the append-only grant table BEFORE a token is served (and a failed
//! record serves nothing), the previous token is revoked and the stash swapped, the early-window
//! and per-run bounds, the vault-token answer, the callback-token handler path, and that a
//! renewal row never becomes the base grant `request_secret` reads.
@test_module
package CloudAgents.RunnerRenewalTests

import Std.Core
import Db as LyricDb
import Std.Environment
import Std.Parse
import Std.Task
import Std.Testing
import Std.Uuid
import CloudAgents.Auth
import CloudAgents.Callbacks
import CloudAgents.Db
import CloudAgents.Freeze
import CloudAgents.GitHubApp
import CloudAgents.KeyCache
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.PgStore
import CloudAgents.PgStore.CredentialGrants
import CloudAgents.PgStore.Freezes
import CloudAgents.PgStore.Tenancy
import CloudAgents.PlatformMint
import CloudAgents.Repository
import CloudAgents.RunnerBroker
import CloudAgents.RunnerCredentials
import CloudAgents.SessionStore
import Web
import extern System.Environment as Env
import extern System.Threading.Thread as DotNetThread

val testKey: String = generateKeyPem()

// Instants: the run "started" at 1700000000 with a token expiring 3600 later.
val startedAt: Long = 1700000000.toLong()
val startExpiry = "2023-11-14T23:13:20Z"
val nearExpiry: Long = 1700003000.toLong()
val renewedExpiry = "2023-11-15T00:03:20Z"
val laterExpiry = "2023-11-15T00:53:20Z"
val laterNow: Long = 1700006000.toLong()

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
  println("SKIP: runner renewal tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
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
  val u = "t-renew-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return u
}

// ─── A fake GitHub that counts and remembers ─────────────────────────────────
protected type PortLog {
  var table: CloudAgents.KeyCache.Hashtable = CloudAgents.KeyCache.newTable()
  entry write(key: in String, value: in String): Unit {
    CloudAgents.KeyCache.putTextIn(table, key, value)
  }
  entry read(key: in String): String {
    return CloudAgents.KeyCache.textIn(table, key)
  }
  /// Atomic read-modify-write, for counters bumped by parallel renewals.
  entry append(key: in String, suffix: in String): Unit {
    CloudAgents.KeyCache.putTextIn(table, key, CloudAgents.KeyCache.textIn(table, key) + suffix)
  }
}

val portLog = PortLog()

record FakePort {
}

func mintCount(): Int {
  return portLog.read("mints").length.toInt()
}

func lastToken(): String {
  return "ghs_RENEWED_" + toString(mintCount())
}

func revokedList(): String {
  return portLog.read("revoked")
}

func resetPort(expiry: in String): Unit {
  portLog.write("mints", "")
  portLog.write("revoked", "")
  portLog.write("expiry", expiry)
  portLog.write("failmint", "")
  portLog.write("slowmint", "")
  portLog.write("mint404", "")
  portLog.write("posts", "")
}

impl GitHubPort for FakePort {
  func get(path: in String, jwt: in String): Result[String, String] {
    return Ok(value = "{\"id\":4242}")
  }

  func post(path: in String, jwt: in String, body: in String): Result[String, String] {
    portLog.append("posts", "x")
    if portLog.read("mint404").length.toInt() > 0 {
      return Err(error = "POST https://api.github.com/x failed: (404) unexpected status")
    }
    if portLog.read("failmint").length.toInt() > 0 {
      return Err(error = "fake GitHub is down")
    }
    // A slow GitHub widens the window in which parallel renewals overlap (set per test).
    if portLog.read("slowmint").length.toInt() > 0 {
      DotNetThread.Sleep(200)
    }
    portLog.append("mints", "x")
    return Ok(
      value = "{\"token\":\"" + lastToken() + "\",\"expires_at\":\"" + portLog.read("expiry") + "\",\"repository_selection\":\"selected\"}"
    )
  }

  func delete(path: in String, bearer: in String): Result[String, String] {
    portLog.append("revoked", "|" + bearer)
    return Ok(value = "")
  }
}

func app(): Option[AppConfig] {
  return Some(value = AppConfig(appId = "123456", keyPem = testKey))
}

// ─── A running session with a base grant ─────────────────────────────────────
record World {
  sessionId: String
  userId: String
  sc: CloudAgents.Pg.TenantScope
}

func setSessionColumns(owner: in String, sessionId: in String, assignments: in String): Unit {
  val u = match CloudAgents.PgStore.open(CloudAgents.Pg.personalScope(owner)) {
    case Ok(x) -> x
    case Err(e) -> panic("setup open failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  defer {
    CloudAgents.PgStore.release(u)
  }
  match CloudAgents.PgStore.ex(u, "UPDATE sessions SET " + assignments + " WHERE id = @p0", [sessionId]) {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "setup update failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.commit(u) {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "setup commit failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func baseGrant(w: in World, runSeq: in Int, source: in String, expiresAt: in String): CloudAgents.RunnerCredentials.GrantRecord {
  val tokenRun = isAppTokenSource(source)
  val repos: slice[String] = if tokenRun { ["acme/web", "acme/lib"] } else { [] }
  val names: slice[String] = if tokenRun { ["ANTHROPIC_API_KEY", "GITHUB_TOKEN"] } else { ["ANTHROPIC_API_KEY"] }
  return CloudAgents.RunnerCredentials.GrantRecord(
    sessionId = w.sessionId, runSeq = runSeq, tenantId = w.sc.tenantId, userId = w.userId, harness = "claude", mode = "default",
    credentialNames = names, repoSource = source, appRepos = repos,
    appPermissions = if tokenRun { permissionsJson() } else { "" },
    appTokenExpiresAt = expiresAt, installationId = if tokenRun { "4242" } else { "" }, appFallback = "", modelSource = ""
  )
}

func recordGrant(g: in CloudAgents.RunnerCredentials.GrantRecord): Unit {
  match CloudAgents.PgStore.CredentialGrants.record(g) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

/// A session of a fresh user, RUNNING as run 3 when `running`, with a base grant of `source`.
func world(source: in String, running: in Bool): World {
  val u = newUser()
  CloudAgents.Auth.setCurrentUserId(u)
  val sid = "renew-" + uid()
  val s = makeAgentSession(
    sessionId = sid, repoUrl = "https://github.com/acme/web", branch = "main", containerId = "", harness = "claude",
    model = "claude-opus-4-8", nativeSessionId = sid
  )
  match addSession(s, CloudAgents.Auth.requestScope()) {
    case Ok(_) -> ()
    case Err(e) -> panic("addSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  if running {
    setSessionColumns(u, sid, "status = 'RUNNING', run_seq = 3")
  }
  val sc = match CloudAgents.SessionStore.sessionRouteScope(sid) {
    case Ok(Some(v)) -> v
    case Ok(None) -> panic("no route for the session")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val w = World(sessionId = sid, userId = u, sc = sc)
  recordGrant(baseGrant(w, 3, source, startExpiry))
  resetPort(renewedExpiry)
  return w
}

func noTenantApp(): Option[TenantApp] {
  return None
}

func renew(w: in World, now: in Long): RenewOutcome {
  return renewRunTokenWith(FakePort(), noTenantApp(), app(), w.sessionId, w.sc, now)
}

func grants(w: in World): slice[CloudAgents.PgStore.CredentialGrants.StoredGrant] {
  return match CloudAgents.PgStore.CredentialGrants.listForSession(w.sessionId, w.sc.tenantId) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func refusedStatus(o: in RenewOutcome): Int {
  return match o {
    case Renewed(_, _) -> 200
    case RenewRefused(status, _, _, _) -> status
  }
}

func refusedCode(o: in RenewOutcome): String {
  return match o {
    case Renewed(_, _) -> "renewed"
    case RenewRefused(_, code, _, _) -> code
  }
}

func freezeKey(tenantId: in String): CloudAgents.Freeze.FreezeKey {
  return match CloudAgents.Freeze.validateKey("tenant", tenantId, "") {
    case Ok(v) -> v
    case Err(e) -> panic(e)
  }
}

// ─── Tests ───────────────────────────────────────────────────────────────────
test "a running App-token run near expiry gets a new repo-restricted token, a grant row, and the old token is revoked" {
  if not live() {
    return
  }
  val w = world("app_token", true)
  // The run's token is in the stash, as createRunnerContainer leaves it.
  assertTrue(stashRunToken(w.sessionId, "rk-1", "ghs_OLD_TOKEN"), "stashed")
  val res = renew(w, nearExpiry)
  match res {
    case Renewed(token, expiresAt) -> {
      assertEqual(token, "ghs_RENEWED_1", "the new token is served")
      assertEqual(expiresAt, renewedExpiry, "with its expiry")
    }
    case RenewRefused(status, code, message, _) -> panic("expected a renewal, got " + toString(status) + " " + code + " " + message)
  }
  assertEqual(revokedList(), "|ghs_OLD_TOKEN", "the previous token was revoked at GitHub")
  val rows = grants(w)
  assertEqualInt(rows.length.toInt(), 2, "the base grant and one renewal row")
  assertEqual(rows[1].repoSource, "app_token_renewal", "recorded as a renewal")
  assertEqualInt(rows[1].runSeq, 3, "against the same run")
  assertEqual(rows[1].appRepos, "[\"acme/lib\",\"acme/web\"]", "for exactly the base grant's repositories")
  assertEqual(rows[1].appTokenExpiresAt, renewedExpiry, "with the new expiry")
  assertEqual(rows[1].credentialNames, "[\"GITHUB_TOKEN\"]", "naming only GITHUB_TOKEN, never a value")
  assertFalse(rows[1].credentialNames.contains("ghs_"), "no token in a grant row")
  // The stash now holds the NEW token: the run's end path revokes it, not the old one.
  assertEqual(revokeRunTokenWith(FakePort(), w.sessionId, "rk-1"), "revoked", "the run's end revokes the stashed token")
  assertEqual(revokedList(), "|ghs_OLD_TOKEN|ghs_RENEWED_1", "and it is the renewed token")
}

test "the response body carries the token, RFC 3339 expiry and epoch expiry" {
  if not live() {
    return
  }
  val w = world("app_token", true)
  match renewalResult(renew(w, nearExpiry)) {
    case Ok(body) -> {
      assertTrue(body.contains("\"token\":\"ghs_RENEWED_1\""), "token")
      assertTrue(body.contains("\"expiresAt\":\"" + renewedExpiry + "\""), "expiry text")
      assertTrue(body.contains("\"expiresAtEpoch\":1700006600"), "expiry epoch")
    }
    case Err(e) -> panic("expected a body, got " + toString(e.status) + " " + e.message)
  }
}

test "a renewal asked for too early is refused with 429 and a wait, mints nothing and records nothing" {
  if not live() {
    return
  }
  val w = world("app_token", true)
  val res = renew(w, startedAt)
  assertEqualInt(refusedStatus(res), 429, "still valid for an hour")
  assertEqual(refusedCode(res), "too_early", "the code")
  match res {
    case RenewRefused(_, _, _, retryAfter) -> assertEqualInt(retryAfter, 3600 - renewalWindowSeconds, "wait until the window opens")
    case Renewed(_, _) -> panic("served")
  }
  assertEqualInt(mintCount(), 0, "no token minted")
  assertEqualInt(grants(w).length.toInt(), 1, "no row recorded")
  match renewalResult(res) {
    case Ok(_) -> panic("served")
    case Err(e) -> assertEqualInt(e.status, 429, "the HTTP status is 429")
  }
}

test "after a renewal the next one waits for the NEW token's window (the rate bound)" {
  if not live() {
    return
  }
  val w = world("app_token", true)
  assertEqual(refusedCode(renew(w, nearExpiry)), "renewed", "first renewal")
  assertEqual(refusedCode(renew(w, nearExpiry + 1.toLong())), "too_early", "an immediate second is refused")
  assertEqualInt(mintCount(), 1, "only one token was minted")
  portLog.write("expiry", laterExpiry)
  assertEqual(refusedCode(renew(w, laterNow)), "renewed", "inside the new token's window it renews again")
  assertEqualInt(grants(w).length.toInt(), 3, "base + two renewals")
}

test "a run is limited to maxRenewalsPerRun renewals" {
  if not live() {
    return
  }
  val w = world("app_token", true)
  var i = 0
  while i < maxRenewalsPerRun {
    val g = baseGrant(w, 3, "app_token", startExpiry)
    recordGrant(
      CloudAgents.RunnerCredentials.GrantRecord(
        sessionId = g.sessionId, runSeq = 3, tenantId = g.tenantId, userId = g.userId, harness = g.harness, mode = g.mode,
        credentialNames = ["GITHUB_TOKEN"], repoSource = renewalGrantSource, appRepos = g.appRepos, appPermissions = g.appPermissions,
        appTokenExpiresAt = startExpiry, installationId = "4242", appFallback = "", modelSource = ""
      )
    )
    i = i + 1
  }
  val res = renew(w, nearExpiry)
  assertEqualInt(refusedStatus(res), 403, "the limit is reached")
  assertEqual(refusedCode(res), "limit_reached", "the code")
  assertEqualInt(mintCount(), 0, "nothing minted")
}

/// Regression (the cap test failed on a fresh database, once in a while on a reused one): the
/// grants of a session must come back OLDEST FIRST by the numeric id. The list once ordered by
/// the text alias `id` (`id::text AS id ... ORDER BY id`), so ids "10".."13" sorted before "9"; the
/// base grant (id 9) then came AFTER its renewals and reset the renewal count to 0, serving a 25th
/// renewal. The sequence is moved to just below a power of ten so the ids cross a digit boundary
/// whatever the database already holds.
test "grants are listed oldest first across a digit boundary of the id, so the renewal count is right" {
  if not live() {
    return
  }
  ownerSql(
    "SELECT setval(pg_get_serial_sequence('public.run_credential_grants', 'id'), " +
      "power(10, length((SELECT coalesce(max(id), 0) + 1 FROM public.run_credential_grants)::text)::int)::bigint - 2)"
  )
  val w = world("app_token", true)
  var i = 0
  while i < maxRenewalsPerRun {
    recordGrant(
      CloudAgents.RunnerCredentials.GrantRecord(
        sessionId = w.sessionId, runSeq = 3, tenantId = w.sc.tenantId, userId = w.userId, harness = "claude", mode = "default",
        credentialNames = ["GITHUB_TOKEN"], repoSource = renewalGrantSource, appRepos = ["acme/web", "acme/lib"],
        appPermissions = "", appTokenExpiresAt = startExpiry, installationId = "4242", appFallback = "", modelSource = ""
      )
    )
    i = i + 1
  }
  val rows = grants(w)
  assertEqualInt(rows.length.toInt(), maxRenewalsPerRun + 1, "base + every renewal")
  assertEqual(rows[0].repoSource, "app_token", "the base grant is first")
  var prev = 0.toLong()
  for r in rows {
    val n = match tryParseLong(r.id) {
      case Ok(v) -> v
      case Err(_) -> -1.toLong()
    }
    assertTrue(n > prev, "ids ascend numerically")
    prev = n
  }
  val res = renew(w, nearExpiry)
  assertEqual(refusedCode(res), "limit_reached", "the cap holds")
  assertEqualInt(mintCount(), 0, "nothing minted")
  // Put the sequence back below the ids this test used (its rows go), so a reused database does
  // not grow a digit on every run.
  ownerSql("DELETE FROM public.run_credential_grants WHERE session_id = '" + w.sessionId + "'")
  ownerSql(
    "SELECT setval(pg_get_serial_sequence('public.run_credential_grants', 'id'), " +
      "coalesce((SELECT max(id) FROM public.run_credential_grants), 1))"
  )
}

test "a renewal for another run number does not count against this run" {
  if not live() {
    return
  }
  val w = world("app_token", true)
  recordGrant(
    CloudAgents.RunnerCredentials.GrantRecord(
      sessionId = w.sessionId, runSeq = 2, tenantId = w.sc.tenantId, userId = w.userId, harness = "claude", mode = "default",
      credentialNames = ["GITHUB_TOKEN"], repoSource = renewalGrantSource, appRepos = ["acme/web"], appPermissions = "",
      appTokenExpiresAt = "2023-11-14T20:00:00Z", installationId = "1", appFallback = "", modelSource = ""
    )
  )
  assertEqual(refusedCode(renew(w, nearExpiry)), "renewed", "an older run's row neither blocks nor times this run")
}

test "a frozen tenant gets no renewal: no mint, no row" {
  if not live() {
    return
  }
  val w = world("app_token", true)
  val k = freezeKey(w.sc.tenantId)
  match CloudAgents.PgStore.Freezes.setFreeze(k, "tester", "owner", "t") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val res = renew(w, nearExpiry)
  assertEqualInt(refusedStatus(res), 403, "refused")
  assertEqualInt(mintCount(), 0, "no token minted while frozen")
  assertEqualInt(grants(w).length.toInt(), 1, "no row")
  match renewalResult(res) {
    case Ok(_) -> panic("served")
    case Err(e) -> assertTrue(e.message.contains("frozen"), "the freeze message reaches the runner")
  }
  match CloudAgents.PgStore.Freezes.clearFreeze(k, "tester", "operator") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(refusedCode(renew(w, nearExpiry)), "renewed", "after the unfreeze it renews")
}

test "a session whose run is not in progress gets no renewal" {
  if not live() {
    return
  }
  val w = world("app_token", false)
  val res = renew(w, nearExpiry)
  assertEqualInt(refusedStatus(res), 409, "refused")
  assertEqual(refusedCode(res), "no_run", "the code")
  assertEqualInt(mintCount(), 0, "no token minted")
  assertEqualInt(grants(w).length.toInt(), 1, "no row")
}

test "a run that used the vault token is told so (409), with nothing minted" {
  if not live() {
    return
  }
  val w = world("vault", true)
  val res = renew(w, nearExpiry)
  assertEqualInt(refusedStatus(res), 409, "not renewable")
  assertEqual(refusedCode(res), "not_renewable", "the code")
  assertEqualInt(mintCount(), 0, "nothing minted")
  match renewalResult(res) {
    case Ok(_) -> panic("served")
    case Err(e) -> {
      assertEqualInt(e.status, 409, "HTTP 409")
      assertTrue(e.message.contains("vault GITHUB_TOKEN"), "the body says why, so the helper keeps the env token")
    }
  }
}

test "a renewal whose grant cannot be recorded is not served and its token is revoked" {
  if not live() {
    return
  }
  val w = world("app_token", true)
  assertTrue(stashRunToken(w.sessionId, "rk-2", "ghs_OLD_TOKEN"), "stashed")
  ownerSql("REVOKE INSERT ON public.run_credential_grants FROM cloudagents_app")
  val res = refusedCode(renew(w, nearExpiry))
  ownerSql("GRANT INSERT ON public.run_credential_grants TO cloudagents_app")
  assertEqual(res, "grant_not_recorded", "refused when the row cannot be written")
  assertEqual(revokedList(), "|ghs_RENEWED_1", "the minted token is revoked, the stashed old one is NOT (still the run's token)")
  assertEqualInt(grants(w).length.toInt(), 1, "no renewal row")
  assertEqual(revokeRunTokenWith(FakePort(), w.sessionId, "rk-2"), "revoked", "the stash still holds the old token")
  assertEqual(revokedList(), "|ghs_RENEWED_1|ghs_OLD_TOKEN", "which the run's end revokes")
}

test "no configured App: 409 and nothing minted" {
  if not live() {
    return
  }
  val w = world("app_token", true)
  val none: Option[AppConfig] = None
  val res = renewRunTokenWith(FakePort(), noTenantApp(), none, w.sessionId, w.sc, nearExpiry)
  assertEqual(refusedCode(res), "app_not_configured", "the code")
  assertEqualInt(refusedStatus(res), 409, "the status")
}

test "an organisation's own App renews a run when the platform has none" {
  if not live() {
    return
  }
  val w = world("app_token", true)
  val none: Option[AppConfig] = None
  val tenant: Option[TenantApp] = Some(value = TenantApp(cfg = AppConfig(appId = "777", keyPem = testKey), requireTokens = false, strictIsolation = false))
  val res = renewRunTokenWith(FakePort(), tenant, none, w.sessionId, w.sc, nearExpiry)
  match res {
    case Renewed(token, _) -> assertEqual(token, "ghs_RENEWED_1", "minted through the organisation's App")
    case _ -> assertTrue(false, "expected a renewal, got " + refusedCode(res))
  }
  assertEqualInt(mintCount(), 1, "one mint")
}

test "a renewal row is never the base grant request_secret reads" {
  if not live() {
    return
  }
  val w = world("app_token", true)
  assertEqual(refusedCode(renew(w, nearExpiry)), "renewed", "renewed")
  assertTrue(
    CloudAgents.RunnerBroker.secretRequestRefusal(w.sessionId, w.sc.tenantId, "GITHUB_TOKEN").length > 0,
    "GITHUB_TOKEN still cannot be requested from the vault: the run's source is still the App token"
  )
}

test "the callback handler authenticates the bearer and answers a vault run 409" {
  if not live() {
    return
  }
  val w = world("vault", true)
  val token = match CloudAgents.SessionStore.mintCallbackToken(w.sessionId, CloudAgents.Pg.personalScope(w.userId)) {
    case Ok(t) -> t
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match renewGithubTokenHandler(w.sessionId, "Bearer wrong-token") {
    case Ok(_) -> panic("served on a bad token")
    case Err(e) -> assertEqualInt(e.status, 401, "a wrong callback token is refused")
  }
  match renewGithubTokenHandler(w.sessionId, "") {
    case Ok(_) -> panic("served with no token")
    case Err(e) -> assertEqualInt(e.status, 401, "so is none")
  }
  match renewGithubTokenHandler(w.sessionId, "Bearer " + token) {
    case Ok(_) -> panic("a vault run was served a token")
    case Err(e) -> {
      assertEqualInt(e.status, 409, "authenticated, then told it is not renewable")
      assertTrue(e.message.contains("vault GITHUB_TOKEN"), "with the reason")
    }
  }
}

// ─── Concurrency: renewals of one run are serialised (migration 0019) ────────
/// One renewal as a parallel caller makes it: its own connections, the shared fake GitHub.
/// The first `await` moves the rest onto a pool thread: an async body with no await before its
/// blocking calls would run inline inside `spawn`, one caller after another, and never overlap.
async func renewAsync(sessionId: in String, sc: in CloudAgents.Pg.TenantScope, now: in Long): String {
  await Std.Task.delay(20)
  return refusedCode(renewRunTokenWith(FakePort(), noTenantApp(), app(), sessionId, sc, now))
}

func countOf(codes: in slice[String], code: in String): Int {
  var n = 0
  for c in codes {
    if c == code {
      n = n + 1
    }
  }
  return n
}

func seedRenewals(w: in World, count: in Int): Unit {
  var i = 0
  while i < count {
    recordGrant(
      CloudAgents.RunnerCredentials.GrantRecord(
        sessionId = w.sessionId, runSeq = 3, tenantId = w.sc.tenantId, userId = w.userId, harness = "claude", mode = "default",
        credentialNames = ["GITHUB_TOKEN"], repoSource = renewalGrantSource, appRepos = ["acme/web", "acme/lib"],
        appPermissions = "", appTokenExpiresAt = startExpiry, installationId = "4242", appFallback = "", modelSource = ""
      )
    )
    i = i + 1
  }
}

func renewalRows(w: in World): Int {
  var n = 0
  for r in grants(w) {
    if r.repoSource == renewalGrantSource {
      n = n + 1
    }
  }
  return n
}

func leaseRow(w: in World, untilSql: in String): Unit {
  val u = match CloudAgents.PgStore.open(w.sc) {
    case Ok(x) -> x
    case Err(e) -> panic("lease setup open failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  defer {
    CloudAgents.PgStore.release(u)
  }
  match CloudAgents.PgStore.ex(
    u, "INSERT INTO run_renewal_leases (session_id, lease_token, lease_until) VALUES (@p0, 'crashed-holder', " + untilSql + ")", [w.sessionId]
  ) {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "lease setup failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.commit(u) {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "lease setup commit failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

test "parallel renewals at the per-run cap: exactly the allowed number succeed, one row each, no overshoot" {
  if not live() {
    return
  }
  val w = world("app_token", true)
  // Two renewals short of the cap, and a fake GitHub that always issues a token still inside the
  // window, so the cap is the only limit that can stop a caller.
  seedRenewals(w, maxRenewalsPerRun - 2)
  resetPort(startExpiry)
  portLog.write("slowmint", "1")
  val sid = w.sessionId
  val sc = w.sc
  var codes: slice[String] = []
  scope {
    val t1 = spawn renewAsync(sid, sc, nearExpiry)
    val t2 = spawn renewAsync(sid, sc, nearExpiry)
    val t3 = spawn renewAsync(sid, sc, nearExpiry)
    val t4 = spawn renewAsync(sid, sc, nearExpiry)
    val t5 = spawn renewAsync(sid, sc, nearExpiry)
    val t6 = spawn renewAsync(sid, sc, nearExpiry)
    val t7 = spawn renewAsync(sid, sc, nearExpiry)
    val t8 = spawn renewAsync(sid, sc, nearExpiry)
    val r1 = await t1
    val r2 = await t2
    val r3 = await t3
    val r4 = await t4
    val r5 = await t5
    val r6 = await t6
    val r7 = await t7
    val r8 = await t8
    codes = [r1, r2, r3, r4, r5, r6, r7, r8]
  }
  assertEqualInt(countOf(codes, "renewed"), 2, "exactly the two renewals the cap still allows")
  assertEqualInt(countOf(codes, "limit_reached"), 6, "every other caller is refused by the cap")
  assertEqualInt(mintCount(), 2, "two tokens were minted, no more")
  assertEqualInt(renewalRows(w), maxRenewalsPerRun, "the run ends exactly at the cap: one row per success")
  // Put the sequence back below the ids this test used (its rows go), as the cap test does.
  ownerSql("DELETE FROM public.run_credential_grants WHERE session_id = '" + w.sessionId + "'")
  ownerSql(
    "SELECT setval(pg_get_serial_sequence('public.run_credential_grants', 'id'), " +
      "coalesce((SELECT max(id) FROM public.run_credential_grants), 1))"
  )
}

test "parallel renewals inside one window: one token is minted, the rest wait their turn (too_early)" {
  if not live() {
    return
  }
  val w = world("app_token", true)
  portLog.write("slowmint", "1")
  val sid = w.sessionId
  val sc = w.sc
  var codes: slice[String] = []
  scope {
    val t1 = spawn renewAsync(sid, sc, nearExpiry)
    val t2 = spawn renewAsync(sid, sc, nearExpiry)
    val t3 = spawn renewAsync(sid, sc, nearExpiry)
    val t4 = spawn renewAsync(sid, sc, nearExpiry)
    val t5 = spawn renewAsync(sid, sc, nearExpiry)
    val t6 = spawn renewAsync(sid, sc, nearExpiry)
    val r1 = await t1
    val r2 = await t2
    val r3 = await t3
    val r4 = await t4
    val r5 = await t5
    val r6 = await t6
    codes = [r1, r2, r3, r4, r5, r6]
  }
  assertEqualInt(countOf(codes, "renewed"), 1, "one token per window")
  assertEqualInt(countOf(codes, "too_early"), 5, "the others see the new token's expiry and wait")
  assertEqualInt(mintCount(), 1, "only one token was minted at GitHub")
  assertEqualInt(renewalRows(w), 1, "and one renewal row recorded")
}

test "a failed mint consumes no renewal and blocks no one: the next renewal succeeds at once" {
  if not live() {
    return
  }
  val w = world("app_token", true)
  portLog.write("failmint", "1")
  val failed = renew(w, nearExpiry)
  assertEqualInt(refusedStatus(failed), 502, "the mint failure is answered 502")
  assertEqual(refusedCode(failed), "mint_failed", "the code")
  assertEqualInt(renewalRows(w), 0, "no renewal was recorded, so none counts against the cap")
  portLog.write("failmint", "")
  assertEqual(refusedCode(renew(w, nearExpiry)), "renewed", "the lease was released: the retry is not blocked")
  assertEqualInt(renewalRows(w), 1, "now exactly one renewal")
}

test "a lease held by a crashed renewal blocks only until it expires" {
  if not live() {
    return
  }
  val w = world("app_token", true)
  leaseRow(w, "now() + interval '1 hour'")
  val blocked = renew(w, nearExpiry)
  assertEqualInt(refusedStatus(blocked), 429, "a live lease holds the renewal off after the bounded wait")
  assertEqual(refusedCode(blocked), "renewal_in_progress", "the code")
  match blocked {
    case RenewRefused(_, _, _, retryAfter) -> assertTrue(retryAfter > 0, "with a Retry-After")
    case Renewed(_, _) -> panic("served")
  }
  assertEqualInt(mintCount(), 0, "nothing minted while another renewal holds the lease")
  assertEqualInt(renewalRows(w), 0, "nothing recorded")
  match CloudAgents.PgStore.CredentialGrants.releaseRenewalLease(w.sessionId, w.sc, "crashed-holder") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  leaseRow(w, "now() - interval '1 minute'")
  assertEqual(refusedCode(renew(w, nearExpiry)), "renewed", "an expired lease is taken over")
  assertEqualInt(renewalRows(w), 1, "one renewal")
}

test "strict isolation: a renewal never tries the platform App, a non-strict tenant's does" {
  if not live() {
    return
  }
  val w = world("app_token", true)
  portLog.write("mint404", "1")
  val strictApp: Option[TenantApp] = Some(value = TenantApp(cfg = AppConfig(appId = "777", keyPem = testKey), requireTokens = false, strictIsolation = true))
  val strictRes = renewRunTokenWith(FakePort(), strictApp, app(), w.sessionId, w.sc, nearExpiry)
  assertEqual(refusedCode(strictRes), "mint_failed", "the tenant App no longer covers it")
  assertEqualInt(portLog.read("posts").length.toInt(), 1, "only the tenant App was asked")
  portLog.write("posts", "")
  val openApp: Option[TenantApp] = Some(value = TenantApp(cfg = AppConfig(appId = "777", keyPem = testKey), requireTokens = false, strictIsolation = false))
  val w2 = world("app_token", true)
  portLog.write("mint404", "1")
  portLog.write("posts", "")
  val openRes = renewRunTokenWith(FakePort(), openApp, app(), w2.sessionId, w2.sc, nearExpiry)
  assertEqual(refusedCode(openRes), "mint_failed", "the platform App no longer covers it either")
  assertEqualInt(portLog.read("posts").length.toInt(), 2, "the tenant App, then the platform App")
}

// ─── A run whose token the platform minted ───────────────────────────────────
val platformRenewalReply =
  "{\"token\":\"ghs_PLATFORM_2\",\"expiresAt\":\"2023-11-15T00:03:20Z\",\"installationId\":\"77\",\"repos\":[\"acme/web\",\"acme/lib\"]}"

record FakePlatformPort {
  status: Int
  body: String
}

impl PlatformPort for FakePlatformPort {
  func post(url: in String, key: in String, body: in String): PlatformReply {
    return PlatformReply(status = self.status, body = self.body)
  }
}

func platformAccess(status: in Int, body: in String): Option[PlatformAccess] {
  return Some(value = PlatformAccess(
    port = FakePlatformPort(status = status, body = body),
    source = PlatformSource(baseUrl = "https://platform.example", key = "tmk_x")
  ))
}

func renewPlatform(w: in World, platform: in Option[PlatformAccess]): RenewOutcome {
  return renewRunTokenFrom(FakePort(), noTenantApp(), platform, app(), w.sessionId, w.sc, nearExpiry)
}

test "a platform run renews through the platform, never through an App" {
  if not live() {
    return
  }
  val w = world("platform_token", true)
  match renewPlatform(w, platformAccess(200, platformRenewalReply)) {
    case Renewed(token, _) -> assertEqual(token, "ghs_PLATFORM_2", "the platform's token")
    case RenewRefused(status, code, message, _) -> panic("expected a renewal, got " + toString(status) + " " + code + " " + message)
  }
  assertEqualInt(mintCount(), 0, "no App was asked")
  val rows = grants(w)
  assertEqual(rows[0].repoSource, "platform_token", "the base grant")
  assertEqual(rows[1].repoSource, "app_token_renewal", "the renewal row")
  assertEqual(rows[1].installationId, "77", "the platform's installation")
}

test "a platform run that cannot reach the platform is not renewed from anywhere else" {
  if not live() {
    return
  }
  val w = world("platform_token", true)
  assertEqual(refusedCode(renewPlatform(w, platformAccess(0, ""))), "mint_failed", "unreachable")
  assertEqual(refusedCode(renewPlatform(w, platformAccess(404, "{\"error\":\"not_covered\"}"))), "mint_failed", "not covered")
  val none: Option[PlatformAccess] = None
  assertEqual(refusedCode(renewPlatform(w, none)), "app_not_configured", "key removed")
  assertEqualInt(mintCount(), 0, "no App fallback")
  assertEqualInt(grants(w).length.toInt(), 1, "nothing recorded")
}

test "an App run never renews through the platform" {
  if not live() {
    return
  }
  val w = world("app_token", true)
  match renewPlatform(w, platformAccess(200, platformRenewalReply)) {
    case Renewed(token, _) -> assertEqual(token, "ghs_RENEWED_1", "the App's token")
    case RenewRefused(_, code, _, _) -> panic("expected a renewal, got " + code)
  }
}

test "a run that fell back because the platform was down can be recorded" {
  if not live() {
    return
  }
  val w = world("vault", true)
  val base = baseGrant(w, 4, "vault", "")
  recordGrant(GrantRecord(
    sessionId = base.sessionId, runSeq = base.runSeq, tenantId = base.tenantId, userId = base.userId, harness = base.harness,
    mode = base.mode, credentialNames = base.credentialNames, repoSource = base.repoSource, appRepos = base.appRepos,
    appPermissions = "", appTokenExpiresAt = "", installationId = "", appFallback = "platform_unavailable", modelSource = ""
  ))
}

func isUnreadable(sc: in CloudAgents.Pg.TenantScope): Bool {
  return match loadPlatformAccess(sc) {
    case Ok(_) -> false
    case Err(_) -> true
  }
}

func corruptPlatformKey(owner: in String): Unit {
  val u = match CloudAgents.PgStore.open(CloudAgents.Pg.personalScope(owner)) {
    case Ok(x) -> x
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val none: slice[String] = []
  match CloudAgents.PgStore.ex(u, "UPDATE tenant_platform_mint_keys SET value_encrypted = 'not-a-ciphertext'", none) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.commit(u) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

test "an unreadable platform key does not stop the renewal answers of runs that never used the platform" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("ENCRYPTION_KEY", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")
  val w = world("vault", true)
  match CloudAgents.Repository.putTenantPlatformMintKey("tmk_test_key", w.sc) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Repository.credentialErrorMessage(e))
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_PLATFORM_URL", "https://platform.example")
  corruptPlatformKey(w.userId)
  assertTrue(isUnreadable(w.sc), "precondition: the stored key cannot be read")
  val outcome = renewRunToken(w.sessionId, w.sc)
  Env.SetEnvironmentVariable("CLOUD_AGENTS_PLATFORM_URL", "")
  assertEqual(refusedCode(outcome), "not_renewable", "a vault run is told it cannot renew, not 500")
}
