//! Browser sessions over live Postgres (docs/browser-sessions.md): the store (hash-only
//! storage, the GitHub token encrypted at rest, expiry, idle, revocation, listing), the
//! authentication path through the real `admitRequestFull` (a cookie admits, an unknown
//! id is charged to the source, an ended one is not, CSRF is required for unsafe
//! methods only, bearer paths are unchanged, the organisation header is still checked,
//! the whitelist is re-applied, a frozen user keeps the session), the GitHub
//! revalidation branches with a fake identity fetcher, logout, the user's own list and
//! the operator's revoke, and the audit rows. Every test uses its own user and source
//! address.
@test_module
package CloudAgents.WebSessionLiveTests

import Std.Core
import Db as LyricDb
import Std.Environment
import Std.Testing
import Std.Uuid
import Web
import CloudAgents
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.Crypto
import CloudAgents.Db
import CloudAgents.Repository
import CloudAgents.Scope
import CloudAgents.Freeze
import CloudAgents.OAuth
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.PgStore.Freezes
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.SecurityEvents
import CloudAgents.PgStore.Tenancy
import CloudAgents.PgStore.WebSessions
import CloudAgents.SecurityEvents
import CloudAgents.WebSession
import CloudAgents.WebSessionHandlers
import extern System.Environment as Env

val testKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    migrate()
    Env.SetEnvironmentVariable("ENCRYPTION_KEY", testKey)
    resetEnv()
    return true
  }
  assertTrue(
    Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1",
    "CLOUD_AGENTS_REQUIRE_LIVE_PG=1 but LYRIC_CONFIG_DB_CONNECTION_URL or CLOUD_AGENTS_MIGRATE_DATABASE_URL is not set"
  )
  println("SKIP: browser session tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
  return false
}

/// OAuth on, open sign-up, plain-HTTP cookies, no operator token, default limits.
func resetEnv(): Unit {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MAINTENANCE_TOKEN", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "fixture-client-id")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "fixture-client-secret")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_WHITELIST", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "1")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_TRUSTED_PROXY_HOPS", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_COOKIE_SECURE", "0")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ACCEPT_GITHUB_BEARER", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_SESSION_TTL_HOURS", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_SESSION_IDLE_HOURS", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ALLOWED_ORIGINS", "")
  Env.SetEnvironmentVariable("CLOUDAGENTS_IMPORTS_ENABLED", "")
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

func ownerSql(stmtText: in String, params: in slice[String]): Unit {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  match conn.execute(LyricDb.sql(stmtText), params) {
    case Ok(_) -> ()
    case Err(e) -> panic(stmtText + ": " + e.message)
  }
}

func uid(): String {
  return Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

/// Exactly `n` decimal digits derived from a UUID string. Every hex character
/// maps to one digit (0-9 stay, a-f become 0-5), so a UUID with few decimal
/// characters (about one in 3000 for 11 of 32) can no longer leave the result
/// short and make a later `substring` throw ArgumentOutOfRange. Input shorter
/// than `n` is padded with zeros.
func digitsFromUuid(uuid: in String, n: in Int): String {
  val map = "0123456789012345"
  val hex = "0123456789abcdef"
  val raw = uuid.replace("-", "")
  var digits = ""
  var i = 0
  while i < raw.length.toInt() and digits.length.toInt() < n {
    val idx = hex.indexOf(raw.substring(i, 1))
    if idx >= 0 {
      digits = digits + map.substring(idx, 1)
    }
    i = i + 1
  }
  while digits.length.toInt() < n {
    digits = digits + "0"
  }
  return digits
}

/// A user id of the shape the OAuth path produces (`gh-` and the GitHub numeric id).
func ghUser(): String {
  val u = "gh-7" + digitsFromUuid(uid(), 11)
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  return u
}

func src(): String {
  val a = uid().replace("-", "")
  return "2001:db8:c:" + a.substring(0, 4) + "::" + a.substring(4, 8)
}

func facts(method: in String, cookieValue: in String, csrf: in String, origin: in String, site: in String): CloudAgents.WebSessionHandlers.RequestFacts {
  return CloudAgents.WebSessionHandlers.RequestFacts(
    method = method,
    path = "/api/sessions",
    cookieHeader = if cookieValue.length.toInt() > 0 { "cloud_agents_session=" + cookieValue } else { "" },
    originHeader = origin,
    refererHeader = "",
    secFetchSite = site,
    csrfHeader = csrf,
    host = "app.example.org",
    forwardedProto = "http",
    contentType = ""
  )
}

/// A signed-in fixture: the id, the cookie header's value, and the CSRF token.
record Signed {
  id: String
  csrf: String
  userId: String
  githubToken: String
}

func idFromSetCookie(setCookie: in String): String {
  val eq = setCookie.indexOf("=")
  val semi = setCookie.indexOf(";")
  return setCookie.substring(eq + 1, semi - eq - 1)
}

func signIn(userId: in String, source: in String): Signed {
  CloudAgents.Auth.setRequestMeta(source, "websession-test/1.0")
  val token = "gho_FIXTURE_" + uid()
  val r = match CloudAgents.WebSessionHandlers.startSession(token, "login-" + userId, userId, facts("POST", "", "", "", "")) {
    case Ok(v) -> v
    case Err(e) -> panic("startSession failed: " + e.message)
  }
  val id = idFromSetCookie(r.setCookie)
  return Signed(id = id, csrf = csrfTokenOf(id), userId = userId, githubToken = token)
}

func admit(method: in String, path: in String, s: in Signed, source: in String, csrf: in String, origin: in String, site: in String): Option[Web.ApiError] {
  return CloudAgents.admitRequestFull(method, path, "", "", source, "websession-test/1.0", facts(method, s.id, csrf, origin, site))
}

func statusOf(r: in Option[Web.ApiError]): Int {
  return match r {
    case None -> 0
    case Some(e) -> e.status
  }
}

func rowCount(userId: in String): Int {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = [userId]
  val rows = match conn.query(LyricDb.sql("SELECT count(*)::text AS n FROM web_sessions WHERE user_id = @p0"), params) {
    case Ok(r) -> r
    case Err(e) -> panic(e.message)
  }
  return if LyricDb.dbGetString(rows[0], "n") == "0" then 0 else 1
}

func events(actor: in String, action: in String): slice[CloudAgents.PgStore.SecurityEvents.StoredEvent] {
  return match CloudAgents.PgStore.SecurityEvents.listEvents(
    VisOperator(tenantFilter = ""),
    EventFilter(action = action, outcome = "", actor = actor, before = "", limit = 50)
  ) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func mentions(needle: in String): Int {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = [needle]
  val rows = match conn.query(LyricDb.sql("SELECT count(*)::text AS n FROM security_events WHERE security_events::text LIKE '%' || @p0 || '%'"), params) {
    case Ok(r) -> r
    case Err(e) -> panic(e.message)
  }
  return if LyricDb.dbGetString(rows[0], "n") == "0" then 0 else 1
}

// ─── Storage ─────────────────────────────────────────────────────────────────
test "a session is stored by hash only, with the GitHub token encrypted at rest" {
  if not live() {
    return
  }
  val u = ghUser()
  val s = signIn(u, src())
  val hash = hashId(s.id)
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = [hash]
  val rows = match conn.query(LyricDb.sql("SELECT web_sessions::text AS whole, github_token_encrypted AS enc FROM web_sessions WHERE token_hash = @p0"), params) {
    case Ok(r) -> r
    case Err(e) -> panic(e.message)
  }
  assertEqualInt(rows.length.toInt(), 1, "found by the hash of the id")
  val whole = LyricDb.dbGetString(rows[0], "whole")
  assertFalse(whole.contains(s.id), "the id is nowhere in the row")
  assertFalse(whole.contains(s.id.substring(4, 40)), "nor a piece of it")
  assertFalse(whole.contains(s.csrf), "the csrf token is not stored")
  assertFalse(whole.contains(s.githubToken), "the GitHub token is not in the row in the clear")
  assertFalse(LyricDb.dbGetString(rows[0], "enc") == s.githubToken, "the stored value is not the token")
  match CloudAgents.PgStore.WebSessions.githubToken(hash) {
    case Ok(Some(t)) -> assertEqual(t, s.githubToken, "it decrypts to the token it was given")
    case _ -> assertTrue(false, "the stored token must decrypt")
  }
  match CloudAgents.PgStore.WebSessions.lookup(hashId("cas_" + s.id.substring(4, 96))) {
    case Ok(Some(_)) -> assertTrue(true, "the same id hashes to the same row")
    case _ -> assertTrue(false, "lookup by the hash")
  }
}

test "the sign-in response carries a cookie and a CSRF token and never the GitHub token" {
  if not live() {
    return
  }
  val u = ghUser()
  CloudAgents.Auth.setRequestMeta(src(), "websession-test/1.0")
  val token = "gho_FIXTURE_" + uid()
  val r = match CloudAgents.WebSessionHandlers.startSession(token, "someone", u, facts("POST", "", "", "", "")) {
    case Ok(v) -> v
    case Err(e) -> panic(e.message)
  }
  assertFalse(r.body.contains(token), "the body has no GitHub token")
  assertFalse(r.setCookie.contains(token), "nor does the cookie")
  assertTrue(r.body.contains("\"csrfToken\":\""), "it carries the CSRF token")
  assertTrue(r.body.contains("\"login\":\"someone\""), "and the login for display")
  assertTrue(r.setCookie.contains("HttpOnly") and r.setCookie.contains("SameSite=Strict"), "an HttpOnly, SameSite=Strict cookie")
  assertTrue(r.setCookie.contains("Max-Age=43200"), "twelve hours by default")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_COOKIE_SECURE", "1")
  val secure = match CloudAgents.WebSessionHandlers.startSession(token, "someone", u, facts("POST", "", "", "", "")) {
    case Ok(v) -> v
    case Err(e) -> panic(e.message)
  }
  assertTrue(secure.setCookie.startsWith("__Host-cloud_agents_session="), "the __Host- name when Secure")
  assertTrue(secure.setCookie.endsWith("; Secure"), "with Secure")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_COOKIE_SECURE", "0")
}

test "lifetimes follow the settings, and sign-in fails closed when the token cannot be encrypted" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_SESSION_TTL_HOURS", "3")
  val u = ghUser()
  CloudAgents.Auth.setRequestMeta(src(), "websession-test/1.0")
  val r = match CloudAgents.WebSessionHandlers.startSession("gho_x", "l", u, facts("POST", "", "", "", "")) {
    case Ok(v) -> v
    case Err(e) -> panic(e.message)
  }
  assertTrue(r.setCookie.contains("Max-Age=10800"), "three hours: " + r.setCookie)
  Env.SetEnvironmentVariable("CLOUD_AGENTS_SESSION_TTL_HOURS", "")
  Env.SetEnvironmentVariable("ENCRYPTION_KEY", "")
  val before = rowCount(u)
  val u2 = ghUser()
  match CloudAgents.WebSessionHandlers.startSession("gho_y", "l", u2, facts("POST", "", "", "", "")) {
    case Ok(_) -> assertTrue(false, "no session may be created without a working encryption key")
    case Err(e) -> assertEqualInt(e.status, 500, "a server error, not a silent clear-text store")
  }
  assertEqualInt(rowCount(u2), 0, "and no row exists")
  Env.SetEnvironmentVariable("ENCRYPTION_KEY", testKey)
  assertTrue(before >= 1, "the earlier session was created")
}

// ─── Admission ───────────────────────────────────────────────────────────────
test "a cookie admits GET and, with the CSRF token, POST; the mechanism is web_session" {
  if not live() {
    return
  }
  val u = ghUser()
  val source = src()
  val s = signIn(u, source)
  assertEqualInt(statusOf(admit("GET", "/api/sessions", s, source, "", "", "")), 0, "GET needs no CSRF token")
  assertEqual(CloudAgents.Auth.currentMechanism(), "web_session", "the mechanism is stamped")
  assertEqual(CloudAgents.Auth.currentUserId(), u, "the identity is the session's user")
  assertEqual(CloudAgents.Auth.currentWebSessionHash(), hashId(s.id), "the session is stamped for open streams")
  assertEqualInt(statusOf(admit("POST", "/api/sessions", s, source, s.csrf, "http://app.example.org", "same-origin")), 0, "POST with the token and the right origin")
}

test "an unsafe request without or with the wrong CSRF token is refused 403 and not charged to the source" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE", "2")
  val u = ghUser()
  val source = src()
  val s = signIn(u, source)
  var i = 0
  while i < 6 {
    assertEqualInt(statusOf(admit("POST", "/api/sessions", s, source, "", "", "")), 403, "no token, attempt " + toString(i))
    assertEqualInt(statusOf(admit("DELETE", "/api/sessions/x", s, source, "WRONG", "", "")), 403, "wrong token, attempt " + toString(i))
    i = i + 1
  }
  assertEqualInt(statusOf(admit("GET", "/api/sessions", s, source, "", "", "")), 0, "the source is not throttled: the credential was genuine")
  var refused = false
  for e in events(u, "auth_failure") {
    if e.mechanism == "web_session" and e.reason == "not_allowed" and e.target.startsWith("csrf:") {
      refused = true
    }
  }
  assertTrue(refused, "the refusal is an auth_failure of mechanism web_session")
}

test "a cross-site request is refused even with the token" {
  if not live() {
    return
  }
  val u = ghUser()
  val source = src()
  val s = signIn(u, source)
  assertEqualInt(statusOf(admit("POST", "/api/sessions", s, source, s.csrf, "https://evil.example", "")), 403, "a foreign Origin")
  assertEqualInt(statusOf(admit("POST", "/api/sessions", s, source, s.csrf, "", "cross-site")), 403, "Sec-Fetch-Site: cross-site")
  assertEqualInt(statusOf(admit("POST", "/api/sessions", s, source, s.csrf, "null", "")), 403, "Origin: null")
  assertEqualInt(statusOf(admit("POST", "/api/sessions", s, source, s.csrf, "", "same-site")), 403, "same-site is not same-origin")
}

test "an unknown or malformed session id is a failed guess charged to the source" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE", "2")
  val source = src()
  val ghost = Signed(id = idFromUuids(uid(), uid(), uid()), csrf = "x", userId = "", githubToken = "")
  assertEqualInt(statusOf(admit("GET", "/api/sessions", ghost, source, "", "", "")), 401, "unknown id")
  val garbage = Signed(id = "not-a-session", csrf = "x", userId = "", githubToken = "")
  assertEqualInt(statusOf(admit("GET", "/api/sessions", garbage, source, "", "", "")), 401, "malformed id")
  var throttled = false
  var tries = 0
  var seen = ""
  while tries < 6 and not throttled {
    val code = statusOf(admit("GET", "/api/sessions", ghost, source, "", "", ""))
    seen = seen + toString(code) + ","
    throttled = code == 429
    tries = tries + 1
  }
  assertTrue(throttled, "past the budget the source is throttled (429): " + seen + " source=" + source)
  val other = src()
  val u = ghUser()
  val mine = signIn(u, other)
  assertEqualInt(statusOf(admit("GET", "/api/sessions", mine, other, "", "", "")), 0, "another source is unaffected")
  var failed = false
  for e in events("anonymous", "auth_failure") {
    if e.mechanism == "web_session" and e.reason == "invalid" {
      failed = true
    }
  }
  assertTrue(failed, "recorded as an auth_failure of mechanism web_session")
}

test "revoked, expired and idle sessions are refused as ended, and not charged to the source" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE", "2")
  val source = src()
  val u = ghUser()
  val revoked = signIn(u, source)
  val expired = signIn(u, source)
  val idle = signIn(u, source)
  val live1 = signIn(u, source)
  match CloudAgents.PgStore.WebSessions.revoke(hashId(revoked.id), "logout") {
    case Ok(was) -> assertTrue(was, "revoked once")
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  ownerSql("UPDATE web_sessions SET expires_at = now() - interval '1 second' WHERE token_hash = @p0", [hashId(expired.id)])
  ownerSql("UPDATE web_sessions SET last_used_at = now() - interval '3 hours' WHERE token_hash = @p0", [hashId(idle.id)])
  var i = 0
  while i < 5 {
    assertEqualInt(statusOf(admit("GET", "/api/sessions", revoked, source, "", "", "")), 401, "revoked")
    assertEqualInt(statusOf(admit("GET", "/api/sessions", expired, source, "", "", "")), 401, "expired")
    assertEqualInt(statusOf(admit("GET", "/api/sessions", idle, source, "", "", "")), 401, "idle")
    i = i + 1
  }
  assertEqualInt(statusOf(admit("GET", "/api/sessions", live1, source, "", "", "")), 0, "a live session from the same source still works: nothing was charged")
  match admit("GET", "/api/sessions", revoked, source, "", "", "") {
    case Some(e) -> assertTrue(e.message.contains("session has ended"), "the message says it ended: " + e.message)
    case None -> assertTrue(false, "must be refused")
  }
}

test "bearer paths are unchanged: the operator token still admits, and a bearer beats a cookie" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", "operator-fixture-token-" + uid())
  val op = Env.GetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN")
  val source = src()
  val u = ghUser()
  val s = signIn(u, source)
  assertEqualInt(
    statusOf(CloudAgents.admitRequestFull("GET", "/api/sessions", "Bearer " + op, "", source, "websession-test/1.0", facts("GET", s.id, "", "", ""))),
    0,
    "the operator token admits"
  )
  assertEqual(CloudAgents.Auth.currentMechanism(), "operator_token", "even with a session cookie on the request, the bearer decides")
  val bad = "WRONG-" + uid()
  match CloudAgents.Repository.cacheGitHubTokenDenied(CloudAgents.Crypto.sha256Base64(bad)) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(
    statusOf(CloudAgents.admitRequestFull("GET", "/api/sessions", "Bearer " + bad, "", source, "websession-test/1.0", facts("GET", s.id, "", "", ""))),
    401,
    "a bad bearer is refused; the cookie does not rescue it"
  )
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", "")
}

test "a request with no credentials at all is refused, with and without a cookie of the wrong name" {
  if not live() {
    return
  }
  val source = src()
  assertEqualInt(statusOf(CloudAgents.admitRequestFull("GET", "/api/sessions", "", "", source, "ua", facts("GET", "", "", "", ""))), 401, "nothing")
  val u = ghUser()
  val s = signIn(u, source)
  val wrongName = CloudAgents.WebSessionHandlers.RequestFacts(
    method = "GET", path = "/api/sessions", cookieHeader = "__Host-cloud_agents_session=" + s.id, originHeader = "", refererHeader = "",
    secFetchSite = "", csrfHeader = "", host = "app.example.org", forwardedProto = "http", contentType = ""
  )
  assertEqualInt(statusOf(CloudAgents.admitRequestFull("GET", "/api/sessions", "", "", source, "ua", wrongName)), 401, "a lookalike name is ignored when cookies are not Secure")
}

test "the GitHub bearer switch closes only GitHub bearers" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", "operator-fixture-token-" + uid())
  val op = Env.GetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN")
  val source = src()
  val u = ghUser()
  val token = "ghp_FIXTURE_BEARER_" + uid()
  match CloudAgents.Repository.cacheGitHubToken(CloudAgents.Crypto.sha256Base64(token), u, "bearer-user") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(statusOf(CloudAgents.admitRequest("GET", "/api/sessions", "Bearer " + token, "", source, "ua")), 0, "by default a GitHub bearer is accepted, as before")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ACCEPT_GITHUB_BEARER", "0")
  match CloudAgents.admitRequest("GET", "/api/sessions", "Bearer " + token, "", source, "ua") {
    case Some(e) -> {
      assertEqualInt(e.status, 401, "closed: refused")
      assertTrue(e.message.contains("sign in through the app"), "says what to do: " + e.message)
    }
    case None -> assertTrue(false, "a GitHub bearer must be refused when the switch is 0")
  }
  assertEqualInt(statusOf(CloudAgents.admitRequest("GET", "/api/sessions", "Bearer " + op, "", source, "ua")), 0, "the operator token is unaffected")
  val s = signIn(u, source)
  assertEqualInt(statusOf(admit("GET", "/api/sessions", s, source, "", "", "")), 0, "and a browser session is unaffected")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ACCEPT_GITHUB_BEARER", "")
  assertEqual(acceptBearerBanner().substring(0, 20), "GitHub bearer tokens", "the banner names the setting")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", "")
}

test "the organisation header is still checked for a cookie-authenticated request" {
  if not live() {
    return
  }
  val u = ghUser()
  val other = ghUser()
  val org = match CloudAgents.PgStore.Orgs.createNativeOrg(other, "ws-" + uid().substring(0, 8)) {
    case Ok(o) -> o.id
    case Err(f) -> panic(CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
  val source = src()
  val s = signIn(u, source)
  assertEqualInt(
    statusOf(CloudAgents.admitRequestFull("GET", "/api/sessions", "", org, source, "ua", facts("GET", s.id, "", "", ""))),
    403,
    "a non-member is refused the organisation"
  )
  val s2 = signIn(other, source)
  assertEqualInt(
    statusOf(CloudAgents.admitRequestFull("GET", "/api/sessions", "", org, source, "ua", facts("GET", s2.id, "", "", ""))),
    0,
    "its owner is admitted"
  )
  assertEqual(CloudAgents.Auth.requestScope().tenantId, org, "in that organisation's tenant")
}

test "the whitelist is applied on every request, so removing a user ends their access at once" {
  if not live() {
    return
  }
  val u = ghUser()
  val source = src()
  val s = signIn(u, source)
  assertEqualInt(statusOf(admit("GET", "/api/sessions", s, source, "", "", "")), 0, "open sign-up: admitted")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_WHITELIST", "999999999999")
  assertEqualInt(statusOf(admit("GET", "/api/sessions", s, source, "", "", "")), 401, "no longer on the whitelist: refused on the next request")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_WHITELIST", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "1")
}

test "a frozen user keeps the session but gets no runs" {
  if not live() {
    return
  }
  val u = ghUser()
  val source = src()
  val s = signIn(u, source)
  val key = match CloudAgents.Freeze.validateKey("user", "", u) {
    case Ok(k) -> k
    case Err(e) -> panic(e)
  }
  match CloudAgents.PgStore.Freezes.setFreeze(key, "tester", "operator", "t") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  defer {
    val _ = CloudAgents.PgStore.Freezes.clearFreeze(key, "tester", "operator")
  }
  assertEqualInt(statusOf(admit("GET", "/api/sessions", s, source, "", "", "")), 0, "the session still authenticates (reads work)")
  assertFalse(CloudAgents.PgStore.Freezes.gate(CloudAgents.Scope.personalTenantId(u), u).allowed, "but the kill-switch gate refuses runs and secrets")
}

// ─── GitHub revalidation ─────────────────────────────────────────────────────
record FakeGitHub {
  githubId: String
  mode: String
}

impl CloudAgents.OAuth.IdentityFetcher for FakeGitHub {
  func fetch(token: in String): Result[CloudAgents.OAuth.GitHubIdentity, String] {
    if self.mode == "ok" {
      return Ok(value = CloudAgents.OAuth.GitHubIdentity(githubId = self.githubId, login = "fixture"))
    }
    if self.mode == "rejected" {
      return Err(error = "GET https://api.github.com/user failed: (401) unexpected status")
    }
    return Err(error = "GET https://api.github.com/user failed: the operation timed out")
  }
}

func due(s: in Signed): Unit {
  ownerSql("UPDATE web_sessions SET github_validated_at = now() - interval '11 minutes' WHERE token_hash = @p0", [hashId(s.id)])
}

func authWith(mode: in String, s: in Signed, githubId: in String): CloudAgents.WebSessionHandlers.WebAuth {
  return CloudAgents.WebSessionHandlers.authenticateWith(FakeGitHub(githubId = githubId, mode = mode), facts("GET", s.id, "", "", ""))
}

func isAllowed(a: in CloudAgents.WebSessionHandlers.WebAuth): Bool {
  return match a {
    case WebAllowed(_, _) -> true
    case _ -> false
  }
}

test "a session due for revalidation is kept when GitHub confirms the token" {
  if not live() {
    return
  }
  val u = ghUser()
  val s = signIn(u, src())
  due(s)
  assertTrue(isAllowed(authWith("ok", s, CloudAgents.Auth.githubIdFromUserId(u))), "confirmed: admitted")
  match CloudAgents.PgStore.WebSessions.lookup(hashId(s.id)) {
    case Ok(Some(st)) -> assertTrue(st.msSinceValidated < 60000.toLong(), "the confirmation time moved forward")
    case _ -> assertTrue(false, "session must exist")
  }
}

test "a session whose GitHub token GitHub rejects is revoked, and stays revoked" {
  if not live() {
    return
  }
  val u = ghUser()
  val s = signIn(u, src())
  due(s)
  match authWith("rejected", s, "") {
    case WebDenied(e, _) -> assertTrue(CloudAgents.Auth.authErrorMessage(e).contains("session has ended"), "the session ended")
    case _ -> assertTrue(false, "a rejected token must end the session")
  }
  match CloudAgents.PgStore.WebSessions.lookup(hashId(s.id)) {
    case Ok(Some(st)) -> {
      assertTrue(st.revoked, "marked revoked")
      assertEqual(st.revokedReason, "github_revoked", "with the reason")
    }
    case _ -> assertTrue(false, "row must remain")
  }
  assertFalse(isAllowed(authWith("ok", s, CloudAgents.Auth.githubIdFromUserId(u))), "a revoked session never comes back, even if GitHub would now accept")
  var logged = false
  for e in events(u, "web_session_revoke") {
    if e.outcome == "success" and e.target.contains("github_revoked") {
      logged = true
    }
  }
  assertTrue(logged, "the revocation is a security event")
}

test "GitHub being unreachable fails the request closed but does not end the session" {
  if not live() {
    return
  }
  val u = ghUser()
  val s = signIn(u, src())
  due(s)
  match authWith("down", s, "") {
    case WebUnavailable(_) -> assertTrue(true, "unavailable, not denied")
    case _ -> assertTrue(false, "a transport failure must not admit and must not be a denial")
  }
  assertTrue(isAllowed(authWith("ok", s, CloudAgents.Auth.githubIdFromUserId(u))), "the session survives and works when GitHub answers")
}

test "a token that now belongs to a different GitHub identity ends the session" {
  if not live() {
    return
  }
  val u = ghUser()
  val s = signIn(u, src())
  due(s)
  assertFalse(isAllowed(authWith("ok", s, "424242")), "the identity changed")
  match CloudAgents.PgStore.WebSessions.lookup(hashId(s.id)) {
    case Ok(Some(st)) -> assertTrue(st.revoked, "revoked")
    case _ -> assertTrue(false, "row must remain")
  }
}

// ─── Logout, listing, revocation ─────────────────────────────────────────────
test "logout revokes the session, clears the cookie, is idempotent, and needs the CSRF token" {
  if not live() {
    return
  }
  val u = ghUser()
  val source = src()
  val s = signIn(u, source)
  match CloudAgents.WebSessionHandlers.logout(facts("POST", s.id, "", "", "")) {
    case Ok(_) -> assertTrue(false, "logout without the CSRF token must be refused")
    case Err(e) -> assertEqualInt(e.status, 403, "refused")
  }
  assertEqualInt(statusOf(admit("GET", "/api/sessions", s, source, "", "", "")), 0, "still signed in")
  match CloudAgents.WebSessionHandlers.logout(facts("POST", s.id, s.csrf, "", "same-origin")) {
    case Ok(_) -> assertTrue(true, "logout works with the token")
    case Err(e) -> assertTrue(false, "logout refused: " + e.message)
  }
  assertEqualInt(statusOf(admit("GET", "/api/sessions", s, source, "", "", "")), 401, "the cookie no longer works")
  match CloudAgents.WebSessionHandlers.logout(facts("POST", s.id, s.csrf, "", "same-origin")) {
    case Ok(_) -> assertTrue(true, "a second logout is fine")
    case Err(e) -> assertTrue(false, "second logout refused: " + e.message)
  }
  match CloudAgents.WebSessionHandlers.logout(facts("POST", "", "", "", "")) {
    case Ok(_) -> assertTrue(true, "and so is a logout with no cookie")
    case Err(e) -> assertTrue(false, "no-cookie logout refused: " + e.message)
  }
  assertTrue(CloudAgents.WebSessionHandlers.clearCookie(facts("POST", "", "", "", "")).contains("Max-Age=0"), "the cookie is cleared")
  var logged = false
  for e in events(u, "web_session_logout") {
    if e.outcome == "success" and e.mechanism == "web_session" {
      logged = true
    }
  }
  assertTrue(logged, "logout is a security event")
}

test "a user lists and revokes only their own sessions; another user's handle is a 404" {
  if not live() {
    return
  }
  val a = ghUser()
  val b = ghUser()
  val source = src()
  val a1 = signIn(a, source)
  val a2 = signIn(a, source)
  val b1 = signIn(b, source)
  assertEqualInt(statusOf(admit("GET", "/api/web-sessions", a1, source, "", "", "")), 0, "signed in as A")
  val listed = match CloudAgents.WebSessionHandlers.listHandler() {
    case Ok(body) -> body
    case Err(e) -> panic(e.message)
  }
  assertTrue(listed.contains("\"current\":true"), "the current session is flagged")
  assertFalse(listed.contains(a1.id), "no session id is ever listed")
  assertFalse(listed.contains(hashId(a1.id)), "nor a hash")
  val rowsB = match CloudAgents.PgStore.WebSessions.listForUser(b) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(rowsB.length.toInt(), 1, "B has one")
  match CloudAgents.WebSessionHandlers.revokeOwnHandler(rowsB[0].publicId) {
    case Ok(_) -> assertTrue(false, "A must not revoke B's session")
    case Err(e) -> assertEqualInt(e.status, 404, "404, as for an unknown handle")
  }
  assertEqualInt(statusOf(admit("GET", "/api/sessions", b1, source, "", "", "")), 0, "B is still signed in")
  val rowsA = match CloudAgents.PgStore.WebSessions.listForUser(a) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  var other = ""
  for r in rowsA {
    if r.tokenHash == hashId(a2.id) {
      other = r.publicId
    }
  }
  assertTrue(other.length.toInt() > 0, "A's other session is listed")
  assertEqualInt(statusOf(admit("GET", "/api/web-sessions", a1, source, "", "", "")), 0, "signed in as A again")
  match CloudAgents.WebSessionHandlers.revokeOwnHandler(other) {
    case Ok(_) -> assertTrue(true, "A revokes their other session")
    case Err(e) -> assertTrue(false, "revoke refused: " + e.message)
  }
  assertEqualInt(statusOf(admit("GET", "/api/sessions", a2, source, "", "", "")), 401, "that session is dead")
  assertEqualInt(statusOf(admit("GET", "/api/sessions", a1, source, "", "", "")), 0, "the current one is not")
}

test "only the operator revokes all of a user's sessions" {
  if not live() {
    return
  }
  val victim = ghUser()
  val bystander = ghUser()
  val source = src()
  val v1 = signIn(victim, source)
  val v2 = signIn(victim, source)
  val by = signIn(bystander, source)
  CloudAgents.Auth.setCurrentUserId(bystander)
  CloudAgents.Auth.setCurrentMechanism("github_oauth")
  match CloudAgents.WebSessionHandlers.revokeUserHandler(CloudAgents.WebSessionHandlers.RevokeUserRequest(userId = victim)) {
    case Ok(_) -> assertTrue(false, "an ordinary user must not")
    case Err(e) -> assertEqualInt(e.status, 403, "403")
  }
  assertEqualInt(statusOf(admit("GET", "/api/sessions", v1, source, "", "", "")), 0, "the victim is untouched")
  CloudAgents.Auth.setCurrentUserId(CloudAgents.Auth.operatorUserId())
  CloudAgents.Auth.setCurrentMechanism("operator_token")
  match CloudAgents.WebSessionHandlers.revokeUserHandler(CloudAgents.WebSessionHandlers.RevokeUserRequest(userId = victim)) {
    case Ok(body) -> assertTrue(body.contains("\"revoked\":2"), "both sessions: " + body)
    case Err(e) -> assertTrue(false, "the operator must be allowed: " + e.message)
  }
  assertEqualInt(statusOf(admit("GET", "/api/sessions", v1, source, "", "", "")), 401, "first dead")
  assertEqualInt(statusOf(admit("GET", "/api/sessions", v2, source, "", "", "")), 401, "second dead")
  assertEqualInt(statusOf(admit("GET", "/api/sessions", by, source, "", "", "")), 0, "the bystander is untouched")
}

// ─── Streams, expiry sweep, audit ────────────────────────────────────────────
test "an open stream's check sees a revoked or expired session, and not an idle one" {
  if not live() {
    return
  }
  val u = ghUser()
  val s = signIn(u, src())
  val h = hashId(s.id)
  assertTrue(CloudAgents.PgStore.WebSessions.isLiveForStream(h), "live")
  ownerSql("UPDATE web_sessions SET last_used_at = now() - interval '5 hours' WHERE token_hash = @p0", [h])
  assertTrue(CloudAgents.PgStore.WebSessions.isLiveForStream(h), "idle does not end a stream: the stream is the activity")
  ownerSql("UPDATE web_sessions SET expires_at = now() - interval '1 second' WHERE token_hash = @p0", [h])
  assertFalse(CloudAgents.PgStore.WebSessions.isLiveForStream(h), "past the absolute lifetime: ended")
  val s2 = signIn(u, src())
  match CloudAgents.PgStore.WebSessions.revoke(hashId(s2.id), "logout") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertFalse(CloudAgents.PgStore.WebSessions.isLiveForStream(hashId(s2.id)), "revoked: ended")
  assertFalse(CloudAgents.PgStore.WebSessions.isLiveForStream(hashId("cas_" + uid().replace("-", "") + uid().replace("-", "") + uid().replace("-", ""))), "unknown: ended")
}

test "ended sessions are swept after a week, live ones never" {
  if not live() {
    return
  }
  val u = ghUser()
  val aged = signIn(u, src())
  val recent = signIn(u, src())
  val fine = signIn(u, src())
  ownerSql("UPDATE web_sessions SET revoked_at = now() - interval '10 days', revoked_reason = 'logout' WHERE token_hash = @p0", [hashId(aged.id)])
  ownerSql("UPDATE web_sessions SET revoked_at = now() - interval '1 day', revoked_reason = 'logout' WHERE token_hash = @p0", [hashId(recent.id)])
  CloudAgents.PgStore.WebSessions.sweepEnded()
  match CloudAgents.PgStore.WebSessions.lookup(hashId(aged.id)) {
    case Ok(None) -> assertTrue(true, "the old ended session is gone")
    case _ -> assertTrue(false, "swept")
  }
  match CloudAgents.PgStore.WebSessions.lookup(hashId(recent.id)) {
    case Ok(Some(_)) -> assertTrue(true, "a recently ended one is kept")
    case _ -> assertTrue(false, "kept")
  }
  match CloudAgents.PgStore.WebSessions.lookup(hashId(fine.id)) {
    case Ok(Some(_)) -> assertTrue(true, "a live one is kept")
    case _ -> assertTrue(false, "kept")
  }
}

test "audit rows name the user and a public handle, never the id, the CSRF token or the GitHub token" {
  if not live() {
    return
  }
  val u = ghUser()
  val source = src()
  val s = signIn(u, source)
  val _ = admit("POST", "/api/sessions", s, source, "", "", "")
  match CloudAgents.PgStore.WebSessions.revoke(hashId(s.id), "logout") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val _2 = admit("GET", "/api/sessions", s, source, "", "", "")
  var created = false
  for e in events(u, "web_session_create") {
    if e.outcome == "success" and e.target.startsWith("public:wsp_") {
      created = true
    }
  }
  assertTrue(created, "creation is recorded with the public handle")
  assertEqualInt(mentions(s.id), 0, "the session id is in no audit row")
  assertEqualInt(mentions(s.id.substring(4, 30)), 0, "nor a piece of it")
  assertEqualInt(mentions(s.csrf), 0, "nor the CSRF token")
  assertEqualInt(mentions(s.githubToken), 0, "nor the GitHub token")
}

// ─── Review round: login CSRF, logout CSRF, refresh, throttle, streams, cap ────────
func isNone(o: in Option[Web.ApiError]): Bool {
  return match o {
    case None -> true
    case Some(_) -> false
  }
}

func jsonFacts(origin: in String, site: in String, contentType: in String): CloudAgents.WebSessionHandlers.RequestFacts {
  return CloudAgents.WebSessionHandlers.RequestFacts(
    method = "POST", path = "/api/auth/github/exchange", cookieHeader = "", originHeader = origin, refererHeader = "",
    secFetchSite = site, csrfHeader = "", host = "app.example.org", forwardedProto = "http", contentType = contentType
  )
}

func exchangeStatus(f: in CloudAgents.WebSessionHandlers.RequestFacts): Int {
  // A refused request never reaches GitHub; an allowed one would, so only refusals are driven through `exchange`.
  return match CloudAgents.WebSessionHandlers.exchange(CloudAgents.OAuth.ExchangeRequest(code = "attacker-code"), f) {
    case Ok(_) -> 200
    case Err(e) -> e.status
  }
}

test "the sign-in exchange refuses a cross-site form, a foreign Origin and a non-JSON body" {
  if not live() {
    return
  }
  assertEqualInt(exchangeStatus(jsonFacts("http://evil.example", "cross-site", "text/plain")), 403, "the login-CSRF form")
  assertEqualInt(exchangeStatus(jsonFacts("http://evil.example", "", "application/json")), 403, "a foreign Origin even as JSON")
  assertEqualInt(exchangeStatus(jsonFacts("", "cross-site", "application/json")), 403, "Sec-Fetch-Site: cross-site")
  assertEqualInt(exchangeStatus(jsonFacts("http://app.example.org", "same-origin", "text/plain")), 403, "same-origin but text/plain")
  assertEqualInt(exchangeStatus(jsonFacts("http://app.example.org", "same-origin", "application/x-www-form-urlencoded")), 403, "a urlencoded form")
  assertEqualInt(exchangeStatus(jsonFacts("", "", "")), 403, "no content type")
  // Allowed requests pass the guard (and would go on to GitHub, so only the guard is run).
  assertTrue(isNone(CloudAgents.WebSessionHandlers.guardAuthPost(jsonFacts("http://app.example.org", "same-origin", "application/json"), true)), "the app's own fetch passes")
  assertTrue(isNone(CloudAgents.WebSessionHandlers.guardAuthPost(jsonFacts("", "", "application/json; charset=utf-8"), true)), "a script passes")
  var recorded = false
  for e in events("anonymous", "auth_failure") {
    if e.mechanism == "web_session" and e.reason == "not_allowed" {
      recorded = true
    }
  }
  assertTrue(recorded, "a refused exchange is recorded")
}

test "a cross-site logout neither ends the session nor clears the victim's cookie" {
  if not live() {
    return
  }
  val u = ghUser()
  val source = src()
  val s = signIn(u, source)
  match CloudAgents.WebSessionHandlers.logout(facts("POST", s.id, s.csrf, "http://evil.example", "cross-site")) {
    case Ok(_) -> assertTrue(false, "a cross-site logout must be refused")
    case Err(e) -> assertEqualInt(e.status, 403, "refused")
  }
  match CloudAgents.WebSessionHandlers.logout(facts("POST", "", "", "http://evil.example", "cross-site")) {
    case Ok(_) -> assertTrue(false, "a cross-site logout with no session is refused too: no clearing cookie is sent")
    case Err(e) -> assertEqualInt(e.status, 403, "refused")
  }
  match CloudAgents.WebSessionHandlers.logout(facts("POST", s.id, "", "", "cross-site")) {
    case Ok(_) -> assertTrue(false, "refused without the token as well")
    case Err(e) -> assertTrue(e.status == 403, "403")
  }
  assertEqualInt(statusOf(admit("GET", "/api/sessions", s, source, "", "", "")), 0, "the session is still live")
  match CloudAgents.WebSessionHandlers.logout(facts("POST", s.id, s.csrf, "http://app.example.org", "same-origin")) {
    case Ok(_) -> assertTrue(true, "same-origin logout works")
    case Err(e) -> assertTrue(false, "same-origin logout refused: " + e.message)
  }
}

test "GET /api/auth/session and logout charge an unknown session id to the source" {
  if not live() {
    return
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE", "2")
  val source = src()
  CloudAgents.Auth.setRequestMeta(source, "websession-test/1.0")
  val ghost = idFromUuids(uid(), uid(), uid())
  var throttled = false
  var tries = 0
  while tries < 6 and not throttled {
    match CloudAgents.WebSessionHandlers.currentSession(facts("GET", ghost, "", "", "")) {
      case Ok(_) -> assertTrue(false, "an unknown id is never signed in")
      case Err(e) -> {
        throttled = e.status == 429
      }
    }
    tries = tries + 1
  }
  assertTrue(throttled, "GET /api/auth/session is throttled past the budget")
  // Same source: logout with an unknown id is throttled too (shared bucket).
  match CloudAgents.WebSessionHandlers.logout(facts("POST", ghost, "x", "", "")) {
    case Ok(_) -> assertTrue(false, "a guessed id on logout is not an OK")
    case Err(e) -> assertEqualInt(e.status, 429, "logout of an unknown id from a throttled source")
  }
  // An ended session is not a guess: another source, charged nothing.
  val other = src()
  CloudAgents.Auth.setRequestMeta(other, "websession-test/1.0")
  val u = ghUser()
  val s = signIn(u, other)
  match CloudAgents.PgStore.WebSessions.revoke(hashId(s.id), "logout") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  var i = 0
  while i < 5 {
    match CloudAgents.WebSessionHandlers.currentSession(facts("GET", s.id, "", "", "")) {
      case Ok(_) -> assertTrue(false, "an ended session is not signed in")
      case Err(e) -> assertEqualInt(e.status, 401, "ended: 401, never 429")
    }
    i = i + 1
  }
  match CloudAgents.WebSessionHandlers.currentSession(facts("GET", "", "", "", "")) {
    case Ok(_) -> assertTrue(false, "no cookie is not signed in")
    case Err(e) -> assertEqualInt(e.status, 401, "no cookie: 401, not charged")
  }
}

test "an open stream ends when the session is revoked, expired, the user is off the whitelist, or the session is unknown" {
  if not live() {
    return
  }
  val u = ghUser()
  val s = signIn(u, src())
  val h = hashId(s.id)
  assertTrue(CloudAgents.WebSessionHandlers.streamStillAdmitted(true, h, u), "live: admitted")
  assertTrue(CloudAgents.WebSessionHandlers.streamStillAdmitted(false, "", u), "a stream not under a session is not touched")
  assertFalse(CloudAgents.WebSessionHandlers.streamStillAdmitted(true, "", u), "a web-session stream with no hash fails CLOSED")
  assertFalse(CloudAgents.WebSessionHandlers.streamStillAdmitted(true, hashId(idFromUuids(uid(), uid(), uid())), u), "an unknown session ends it")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_WHITELIST", "999999999999")
  assertFalse(CloudAgents.WebSessionHandlers.streamStillAdmitted(true, h, u), "removed from the whitelist: the stream ends")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_WHITELIST", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "1")
  assertTrue(CloudAgents.WebSessionHandlers.streamStillAdmitted(true, h, u), "and admitted again once allowed")
  match CloudAgents.PgStore.WebSessions.revoke(h, "logout") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertFalse(CloudAgents.WebSessionHandlers.streamStillAdmitted(true, h, u), "revoked: the stream ends")
}

func storedBlob(h: in String): String {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = [h]
  val rows = match conn.query(LyricDb.sql("SELECT github_token_encrypted AS enc FROM web_sessions WHERE token_hash = @p0"), params) {
    case Ok(r) -> r
    case Err(e) -> panic(e.message)
  }
  return LyricDb.dbGetString(rows[0], "enc")
}

test "a revoked session stays revoked after a late token refresh" {
  if not live() {
    return
  }
  val u = ghUser()
  val s = signIn(u, src())
  val h = hashId(s.id)
  match CloudAgents.PgStore.WebSessions.revoke(h, "logout") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val before = storedBlob(h)
  match CloudAgents.PgStore.WebSessions.replaceGitHubToken(h, "gho_LATE_REFRESH_" + uid()) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(storedBlob(h), before, "the stored token blob of a revoked session is not replaced")
  match CloudAgents.PgStore.WebSessions.lookup(h) {
    case Ok(Some(row)) -> assertTrue(row.revoked, "still revoked")
    case _ -> assertTrue(false, "the row remains")
  }
  // A live session's refresh does replace it.
  val s2 = signIn(u, src())
  val h2 = hashId(s2.id)
  val before2 = storedBlob(h2)
  match CloudAgents.PgStore.WebSessions.replaceGitHubToken(h2, "gho_FRESH_" + uid()) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertFalse(storedBlob(h2) == before2, "a live session's token is replaced")
}

test "a user holds at most the newest N live sessions; the oldest are revoked with reason session_cap" {
  if not live() {
    return
  }
  val u = ghUser()
  var all: slice[Signed] = []
  var i = 0
  while i < 5 {
    all = all.append(signIn(u, src()))
    i = i + 1
  }
  val n = match CloudAgents.PgStore.WebSessions.enforceCap(u, 3) {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(n, 2, "two beyond the cap")
  for k in [0, 1] {
    match CloudAgents.PgStore.WebSessions.lookup(hashId(all[k].id)) {
      case Ok(Some(row)) -> {
        assertTrue(row.revoked, "the oldest are revoked")
        assertEqual(row.revokedReason, "session_cap", "with the reason")
      }
      case _ -> assertTrue(false, "row present")
    }
  }
  for k in [2, 3, 4] {
    match CloudAgents.PgStore.WebSessions.lookup(hashId(all[k].id)) {
      case Ok(Some(row)) -> assertFalse(row.revoked, "the newest are live")
      case _ -> assertTrue(false, "row present")
    }
  }
  assertEqualInt(CloudAgents.PgStore.WebSessions.maxLiveSessionsPerUser, 20, "the default cap")
}

test "digitsFromUuid always yields the requested length, even for an all-letter UUID" {
  assertEqualInt(digitsFromUuid("abcdefab-cdef-abcd-efab-cdefabcdefab", 11).length.toInt(), 11, "all letters")
  assertEqual(digitsFromUuid("abcdefab-cdef-abcd-efab-cdefabcdefab", 11), "01234501234", "letters map to 0-5")
  assertEqual(digitsFromUuid("12345678-9012-3456-7890-123456789012", 11), "12345678901", "digits kept")
  assertEqualInt(digitsFromUuid("ab", 11).length.toInt(), 11, "short input is padded")
}

test "creating the 21st session revokes the oldest and nothing else" {
  if not live() {
    return
  }
  val u = ghUser()
  var all: slice[Signed] = []
  var i = 0
  while i < 21 {
    all = all.append(signIn(u, src()))
    i = i + 1
  }
  match CloudAgents.PgStore.WebSessions.lookup(hashId(all[0].id)) {
    case Ok(Some(row)) -> assertTrue(row.revoked, "the first is revoked")
    case _ -> assertTrue(false, "row present")
  }
  var live20 = 0
  var k = 1
  while k < 21 {
    match CloudAgents.PgStore.WebSessions.lookup(hashId(all[k].id)) {
      case Ok(Some(row)) -> {
        if not row.revoked {
          live20 = live20 + 1
        }
      }
      case _ -> ()
    }
    k = k + 1
  }
  assertEqualInt(live20, 20, "the other twenty are live")
}

test "closing GitHub bearers also closes the bearer refresh and logout endpoints" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ACCEPT_GITHUB_BEARER", "0")
  assertFalse(CloudAgents.WebSessionHandlers.acceptGitHubBearer(), "closed")
  assertFalse(isNone(CloudAgents.WebSessionHandlers.bearerEndpointRefusal()), "the refresh/logout gate refuses")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ACCEPT_GITHUB_BEARER", "")
  assertTrue(isNone(CloudAgents.WebSessionHandlers.bearerEndpointRefusal()), "open by default")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_COOKIE_SECURE", "")
  assertTrue(CloudAgents.WebSessionHandlers.cookieModeBanner().contains("auto"), "the cookie mode is stated")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_COOKIE_SECURE", "1")
  assertTrue(CloudAgents.WebSessionHandlers.cookieModeBanner().contains("__Host-cloud_agents_session"), "forced Secure names the __Host- cookie")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_COOKIE_SECURE", "0")
}
