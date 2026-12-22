//! Live-Postgres tests for the caps on runs that use an organisation's model key (docs/org-model-credentials.md
//! sections 2.7 and 2.11.8, migration 0028): the counting queries over `run_credential_grants` (base rows with
//! `model_source = 'org_proxy'` only, the 24-hour window on the database clock, per token and per organisation,
//! tenant isolation), the 199/200/201 boundaries through `checkRunCapsWith`, the atomic per-run request counter
//! (`takeRequestSlot`: exact under parallel callers, never past the cap) and the one-shot `claimFirstUse`, plus
//! the 0028 guard trigger that makes `first_used_at` and `last_used_at` the database's clock (#1464). Runs iff the
//! Postgres DSNs are set (see tests/pg_live_tests.l); every test makes its own tenants, so it is re-runnable.
@test_module
package CloudAgents.PgStoreModelCapsTests

import Std.Core
import Std.Environment
import Std.Task
import Std.Testing
import Std.Uuid
import Db as LyricDb
import CloudAgents.Db
import CloudAgents.Handoff
import CloudAgents.ModelCaps
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.Pg.Schema
import CloudAgents.PgStore
import CloudAgents.PgStore.ModelCaps as Caps
import CloudAgents.PgStore.RunModelTokens as Tokens
import CloudAgents.RunModelTokens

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
  println("SKIP: model caps tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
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

/// A statement the OWNER runs; panics when the database refuses it.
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

func digest(): String {
  return "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
}

/// `n` grant rows for one tenant and user, `age` old (an interval literal such as '1 hour'), of the given
/// repo source and model source, written by the owner (the service role only inserts, with the database's now).
func seed(tenant: in String, user: in String, n: in Int, repoSource: in String, modelSource: in String, age: in String): Unit {
  ownerSql(
    "INSERT INTO public.run_credential_grants (occurred_at, session_id, run_seq, tenant_id, user_id, mode, repo_source, grant_digest, model_source) " +
      "SELECT now() - interval '" + age + "', 's-' || g || '-' || md5(random()::text), g, '" + tenant + "', '" + user +
      "', 'default', '" + repoSource + "', '" + digest() + "', '" + modelSource + "' FROM generate_series(1, " + toString(n) + ") g"
  )
}

func seedRuns(tenant: in String, user: in String, n: in Int, age: in String): Unit {
  seed(tenant, user, n, "vault", "org_proxy", age)
}

func tenantId(): String {
  return "t-caps-" + uid()
}

func tokenUser(): String {
  return CloudAgents.Handoff.userIdFor(uid())
}

func intOf(r: in Result[Int, CloudAgents.Db.DbError]): Int {
  return match r {
    case Ok(n) -> n
    case Err(e) -> panic("store call failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func verdictOf(tenant: in String, user: in String, includesRun: in Bool, tokenCap: in Int, orgCap: in Int): String {
  return match Caps.checkRunCapsWith(tenant, user, includesRun, tokenCap, orgCap) {
    case Ok(c) -> c.verdict
    case Err(e) -> panic("check failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

val anthropicScope: slice[String] = ["ANTHROPIC_API_KEY"]

func mintTok(tenant: in String, session: in String, user: in String): String {
  val r = match Tokens.mint(tenant, session, 1, user, "claude", "anthropic", anthropicScope) {
    case Ok(m) -> m
    case Err(e) -> panic("mint failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(r.refusal, "", "minted")
  return r.token
}

func slot(token: in String, cap: in Int): Caps.SlotResult {
  return match Caps.takeRequestSlot(token, cap) {
    case Ok(r) -> r
    case Err(e) -> panic("takeRequestSlot failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func requestCountOf(token: in String): Int {
  return match Tokens.lookup(token) {
    case Ok(Some(i)) -> i.requestCount
    case _ -> panic("the token exists")
  }
}

func firstUseClaim(token: in String): Bool {
  return match Caps.claimFirstUse(token) {
    case Ok(b) -> b
    case Err(e) -> panic("claimFirstUse failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

// ─── The migration ───────────────────────────────────────────────────────────
func migrationText(version: in String): String {
  var acc = ""
  for m in CloudAgents.Pg.Schema.migrations() {
    if m.version == version {
      for stmt in m.statements {
        acc = acc + stmt + "\n"
      }
    }
  }
  return acc
}

test "the run_model_tokens guard function of 0027 and 0028 differ only by the database-clock clauses (#1468)" {
  val v27 = CloudAgents.Pg.Schema.runModelTokenGuardFn("CREATE", false)
  val v28 = CloudAgents.Pg.Schema.runModelTokenGuardFn("CREATE OR REPLACE", true)
  val clock = CloudAgents.Pg.Schema.runModelTokenGuardClockClauses()
  assertTrue(clock.length.toInt() > 100, "the clock clauses are the real text")
  assertTrue(v28.contains(clock), "0028 holds the clock clauses")
  assertFalse(v27.contains(clock), "0027 holds none of them")
  assertFalse(v27.contains("first_used_at := pg_catalog.now()"), "0027 never stamped first_used_at")
  // Strip the one difference from 0028 and it must be 0027 exactly: the shared part cannot drift.
  val stripped = v28.replace(clock, "").replace("CREATE OR REPLACE FUNCTION", "CREATE FUNCTION")
  assertEqual(stripped, v27, "0028 minus the clock clauses is 0027")
  // And the shipped migrations carry exactly these two variants (a migration that has run is never edited).
  assertTrue(migrationText("0027_run_model_tokens").contains(v27), "0027 creates the function without the clock")
  assertTrue(migrationText("0028_model_caps").contains(v28), "0028 replaces it with the clock")
  assertFalse(migrationText("0027_run_model_tokens").contains(clock), "0027's text has no clock clauses")
}

test "no migration builds an index CONCURRENTLY: the runner applies each migration in one transaction (#1468)" {
  for m in CloudAgents.Pg.Schema.migrations() {
    assertFalse(migrationText(m.version).contains("CONCURRENTLY"), m.version + " must not use CONCURRENTLY: Postgres refuses it inside the migrator's transaction")
  }
}

test "migration 0028 is recorded once, 0030 has since become the latest; its two partial indexes exist" {
  if not live() {
    return
  }
  assertEqual(CloudAgents.Pg.Schema.latestVersion(), "0031_tenant_platform_mint_keys", "0031 is the latest migration")
  assertEqual(ownerScalar("SELECT count(*)::text AS v FROM public.schema_migrations WHERE version = '0028_model_caps'"), "1", "0028 once")
  for name in ["run_credential_grants_org_proxy_user", "run_credential_grants_org_proxy_tenant"] {
    assertEqual(
      ownerScalar("SELECT count(*)::text AS v FROM pg_indexes WHERE schemaname = 'public' AND indexname = '" + name + "' AND indexdef LIKE '%org_proxy%'"),
      "1",
      name + " exists and is partial on org_proxy"
    )
  }
}

test "the grants table stays INSERT and SELECT only for the service role" {
  if not live() {
    return
  }
  assertEqual(
    ownerScalar(
      "SELECT (has_table_privilege('cloudagents_app', 'public.run_credential_grants', 'UPDATE') OR " +
        "has_table_privilege('cloudagents_app', 'public.run_credential_grants', 'DELETE'))::text AS v"
    ),
    "false",
    "no update or delete"
  )
}

// ─── Counting ────────────────────────────────────────────────────────────────
test "only base rows with model_source org_proxy are counted: renewal, push, request_secret and ordinary rows are not" {
  if not live() {
    return
  }
  val t = tenantId()
  val u = tokenUser()
  seed(t, u, 3, "vault", "org_proxy", "1 minute")
  seed(t, u, 2, "app_token", "org_proxy", "1 minute")
  seed(t, u, 1, "none", "org_proxy", "1 minute")
  seed(t, u, 5, "app_token_renewal", "org_proxy", "1 minute")
  seed(t, u, 4, "handoff_push", "org_proxy", "1 minute")
  seed(t, u, 2, "request_secret", "org_proxy", "1 minute")
  seed(t, u, 7, "vault", "", "1 minute")
  assertEqualInt(intOf(Caps.countRunsForUser(t, u)), 6, "six base org_proxy rows for the token")
  assertEqualInt(intOf(Caps.countRunsForTenant(t)), 6, "and six for the organisation")
}

test "the window is 24 hours on the database clock and a run ages out of it" {
  if not live() {
    return
  }
  val t = tenantId()
  val u = tokenUser()
  seedRuns(t, u, 4, "23 hours 59 minutes")
  seedRuns(t, u, 9, "24 hours 1 minute")
  seedRuns(t, u, 9, "3 days")
  assertEqualInt(intOf(Caps.countRunsForUser(t, u)), 4, "only the last 24 hours")
  assertEqualInt(intOf(Caps.countRunsForTenant(t)), 4, "for the organisation too")
  assertEqualInt(intOf(Caps.countRunsForUserWithin(t, u, 72)), 13, "a wider window sees more")
  assertEqualInt(intOf(Caps.countRunsForUserWithin(t, u, 1)), 0, "a narrower one sees none")
}

test "rollover: a token over its cap is allowed again once its runs are more than 24 hours old" {
  if not live() {
    return
  }
  val t = tenantId()
  val u = tokenUser()
  seedRuns(t, u, 200, "25 hours")
  assertEqual(verdictOf(t, u, false, 200, 500), "", "200 runs older than a day do not count")
  // The same rows, now inside the window (the owner moves them; the service role cannot).
  ownerSql("UPDATE public.run_credential_grants SET occurred_at = now() - interval '1 hour' WHERE tenant_id = '" + t + "'")
  assertEqual(verdictOf(t, u, false, 200, 500), "token", "inside the window the cap is reached")
  // And out again, by a hair either side of the boundary.
  ownerSql("UPDATE public.run_credential_grants SET occurred_at = now() - interval '24 hours' - interval '1 second' WHERE tenant_id = '" + t + "'")
  assertEqual(verdictOf(t, u, false, 200, 500), "", "one second past 24 hours is out")
  ownerSql("UPDATE public.run_credential_grants SET occurred_at = now() - interval '24 hours' + interval '1 minute' WHERE tenant_id = '" + t + "'")
  assertEqual(verdictOf(t, u, false, 200, 500), "token", "a minute inside 24 hours is in")
}

// ─── Boundaries ──────────────────────────────────────────────────────────────
test "per hand-off token boundary at the start path: 199 allowed, 200 refused, 201 refused" {
  if not live() {
    return
  }
  val t = tenantId()
  val u = tokenUser()
  seedRuns(t, u, 199, "1 minute")
  assertEqual(verdictOf(t, u, false, 200, 5000), "", "199 started: the 200th may start")
  seedRuns(t, u, 1, "1 minute")
  assertEqual(verdictOf(t, u, false, 200, 5000), "token", "200 started: the 201st may not")
  seedRuns(t, u, 1, "1 minute")
  assertEqual(verdictOf(t, u, false, 200, 5000), "token", "201 started: still refused")
}

test "per hand-off token boundary at the proxy (count includes the run): 200 allowed, 201 refused" {
  if not live() {
    return
  }
  val t = tenantId()
  val u = tokenUser()
  seedRuns(t, u, 199, "1 minute")
  assertEqual(verdictOf(t, u, true, 200, 5000), "", "199 including this run")
  seedRuns(t, u, 1, "1 minute")
  assertEqual(verdictOf(t, u, true, 200, 5000), "", "this run is the 200th: allowed")
  seedRuns(t, u, 1, "1 minute")
  assertEqual(verdictOf(t, u, true, 200, 5000), "token", "this run is the 201st: refused")
}

test "per organisation boundary at 499, 500 and 501 across several tokens" {
  if not live() {
    return
  }
  val t = tenantId()
  val a = tokenUser()
  val b = tokenUser()
  seedRuns(t, a, 150, "1 minute")
  seedRuns(t, b, 149, "1 minute")
  seedRuns(t, "person-" + uid(), 200, "1 minute")
  assertEqualInt(intOf(Caps.countRunsForTenant(t)), 499, "499 in the organisation")
  assertEqual(verdictOf(t, a, false, 5000, 500), "", "499: the 500th may start")
  seedRuns(t, b, 1, "1 minute")
  assertEqual(verdictOf(t, a, false, 5000, 500), "org", "500: refused")
  assertEqual(verdictOf(t, b, true, 5000, 500), "", "at the proxy the 500th run is still allowed")
  seedRuns(t, b, 1, "1 minute")
  assertEqual(verdictOf(t, b, true, 5000, 500), "org", "501 including itself: refused")
  assertEqual(verdictOf(t, a, false, 5000, 500), "org", "501: still refused")
}

test "the two caps are independent: one token at cap does not stop another, an organisation at cap stops both" {
  if not live() {
    return
  }
  val t = tenantId()
  val a = tokenUser()
  val b = tokenUser()
  seedRuns(t, a, 20, "1 minute")
  seedRuns(t, b, 5, "1 minute")
  assertEqual(verdictOf(t, a, false, 20, 500), "token", "token A is at its cap of 20")
  assertEqual(verdictOf(t, b, false, 20, 500), "", "token B in the same organisation is not")
  assertEqual(verdictOf(t, b, false, 20, 25), "org", "the organisation cap of 25 is reached by A and B together")
  assertEqual(verdictOf(t, a, false, 20, 25), "token", "and the token is named first for A")
}

test "a user that is not a hand-off token has no per-token cap but counts against the organisation" {
  if not live() {
    return
  }
  val t = tenantId()
  val person = "person-" + uid()
  seedRuns(t, person, 30, "1 minute")
  assertEqual(verdictOf(t, person, false, 5, 500), "", "no per-token cap applies to a person")
  assertEqual(verdictOf(t, person, false, 5, 30), "org", "the organisation cap does")
  val r = match Caps.checkRunCapsWith(t, person, false, 5, 500) {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(r.tokenCount, 0, "no token count is taken for a person")
  assertEqualInt(r.orgCount, 30, "the organisation count is")
}

test "tenant isolation: another organisation's runs, even under the same user id, are never counted" {
  if not live() {
    return
  }
  val t1 = tenantId()
  val t2 = tenantId()
  val shared = tokenUser()
  seedRuns(t1, shared, 50, "1 minute")
  assertEqualInt(intOf(Caps.countRunsForUser(t2, shared)), 0, "the same user id in another tenant has none")
  assertEqualInt(intOf(Caps.countRunsForTenant(t2)), 0, "and so does the other organisation")
  assertEqualInt(intOf(Caps.countRunsForUser(t1, shared)), 50, "the owner sees its own")
  assertEqual(verdictOf(t2, shared, false, 10, 10), "", "a cap reached in one organisation does not touch the other")
  assertEqual(verdictOf(t1, shared, false, 10, 10), "token", "but does there")
}

test "a refusal carries a message naming the cap and the counts, and none for an allowed run" {
  if not live() {
    return
  }
  val t = tenantId()
  val u = tokenUser()
  seedRuns(t, u, 3, "1 minute")
  val over = match Caps.checkRunCapsWith(t, u, false, 3, 500) {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(over.verdict, "token", "refused")
  assertTrue(over.message.contains("3"), "the count is in the message")
  assertTrue(over.message.contains("hand-off token"), "the cap is named")
  assertFalse(over.message.contains(u), "the token's user id is not")
  val ok = match Caps.checkRunCapsWith(t, u, false, 4, 500) {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(ok.message, "", "no message when allowed")
  assertEqualInt(ok.tokenCap, 4, "the judged cap is reported")
  assertEqualInt(ok.orgCap, 500, "both")
}

// ─── The request counter ─────────────────────────────────────────────────────
test "takeRequestSlot counts up to the cap and then refuses with the count unchanged" {
  if not live() {
    return
  }
  val t = tenantId()
  val token = mintTok(t, "s-" + uid(), "u-" + uid())
  assertEqualInt(slot(token, 3).requestCount, 1, "first")
  assertEqual(slot(token, 3).outcome, "taken", "second is taken")
  val third = slot(token, 3)
  assertEqual(third.outcome, "taken", "third is taken")
  assertEqualInt(third.requestCount, 3, "count three")
  val fourth = slot(token, 3)
  assertEqual(fourth.outcome, "cap", "the fourth is refused by the cap")
  assertEqualInt(fourth.requestCount, 3, "and reports the count")
  assertEqual(slot(token, 3).outcome, "cap", "and again")
  assertEqualInt(requestCountOf(token), 3, "the stored count never passed the cap")
  assertEqual(slot(token, 4).outcome, "taken", "a larger cap (a setting raised) frees one more")
  assertEqualInt(requestCountOf(token), 4, "to four")
}

test "takeRequestSlot refuses a cap below one, and stamps last_used_at from the database without touching first_used_at" {
  if not live() {
    return
  }
  val t = tenantId()
  val token = mintTok(t, "s-" + uid(), "u-" + uid())
  assertEqual(slot(token, 0).outcome, "cap", "a zero cap refuses everything")
  assertEqual(slot(token, -5).outcome, "cap", "a negative cap too")
  assertEqualInt(requestCountOf(token), 0, "nothing counted")
  assertEqual(slot(token, 5).outcome, "taken", "taken")
  val h = CloudAgents.RunModelTokens.hashToken(token)
  assertEqual(ownerScalar("SELECT (last_used_at IS NOT NULL AND first_used_at IS NULL)::text AS v FROM run_model_tokens WHERE token_hash = '" + h + "'"), "true", "last use stamped, first use left to claimFirstUse")
  assertEqual(ownerScalar("SELECT (last_used_at BETWEEN now() - interval '1 minute' AND now() + interval '1 second')::text AS v FROM run_model_tokens WHERE token_hash = '" + h + "'"), "true", "on the database clock")
}

test "takeRequestSlot says why a token is not live: revoked, expired, unknown, malformed" {
  if not live() {
    return
  }
  val t = tenantId()
  val u = "u-" + uid()
  val sid = "s-" + uid()
  val token = mintTok(t, sid, u)
  assertEqual(slot(token, 10).outcome, "taken", "live")
  assertEqualInt(intOf(Tokens.revokeForSession(t, sid, "run_end")), 1, "revoked")
  val after = slot(token, 10)
  assertEqual(after.outcome, "revoked", "a revoked token takes no slot")
  assertEqualInt(after.requestCount, 1, "its count stands")
  assertEqualInt(requestCountOf(token), 1, "unchanged")
  // Expired on the database clock.
  val raw = CloudAgents.RunModelTokens.assemble(uid(), uid(), uid())
  ownerSql(
    "INSERT INTO run_model_tokens (token_hash, session_id, run_seq, tenant_id, user_id, harness, provider, scope, created_at, expires_at) VALUES ('" +
      CloudAgents.RunModelTokens.hashToken(raw) + "', 's-" + uid() + "', 1, '" + t + "', '" + u +
      "', 'claude', 'anthropic', '[\"ANTHROPIC_API_KEY\"]', now() - interval '2 hours', now() - interval '1 hour')"
  )
  assertEqual(slot(raw, 10).outcome, "expired", "an expired token takes no slot")
  assertEqual(slot(CloudAgents.RunModelTokens.assemble(uid(), uid(), uid()), 10).outcome, "unknown", "an unknown token")
  assertEqual(slot("not-a-token", 10).outcome, "unknown", "a malformed value")
  assertEqual(slot("", 10).outcome, "unknown", "an empty value")
}

test "a token's counter is its own: another run's token is unaffected" {
  if not live() {
    return
  }
  val t = tenantId()
  val a = mintTok(t, "s-" + uid(), "u-" + uid())
  val b = mintTok(t, "s-" + uid(), "u-" + uid())
  assertEqual(slot(a, 1).outcome, "taken", "A takes its only slot")
  assertEqual(slot(a, 1).outcome, "cap", "A is at its cap")
  assertEqual(slot(b, 1).outcome, "taken", "B is not")
}

test "claimFirstUse is true once, then false; revoked, expired, unknown and malformed tokens never claim" {
  if not live() {
    return
  }
  val t = tenantId()
  val u = "u-" + uid()
  val sid = "s-" + uid()
  val token = mintTok(t, sid, u)
  assertTrue(firstUseClaim(token), "the first claim wins")
  assertFalse(firstUseClaim(token), "the second does not")
  assertFalse(firstUseClaim(token), "nor the third")
  val h = CloudAgents.RunModelTokens.hashToken(token)
  assertEqual(ownerScalar("SELECT (first_used_at BETWEEN now() - interval '1 minute' AND now() + interval '1 second')::text AS v FROM run_model_tokens WHERE token_hash = '" + h + "'"), "true", "set on the database clock")
  val info = match Tokens.lookup(token) {
    case Ok(Some(i)) -> i
    case _ -> panic("the token exists")
  }
  assertTrue(info.firstUsed, "the lookup reports it")
  assertEqualInt(info.requestCount, 0, "and claiming used no request slot")
  val revoked = mintTok(t, "s-" + uid(), u)
  assertEqualInt(intOf(Tokens.revokeToken(revoked, "run_end")), 1, "revoked")
  assertFalse(firstUseClaim(revoked), "a revoked token cannot claim")
  assertFalse(firstUseClaim(CloudAgents.RunModelTokens.assemble(uid(), uid(), uid())), "an unknown token cannot")
  assertFalse(firstUseClaim("mrt_short"), "a malformed one cannot")
}

// ─── Concurrency ─────────────────────────────────────────────────────────────
/// The first `await` moves the rest onto a pool thread: an async body with no await before its blocking calls
/// would run inline inside `spawn`, one caller after another, and never overlap.
async func slotAsync(token: in String, cap: in Int): String {
  await Std.Task.delay(20)
  val r = slot(token, cap)
  return r.outcome + ":" + toString(r.requestCount)
}

async func claimAsync(token: in String): Bool {
  await Std.Task.delay(20)
  return firstUseClaim(token)
}

func countOf(results: in slice[String], prefix: in String): Int {
  var n = 0
  for r in results {
    if r.startsWith(prefix) {
      n = n + 1
    }
  }
  return n
}

test "parallel callers never take more slots than the cap: exactly cap are taken and the count ends at the cap" {
  if not live() {
    return
  }
  val t = tenantId()
  val token = mintTok(t, "s-" + uid(), "u-" + uid())
  var results: slice[String] = []
  scope {
    val t1 = spawn slotAsync(token, 5)
    val t2 = spawn slotAsync(token, 5)
    val t3 = spawn slotAsync(token, 5)
    val t4 = spawn slotAsync(token, 5)
    val t5 = spawn slotAsync(token, 5)
    val t6 = spawn slotAsync(token, 5)
    val t7 = spawn slotAsync(token, 5)
    val t8 = spawn slotAsync(token, 5)
    val t9 = spawn slotAsync(token, 5)
    val t10 = spawn slotAsync(token, 5)
    val t11 = spawn slotAsync(token, 5)
    val t12 = spawn slotAsync(token, 5)
    val t13 = spawn slotAsync(token, 5)
    val t14 = spawn slotAsync(token, 5)
    val t15 = spawn slotAsync(token, 5)
    val t16 = spawn slotAsync(token, 5)
    val r1 = await t1
    val r2 = await t2
    val r3 = await t3
    val r4 = await t4
    val r5 = await t5
    val r6 = await t6
    val r7 = await t7
    val r8 = await t8
    val r9 = await t9
    val r10 = await t10
    val r11 = await t11
    val r12 = await t12
    val r13 = await t13
    val r14 = await t14
    val r15 = await t15
    val r16 = await t16
    results = [r1, r2, r3, r4, r5, r6, r7, r8, r9, r10, r11, r12, r13, r14, r15, r16]
  }
  assertEqualInt(countOf(results, "taken:"), 5, "exactly five of sixteen callers took a slot")
  assertEqualInt(countOf(results, "cap:"), 11, "the other eleven were refused by the cap")
  assertEqualInt(requestCountOf(token), 5, "the stored counter ends exactly at the cap")
  // Each count 1..5 was handed out exactly once.
  for n in [1, 2, 3, 4, 5] {
    assertEqualInt(countOf(results, "taken:" + toString(n)), 1, "slot number " + toString(n) + " was handed out once")
  }
}

test "parallel callers under a cap they do not reach all succeed, each with its own count" {
  if not live() {
    return
  }
  val t = tenantId()
  val token = mintTok(t, "s-" + uid(), "u-" + uid())
  var results: slice[String] = []
  scope {
    val t1 = spawn slotAsync(token, 100)
    val t2 = spawn slotAsync(token, 100)
    val t3 = spawn slotAsync(token, 100)
    val t4 = spawn slotAsync(token, 100)
    val t5 = spawn slotAsync(token, 100)
    val t6 = spawn slotAsync(token, 100)
    val t7 = spawn slotAsync(token, 100)
    val t8 = spawn slotAsync(token, 100)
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
  assertEqualInt(countOf(results, "taken:"), 8, "all eight took a slot")
  assertEqualInt(requestCountOf(token), 8, "none lost, none doubled")
  for n in [1, 2, 3, 4, 5, 6, 7, 8] {
    assertEqualInt(countOf(results, "taken:" + toString(n)), 1, "count " + toString(n) + " handed out once")
  }
}

test "parallel first-use claims: exactly one caller wins" {
  if not live() {
    return
  }
  val t = tenantId()
  val token = mintTok(t, "s-" + uid(), "u-" + uid())
  var wins = 0
  scope {
    val t1 = spawn claimAsync(token)
    val t2 = spawn claimAsync(token)
    val t3 = spawn claimAsync(token)
    val t4 = spawn claimAsync(token)
    val t5 = spawn claimAsync(token)
    val t6 = spawn claimAsync(token)
    val t7 = spawn claimAsync(token)
    val t8 = spawn claimAsync(token)
    val all = [await t1, await t2, await t3, await t4, await t5, await t6, await t7, await t8]
    for w in all {
      if w {
        wins = wins + 1
      }
    }
  }
  assertEqualInt(wins, 1, "one first use, whoever raced")
}

// ─── The 0028 guard trigger (#1464) ──────────────────────────────────────────
test "first_used_at and last_used_at are the database clock whatever the caller writes" {
  if not live() {
    return
  }
  val t = tenantId()
  val token = mintTok(t, "s-" + uid(), "u-" + uid())
  val h: slice[String] = [CloudAgents.RunModelTokens.hashToken(token)]
  assertEqualInt(svc("UPDATE run_model_tokens SET first_used_at = now() + interval '5 days', last_used_at = '2001-01-01T00:00:00Z' WHERE token_hash = @p0", h), 1, "a hostile caller clock is accepted as a write")
  val hh = CloudAgents.RunModelTokens.hashToken(token)
  assertEqual(
    ownerScalar("SELECT (first_used_at BETWEEN now() - interval '1 minute' AND now() + interval '1 second')::text AS v FROM run_model_tokens WHERE token_hash = '" + hh + "'"),
    "true",
    "but first_used_at is the database's now, not five days ahead"
  )
  assertEqual(
    ownerScalar("SELECT (last_used_at BETWEEN now() - interval '1 minute' AND now() + interval '1 second')::text AS v FROM run_model_tokens WHERE token_hash = '" + hh + "'"),
    "true",
    "and last_used_at is not 2001"
  )
  assertEqualInt(svc("UPDATE run_model_tokens SET last_used_at = '2001-01-01T00:00:00Z' WHERE token_hash = @p0", h), 1, "a later backdated write")
  assertEqual(
    ownerScalar("SELECT (last_used_at > now() - interval '1 minute')::text AS v FROM run_model_tokens WHERE token_hash = '" + hh + "'"),
    "true",
    "is also replaced by the database clock"
  )
  assertEqualInt(svc("UPDATE run_model_tokens SET first_used_at = now() WHERE token_hash = @p0", h), -1, "the first use is still set once")
  assertEqualInt(svc("UPDATE run_model_tokens SET first_used_at = NULL WHERE token_hash = @p0", h), -1, "and never cleared")
}
