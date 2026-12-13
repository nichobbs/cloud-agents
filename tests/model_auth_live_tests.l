//! Live-Postgres tests for the model proxy's authorisation decision (CloudAgents.ModelAuth.decideWith,
//! docs/org-model-credentials.md section 2.11), end to end through the stores: a real organisation key stored with
//! `putModelCredential`, a real hand-off token and RUNNING session, a real run token. Covers the valid path, the
//! provider and scope checks, unknown/revoked/expired tokens, a run that is over, the kill switch, a hand-off token
//! that is revoked, the per-run request cap, the first-use re-check with the daily run caps, an organisation key
//! that is absent or deleted mid-run, a stored key that cannot be decrypted (refused, nothing leaked), the audit
//! rows (the one `model_proxy_first_use`, refusals holding no value, token or hash) and parallel callers. Runs iff the
//! Postgres DSNs are set (see tests/pg_live_tests.l); every test makes its own tenant, so it is re-runnable.
@test_module
package CloudAgents.ModelAuthLiveTests

import Std.Core
import Std.Environment
import Std.Parse
import Std.Task
import Std.Testing
import Std.Uuid
import Db as LyricDb
import CloudAgents.Db
import CloudAgents.Handoff
import CloudAgents.ModelAuth
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.RunModelTokens
import CloudAgents.PgStore.HandoffTokens
import CloudAgents.PgStore.ModelCaps as Caps
import CloudAgents.PgStore.RunModelTokens as Tokens
import CloudAgents.PgStore.Sessions
import CloudAgents.PgStore.TenantModelCredentials as Creds
import CloudAgents.Scope
import CloudAgents.SessionStore
import extern System.Environment as Env

val testKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
val secret = "0123456789abcdef0123456789abcdef-front-live"
val canary = "sk-ant-LIVE-CANARY-0123456789abcdef"

func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    Env.SetEnvironmentVariable("ENCRYPTION_KEY", testKey)
    Env.SetEnvironmentVariable("ENCRYPTION_KEY_PREVIOUS", "")
    Env.SetEnvironmentVariable("CLOUDAGENTS_HANDOFF_MAX_RUNS_PER_TOKEN_PER_DAY", "")
    Env.SetEnvironmentVariable("CLOUDAGENTS_ORG_MODEL_MAX_RUNS_PER_ORG_PER_DAY", "")
    Env.SetEnvironmentVariable("CLOUDAGENTS_MODEL_PROXY_MAX_REQUESTS_PER_RUN", "")
    migrate()
    return true
  }
  assertTrue(
    Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1",
    "CLOUD_AGENTS_REQUIRE_LIVE_PG=1 but LYRIC_CONFIG_DB_CONNECTION_URL or CLOUD_AGENTS_MIGRATE_DATABASE_URL is not set"
  )
  println("SKIP: model auth tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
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

func ownerSql(statement: in String): Unit {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val none: slice[String] = []
  match conn.execute(LyricDb.sql(statement), none) {
    case Ok(_) -> ()
    case Err(e) -> panic("owner statement failed: " + e.message)
  }
}

func uid(): String {
  return Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

/// One run of one hand-off token: an organisation with its key stored, the hand-off token and its synthetic owner,
/// a RUNNING session, and a run token minted for that run.
record World {
  tenantId: String
  userId: String
  handoffId: String
  sessionId: String
  runSeq: Int
  token: String
  sc: CloudAgents.Scope.TenantScope
}

func ensureTenant(tenantId: in String): Unit {
  ownerSql("INSERT INTO tenants (id, name, kind) VALUES ('" + tenantId + "', '" + tenantId + "', 'personal') ON CONFLICT (id) DO NOTHING")
}

func mk(id: in String): CloudAgents.SessionStore.AgentSession {
  return CloudAgents.SessionStore.makeAgentSession(
    sessionId = id,
    repoUrl = "https://github.com/acme/" + id,
    branch = "main",
    containerId = "",
    harness = "claude",
    model = "m1",
    nativeSessionId = id
  )
}

func storeKey(tenantId: in String, name: in String, value: in String): Unit {
  val owner = CloudAgents.Scope.TenantScope(tenantId = tenantId, userId = "gh-owner-" + uid())
  match Creds.putModelCredential(owner, name, value) {
    case Ok(o) -> assertTrue(o.stored, "the key is stored: " + o.refusal)
    case Err(_) -> panic("storing the key failed")
  }
}

/// A run token inserted by the owner (the store's own `mint` only makes ordinary ones, and a minted row never changes): the
/// scope text and the expiry (a SQL expression) are the caller's.
func insertToken(w: in World, scopeJson: in String, expiresSql: in String): String {
  val raw = CloudAgents.RunModelTokens.assemble(uid(), uid(), uid())
  ownerSql(
    "INSERT INTO run_model_tokens (token_hash, session_id, run_seq, tenant_id, user_id, harness, provider, scope, created_at, expires_at) VALUES ('" +
      CloudAgents.RunModelTokens.hashToken(raw) + "', '" + w.sessionId + "', " + toString(w.runSeq) + ", '" + w.tenantId + "', '" + w.userId +
      "', 'claude', 'anthropic', '" + scopeJson + "', now() - interval '2 hours', " + expiresSql + ")"
  )
  return raw
}

/// A statement against the organisation's key table as the OWNER, with the row-level-security tenant set (the table forces it
/// on the owner too).
func ownerSqlInTenant(tenantId: in String, statement: in String): Unit {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val none: slice[String] = []
  // Several statements in one round trip, which `LyricDb.sql` (one statement) refuses: fixed test text, no input.
  match conn.execute(
    LyricDb.unsafeRawSql("BEGIN; SELECT set_config('app.current_tenant', '" + tenantId + "', true); " + statement + "; COMMIT"), none
  ) {
    case Ok(_) -> ()
    case Err(e) -> panic("owner statement failed: " + e.message)
  }
}

func world(withKey: in Bool): World {
  val tenantId = "t-ma-" + uid()
  ensureTenant(tenantId)
  val handoffId = match HandoffTokens.createHandoffToken(tenantId, CloudAgents.Handoff.operatorMinter, "live", 7, 100) {
    case Ok(HandoffCreated(c)) -> c.info.id
    case Ok(_) -> panic("hand-off cap reached")
    case Err(e) -> panic("hand-off token failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  val userId = CloudAgents.Handoff.userIdFor(handoffId)
  val sc = CloudAgents.Scope.TenantScope(tenantId = tenantId, userId = userId)
  if withKey {
    storeKey(tenantId, "ANTHROPIC_API_KEY", canary)
  }
  val sessionId = "s-ma-" + uid()
  match CloudAgents.PgStore.Sessions.addSession(mk(sessionId), sc) {
    case Ok(_) -> ()
    case Err(e) -> panic("addSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.Sessions.tryBeginRun(sessionId, sc) {
    case Ok(true) -> ()
    case Ok(false) -> panic("the run could not begin")
    case Err(e) -> panic("tryBeginRun failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  val runSeq = match CloudAgents.PgStore.Sessions.currentRunSeq(sessionId, sc) {
    case Ok(Some(n)) -> n
    case Ok(None) -> panic("the run is not running")
    case Err(e) -> panic("currentRunSeq failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  val minted = match Tokens.mint(tenantId, sessionId, runSeq, userId, "claude", "anthropic", ["ANTHROPIC_API_KEY"]) {
    case Ok(m) -> m
    case Err(e) -> panic("mint failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(minted.refusal, "", "minted")
  return World(
    tenantId = tenantId, userId = userId, handoffId = handoffId, sessionId = sessionId, runSeq = runSeq, token = minted.token, sc = sc
  )
}

func anthropicReq(token: in String): AuthInput {
  return AuthInput(
    frontSecret = secret,
    provider = "anthropic",
    method = "POST",
    uri = "/v1/messages",
    credential = "Bearer " + token,
    presentHeaders = ["authorization"]
  )
}

func decide(token: in String): ModelAuthOutcome {
  return decideWith(anthropicReq(token), secret)
}

func codeOf(o: in ModelAuthOutcome): String {
  return if o.allowed { "allowed" } else { o.code }
}

func countEvents(tenantId: in String, action: in String): Int {
  val n = ownerScalar("SELECT count(*)::text AS v FROM security_events WHERE tenant_id = '" + tenantId + "' AND action = '" + action + "'")
  return match tryParseInt(n) {
    case Ok(v) -> v
    case Err(_) -> -1
  }
}

func requestCountOf(token: in String): Int {
  return match Tokens.lookup(token) {
    case Ok(Some(i)) -> i.requestCount
    case _ -> panic("the token exists")
  }
}

func stateOf(token: in String): String {
  return match Tokens.lookup(token) {
    case Ok(Some(i)) -> i.state + "/" + i.revokedReason
    case _ -> "missing"
  }
}

func firstUsedOf(token: in String): Bool {
  return match Tokens.lookup(token) {
    case Ok(Some(i)) -> i.firstUsed
    case _ -> panic("the token exists")
  }
}

func clearCaps(): Unit {
  Env.SetEnvironmentVariable("CLOUDAGENTS_HANDOFF_MAX_RUNS_PER_TOKEN_PER_DAY", "")
  Env.SetEnvironmentVariable("CLOUDAGENTS_ORG_MODEL_MAX_RUNS_PER_ORG_PER_DAY", "")
  Env.SetEnvironmentVariable("CLOUDAGENTS_MODEL_PROXY_MAX_REQUESTS_PER_RUN", "")
}

// ─── The valid path ──────────────────────────────────────────────────────────
test "a valid token for a running run is allowed and gets the organisation's key, request after request" {
  if not live() {
    return
  }
  val w = world(true)
  val first = decide(w.token)
  assertEqual(codeOf(first), "allowed", "first request")
  assertEqual(first.upstreamKey, canary, "the decrypted organisation key")
  assertEqualInt(first.status, 200, "200")
  assertEqual(first.body, "", "no body on an allow")
  assertEqual(codeOf(decide(w.token)), "allowed", "second request")
  assertEqual(codeOf(decide(w.token)), "allowed", "third request")
  assertEqualInt(requestCountOf(w.token), 3, "three slots taken")
}

test "the key is read per request, with no cache: replacing it changes the next answer" {
  if not live() {
    return
  }
  val w = world(true)
  assertEqual(decide(w.token).upstreamKey, canary, "the stored key")
  storeKey(w.tenantId, "ANTHROPIC_API_KEY", "sk-ant-LIVE-REPLACED-0123456789")
  assertEqual(decide(w.token).upstreamKey, "sk-ant-LIVE-REPLACED-0123456789", "the replacement is used at once")
}

test "the first accepted request writes exactly one model_proxy_first_use row, holding identifiers only" {
  if not live() {
    return
  }
  val w = world(true)
  assertEqualInt(countEvents(w.tenantId, "model_proxy_first_use"), 0, "none before")
  decide(w.token)
  decide(w.token)
  decide(w.token)
  assertEqualInt(countEvents(w.tenantId, "model_proxy_first_use"), 1, "one row for three requests")
  val target = ownerScalar("SELECT target AS v FROM security_events WHERE tenant_id = '" + w.tenantId + "' AND action = 'model_proxy_first_use'")
  assertEqual(
    target,
    "session:" + w.sessionId + " run:" + toString(w.runSeq) + " provider:anthropic org:" + w.tenantId + " name:ANTHROPIC_API_KEY",
    "the target names the session, run, provider, organisation and key name"
  )
  assertEqual(ownerScalar("SELECT mechanism AS v FROM security_events WHERE tenant_id = '" + w.tenantId + "' AND action = 'model_proxy_first_use'"), "model_proxy_token", "the mechanism")
  assertEqual(ownerScalar("SELECT outcome AS v FROM security_events WHERE tenant_id = '" + w.tenantId + "' AND action = 'model_proxy_first_use'"), "success", "a success row")
  val everything = ownerScalar("SELECT coalesce(string_agg(actor || '|' || target || '|' || reason, ' '), '') AS v FROM security_events WHERE tenant_id = '" + w.tenantId + "'")
  assertFalse(everything.contains(canary), "the key is in no audit row")
  assertFalse(everything.contains(w.token), "the token is in no audit row")
  assertFalse(everything.contains(CloudAgents.RunModelTokens.hashToken(w.token)), "the hash is in no audit row")
}

// ─── Provider, scope, token states ───────────────────────────────────────────
test "a token is bound to its provider and to the key names in its scope" {
  if not live() {
    return
  }
  val w = world(true)
  val google = AuthInput(
    frontSecret = secret, provider = "google", method = "POST", uri = "/v1beta/models/gemini-x:generateContent",
    credential = w.token, presentHeaders = ["x-goog-api-key"]
  )
  assertEqual(codeOf(decideWith(google, secret)), "not_allowed", "an Anthropic token on the Google listener")
  assertEqualInt(requestCountOf(w.token), 0, "no slot was taken")
  // A token whose scope lists no usable name.
  val noName = insertToken(w, "[\"GEMINI_API_KEY\"]", "now() + interval '30 minutes'")
  assertEqual(codeOf(decide(noName)), "not_allowed", "a scope without the provider's key name")
  assertEqualInt(requestCountOf(noName), 0, "and no slot")
  val fine = insertToken(w, "[\"ANTHROPIC_API_KEY\"]", "now() + interval '30 minutes'")
  assertEqual(codeOf(decide(fine)), "allowed", "a scope that lists it")
}

test "unknown, malformed and missing credentials are refused before any key is read" {
  if not live() {
    return
  }
  val w = world(true)
  val unknown = CloudAgents.RunModelTokens.assemble(uid(), uid(), uid())
  assertEqual(codeOf(decide(unknown)), "unauthenticated", "an unknown token")
  assertEqual(decide(unknown).upstreamKey, "", "no key")
  assertEqualInt(decide(unknown).status, 401, "401")
  assertEqual(codeOf(decide("mrt_short")), "bad_credential", "a malformed token")
  val none = AuthInput(frontSecret = secret, provider = "anthropic", method = "POST", uri = "/v1/messages", credential = "", presentHeaders = [])
  assertFalse(decideWith(none, secret).allowed, "no credential")
  assertEqual(codeOf(decide(w.token)), "allowed", "the real token still works")
}

test "a revoked token is refused 403 with the provider's error body, and an expired one likewise" {
  if not live() {
    return
  }
  val w = world(true)
  assertEqual(codeOf(decide(w.token)), "allowed", "before")
  match Tokens.revokeToken(w.token, "test") {
    case Ok(_) -> ()
    case Err(_) -> panic("revoke failed")
  }
  val r = decide(w.token)
  assertEqual(codeOf(r), "revoked", "revoked")
  assertEqualInt(r.status, 403, "403")
  assertEqual(r.upstreamKey, "", "no key")
  assertTrue(r.body.startsWith("{\"type\":\"error\",\"error\":{\"type\":\"permission_error\""), "the Anthropic shape")
  assertFalse(r.body.contains(canary), "no key in the body")
  assertFalse(r.body.contains(w.token), "no token in the body")
  val aged = insertToken(w, "[\"ANTHROPIC_API_KEY\"]", "now() - interval '1 second'")
  assertEqual(codeOf(decide(aged)), "expired", "expired")
  assertEqualInt(requestCountOf(aged), 0, "no slot taken for an expired token")
}

test "a mid-run revoke ends the run cleanly: earlier requests were allowed, every later one is refused" {
  if not live() {
    return
  }
  val w = world(true)
  assertEqual(codeOf(decide(w.token)), "allowed", "1")
  assertEqual(codeOf(decide(w.token)), "allowed", "2")
  match Tokens.revokeForSession(w.tenantId, w.sessionId, "run_ended") {
    case Ok(n) -> assertEqualInt(n, 1, "one token revoked")
    case Err(_) -> panic("revokeForSession failed")
  }
  assertEqual(codeOf(decide(w.token)), "revoked", "3 is refused")
  assertEqual(codeOf(decide(w.token)), "revoked", "4 is refused")
  assertEqualInt(requestCountOf(w.token), 2, "the counter stopped at the revoke")
}

test "a run that has ended, or been replaced by a newer run, is refused" {
  if not live() {
    return
  }
  val w = world(true)
  match CloudAgents.PgStore.Sessions.endRun(w.sessionId, w.sc) {
    case Ok(_) -> ()
    case Err(_) -> panic("endRun failed")
  }
  assertFalse(decide(w.token).allowed, "the session is no longer running")
  match CloudAgents.PgStore.Sessions.tryBeginRun(w.sessionId, w.sc) {
    case Ok(b) -> assertTrue(b, "a new run begins")
    case Err(_) -> panic("tryBeginRun failed")
  }
  assertFalse(decide(w.token).allowed, "the old run's token does not work for the new run")
  assertEqualInt(requestCountOf(w.token), 0, "no slot taken")
}

// ─── Kill switch and the hand-off token ──────────────────────────────────────
test "the kill switch refuses at once and lifting it restores access" {
  if not live() {
    return
  }
  val w = world(true)
  assertEqual(codeOf(decide(w.token)), "allowed", "before")
  ownerSql(
    "INSERT INTO freezes (scope_kind, tenant_id, user_id, active, reason, frozen_by, frozen_by_role, frozen_at, unfrozen_by, unfrozen_at) " +
      "VALUES ('tenant', '" + w.tenantId + "', '', true, 'test', 'operator', 'operator', now(), '', NULL) " +
      "ON CONFLICT (scope_kind, tenant_id, user_id) DO UPDATE SET active = true"
  )
  assertEqual(codeOf(decide(w.token)), "frozen", "frozen")
  ownerSql("UPDATE freezes SET active = false WHERE scope_kind = 'tenant' AND tenant_id = '" + w.tenantId + "'")
  assertEqual(codeOf(decide(w.token)), "allowed", "unfrozen")
}

test "a revoked or expired hand-off token ends the run's access to the key, and so does an inactive minter" {
  if not live() {
    return
  }
  val a = world(true)
  assertEqual(codeOf(decide(a.token)), "allowed", "before")
  match HandoffTokens.revokeHandoffToken(a.tenantId, a.handoffId) {
    case Ok(_) -> ()
    case Err(_) -> panic("revoke hand-off failed")
  }
  assertEqual(codeOf(decide(a.token)), "revoked", "the hand-off token was revoked")
  val b = world(true)
  ownerSql("UPDATE handoff_tokens SET expires_at = now() - interval '1 second' WHERE id = '" + b.handoffId + "'")
  assertEqual(codeOf(decide(b.token)), "expired", "the hand-off token expired")
  val c = world(true)
  ownerSql("UPDATE handoff_tokens SET created_by = 'gh-gone-" + uid() + "' WHERE id = '" + c.handoffId + "'")
  assertEqual(codeOf(decide(c.token)), "minter_inactive", "the minter is not an owner or admin any more")
}

test "stateById reports each state and unknown for another tenant's or a missing token, writing nothing" {
  if not live() {
    return
  }
  val w = world(false)
  val live = match HandoffTokens.stateById(w.tenantId, w.handoffId) {
    case Ok(s) -> s
    case Err(_) -> panic("stateById failed")
  }
  assertEqual(live, "live", "live")
  val other = match HandoffTokens.stateById("t-other-" + uid(), w.handoffId) {
    case Ok(s) -> s
    case Err(_) -> panic("stateById failed")
  }
  assertEqual(other, "unknown", "another tenant cannot see it")
  val missing = match HandoffTokens.stateById(w.tenantId, uid()) {
    case Ok(s) -> s
    case Err(_) -> panic("stateById failed")
  }
  assertEqual(missing, "unknown", "missing")
  assertEqual(ownerScalar("SELECT coalesce(last_used_at::text, 'never') AS v FROM handoff_tokens WHERE id = '" + w.handoffId + "'"), "never", "last_used_at untouched")
}

// ─── Caps ────────────────────────────────────────────────────────────────────
test "the per-run request cap refuses the request after the last slot, 429 with the retry signals" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUDAGENTS_MODEL_PROXY_MAX_REQUESTS_PER_RUN", "3")
  val w = world(true)
  assertEqual(codeOf(decide(w.token)), "allowed", "1")
  assertEqual(codeOf(decide(w.token)), "allowed", "2")
  assertEqual(codeOf(decide(w.token)), "allowed", "3")
  val r = decide(w.token)
  assertEqual(codeOf(r), "throttled", "4 is over the cap")
  assertEqualInt(r.status, 429, "429")
  assertEqual(r.upstreamKey, "", "no key")
  assertEqualInt(requestCountOf(w.token), 3, "the counter stays at the cap")
  clearCaps()
}

test "the first request re-checks the daily run caps: over the per-token cap revokes the token with run_cap" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUDAGENTS_HANDOFF_MAX_RUNS_PER_TOKEN_PER_DAY", "3")
  val w = world(true)
  // The run's own base grant row is in the count at the first request: four rows against a cap of three.
  ownerSql(
    "INSERT INTO run_credential_grants (occurred_at, session_id, run_seq, tenant_id, user_id, mode, repo_source, grant_digest, model_source) " +
      "SELECT now(), 's-cap-' || g, g, '" + w.tenantId + "', '" + w.userId + "', 'default', 'vault', '" +
      "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef', 'org_proxy' FROM generate_series(1, 4) g"
  )
  val r = decide(w.token)
  assertEqual(codeOf(r), "throttled", "over the per-token cap")
  assertEqualInt(r.status, 429, "429")
  assertEqual(stateOf(w.token), "revoked/run_cap", "the token is revoked, with the run_cap reason")
  assertEqual(codeOf(decide(w.token)), "revoked", "and stays refused")
  assertEqualInt(countEvents(w.tenantId, "model_proxy_first_use"), 0, "no first-use row for a refused first request")
  clearCaps()
}

test "a request refused at the slot step claims nothing: the next accepted request writes the one first-use row (#1470)" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUDAGENTS_MODEL_PROXY_MAX_REQUESTS_PER_RUN", "1")
  val w = world(true)
  // A caller that took the only slot and then died before it claimed the first use: the token has a counted request and
  // no first use.
  match Caps.takeRequestSlot(w.token, 1) {
    case Ok(s) -> assertEqual(s.outcome, Caps.slotTaken, "the slot is taken")
    case Err(_) -> panic("takeRequestSlot failed")
  }
  assertFalse(firstUsedOf(w.token), "no first use yet")
  // The next request is refused at the slot step (cap 1). It must not claim the first use.
  assertEqual(codeOf(decide(w.token)), "throttled", "refused at the slot step")
  assertFalse(firstUsedOf(w.token), "the refused request claimed nothing")
  assertEqualInt(countEvents(w.tenantId, "model_proxy_first_use"), 0, "and wrote no first-use row")
  // The cap is raised: the next request is accepted, claims the first use and writes the one row.
  Env.SetEnvironmentVariable("CLOUDAGENTS_MODEL_PROXY_MAX_REQUESTS_PER_RUN", "5")
  assertEqual(codeOf(decide(w.token)), "allowed", "accepted")
  assertTrue(firstUsedOf(w.token), "now the first use is recorded")
  assertEqualInt(countEvents(w.tenantId, "model_proxy_first_use"), 1, "exactly one first-use row")
  assertEqual(codeOf(decide(w.token)), "allowed", "later requests")
  assertEqualInt(countEvents(w.tenantId, "model_proxy_first_use"), 1, "still one row")
  clearCaps()
}

test "a caller that died before the first-use claim leaves the token unclaimed, so the daily run caps are re-checked (#1467)" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUDAGENTS_HANDOFF_MAX_RUNS_PER_TOKEN_PER_DAY", "3")
  val w = world(true)
  // An earlier caller took a slot and died before it claimed the first use or re-checked the caps; the runs have since
  // gone over the per-token cap (four rows against three, this run's own included).
  match Caps.takeRequestSlot(w.token, 100) {
    case Ok(s) -> assertEqual(s.outcome, Caps.slotTaken, "the slot is taken")
    case Err(_) -> panic("takeRequestSlot failed")
  }
  ownerSql(
    "INSERT INTO run_credential_grants (occurred_at, session_id, run_seq, tenant_id, user_id, mode, repo_source, grant_digest, model_source) " +
      "SELECT now(), 's-cap-' || g, g, '" + w.tenantId + "', '" + w.userId + "', 'default', 'vault', '" +
      "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef', 'org_proxy' FROM generate_series(1, 4) g"
  )
  assertFalse(firstUsedOf(w.token), "unclaimed")
  assertEqual(codeOf(decide(w.token)), "throttled", "the unclaimed token is checked against the caps")
  assertEqual(stateOf(w.token), "revoked/run_cap", "and revoked with run_cap")
  assertEqualInt(countEvents(w.tenantId, "model_proxy_first_use"), 0, "no first-use row")
  clearCaps()
}

test "a run exactly at the daily cap is allowed, and a later request is not re-checked against it" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUDAGENTS_ORG_MODEL_MAX_RUNS_PER_ORG_PER_DAY", "3")
  val w = world(true)
  ownerSql(
    "INSERT INTO run_credential_grants (occurred_at, session_id, run_seq, tenant_id, user_id, mode, repo_source, grant_digest, model_source) " +
      "SELECT now(), 's-cap-' || g, g, '" + w.tenantId + "', 'u-other', 'default', 'vault', '" +
      "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef', 'org_proxy' FROM generate_series(1, 3) g"
  )
  assertEqual(codeOf(decide(w.token)), "allowed", "three runs against a cap of three, this one included")
  // More runs by others arrive; this run, already started, is not judged again.
  ownerSql(
    "INSERT INTO run_credential_grants (occurred_at, session_id, run_seq, tenant_id, user_id, mode, repo_source, grant_digest, model_source) " +
      "SELECT now(), 's-more-' || g, g, '" + w.tenantId + "', 'u-other', 'default', 'vault', '" +
      "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef', 'org_proxy' FROM generate_series(1, 5) g"
  )
  assertEqual(codeOf(decide(w.token)), "allowed", "the run keeps going")
  val w2 = world(true)
  ownerSql(
    "INSERT INTO run_credential_grants (occurred_at, session_id, run_seq, tenant_id, user_id, mode, repo_source, grant_digest, model_source) " +
      "SELECT now(), 's-org-' || g, g, '" + w2.tenantId + "', 'u-other', 'default', 'vault', '" +
      "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef', 'org_proxy' FROM generate_series(1, 4) g"
  )
  assertEqual(codeOf(decide(w2.token)), "throttled", "over the organisation cap at first use")
  assertEqual(stateOf(w2.token), "revoked/run_cap", "revoked with run_cap")
  clearCaps()
}

// ─── The organisation's key ──────────────────────────────────────────────────
test "no stored key is a clean refusal that takes no slot and writes no first-use row" {
  if not live() {
    return
  }
  val w = world(false)
  val r = decide(w.token)
  assertEqual(codeOf(r), "no_model_credential", "no key stored")
  assertEqualInt(r.status, 503, "503")
  assertEqual(r.upstreamKey, "", "no key")
  assertEqualInt(requestCountOf(w.token), 0, "no slot taken")
  assertEqualInt(countEvents(w.tenantId, "model_proxy_first_use"), 0, "no first-use row")
  storeKey(w.tenantId, "ANTHROPIC_API_KEY", canary)
  assertEqual(codeOf(decide(w.token)), "allowed", "once a key is stored the same token works")
  assertEqualInt(countEvents(w.tenantId, "model_proxy_first_use"), 1, "and that is the first use")
}

test "a key deleted mid-run ends access cleanly" {
  if not live() {
    return
  }
  val w = world(true)
  assertEqual(codeOf(decide(w.token)), "allowed", "before")
  val owner = CloudAgents.Scope.TenantScope(tenantId = w.tenantId, userId = "gh-owner-" + uid())
  match Creds.deleteModelCredential(owner, "ANTHROPIC_API_KEY") {
    case Ok(n) -> assertEqualInt(n, 1, "one key deleted")
    case Err(_) -> panic("delete failed")
  }
  val r = decide(w.token)
  assertEqual(codeOf(r), "no_model_credential", "refused")
  assertEqual(r.upstreamKey, "", "no key")
  assertEqualInt(requestCountOf(w.token), 1, "the refused request took no slot")
}

test "a stored key that cannot be decrypted is refused and nothing of it is returned" {
  if not live() {
    return
  }
  val w = world(true)
  ownerSqlInTenant(w.tenantId, "UPDATE tenant_model_credentials SET value_encrypted = 'k1:deadbeef:" + "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo=' WHERE tenant_id = '" + w.tenantId + "'")
  val r = decide(w.token)
  assertEqual(codeOf(r), "model_credential_unreadable", "unreadable")
  assertEqualInt(r.status, 503, "503")
  assertEqual(r.upstreamKey, "", "no key")
  assertFalse(r.body.contains("deadbeef"), "no ciphertext in the body")
  assertFalse(r.body.contains("QUJD"), "no ciphertext in the body")
  assertEqualInt(requestCountOf(w.token), 0, "no slot taken")
  val rows = ownerScalar("SELECT coalesce(string_agg(target || '|' || reason, ' '), '') AS v FROM security_events WHERE tenant_id = '" + w.tenantId + "'")
  assertFalse(rows.contains("deadbeef"), "no ciphertext in the audit trail")
  assertTrue(rows.contains("model_credential_unreadable"), "the reason is recorded")
}

// ─── Audit rows for refusals ─────────────────────────────────────────────────
test "a refusal is one failure row holding the session, run, provider and reason, and never a value, token or hash" {
  if not live() {
    return
  }
  val w = world(true)
  match Tokens.revokeToken(w.token, "test") {
    case Ok(_) -> ()
    case Err(_) -> panic("revoke failed")
  }
  decide(w.token)
  assertEqualInt(countEvents(w.tenantId, "model_proxy_refused"), 1, "one refusal row")
  assertEqual(ownerScalar("SELECT outcome AS v FROM security_events WHERE tenant_id = '" + w.tenantId + "' AND action = 'model_proxy_refused'"), "failure", "a failure row")
  assertEqual(ownerScalar("SELECT reason AS v FROM security_events WHERE tenant_id = '" + w.tenantId + "' AND action = 'model_proxy_refused'"), "revoked", "reason revoked")
  assertEqual(
    ownerScalar("SELECT target AS v FROM security_events WHERE tenant_id = '" + w.tenantId + "' AND action = 'model_proxy_refused'"),
    "session:" + w.sessionId + " run:" + toString(w.runSeq) + " provider:anthropic reason:revoked",
    "the target"
  )
  val everything = ownerScalar("SELECT coalesce(string_agg(actor || '|' || target || '|' || reason || '|' || mechanism || '|' || user_agent || '|' || source_xff_unverified, ' '), '') AS v FROM security_events WHERE tenant_id = '" + w.tenantId + "'")
  assertFalse(everything.contains(w.token), "no token")
  assertFalse(everything.contains(CloudAgents.RunModelTokens.hashToken(w.token)), "no hash")
  assertFalse(everything.contains(canary), "no key")
}

// ─── Concurrency ─────────────────────────────────────────────────────────────
async func decideAsync(token: in String): String {
  await Std.Task.delay(20)
  val o = decide(token)
  return codeOf(o) + ":" + (if o.upstreamKey == canary { "key" } else { "nokey" })
}

func countOf(results: in slice[String], needle: in String): Int {
  var n = 0
  for r in results {
    if r == needle {
      n = n + 1
    }
  }
  return n
}

test "parallel first requests all succeed and write exactly one first-use row, and the counter is exact" {
  if not live() {
    return
  }
  val w = world(true)
  var results: slice[String] = []
  scope {
    val t1 = spawn decideAsync(w.token)
    val t2 = spawn decideAsync(w.token)
    val t3 = spawn decideAsync(w.token)
    val t4 = spawn decideAsync(w.token)
    val t5 = spawn decideAsync(w.token)
    val t6 = spawn decideAsync(w.token)
    val t7 = spawn decideAsync(w.token)
    val t8 = spawn decideAsync(w.token)
    val r1 = await t1
    val r2 = await t2
    val r3 = await t3
    val r4 = await t4
    val r5 = await t5
    val r6 = await t6
    val r7 = await t7
    val r8 = await t8
    results = [r1, r2, r3, r4, r5, r6, r7, r8]
  }
  assertEqualInt(countOf(results, "allowed:key"), 8, "all eight were allowed with the key")
  assertEqualInt(requestCountOf(w.token), 8, "eight slots")
  assertEqualInt(countEvents(w.tenantId, "model_proxy_first_use"), 1, "exactly one first-use row")
}

test "parallel requests under a small per-run cap are never allowed past it" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUDAGENTS_MODEL_PROXY_MAX_REQUESTS_PER_RUN", "4")
  val w = world(true)
  var results: slice[String] = []
  scope {
    val t1 = spawn decideAsync(w.token)
    val t2 = spawn decideAsync(w.token)
    val t3 = spawn decideAsync(w.token)
    val t4 = spawn decideAsync(w.token)
    val t5 = spawn decideAsync(w.token)
    val t6 = spawn decideAsync(w.token)
    val t7 = spawn decideAsync(w.token)
    val t8 = spawn decideAsync(w.token)
    val r1 = await t1
    val r2 = await t2
    val r3 = await t3
    val r4 = await t4
    val r5 = await t5
    val r6 = await t6
    val r7 = await t7
    val r8 = await t8
    results = [r1, r2, r3, r4, r5, r6, r7, r8]
  }
  assertEqualInt(countOf(results, "allowed:key"), 4, "exactly four allowed")
  assertEqualInt(countOf(results, "throttled:nokey"), 4, "four refused, none with a key")
  assertEqualInt(requestCountOf(w.token), 4, "the counter is at the cap")
  clearCaps()
}
