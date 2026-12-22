//! Live-Postgres tests for PR 6 of the org model credentials plan (docs/org-model-credentials.md section 2.10,
//! migration 0029): the immutable `use_org_model_credentials` flag (trigger and column grants), minting with and without
//! it, the start plan (`OrgProxyStart.planWith`: opt-in, stored key names, harness and Antigravity gates, run caps), the
//! mint-then-record order of a start (`mintAndRecord`: a token bound to its session and run, a grant row with
//! `model_source = org_proxy`, a failing grant revokes the token), the early 409 and 429 at send time through the real
//! `CloudAgents.admitRequest`, the freeze refusal coming first, and a token WITHOUT the flag behaving exactly as before.
//! The docker_manager glue itself needs a Docker host (`@test_module` cannot reach `CloudAgents.Docker`); its pieces are
//! tested here. Runs iff the Postgres DSNs are set; every test makes its own organisation, so it is re-runnable.
@test_module
package CloudAgents.OrgProxyStartTests

import Std.Core
import Std.Environment
import Std.Testing
import Std.Uuid
import Web
import Db as LyricDb
import CloudAgents
import CloudAgents.Auth
import CloudAgents.Db
import CloudAgents.Freeze
import CloudAgents.Handoff
import CloudAgents.OrgModelSelection
import CloudAgents.OrgProxyStart
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.Pg.Schema
import CloudAgents.Pg.SelfCheck
import CloudAgents.RunModelTokens
import CloudAgents.RunnerBroker
import CloudAgents.PgStore.CredentialGrants
import CloudAgents.PgStore.Freezes
import CloudAgents.PgStore.HandoffTokens
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.RunModelTokens as Tokens
import CloudAgents.PgStore.Sessions
import CloudAgents.PgStore.Tenancy
import CloudAgents.PgStore.TenantModelCredentials as Creds
import CloudAgents.RunnerBroker
import CloudAgents.Scope
import CloudAgents.SessionStore
import extern System.Environment as Env

val testKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
val canary = "sk-ant-LIVE-CANARY-0123456789abcdef"
val anthropicBase = "http://model-proxy:8081"
val googleBase = "http://model-proxy:8082"

func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    Env.SetEnvironmentVariable("ENCRYPTION_KEY", testKey)
    Env.SetEnvironmentVariable("ENCRYPTION_KEY_PREVIOUS", "")
    clearEnv()
    migrate()
    return true
  }
  assertTrue(
    Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1",
    "CLOUD_AGENTS_REQUIRE_LIVE_PG=1 but LYRIC_CONFIG_DB_CONNECTION_URL or CLOUD_AGENTS_MIGRATE_DATABASE_URL is not set"
  )
  println("SKIP: org proxy start tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
  return false
}

func clearEnv(): Unit {
  for v in [
    "CLOUD_AGENTS_API_TOKEN", "CLOUD_AGENTS_MAINTENANCE_TOKEN", "CLOUD_AGENTS_MAINTENANCE_ALLOW_OPERATOR_TOKEN",
    "CLOUD_AGENTS_GITHUB_CLIENT_ID", "CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "CLOUD_AGENTS_WHITELIST", "CLOUD_AGENTS_OPEN_SIGNUP",
    "CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE", "CLOUD_AGENTS_TRUSTED_PROXY_HOPS", "CLOUD_AGENTS_ALLOW_UNAUTHENTICATED",
    "CLOUDAGENTS_HANDOFF_MAX_TOKENS_PER_ORG", "CLOUDAGENTS_HANDOFF_MAX_SESSIONS_PER_TOKEN_PER_DAY",
    "CLOUDAGENTS_HANDOFF_MAX_RUNS_PER_TOKEN_PER_DAY", "CLOUDAGENTS_ORG_MODEL_MAX_RUNS_PER_ORG_PER_DAY",
    "CLOUD_AGENTS_MODEL_PROXY_ANTHROPIC_URL", "CLOUD_AGENTS_MODEL_PROXY_GOOGLE_URL", "CLOUD_AGENTS_ORG_PROXY_ANTIGRAVITY"
  ] {
    Env.SetEnvironmentVariable(v, "")
  }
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

/// One statement as the OWNER; "" on success, the database's message on failure.
func ownerTry(statement: in String): String {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val none: slice[String] = []
  return match conn.execute(LyricDb.sql(statement), none) {
    case Ok(_) -> ""
    case Err(e) -> e.message
  }
}

/// One statement as the SERVICE role (the API's own role); "" on success, the database's message on failure.
func serviceTry(statement: in String): String {
  val conn = match CloudAgents.Pg.connectService() {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  defer {
    conn.close()
  }
  val none: slice[String] = []
  return match conn.execute(LyricDb.sql(statement), none) {
    case Ok(_) -> ""
    case Err(e) -> e.message
  }
}

func ownerScalar(statement: in String): String {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val none: slice[String] = []
  val rows = match conn.query(LyricDb.sql(statement), none) {
    case Ok(r) -> r
    case Err(e) -> panic("owner query failed: " + e.message)
  }
  return LyricDb.dbGetString(rows[0], "v")
}

func uid(): String {
  return Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

func source(): String {
  return "203.0.113.88-" + uid().substring(0, 8)
}

func newUser(tag: in String): String {
  val u = "t-op-" + tag + "-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return u
}

func newOrg(): String {
  return match CloudAgents.PgStore.Orgs.createNativeOrg(newUser("own"), "op-" + uid().substring(0, 8)) {
    case Ok(o) -> o.id
    case Err(f) -> panic("createNativeOrg failed: " + CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
}

func mintToken(orgId: in String, flag: in Bool): CreatedHandoffToken {
  return match createHandoffTokenWith(orgId, CloudAgents.Handoff.operatorMinter, "opt-in", 30, 50, flag) {
    case Ok(HandoffCreated(c)) -> c
    case Ok(HandoffCapReached(n)) -> panic("cap reached at " + toString(n))
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func storeKey(tenantId: in String, name: in String, value: in String): Unit {
  val owner = CloudAgents.Scope.TenantScope(tenantId = tenantId, userId = "gh-owner-" + uid())
  match Creds.putModelCredential(owner, name, value) {
    case Ok(o) -> assertTrue(o.stored, "the key is stored: " + o.refusal)
    case Err(_) -> panic("storing the key failed")
  }
}

record Run {
  tenantId: String
  userId: String
  tokenId: String
  rawToken: String
  sessionId: String
  runSeq: Int
}

/// An organisation, a hand-off token (with or without the flag), and a RUNNING session of `harness` owned by it.
func run(harness: in String, flag: in Bool, keyName: in String): Run {
  val orgId = newOrg()
  val c = mintToken(orgId, flag)
  val userId = CloudAgents.Handoff.userIdFor(c.info.id)
  val sc = CloudAgents.Scope.TenantScope(tenantId = orgId, userId = userId)
  if keyName.length > 0 {
    storeKey(orgId, keyName, canary)
  }
  val sessionId = "s-op-" + uid()
  val s = CloudAgents.SessionStore.makeAgentSession(
    sessionId = sessionId, repoUrl = "https://github.com/acme/" + sessionId, branch = "main", containerId = "",
    harness = harness, model = "m1", nativeSessionId = sessionId
  )
  match CloudAgents.PgStore.Sessions.addSession(s, sc) {
    case Ok(_) -> ()
    case Err(e) -> panic("addSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.Sessions.tryBeginRun(sessionId, sc) {
    case Ok(true) -> ()
    case _ -> panic("the run could not begin")
  }
  val seq = match CloudAgents.PgStore.Sessions.currentRunSeq(sessionId, sc) {
    case Ok(Some(n)) -> n
    case _ -> panic("the run is not running")
  }
  return Run(tenantId = orgId, userId = userId, tokenId = c.info.id, rawToken = c.token, sessionId = sessionId, runSeq = seq)
}

func planOf(r: in Run, harness: in String, antigravity: in Bool): Plan {
  return match planWith(r.tenantId, r.userId, harness, anthropicBase, googleBase, antigravity, 1000, 1000) {
    case Ok(p) -> p
    case Err(e) -> panic("planWith failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func grantsOf(r: in Run): slice[CloudAgents.PgStore.CredentialGrants.StoredGrant] {
  return match CloudAgents.PgStore.CredentialGrants.listForSession(r.sessionId, r.tenantId) {
    case Ok(g) -> g
    case Err(e) -> panic("listForSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

// ─── The flag: mint, list, immutability ──────────────────────────────────────
test "migration 0030 is the latest" {
  if not live() {
    return
  }
  assertEqual(CloudAgents.Pg.Schema.latestVersion(), "0031_tenant_platform_mint_keys", "latest")
}

test "a token is minted without the flag by default and with it when asked, and both show in the list" {
  if not live() {
    return
  }
  val org = newOrg()
  val plain = mintToken(org, false)
  val flagged = mintToken(org, true)
  assertFalse(plain.info.useOrgModelCredentials, "the default is off")
  assertTrue(flagged.info.useOrgModelCredentials, "on when asked")
  val viaOldApi = match createHandoffToken(org, CloudAgents.Handoff.operatorMinter, "old", 30, 50) {
    case Ok(HandoffCreated(c)) -> c
    case _ -> panic("old mint failed")
  }
  assertFalse(viaOldApi.info.useOrgModelCredentials, "the old entry point mints without the flag")
  val listed = match listHandoffTokens(org) {
    case Ok(l) -> l
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  var seenPlain = false
  var seenFlagged = false
  for t in listed {
    if t.id == plain.info.id {
      seenPlain = not t.useOrgModelCredentials
    }
    if t.id == flagged.info.id {
      seenFlagged = t.useOrgModelCredentials
    }
  }
  assertTrue(seenPlain, "the plain token lists as off")
  assertTrue(seenFlagged, "the flagged token lists as on")
}

test "the flag is immutable: the owner's UPDATE is refused by the trigger, the service role's by its privileges" {
  if not live() {
    return
  }
  val org = newOrg()
  val t = mintToken(org, true)
  val u = mintToken(org, false)
  val flip = ownerTry("UPDATE public.handoff_tokens SET use_org_model_credentials = false WHERE id = '" + t.info.id + "'")
  assertTrue(flip.length > 0, "the owner cannot clear the flag")
  assertTrue(flip.contains("use_org_model_credentials"), "the trigger names the column: " + flip)
  val raise = ownerTry("UPDATE public.handoff_tokens SET use_org_model_credentials = true WHERE id = '" + u.info.id + "'")
  assertTrue(raise.length > 0, "the owner cannot raise it either")
  assertEqual(
    ownerScalar("SELECT use_org_model_credentials::text AS v FROM public.handoff_tokens WHERE id = '" + t.info.id + "'"), "true", "still on"
  )
  assertEqual(
    ownerScalar("SELECT use_org_model_credentials::text AS v FROM public.handoff_tokens WHERE id = '" + u.info.id + "'"), "false", "still off"
  )
  // A same-value update is not a change (the trigger guards the value, not the statement).
  assertEqual(ownerTry("UPDATE public.handoff_tokens SET label = label WHERE id = '" + t.info.id + "'"), "", "other columns are not blocked for the owner")
  val svc = serviceTry("UPDATE public.handoff_tokens SET use_org_model_credentials = true WHERE id = '" + u.info.id + "'")
  assertTrue(svc.contains("permission denied"), "the service role has no UPDATE on the column: " + svc)
  assertTrue(serviceTry("UPDATE public.handoff_tokens SET expires_at = now() + interval '900 days' WHERE id = '" + u.info.id + "'").contains("permission denied"), "nor on the expiry")
  assertTrue(serviceTry("UPDATE public.handoff_tokens SET created_by = 'x' WHERE id = '" + u.info.id + "'").contains("permission denied"), "nor on created_by")
}

test "the service role can still do its two updates: revoke a token and stamp its use" {
  if not live() {
    return
  }
  val org = newOrg()
  val t = mintToken(org, true)
  match revokeHandoffToken(org, t.info.id) {
    case Ok(b) -> assertTrue(b, "revoked")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(
    ownerScalar("SELECT (revoked_at IS NOT NULL)::text AS v FROM public.handoff_tokens WHERE id = '" + t.info.id + "'") == "true", "revoked_at is set"
  )
  assertEqual(
    ownerScalar("SELECT use_org_model_credentials::text AS v FROM public.handoff_tokens WHERE id = '" + t.info.id + "'"), "true", "the flag is as it was"
  )
}

test "the startup self-check passes on the migrated database" {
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
    case Ok(_) -> ()
    case Err(m) -> panic("self check failed: " + m)
  }
}

test "the startup self-check FAILS if the service role is given table UPDATE on hand-off tokens again" {
  if not live() {
    return
  }
  ownerTry("GRANT UPDATE ON public.handoff_tokens TO cloudagents_app")
  val conn = match CloudAgents.Pg.connectService() {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  defer {
    conn.close()
  }
  var failed = false
  var message = ""
  match CloudAgents.Pg.SelfCheck.check(conn) {
    case Ok(_) -> {
      failed = false
    }
    case Err(m) -> {
      failed = true
      message = m
    }
  }
  // Put the narrowed privileges back before asserting, so a failure here cannot leave the database widened.
  ownerTry("REVOKE UPDATE ON public.handoff_tokens FROM cloudagents_app")
  ownerTry("GRANT UPDATE (last_used_at, revoked_at) ON public.handoff_tokens TO cloudagents_app")
  assertTrue(failed, "the self-check refuses a widened privilege")
  assertTrue(message.contains("handoff_tokens"), "and names the table: " + message)
}

// ─── The plan ────────────────────────────────────────────────────────────────
test "a token WITHOUT the flag is not an org-proxy run, whatever the organisation has stored" {
  if not live() {
    return
  }
  val r = run("claude", false, "ANTHROPIC_API_KEY")
  val p = planOf(r, "claude", true)
  assertFalse(p.applies, "not applicable: the vault path")
  assertEqual(p.code, "", "no refusal")
  assertEqualInt(p.keyScope.length.toInt(), 0, "no scope")
}

test "an ordinary user's run is never an org-proxy run" {
  if not live() {
    return
  }
  val user = newUser("plain")
  val p = match planWith(user, "gh-" + uid(), "claude", anthropicBase, googleBase, true, 1000, 1000) {
    case Ok(x) -> x
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertFalse(p.applies, "not applicable")
}

test "a flagged token with a stored key for its harness gets a plan with the proxy URL and the key's name as its scope" {
  if not live() {
    return
  }
  val r = run("claude", true, "ANTHROPIC_API_KEY")
  val p = planOf(r, "claude", false)
  assertTrue(p.applies, "applies")
  assertEqual(p.code, "", "no refusal")
  assertEqual(p.provider, "anthropic", "provider")
  assertEqual(p.baseUrl, anthropicBase, "base URL")
  assertEqual(p.keyScope[0], "ANTHROPIC_API_KEY", "scope")
  assertFalse(p.message.contains(canary), "no key in the plan")
}

test "the selection matrix: harness x stored key x gate" {
  if not live() {
    return
  }
  val anth = run("claude", true, "ANTHROPIC_API_KEY")
  val gem = run("gemini", true, "GEMINI_API_KEY")
  val ag = run("antigravity", true, "GEMINI_API_KEY")
  val bare = run("claude", true, "")
  assertEqual(planOf(anth, "claude", false).code, "", "claude with its key")
  assertEqual(planOf(anth, "gemini", false).code, "no_model_credential", "gemini with only an Anthropic key")
  assertEqual(planOf(gem, "gemini", false).code, "", "gemini with its key")
  assertEqual(planOf(gem, "claude", false).code, "no_model_credential", "claude with only a Gemini key")
  assertEqual(planOf(bare, "claude", false).code, "no_model_credential", "no key at all")
  assertEqualInt(planOf(bare, "claude", false).status, 409, "409")
  assertEqual(planOf(ag, "antigravity", false).code, "model_harness_gated", "antigravity, switch off")
  assertEqual(planOf(ag, "antigravity", true).code, "", "antigravity, switch on")
  assertEqual(planOf(ag, "antigravity", true).provider, "google", "routed to Google")
  assertEqual(planOf(anth, "codex", true).code, "model_harness_unsupported", "an unsupported harness")
  assertTrue(planOf(anth, "codex", true).applies, "and it still applies (a refusal, not the vault path)")
}

test "plan reads the deployment's own settings: no proxy URL set is model_proxy_not_configured, and the switch is off by default" {
  if not live() {
    return
  }
  val r = run("claude", true, "ANTHROPIC_API_KEY")
  val unset = match CloudAgents.OrgProxyStart.plan(r.tenantId, r.userId, "claude") {
    case Ok(p) -> p
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(unset.code, "model_proxy_not_configured", "no URL configured")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MODEL_PROXY_ANTHROPIC_URL", anthropicBase)
  val set = match CloudAgents.OrgProxyStart.plan(r.tenantId, r.userId, "claude") {
    case Ok(p) -> p
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(set.code, "", "configured")
  assertEqual(set.baseUrl, anthropicBase, "from the environment")
  assertFalse(CloudAgents.OrgProxyStart.antigravityOn(), "off by default")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ORG_PROXY_ANTIGRAVITY", "1")
  assertTrue(CloudAgents.OrgProxyStart.antigravityOn(), "on at exactly 1")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ORG_PROXY_ANTIGRAVITY", "true")
  assertFalse(CloudAgents.OrgProxyStart.antigravityOn(), "not on at true")
  clearEnv()
}

test "a revoked flagged token is no longer an org-proxy owner (the vault path, as for any run)" {
  if not live() {
    return
  }
  val r = run("claude", true, "ANTHROPIC_API_KEY")
  assertTrue(planOf(r, "claude", false).applies, "live: applies")
  match revokeHandoffToken(r.tenantId, r.tokenId) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertFalse(planOf(r, "claude", false).applies, "revoked: not applicable")
}

// ─── The run caps ────────────────────────────────────────────────────────────
test "a run over the per-token or per-organisation daily cap is refused 429 throttled, and a free one is not" {
  if not live() {
    return
  }
  val r = run("claude", true, "ANTHROPIC_API_KEY")
  val repo = NoRepoCredential
  val first = planOf(r, "claude", false)
  match mintAndRecord(first, r.tenantId, r.sessionId, r.runSeq, r.userId, "claude", "default", [], repo) {
    case Ok(_) -> ()
    case Err(m) -> panic("the first start failed: " + m)
  }
  val tokenCapped = match planWith(r.tenantId, r.userId, "claude", anthropicBase, googleBase, false, 1, 1000) {
    case Ok(p) -> p
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(tokenCapped.code, "throttled", "the token's cap")
  assertEqualInt(tokenCapped.status, 429, "429")
  val orgCapped = match planWith(r.tenantId, r.userId, "claude", anthropicBase, googleBase, false, 1000, 1) {
    case Ok(p) -> p
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(orgCapped.code, "throttled", "the organisation's cap")
  assertEqualInt(orgCapped.status, 429, "429")
  val roomy = match planWith(r.tenantId, r.userId, "claude", anthropicBase, googleBase, false, 2, 2) {
    case Ok(p) -> p
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(roomy.code, "", "room under the caps")
}

// ─── Mint, then record ───────────────────────────────────────────────────────
test "mintAndRecord mints a token bound to the session and run, and records a base grant with model_source org_proxy" {
  if not live() {
    return
  }
  val r = run("claude", true, "ANTHROPIC_API_KEY")
  val p = planOf(r, "claude", false)
  val raw = match mintAndRecord(
    p, r.tenantId, r.sessionId, r.runSeq, r.userId, "claude", "default", ["GITHUB_TOKEN", "CLOUD_AGENTS_CALLBACK_TOKEN"],
    NoRepoCredential
  ) {
    case Ok(t) -> t
    case Err(m) -> panic("mintAndRecord failed: " + m)
  }
  assertTrue(raw.startsWith("mrt_"), "a run token")
  val info = match Tokens.lookup(raw) {
    case Ok(Some(i)) -> i
    case _ -> panic("the token exists")
  }
  assertEqual(info.sessionId, r.sessionId, "bound to the session")
  assertEqualInt(info.runSeq, r.runSeq, "bound to the run")
  assertEqual(info.tenantId, r.tenantId, "bound to the organisation")
  assertEqual(info.userId, r.userId, "bound to the hand-off owner")
  assertEqual(info.harness, "claude", "the harness")
  assertEqual(info.provider, "anthropic", "the provider")
  assertEqual(info.state, "live", "live")
  val grants = grantsOf(r)
  assertEqualInt(grants.length.toInt(), 1, "one grant row")
  assertEqual(grants[0].modelSource, "org_proxy", "model_source")
  assertEqual(grants[0].mode, "default", "the mode")
  assertTrue(grants[0].credentialNames.contains("ANTHROPIC_API_KEY"), "the token's scope is on the row: " + grants[0].credentialNames)
  assertTrue(grants[0].credentialNames.contains("GITHUB_TOKEN"), "and the delivered names: " + grants[0].credentialNames)
  // Never a token, a key or a hash in the audit rows.
  val everything = ownerScalar(
    "SELECT coalesce(string_agg(g::text, ' '), '') AS v FROM public.run_credential_grants g WHERE g.session_id = '" + r.sessionId + "'"
  )
  assertFalse(everything.contains(raw), "no token in the grant")
  assertFalse(everything.contains(CloudAgents.RunModelTokens.hashToken(raw)), "no hash in the grant")
  assertFalse(everything.contains(canary), "no key in the grant")
}

test "a grant that cannot be recorded revokes the minted token and the run does not start" {
  if not live() {
    return
  }
  val r = run("claude", true, "ANTHROPIC_API_KEY")
  val p = planOf(r, "claude", false)
  // 'bogus' violates the grants table's mode CHECK, so the grant insert fails after the token was minted.
  val res = mintAndRecord(p, r.tenantId, r.sessionId, r.runSeq, r.userId, "claude", "bogus", [], NoRepoCredential)
  match res {
    case Ok(_) -> panic("a run whose grant failed must not start")
    case Err(m) -> {
      assertTrue(m.length.toInt() > 0, "a message is returned")
      assertFalse(m.contains("mrt_"), "and it holds no token")
    }
  }
  assertEqualInt(grantsOf(r).length.toInt(), 0, "no grant row")
  val state = ownerScalar(
    "SELECT coalesce(string_agg(CASE WHEN revoked_at IS NULL THEN 'live' ELSE 'revoked:' || revoked_reason END, ','), 'none') AS v " +
      "FROM public.run_model_tokens WHERE session_id = '" + r.sessionId + "' AND run_seq = " + toString(r.runSeq)
  )
  assertEqual(state, "revoked:start_failed", "the minted token is revoked, reason start_failed")
}

test "revokeRun ends the token of a run whose container could not be created" {
  if not live() {
    return
  }
  val r = run("claude", true, "ANTHROPIC_API_KEY")
  val p = planOf(r, "claude", false)
  val raw = match mintAndRecord(p, r.tenantId, r.sessionId, r.runSeq, r.userId, "claude", "default", [], NoRepoCredential) {
    case Ok(t) -> t
    case Err(m) -> panic(m)
  }
  revokeRun(r.tenantId, r.sessionId, r.runSeq)
  val st = match Tokens.lookup(raw) {
    case Ok(Some(i)) -> i.state + "/" + i.revokedReason
    case _ -> "missing"
  }
  assertEqual(st, "revoked/start_failed", "revoked, start_failed")
}

test "a non-opted run records its grant exactly as before: no model_source" {
  if not live() {
    return
  }
  val r = run("claude", false, "ANTHROPIC_API_KEY")
  assertFalse(planOf(r, "claude", false).applies, "the vault path")
  match recordRunGrant(r.sessionId, r.runSeq, r.tenantId, r.userId, "claude", "default", ["ANTHROPIC_API_KEY"], NoRepoCredential) {
    case Ok(_) -> ()
    case Err(m) -> panic(m)
  }
  val grants = grantsOf(r)
  assertEqualInt(grants.length.toInt(), 1, "one row")
  assertEqual(grants[0].modelSource, "", "no model_source")
  assertEqual(grants[0].credentialNames, "[\"ANTHROPIC_API_KEY\"]", "the names as delivered")
  val tokens = ownerScalar("SELECT count(*)::text AS v FROM public.run_model_tokens WHERE session_id = '" + r.sessionId + "'")
  assertEqual(tokens, "0", "and no proxy token was minted")
}

// ─── The early 409 / 429 at send time, through the real admission ────────────
func admitSend(r: in Run, src: in String): Option[Web.ApiError] {
  return CloudAgents.admitRequest("POST", "/api/sessions/" + r.sessionId + "/messages", "Bearer " + r.rawToken, "", src, "rangefinder/1")
}

func statusOf(x: in Option[Web.ApiError]): Int {
  return match x {
    case None -> 0
    case Some(e) -> e.status
  }
}

func bodyOf(x: in Option[Web.ApiError]): String {
  return match x {
    case None -> ""
    case Some(e) -> CloudAgents.errorBodyWithCode(e, CloudAgents.Auth.currentErrorCode())
  }
}

func rowsBySource(src: in String): String {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = [src]
  val rows = match conn.query(
    LyricDb.sql("SELECT action || '|' || outcome || '|' || reason || '|' || mechanism AS line FROM security_events WHERE source_xff_unverified = @p0 ORDER BY id"),
    params
  ) {
    case Ok(x) -> x
    case Err(e) -> panic("query failed: " + e.message)
  }
  var acc = ""
  for row in rows {
    acc = acc + LyricDb.dbGetString(row, "line") + ";"
  }
  return acc
}

test "a send for a flagged token with no stored key is refused 409 no_model_credential at once, with a code and an audit row" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MODEL_PROXY_ANTHROPIC_URL", anthropicBase)
  val r = run("claude", true, "")
  val src = source()
  val res = admitSend(r, src)
  assertEqualInt(statusOf(res), 409, "409")
  assertEqual(CloudAgents.Auth.currentErrorCode(), "no_model_credential", "the code is stamped")
  val body = bodyOf(res)
  assertTrue(body.contains("\"code\":\"no_model_credential\""), "the code is in the body: " + body)
  assertTrue(body.contains("\"message\":"), "and the message: " + body)
  val rows = rowsBySource(src)
  assertTrue(rows.contains("auth_failure|failure|no_model_credential|handoff_token"), "audited: " + rows)
  assertFalse(rows.contains(r.rawToken), "never the token")
  clearEnv()
}

test "a send for a flagged token with a stored key is admitted" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MODEL_PROXY_ANTHROPIC_URL", anthropicBase)
  val r = run("claude", true, "ANTHROPIC_API_KEY")
  assertEqualInt(statusOf(admitSend(r, source())), 0, "admitted")
  clearEnv()
}

test "a send for a token WITHOUT the flag is admitted exactly as before, key or no key, proxy or no proxy" {
  if not live() {
    return
  }
  val noKey = run("claude", false, "")
  assertEqualInt(statusOf(admitSend(noKey, source())), 0, "admitted with no key and no proxy configured")
  assertEqual(CloudAgents.Auth.currentErrorCode(), "", "no code")
  val withKey = run("claude", false, "ANTHROPIC_API_KEY")
  assertEqualInt(statusOf(admitSend(withKey, source())), 0, "admitted with a key")
}

test "an Antigravity send is refused 409 model_harness_gated while the switch is off, and admitted once it is on" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MODEL_PROXY_GOOGLE_URL", googleBase)
  val r = run("antigravity", true, "GEMINI_API_KEY")
  assertEqualInt(statusOf(admitSend(r, source())), 409, "gated")
  assertEqual(CloudAgents.Auth.currentErrorCode(), "model_harness_gated", "the code")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ORG_PROXY_ANTIGRAVITY", "1")
  assertEqualInt(statusOf(admitSend(r, source())), 0, "on")
  clearEnv()
}

test "a send over the run cap is refused 429 throttled with a code" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MODEL_PROXY_ANTHROPIC_URL", anthropicBase)
  Env.SetEnvironmentVariable("CLOUDAGENTS_HANDOFF_MAX_RUNS_PER_TOKEN_PER_DAY", "1")
  val r = run("claude", true, "ANTHROPIC_API_KEY")
  val p = planOf(r, "claude", false)
  match mintAndRecord(p, r.tenantId, r.sessionId, r.runSeq, r.userId, "claude", "default", [], NoRepoCredential) {
    case Ok(_) -> ()
    case Err(m) -> panic(m)
  }
  val src = source()
  val res = admitSend(r, src)
  assertEqualInt(statusOf(res), 429, "429")
  assertEqual(CloudAgents.Auth.currentErrorCode(), "throttled", "the code")
  assertTrue(bodyOf(res).contains("\"code\":\"throttled\""), "in the body")
  assertTrue(rowsBySource(src).contains("auth_failure|failure|throttled|handoff_token"), "audited")
  clearEnv()
}

test "the freeze refusal comes before any model-key check: a frozen flagged token is 403 frozen, not 409" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MODEL_PROXY_ANTHROPIC_URL", anthropicBase)
  val r = run("claude", true, "")
  val key = CloudAgents.Freeze.FreezeKey(kind = CloudAgents.Freeze.scopeUser, tenantId = r.tenantId, userId = r.userId)
  match CloudAgents.PgStore.Freezes.setFreeze(key, "operator", "operator", "org proxy start test") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(statusOf(admitSend(r, source())), 403, "frozen")
  assertEqual(CloudAgents.Auth.currentErrorCode(), "frozen", "the frozen code")
  val refusal = CloudAgents.PgStore.Freezes.startRefusalFor(r.sessionId)
  assertTrue(refusal.length.toInt() > 0, "and the start path's own gate refuses the run before a token could be minted")
  clearEnv()
}

test "the hand-off 401 and 403 refusals carry a code, and an unknown route keeps the old 403 text" {
  if not live() {
    return
  }
  val r = run("claude", false, "")
  val src = source()
  val res = CloudAgents.admitRequest("GET", "/api/sessions", "Bearer " + r.rawToken, "", src, "rangefinder/1")
  assertEqualInt(statusOf(res), 403, "403")
  assertTrue(bodyOf(res).contains("\"code\":\"handoff_route_not_allowed\""), "coded: " + bodyOf(res))
  match revokeHandoffToken(r.tenantId, r.tokenId) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val revoked = CloudAgents.admitRequest("GET", "/api/sessions/" + r.sessionId, "Bearer " + r.rawToken, "", source(), "rangefinder/1")
  assertEqualInt(statusOf(revoked), 401, "401 once revoked")
  assertTrue(bodyOf(revoked).contains("\"code\":\"handoff_token_revoked\""), "coded: " + bodyOf(revoked))
}

// ─── The startup lines (#1474) ───────────────────────────────────────────────
test "the startup line says what is configured, never the whole URL, and warns about a malformed one" {
  val ok = modelProxyBanners("http://model-proxy:8081", "https://models.example.com", false)
  assertEqualInt(ok.length.toInt(), 1, "one line")
  assertTrue(ok[0].startsWith("NOTE: org model proxy: "), "a note when well formed")
  assertTrue(ok[0].contains("anthropic route http://model-proxy configured"), "the Anthropic route, host only")
  assertTrue(ok[0].contains("google route https://models.example.com configured"), "the Google route")
  assertTrue(ok[0].contains("antigravity route off"), "the switch")
  assertTrue(ok[0].contains("not a live check"), "it does not claim verification")
  assertFalse(ok[0].contains("8081"), "the port is not echoed")
  val off = modelProxyBanners("", "", true)
  assertTrue(off[0].contains("anthropic route off (CLOUD_AGENTS_MODEL_PROXY_ANTHROPIC_URL is not set)"), "an unset route is off")
  assertTrue(off[0].contains("antigravity route on"), "the switch on")
  assertTrue(off[0].startsWith("NOTE: "), "an unset route is not a warning")
  val bad = modelProxyBanners("http://:8081", "ftp://x", false)
  assertTrue(bad[0].startsWith("WARNING: "), "a malformed URL is a warning")
  assertTrue(bad[0].contains("anthropic route UNUSABLE (has no host)"), "and says why")
  assertTrue(bad[0].contains("google route UNUSABLE (not an http:// or https:// URL)"), "for each route")
}
