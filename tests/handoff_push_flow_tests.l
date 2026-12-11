//! The end-of-run push and draft pull request of a hand-off session
//! (docs/runner-credentials.md "Hand-off runs") over live Postgres, through a fake GitHub and a
//! fake push container: the kill switch and cancel marker refuse before and after the token exists,
//! the credential policy and the App-token-only rule refuse before anything is minted, the push
//! token is minted for the session's one repository with the push permissions, its own grant row
//! is written BEFORE it is used, the token reaches only the container and GitHub's API and is
//! revoked in every outcome, the one branch is pushed and a DRAFT pull request opened, and
//! nothing but the base grant of the run is ever read as the run's grant.
@test_module
package CloudAgents.HandoffPushFlowTests

import Std.Core
import Db as LyricDb
import Std.Environment
import Std.Testing
import Std.Uuid
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.Db
import CloudAgents.Freeze
import CloudAgents.GitHubApp
import CloudAgents.Handoff
import CloudAgents.HandoffPush
import CloudAgents.HandoffSummary
import CloudAgents.HandoffPushFlow
import CloudAgents.KeyCache
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.PgStore
import CloudAgents.PgStore.CredentialGrants
import CloudAgents.PgStore.Freezes
import CloudAgents.PgStore.HandoffPushOutcomes
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.SecurityEvents
import CloudAgents.PgStore.Tenancy
import CloudAgents.RunnerBroker
import CloudAgents.RunnerCredentials
import CloudAgents.Scope
import CloudAgents.SessionStore

val testKey: String = generateKeyPem()
val pushToken = "ghs_PUSHFLOWSECRET0123456789"
val handoffBranch = "rf/PROJ-12-add-login"
val goodSha = "0123456789abcdef0123456789abcdef01234567"
val nowSec: Long = 1700000000.toLong()
val tokenExpiry = "2023-11-14T23:13:20Z"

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
  println("SKIP: hand-off push flow tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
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

/// Like `ownerScalar`, but inside one tenant: the table owner is bound by forced
/// row security, so a query on a tenant table sees nothing without this.
func ownerScalarIn(tenant: in String, statement: in String, params: in slice[String]): String {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  match conn.query(LyricDb.sql("SELECT set_config('app.current_tenant', @p0, false) AS v"), [tenant]) {
    case Ok(_) -> ()
    case Err(e) -> panic("owner set_config failed: " + e.message)
  }
  val rows = match conn.query(LyricDb.sql(statement), params) {
    case Ok(r) -> r
    case Err(e) -> panic("owner query failed: " + e.message)
  }
  return LyricDb.dbGetString(rows[0], "v")
}

func uid(): String {
  return Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

func newUser(): String {
  val u = "t-push-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return u
}

func newOrg(): String {
  return match CloudAgents.PgStore.Orgs.createNativeOrg(newUser(), "push-" + uid().substring(0, 8)) {
    case Ok(o) -> o.id
    case Err(f) -> panic("createNativeOrg failed: " + CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
}

// ─── A fake GitHub and a fake push container that remember ───────────────────
protected type Log {
  var table: CloudAgents.KeyCache.Hashtable = CloudAgents.KeyCache.newTable()
  entry write(key: in String, value: in String): Unit {
    CloudAgents.KeyCache.putTextIn(table, key, value)
  }
  entry read(key: in String): String {
    return CloudAgents.KeyCache.textIn(table, key)
  }
  entry append(key: in String, suffix: in String): Unit {
    CloudAgents.KeyCache.putTextIn(table, key, CloudAgents.KeyCache.textIn(table, key) + suffix)
  }
}

val trace = Log()

record FakePort {
}

record FakeRunner {
}

func okRunLog(): String {
  return "CLOUD_AGENTS_PUSH_OK " + goodSha + " 2\n"
}

func resetLog(sessionId: in String, tenantId: in String): Unit {
  for k in ["calls", "mints", "mintbody", "revoked", "runs", "runargs", "runtoken", "prbody", "prposts", "failmint", "failrepo", "failpr", "existingpr", "runerr", "freezeonmint", "grantsAtFirstUse", "grantsAtRun", "mintcode"] {
    trace.write(k, "")
  }
  trace.write("sid", sessionId)
  trace.write("tenant", tenantId)
  trace.write("runlog", okRunLog())
}

func pushRowCount(): Int {
  val rows = match CloudAgents.PgStore.CredentialGrants.listForSession(trace.read("sid"), trace.read("tenant")) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  var n = 0
  for r in rows {
    if r.repoSource == "handoff_push" {
      n = n + 1
    }
  }
  return n
}

/// Note, the first time the push token is presented to anything, how many push rows exist.
func noteFirstUse(): Unit {
  if trace.read("grantsAtFirstUse").length.toInt() == 0 {
    trace.write("grantsAtFirstUse", toString(pushRowCount()))
  }
}

func freezeKey(tenantId: in String): CloudAgents.Freeze.FreezeKey {
  return match CloudAgents.Freeze.validateKey("tenant", tenantId, "") {
    case Ok(v) -> v
    case Err(e) -> panic(e)
  }
}

func freezeTenant(tenantId: in String): Unit {
  match CloudAgents.PgStore.Freezes.setFreeze(freezeKey(tenantId), "tester", "owner", "t") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func unfreezeTenant(tenantId: in String): Unit {
  match CloudAgents.PgStore.Freezes.clearFreeze(freezeKey(tenantId), "tester", "operator") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

impl GitHubPort for FakePort {
  func get(path: in String, jwt: in String): Result[String, String] {
    trace.append("calls", "GET " + path + ";")
    if path.endsWith("/installation") {
      return Ok(value = "{\"id\":4242}")
    }
    if jwt == pushToken {
      noteFirstUse()
    }
    if path == "/repos/acme/web" {
      if trace.read("failrepo").length.toInt() > 0 {
        return Err(error = "GET https://api.github.com/x failed: (500) unexpected status")
      }
      return Ok(value = "{\"id\":1,\"default_branch\":\"main\"}")
    }
    if path.startsWith("/repos/acme/web/pulls") {
      if trace.read("existingpr").length.toInt() > 0 {
        return Ok(value = trace.read("existingpr"))
      }
      return Ok(value = "[]")
    }
    return Err(error = "GET " + path + " failed: (404) unexpected status")
  }

  func post(path: in String, jwt: in String, body: in String): Result[String, String] {
    trace.append("calls", "POST " + path + ";")
    if path.contains("/access_tokens") {
      if trace.read("failmint").length.toInt() > 0 {
        return Err(error = "POST https://api.github.com/x failed: (" + trace.read("failmint") + ") unexpected status")
      }
      trace.append("mints", "x")
      trace.write("mintbody", body)
      if trace.read("freezeonmint").length.toInt() > 0 {
        freezeTenant(trace.read("tenant"))
      }
      return Ok(
        value = "{\"token\":\"" + pushToken + "\",\"expires_at\":\"" + tokenExpiry + "\",\"repository_selection\":\"selected\"}"
      )
    }
    if jwt == pushToken {
      noteFirstUse()
    }
    if path == "/repos/acme/web/pulls" {
      trace.append("prposts", "x")
      trace.write("prbody", body)
      if trace.read("failpr").length.toInt() > 0 {
        return Err(error = "POST https://api.github.com/x failed: (422) unexpected status")
      }
      return Ok(value = "{\"number\":7,\"html_url\":\"https://github.com/acme/web/pull/7\",\"draft\":true}")
    }
    return Err(error = "POST " + path + " failed: (404) unexpected status")
  }

  func delete(path: in String, bearer: in String): Result[String, String] {
    trace.append("revoked", "|" + bearer)
    return Ok(value = "")
  }
}

impl PushRunner for FakeRunner {
  func runPush(token: in String, repoRef: in String, branch: in String, base: in String): Result[String, String] {
    trace.append("runs", "x")
    trace.write("runargs", repoRef + "|" + branch + "|" + base)
    trace.write("runtoken", if token == pushToken { "ok" } else { "wrong" })
    trace.write("grantsAtRun", toString(pushRowCount()))
    if trace.read("runerr").length.toInt() > 0 {
      return Err(error = trace.read("runerr"))
    }
    return Ok(value = trace.read("runlog"))
  }
}

// ─── A running hand-off session with a base grant ────────────────────────────
record World {
  sessionId: String
  owner: String
  sc: CloudAgents.Pg.TenantScope
  branch: String
}

func setSessionColumns(sc: in CloudAgents.Pg.TenantScope, sessionId: in String, assignments: in String): Unit {
  val u = match CloudAgents.PgStore.open(sc) {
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

func baseGrant(w: in World, source: in String, mode: in String, granted: in slice[String]): CloudAgents.RunnerCredentials.GrantRecord {
  val repos: slice[String] = if source == "app_token" { ["acme/web"] } else { [] }
  return CloudAgents.RunnerCredentials.GrantRecord(
    sessionId = w.sessionId, runSeq = 3, tenantId = w.sc.tenantId, userId = w.owner, harness = "claude", mode = mode,
    credentialNames = granted, repoSource = source, appRepos = repos,
    appPermissions = if source == "app_token" { readOnlyPermissionsJson() } else { "" },
    appTokenExpiresAt = "2023-11-14T22:13:20Z", installationId = if source == "app_token" { "4242" } else { "" }, appFallback = ""
  )
}

func recordGrant(g: in CloudAgents.RunnerCredentials.GrantRecord): Unit {
  match CloudAgents.PgStore.CredentialGrants.record(g) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func fullGrant(): slice[String] {
  return ["ANTHROPIC_API_KEY", "GITHUB_TOKEN"]
}

/// A session owned by `owner` in `tenantId`, RUNNING as run 3, on `branchName`, with a base grant of `source`.
func worldFor(owner: in String, tenantId: in String, branchName: in String, source: in String, mode: in String, granted: in slice[String]): World {
  val sid = "push-" + uid()
  val s = makeAgentSession(
    sessionId = sid, repoUrl = "https://github.com/acme/web", branch = branchName, containerId = "", harness = "claude",
    model = "claude-opus-4-8", nativeSessionId = sid
  )
  val sc = CloudAgents.Scope.TenantScope(tenantId = tenantId, userId = owner)
  match CloudAgents.SessionStore.addSession(s, sc) {
    case Ok(_) -> ()
    case Err(e) -> panic("addSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  setSessionColumns(sc, sid, "status = 'RUNNING', run_seq = 3")
  val w = World(sessionId = sid, owner = owner, sc = sc, branch = branchName)
  recordGrant(baseGrant(w, source, mode, granted))
  resetLog(sid, tenantId)
  return w
}

func handoffWorld(source: in String, mode: in String, granted: in slice[String]): World {
  return worldFor("handoff:" + uid(), newOrg(), handoffBranch, source, mode, granted)
}

func tenantApp(): Option[TenantApp] {
  return None
}

func platformApp(): Option[AppConfig] {
  return Some(value = AppConfig(appId = "123456", keyPem = testKey))
}

func push(w: in World): PushOutcome {
  return pushAndOpenDraftPr(FakePort(), FakeRunner(), tenantApp(), platformApp(), w.sc, w.sessionId, "https://github.com/acme/web", w.branch, nowSec)
}

func pushNoApp(w: in World): PushOutcome {
  val none: Option[AppConfig] = None
  return pushAndOpenDraftPr(FakePort(), FakeRunner(), tenantApp(), none, w.sc, w.sessionId, "https://github.com/acme/web", w.branch, nowSec)
}

func grants(w: in World): slice[CloudAgents.PgStore.CredentialGrants.StoredGrant] {
  return match CloudAgents.PgStore.CredentialGrants.listForSession(w.sessionId, w.sc.tenantId) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func mentioning(needle: in String): Int {
  val a = ownerScalar("SELECT count(*)::text AS v FROM security_events WHERE security_events::text LIKE '%' || @p0 || '%'", [needle])
  val b = ownerScalar("SELECT count(*)::text AS v FROM run_credential_grants WHERE run_credential_grants::text LIKE '%' || @p0 || '%'", [needle])
  return if a == "0" and b == "0" { 0 } else { 1 }
}

func eventTargets(w: in World): String {
  val rows = match CloudAgents.PgStore.SecurityEvents.listEvents(
    CloudAgents.Audit.VisOperator(tenantFilter = ""),
    CloudAgents.PgStore.SecurityEvents.EventFilter(action = "runner_credentials", outcome = "", actor = w.owner, before = "", limit = 200)
  ) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  var acc = ""
  for r in rows {
    acc = acc + r.outcome + "|" + r.target + ";"
  }
  return acc
}

func mints(): Int {
  return trace.read("mints").length.toInt()
}

func revokedOnce(): Bool {
  return trace.read("revoked") == "|" + pushToken
}

// ─── The happy path ──────────────────────────────────────────────────────────
test "a successful hand-off run is pushed on a push token minted for its one repository, recorded first, and a draft pull request is opened" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  val r = push(w)
  assertEqual(r.status, "draft_opened", "status: " + r.code + " " + r.message)
  assertEqual(r.prNumber, "7", "the pull request number")
  assertEqual(r.prUrl, "https://github.com/acme/web/pull/7", "its address")
  assertEqual(r.sha, goodSha, "the pushed commit")
  assertEqualInt(r.commits, 2, "commits ahead")
  // The token: one mint, for the one repository, with the push permissions and nothing else.
  assertEqualInt(mints(), 1, "one token minted")
  assertEqual(
    trace.read("mintbody"), "{\"repositories\":[\"web\"],\"permissions\":{\"contents\":\"write\",\"metadata\":\"read\",\"pull_requests\":\"write\"}}",
    "restricted to the session's repository, contents and pull requests write"
  )
  // Its own grant row, written BEFORE the token was used by anything.
  assertEqual(trace.read("grantsAtFirstUse"), "1", "the push grant row existed when the token was first used")
  assertEqual(trace.read("grantsAtRun"), "1", "and when the push container ran")
  val rows = grants(w)
  assertEqualInt(rows.length.toInt(), 2, "the run's base grant and one push row")
  assertEqual(rows[1].repoSource, "handoff_push", "its own source")
  assertEqualInt(rows[1].runSeq, 3, "against the run")
  assertEqual(rows[1].credentialNames, "[\"GITHUB_TOKEN\"]", "names only")
  assertEqual(rows[1].appRepos, "[\"acme/web\"]", "one repository")
  assertEqual(rows[1].appPermissions, pushPermissionsJson(), "the push permissions")
  assertEqual(rows[1].appTokenExpiresAt, tokenExpiry, "its expiry")
  assertEqual(rows[1].userId, w.owner, "the session's owner")
  // The container got the token, the repository, the one branch and the default branch to count against.
  assertEqualInt(trace.read("runs").length.toInt(), 1, "the container ran once")
  assertEqual(trace.read("runtoken"), "ok", "with the push token")
  assertEqual(trace.read("runargs"), "acme/web|" + handoffBranch + "|main", "for the one branch")
  // The pull request is a draft from that branch to the default branch.
  assertEqualInt(trace.read("prposts").length.toInt(), 1, "one pull request")
  val pr = trace.read("prbody")
  assertTrue(pr.contains("\"draft\":true"), "a draft: " + pr)
  assertTrue(pr.contains("\"head\":\"acme:" + handoffBranch + "\""), "from the hand-off branch: " + pr)
  assertTrue(pr.contains("\"base\":\"main\""), "to the default branch")
  assertTrue(pr.contains("\"title\":\"PROJ-12: add login\""), "titled from the branch")
  // The token ends with the step, and is in no row.
  assertTrue(revokedOnce(), "the push token was revoked exactly once: " + trace.read("revoked"))
  assertEqualInt(mentioning(pushToken), 0, "the token is in no grant row and no security event")
  val events = eventTargets(w)
  assertTrue(events.contains("source:handoff_push"), "the trail names the source: " + events)
  assertTrue(events.contains("result:draft_opened:ok;pr:7"), "and the result: " + events)
}

test "a second push in the same run is refused: one push token per run" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  assertEqual(push(w).status, "draft_opened", "the first push")
  val again = push(w)
  assertEqual(again.status, "refused", "the second is refused")
  assertEqual(again.code, "already_pushed", "code")
  assertEqualInt(mints(), 1, "no second token")
  assertEqualInt(grants(w).length.toInt(), 2, "no second row")
}

test "a push row never becomes the run's base grant: the run can still renew, and its renewal stays read-only" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  assertEqual(push(w).status, "draft_opened", "pushed")
  // The renewal reads the run's base grant (the read-only App token), not the later push row.
  match renewRunTokenWith(FakePort(), tenantApp(), platformApp(), w.sessionId, w.sc, 1700003000.toLong()) {
    case Renewed(_, _) -> ()
    case RenewRefused(status, code, message, _) -> panic("expected a renewal, got " + toString(status) + " " + code + " " + message)
  }
  assertTrue(trace.read("mintbody").contains("\"contents\":\"read\""), "the renewed token is read-only: " + trace.read("mintbody"))
  assertFalse(trace.read("mintbody").contains("\"contents\":\"write\""), "never write")
  val rows = grants(w)
  assertEqual(rows[rows.length.toInt() - 1].repoSource, "app_token_renewal", "the renewal row")
  assertEqual(rows[rows.length.toInt() - 1].appPermissions, readOnlyPermissionsJson(), "recorded read-only")
}

// ─── Refusals before any token exists ────────────────────────────────────────
test "a frozen tenant is not pushed for: no token is minted, no container runs, no row is written" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  freezeTenant(w.sc.tenantId)
  val r = push(w)
  unfreezeTenant(w.sc.tenantId)
  assertEqual(r.status, "refused", "refused")
  assertEqual(r.code, "frozen", "frozen")
  assertEqualInt(mints(), 0, "nothing minted")
  assertEqualInt(trace.read("runs").length.toInt(), 0, "no container")
  assertEqualInt(grants(w).length.toInt(), 1, "only the base grant")
  assertEqual(trace.read("calls"), "", "GitHub was not called at all")
}

test "a cancelled run is not pushed" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  setSessionColumns(w.sc, w.sessionId, "cancel_requested = true")
  val r = push(w)
  assertEqual(r.status, "refused", "refused")
  assertEqualInt(mints(), 0, "nothing minted")
}

test "no App token, no push: with no App configured nothing is minted and the vault token is never used" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  val r = pushNoApp(w)
  assertEqual(r.status, "refused", "refused")
  assertEqual(r.code, "no_app_token", "code")
  assertTrue(r.message.contains("CLOUD_AGENTS_REQUIRE_APP_TOKENS") or r.message.contains("GitHub App"), "says why: " + r.message)
  assertEqualInt(trace.read("runs").length.toInt(), 0, "no container")
  assertEqualInt(grants(w).length.toInt(), 1, "no row")
}

test "a run that used the vault token or none is not pushed for" {
  if not live() {
    return
  }
  for source in ["vault", "none"] {
    val w = handoffWorld(source, "default", ["ANTHROPIC_API_KEY"])
    val r = push(w)
    assertEqual(r.status, "refused", source + " refused")
    assertEqual(r.code, "no_app_token", source + " code")
    assertEqualInt(mints(), 0, source + ": nothing minted")
  }
}

test "the credential policy applies: a selected profile that does not grant GITHUB_TOKEN is not pushed for" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "profile", ["ANTHROPIC_API_KEY"])
  val r = push(w)
  assertEqual(r.status, "refused", "refused")
  assertEqual(r.code, "not_permitted", "code")
  assertEqualInt(mints(), 0, "nothing minted")
}

test "a session that is not a hand-off session is skipped untouched" {
  if not live() {
    return
  }
  val u = newUser()
  val personal = CloudAgents.Pg.personalScope(u)
  val w = worldFor(u, personal.tenantId, "claude/some-work", "app_token", "default", fullGrant())
  val r = push(w)
  assertEqual(r.status, "skipped", "skipped")
  assertEqualInt(mints(), 0, "nothing minted")
  assertEqual(trace.read("calls"), "", "no GitHub call")
}

test "a session whose branch is not a hand-off branch is never pushed, whatever its owner" {
  if not live() {
    return
  }
  for b in ["main", "master", "rf/x", "claude/work"] {
    val w = worldFor("handoff:" + uid(), newOrg(), b, "app_token", "default", fullGrant())
    val r = push(w)
    assertEqual(r.status, "refused", b + " refused")
    assertEqual(r.code, "bad_branch", b + " code")
    assertEqualInt(mints(), 0, b + ": nothing minted")
  }
}

test "a GitHub error minting the push token refuses the push and falls back to nothing" {
  if not live() {
    return
  }
  for status in ["403", "422", "500"] {
    val w = handoffWorld("app_token", "default", fullGrant())
    trace.write("failmint", status)
    val r = push(w)
    assertEqual(r.status, "refused", status + " refused")
    assertEqualInt(trace.read("runs").length.toInt(), 0, status + ": no container")
    assertEqualInt(grants(w).length.toInt(), 1, status + ": no row")
    assertFalse(r.message.contains(pushToken), "no token in the message")
  }
}

// ─── Failures after the token exists ─────────────────────────────────────────
test "a freeze that lands while the token is being minted stops the push, and the token is revoked" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  trace.write("freezeonmint", "1")
  val r = push(w)
  unfreezeTenant(w.sc.tenantId)
  assertEqual(r.status, "failed", "failed")
  assertEqual(r.code, "frozen", "frozen")
  assertEqualInt(trace.read("runs").length.toInt(), 0, "the container never ran")
  assertEqualInt(trace.read("prposts").length.toInt(), 0, "no pull request")
  assertTrue(revokedOnce(), "the token was revoked: " + trace.read("revoked"))
  assertEqualInt(grants(w).length.toInt(), 2, "the row was written before the late check")
}

test "if the grant row cannot be written the token is not used and is revoked" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  ownerSql("REVOKE INSERT ON public.run_credential_grants FROM cloudagents_app")
  val r = push(w)
  ownerSql("GRANT INSERT ON public.run_credential_grants TO cloudagents_app")
  assertEqual(r.status, "failed", "failed")
  assertEqual(r.code, "grant_not_recorded", "code")
  assertEqualInt(trace.read("runs").length.toInt(), 0, "the container never ran")
  assertEqual(trace.read("grantsAtFirstUse"), "", "the token was never presented to GitHub or the container")
  assertFalse(trace.read("calls").contains("/pulls"), "no pull request call")
  assertTrue(revokedOnce(), "the token was revoked: " + trace.read("revoked"))
}

test "a rejected push opens no pull request, and the token is revoked" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  trace.write("runlog", "CLOUD_AGENTS_PUSH_ERR push_rejected\nCLOUD_AGENTS_PUSH_DETAIL ! [rejected] (non-fast-forward) " + pushToken + "\n")
  val r = push(w)
  assertEqual(r.status, "failed", "failed")
  assertEqual(r.code, "push_rejected", "code")
  assertEqualInt(trace.read("prposts").length.toInt(), 0, "no pull request")
  assertTrue(revokedOnce(), "revoked")
  assertFalse(r.message.contains(pushToken), "an echoed token is removed from the outcome: " + r.message)
  assertEqualInt(mentioning(pushToken), 0, "and from every row")
}

test "a branch with no commits ahead is not pushed and no pull request is opened" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  trace.write("runlog", "CLOUD_AGENTS_PUSH_ERR no_commits\n")
  val r = push(w)
  assertEqual(r.status, "nothing_to_push", "nothing to push")
  assertEqualInt(trace.read("prposts").length.toInt(), 0, "no pull request")
  assertTrue(revokedOnce(), "revoked")
}

test "a container that cannot run is a failure, with the token revoked and no pull request" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  trace.write("runerr", "Docker API error creating push container")
  val r = push(w)
  assertEqual(r.status, "failed", "failed")
  assertEqual(r.code, "push_container", "code")
  assertEqualInt(trace.read("prposts").length.toInt(), 0, "no pull request")
  assertTrue(revokedOnce(), "revoked")
}

test "an unusable success line is not a success" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  trace.write("runlog", "all done, honest\n")
  val r = push(w)
  assertEqual(r.status, "failed", "failed")
  assertEqual(r.code, "unknown", "code")
  assertEqualInt(trace.read("prposts").length.toInt(), 0, "no pull request")
}

test "an unreadable repository after the token exists fails the push with the token revoked" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  trace.write("failrepo", "1")
  val r = push(w)
  assertEqual(r.status, "failed", "failed")
  assertEqual(r.code, "repo_unreadable", "code")
  assertEqualInt(trace.read("runs").length.toInt(), 0, "no container")
  assertTrue(revokedOnce(), "revoked")
}

// ─── The pull request ────────────────────────────────────────────────────────
test "a branch that already has an open pull request keeps it: none is opened" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  trace.write("existingpr", "[{\"number\":41,\"html_url\":\"https://github.com/acme/web/pull/41\",\"draft\":true}]")
  val r = push(w)
  assertEqual(r.status, "draft_exists", "left as it is")
  assertEqual(r.prNumber, "41", "its number")
  assertEqualInt(trace.read("prposts").length.toInt(), 0, "no second pull request")
  assertTrue(revokedOnce(), "revoked")
}

test "if the draft pull request cannot be opened the branch stays pushed, nothing falls back to a ready one" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  trace.write("failpr", "1")
  val r = push(w)
  assertEqual(r.status, "pushed_no_pr", "pushed, no pull request")
  assertEqual(r.code, "pr_failed", "code")
  assertEqual(r.sha, goodSha, "the pushed commit is still reported")
  assertEqualInt(trace.read("prposts").length.toInt(), 1, "one attempt, a draft")
  assertTrue(trace.read("prbody").contains("\"draft\":true"), "it was a draft")
  assertTrue(revokedOnce(), "revoked")
}

// ─── The kept outcome (docs/handoff-token.md "The hand-off summary") ──────────
func keptOutcome(w: in World): CloudAgents.HandoffSummary.PushView {
  return match CloudAgents.PgStore.HandoffPushOutcomes.latestOutcome(w.sessionId, w.sc) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

test "the outcome of the push is kept: the draft pull request, its number and address, the commits and the run" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  assertFalse(keptOutcome(w).recorded, "nothing before the step")
  assertEqual(push(w).status, "draft_opened", "the push")
  val k = keptOutcome(w)
  assertTrue(k.recorded, "kept")
  assertEqual(k.status, "draft_opened", "status")
  assertEqual(k.prNumber, "7", "the pull request number")
  assertEqual(k.prUrl, "https://github.com/acme/web/pull/7", "its address")
  assertEqual(k.sha, goodSha, "the pushed commit")
  assertEqualInt(k.commits, 2, "commits ahead")
  assertEqualInt(k.runSeq, 3, "the run")
  assertEqual(k.branch, handoffBranch, "the branch")
  assertTrue(CloudAgents.HandoffSummary.branchPushed(k), "pushed")
  assertEqualInt(mentioning(pushToken), 0, "no token in a grant row or event")
  assertEqual(
    ownerScalarIn(w.sc.tenantId, "SELECT count(*)::text AS v FROM handoff_push_outcomes WHERE handoff_push_outcomes::text LIKE '%' || @p0 || '%'", [pushToken]),
    "0", "nor in the outcome table"
  )
}

test "a second push in the same run does not replace the kept outcome of the first" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  assertEqual(push(w).status, "draft_opened", "the first push")
  assertEqual(push(w).code, "already_pushed", "the second is refused")
  val k = keptOutcome(w)
  assertEqual(k.status, "draft_opened", "the first outcome still stands")
  assertEqual(ownerScalarIn(w.sc.tenantId, "SELECT count(*)::text AS v FROM handoff_push_outcomes WHERE session_id = @p0", [w.sessionId]), "1", "one row")
}

test "a refusal is kept, with its reason and nothing pushed" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  freezeTenant(w.sc.tenantId)
  val r = push(w)
  unfreezeTenant(w.sc.tenantId)
  assertEqual(r.code, "frozen", "refused for the freeze")
  val k = keptOutcome(w)
  assertEqual(k.status, "refused", "kept as refused")
  assertEqual(k.code, "frozen", "with the reason")
  assertEqualInt(k.runSeq, 3, "against the run it belongs to, so the summary of that run shows it")
  assertFalse(CloudAgents.HandoffSummary.branchPushed(k), "not pushed")
  assertFalse(CloudAgents.HandoffSummary.hasPullRequest(k), "no pull request")
}

test "a refusal because no run is in progress is kept against the session's last run, and a bad branch against the current run" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  setSessionColumns(w.sc, w.sessionId, "status = 'IDLE'")
  val r = push(w)
  assertEqual(r.code, "no_run", "no run in progress")
  val k = keptOutcome(w)
  assertEqual(k.code, "no_run", "kept")
  assertEqualInt(k.runSeq, 3, "against the session's last run, not -1")
  val bad = worldFor("handoff:" + uid(), newOrg(), "claude/not-a-handoff-branch", "app_token", "default", fullGrant())
  assertEqual(push(bad).code, "bad_branch", "refused")
  assertEqualInt(keptOutcome(bad).runSeq, 3, "recorded against the current run")
}

test "a session that is not a hand-off session keeps no outcome" {
  if not live() {
    return
  }
  val u = newUser()
  val personal = CloudAgents.Pg.personalScope(u)
  val w = worldFor(u, personal.tenantId, "claude/some-work", "app_token", "default", fullGrant())
  assertEqual(push(w).status, "skipped", "skipped")
  assertFalse(keptOutcome(w).recorded, "nothing kept")
}

test "a branch whose commits ahead cannot be counted is pushed but no pull request is opened blindly" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  trace.write("runlog", "CLOUD_AGENTS_PUSH_OK " + goodSha + " unknown\n")
  val r = push(w)
  assertEqual(r.status, "pushed_no_pr", "pushed, no pull request")
  assertEqual(r.code, "ahead_unknown", "for the uncounted branch")
  assertEqualInt(trace.read("prposts").length.toInt(), 0, "no pull request was posted")
  assertTrue(revokedOnce(), "the token is revoked")
  val k = keptOutcome(w)
  assertTrue(CloudAgents.HandoffSummary.branchPushed(k), "the branch counts as pushed")
  assertFalse(CloudAgents.HandoffSummary.hasPullRequest(k), "with no pull request")
  assertEqualInt(k.commits, -1, "and an unknown count")
}

test "the outcome table is append-only for the service role: an update is refused by privilege" {
  if not live() {
    return
  }
  val w = handoffWorld("app_token", "default", fullGrant())
  assertEqual(push(w).status, "draft_opened", "a row exists")
  val u = match CloudAgents.PgStore.open(w.sc) {
    case Ok(x) -> x
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val upd = CloudAgents.PgStore.ex(u, "UPDATE handoff_push_outcomes SET status = 'failed' WHERE session_id = @p0", [w.sessionId])
  assertTrue(isErr(upd), "an update is refused")
}
