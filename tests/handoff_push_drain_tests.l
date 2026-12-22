//! The queued end-of-run push of a hand-off session over live Postgres (docs/runner-credentials.md
//! "The push is queued"), through a SCRIPTED attempter (the real one runs Docker and GitHub): the
//! migration, its forced row-level security, its privileges and its state machine (a trigger), the
//! one-row-per-run queue, the drain's claim, lease and attempt count, a push that succeeds once and
//! is never made again, a bounded retry that ends in a terminal outcome the hand-off summary already
//! understands, a push that is not retried when it cannot be cured, a row whose worker was lost
//! (closed as interrupted, never attempted again), and the outcome and the end of a push being one
//! transaction. The flow's own credential rules are in `tests/handoff_push_flow_tests.l`. Runs iff the
//! Postgres DSNs are set; every test makes its own users and leaves no row due.
@test_module
package CloudAgents.HandoffPushDrainTests

import Std.Core
import Db as LyricDb
import Std.Environment
import Std.Testing
import Std.Uuid
import CloudAgents.Db
import CloudAgents.HandoffPushDrain
import CloudAgents.HandoffPushFlow
import CloudAgents.HandoffPushQueue
import CloudAgents.HandoffSummary
import CloudAgents.KeyCache
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.Pg.Schema
import CloudAgents.PgStore
import CloudAgents.PgStore.HandoffPushOutcomes
import CloudAgents.PgStore.HandoffPushQueue
import CloudAgents.PgStore.Tenancy
import CloudAgents.SessionStore

val branch = "rf/PROJ-12-add-login"
val repo = "https://github.com/acme/web"
val goodSha = "0123456789abcdef0123456789abcdef01234567"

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
  println("SKIP: hand-off push queue tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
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

/// A statement as the table owner inside one tenant (the owner is bound by forced row security, so it
/// sees nothing without the tenant set). `statement` must return one `v` column.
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

func newScope(): CloudAgents.Pg.TenantScope {
  val u = "handoff:t-drain-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return CloudAgents.Pg.personalScope(u)
}

func newSession(): String {
  return "drain-" + uid()
}

// ─── A scripted attempter that remembers ─────────────────────────────────────
protected type Log {
  var table: CloudAgents.KeyCache.Hashtable = CloudAgents.KeyCache.newTable()
  entry write(key: in String, value: in String): Unit {
    CloudAgents.KeyCache.putTextIn(table, key, value)
  }
  entry read(key: in String): String {
    return CloudAgents.KeyCache.textIn(table, key)
  }
}

val trace = Log()

record Scripted {
}

func countOf(sessionId: in String): Int {
  return trace.read("calls:" + sessionId).length.toInt()
}

/// Script the attempts of one session: the n-th attempt answers `entries[n]` as `status|code|message`, and
/// any attempt beyond the script answers the last entry.
func script(sessionId: in String, entries: in slice[String]): Unit {
  var i = 0
  while i < entries.length.toInt() {
    trace.write("script:" + sessionId + ":" + toString(i), entries[i])
    i = i + 1
  }
  trace.write("scriptlen:" + sessionId, toString(entries.length.toInt()))
  trace.write("calls:" + sessionId, "")
}

func field(entry: in String, n: in Int): String {
  val bar = entry.indexOf("|")
  if n == 0 {
    return if bar < 0 { entry } else { entry.substring(0, bar) }
  }
  if bar < 0 {
    return ""
  }
  return field(entry.substring(bar + 1, entry.length.toInt() - bar - 1), n - 1)
}

impl PushAttempter for Scripted {
  func attempt(job: in CloudAgents.PgStore.HandoffPushQueue.QueuedPush): CloudAgents.HandoffPushFlow.PushOutcome {
    val sid = job.sessionId
    val made = countOf(sid)
    trace.write("calls:" + sid, trace.read("calls:" + sid) + "x")
    trace.write("lastattempts:" + sid, toString(job.attempts))
    val total = trace.read("scriptlen:" + sid)
    var idx = made
    if total.length.toInt() == 0 {
      // A row nobody scripted (another suite's): leave it for later without touching anything.
      return PushOutcome(status = "failed", code = "push_container", message = "unscripted", prNumber = "", prUrl = "", sha = "", commits = 0)
    }
    val last = parseInt(total) - 1
    if idx > last {
      idx = last
    }
    val entry = trace.read("script:" + sid + ":" + toString(idx))
    val status = field(entry, 0)
    val ok = status == "draft_opened" or status == "draft_exists" or status == "pushed_no_pr"
    return PushOutcome(
      status = status, code = field(entry, 1), message = field(entry, 2), prNumber = if status == "draft_opened" { "7" } else { "" },
      prUrl = if status == "draft_opened" { "https://github.com/acme/web/pull/7" } else { "" }, sha = if ok { goodSha } else { "" },
      commits = if ok { 2 } else { 0 }
    )
  }
}

func parseInt(s: in String): Int {
  var n = 0
  var i = 0
  while i < s.length.toInt() {
    n = n * 10 + (s.codeUnitAt(i) - 48)
    i = i + 1
  }
  return n
}

// ─── Helpers over the store ──────────────────────────────────────────────────
func enqueue(sc: in CloudAgents.Pg.TenantScope, sessionId: in String, runSeq: in Int): Bool {
  return match CloudAgents.PgStore.HandoffPushQueue.enqueue(sc, sessionId, runSeq, repo, branch, "claude", "") {
    case Ok(b) -> b
    case Err(e) -> panic("enqueue failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func drain(limit: in Int): DrainReport {
  return match CloudAgents.HandoffPushDrain.drain(Scripted(), limit) {
    case Ok(r) -> r
    case Err(e) -> panic("drain failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

func rowField(sc: in CloudAgents.Pg.TenantScope, sessionId: in String, runSeq: in Int, column: in String): String {
  return ownerScalarIn(
    sc.tenantId, "SELECT " + column + "::text AS v FROM handoff_push_queue WHERE session_id = @p0 AND run_seq = @p1::integer",
    [sessionId, toString(runSeq)]
  )
}

func stateOf(sc: in CloudAgents.Pg.TenantScope, sessionId: in String, runSeq: in Int): String {
  return rowField(sc, sessionId, runSeq, "state")
}

/// `HandoffPushQueue.hasRowForRun`: whether the run's row stands for the branch (an older run's push is covered by it).
func hasRow(sc: in CloudAgents.Pg.TenantScope, sessionId: in String, runSeq: in Int): Bool {
  return match CloudAgents.PgStore.HandoffPushQueue.hasRowForRun(sessionId, runSeq, sc) {
    case Ok(b) -> b
    case Err(_) -> false
  }
}

func outcomeCount(sc: in CloudAgents.Pg.TenantScope, sessionId: in String): Int {
  return parseInt(ownerScalarIn(sc.tenantId, "SELECT count(*)::text AS v FROM handoff_push_outcomes WHERE session_id = @p0", [sessionId]))
}

/// Make the row due now, as the owner would after waiting out its backoff (a pending row may only have its due time moved).
func makeDue(sc: in CloudAgents.Pg.TenantScope, sessionId: in String, runSeq: in Int): Unit {
  val n = ownerScalarIn(
    sc.tenantId,
    "WITH u AS (UPDATE handoff_push_queue SET next_attempt_at = now() - interval '1 second' WHERE session_id = @p0 AND run_seq = @p1::integer " +
      "AND state = 'pending' RETURNING 1) SELECT count(*)::text AS v FROM u",
    [sessionId, toString(runSeq)]
  )
  assertEqual(n, "1", "the pending row was made due")
}

/// End a lease the way a crashed worker's would end: in the past.
func expireLease(sc: in CloudAgents.Pg.TenantScope, sessionId: in String, runSeq: in Int): Unit {
  val n = ownerScalarIn(
    sc.tenantId,
    "WITH u AS (UPDATE handoff_push_queue SET claimed_until = now() - interval '1 second' WHERE session_id = @p0 AND run_seq = @p1::integer " +
      "AND state = 'pushing' RETURNING 1) SELECT count(*)::text AS v FROM u",
    [sessionId, toString(runSeq)]
  )
  assertEqual(n, "1", "the pushing row's lease was ended")
}

func keptOutcome(sc: in CloudAgents.Pg.TenantScope, sessionId: in String, runSeq: in Int): String {
  return ownerScalarIn(
    sc.tenantId, "SELECT status || '|' || code || '|' || message AS v FROM handoff_push_outcomes WHERE session_id = @p0 AND run_seq = @p1::integer ORDER BY id DESC LIMIT 1",
    [sessionId, toString(runSeq)]
  )
}

/// An UPDATE as the service role, so its privileges and the trigger apply; true when it was refused.
func appUpdateRefused(sc: in CloudAgents.Pg.TenantScope, assignments: in String, sessionId: in String): Bool {
  val u = match CloudAgents.PgStore.open(sc) {
    case Ok(x) -> x
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  defer {
    CloudAgents.PgStore.release(u)
  }
  return isErr(CloudAgents.PgStore.ex(u, "UPDATE handoff_push_queue SET " + assignments + " WHERE session_id = @p0", [sessionId]))
}

// ─── The table ───────────────────────────────────────────────────────────────
test "migration 0024 creates the queue with forced row-level security, state-column privileges only, and records its version" {
  if not live() {
    return
  }
  assertEqual(CloudAgents.Pg.Schema.latestVersion(), "0031_tenant_platform_mint_keys", "0031 is the latest migration")
  assertEqual(ownerScalar("SELECT count(*)::text AS v FROM public.schema_migrations WHERE version = '0024_handoff_push_queue'", []), "1", "recorded once")
  assertEqual(
    ownerScalar("SELECT (relrowsecurity AND relforcerowsecurity)::text AS v FROM pg_class WHERE oid = 'public.handoff_push_queue'::regclass", []),
    "true", "row-level security is enabled and forced"
  )
  assertEqual(
    ownerScalar(
      "SELECT (has_table_privilege('cloudagents_app', 'public.handoff_push_queue', 'SELECT') AND has_table_privilege('cloudagents_app', 'public.handoff_push_queue', 'INSERT'))::text AS v",
      []
    ),
    "true", "the service role may read and insert"
  )
  assertEqual(
    ownerScalar(
      "SELECT (has_table_privilege('cloudagents_app', 'public.handoff_push_queue', 'UPDATE') OR has_table_privilege('cloudagents_app', 'public.handoff_push_queue', 'DELETE') OR has_table_privilege('cloudagents_app', 'public.handoff_push_queue', 'TRUNCATE'))::text AS v",
      []
    ),
    "false", "but holds no table-wide UPDATE, never DELETE and never TRUNCATE: a row is never lost"
  )
  for column in ["state", "attempts", "next_attempt_at", "claimed_until", "last_code", "last_message"] {
    assertEqual(
      ownerScalar("SELECT has_column_privilege('cloudagents_app', 'public.handoff_push_queue', '" + column + "', 'UPDATE')::text AS v", []),
      "true", "the service role may change " + column
    )
  }
  for column in ["tenant_id", "session_id", "run_seq", "user_id", "repo_url", "branch", "harness", "profile_id"] {
    assertEqual(
      ownerScalar("SELECT has_column_privilege('cloudagents_app', 'public.handoff_push_queue', '" + column + "', 'UPDATE')::text AS v", []),
      "false", "but never " + column + ": what is pushed, and for whom, cannot be redirected"
    )
  }
  assertEqual(
    ownerScalar("SELECT (has_function_privilege('cloudagents_app', 'public.claim_handoff_pushes(integer, integer)', 'EXECUTE') AND NOT has_function_privilege('public', 'public.claim_handoff_pushes(integer, integer)', 'EXECUTE'))::text AS v", []),
    "true", "only the service role may run the claim"
  )
  assertEqual(
    ownerScalar("SELECT (SELECT rolname FROM pg_roles WHERE oid = proowner) AS v FROM pg_proc WHERE proname = 'claim_handoff_pushes'", []),
    "cloudagents_claimer", "owned by the claimer role"
  )
}

test "a queued row is invisible to another tenant, which cannot claim it either" {
  if not live() {
    return
  }
  val a = newScope()
  val b = newScope()
  val sid = newSession()
  assertTrue(enqueue(a, sid, 1), "queued in A")
  assertEqual(
    match CloudAgents.PgStore.HandoffPushQueue.claimOne(b, sid, 1, 600) {
      case Ok(Some(_)) -> "claimed"
      case Ok(None) -> "none"
      case Err(e) -> CloudAgents.Db.dbErrorMessage(e)
    },
    "none", "B cannot claim A's row"
  )
  assertEqual(stateOf(a, sid, 1), "pending", "A's row is untouched")
  // Close it so no row is left due.
  script(sid, ["nothing_to_push|no_commits|nothing"])
  assertTrue(drain(20).claimed >= 1, "the drain takes it")
  assertEqual(stateOf(a, sid, 1), "done", "closed")
}

// ─── The state machine ───────────────────────────────────────────────────────
test "the trigger enforces the states: no skipping the claim, no counting attempts by hand, nothing after the end" {
  if not live() {
    return
  }
  val sc = newScope()
  val sid = newSession()
  assertTrue(enqueue(sc, sid, 1), "queued")
  assertTrue(appUpdateRefused(sc, "state = 'done'", sid), "a pending row is not closed without an attempt")
  assertTrue(appUpdateRefused(sc, "state = 'given_up'", sid), "nor given up")
  assertTrue(appUpdateRefused(sc, "state = 'bogus'", sid), "nor an unknown state")
  assertTrue(appUpdateRefused(sc, "attempts = attempts + 1", sid), "attempts do not move on their own")
  assertTrue(appUpdateRefused(sc, "state = 'pushing', attempts = attempts + 2", sid), "a claim counts exactly one attempt")
  assertTrue(appUpdateRefused(sc, "state = 'pushing'", sid), "and a claim that does not count one is refused")
  assertTrue(appUpdateRefused(sc, "branch = 'rf/OTHER-1-x'", sid), "the branch cannot be redirected")
  assertTrue(appUpdateRefused(sc, "repo_url = 'https://github.com/evil/repo'", sid), "nor the repository")
  assertTrue(appUpdateRefused(sc, "run_seq = 9", sid), "nor the run")
  assertTrue(appUpdateRefused(sc, "session_id = 'other'", sid), "nor the session")
  // A real claim, then each way out.
  val job = match CloudAgents.PgStore.HandoffPushQueue.claimOne(sc, sid, 1, 600) {
    case Ok(Some(j)) -> j
    case _ -> panic("expected a claim")
  }
  assertEqualInt(job.attempts, 1, "the claim counted the attempt")
  assertEqual(job.priorState, "pending", "of a pending row")
  assertEqual(stateOf(sc, sid, 1), "pushing", "now pushing")
  assertTrue(appUpdateRefused(sc, "attempts = 0", sid), "attempts never go back")
  assertTrue(appUpdateRefused(sc, "attempts = attempts + 1", sid), "nor forward by hand")
  // Close it, then it is final.
  val outcome = FinalOutcome(keep = false, status = "failed", code = "x", message = "", prNumber = "", prUrl = "", sha = "", commits = -1)
  assertTrue(
    match CloudAgents.PgStore.HandoffPushQueue.finish(sc, job.id, sid, 1, branch, "given_up", outcome) {
      case Ok(b) -> b
      case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
    },
    "closed once"
  )
  assertTrue(appUpdateRefused(sc, "state = 'pending'", sid), "a given-up row is final")
  assertTrue(appUpdateRefused(sc, "state = 'pushing'", sid), "also not claimed again")
  assertTrue(appUpdateRefused(sc, "last_message = 'edited'", sid), "and not edited")
  assertFalse(
    match CloudAgents.PgStore.HandoffPushQueue.finish(sc, job.id, sid, 1, branch, "done", outcome) {
      case Ok(b) -> b
      case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
    },
    "a second ending changes nothing"
  )
  assertEqual(stateOf(sc, sid, 1), "given_up", "the first ending stands")
  assertTrue(isNotEmpty(rowField(sc, sid, 1, "finished_at")), "and is timed")
}

func isNotEmpty(s: in String): Bool {
  return s.length.toInt() > 0
}

// ─── The queue ───────────────────────────────────────────────────────────────
test "one row per run: queueing a run again adds nothing" {
  if not live() {
    return
  }
  val sc = newScope()
  val sid = newSession()
  assertTrue(enqueue(sc, sid, 1), "the first is queued")
  assertFalse(enqueue(sc, sid, 1), "the second adds nothing")
  assertTrue(enqueue(sc, sid, 2), "the next run has its own row")
  assertEqual(ownerScalarIn(sc.tenantId, "SELECT count(*)::text AS v FROM handoff_push_queue WHERE session_id = @p0", [sid]), "2", "two rows for two runs")
  script(sid, ["nothing_to_push|no_commits|nothing"])
  val r = drain(20)
  assertTrue(r.closed >= 2, "both are closed by the drain")
  assertEqualInt(countOf(sid), 2, "one attempt each")
}

// ─── A push that works ───────────────────────────────────────────────────────
test "a push that opens its draft is closed once with its outcome, and is never attempted again" {
  if not live() {
    return
  }
  val sc = newScope()
  val sid = newSession()
  assertTrue(enqueue(sc, sid, 1), "queued")
  // Before the drain nothing has happened: no outcome, one pending row.
  assertEqual(stateOf(sc, sid, 1), "pending", "pending")
  assertEqualInt(outcomeCount(sc, sid), 0, "no outcome yet")
  script(sid, ["draft_opened|ok|"])
  val r = drain(20)
  assertTrue(r.closed >= 1, "closed")
  assertEqualInt(countOf(sid), 1, "one attempt")
  assertEqual(stateOf(sc, sid, 1), "done", "done")
  assertEqual(rowField(sc, sid, 1, "attempts"), "1", "one attempt counted")
  assertEqualInt(outcomeCount(sc, sid), 1, "one outcome")
  assertEqual(keptOutcome(sc, sid, 1), "draft_opened|ok|", "the draft pull request")
  assertEqual(ownerScalarIn(sc.tenantId, "SELECT pr_number AS v FROM handoff_push_outcomes WHERE session_id = @p0", [sid]), "7", "its number")
  // Draining again takes nothing of this row: no second token for a push that succeeded.
  drain(20)
  assertEqualInt(countOf(sid), 1, "still one attempt")
  assertEqualInt(outcomeCount(sc, sid), 1, "still one outcome")
  // The row cannot be queued again either.
  assertFalse(enqueue(sc, sid, 1), "not queued again")
}

test "a branch that is pushed with no pull request is closed, not retried: no second token for a push that reached GitHub" {
  if not live() {
    return
  }
  val sc = newScope()
  val sid = newSession()
  assertTrue(enqueue(sc, sid, 1), "queued")
  script(sid, ["pushed_no_pr|pr_failed|opening the draft pull request: GitHub answered 422"])
  assertTrue(drain(20).closed >= 1, "closed")
  assertEqual(stateOf(sc, sid, 1), "done", "done")
  assertEqual(keptOutcome(sc, sid, 1), "pushed_no_pr|pr_failed|opening the draft pull request: GitHub answered 422", "kept")
  drain(20)
  assertEqualInt(countOf(sid), 1, "attempted once")
}

test "a branch with nothing to push is closed" {
  if not live() {
    return
  }
  val sc = newScope()
  val sid = newSession()
  assertTrue(enqueue(sc, sid, 1), "queued")
  script(sid, ["nothing_to_push|no_commits|no commits"])
  assertTrue(drain(20).closed >= 1, "closed")
  assertEqual(stateOf(sc, sid, 1), "done", "done")
  assertEqualInt(outcomeCount(sc, sid), 1, "its outcome is kept")
}

// ─── A bounded retry ─────────────────────────────────────────────────────────
test "a failure that could be cured is retried after a wait, then succeeds, and the summary never says not pushed in between" {
  if not live() {
    return
  }
  val sc = newScope()
  val sid = newSession()
  assertTrue(enqueue(sc, sid, 1), "queued")
  script(sid, ["failed|push_container|Docker API error creating push container", "draft_opened|ok|"])
  val first = drain(20)
  assertTrue(first.retried >= 1, "the first attempt is retried")
  assertEqualInt(countOf(sid), 1, "one attempt so far")
  assertEqual(stateOf(sc, sid, 1), "pending", "back in the queue")
  assertEqual(rowField(sc, sid, 1, "attempts"), "1", "one attempt counted")
  assertEqual(rowField(sc, sid, 1, "last_code"), "push_container", "its failure is kept")
  assertEqualInt(outcomeCount(sc, sid), 0, "no outcome: the push has not ended")
  // It waits: the next drain does not take it.
  drain(20)
  assertEqualInt(countOf(sid), 1, "not attempted before its wait is over")
  // (The summary's view of an open row needs a real session row; tests/handoff_summary_store_tests.l covers it.)
  // The wait is over.
  makeDue(sc, sid, 1)
  val second = drain(20)
  assertTrue(second.closed >= 1, "the second attempt closes it")
  assertEqualInt(countOf(sid), 2, "two attempts")
  assertEqual(stateOf(sc, sid, 1), "done", "done")
  assertEqual(rowField(sc, sid, 1, "attempts"), "2", "two attempts counted")
  assertEqual(keptOutcome(sc, sid, 1), "draft_opened|ok|", "the outcome of the attempt that worked")
  assertEqualInt(outcomeCount(sc, sid), 1, "a failed attempt left no outcome row behind")
  drain(20)
  assertEqualInt(countOf(sid), 2, "and it is not attempted a third time")
}

test "a push that keeps failing ends after its attempts in a failed outcome, and is never attempted again" {
  if not live() {
    return
  }
  val sc = newScope()
  val sid = newSession()
  assertTrue(enqueue(sc, sid, 1), "queued")
  assertTrue(hasRow(sc, sid, 1), "an open row stands for the branch")
  script(sid, ["failed|push_container|the container did not run"])
  var n = 1
  while n <= CloudAgents.HandoffPushQueue.maxAttempts {
    val r = drain(20)
    assertEqualInt(countOf(sid), n, "attempt " + toString(n) + " was made")
    if n < CloudAgents.HandoffPushQueue.maxAttempts {
      assertTrue(r.retried >= 1, "attempt " + toString(n) + " is retried")
      assertEqual(stateOf(sc, sid, 1), "pending", "waiting")
      assertEqualInt(outcomeCount(sc, sid), 0, "no outcome while it can still be retried")
      makeDue(sc, sid, 1)
    } else {
      assertTrue(r.gaveUp >= 1, "the last attempt gives up")
    }
    n = n + 1
  }
  assertEqual(stateOf(sc, sid, 1), "given_up", "given up")
  assertFalse(hasRow(sc, sid, 1), "a given-up row no longer covers the branch for an older run (#1487)")
  assertEqual(rowField(sc, sid, 1, "attempts"), toString(CloudAgents.HandoffPushQueue.maxAttempts), "all attempts counted, none beyond")
  assertEqualInt(outcomeCount(sc, sid), 1, "one terminal outcome")
  val kept = keptOutcome(sc, sid, 1)
  assertTrue(kept.startsWith("failed|push_container|"), "a failed outcome the summary understands: " + kept)
  assertTrue(kept.contains("gave up after 4 attempts"), "that says how many tries it had: " + kept)
  drain(20)
  assertEqualInt(countOf(sid), CloudAgents.HandoffPushQueue.maxAttempts, "no attempt beyond the bound")
}

test "a token mint that fails is retried within the same bound, and ends refused" {
  if not live() {
    return
  }
  val sc = newScope()
  val sid = newSession()
  assertTrue(enqueue(sc, sid, 1), "queued")
  script(sid, ["refused|app_token_failed|no GitHub App token for this run (GitHub answered 500), so it was not started"])
  var n = 1
  while n <= CloudAgents.HandoffPushQueue.maxAttempts {
    drain(20)
    if n < CloudAgents.HandoffPushQueue.maxAttempts {
      makeDue(sc, sid, 1)
    }
    n = n + 1
  }
  assertEqualInt(countOf(sid), CloudAgents.HandoffPushQueue.maxAttempts, "the bounded number of attempts")
  assertEqual(stateOf(sc, sid, 1), "given_up", "given up")
  assertTrue(keptOutcome(sc, sid, 1).startsWith("refused|app_token_failed|"), "a refused outcome: " + keptOutcome(sc, sid, 1))
}

// ─── Failures that end the push at once ──────────────────────────────────────
test "a refusal by policy ends the push on the first attempt and is kept" {
  if not live() {
    return
  }
  val sc = newScope()
  val sid = newSession()
  assertTrue(enqueue(sc, sid, 1), "queued")
  script(sid, ["refused|frozen|frozen by the operator"])
  assertTrue(drain(20).gaveUp >= 1, "ended")
  assertEqual(stateOf(sc, sid, 1), "given_up", "given up")
  assertEqual(rowField(sc, sid, 1, "attempts"), "1", "one attempt")
  assertEqual(keptOutcome(sc, sid, 1), "refused|frozen|frozen by the operator", "kept as refused")
  drain(20)
  assertEqualInt(countOf(sid), 1, "never attempted again")
}

test "a rejected push is not retried" {
  if not live() {
    return
  }
  val sc = newScope()
  val sid = newSession()
  assertTrue(enqueue(sc, sid, 1), "queued")
  script(sid, ["failed|push_rejected|the branch was not pushed (push_rejected)"])
  assertTrue(drain(20).gaveUp >= 1, "ended")
  assertEqual(keptOutcome(sc, sid, 1), "failed|push_rejected|the branch was not pushed (push_rejected)", "kept without a retry note")
  assertEqualInt(countOf(sid), 1, "one attempt")
}

test "a refusal of a second push of a run, and a skipped session, are closed without replacing any outcome" {
  if not live() {
    return
  }
  val sc = newScope()
  val sid = newSession()
  val sid2 = newSession()
  assertTrue(enqueue(sc, sid, 1), "queued")
  assertTrue(enqueue(sc, sid2, 1), "queued")
  script(sid, ["refused|already_pushed|this run's branch was already pushed once"])
  script(sid2, ["skipped|not_handoff|not a hand-off session"])
  drain(20)
  assertEqual(stateOf(sc, sid, 1), "given_up", "the second push of a run ends")
  assertEqual(stateOf(sc, sid2, 1), "done", "a skipped session is closed")
  assertEqualInt(outcomeCount(sc, sid), 0, "no outcome row for the refusal of a repeat")
  assertEqualInt(outcomeCount(sc, sid2), 0, "no outcome row for a skip")
}

// ─── A lost worker ───────────────────────────────────────────────────────────
test "a push whose worker was lost is closed as interrupted and never attempted again" {
  if not live() {
    return
  }
  val sc = newScope()
  val sid = newSession()
  assertTrue(enqueue(sc, sid, 1), "queued")
  script(sid, ["draft_opened|ok|"])
  // A worker claims it, and is lost: the row stays pushing with its attempt counted.
  val job = match CloudAgents.PgStore.HandoffPushQueue.claimOne(sc, sid, 1, 600) {
    case Ok(Some(j)) -> j
    case _ -> panic("expected a claim")
  }
  assertEqualInt(job.attempts, 1, "attempt one is counted before anything else happens")
  // While the lease holds, no drain takes it.
  drain(20)
  assertEqualInt(countOf(sid), 0, "a live lease is respected")
  assertEqual(stateOf(sc, sid, 1), "pushing", "still pushing")
  // The lease runs out.
  expireLease(sc, sid, 1)
  val r = drain(20)
  assertTrue(r.interrupted >= 1, "the drain closes it as interrupted")
  assertEqualInt(countOf(sid), 0, "and does NOT attempt it: its result is unknown, so no second token")
  assertEqual(stateOf(sc, sid, 1), "given_up", "given up")
  assertEqual(rowField(sc, sid, 1, "attempts"), "1", "attempts unchanged")
  val kept = keptOutcome(sc, sid, 1)
  assertTrue(kept.startsWith("failed|interrupted|"), "a failed outcome with a stable code: " + kept)
  assertTrue(kept.contains("not tried again"), "that says so: " + kept)
  drain(20)
  assertEqualInt(countOf(sid), 0, "never attempted afterwards")
  assertEqualInt(outcomeCount(sc, sid), 1, "one outcome")
}

test "the outcome and the end of the push are one transaction: a bad outcome leaves the row pushing" {
  if not live() {
    return
  }
  val sc = newScope()
  val sid = newSession()
  assertTrue(enqueue(sc, sid, 1), "queued")
  val job = match CloudAgents.PgStore.HandoffPushQueue.claimOne(sc, sid, 1, 600) {
    case Ok(Some(j)) -> j
    case _ -> panic("expected a claim")
  }
  val bad = FinalOutcome(keep = true, status = "not_a_status", code = "x", message = "", prNumber = "", prUrl = "", sha = "", commits = -1)
  val r = CloudAgents.PgStore.HandoffPushQueue.finish(sc, job.id, sid, 1, branch, "done", bad)
  assertTrue(isErr(r), "the outcome is refused")
  assertEqual(stateOf(sc, sid, 1), "pushing", "so the row did not close without it")
  assertEqualInt(outcomeCount(sc, sid), 0, "and no outcome was written")
  // Close it for real so no row is left behind.
  expireLease(sc, sid, 1)
  script(sid, ["draft_opened|ok|"])
  assertTrue(drain(20).interrupted >= 1, "closed as interrupted")
}

// ─── The drain's size ────────────────────────────────────────────────────────
test "a drain takes at most its limit, the rest wait for the next" {
  if not live() {
    return
  }
  val sc = newScope()
  val a = newSession()
  val b = newSession()
  val c = newSession()
  for sid in [a, b, c] {
    assertTrue(enqueue(sc, sid, 1), "queued")
    script(sid, ["nothing_to_push|no_commits|nothing"])
  }
  val first = drain(2)
  assertEqualInt(first.claimed, 2, "two claimed")
  val second = drain(20)
  assertTrue(second.claimed >= 1, "the rest on the next")
  assertEqualInt(countOf(a) + countOf(b) + countOf(c), 3, "each attempted once")
}

// ─── What the end of a run queues ────────────────────────────────────────────
func seedSession(sc: in CloudAgents.Pg.TenantScope, sessionId: in String, assignments: in String): Unit {
  match CloudAgents.SessionStore.addSession(
    makeAgentSession(
      sessionId = sessionId, repoUrl = repo, branch = branch, containerId = "", harness = "claude", model = "claude-opus-4-8", nativeSessionId = sessionId
    ),
    sc
  ) {
    case Ok(_) -> ()
    case Err(e) -> panic("addSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  val u = match CloudAgents.PgStore.open(sc) {
    case Ok(x) -> x
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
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

test "the end of a hand-off run queues one row for the run in progress, and only a hand-off session's" {
  if not live() {
    return
  }
  val handoff = newScope()
  val plainUser = "t-drain-plain-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(plainUser) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val plain = CloudAgents.Pg.personalScope(plainUser)
  val sidP = newSession()
  CloudAgents.HandoffPushDrain.enqueueRun(plain, sidP, repo, "claude/work", "claude", "")
  assertEqual(ownerScalarIn(plain.tenantId, "SELECT count(*)::text AS v FROM handoff_push_queue WHERE session_id = @p0", [sidP]), "0", "an ordinary session queues nothing")
  assertTrue(handoff.userId.startsWith("handoff:"), "the scope's owner is a hand-off owner")
  // No session row: the run number cannot be read, so nothing is queued and nothing throws.
  val sidNone = newSession()
  CloudAgents.HandoffPushDrain.enqueueRun(handoff, sidNone, repo, branch, "claude", "")
  assertEqual(ownerScalarIn(handoff.tenantId, "SELECT count(*)::text AS v FROM handoff_push_queue WHERE session_id = @p0", [sidNone]), "0", "an unreadable run queues nothing")
  // A session RUNNING as run 5 queues run 5, once, however often the end of the run asks.
  val sid = newSession()
  seedSession(handoff, sid, "status = 'RUNNING', run_seq = 5")
  CloudAgents.HandoffPushDrain.enqueueRun(handoff, sid, repo, branch, "claude", "prof-1")
  CloudAgents.HandoffPushDrain.enqueueRun(handoff, sid, repo, branch, "claude", "prof-1")
  assertEqual(ownerScalarIn(handoff.tenantId, "SELECT count(*)::text AS v FROM handoff_push_queue WHERE session_id = @p0", [sid]), "1", "one row")
  assertEqual(rowField(handoff, sid, 5, "run_seq"), "5", "for the run in progress")
  assertEqual(rowField(handoff, sid, 5, "profile_id"), "prof-1", "with the run's profile")
  assertEqual(rowField(handoff, sid, 5, "user_id"), handoff.userId, "and its owner")
  assertEqual(rowField(handoff, sid, 5, "branch"), branch, "and its branch")
  // An ended run (IDLE) is the latest run, still queued.
  val sid2 = newSession()
  seedSession(handoff, sid2, "status = 'IDLE', run_seq = 2")
  CloudAgents.HandoffPushDrain.enqueueRun(handoff, sid2, repo, branch, "claude", "")
  assertEqual(stateOf(handoff, sid2, 2), "pending", "queued against the latest run")
  script(sid, ["nothing_to_push|no_commits|nothing"])
  script(sid2, ["nothing_to_push|no_commits|nothing"])
  assertTrue(drain(20).closed >= 2, "both closed")
}
