//! Live-Postgres tests for the per-run model proxy tokens and the grant's `model_source`
//! (docs/org-model-credentials.md sections 2.5 and 2.11.4, migrations 0026 and 0027): the tables and
//! their privileges, mint and lookup (only the hash is stored), expiry on the database clock, every
//! revocation entry point and what it leaves alone, the trigger that narrows what an UPDATE may do, the
//! revocation hooks at run end, takeover, the freeze sweep and a revoked hand-off token, and the grant's
//! `model_source` round trip and digest. Runs iff the Postgres DSNs are set (see tests/pg_live_tests.l);
//! every test makes its own tenants and sessions, so it is re-runnable. The one global freeze test is the
//! LAST test in the file and revokes every live model token, which only this suite creates.
@test_module
package CloudAgents.PgStoreRunModelTokensTests

import Std.Core
import Std.Environment
import Std.Testing
import Std.Uuid
import Db as LyricDb
import CloudAgents.Audit
import CloudAgents.Crypto
import CloudAgents.CredentialGrantHandlers
import CloudAgents.Db
import CloudAgents.Freeze
import CloudAgents.Handoff
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.Pg.Schema
import CloudAgents.Pg.SelfCheck
import CloudAgents.PgStore
import CloudAgents.PgStore.CredentialGrants
import CloudAgents.PgStore.Freezes
import CloudAgents.PgStore.HandoffTokens
import CloudAgents.PgStore.RunModelTokens as Store
import CloudAgents.PgStore.SecurityEvents
import CloudAgents.PgStore.Tenancy
import CloudAgents.RunModelTokens
import CloudAgents.RunnerBroker
import CloudAgents.RunnerCredentials
import CloudAgents.Scope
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
  println("SKIP: run model token tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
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

/// A statement the OWNER runs; true when the database accepted it.
func ownerOk(statement: in String): Bool {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val none: slice[String] = []
  return match conn.execute(LyricDb.sql(statement), none) {
    case Ok(_) -> true
    case Err(_) -> false
  }
}

/// A statement the SERVICE role runs, committed; the rows it changed, or -1 when the database refused it.
func svc(statement: in String, params: in slice[String]): Int {
  val u = match CloudAgents.PgStore.openUnscoped() {
    case Ok(x) -> x
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val n = match CloudAgents.PgStore.ex(u, statement, params) {
    case Ok(n) -> n
    case Err(_) -> return -1
  }
  match CloudAgents.PgStore.commit(u) {
    case Ok(_) -> ()
    case Err(_) -> return -1
  }
  return n
}

func uid(): String {
  return Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

func newUser(tag: in String): String {
  val u = "t-rmt-" + tag + "-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return u
}

val anthropicScope: slice[String] = ["ANTHROPIC_API_KEY"]

/// Mint, expecting the store to accept it; the plaintext token.
func mintTok(tenantId: in String, sessionId: in String, runSeq: in Int, userId: in String): String {
  val r = match Store.mint(tenantId, sessionId, runSeq, userId, "claude", "anthropic", anthropicScope) {
    case Ok(m) -> m
    case Err(e) -> panic("mint failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(r.refusal, "", "minted")
  assertTrue(r.token.startsWith("mrt_"), "a token")
  return r.token
}

func mintRefusal(
  tenantId: in String, sessionId: in String, runSeq: in Int, userId: in String, harness: in String, provider: in String,
  names: in slice[String]
): String {
  val r = match Store.mint(tenantId, sessionId, runSeq, userId, harness, provider, names) {
    case Ok(m) -> m
    case Err(e) -> panic("mint failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(r.token, "", "a refused mint returns no token")
  return r.refusal
}

func stateOf(token: in String): String {
  return match Store.lookup(token) {
    case Ok(Some(i)) -> i.state
    case Ok(None) -> "<none>"
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func reasonOf(token: in String): String {
  return match Store.lookup(token) {
    case Ok(Some(i)) -> i.revokedReason
    case Ok(None) -> "<none>"
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func hashOf(token: in String): String {
  return CloudAgents.RunModelTokens.hashToken(token)
}

func count(r: in Result[Int, CloudAgents.Db.DbError]): Int {
  return match r {
    case Ok(n) -> n
    case Err(e) -> panic("store call failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

// ─── The tables ──────────────────────────────────────────────────────────────
test "migrations 0026 and 0027 are recorded once, and 0028 has since become the latest" {
  if not live() {
    return
  }
  assertEqual(CloudAgents.Pg.Schema.latestVersion(), "0031_tenant_platform_mint_keys", "0031 is the latest migration")
  assertEqual(ownerScalar("SELECT count(*)::text AS v FROM public.schema_migrations WHERE version = '0026_grant_model_source'"), "1", "0026 once")
  assertEqual(ownerScalar("SELECT count(*)::text AS v FROM public.schema_migrations WHERE version = '0027_run_model_tokens'"), "1", "0027 once")
}

test "the grants table keeps INSERT and SELECT only, and model_source is a checked column defaulting to empty" {
  if not live() {
    return
  }
  assertEqual(
    ownerScalar(
      "SELECT (has_table_privilege('cloudagents_app', 'public.run_credential_grants', 'UPDATE') OR " +
        "has_table_privilege('cloudagents_app', 'public.run_credential_grants', 'DELETE') OR " +
        "has_table_privilege('cloudagents_app', 'public.run_credential_grants', 'TRUNCATE') OR " +
        "has_any_column_privilege('cloudagents_app', 'public.run_credential_grants', 'UPDATE'))::text AS v"
    ),
    "false", "the service role still cannot change or remove a grant row"
  )
  assertEqual(
    ownerScalar("SELECT (column_default || '/' || is_nullable) AS v FROM information_schema.columns WHERE table_name = 'run_credential_grants' AND column_name = 'model_source'"),
    "''::text/NO", "NOT NULL DEFAULT ''"
  )
  assertEqual(
    ownerScalar("SELECT count(*)::text AS v FROM pg_constraint WHERE conrelid = 'public.run_credential_grants'::regclass AND contype = 'c' AND pg_get_constraintdef(oid) LIKE '%model_source%'"),
    "1", "one CHECK on it"
  )
}

test "a row inserted the old way, without model_source, reads back as empty" {
  if not live() {
    return
  }
  val s = "s-" + uid()
  val digest = CloudAgents.Crypto.sha256Hex(s)
  assertTrue(
    ownerOk(
      "INSERT INTO run_credential_grants (session_id, run_seq, tenant_id, user_id, mode, repo_source, grant_digest) VALUES ('" + s +
        "', 1, 't', 'u', 'default', 'none', '" + digest + "')"
    ),
    "inserted"
  )
  assertEqual(ownerScalar("SELECT model_source AS v FROM run_credential_grants WHERE session_id = '" + s + "'"), "", "the default")
}

test "run_model_tokens: a global table, the service role reads and inserts and updates five columns only" {
  if not live() {
    return
  }
  assertEqual(
    ownerScalar("SELECT relrowsecurity::text AS v FROM pg_class WHERE oid = 'public.run_model_tokens'::regclass"),
    "false", "global like run_credential_grants and handoff_tokens: the proxy resolves a token before it knows a tenant"
  )
  assertEqual(
    ownerScalar("SELECT (has_table_privilege('cloudagents_app', 'public.run_model_tokens', 'SELECT') AND has_table_privilege('cloudagents_app', 'public.run_model_tokens', 'INSERT'))::text AS v"),
    "true", "SELECT and INSERT"
  )
  assertEqual(
    ownerScalar("SELECT (has_table_privilege('cloudagents_app', 'public.run_model_tokens', 'UPDATE') OR has_table_privilege('cloudagents_app', 'public.run_model_tokens', 'DELETE') OR has_table_privilege('cloudagents_app', 'public.run_model_tokens', 'TRUNCATE'))::text AS v"),
    "false", "no table-level UPDATE, no DELETE, no TRUNCATE"
  )
  for column in ["first_used_at", "last_used_at", "request_count", "revoked_at", "revoked_reason"] {
    assertEqual(
      ownerScalar("SELECT has_column_privilege('cloudagents_app', 'public.run_model_tokens', '" + column + "', 'UPDATE')::text AS v"),
      "true", "may update " + column
    )
  }
  for column in ["token_hash", "session_id", "run_seq", "tenant_id", "user_id", "harness", "provider", "scope", "created_at", "expires_at"] {
    assertEqual(
      ownerScalar("SELECT has_column_privilege('cloudagents_app', 'public.run_model_tokens', '" + column + "', 'UPDATE')::text AS v"),
      "false", "may not update " + column
    )
  }
  assertEqual(
    ownerScalar("SELECT count(*)::text AS v FROM pg_trigger WHERE tgrelid = 'public.run_model_tokens'::regclass AND tgname = 'run_model_tokens_guard' AND NOT tgisinternal"),
    "1", "the guard trigger"
  )
}

test "the service self-check passes on the migrated database with the new table" {
  if not live() {
    return
  }
  match CloudAgents.Pg.connectService() {
    case Ok(conn) -> {
      defer {
        conn.close()
      }
      match CloudAgents.Pg.SelfCheck.check(conn) {
        case Ok(_) -> ()
        case Err(e) -> assertTrue(false, "self-check refused: " + e)
      }
    }
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
}

func selfCheckVerdict(): String {
  return match CloudAgents.Pg.connectService() {
    case Ok(conn) -> {
      defer {
        conn.close()
      }
      match CloudAgents.Pg.SelfCheck.check(conn) {
        case Ok(_) -> "ok"
        case Err(e) -> e
      }
    }
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
}

test "the self-check refuses a service role that can widen, delete or truncate model tokens" {
  if not live() {
    return
  }
  assertTrue(ownerOk("GRANT UPDATE (expires_at) ON public.run_model_tokens TO cloudagents_app"), "grant")
  val widened = selfCheckVerdict()
  assertTrue(ownerOk("REVOKE UPDATE (expires_at) ON public.run_model_tokens FROM cloudagents_app"), "restore")
  assertTrue(widened.contains("run_model_tokens"), "refused for an identity column: " + widened)
  assertTrue(ownerOk("GRANT DELETE ON public.run_model_tokens TO cloudagents_app"), "grant delete")
  val deletable = selfCheckVerdict()
  assertTrue(ownerOk("REVOKE DELETE ON public.run_model_tokens FROM cloudagents_app"), "restore")
  assertTrue(deletable.contains("run_model_tokens"), "refused for DELETE: " + deletable)
  assertEqual(selfCheckVerdict(), "ok", "and passes again once restored")
}

// ─── Mint and lookup ─────────────────────────────────────────────────────────
test "a minted token resolves by its hash to its tenant, session, run and scope, and only the hash is stored" {
  if not live() {
    return
  }
  val u = newUser("m")
  val t = CloudAgents.Scope.personalTenantId(u)
  val s = "s-" + uid()
  val token = mintTok(t, s, 4, u)
  assertEqualInt(token.length.toInt(), 100, "mrt_ and 96 hex characters")
  val info = match Store.lookup(token) {
    case Ok(Some(i)) -> i
    case Ok(None) -> panic("a minted token is found")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(info.tenantId, t, "tenant")
  assertEqual(info.sessionId, s, "session")
  assertEqualInt(info.runSeq, 4, "run")
  assertEqual(info.userId, u, "user")
  assertEqual(info.harness, "claude", "harness")
  assertEqual(info.provider, "anthropic", "provider")
  assertEqual(info.keyNames, "[\"ANTHROPIC_API_KEY\"]", "the key names, never a value")
  assertEqual(info.state, "live", "live")
  assertEqualInt(info.requestCount, 0, "unused")
  assertFalse(info.firstUsed, "never used")
  val byHash = match Store.lookupByHash(hashOf(token)) {
    case Ok(Some(i)) -> i.sessionId
    case _ -> "<missing>"
  }
  assertEqual(byHash, s, "the proxy's own lookup, by hash")
  assertEqual(ownerScalar("SELECT token_hash AS v FROM run_model_tokens WHERE session_id = '" + s + "'"), hashOf(token), "the stored value is the hash")
  assertEqual(
    ownerScalar("SELECT (r::text LIKE '%' || '" + token + "' || '%')::text AS v FROM run_model_tokens r WHERE session_id = '" + s + "'"),
    "false", "the token is in no column of the row"
  )
  assertEqual(
    ownerScalar("SELECT (r::text LIKE '%' || substr('" + token + "', 5, 40) || '%')::text AS v FROM run_model_tokens r WHERE session_id = '" + s + "'"),
    "false", "nor is any part of it"
  )
  assertEqual(
    ownerScalar("SELECT (expires_at - created_at = interval '35 minutes')::text AS v FROM run_model_tokens WHERE session_id = '" + s + "'"),
    "true", "35 minutes"
  )
}

test "two mints give two different tokens and unknown or malformed tokens resolve to nothing" {
  if not live() {
    return
  }
  val u = newUser("two")
  val t = CloudAgents.Scope.personalTenantId(u)
  val a = mintTok(t, "s-" + uid(), 1, u)
  val b = mintTok(t, "s-" + uid(), 1, u)
  assertTrue(a != b, "distinct")
  assertEqual(stateOf("mrt_" + CloudAgents.RunModelTokens.hashToken("nope").substring(0, 64) + CloudAgents.RunModelTokens.hashToken("x").substring(0, 32)), "<none>", "a well-shaped unknown token")
  assertEqual(stateOf("mrt_short"), "<none>", "a malformed one needs no query")
  assertEqual(stateOf(""), "<none>", "empty")
  assertEqual(stateOf(CloudAgents.RunModelTokens.hashToken(a)), "<none>", "the hash is not a token")
}

test "mint refuses a wrong provider, a scope that does not fit it, and missing identifiers, writing nothing" {
  if not live() {
    return
  }
  val u = newUser("ref")
  val t = CloudAgents.Scope.personalTenantId(u)
  val s = "s-" + uid()
  assertEqual(mintRefusal(t, s, 1, u, "claude", "google", ["GEMINI_API_KEY"]), "provider_mismatch", "claude does not talk to google")
  assertEqual(mintRefusal(t, s, 1, u, "codex", "anthropic", anthropicScope), "provider_mismatch", "an unrouted harness")
  assertEqual(mintRefusal(t, s, 1, u, "claude", "anthropic", ["GEMINI_API_KEY"]), "scope_wrong_provider", "the other provider's key")
  assertEqual(mintRefusal(t, s, 1, u, "claude", "anthropic", ["GITHUB_TOKEN"]), "scope_not_storable", "github")
  assertEqual(mintRefusal(t, s, 1, u, "claude", "anthropic", []), "scope_empty", "no names")
  assertEqual(mintRefusal("", s, 1, u, "claude", "anthropic", anthropicScope), "bad_tenant", "no tenant")
  assertEqual(mintRefusal(t, "", 1, u, "claude", "anthropic", anthropicScope), "bad_session", "no session")
  assertEqual(mintRefusal(t, s, 1, "", "claude", "anthropic", anthropicScope), "bad_user", "no user")
  assertEqual(mintRefusal(t, s, -1, u, "claude", "anthropic", anthropicScope), "bad_run", "a negative run")
  assertEqual(ownerScalar("SELECT count(*)::text AS v FROM run_model_tokens WHERE session_id = '" + s + "'"), "0", "nothing was written")
  val twice: slice[String] = ["GEMINI_API_KEY", "GEMINI_API_KEY"]
  val g = match Store.mint(t, s, 2, u, "gemini", "google", twice) {
    case Ok(m) -> m
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(g.refusal, "", "gemini and a repeated name are fine")
  assertEqual(ownerScalar("SELECT scope AS v FROM run_model_tokens WHERE session_id = '" + s + "'"), "[\"GEMINI_API_KEY\"]", "de-duplicated")
}

test "expiry is judged on the database clock: an expired token reads as expired and is not a live one" {
  if not live() {
    return
  }
  val u = newUser("exp")
  val t = CloudAgents.Scope.personalTenantId(u)
  val raw = CloudAgents.RunModelTokens.assemble(uid(), uid(), uid())
  val s = "s-" + uid()
  assertTrue(
    ownerOk(
      "INSERT INTO run_model_tokens (token_hash, session_id, run_seq, tenant_id, user_id, harness, provider, scope, created_at, expires_at) VALUES ('" +
        hashOf(raw) + "', '" + s + "', 1, '" + t + "', '" + u + "', 'claude', 'anthropic', '[\"ANTHROPIC_API_KEY\"]', now() - interval '2 hours', now() - interval '1 hour')"
    ),
    "an aged row"
  )
  assertEqual(stateOf(raw), "expired", "expired")
  val live = mintTok(t, "s-" + uid(), 1, u)
  assertEqual(stateOf(live), "live", "and a fresh one is live")
  assertEqual(CloudAgents.RunModelTokens.decide(stateOf(raw), 1, true, 1), "expired", "the pure decision agrees")
  // Revoking an expired token is harmless and revoked then wins.
  assertEqualInt(count(Store.revokeForSession(t, s, "run_end")), 1, "revoked")
  assertEqual(stateOf(raw), "revoked", "revoked wins over expired")
}

// ─── Revocation ──────────────────────────────────────────────────────────────
test "revokeToken, revokeForRun and revokeForSession each revoke exactly what they name" {
  if not live() {
    return
  }
  val u = newUser("rv")
  val t = CloudAgents.Scope.personalTenantId(u)
  val s = "s-" + uid()
  val other = "s-" + uid()
  val r1 = mintTok(t, s, 1, u)
  val r2 = mintTok(t, s, 2, u)
  val o = mintTok(t, other, 1, u)
  assertEqualInt(count(Store.revokeToken(r1, "start_failed")), 1, "one token revoked by its plaintext")
  assertEqual(stateOf(r1), "revoked", "revoked")
  assertEqual(reasonOf(r1), "start_failed", "with its reason")
  assertEqual(stateOf(r2), "live", "the same session's other run is untouched")
  assertEqualInt(count(Store.revokeToken(r1, "cancel")), 0, "revoking again changes nothing")
  assertEqual(reasonOf(r1), "start_failed", "and the first reason stands")
  assertEqualInt(count(Store.revokeToken("mrt_nothing", "cancel")), 0, "a malformed token revokes nothing")
  assertEqualInt(count(Store.revokeForRun(t, s, 2, "takeover")), 1, "one run")
  assertEqual(reasonOf(r2), "takeover", "its reason")
  assertEqual(stateOf(o), "live", "another session is untouched")
  val r3 = mintTok(t, s, 3, u)
  val r4 = mintTok(t, s, 4, u)
  assertEqualInt(count(Store.revokeForSession(t, s, "run_end")), 2, "both live runs of the session, not the already revoked ones")
  assertEqual(reasonOf(r3), "run_end", "reason")
  assertEqual(reasonOf(r4), "run_end", "reason")
  assertEqual(reasonOf(r1), "start_failed", "an earlier revocation keeps its own reason")
  assertEqual(stateOf(o), "live", "the other session still lives")
}

test "revocation is confined to its tenant: the same session id and user in another tenant lose nothing" {
  if not live() {
    return
  }
  val a = newUser("ta")
  val b = newUser("tb")
  val ta = CloudAgents.Scope.personalTenantId(a)
  val tb = CloudAgents.Scope.personalTenantId(b)
  val s = "s-shared-" + uid()
  val tokA = mintTok(ta, s, 1, a)
  val tokB = mintTok(tb, s, 1, a)
  assertEqualInt(count(Store.revokeForSession(ta, s, "run_end")), 1, "only tenant A's")
  assertEqual(stateOf(tokA), "revoked", "A revoked")
  assertEqual(stateOf(tokB), "live", "B unaffected")
  assertEqualInt(count(Store.revokeForRun(ta, s, 1, "run_end")), 0, "A's run is already revoked")
  assertEqualInt(count(Store.revokeForUser(ta, a, "freeze")), 0, "the user in A has nothing live")
  assertEqual(stateOf(tokB), "live", "still")
  assertEqualInt(count(Store.revokeForUser(tb, a, "freeze")), 1, "the user in B")
  assertEqual(stateOf(tokB), "revoked", "now B")
}

test "revokeForTenant revokes every live token of the tenant and no one else's, with an unknown reason recorded as such" {
  if not live() {
    return
  }
  val a = newUser("fa")
  val b = newUser("fb")
  val ta = CloudAgents.Scope.personalTenantId(a)
  val tb = CloudAgents.Scope.personalTenantId(b)
  val a1 = mintTok(ta, "s-" + uid(), 1, a)
  val a2 = mintTok(ta, "s-" + uid(), 1, a)
  val b1 = mintTok(tb, "s-" + uid(), 1, b)
  assertEqualInt(count(Store.revokeForTenant(ta, "no such reason")), 2, "both of A's")
  assertEqual(reasonOf(a1), "unknown", "an unrecognised reason is still recorded, as unknown")
  assertEqual(reasonOf(a2), "unknown", "for both")
  assertEqual(stateOf(b1), "live", "B untouched")
}

test "freeze scopes: tenant, user (in one tenant or all) and the sweep through invalidateTokensInScope" {
  if not live() {
    return
  }
  val a = newUser("sa")
  val b = newUser("sb")
  val ta = CloudAgents.Scope.personalTenantId(a)
  val tb = CloudAgents.Scope.personalTenantId(b)
  val a1 = mintTok(ta, "s-" + uid(), 1, a)
  val a2 = mintTok(ta, "s-" + uid(), 1, a)
  val b1 = mintTok(tb, "s-" + uid(), 1, b)
  val bInA = mintTok(ta, "s-" + uid(), 1, b)
  val sweep = match CloudAgents.PgStore.Freezes.invalidateTokensInScope(CloudAgents.Freeze.FreezeKey(kind = "tenant", tenantId = ta, userId = "")) {
    case Ok(n) -> n
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(sweep, 0, "the sweep still reports sessions that had a callback token, and these had none")
  assertEqual(stateOf(a1), "revoked", "tenant A's token")
  assertEqual(reasonOf(a1), "freeze", "reason freeze")
  assertEqual(stateOf(a2), "revoked", "and its other")
  assertEqual(stateOf(bInA), "revoked", "another user's token in tenant A")
  assertEqual(stateOf(b1), "live", "tenant B is untouched")
  val b2 = mintTok(tb, "s-" + uid(), 1, b)
  val b3 = mintTok(ta, "s-" + uid(), 1, b)
  match CloudAgents.PgStore.Freezes.invalidateTokensInScope(CloudAgents.Freeze.FreezeKey(kind = "user", tenantId = "", userId = b)) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(stateOf(b1), "revoked", "a user freeze with no tenant reaches the user's tokens in every tenant")
  assertEqual(stateOf(b2), "revoked", "including a new one")
  assertEqual(stateOf(b3), "revoked", "in either tenant")
  val a3 = mintTok(ta, "s-" + uid(), 1, a)
  val b4 = mintTok(tb, "s-" + uid(), 1, b)
  match CloudAgents.PgStore.Freezes.invalidateTokensInScope(CloudAgents.Freeze.FreezeKey(kind = "user", tenantId = tb, userId = b)) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(stateOf(b4), "revoked", "a user freeze naming a tenant reaches the user's tokens in it")
  assertEqual(stateOf(a3), "live", "and other users' tokens survive")
}

// ─── The trigger and the privileges ──────────────────────────────────────────
test "the service role cannot change identity, scope or expiry, delete, or truncate" {
  if not live() {
    return
  }
  val u = newUser("priv")
  val t = CloudAgents.Scope.personalTenantId(u)
  val token = mintTok(t, "s-" + uid(), 1, u)
  val h: slice[String] = [hashOf(token)]
  assertEqualInt(svc("UPDATE run_model_tokens SET session_id = 'x' WHERE token_hash = @p0", h), -1, "session_id")
  assertEqualInt(svc("UPDATE run_model_tokens SET tenant_id = 'x' WHERE token_hash = @p0", h), -1, "tenant_id")
  assertEqualInt(svc("UPDATE run_model_tokens SET run_seq = 9 WHERE token_hash = @p0", h), -1, "run_seq")
  assertEqualInt(svc("UPDATE run_model_tokens SET user_id = 'x' WHERE token_hash = @p0", h), -1, "user_id")
  assertEqualInt(svc("UPDATE run_model_tokens SET provider = 'google' WHERE token_hash = @p0", h), -1, "provider")
  assertEqualInt(svc("UPDATE run_model_tokens SET scope = '[\"GEMINI_API_KEY\"]' WHERE token_hash = @p0", h), -1, "scope")
  assertEqualInt(svc("UPDATE run_model_tokens SET expires_at = now() + interval '1 day' WHERE token_hash = @p0", h), -1, "expires_at")
  assertEqualInt(svc("UPDATE run_model_tokens SET token_hash = 'x' WHERE token_hash = @p0", h), -1, "token_hash")
  assertEqualInt(svc("DELETE FROM run_model_tokens WHERE token_hash = @p0", h), -1, "no DELETE")
  assertEqualInt(svc("TRUNCATE run_model_tokens", []), -1, "no TRUNCATE")
  assertEqual(stateOf(token), "live", "the row is as it was")
}

test "the trigger lets a counter go up by one, sets first use once, and never clears last use" {
  if not live() {
    return
  }
  val u = newUser("trg")
  val t = CloudAgents.Scope.personalTenantId(u)
  val token = mintTok(t, "s-" + uid(), 1, u)
  val h: slice[String] = [hashOf(token)]
  assertEqualInt(svc("UPDATE run_model_tokens SET request_count = request_count + 1 WHERE token_hash = @p0", h), 1, "one request")
  assertEqualInt(svc("UPDATE run_model_tokens SET request_count = request_count + 1 WHERE token_hash = @p0", h), 1, "another")
  assertEqualInt(svc("UPDATE run_model_tokens SET request_count = request_count + 2 WHERE token_hash = @p0", h), -1, "not by two")
  assertEqualInt(svc("UPDATE run_model_tokens SET request_count = 0 WHERE token_hash = @p0", h), -1, "never down")
  assertEqualInt(svc("UPDATE run_model_tokens SET request_count = request_count WHERE token_hash = @p0", h), 1, "or unchanged")
  assertEqualInt(svc("UPDATE run_model_tokens SET first_used_at = now(), last_used_at = now() WHERE token_hash = @p0", h), 1, "first use")
  assertEqualInt(svc("UPDATE run_model_tokens SET first_used_at = now() WHERE token_hash = @p0", h), -1, "the first use is set once")
  assertEqualInt(svc("UPDATE run_model_tokens SET first_used_at = NULL WHERE token_hash = @p0", h), -1, "not cleared")
  assertEqualInt(svc("UPDATE run_model_tokens SET last_used_at = now() WHERE token_hash = @p0", h), 1, "last use moves")
  assertEqualInt(svc("UPDATE run_model_tokens SET last_used_at = NULL WHERE token_hash = @p0", h), -1, "last use is never cleared")
  val info = match Store.lookup(token) {
    case Ok(Some(i)) -> i
    case _ -> panic("the token exists")
  }
  assertEqualInt(info.requestCount, 2, "two requests counted")
  assertTrue(info.firstUsed, "first use recorded")
}

test "a revocation is final: its time is the database clock, its reason stays, and nothing about the row changes after" {
  if not live() {
    return
  }
  val u = newUser("fin")
  val t = CloudAgents.Scope.personalTenantId(u)
  val token = mintTok(t, "s-" + uid(), 1, u)
  val h: slice[String] = [hashOf(token)]
  assertEqualInt(svc("UPDATE run_model_tokens SET revoked_reason = 'cancel' WHERE token_hash = @p0", h), -1, "a reason without a time")
  assertEqualInt(svc("UPDATE run_model_tokens SET revoked_at = now() WHERE token_hash = @p0", h), -1, "a time without a reason")
  assertEqualInt(svc("UPDATE run_model_tokens SET revoked_at = now(), revoked_reason = 'Not A Reason!' WHERE token_hash = @p0", h), -1, "a reason of the wrong shape")
  assertEqualInt(svc("UPDATE run_model_tokens SET revoked_at = '2000-01-01', revoked_reason = 'cancel' WHERE token_hash = @p0", h), 1, "a revoke that names a past time")
  assertEqual(
    ownerScalar("SELECT (revoked_at > now() - interval '1 minute')::text AS v FROM run_model_tokens WHERE token_hash = '" + hashOf(token) + "'"),
    "true", "is recorded at the database's now, not the caller's"
  )
  assertEqualInt(svc("UPDATE run_model_tokens SET revoked_reason = 'run_end' WHERE token_hash = @p0", h), -1, "the reason cannot change")
  assertEqualInt(svc("UPDATE run_model_tokens SET revoked_at = NULL, revoked_reason = '' WHERE token_hash = @p0", h), -1, "a revocation cannot be undone")
  assertEqualInt(svc("UPDATE run_model_tokens SET request_count = request_count + 1 WHERE token_hash = @p0", h), -1, "a revoked token counts no more requests")
  assertEqualInt(svc("UPDATE run_model_tokens SET last_used_at = now() WHERE token_hash = @p0", h), -1, "nor records use")
  assertEqualInt(svc("UPDATE run_model_tokens SET request_count = request_count WHERE token_hash = @p0", h), 1, "a no-op write is not a change")
  assertEqual(reasonOf(token), "cancel", "the reason stands")
  assertEqual(stateOf(token), "revoked", "and the state")
}

test "even the owner role cannot rewrite a minted token, and the table refuses rows that are not tokens" {
  if not live() {
    return
  }
  val u = newUser("own")
  val t = CloudAgents.Scope.personalTenantId(u)
  val s = "s-" + uid()
  val token = mintTok(t, s, 1, u)
  assertFalse(ownerOk("UPDATE run_model_tokens SET session_id = 'x' WHERE token_hash = '" + hashOf(token) + "'"), "the trigger refuses the owner too")
  assertFalse(ownerOk("UPDATE run_model_tokens SET expires_at = now() + interval '9 days' WHERE token_hash = '" + hashOf(token) + "'"), "expiry too")
  val base = "INSERT INTO run_model_tokens (token_hash, session_id, run_seq, tenant_id, user_id, harness, provider, scope"
  val h64 = CloudAgents.Crypto.sha256Hex("row-" + uid())
  assertFalse(ownerOk(base + ") VALUES ('short', 's', 1, 't', 'u', 'claude', 'anthropic', '[\"A\"]')"), "a token hash must be 64 characters")
  assertFalse(ownerOk(base + ") VALUES ('" + h64 + "', 's', 1, 't', 'u', 'claude', 'openai', '[\"A\"]')"), "a provider the proxy routes")
  assertFalse(ownerOk(base + ") VALUES ('" + h64 + "', 's', 1, 't', 'u', 'claude', 'anthropic', '[]')"), "an empty scope")
  assertFalse(ownerOk(base + ") VALUES ('" + h64 + "', 's', -1, 't', 'u', 'claude', 'anthropic', '[\"A\"]')"), "a negative run")
  assertFalse(ownerOk(base + ") VALUES ('" + h64 + "', '', 1, 't', 'u', 'claude', 'anthropic', '[\"A\"]')"), "an empty session")
  assertFalse(ownerOk(base + ", expires_at) VALUES ('" + h64 + "', 's', 1, 't', 'u', 'claude', 'anthropic', '[\"A\"]', now() - interval '1 hour')"), "expiry must be after creation")
  assertTrue(ownerOk(base + ") VALUES ('" + h64 + "', 's', 1, 't', 'u', 'claude', 'anthropic', '[\"A\"]')") == false, "no expiry given is refused too: it is NOT NULL")
}

// ─── The hooks ───────────────────────────────────────────────────────────────
func addSession(sc: in CloudAgents.Pg.TenantScope, id: in String): Unit {
  val s = makeAgentSession(
    sessionId = id, repoUrl = "https://github.com/acme/" + id, branch = "main", containerId = "",
    harness = "claude", model = "m1", nativeSessionId = id
  )
  match CloudAgents.SessionStore.addSession(s, sc) {
    case Ok(_) -> ()
    case Err(e) -> panic("addSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func beginRun(sc: in CloudAgents.Pg.TenantScope, id: in String): Int {
  match CloudAgents.SessionStore.tryBeginRun(id, sc) {
    case Ok(true) -> ()
    case _ -> panic("could not claim " + id)
  }
  return match CloudAgents.SessionStore.currentRunSeq(id, sc) {
    case Ok(Some(n)) -> n
    case _ -> panic("no run seq")
  }
}

test "the end of a run revokes the run's model token and nobody else's" {
  if not live() {
    return
  }
  val u = newUser("end")
  val sc = CloudAgents.Pg.personalScope(u)
  val s = "s-end-" + uid()
  val other = "s-other-" + uid()
  addSession(sc, s)
  addSession(sc, other)
  val run = beginRun(sc, s)
  val otherRun = beginRun(sc, other)
  val mine = mintTok(sc.tenantId, s, run, u)
  val theirs = mintTok(sc.tenantId, other, otherRun, u)
  match CloudAgents.SessionStore.endRun(s, sc) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(stateOf(mine), "revoked", "the run's token dies with it")
  assertEqual(reasonOf(mine), "run_end", "reason run_end")
  assertEqual(stateOf(theirs), "live", "another session's run is untouched")
}

test "a late endRun from an instance that no longer owns the run revokes nothing" {
  if not live() {
    return
  }
  val u = newUser("late")
  val sc = CloudAgents.Pg.personalScope(u)
  val s = "s-late-" + uid()
  addSession(sc, s)
  val run = beginRun(sc, s)
  val token = mintTok(sc.tenantId, s, run, u)
  val swept: slice[String] = [s]
  val u1 = match CloudAgents.PgStore.open(sc) {
    case Ok(x) -> x
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.ex(u1, "UPDATE sessions SET run_instance = 'sweeper-x' WHERE id = @p0", swept) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.commit(u1) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  CloudAgents.PgStore.release(u1)
  match CloudAgents.SessionStore.endRun(s, sc) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(stateOf(token), "live", "the run was taken over, not ended by this instance, so nothing changed")
}

test "a run taken over by the sweep loses its model token as it loses its callback token" {
  if not live() {
    return
  }
  val u = newUser("take")
  val sc = CloudAgents.Pg.personalScope(u)
  val s = "s-take-" + uid()
  addSession(sc, s)
  val run = beginRun(sc, s)
  val token = mintTok(sc.tenantId, s, run, u)
  val u1 = match CloudAgents.PgStore.open(sc) {
    case Ok(x) -> x
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val ids: slice[String] = [s]
  match CloudAgents.PgStore.ex(u1, "UPDATE sessions SET run_instance = 'sweeper-y' WHERE id = @p0", ids) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.commit(u1) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  CloudAgents.PgStore.release(u1)
  val stranded = CloudAgents.SessionStore.StrandedRun(
    tenantScope = sc, sessionId = s, containerId = "", previousInstance = "gone", sweeper = "sweeper-y"
  )
  match CloudAgents.SessionStore.releaseStrandedRun(stranded) {
    case Ok(freed) -> assertTrue(freed, "the sweep frees the run")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(stateOf(token), "revoked", "revoked")
  assertEqual(reasonOf(token), "takeover", "reason takeover")
}

test "the retry-safe revoke ends the tokens of runs that are over and never a newer run's (#1465)" {
  if not live() {
    return
  }
  val u = newUser("stale")
  val sc = CloudAgents.Pg.personalScope(u)
  val s = "s-stale-" + uid()
  addSession(sc, s)
  val run1 = beginRun(sc, s)
  val first = mintTok(sc.tenantId, s, run1, u)
  match CloudAgents.SessionStore.endRun(s, sc) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(stateOf(first), "revoked", "run 1's token is revoked by endRun")
  // The next run starts and mints its token. A token of run 1 that is still live (the revoke that should have ended it
  // failed) is minted by hand here.
  val run2 = beginRun(sc, s)
  assertTrue(run2 > run1, "a later run")
  val leftover = mintTok(sc.tenantId, s, run1, u)
  val second = mintTok(sc.tenantId, s, run2, u)
  assertEqualInt(count(Store.revokeEndedRunsOfSession(sc, s, "run_end")), 1, "exactly the run-1 leftover")
  assertEqual(stateOf(leftover), "revoked", "the stale token is revoked")
  assertEqual(reasonOf(leftover), "run_end", "with the reason given")
  assertEqual(stateOf(second), "live", "the running run's token is untouched")
  assertEqualInt(count(Store.revokeEndedRunsOfSession(sc, s, "run_end")), 0, "and repeating it changes nothing")
  // A repeated endRun that does end the (new) run revokes it, as the first call would have.
  match CloudAgents.SessionStore.endRun(s, sc) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(stateOf(second), "revoked", "the ended run's token goes with it")
}

test "the retry-safe revoke revokes nothing for a session its scope cannot see" {
  if not live() {
    return
  }
  val u = newUser("seen")
  val sc = CloudAgents.Pg.personalScope(u)
  val s = "s-seen-" + uid()
  addSession(sc, s)
  val run = beginRun(sc, s)
  val token = mintTok(sc.tenantId, s, run, u)
  val stranger = CloudAgents.Pg.personalScope(newUser("stranger"))
  assertEqualInt(count(Store.revokeEndedRunsOfSession(stranger, s, "run_end")), 0, "another tenant's scope")
  val sameTenantOtherUser = CloudAgents.Scope.TenantScope(tenantId = sc.tenantId, userId = "someone-else-" + uid())
  assertEqualInt(count(Store.revokeEndedRunsOfSession(sameTenantOtherUser, s, "run_end")), 0, "another user of the tenant")
  assertEqual(stateOf(token), "live", "an invisible session never reads as not running")
}

test "a repeated sweep release revokes the model token a first, failed revoke left live (#1465)" {
  if not live() {
    return
  }
  val u = newUser("retry")
  val sc = CloudAgents.Pg.personalScope(u)
  val s = "s-retry-" + uid()
  addSession(sc, s)
  val run = beginRun(sc, s)
  val u1 = match CloudAgents.PgStore.open(sc) {
    case Ok(x) -> x
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val ids: slice[String] = [s]
  match CloudAgents.PgStore.ex(u1, "UPDATE sessions SET run_instance = 'sweeper-z' WHERE id = @p0", ids) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.commit(u1) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  CloudAgents.PgStore.release(u1)
  val stranded = CloudAgents.SessionStore.StrandedRun(
    tenantScope = sc, sessionId = s, containerId = "", previousInstance = "gone", sweeper = "sweeper-z"
  )
  match CloudAgents.SessionStore.releaseStrandedRun(stranded) {
    case Ok(freed) -> assertTrue(freed, "the sweep frees the run")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  // The revoke in that call "failed": a token of the ended run is live again (minted by hand).
  val left = mintTok(sc.tenantId, s, run, u)
  match CloudAgents.SessionStore.releaseStrandedRun(stranded) {
    case Ok(freed) -> assertFalse(freed, "the second call changes no session row")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(stateOf(left), "revoked", "but it still revokes the leftover token")
  assertEqual(reasonOf(left), "takeover", "with the takeover reason")
}

test "revoking a hand-off token revokes every live model token of its sessions and no other token's" {
  if not live() {
    return
  }
  val u = newUser("ho")
  val t = CloudAgents.Scope.personalTenantId(u)
  val made = match CloudAgents.PgStore.HandoffTokens.createHandoffToken(t, u, "rangefinder", 30, 50) {
    case Ok(HandoffCreated(c)) -> c
    case Ok(_) -> panic("cap reached")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val second = match CloudAgents.PgStore.HandoffTokens.createHandoffToken(t, u, "other", 30, 50) {
    case Ok(HandoffCreated(c)) -> c
    case Ok(_) -> panic("cap reached")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val owner = CloudAgents.Handoff.userIdFor(made.info.id)
  val mine1 = mintTok(t, "s-" + uid(), 1, owner)
  val mine2 = mintTok(t, "s-" + uid(), 3, owner)
  val sibling = mintTok(t, "s-" + uid(), 1, CloudAgents.Handoff.userIdFor(second.info.id))
  val ordinary = mintTok(t, "s-" + uid(), 1, u)
  val revoked = match CloudAgents.PgStore.HandoffTokens.revokeHandoffToken(t, made.info.id) {
    case Ok(b) -> b
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(revoked, "the hand-off token was revoked")
  assertEqual(stateOf(mine1), "revoked", "its first run")
  assertEqual(stateOf(mine2), "revoked", "its second")
  assertEqual(reasonOf(mine1), "handoff_revoked", "reason handoff_revoked")
  assertEqual(stateOf(sibling), "live", "another hand-off token's run")
  assertEqual(stateOf(ordinary), "live", "an ordinary user's run")
  val again = match CloudAgents.PgStore.HandoffTokens.revokeHandoffToken(t, made.info.id) {
    case Ok(b) -> b
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(again, "revoking twice is still fine")
  val none = match CloudAgents.PgStore.HandoffTokens.revokeHandoffToken(t, "no-such-token") {
    case Ok(b) -> b
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertFalse(none, "an unknown token revokes nothing")
}

// ─── The grant's model_source ────────────────────────────────────────────────
func modelGrant(sessionId: in String, runSeq: in Int, tenantId: in String, userId: in String, source: in String): CloudAgents.RunnerCredentials.GrantRecord {
  val none: slice[String] = []
  return CloudAgents.RunnerCredentials.GrantRecord(
    sessionId = sessionId, runSeq = runSeq, tenantId = tenantId, userId = userId, harness = "claude", mode = "default",
    credentialNames = anthropicScope, repoSource = "none", appRepos = none, appPermissions = "", appTokenExpiresAt = "",
    installationId = "", appFallback = "", modelSource = source
  )
}

func listed(sessionId: in String, tenantId: in String): slice[CloudAgents.PgStore.CredentialGrants.StoredGrant] {
  return match CloudAgents.PgStore.CredentialGrants.listForSession(sessionId, tenantId) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

test "a grant's model_source round trips, joins the digest only when set, and an old record digests as it did" {
  if not live() {
    return
  }
  val u = newUser("gr")
  val t = CloudAgents.Scope.personalTenantId(u)
  val s = "s-" + uid()
  val proxied = modelGrant(s, 1, t, u, "org_proxy")
  val plain = modelGrant(s, 2, t, u, "")
  match CloudAgents.PgStore.CredentialGrants.record(proxied) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.CredentialGrants.record(plain) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val rows = listed(s, t)
  assertEqualInt(rows.length.toInt(), 2, "two rows")
  assertEqual(rows[0].modelSource, "org_proxy", "the proxied run")
  assertEqual(rows[1].modelSource, "", "the ordinary run")
  assertEqual(rows[0].credentialNames, "[\"ANTHROPIC_API_KEY\"]", "the scope, as names")
  assertEqual(rows[0].grantDigest, grantDigest(proxied), "the stored digest is the canonical record's")
  assertEqual(rows[1].grantDigest, grantDigest(plain), "and the ordinary one's")
  assertTrue(canonicalGrantJson(proxied).contains(",\"modelSource\":\"org_proxy\"}"), "the source is in the digested record when set")
  assertFalse(canonicalGrantJson(plain).contains("modelSource"), "and absent when empty")
  // The record as it was before the field existed, written out by hand.
  val oldForm = "{\"sessionId\":\"" + s + "\",\"runSeq\":2,\"tenantId\":\"" + t + "\",\"userId\":\"" + u +
    "\",\"harness\":\"claude\",\"mode\":\"default\",\"credentialNames\":[\"ANTHROPIC_API_KEY\"],\"repoSource\":\"none\"," +
    "\"appRepos\":[],\"appPermissions\":\"\",\"appTokenExpiresAt\":\"\",\"installationId\":\"\",\"appFallback\":\"\"}"
  assertEqual(canonicalGrantJson(plain), oldForm, "an ordinary record is byte for byte the old one")
  assertEqual(grantDigest(plain), CloudAgents.Crypto.sha256Hex(oldForm), "so every existing row's digest recomputes unchanged")
  assertTrue(grantDigest(proxied) != grantDigest(plain), "a proxied run's digest differs")
  val body = CloudAgents.CredentialGrantHandlers.grantsJson(rows)
  assertTrue(body.contains("\"modelSource\":\"org_proxy\""), "the endpoint shows it: " + body)
  assertTrue(body.contains("\"modelSource\":\"\""), "and an empty one for an ordinary run: " + body)
}

test "a model_source outside the list is refused by the database and the run would not start" {
  if not live() {
    return
  }
  val u = newUser("bad")
  val t = CloudAgents.Scope.personalTenantId(u)
  val s = "s-" + uid()
  var refused = false
  match CloudAgents.PgStore.CredentialGrants.record(modelGrant(s, 1, t, u, "vault")) {
    case Ok(_) -> {
      refused = false
    }
    case Err(_) -> {
      refused = true
    }
  }
  assertTrue(refused, "only '' and org_proxy are accepted")
  assertEqualInt(listed(s, t).length.toInt(), 0, "nothing was written")
}

func eventTargets(actor: in String, session: in String): String {
  var acc = ""
  match CloudAgents.PgStore.SecurityEvents.listEvents(
    VisOperator(tenantFilter = ""),
    EventFilter(action = "runner_credentials", outcome = "", actor = actor, before = "", limit = 20)
  ) {
    case Ok(evs) -> {
      for e in evs {
        if e.target.contains(session) {
          acc = acc + e.target + "|"
        }
      }
    }
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  return acc
}

test "recordRunGrantFrom with org_proxy stores the source and tells the audit trail, and recordRunGrant is unchanged" {
  if not live() {
    return
  }
  val u = newUser("evt")
  val t = CloudAgents.Scope.personalTenantId(u)
  val viaProxy = "s-proxy-" + uid()
  val ordinary = "s-plain-" + uid()
  val names: slice[String] = ["ANTHROPIC_API_KEY"]
  match recordRunGrantFrom(viaProxy, 1, t, u, "claude", "default", names, NoRepoCredential, "org_proxy") {
    case Ok(_) -> ()
    case Err(m) -> panic(m)
  }
  match recordRunGrant(ordinary, 1, t, u, "claude", "default", names, NoRepoCredential) {
    case Ok(_) -> ()
    case Err(m) -> panic(m)
  }
  assertEqual(listed(viaProxy, t)[0].modelSource, "org_proxy", "the row")
  assertEqual(listed(ordinary, t)[0].modelSource, "", "the ordinary row")
  val a = eventTargets(u, viaProxy)
  assertTrue(a.contains(";model:org_proxy"), "the event names the source: " + a)
  assertTrue(a.contains("names:ANTHROPIC_API_KEY"), "and the scope names: " + a)
  val b = eventTargets(u, ordinary)
  assertFalse(b.contains(";model:"), "an ordinary run's event is unchanged: " + b)
}

// ─── The global freeze: last, because it revokes every live model token ──────
test "a global freeze sweep revokes every live model token" {
  if not live() {
    return
  }
  val a = newUser("ga")
  val b = newUser("gb")
  val x = mintTok(CloudAgents.Scope.personalTenantId(a), "s-" + uid(), 1, a)
  val y = mintTok(CloudAgents.Scope.personalTenantId(b), "s-" + uid(), 1, b)
  match CloudAgents.PgStore.Freezes.invalidateTokensInScope(CloudAgents.Freeze.FreezeKey(kind = "global", tenantId = "", userId = "")) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(stateOf(x), "revoked", "tenant A")
  assertEqual(stateOf(y), "revoked", "tenant B")
  assertEqual(reasonOf(x), "freeze", "reason freeze")
}
