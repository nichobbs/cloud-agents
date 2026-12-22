//! Live-Postgres tests for `GET /api/sessions/{id}/handoff-summary` (docs/handoff-token.md "The
//! hand-off summary"): the migration and its tenant isolation, the append-only outcome table, the
//! handler for the owning ordinary user and for an `rf_` token (through the real
//! `CloudAgents.admitRequest`), the capture chain check over stored events (verified, a hole, an
//! altered event, the cap), the ledger summary, the push outcome, the credential grants (names
//! only), and that another user, token or organisation gets 404. Runs iff the Postgres DSNs are
//! set (see tests/pg_live_tests.l); every test makes its own users and organisations.
@test_module
package CloudAgents.HandoffSummaryStoreTests

import Std.Core
import Db as LyricDb
import Std.Environment
import Std.Json
import Std.Testing
import Std.Uuid
import Web
import CloudAgents
import CloudAgents.Auth
import CloudAgents.Capture
import CloudAgents.Db
import CloudAgents.Handlers
import CloudAgents.Handoff
import CloudAgents.HandoffSummary
import CloudAgents.HandoffSummaryHandlers
import CloudAgents.Ledger.Store
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.Pg.Schema
import CloudAgents.PgStore
import CloudAgents.PgStore.CredentialGrants
import CloudAgents.PgStore.HandoffPushOutcomes
import CloudAgents.PgStore.HandoffPushQueue
import CloudAgents.PgStore.HandoffTokens
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.SessionEvents
import CloudAgents.PgStore.Tenancy
import CloudAgents.RunnerCredentials
import CloudAgents.Scope
import CloudAgents.SessionStore
import extern System.Environment as Env

func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    migrate()
    clearAuthEnv()
    return true
  }
  assertTrue(
    Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1",
    "CLOUD_AGENTS_REQUIRE_LIVE_PG=1 but LYRIC_CONFIG_DB_CONNECTION_URL or CLOUD_AGENTS_MIGRATE_DATABASE_URL is not set"
  )
  println("SKIP: hand-off summary store tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
  return false
}

func clearAuthEnv(): Unit {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MAINTENANCE_TOKEN", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_WHITELIST", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_TRUSTED_PROXY_HOPS", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ALLOW_UNAUTHENTICATED", "")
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

/// A statement as the table owner inside one tenant (the owner is bound by forced row security).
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

func newUser(tag: in String): String {
  val u = "t-hs-" + tag + "-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return u
}

func newOrg(ownerId: in String): String {
  return match CloudAgents.PgStore.Orgs.createNativeOrg(ownerId, "hs-" + uid().substring(0, 8)) {
    case Ok(o) -> o.id
    case Err(f) -> panic("createNativeOrg failed: " + CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
}

func actAs(userId: in String, tenantId: in String): Unit {
  CloudAgents.Auth.setRequestMeta("203.0.113.9", "handoff-summary-test/1.0")
  CloudAgents.Auth.setCurrentUserId(userId)
  CloudAgents.Auth.setCurrentTenantId(tenantId)
}

/// Set columns of one session (test set-up: the run number and status that `tryBeginRun` and the run's end would set).
func setSessionColumns(sc: in CloudAgents.Scope.TenantScope, sessionId: in String, assignments: in String): Unit {
  val u = match CloudAgents.PgStore.open(sc) {
    case Ok(x) -> x
    case Err(e) -> panic("setup open failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  defer {
    CloudAgents.PgStore.release(u)
  }
  match CloudAgents.PgStore.ex(u, "UPDATE sessions SET " + assignments + " WHERE id = @p0", [sessionId]) {
    case Ok(_) -> ()
    case Err(e) -> panic("setup update failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.commit(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("setup commit failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

/// A session owned by `owner` in `sc`'s tenant on the hand-off branch, at the end of its first run
/// (run 1, idle), which is the run `keep` records an outcome for.
func seedSession(sc: in CloudAgents.Scope.TenantScope, branch: in String): String {
  val id = "hs-" + uid()
  match CloudAgents.SessionStore.addSession(
    makeAgentSession(
      sessionId = id, repoUrl = "https://github.com/acme/web", branch = branch, containerId = "", harness = "claude", model = "claude-opus-4-8",
      nativeSessionId = id
    ),
    sc
  ) {
    case Ok(_) -> ()
    case Err(e) -> panic("addSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  setSessionColumns(sc, id, "run_seq = 1")
  return id
}

func ndjson(lines: in Int): String {
  var acc = ""
  var i = 0
  while i < lines {
    acc = acc + "{\"type\":\"assistant\",\"message\":{\"n\":" + toString(i) + "}}\n"
    i = i + 1
  }
  return acc
}

func storeEvents(sc: in CloudAgents.Scope.TenantScope, sid: in String, events: in slice[CaptureEvent]): Unit {
  match CloudAgents.PgStore.SessionEvents.appendSessionEvents(sid, sc, events) {
    case Ok(_) -> ()
    case Err(e) -> panic("append failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func fetchSummary(sid: in String): String {
  return match CloudAgents.HandoffSummaryHandlers.handoffSummaryHandler(sid) {
    case Ok(body) -> body
    case Err(e) -> panic("the summary failed: " + toString(e.status) + " " + e.message)
  }
}

func summaryStatus(sid: in String): Int {
  return match CloudAgents.HandoffSummaryHandlers.handoffSummaryHandler(sid) {
    case Ok(_) -> 200
    case Err(e) -> e.status
  }
}

func parses(body: in String): Bool {
  return match Std.Json.tryParseJson(body) {
    case Ok(d) -> {
      Std.Json.disposeJson(d)
      true
    }
    case Err(_) -> false
  }
}

func baseGrant(sid: in String, sc: in CloudAgents.Scope.TenantScope, source: in String): CloudAgents.RunnerCredentials.GrantRecord {
  return CloudAgents.RunnerCredentials.GrantRecord(
    sessionId = sid, runSeq = 1, tenantId = sc.tenantId, userId = sc.userId, harness = "claude", mode = "default",
    credentialNames = ["ANTHROPIC_API_KEY"], repoSource = source, appRepos = ["acme/web"], appPermissions = "{\"contents\":\"read\"}",
    appTokenExpiresAt = "2030-01-02T03:04:05Z", installationId = "4242", appFallback = "", modelSource = ""
  )
}

func keep(sc: in CloudAgents.Scope.TenantScope, sid: in String, branch: in String, status: in String, code: in String, pr: in String, commits: in Int): Unit {
  keepRun(sc, sid, 1, branch, status, code, pr, commits)
}

func keepRun(
  sc: in CloudAgents.Scope.TenantScope, sid: in String, runSeq: in Int, branch: in String, status: in String, code: in String, pr: in String,
  commits: in Int
): Unit {
  match CloudAgents.PgStore.HandoffPushOutcomes.recordOutcome(
    sc, sid, runSeq, branch, status, code, "a message", pr, if pr.length.toInt() > 0 { "https://github.com/acme/web/pull/" + pr } else { "" },
    "0123456789abcdef0123456789abcdef01234567", commits
  ) {
    case Ok(_) -> ()
    case Err(e) -> panic("record failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

// ─── The table ───────────────────────────────────────────────────────────────
test "migration 0023 creates the outcome table with forced row-level security and records its version" {
  if not live() {
    return
  }
  assertEqual(CloudAgents.Pg.Schema.latestVersion(), "0031_tenant_platform_mint_keys", "0031 is the latest migration")
  assertEqual(ownerScalar("SELECT count(*)::text AS v FROM public.schema_migrations WHERE version = '0023_handoff_push_outcomes'", []), "1", "recorded once")
  assertEqual(
    ownerScalar("SELECT (relrowsecurity AND relforcerowsecurity)::text AS v FROM pg_class WHERE oid = 'public.handoff_push_outcomes'::regclass", []),
    "true", "row-level security is enabled and forced"
  )
  assertEqual(
    ownerScalar(
      "SELECT (has_table_privilege('cloudagents_app', 'public.handoff_push_outcomes', 'SELECT') AND has_table_privilege('cloudagents_app', 'public.handoff_push_outcomes', 'INSERT'))::text AS v",
      []
    ),
    "true", "the service role may read and insert"
  )
  assertEqual(
    ownerScalar(
      "SELECT (has_table_privilege('cloudagents_app', 'public.handoff_push_outcomes', 'UPDATE') OR has_table_privilege('cloudagents_app', 'public.handoff_push_outcomes', 'DELETE') OR has_table_privilege('cloudagents_app', 'public.handoff_push_outcomes', 'TRUNCATE'))::text AS v",
      []
    ),
    "false", "but never change or remove a row"
  )
}

test "an outcome is kept, the latest wins, and another tenant never sees it" {
  if not live() {
    return
  }
  val a = CloudAgents.Pg.personalScope(newUser("ta"))
  val b = CloudAgents.Pg.personalScope(newUser("tb"))
  val sid = seedSession(a, "rf/PROJ-1-add")
  assertFalse(
    match CloudAgents.PgStore.HandoffPushOutcomes.latestOutcome(sid, a) {
      case Ok(p) -> p.recorded
      case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
    },
    "nothing yet"
  )
  keep(a, sid, "rf/PROJ-1-add", "failed", "push_rejected", "", 0)
  keep(a, sid, "rf/PROJ-1-add", "draft_opened", "ok", "12", 3)
  val latest = match CloudAgents.PgStore.HandoffPushOutcomes.latestOutcome(sid, a) {
    case Ok(p) -> p
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(latest.status, "draft_opened", "the latest outcome")
  assertEqual(latest.prNumber, "12", "its pull request")
  assertEqualInt(latest.commits, 3, "its commits")
  assertTrue(latest.recordedAt.endsWith("Z"), "an UTC time: " + latest.recordedAt)
  val other = match CloudAgents.PgStore.HandoffPushOutcomes.latestOutcome(sid, b) {
    case Ok(p) -> p
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertFalse(other.recorded, "another tenant sees nothing, even with the same session id")
}

test "latestOutcome returns the current run's outcome only: an earlier run's is not returned, nor is one recorded for an unknown run" {
  if not live() {
    return
  }
  val a = CloudAgents.Pg.personalScope(newUser("lr"))
  val sid = seedSession(a, "rf/PROJ-1-add")
  keep(a, sid, "rf/PROJ-1-add", "draft_opened", "ok", "12", 3)
  assertTrue(latestFor(sid, a).recorded, "run 1 has its outcome")
  setSessionColumns(a, sid, "run_seq = 2")
  assertFalse(latestFor(sid, a).recorded, "run 2 has none: run 1's is not current")
  keepRun(a, sid, -1, "rf/PROJ-1-add", "refused", "unavailable", "", -1)
  assertFalse(latestFor(sid, a).recorded, "a row for an unknown run matches no run")
  keepRun(a, sid, 2, "rf/PROJ-1-add", "failed", "push_rejected", "", 0)
  val cur = latestFor(sid, a)
  assertTrue(cur.recorded, "run 2 recorded")
  assertEqual(cur.status, "failed", "its own outcome")
  assertEqualInt(cur.runSeq, 2, "for run 2")
}

func latestFor(sid: in String, sc: in CloudAgents.Scope.TenantScope): CloudAgents.HandoffSummary.PushView {
  return match CloudAgents.PgStore.HandoffPushOutcomes.latestOutcome(sid, sc) {
    case Ok(p) -> p
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

test "the summary of a later run never shows an earlier run's push as current: in progress, then not recorded, then its own" {
  if not live() {
    return
  }
  val u = newUser("stale")
  val sc = CloudAgents.Pg.personalScope(u)
  val branch = "rf/PROJ-3-rerun"
  val sid = seedSession(sc, branch)
  keep(sc, sid, branch, "draft_opened", "ok", "7", 2)
  actAs(u, sc.tenantId)
  val first = fetchSummary(sid)
  assertTrue(first.contains("\"branch\":{\"name\":\"" + branch + "\",\"pushed\":true"), "run 1: pushed: " + first)
  assertTrue(first.contains("\"pullRequest\":{\"number\":7"), "run 1: its pull request")
  // A second run starts.
  setSessionColumns(sc, sid, "run_seq = 2, status = 'RUNNING'")
  val running = fetchSummary(sid)
  assertTrue(parses(running), "valid JSON: " + running)
  assertTrue(running.contains("\"pushed\":false,\"commitsAhead\":null,\"sha\":null"), "not pushed yet: " + running)
  assertTrue(running.contains("\"pullRequest\":null"), "the old pull request is not current")
  assertTrue(running.contains("\"push\":{\"recorded\":false,\"state\":\"in_progress\"}"), "the push is in progress: " + running)
  assertFalse(running.contains("draft_opened"), "the earlier outcome is not shown")
  // It ends without an outcome being recorded for it.
  setSessionColumns(sc, sid, "status = 'IDLE'")
  val ended = fetchSummary(sid)
  assertTrue(ended.contains("\"push\":{\"recorded\":false,\"state\":\"not_recorded\"}"), "unknown, not pushed: " + ended)
  assertTrue(ended.contains("\"pushed\":false"), "not reported as pushed")
  assertFalse(ended.contains("draft_opened"), "still not the earlier outcome")
  // Its own outcome, once recorded, is what shows.
  keepRun(sc, sid, 2, branch, "pushed_no_pr", "pr_failed", "", 1)
  val own = fetchSummary(sid)
  assertTrue(own.contains("\"push\":{\"recorded\":true,\"runSeq\":2,\"status\":\"pushed_no_pr\""), "run 2's own outcome: " + own)
  assertTrue(own.contains("\"pullRequest\":null"), "and no pull request")
}

test "a push that is queued or being made reads pending in the summary, never not pushed, and ends in its outcome (docs/handoff-token.md)" {
  if not live() {
    return
  }
  val u = newUser("queued")
  val sc = CloudAgents.Pg.personalScope(u)
  val branch = "rf/PROJ-4-queued"
  val sid = seedSession(sc, branch)
  setSessionColumns(sc, sid, "status = 'IDLE'")
  actAs(u, sc.tenantId)
  // The run ended with nothing queued: unknown, not pushed.
  assertTrue(fetchSummary(sid).contains("\"push\":{\"recorded\":false,\"state\":\"not_recorded\"}"), "nothing queued: not_recorded")
  // The end of the run queues its push: pending, whether the run reads RUNNING (still ending) or IDLE.
  assertTrue(
    match CloudAgents.PgStore.HandoffPushQueue.enqueue(sc, sid, 1, "https://github.com/acme/web", branch, "claude", "") {
      case Ok(b) -> b
      case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
    },
    "queued"
  )
  val pending = fetchSummary(sid)
  assertTrue(parses(pending), "valid JSON: " + pending)
  assertTrue(pending.contains("\"push\":{\"recorded\":false,\"state\":\"pending\",\"attempts\":0,\"maxAttempts\":4,\"lastCode\":\"\"}"), "pending: " + pending)
  assertTrue(pending.contains("\"pushed\":false"), "not pushed yet")
  assertFalse(pending.contains("not_recorded"), "never settled while queued")
  setSessionColumns(sc, sid, "status = 'RUNNING'")
  assertTrue(fetchSummary(sid).contains("\"state\":\"pending\""), "pending while the run is still ending")
  setSessionColumns(sc, sid, "status = 'IDLE'")
  // An attempt is made and fails in a way that is retried: still pending, with the attempt and its code.
  val job = match CloudAgents.PgStore.HandoffPushQueue.claimOne(sc, sid, 1, 600) {
    case Ok(Some(j)) -> j
    case _ -> panic("expected a claim")
  }
  assertTrue(fetchSummary(sid).contains("\"state\":\"pending\",\"attempts\":1"), "pending while it is being pushed")
  assertTrue(
    match CloudAgents.PgStore.HandoffPushQueue.scheduleRetry(sc, job.id, 60, "push_container", "the container did not run") {
      case Ok(b) -> b
      case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
    },
    "scheduled for a retry"
  )
  val waiting = fetchSummary(sid)
  assertTrue(waiting.contains("\"state\":\"pending\",\"attempts\":1,\"maxAttempts\":4,\"lastCode\":\"push_container\""), "waiting for a retry: " + waiting)
  // The retry is made and the push ends: the outcome replaces the pending state.
  // The wait (a minute) is made due, as time would, and the retry is claimed.
  assertEqual(
    ownerScalarIn(
      sc.tenantId,
      "WITH x AS (UPDATE handoff_push_queue SET next_attempt_at = now() - interval '1 second' WHERE session_id = @p0 RETURNING 1) SELECT count(*)::text AS v FROM x",
      [sid]
    ),
    "1", "made due"
  )
  val job2 = match CloudAgents.PgStore.HandoffPushQueue.claimOne(sc, sid, 1, 600) {
    case Ok(Some(j)) -> j
    case _ -> panic("expected a claim after the wait")
  }
  assertEqualInt(job2.attempts, 2, "the second attempt is counted")
  val ending = FinalOutcome(
    keep = true, status = "draft_opened", code = "ok", message = "", prNumber = "7", prUrl = "https://github.com/acme/web/pull/7",
    sha = "0123456789abcdef0123456789abcdef01234567", commits = 2
  )
  assertTrue(
    match CloudAgents.PgStore.HandoffPushQueue.finish(sc, job2.id, sid, 1, branch, "done", ending) {
      case Ok(b) -> b
      case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
    },
    "closed with its outcome"
  )
  val done = fetchSummary(sid)
  assertFalse(done.contains("\"state\""), "an outcome has no state: " + done)
  assertTrue(done.contains("\"pushed\":true"), "pushed")
  assertTrue(done.contains("\"pullRequest\":{\"number\":7"), "with its pull request")
  // A queued row of an earlier run is not the current run's push.
  setSessionColumns(sc, sid, "run_seq = 2, status = 'RUNNING'")
  assertFalse(
    match CloudAgents.PgStore.HandoffPushQueue.enqueue(sc, sid, 1, "https://github.com/acme/web", branch, "claude", "") {
      case Ok(b) -> b
      case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
    },
    "run 1's row exists already"
  )
  assertTrue(fetchSummary(sid).contains("\"push\":{\"recorded\":false,\"state\":\"in_progress\"}"), "run 2 has nothing queued yet: in progress")
}

test "the table refuses a status the flow never records, and a bad pull request number" {
  if not live() {
    return
  }
  val a = CloudAgents.Pg.personalScope(newUser("chk"))
  val sid = seedSession(a, "rf/PROJ-1-add")
  val skipped = CloudAgents.PgStore.HandoffPushOutcomes.recordOutcome(a, sid, 1, "rf/PROJ-1-add", "skipped", "x", "", "", "", "", 0)
  assertTrue(isErr(skipped), "skipped is never a row")
  // A non-numeric number is stored as none rather than as text.
  keep(a, sid, "rf/PROJ-1-add", "pushed_no_pr", "pr_failed", "12; DROP", 1)
  val p = match CloudAgents.PgStore.HandoffPushOutcomes.latestOutcome(sid, a) {
    case Ok(x) -> x
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(p.prNumber, "", "a pull request number must be digits")
}

// ─── The handler for the owning user ─────────────────────────────────────────
test "a fresh hand-off session: not pushed, nothing captured, an empty ledger, no grants, labelled as captured by the runner" {
  if not live() {
    return
  }
  val u = newUser("fresh")
  val sc = CloudAgents.Pg.personalScope(u)
  val sid = seedSession(sc, "rf/PROJ-1-add")
  actAs(u, sc.tenantId)
  val body = fetchSummary(sid)
  assertTrue(parses(body), "valid JSON: " + body)
  assertTrue(body.contains("\"sessionId\":\"" + sid + "\""), "the session")
  assertTrue(body.contains("\"proof\":{\"status\":\"captured_by_runner\",\"label\":\"captured by the runner\",\"verified\":false,\"countsTowardReady\":false"), "the proof label: " + body)
  assertTrue(body.contains("\"branch\":{\"name\":\"rf/PROJ-1-add\",\"pushed\":false,\"commitsAhead\":null,\"sha\":null}"), "branch: " + body)
  assertTrue(body.contains("\"pullRequest\":null"), "no pull request")
  assertTrue(body.contains("\"push\":{\"recorded\":false,\"state\":\"not_recorded\"}"), "no push recorded: " + body)
  assertTrue(body.contains("\"capture\":{\"chain\":\"none\",\"eventsChecked\":0,\"truncated\":false"), "nothing captured: " + body)
  assertTrue(body.contains("\"ledger\":{\"sessionId\":\"" + sid + "\",\"total\":\"0\""), "an empty ledger: " + body)
  assertTrue(body.contains("\"credentialGrants\":{\"rows\":0,\"listed\":0,\"truncated\":false,\"grants\":[]}"), "no grants: " + body)
  assertTrue(body.contains("\"run\":{\"status\":\"IDLE\",\"running\":false}"), "idle: " + body)
}

test "a finished hand-off run: the draft pull request, a verified chain, the ledger counts and the grants, in one response" {
  if not live() {
    return
  }
  val u = newUser("full")
  val sc = CloudAgents.Pg.personalScope(u)
  val branch = "rf/PROJ-2-ship-it"
  val sid = seedSession(sc, branch)
  storeEvents(sc, sid, parseStreamJson(ndjson(7), 0.toLong(), "").events)
  match CloudAgents.Ledger.Store.registerItems(sid, sc, ["gh:acme/web#7", "gh:acme/web#8"], ["Seven", "Eight"], ["", ""]) {
    case Ok(n) -> assertEqualInt(n, 2, "two ledger items")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.CredentialGrants.record(baseGrant(sid, sc, "app_token")) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  keep(sc, sid, branch, "draft_opened", "ok", "7", 2)
  actAs(u, sc.tenantId)
  val body = fetchSummary(sid)
  assertTrue(parses(body), "valid JSON: " + body)
  assertTrue(body.contains("\"branch\":{\"name\":\"" + branch + "\",\"pushed\":true,\"commitsAhead\":2,\"sha\":\"0123456789abcdef0123456789abcdef01234567\"}"), "branch: " + body)
  assertTrue(body.contains("\"pullRequest\":{\"number\":7,\"url\":\"https://github.com/acme/web/pull/7\",\"draft\":true}"), "pull request: " + body)
  assertTrue(body.contains("\"capture\":{\"chain\":\"verified\",\"eventsChecked\":7,\"truncated\":false"), "the chain verifies: " + body)
  assertTrue(body.contains("\"total\":\"2\"") and body.contains("\"queued\":\"2\""), "the ledger counts: " + body)
  assertTrue(body.contains("\"credentialGrants\":{\"rows\":1,\"listed\":1,\"truncated\":false"), "one grant: " + body)
  assertTrue(body.contains("\"credentialNames\":[\"ANTHROPIC_API_KEY\"]"), "names: " + body)
  assertTrue(body.contains("\"repos\":[\"acme/web\"]"), "repositories: " + body)
  assertTrue(body.contains("\"expiresAt\":\"2030-01-02T03:04:05Z\""), "expiry: " + body)
  assertFalse(body.contains("4242"), "no installation id")
  assertFalse(body.contains("contents"), "no permission set")
  assertTrue(body.length.toInt() < maxResponseBytes, "within the bound")
  // It still says it counts for nothing, however good it looks.
  assertTrue(body.contains("\"countsTowardReady\":false"), "counts for nothing")
}

test "a hole in the stored capture is reported as broken, and so is an altered event" {
  if not live() {
    return
  }
  val u = newUser("hole")
  val sc = CloudAgents.Pg.personalScope(u)
  val events = parseStreamJson(ndjson(8), 0.toLong(), "").events
  // A hole: events 0 to 3 then 5 to 7.
  val withHole = seedSession(sc, "rf/PROJ-3-hole")
  var kept: slice[CaptureEvent] = []
  var i = 0
  while i < events.length.toInt() {
    if i != 4 {
      kept = kept.append(events[i])
    }
    i = i + 1
  }
  storeEvents(sc, withHole, kept)
  // An altered payload under the old hash.
  val altered = seedSession(sc, "rf/PROJ-4-altered")
  var swapped: slice[CaptureEvent] = []
  var j = 0
  while j < events.length.toInt() {
    val e = events[j]
    swapped = swapped.append(
      if j == 3 {
        CaptureEvent(seq = e.seq, eventType = e.eventType, payload = "{\"type\":\"assistant\",\"message\":{\"n\":999}}", prevHash = e.prevHash, hash = e.hash)
      } else {
        e
      }
    )
    j = j + 1
  }
  storeEvents(sc, altered, swapped)
  actAs(u, sc.tenantId)
  assertTrue(fetchSummary(withHole).contains("\"capture\":{\"chain\":\"broken\""), "a hole is broken")
  assertTrue(fetchSummary(altered).contains("\"capture\":{\"chain\":\"broken\""), "an altered event is broken")
}

test "more stored events than one request checks: the first events are checked and the chain is partial" {
  if not live() {
    return
  }
  val u = newUser("cap")
  val sc = CloudAgents.Pg.personalScope(u)
  val sid = seedSession(sc, "rf/PROJ-5-big")
  val total = maxChainEvents + 50
  storeEvents(sc, sid, parseStreamJson(ndjson(total), 0.toLong(), "").events)
  actAs(u, sc.tenantId)
  val body = fetchSummary(sid)
  assertTrue(body.contains("\"capture\":{\"chain\":\"partial\",\"eventsChecked\":" + toString(maxChainEvents) + ",\"truncated\":true"), "partial: " + body)
  assertTrue(body.length.toInt() <= maxResponseBytes, "still within the bound")
}

test "exactly the cap of events is verified, not partial" {
  if not live() {
    return
  }
  val u = newUser("exact")
  val sc = CloudAgents.Pg.personalScope(u)
  val sid = seedSession(sc, "rf/PROJ-6-exact")
  storeEvents(sc, sid, parseStreamJson(ndjson(maxChainEvents), 0.toLong(), "").events)
  actAs(u, sc.tenantId)
  val body = fetchSummary(sid)
  assertTrue(body.contains("\"capture\":{\"chain\":\"verified\",\"eventsChecked\":" + toString(maxChainEvents) + ",\"truncated\":false"), "verified: " + body)
}

test "another user, another organisation and a session that does not exist all get 404" {
  if not live() {
    return
  }
  val owner = newUser("own")
  val stranger = newUser("str")
  val sc = CloudAgents.Pg.personalScope(owner)
  val sid = seedSession(sc, "rf/PROJ-7-mine")
  actAs(owner, sc.tenantId)
  assertEqualInt(summaryStatus(sid), 200, "the owner reads it")
  actAs(stranger, CloudAgents.Pg.personalScope(stranger).tenantId)
  assertEqualInt(summaryStatus(sid), 404, "another user")
  actAs(owner, CloudAgents.Pg.personalScope(owner).tenantId)
  assertEqualInt(summaryStatus("hs-does-not-exist"), 404, "no such session")
  val org = newOrg(owner)
  actAs(owner, org)
  assertEqualInt(summaryStatus(sid), 404, "the same user acting in another organisation")
}

test "another user's grant row on the same session is not listed" {
  if not live() {
    return
  }
  val u = newUser("own2")
  val sc = CloudAgents.Pg.personalScope(u)
  val sid = seedSession(sc, "rf/PROJ-8-grants")
  // A row of someone else's run on the same session id and tenant is not listed.
  val foreign = CloudAgents.RunnerCredentials.GrantRecord(
    sessionId = sid, runSeq = 2, tenantId = sc.tenantId, userId = "someone-else", harness = "claude", mode = "default",
    credentialNames = ["OTHER_KEY"], repoSource = "none", appRepos = [], appPermissions = "", appTokenExpiresAt = "", installationId = "",
    appFallback = "", modelSource = ""
  )
  match CloudAgents.PgStore.CredentialGrants.record(foreign) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  actAs(u, sc.tenantId)
  val body = fetchSummary(sid)
  assertFalse(body.contains("OTHER_KEY"), "another user's grant is not listed: " + body)
}

// ─── The handler for an rf_ token, through the real admission ───────────────
func mint(orgId: in String): CreatedHandoffToken {
  return match createHandoffToken(orgId, CloudAgents.Handoff.operatorMinter, "summary", 30, 5) {
    case Ok(HandoffCreated(c)) -> c
    case Ok(HandoffCapReached(n)) -> panic("cap reached at " + toString(n))
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func admit(method: in String, path: in String, token: in String, src: in String): Option[Web.ApiError] {
  return CloudAgents.admitRequest(method, path, "Bearer " + token, "", src, "rangefinder/1")
}

func statusOf(r: in Option[Web.ApiError]): Int {
  return match r {
    case None -> 0
    case Some(e) -> e.status
  }
}

func createAs(token: in String, branch: in String, src: in String): String {
  assertEqualInt(statusOf(admit("POST", "/api/sessions", token, src)), 0, "admitted on create")
  return match CloudAgents.Handlers.createSession(
    CloudAgents.Handlers.CreateSessionRequest(
      repoUrl = "https://github.com/acme/shop", branch = branch, harness = "claude", model = "claude-opus-4-8", spaceId = "", area = ""
    )
  ) {
    case Ok(r) -> r.sessionId
    case Err(e) -> panic("create failed: " + toString(e.status) + " " + e.message)
  }
}

test "an rf_ token reads the summary of its own session, and only its own" {
  if not live() {
    return
  }
  val org = newOrg(newUser("rfo"))
  val mine = mint(org)
  val theirs = mint(org)
  val src = "203.0.113.88-" + uid().substring(0, 8)
  val sid = createAs(mine.token, "rf/PROJ-9-token", src)
  assertEqualInt(statusOf(admit("GET", "/api/sessions/" + sid + "/handoff-summary", mine.token, src)), 0, "admitted for its own session")
  val sc = CloudAgents.Auth.requestScope()
  assertEqual(sc.tenantId, org, "in its organisation")
  assertEqual(sc.userId, CloudAgents.Handoff.userIdFor(mine.info.id), "as its synthetic owner")
  setSessionColumns(sc, sid, "run_seq = 1")
  keep(sc, sid, "rf/PROJ-9-token", "draft_opened", "ok", "21", 4)
  val body = fetchSummary(sid)
  assertTrue(parses(body), "valid JSON")
  assertTrue(body.contains("\"branch\":{\"name\":\"rf/PROJ-9-token\",\"pushed\":true,\"commitsAhead\":4"), "branch: " + body)
  assertTrue(body.contains("\"pullRequest\":{\"number\":21"), "pull request: " + body)
  assertTrue(body.contains("\"label\":\"captured by the runner\""), "labelled")
  assertFalse(body.contains(mine.token), "the token is not in the response")
  // Another token of the same organisation, and a token of another organisation, see 404 at admission.
  assertEqualInt(statusOf(admit("GET", "/api/sessions/" + sid + "/handoff-summary", theirs.token, src)), 404, "another token of the organisation")
  val elsewhere = mint(newOrg(newUser("rfx")))
  assertEqualInt(statusOf(admit("GET", "/api/sessions/" + sid + "/handoff-summary", elsewhere.token, src)), 404, "a token of another organisation")
  // Off the allowlist: still refused.
  assertEqualInt(statusOf(admit("POST", "/api/sessions/" + sid + "/handoff-summary", mine.token, src)), 403, "POST is refused")
  assertEqualInt(statusOf(admit("GET", "/api/sessions/" + sid + "/handoff-summary/", mine.token, src)), 403, "a trailing slash is refused")
}
