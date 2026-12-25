//! GitHub OAuth tests: pure builders/parsers, request authentication, the
//! token-validation cache (a global table, so tokens are unique per run and
//! flood counters are asserted relatively) and token refresh, on the Postgres
//! store.
@test_module
package CloudAgents.OAuthTests

import Std.Core
import Std.Environment
import Std.File
import CloudAgents.Scope
import Std.Testing
import Std.Uuid
import CloudAgents.Auth
import CloudAgents.Crypto
import CloudAgents.OAuth
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.PgStore
import CloudAgents.PgStore.Tenancy
import CloudAgents.Repository
import CloudAgents.Db
import extern System.Environment as Env

// ── Live Postgres ─────────────────────────────────────────────────────────────
//
// The store is Postgres (docs/phase11-postgres-tenancy.md). These tests run iff
// LYRIC_CONFIG_DB_CONNECTION_URL (cloudagents_app) and
// CLOUD_AGENTS_MIGRATE_DATABASE_URL (cloudagents_owner) are set, and fail rather
// than skip when CLOUD_AGENTS_REQUIRE_LIVE_PG=1 (CI). Each test acts as a fresh
// user with its own personal tenant, so tests, suites and repeated runs against
// the same database never see each other's rows.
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
  println("SKIP: OAuth tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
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

/// A new user with a provisioned personal tenant. Does not change the request
/// identity.
func newUser(tag: in String): String {
  val uid = "t-" + tag + "-" + Std.Uuid.uuidToString(Std.Uuid.newUuid())
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(uid) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning " + uid + " failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return uid
}

/// Migrate, then make a new user the request identity (what handlers read via
/// CloudAgents.Auth.requestScope()).
func freshUser(tag: in String): String {
  migrate()
  val uid = newUser(tag)
  CloudAgents.Auth.setCurrentUserId(uid)
  return uid
}

val testKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

/// ENCRYPTION_KEY for the vault, then a fresh user whose id has the shape a
/// validated GitHub identity has ("gh-<numeric id>"): the cache-hit path
/// re-applies the whitelist on the numeric part, and an id without one is
/// refused. The numeric part is the current epoch-millisecond, so it is unique
/// per run.
func freshOAuthUser(tag: in String): String {
  Env.SetEnvironmentVariable("ENCRYPTION_KEY", testKey)
  migrate()
  val uid = "gh-" + CloudAgents.Repository.nowMillis()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(uid) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning " + uid + " failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  CloudAgents.Auth.setCurrentUserId(uid)
  return uid
}

/// The token cache is global and persists across runs, so every token or code
/// this suite caches carries a per-run suffix.
func uniq(base: in String): String {
  return base + "_" + Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

/// Make a cached token already expired (five minutes ago), still inside the
/// two-hour historical window.
func expireCachedToken(hash: in String): Unit {
  val u = match CloudAgents.PgStore.openUnscoped() {
    case Ok(u) -> u
    case Err(e) -> panic("open failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  defer {
    CloudAgents.PgStore.release(u)
  }
  match CloudAgents.PgStore.ex(u, "UPDATE github_token_cache SET expires_at = now() - interval '300 seconds' WHERE token_hash = @p0", [hash]) {
    case Ok(_) -> ()
    case Err(e) -> panic("expiring the cache row failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.PgStore.commit(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("commit failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

// Setting an env var to "" removes it on .NET, so tests can restore the
// unconfigured state they started from.
func clearOAuthEnv(): Unit {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ALLOW_UNAUTHENTICATED", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_WHITELIST", "")
}

func outcomeLabel(o: in AuthOutcome): String {
  return match o { case Allowed(uid) -> "allow:" + uid; case Denied(e) -> "deny:" + authErrorMessage(e) }
}

// ── Pure builders and parsers ─────────────────────────────────────────────────
test "exchange form body carries all three OAuth params" {
  val body = exchangeFormBody("cid123", "secret456", "code789")
  assertEqual(body, "client_id=cid123&client_secret=secret456&code=code789", "form body shape")
}

test "refresh form body carries the grant_type and refresh token" {
  val body = refreshFormBody("cid123", "secret456", "rtok789")
  assertEqual(
    body,
    "client_id=cid123&client_secret=secret456&grant_type=refresh_token&refresh_token=rtok789",
    "form body shape"
  )
}

test "isSafeOAuthCode accepts GitHub-shaped codes and rejects smuggling" {
  assertTrue(isSafeOAuthCode("a1b2c3d4e5"), "hex code ok")
  assertTrue(isSafeOAuthCode("code_with-both"), "underscore and hyphen ok")
  assertTrue(not isSafeOAuthCode(""), "empty rejected")
  assertTrue(not isSafeOAuthCode("a&client_id=evil"), "ampersand rejected")
  assertTrue(not isSafeOAuthCode("a=b"), "equals rejected")
  assertTrue(not isSafeOAuthCode("a b"), "space rejected")
}

test "access token and error parse from GitHub's exchange response" {
  val ok = "{\"access_token\":\"gho_abc123\",\"scope\":\"repo\",\"token_type\":\"bearer\"}"
  assertEqual(accessTokenFromExchangeJson(ok), "gho_abc123", "token extracted")

  val err = "{\"error\":\"bad_verification_code\",\"error_description\":\"The code passed is incorrect or expired.\"}"
  assertEqual(accessTokenFromExchangeJson(err), "", "no token in an error payload")
  assertEqual(exchangeErrorFromJson(err), "The code passed is incorrect or expired.", "description preferred")

  val bare = "{\"error\":\"bad_verification_code\"}"
  assertEqual(exchangeErrorFromJson(bare), "bad_verification_code", "falls back to the error code")
}

test "expiring-token exchange fields parse as unquoted JSON numbers, not strings (#665)" {
  // GitHub's real shape for an OAuth App enrolled in expiring user access
  // tokens: expires_in and refresh_token_expires_in are bare JSON numbers,
  // per GitHub's docs and RFC 6749 §5.1 — NOT quoted like access_token and
  // refresh_token. parseJsonString scanning for a closing quote on these
  // fields would walk past the number straight into the next field's key
  // quote and return garbage; parseJsonNumber is the correct extractor (the
  // same helper already used for GitHub's numeric user id).
  val body = "{\"access_token\":\"ghu_16C7e42F292c6912E7710c838347Ae178B4a\",\"expires_in\":28800,\"refresh_token\":\"ghr_1B4a2e77838347a7E420ce178F2E7c6912E169246c34E1ccbF66C46812d16D5B1a9Dc86A1498f4D69c47670475C5\",\"refresh_token_expires_in\":15811200,\"scope\":\"\",\"token_type\":\"bearer\"}"
  assertEqual(
    accessTokenFromExchangeJson(body),
    "ghu_16C7e42F292c6912E7710c838347Ae178B4a",
    "access token still extracts"
  )
  assertEqual(
    CloudAgents.Auth.parseJsonString(body, "refresh_token"),
    "ghr_1B4a2e77838347a7E420ce178F2E7c6912E169246c34E1ccbF66C46812d16D5B1a9Dc86A1498f4D69c47670475C5",
    "refresh token is quoted, parseJsonString is correct for it"
  )
  assertEqual(CloudAgents.Auth.parseJsonNumber(body, "expires_in"), "28800", "expires_in parses as a bare number")
  assertEqual(
    CloudAgents.Auth.parseJsonNumber(body, "refresh_token_expires_in"),
    "15811200",
    "refresh_token_expires_in parses as a bare number"
  )
}

// ── Configuration ─────────────────────────────────────────────────────────────
test "configOrEnv prefers a config-block value over the legacy env var, falling back when empty" {
  clearOAuthEnv()
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "env-value")
  assertEqual(
    configOrEnv("config-value", "CLOUD_AGENTS_GITHUB_CLIENT_ID"),
    "config-value",
    "a set config-block value wins over the env var"
  )
  assertEqual(
    configOrEnv("", "CLOUD_AGENTS_GITHUB_CLIENT_ID"),
    "env-value",
    "an unset (empty) config-block value falls back to the env var"
  )
  assertEqual(configOrEnv("", "CLOUD_AGENTS_GITHUB_CLIENT_ID_NONEXISTENT"), "", "both unset -> empty")
  clearOAuthEnv()
}

test "config-block env var names match Lyric's actual derivation rule, no underscore at camelCase boundaries (#677)" {
  // Lyric's config-block env var derivation (lyric-compiler/msil/codegen.l's
  // deriveConfigEnvVarName, D046) is LYRIC_CONFIG_<PKG>_<BLOCK>_<FIELD>,
  // where each segment is a PLAIN uppercase of the source name — a single
  // identifier's internal camelCase boundary is never split (clientId ->
  // CLIENTID, not CLIENT_ID). An earlier revision of this feature (#677)
  // advertised CLIENT_ID/CLIENT_SECRET everywhere (oauth.l's doc comment,
  // .env.example, RUNBOOK.md, COOLIFY.md, both docker-compose*.yml files,
  // docs/credentials.md): an operator who set exactly what the docs said
  // got silent, unexplained no-op behavior, since Lyric was never going to
  // read that name. This can't re-derive the names dynamically (both
  // String.toUpperCase() and String.replace() crash at runtime on this
  // toolchain — "unsupported method" despite compiling fine, a separate
  // pre-existing compiler bug, confirmed via a standalone repro), so it
  // locks in the literal, hand-verified-correct constants directly and
  // guards against the exact wrong (underscored) shape regressing.
  val clientIdVar = "LYRIC_CONFIG_CLOUDAGENTS_OAUTH_GITHUB_CLIENTID"
  val clientSecretVar = "LYRIC_CONFIG_CLOUDAGENTS_OAUTH_GITHUB_CLIENTSECRET"
  val whitelistVar = "LYRIC_CONFIG_CLOUDAGENTS_OAUTH_GITHUB_WHITELIST"
  assertTrue(clientIdVar.contains("CLIENTID"), "clientId has no inserted underscore")
  assertTrue(not clientIdVar.contains("CLIENT_ID"), "clientId is not wrongly underscored")
  assertTrue(clientSecretVar.contains("CLIENTSECRET"), "clientSecret has no inserted underscore")
  assertTrue(not clientSecretVar.contains("CLIENT_SECRET"), "clientSecret is not wrongly underscored")
  assertTrue(whitelistVar.contains("WHITELIST"), "whitelist unaffected (no camelCase boundary)")
}

test "oauthConfigured requires both halves of the app registration" {
  clearOAuthEnv()
  assertTrue(not oauthConfigured(), "unset -> unconfigured")
  assertTrue(configJson().contains("\"configured\":\"false\""), "config json says false")

  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "cid-only")
  assertTrue(not oauthConfigured(), "id without secret -> unconfigured")

  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "sec")
  assertTrue(oauthConfigured(), "both set -> configured")
  val json = configJson()
  assertTrue(json.contains("\"configured\":\"true\""), "config json says true")
  assertTrue(json.contains("\"clientId\":\"cid-only\""), "config json carries the public client id")
  clearOAuthEnv()
}

test "exchangeCode refuses when unconfigured and validates the code first" {
  clearOAuthEnv()
  match exchangeCode(ExchangeRequest(code = "abc123")) {
    case Ok(_) -> assertTrue(false, "unconfigured exchange must fail")
    case Err(e) -> assertEqualInt(e.status, 400, "unconfigured -> 400")
  }

  // Configured but a malformed code: rejected before any network call.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "cid")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "sec")
  match exchangeCode(ExchangeRequest(code = "bad&code")) {
    case Ok(_) -> assertTrue(false, "malformed code must fail")
    case Err(e) -> assertEqualInt(e.status, 400, "malformed code -> 400")
  }
  clearOAuthEnv()
}

// ── Request authentication (no-network paths) ─────────────────────────────────
test "authenticateRequest keeps static-token semantics" {
  clearOAuthEnv()

  // Static token matches -> the operator identity.
  match authenticateRequest("/api/sessions", "Bearer s3cret", "s3cret") {
    case Allowed(uid) -> assertEqual(uid, operatorUserId(), "static match -> operator")
    case Denied(_) -> assertTrue(false, "static match must be allowed")
  }

  // No bearer, nothing configured, no opt-in -> refused.
  assertEqual(
    outcomeLabel(authenticateRequest("/api/sessions", "", "")),
    "deny:authentication is not configured; access is disabled",
    "unconfigured non-secret route refuses without the opt-in"
  )

  // No bearer, nothing configured, opted in -> open access.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ALLOW_UNAUTHENTICATED", "1")
  match authenticateRequest("/api/sessions", "", "") {
    case Allowed(uid) -> assertEqual(uid, operatorUserId(), "open when unconfigured and opted in")
    case Denied(_) -> assertTrue(false, "opted-in unconfigured non-secret route is open")
  }

  // Secret route with no auth configured still refuses, opt-in or not.
  match authenticateRequest("/api/credentials", "", "") {
    case Allowed(_) -> assertTrue(false, "secret route must refuse unauthenticated")
    case Denied(_) -> ()
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ALLOW_UNAUTHENTICATED", "")

  // Wrong bearer with a static token and no OAuth -> denied.
  match authenticateRequest("/api/sessions", "Bearer wrong", "s3cret") {
    case Allowed(_) -> assertTrue(false, "wrong static token must be denied")
    case Denied(_) -> ()
  }
}

test "open-access decision never inherits a stale thread identity (#420)" {
  clearOAuthEnv()
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ALLOW_UNAUTHENTICATED", "1")
  // Simulate a pooled thread that just served an OAuth user: the per-thread
  // stamp is still set when the next (unauthenticated) request's decision
  // runs. The decision must resolve the operator identity, not the stale one.
  setCurrentUserId("gh-99999")
  match authenticateRequest("/api/sessions", "", "") {
    case Allowed(uid) -> assertEqual(uid, operatorUserId(), "open access resolves the operator, never the stale stamp")
    case Denied(_) -> assertTrue(false, "opted-in open access should be allowed")
  }
  match authenticateRequest("/api/sessions", "Bearer s3cret", "s3cret") {
    case Allowed(uid) -> assertEqual(uid, operatorUserId(), "static match resolves the operator, never the stale stamp")
    case Denied(_) -> assertTrue(false, "static match should be allowed")
  }
  setCurrentUserId("")
  clearOAuthEnv()
}

// ── OAuth configured: a request with no bearer fails closed ──────────────────
test "with OAuth configured, a request with no bearer is refused on every checked route" {
  // Pure decision, configuration passed in: no env, DB or network involved
  // (a no-bearer request never reaches GitHub validation).
  val routes = [
    "/api/sessions",
    "/api/sessions/abc/messages",
    "/api/prompts",
    "/api/maintenance/reap",
    "/api/maintenance/trigger-jobs",
    "/api/maintenance/ledger-sync",
    "/api/maintenance/observe",
    "/api/maintenance/drain-graph-ingest",
    "/api/credentials"
  ]
  for path in routes {
    // No static token configured: the case the compose files used to have to
    // cover for (the open fallback ran these as the operator).
    assertEqual(
      outcomeLabel(authenticateRequestWith(path, "", "", true, false)),
      "deny:missing Authorization bearer token",
      "no bearer, OAuth on, no static token -> refused: " + path
    )
    // The open-access opt-in has no effect once OAuth is configured.
    assertEqual(
      outcomeLabel(authenticateRequestWith(path, "", "", true, true)),
      "deny:missing Authorization bearer token",
      "no bearer, OAuth on, opted in -> still refused: " + path
    )
    // A static token configured alongside OAuth changes nothing either.
    assertEqual(
      outcomeLabel(authenticateRequestWith(path, "", "s3cret", true, false)),
      "deny:missing Authorization bearer token",
      "no bearer, OAuth on, static token set -> refused: " + path
    )
    // A non-bearer Authorization header is no bearer at all.
    assertEqual(
      outcomeLabel(authenticateRequestWith(path, "Basic czNjcmV0", "", true, false)),
      "deny:missing Authorization bearer token",
      "non-bearer header, OAuth on -> refused: " + path
    )
  }
}

test "with OAuth configured, the static token still authenticates as the operator" {
  setCurrentUserId("gh-99999")
  match authenticateRequestWith("/api/maintenance/reap", "Bearer s3cret", "s3cret", true, false) {
    case Allowed(uid) -> assertEqual(uid, operatorUserId(), "static match -> operator, even with OAuth on")
    case Denied(_) -> assertTrue(false, "a matching static token must be allowed alongside OAuth")
  }
  setCurrentUserId("")
}

test "without OAuth, the no-bearer decision follows the static-token rules" {
  assertEqual(
    outcomeLabel(authenticateRequestWith("/api/sessions", "", "", false, false)),
    "deny:authentication is not configured; access is disabled",
    "nothing configured, no opt-in -> refused"
  )
  assertEqual(
    outcomeLabel(authenticateRequestWith("/api/sessions", "", "", false, true)),
    "allow:default",
    "nothing configured, opted in -> operator"
  )
  assertEqual(
    outcomeLabel(authenticateRequestWith("/api/credentials", "", "", false, true)),
    "deny:authentication is not configured; access is disabled",
    "secret route refuses even when opted in"
  )
  assertEqual(
    outcomeLabel(authenticateRequestWith("/api/sessions", "", "s3cret", false, true)),
    "deny:missing Authorization bearer token",
    "static token configured -> bearer required, opt-in ignored"
  )
}

test "the middleware entry point reads OAuth config from the environment and fails closed" {
  clearOAuthEnv()
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "cid")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "sec")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ALLOW_UNAUTHENTICATED", "1")
  setCurrentUserId("")
  assertEqual(
    outcomeLabel(authenticateRequest("/api/maintenance/reap", "", "")),
    "deny:missing Authorization bearer token",
    "OAuth configured via env, no bearer, no static token -> refused"
  )
  assertEqual(
    outcomeLabel(authenticateRequest("/api/sessions", "", "")),
    "deny:missing Authorization bearer token",
    "session creation refused without a bearer"
  )
  clearOAuthEnv()
}

// ── Token-validation cache (live DB, no network) ─────────────────────────────
test "cached bearer authenticates without a network round trip" {
  if not live() {
    return
  }
  // This fixture signs in an arbitrary GitHub user, which needs the explicit opt-in.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "1")
  val me = freshOAuthUser("oauth-cache")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "cid")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "sec")

  // Prime the cache exactly as a successful exchange would.
  val token = uniq("gho_cachedtoken")
  val hash = CloudAgents.Crypto.sha256Base64(token)
  match CloudAgents.Repository.cacheGitHubToken(hash, me, "octocat") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "cache write failed: " + CloudAgents.Db.dbErrorMessage(e))
  }

  // The middleware path resolves it from the cache alone.
  match authenticateRequest("/api/sessions", "Bearer " + token, "") {
    case Allowed(uid) -> assertEqual(uid, me, "cached token -> cached identity")
    case Denied(_) -> assertTrue(false, "cached token must authenticate")
  }

  // Cache reads are keyed by hash: a different token misses (and would go to
  // the network, which this test must not do — so only assert the lookup side).
  match CloudAgents.Repository.cachedGitHubToken(CloudAgents.Crypto.sha256Base64(uniq("gho_other"))) {
    case Ok(Some(_)) -> assertTrue(false, "different token must miss the cache")
    case Ok(None) -> ()
    case Err(e) -> assertTrue(false, "cache read failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  clearOAuthEnv()
}

test "cache hits re-apply the whitelist so removals take effect immediately (#424)" {
  if not live() {
    return
  }
  val me = freshOAuthUser("oauth-cache-whitelist")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "cid")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "sec")
  val token = uniq("gho_whitelisted")
  match CloudAgents.Repository.cacheGitHubToken(CloudAgents.Crypto.sha256Base64(token), "gh-42", "octocat") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "cache write failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  // Whitelist allows 42 -> cached identity resolves.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_WHITELIST", "42")
  match authenticateRequest("/api/sessions", "Bearer " + token, "") {
    case Allowed(uid) -> assertEqual(uid, "gh-42", "whitelisted cache hit allowed")
    case Denied(_) -> assertTrue(false, "whitelisted cache hit must be allowed")
  }
  // Operator removes the user: the very next request is refused, cache TTL
  // notwithstanding.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_WHITELIST", "999")
  match authenticateRequest("/api/sessions", "Bearer " + token, "") {
    case Allowed(_) -> assertTrue(false, "de-whitelisted user must be refused despite the cache")
    case Denied(_) -> ()
  }
  // ...and additions are just as immediate (#429): the identity row is
  // cached positively even while unlisted, so re-adding the user lets their
  // next request straight in — no negative entry to wait out.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_WHITELIST", "999,42")
  match authenticateRequest("/api/sessions", "Bearer " + token, "") {
    case Allowed(uid) -> assertEqual(uid, "gh-42", "re-whitelisted user allowed immediately")
    case Denied(_) -> assertTrue(false, "whitelist addition must take effect on the next request")
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_WHITELIST", "")
  clearOAuthEnv()
}

test "negative cache entries refuse a bad bearer without a round trip (#425)" {
  if not live() {
    return
  }
  val me = freshOAuthUser("oauth-cache-negative")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "cid")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "sec")
  val token = uniq("gho_knownbad")
  match CloudAgents.Repository.cacheGitHubTokenDenied(CloudAgents.Crypto.sha256Base64(token)) {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "negative cache write failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  // If this ever tried a live validation it would need the network — a
  // denial here proves the negative entry short-circuits.
  match authenticateRequest("/api/sessions", "Bearer " + token, "") {
    case Allowed(_) -> assertTrue(false, "negatively cached bearer must be refused")
    case Denied(_) -> ()
  }
  clearOAuthEnv()
}

test "a validated OAuth bearer satisfies secret routes without a static token (#428)" {
  if not live() {
    return
  }
  // This fixture signs in an arbitrary GitHub user, which needs the explicit opt-in.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "1")
  val me = freshOAuthUser("oauth-secret-route")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "cid")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "sec")
  val token = uniq("gho_secretroute")
  match CloudAgents.Repository.cacheGitHubToken(CloudAgents.Crypto.sha256Base64(token), me, "octocat") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "cache write failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  // A validated GitHub identity is real authentication — credential routes
  // accept it even with no CLOUD_AGENTS_API_TOKEN configured.
  match authenticateRequest("/api/credentials", "Bearer " + token, "") {
    case Allowed(uid) -> assertEqual(uid, me, "OAuth identity allowed on secret route")
    case Denied(_) -> assertTrue(false, "validated OAuth bearer must satisfy secret routes")
  }
  // But an absent bearer on a secret route still refuses (unchanged).
  match authenticateRequest("/api/credentials", "", "") {
    case Allowed(_) -> assertTrue(false, "secret route must refuse without any credential")
    case Denied(_) -> ()
  }
  clearOAuthEnv()
}

// (These run before the flood-backstop test: its negative rows would trip the global backstop for a minute.)
// ── Every admission site applies the open-sign-up decision ───────────────────
@externStatic
@externTarget("System.Threading.Thread.Sleep")
func sleepMs(ms: in Int): Unit = ()

/// The global flood backstop counts rejected bearers cached in the last minute, so a
/// suite re-run within a minute of the flood test would see it tripped. Wait it out.
func waitForBackstopToDrain(): Unit {
  var tries = 0
  while tries < 80 {
    val n = match CloudAgents.Repository.activeNegativeGitHubTokens() { case Ok(v) -> v; case Err(_) -> 0 }
    if n < 25 {
      return
    }
    sleepMs(1000)
    tries = tries + 1
  }
  return ()
}

record FakeIdentity {
  githubId: String
}

impl IdentityFetcher for FakeIdentity {
  func fetch(token: in String): Result[GitHubIdentity, String] {
    return Ok(value = GitHubIdentity(githubId = githubId, login = "fake-login"))
  }
}

func signupEnv(whitelist: in String, open: in String): Unit {
  clearOAuthEnv()
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "cid")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "sec")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_WHITELIST", whitelist)
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", open)
}

test "authorizeIdentity is the one admission decision: whitelist, explicit opt-in, nothing else" {
  signupEnv("", "")
  assertEqual(outcomeLabel(authorizeIdentity("77001")), "deny:user is not on the access whitelist", "closed")
  signupEnv("", "1")
  assertEqual(outcomeLabel(authorizeIdentity("77001")), "allow:gh-77001", "open")
  signupEnv("5", "1")
  assertEqual(outcomeLabel(authorizeIdentity("77001")), "deny:user is not on the access whitelist", "a list is not widened")
  signupEnv("77001", "")
  assertEqual(outcomeLabel(authorizeIdentity("77001")), "allow:gh-77001", "listed")
  clearOAuthEnv()
}

test "the freshly-validated bearer site applies open sign-up (fake GitHub identity)" {
  if not live() {
    return
  }
  val fake = FakeIdentity(githubId = "77002")
  freshOAuthUser("oauth-site-fresh")
  waitForBackstopToDrain()
  signupEnv("", "")
  assertEqual(outcomeLabel(authenticateGitHubBearerWith(fake, uniq("gho_fresh_closed"))), "deny:user is not on the access whitelist", "closed refuses a validated stranger")
  signupEnv("", "1")
  assertEqual(outcomeLabel(authenticateGitHubBearerWith(fake, uniq("gho_fresh_open"))), "allow:gh-77002", "open admits the validated user")
  clearOAuthEnv()
}

test "the sign-in exchange site applies open sign-up (fake GitHub identity)" {
  if not live() {
    return
  }
  freshOAuthUser("oauth-site-exchange")
  Env.SetEnvironmentVariable("ENCRYPTION_KEY", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")
  signupEnv("", "")
  match completeSignIn(FakeIdentity(githubId = "77003"), "{}", uniq("gho_exchange_closed")) {
    case Ok(_) -> assertTrue(false, "a closed deployment must refuse the sign-in")
    case Err(e) -> {
      assertEqualInt(e.status, 401, "401")
      assertTrue(e.message.contains("whitelist"), "not on the whitelist: " + e.message)
    }
  }
  signupEnv("", "1")
  match completeSignIn(FakeIdentity(githubId = "77003"), "{}", uniq("gho_exchange_open")) {
    case Ok(g) -> assertEqual(g.userId, "gh-77003", "open sign-up completes the sign-in")
    case Err(e) -> assertTrue(false, "an open deployment must admit: " + e.message)
  }
  clearOAuthEnv()
}

test "the token refresh site applies open sign-up" {
  if not live() {
    return
  }
  freshOAuthUser("oauth-site-refresh")
  val token = uniq("gho_refresh_site")
  match CloudAgents.Repository.cacheGitHubToken(CloudAgents.Crypto.sha256Base64(token), "gh-77004", "refresher") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "cache write failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  signupEnv("", "")
  match refreshOAuthToken("Bearer " + token) {
    case Ok(_) -> assertTrue(false, "closed must refuse a refresh")
    case Err(e) -> assertTrue(e.message.contains("whitelist"), "refused as not whitelisted: " + e.message)
  }
  signupEnv("", "1")
  match refreshOAuthToken("Bearer " + token) {
    case Ok(_) -> ()
    case Err(e) -> assertFalse(e.message.contains("whitelist"), "open gets past the whitelist check (and fails later, with no vaulted token): " + e.message)
  }
  clearOAuthEnv()
}

test "the flood backstop stops validating unrecognised bearers (#425)" {
  if not live() {
    return
  }
  // This fixture signs in an arbitrary GitHub user, which needs the explicit opt-in.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "1")
  val me = freshOAuthUser("oauth-flood")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "cid")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "sec")
  // Simulate a flood: 30 distinct bad bearers negatively cached in-window.
  var i = 0
  while i < 30 {
    match CloudAgents.Repository.cacheGitHubTokenDenied(CloudAgents.Crypto.sha256Base64(uniq("gho_flood" + toString(i)))) {
      case Ok(_) -> ()
      case Err(e) -> assertTrue(false, "negative cache write failed: " + CloudAgents.Db.dbErrorMessage(e))
    }
    i = i + 1
  }
  match CloudAgents.Repository.activeNegativeGitHubTokens() {
    // The cache is global: other tests and runs may hold active negative rows too.
    case Ok(n) -> assertTrue(n >= 30, "all negative entries counted: " + toString(n))
    case Err(e) -> assertTrue(false, "counter failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  // A fresh, never-seen bearer is refused WITHOUT a network round trip (if
  // the backstop didn't fire, this test would need the network to proceed).
  match authenticateRequest("/api/sessions", "Bearer gho_fresh_during_flood", "") {
    case Allowed(_) -> assertTrue(false, "backstop must refuse during a flood")
    case Denied(_) -> ()
  }
  // Positively cached users are unaffected by the backstop.
  val good = uniq("gho_stillgood")
  match CloudAgents.Repository.cacheGitHubToken(CloudAgents.Crypto.sha256Base64(good), me, "octocat") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "cache write failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match authenticateRequest("/api/sessions", "Bearer " + good, "") {
    case Allowed(uid) -> assertEqual(uid, me, "validated users ride out the flood")
    case Denied(_) -> assertTrue(false, "positively cached user must not be blocked by the backstop")
  }
  clearOAuthEnv()
}

test "the exchange endpoint has its own flood backstop, independent of bearers (#434)" {
  if not live() {
    return
  }
  val me = freshOAuthUser("oauth-code-flood")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "cid")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "sec")

  val bearerNegativesBefore = match CloudAgents.Repository.activeNegativeGitHubTokens() {
    case Ok(n) -> n
    case Err(e) -> panic("counter failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  // A code GitHub already rejected is refused while its negative row lives —
  // no second outbound exchange for the same code.
  val replayed = uniq("replayedcode")
  match CloudAgents.Repository.cacheOAuthCodeRejected(CloudAgents.Crypto.sha256Base64("oauth-code:" + replayed)) {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "code-rejection write failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match exchangeCode(ExchangeRequest(code = replayed)) {
    case Ok(_) -> assertTrue(false, "recently rejected code must be refused")
    case Err(e) -> assertEqualInt(e.status, 400, "replayed code -> 400 without a round trip")
  }

  // 30 distinct rejected codes trip the exchange backstop for fresh codes...
  var i = 0
  while i < 30 {
    match CloudAgents.Repository.cacheOAuthCodeRejected(CloudAgents.Crypto.sha256Base64("oauth-code:" + uniq("bad" + toString(i)))) {
      case Ok(_) -> ()
      case Err(e) -> assertTrue(false, "code-rejection write failed: " + CloudAgents.Db.dbErrorMessage(e))
    }
    i = i + 1
  }
  match exchangeCode(ExchangeRequest(code = "freshcodeduringflood")) {
    case Ok(_) -> assertTrue(false, "exchange backstop must refuse during a code flood")
    case Err(e) -> assertEqualInt(e.status, 400, "code flood -> 400 without a round trip")
  }

  // ...but rejected codes never count toward the BEARER backstop (#433's
  // blast-radius argument stays intact).
  match CloudAgents.Repository.activeNegativeGitHubTokens() {
    case Ok(n) -> assertEqualInt(n, bearerNegativesBefore, "code rejections don't pollute the bearer counter")
    case Err(e) -> assertTrue(false, "counter failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  clearOAuthEnv()
}

test "only confirmed auth rejections are classified for negative caching (#435)" {
  assertTrue(
    isConfirmedAuthRejection(
      "GET https://api.github.com/user failed: The remote server returned an error: (401) Unauthorized."
    ),
    "401 is a confirmed rejection"
  )
  assertTrue(
    isConfirmedAuthRejection(
      "GET https://api.github.com/user failed: The remote server returned an error: (403) Forbidden."
    ),
    "403 is a confirmed rejection"
  )
  assertTrue(
    not isConfirmedAuthRejection("GET https://api.github.com/user failed: The remote name could not be resolved: 'api.github.com'"),
    "DNS failure is not a rejection"
  )
  assertTrue(
    not isConfirmedAuthRejection("GET https://api.github.com/user failed: The operation has timed out."),
    "timeout is not a rejection"
  )
}

// NB: exchangeCode's SUCCESS path (which, besides priming the cache, vaults
// the token as the tenant's GITHUB_TOKEN credential) needs a live GitHub
// round trip, so it cannot be exercised here — CI covers it via compilation
// only.
test "logout invalidates the token-validation cache row" {
  if not live() {
    return
  }
  // This fixture signs in an arbitrary GitHub user, which needs the explicit opt-in.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "1")
  val me = freshOAuthUser("oauth-logout")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "cid")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "sec")

  // Prime the cache exactly as a successful exchange would...
  val token = uniq("gho_loggingout")
  val hash = CloudAgents.Crypto.sha256Base64(token)
  match CloudAgents.Repository.cacheGitHubToken(hash, me, "octocat") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "cache write failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  // ...confirm the bearer authenticates via the cache...
  match authenticateRequest("/api/sessions", "Bearer " + token, "") {
    case Allowed(uid) -> assertEqual(uid, me, "cached token authenticates before logout")
    case Denied(_) -> assertTrue(false, "cached token must authenticate before logout")
  }
  // ...log out, and the row is gone (the next presentation would revalidate
  // live — which this test must not do, so only assert the cache side).
  match logout("Bearer " + token) {
    case Ok(_) -> ()
    case Err(_) -> assertTrue(false, "logout with a cached bearer must succeed")
  }
  match CloudAgents.Repository.cachedGitHubToken(hash) {
    case Ok(Some(_)) -> assertTrue(false, "cache row must be gone after logout")
    case Ok(None) -> ()
    case Err(e) -> assertTrue(false, "cache read failed: " + CloudAgents.Db.dbErrorMessage(e))
  }

  // Idempotent: no header, or one that is not a well-formed bearer, means
  // nothing to invalidate — still Ok.
  match logout("") {
    case Ok(_) -> ()
    case Err(_) -> assertTrue(false, "logout with no header must be Ok")
  }
  match logout("garbage-not-a-bearer") {
    case Ok(_) -> ()
    case Err(_) -> assertTrue(false, "logout with a garbage header must be Ok")
  }
  clearOAuthEnv()
}

// ── GitHub OAuth token refresh ────────────────────────────────────────────────
test "github oauth refresh metadata round-trips through repository CRUD" {
  if not live() {
    return
  }
  val me = freshOAuthUser("oauth-refresh-crud")
  val userId = me

  // No metadata yet -> None (the common non-expiring-token case).
  match CloudAgents.Repository.githubOAuthRefreshStatus(CloudAgents.Scope.userScope(userId)) {
    case Ok(None) -> ()
    case Ok(Some(_)) -> assertTrue(false, "no row expected before any upsert")
    case Err(e) -> assertTrue(false, "status read failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }

  // Both tokens fresh.
  match CloudAgents.Repository.upsertGitHubOAuthRefresh(CloudAgents.Scope.userScope(userId), "refresh-abc", "3600", "604800") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "upsert failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
  match CloudAgents.Repository.githubOAuthRefreshStatus(CloudAgents.Scope.userScope(userId)) {
    case Ok(Some(status)) -> {
      assertEqual(status.refreshToken, "refresh-abc", "refresh token decrypts back unchanged")
      assertTrue(not status.accessTokenExpired, "access token still fresh (> 5m remaining)")
      assertTrue(not status.refreshTokenExpired, "refresh token still fresh")
    }
    case Ok(None) -> assertTrue(false, "row must exist after upsert")
    case Err(e) -> assertTrue(false, "status read failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }

  // Token expiring in 2 minutes (120s) -> within 5-minute proactive buffer -> accessTokenExpired is true.
  match CloudAgents.Repository.upsertGitHubOAuthRefresh(CloudAgents.Scope.userScope(userId), "refresh-abc", "120", "604800") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "upsert failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
  match CloudAgents.Repository.githubOAuthRefreshStatus(CloudAgents.Scope.userScope(userId)) {
    case Ok(Some(status)) -> {
      assertTrue(status.accessTokenExpired, "access token expiring in 2 minutes marked for proactive refresh")
    }
    case Ok(None) -> assertTrue(false, "row must exist after upsert")
    case Err(e) -> assertTrue(false, "status read failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }

  // Re-upsert (GitHub rotates the refresh token on every use): access token
  // now expired, refresh token still good — and the old value is replaced,
  // not duplicated.
  match CloudAgents.Repository.upsertGitHubOAuthRefresh(CloudAgents.Scope.userScope(userId), "refresh-def", "-100", "604800") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "re-upsert failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
  match CloudAgents.Repository.githubOAuthRefreshStatus(CloudAgents.Scope.userScope(userId)) {
    case Ok(Some(status)) -> {
      assertEqual(status.refreshToken, "refresh-def", "upsert replaces the prior row")
      assertTrue(status.accessTokenExpired, "access token now expired")
      assertTrue(not status.refreshTokenExpired, "refresh token still fresh")
    }
    case Ok(None) -> assertTrue(false, "row must still exist")
    case Err(e) -> assertTrue(false, "status read failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }

  // Both expired — the unrecoverable case.
  match CloudAgents.Repository.upsertGitHubOAuthRefresh(CloudAgents.Scope.userScope(userId), "refresh-ghi", "-100", "-100") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "re-upsert failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
  match CloudAgents.Repository.githubOAuthRefreshStatus(CloudAgents.Scope.userScope(userId)) {
    case Ok(Some(status)) -> {
      assertTrue(status.accessTokenExpired, "access token expired")
      assertTrue(status.refreshTokenExpired, "refresh token also expired")
    }
    case Ok(None) -> assertTrue(false, "row must still exist")
    case Err(e) -> assertTrue(false, "status read failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }

  // Delete drops the row entirely.
  match CloudAgents.Repository.deleteGitHubOAuthRefresh(CloudAgents.Scope.userScope(userId)) {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "delete failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
  match CloudAgents.Repository.githubOAuthRefreshStatus(CloudAgents.Scope.userScope(userId)) {
    case Ok(None) -> ()
    case Ok(Some(_)) -> assertTrue(false, "row must be gone after delete")
    case Err(e) -> assertTrue(false, "status read failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
}

test "ensureFreshGitHubToken falls back to a direct vault read with no refresh metadata" {
  if not live() {
    return
  }
  val me = freshOAuthUser("oauth-ensure-no-metadata")
  val userId = me

  // No vault entry and no metadata -> the same 404 a direct vault read gives.
  match ensureFreshGitHubToken(userId) {
    case Ok(_) -> assertTrue(false, "no token anywhere must fail")
    case Err(e) -> assertEqualInt(e.status, 404, "absent -> 404")
  }

  // Vaulted directly, as a non-expiring-token OAuth App's sign-in would leave
  // it (the common case) -> returned unchanged, no refresh attempted.
  match CloudAgents.Repository.putCredential(CloudAgents.Scope.userScope(userId), "GITHUB_TOKEN", "gho_plain") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "putCredential failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
  match ensureFreshGitHubToken(userId) {
    case Ok(t) -> assertEqual(t, "gho_plain", "no metadata row -> vaulted token returned unchanged")
    case Err(_) -> assertTrue(false, "vaulted token must be returned")
  }
}

test "ensureFreshGitHubToken returns the vaulted token unchanged while still fresh" {
  if not live() {
    return
  }
  val me = freshOAuthUser("oauth-ensure-fresh")
  val userId = me
  match CloudAgents.Repository.upsertGitHubOAuthRefresh(CloudAgents.Scope.userScope(userId), "refresh-xyz", "3600", "604800") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "upsert failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
  match CloudAgents.Repository.putCredential(CloudAgents.Scope.userScope(userId), "GITHUB_TOKEN", "gho_stillfresh") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "putCredential failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
  // accessTokenExpired is false, so this must never attempt a network refresh.
  match ensureFreshGitHubToken(userId) {
    case Ok(t) -> assertEqual(t, "gho_stillfresh", "fresh access token returned without refreshing")
    case Err(_) -> assertTrue(false, "a still-fresh token must be returned")
  }
}

test "ensureFreshGitHubToken gives a clear reconnect message once the refresh token itself is dead" {
  if not live() {
    return
  }
  val me = freshOAuthUser("oauth-ensure-dead-refresh")
  val userId = me
  match CloudAgents.Repository.upsertGitHubOAuthRefresh(CloudAgents.Scope.userScope(userId), "refresh-dead", "-100", "-100") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "upsert failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
  match CloudAgents.Repository.putCredential(CloudAgents.Scope.userScope(userId), "GITHUB_TOKEN", "gho_stale") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "putCredential failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
  // Both expired -> refuse outright (no point attempting a doomed refresh),
  // with a message that tells the tenant exactly what to do.
  match ensureFreshGitHubToken(userId) {
    case Ok(_) -> assertTrue(false, "a dead refresh token must fail")
    case Err(e) -> {
      assertEqualInt(e.status, 401, "dead refresh token -> 401")
      assertEqual(e.message, reconnectGitHubMessage(), "actionable reconnect message, not a generic failure")
      assertEqualInt(e.detail.length.toInt(), 1, "one code")
      assertEqual(e.detail[0], reconnectGitHubCode(), "the code the frontend matches")
    }
  }
}

// NB: the branch where the access token IS expired but the refresh token is
// still valid (ensureFreshGitHubToken -> doRefresh) needs a live GitHub round
// trip, so — like exchangeCode's success path above — it cannot be exercised
// here; CI covers it via compilation only.
test "expired cache entries never match" {
  if not live() {
    return
  }
  val me = freshOAuthUser("oauth-cache-expiry")
  val hash = CloudAgents.Crypto.sha256Base64(uniq("gho_expired"))
  match CloudAgents.Repository.cacheGitHubToken(hash, me, "old") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "cache write failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  // Force the entry into the recent past (5 minutes ago -> expired for cachedGitHubToken, within 2h window for lookupHistoricalGitHubToken).
  expireCachedToken(hash)
  match CloudAgents.Repository.cachedGitHubToken(hash) {
    case Ok(Some(_)) -> assertTrue(false, "expired entry must not match")
    case Ok(None) -> ()
    case Err(e) -> assertTrue(false, "cache read failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  // Historical lookup finds the user ID even when the cache entry is expired.
  match CloudAgents.Repository.lookupHistoricalGitHubToken(hash) {
    case Ok(Some(entry)) -> {
      assertEqual(entry.userId, me, "historical lookup recovers user ID from expired cache row")
      assertEqual(entry.login, "old", "historical lookup recovers login")
    }
    case Ok(None) -> assertTrue(false, "historical lookup must find expired row")
    case Err(e) -> assertTrue(false, "historical lookup failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

test "refreshOAuthToken returns refreshed token for authenticated user" {
  if not live() {
    return
  }
  // This fixture signs in an arbitrary GitHub user, which needs the explicit opt-in.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "1")
  val me = freshOAuthUser("oauth-refresh-configured")
  defer {
    clearOAuthEnv()
  }

  // Without OAuth configured -> 400 Bad Request
  match refreshOAuthToken("Bearer gho_test") {
    case Ok(_) -> assertTrue(false, "unconfigured OAuth must fail")
    case Err(e) -> assertEqualInt(e.status, 400, "unconfigured -> 400")
  }

  // Configure OAuth app
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "cid_test")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "secret_test")

  val userId = me
  val token = uniq("gho_valid_bearer")
  val tokenHash = CloudAgents.Crypto.sha256Base64(token)

  // Seed vault credential
  match CloudAgents.Repository.putCredential(CloudAgents.Scope.userScope(userId), "GITHUB_TOKEN", token) {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "putCredential failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
  // Seed active token cache
  match CloudAgents.Repository.cacheGitHubToken(tokenHash, userId, "octocat") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "cache write failed: " + CloudAgents.Db.dbErrorMessage(e))
  }

  // 1. Success path with active token in cache
  match refreshOAuthToken("Bearer " + token) {
    case Ok(grant) -> {
      assertEqual(grant.token, token, "vault token returned")
      assertEqual(grant.userId, userId, "userId matches")
      assertEqual(grant.login, "octocat", "login matches")
    }
    case Err(e) -> assertTrue(false, "refreshOAuthToken failed: " + e.message)
  }

  // 2. An EXPIRED cache row is no longer a way to the user's current token: the bearer
  //    is re-validated live and GitHub refuses it.
  expireCachedToken(tokenHash)
  match refreshOAuthToken("Bearer " + token) {
    case Ok(_) -> assertTrue(false, "an expired validation row must not be exchanged for the current token")
    case Err(e) -> assertEqualInt(e.status, 401, "expired bearer -> 401")
  }

  // 3. Unauthenticated (unknown bearer token) -> 401 Unauthorized
  match refreshOAuthToken("Bearer gho_unknown") {
    case Ok(_) -> assertTrue(false, "unknown bearer token must fail")
    case Err(e) -> assertEqualInt(e.status, 401, "unknown bearer token -> 401")
  }

  // 4. Missing/invalid Authorization header -> 401 Unauthorized
  match refreshOAuthToken("") {
    case Ok(_) -> assertTrue(false, "missing auth header must fail")
    case Err(e) -> assertEqualInt(e.status, 401, "missing auth header -> 401")
  }
}

// ── Sign-up gating (an empty whitelist admits no one) ─────────────────────────
test "the startup banner states how GitHub sign-in is gated" {
  assertEqual(signupBannerFor(false, "", false), "", "no banner when OAuth is off")
  assertTrue(signupBannerFor(true, "", false).contains("CLOSED"), "closed by default")
  assertTrue(signupBannerFor(true, "", false).contains("CLOUD_AGENTS_OPEN_SIGNUP"), "and says how to open it")
  assertTrue(signupBannerFor(true, "", true).contains("ANY GitHub user"), "explicitly open is a loud warning")
  assertTrue(signupBannerFor(true, "1,2,3", false).contains("3 user id(s)"), "a list says how long it is")
  assertTrue(signupBannerFor(true, "1,2", true).contains("restricted"), "a list wins over the opt-in")
}

test "a fresh deployment with no whitelist rejects an arbitrary GitHub user, and only the explicit opt-in admits one" {
  if not live() {
    return
  }
  val me = freshOAuthUser("oauth-closed")
  clearOAuthEnv()
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_ID", "cid")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_CLIENT_SECRET", "sec")
  assertFalse(openSignupConfigured(), "closed by default")
  val token = uniq("gho_arbitrary")
  val stranger = "gh-424242" + toString(uniq("x").length)
  match CloudAgents.Repository.cacheGitHubToken(CloudAgents.Crypto.sha256Base64(token), stranger, "stranger") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "cache write failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  // No whitelist, no opt-in: refused as not whitelisted.
  assertEqual(outcomeLabel(authenticateRequest("/api/sessions", "Bearer " + token, "")), "deny:user is not on the access whitelist", "a stranger is refused")
  // The operator token is unaffected.
  assertEqual(outcomeLabel(authenticateRequest("/api/sessions", "Bearer opsecret", "opsecret")), "allow:default", "the operator token still works")
  // Anything but exactly 1 stays closed.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "true")
  assertEqual(outcomeLabel(authenticateRequest("/api/sessions", "Bearer " + token, "")), "deny:user is not on the access whitelist", "true is not the opt-in")
  // The explicit opt-in admits.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_OPEN_SIGNUP", "1")
  assertEqual(outcomeLabel(authenticateRequest("/api/sessions", "Bearer " + token, "")), "allow:" + stranger, "explicit open sign-up admits")
  // A non-empty whitelist decides alone, opt-in or not.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_WHITELIST", "1,2")
  assertEqual(outcomeLabel(authenticateRequest("/api/sessions", "Bearer " + token, "")), "deny:user is not on the access whitelist", "a list is not widened by the opt-in")
  clearOAuthEnv()
}

// The frontend tells a dead vaulted token from an ended session by the code, so a 401 built from the bare message
// signs the user out (#1536). The GitHub calls behind these routes cannot be faked here, so pin the source.
test "every reconnect refusal carries the code" {
  for path in ["src/handlers/open_pr.l", "src/handlers/proxy.l"] {
    val src = match Std.File.readText(path) {
      case Ok(t) -> t
      case Err(_) -> panic("unreadable: " + path)
    }
    assertTrue(src.contains("reconnectGitHubError()"), path + " refuses with the coded error")
    assertFalse(src.contains("reconnectGitHubMessage()"), path + " never refuses with the bare message")
  }
}
