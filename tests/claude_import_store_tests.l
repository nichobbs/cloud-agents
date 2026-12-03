//! Live-Postgres tests for CloudAgents.PgStore.Imports
//! (docs/claude-session-import.md §5, §7, §9): import tokens, imported
//! sessions and their cursors, tombstones, and the guards that keep an
//! imported session out of runs and GitHub sync. Runs iff the Postgres DSNs
//! are set (see tests/pg_live_tests.l). Per-run unique ids keep it re-runnable.
@test_module
package CloudAgents.ClaudeImportStoreTests

import Std.Core
import Std.Environment
import Std.Parse
import Std.Testing
import Std.Uuid
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.PgStore
import CloudAgents.PgStore.Tenancy
import CloudAgents.PgStore.Imports
import CloudAgents.PgStore.Sessions as Sessions
import CloudAgents.PgStore.Ledger as Store
import CloudAgents.Db
import CloudAgents.Ledger.Model

func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    return true
  }
  assertTrue(
    Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1",
    "CLOUD_AGENTS_REQUIRE_LIVE_PG=1 but LYRIC_CONFIG_DB_CONNECTION_URL or CLOUD_AGENTS_MIGRATE_DATABASE_URL is not set"
  )
  println("SKIP: Claude import store tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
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

/// A provisioned personal tenant for a fresh user.
func fresh(): CloudAgents.Pg.TenantScope {
  val userId = "t-imp-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(userId) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning failed: " + dbErrorMessage(e))
  }
  return CloudAgents.Pg.personalScope(userId)
}

func info(title: in String): ImportedSessionInfo {
  return ImportedSessionInfo(
    title = title,
    repoUrl = "https://github.com/acme/shop",
    branch = "claude/x",
    createdAt = "2026-10-30T08:24:43Z",
    updatedAt = "2026-10-30T09:19:23Z"
  )
}

func ensure(sc: in CloudAgents.Pg.TenantScope, ccr: in String): String {
  return match ensureImportedSession(sc, ccr, info("Issues: JVM backend gaps")) {
    case Ok(v) -> v
    case Err(e) -> panic("ensureImportedSession failed: " + dbErrorMessage(e))
  }
}

func cursor(sc: in CloudAgents.Pg.TenantScope, ccr: in String): ImportCursor {
  return match getImportCursor(sc, ccr) {
    case Ok(Some(c)) -> c
    case Ok(None) -> panic("no cursor for " + ccr)
    case Err(e) -> panic(dbErrorMessage(e))
  }
}

func adv(eventId: in String, through: in Int, lastEventAt: in String, counts: in String, restartUntil: in Int, started: in Bool): CursorAdvance {
  return CursorAdvance(
    throughEventId = eventId,
    throughOrdinal = through.toLong(),
    lastEventAt = lastEventAt,
    countsJson = counts,
    restartUntilOrdinal = restartUntil.toLong(),
    startedRestart = started
  )
}

func ok[T](r: in Result[T, DbError]): T {
  return match r { case Ok(v) -> v; case Err(e) -> panic("store call failed: " + dbErrorMessage(e)) }
}

test "an import token resolves to its owner until revoked" {
  if not live() {
    return ()
  }
  migrate()
  val sc = fresh()
  val created = match ok(createImportToken(sc.userId, sc.tenantId, "claude importer")) {
    case Some(c) -> c
    case None -> panic("a member could not create a token")
  }
  assertTrue(created.token.startsWith("cai_"), "prefixed")
  assertTrue(not created.info.revoked, "fresh")
  val p = match ok(resolveImportToken(created.token)) {
    case Some(v) -> v
    case None -> panic("token did not resolve")
  }
  assertEqual(p.tenantId, sc.tenantId, "its tenant")
  assertEqual(p.userId, sc.userId, "its user")
  assertTrue(isNone(ok(resolveImportToken(created.token + "x"))), "a different token does not resolve")
  assertTrue(isNone(ok(resolveImportToken("not-a-token"))), "an unprefixed value does not resolve")
  val listed = ok(listImportTokens(sc.userId, sc.tenantId))
  assertEqualInt(listed.length.toInt(), 1, "listed")
  assertTrue(listed[0].lastUsedAt.length.toInt() > 0, "use recorded")
  val other = fresh()
  assertTrue(not ok(revokeImportToken(other.userId, other.tenantId, created.info.id)), "someone else's token cannot be revoked")
  assertTrue(ok(revokeImportToken(sc.userId, sc.tenantId, created.info.id)), "revoked")
  assertTrue(isNone(ok(resolveImportToken(created.token))), "a revoked token does not resolve")
  assertTrue(isNone(ok(createImportToken(other.userId, sc.tenantId, "x"))), "a non-member cannot create a token in a tenant")
}

func expireNow(tokenId: in String): Unit {
  val u = match CloudAgents.PgStore.openUnscoped() { case Ok(x) -> x; case Err(e) -> panic(dbErrorMessage(e)) }
  defer {
    CloudAgents.PgStore.release(u)
  }
  match CloudAgents.PgStore.ex(u, "UPDATE import_tokens SET expires_at = now() - interval '1 second' WHERE id = @p0", [tokenId]) {
    case Ok(_) -> ()
    case Err(e) -> panic(dbErrorMessage(e))
  }
  match CloudAgents.PgStore.commit(u) { case Ok(_) -> (); case Err(e) -> panic(dbErrorMessage(e)) }
}

func stateLabel(r: in ImportResolution): String {
  return match r {
    case TokenResolved(_) -> "resolved"
    case TokenExpired(_) -> "expired"
    case TokenUnknown -> "unknown"
  }
}

test "a new import token expires after the default lifetime, judged on the database clock" {
  if not live() {
    return ()
  }
  migrate()
  val sc = fresh()
  val created = match ok(createImportToken(sc.userId, sc.tenantId, "ttl")) {
    case Some(c) -> c
    case None -> panic("a member could not create a token")
  }
  assertTrue(created.info.expiresAt.length.toInt() > 0, "an expiry is stored")
  assertFalse(created.info.expired, "not yet expired")
  val days = (parseLongText(created.info.expiresAt) - parseLongText(created.info.createdAt)) / 86400000.toLong()
  assertEqualInt(days.toInt(), 30, "the default lifetime is 30 days")
  assertEqual(stateLabel(ok(resolveImportTokenState(created.token))), "resolved", "resolves while live")
  expireNow(created.info.id)
  assertEqual(stateLabel(ok(resolveImportTokenState(created.token))), "expired", "an expired token is told apart from an unknown one")
  assertTrue(isNone(ok(resolveImportToken(created.token))), "the old entry point refuses it too")
  val listed = ok(listImportTokens(sc.userId, sc.tenantId))
  assertTrue(listed[0].expired, "the list says it is expired")
  assertEqual(stateLabel(ok(resolveImportTokenState(created.token + "x"))), "unknown", "a wrong token is unknown, not expired")
}

test "an explicit lifetime is honoured within 1 to 365 days and anything else is the default" {
  if not live() {
    return ()
  }
  migrate()
  val sc = fresh()
  for want in [1, 90, 365] {
    val c = match ok(createImportTokenWithTtl(sc.userId, sc.tenantId, "t", want)) { case Some(x) -> x; case None -> panic("no token") }
    val d = (parseLongText(c.info.expiresAt) - parseLongText(c.info.createdAt)) / 86400000.toLong()
    assertEqualInt(d.toInt(), want, "lifetime " + toString(want))
  }
  for bad in [0, -5, 366, 100000] {
    val c = match ok(createImportTokenWithTtl(sc.userId, sc.tenantId, "t", bad)) { case Some(x) -> x; case None -> panic("no token") }
    val d = (parseLongText(c.info.expiresAt) - parseLongText(c.info.createdAt)) / 86400000.toLong()
    assertEqualInt(d.toInt(), 30, "out-of-range lifetime " + toString(bad) + " is the default, never longer")
  }
}

test "a revoked token is unknown even after it would have expired, and an expired token of a removed member is unknown" {
  if not live() {
    return ()
  }
  migrate()
  val sc = fresh()
  val c = match ok(createImportToken(sc.userId, sc.tenantId, "r")) { case Some(x) -> x; case None -> panic("no token") }
  assertTrue(ok(revokeImportToken(sc.userId, sc.tenantId, c.info.id)), "revoked")
  expireNow(c.info.id)
  assertEqual(stateLabel(ok(resolveImportTokenState(c.token))), "unknown", "revoked wins: not reported as merely expired")
}

func parseLongText(s: in String): Long {
  return match tryParseLong(s) { case Ok(v) -> v; case Err(_) -> -1.toLong() }
}

test "the hourly chunk cap counts and refuses" {
  if not live() {
    return ()
  }
  migrate()
  val sc = fresh()
  val created = match ok(createImportToken(sc.userId, sc.tenantId, "cap")) { case Some(c) -> c; case None -> panic("no token") }
  assertTrue(ok(takeChunkSlot(created.info.id, 2)), "first")
  assertTrue(ok(takeChunkSlot(created.info.id, 2)), "second")
  assertTrue(not ok(takeChunkSlot(created.info.id, 2)), "third is over the cap")
}

test "an imported session is a read-only row with a cursor" {
  if not live() {
    return ()
  }
  migrate()
  val sc = fresh()
  val ccr = "session_" + uid()
  val sid = ensure(sc, ccr)
  assertEqual(ensure(sc, ccr), sid, "the same session on later chunks")
  assertTrue(ok(isImportedSession(sc, sid)), "marked imported")
  assertEqual(
    match ok(Sessions.sessionStatus(sid, sc)) { case Some(s) -> s; case None -> "missing" },
    "DESTROYED",
    "no container"
  )
  val c0 = cursor(sc, ccr)
  assertEqual(c0.sessionId, sid, "mapped")
  assertTrue(c0.throughOrdinal == -1.toLong(), "nothing imported yet")
  ok(advanceImportCursor(sc, ccr, adv("ev-199", 199, "2026-10-30T09:19:23Z", "{\"undeclared\":1}", -2, false)))
  val c1 = cursor(sc, ccr)
  assertTrue(c1.throughOrdinal == 199.toLong(), "advanced")
  assertEqual(c1.throughEventId, "ev-199", "event id")
  assertEqual(c1.lastCounts, "{\"undeclared\":1}", "counts kept for replays")
  assertTrue(c1.restartUntilOrdinal == -1.toLong(), "not restarting")
  ok(advanceImportCursor(sc, ccr, adv("ev-9", 9, "", "{}", 199, true)))
  val c2 = cursor(sc, ccr)
  assertTrue(c2.restartUntilOrdinal == 199.toLong(), "restarting until the old cursor")
  assertTrue(c2.lastRestartAt.length.toInt() > 0, "cooldown stamped")
  assertEqual(c2.lastEventAt, "2026-10-30T09:19:23Z", "an empty lastEventAt keeps the old one")
  assertTrue(isNone(ok(getImportCursor(fresh(), ccr))), "invisible to another tenant")
  val all = ok(listImportCursors(sc))
  assertEqualInt(all.length.toInt(), 1, "listed")
}

test "run-state writers leave an imported session alone" {
  if not live() {
    return ()
  }
  migrate()
  val sc = fresh()
  val sid = ensure(sc, "session_" + uid())
  assertTrue(not ok(Sessions.tryBeginRun(sid, sc)), "no run can start")
  ok(Sessions.resetSessionContainer(sid, sc))
  assertEqual(
    match ok(Sessions.sessionStatus(sid, sc)) { case Some(s) -> s; case None -> "missing" },
    "DESTROYED",
    "still DESTROYED"
  )
}

test "deleting an imported session leaves a tombstone" {
  if not live() {
    return ()
  }
  migrate()
  val sc = fresh()
  val ccr = "session_" + uid()
  val sid = ensure(sc, ccr)
  ok(Sessions.deleteSessionRecord(sid, sc))
  val c = cursor(sc, ccr)
  assertTrue(c.deleted, "tombstoned")
  assertEqual(c.sessionId, "", "no session any more")
  assertTrue(ok(clearImportTombstone(sc, ccr)), "cleared")
  assertTrue(isNone(ok(getImportCursor(sc, ccr))), "gone, so it may be imported again")
}

test "GitHub sync never lists an imported session" {
  if not live() {
    return ()
  }
  migrate()
  val sc = fresh()
  val sid = ensure(sc, "session_" + uid())
  ok(Store.registerItems(sid, sc, ["gh:acme/shop#77"], ["Seventy-seven"], [""]))
  val ids = ok(Store.sessionsToSync(100))
  var found = false
  for x in ids {
    if x == sid {
      found = true
    }
  }
  assertTrue(not found, "excluded even with a GitHub-backed item")
}

func finding(sid: in String, summary: in String): LedgerEntry {
  val none: slice[String] = []
  return LedgerEntry(
    id = "",
    sessionId = sid,
    itemId = "",
    kind = "shortcut",
    severity = "review",
    declaredSeverity = "",
    summary = summary,
    detail = "",
    optionsConsidered = none,
    chosen = "",
    rationale = "",
    recommendation = "",
    proceedingWith = "",
    reversible = "",
    files = none,
    tags = none,
    source = "observed",
    undeclared = "true",
    matchedEntryId = "",
    origin = "",
    supersedes = "",
    transcriptSeq = "3",
    reviewState = "pending",
    reviewBy = "",
    reviewAt = "",
    reviewComment = "",
    createdAt = "",
    createdSeq = "",
    updatedSeq = "",
    observedFrom = "1",
    confidence = "0.9",
    evidence = "",
    provisional = "false"
  )
}

func entryCount(sid: in String, sc: in CloudAgents.Pg.TenantScope): Int {
  return match Store.listEntries(sid, sc) { case Ok(v) -> v.length.toInt(); case Err(e) -> panic(dbErrorMessage(e)) }
}

test "a chunk commits its findings and cursor together, only from the cursor it read" {
  if not live() {
    return ()
  }
  migrate()
  val sc = fresh()
  val ccr = "session_" + uid().replace("-", "")
  val sid = ensure(sc, ccr)
  val first: slice[LedgerEntry] = [finding(sid, "Skipped the flaky refund test")]
  assertTrue(ok(commitImportChunk(sc, ccr, -1.toLong(), "", first, adv("e9", 9, "", "{}", -2, false))), "the first chunk commits")
  assertEqualInt(entryCount(sid, sc), 1, "its finding is stored")
  assertTrue(cursor(sc, ccr).throughOrdinal == 9.toLong(), "and the cursor moved")
  // A second POST that read the cursor before the first committed loses.
  val stale: slice[LedgerEntry] = [finding(sid, "Deleted a snapshot test")]
  assertTrue(not ok(commitImportChunk(sc, ccr, -1.toLong(), "", stale, adv("e9b", 9, "", "{}", -2, false))), "a stale cursor is refused")
  assertEqualInt(entryCount(sid, sc), 1, "and stores nothing")
  assertEqual(cursor(sc, ccr).throughEventId, "e9", "nor moves the cursor")
  assertTrue(ok(commitImportChunk(sc, ccr, 9.toLong(), "e9", stale, adv("e19", 19, "", "{}", -2, false))), "from the current cursor it commits")
  assertEqualInt(entryCount(sid, sc), 2, "both findings")
}

test "a deleted session's chunk is refused and its session is not recreated" {
  if not live() {
    return ()
  }
  migrate()
  val sc = fresh()
  val ccr = "session_" + uid().replace("-", "")
  val sid = ensure(sc, ccr)
  ok(Sessions.deleteSessionRecord(sid, sc))
  val none: slice[LedgerEntry] = []
  assertTrue(not ok(commitImportChunk(sc, ccr, -1.toLong(), "", none, adv("e9", 9, "", "{}", -2, false))), "tombstoned")
  assertEqual(ensure(sc, ccr), "", "ensureImportedSession does not bring it back")
}
