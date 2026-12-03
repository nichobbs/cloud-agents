//! Proxy handler tests: pure validators plus the no-credential paths against
//! the Postgres store (a fresh user's vault is empty).
@test_module
package CloudAgents.ProxyTests

import Std.Core
import Std.Environment
import CloudAgents.Scope
import Std.Testing
import Std.Uuid
import CloudAgents.Proxy
import CloudAgents.GitHubApi
import CloudAgents.Repository
import CloudAgents.Auth
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.PgStore.Tenancy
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
  println("SKIP: proxy tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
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

// ── Notes ─────────────────────────────────────────────────────────────────────
//
// NB: no network path is ever exercised here — the no-credential tests fail
// closed at the vault lookup (404) before any outbound request could happen,
// and everything else is a pure validator. ENCRYPTION_KEY is deliberately NOT
// set: decryptedCredentialValue answers Ok(None) for an absent row before any
// decryption, so an empty vault needs no crypto configuration.

// ── Pure validators ───────────────────────────────────────────────────────────

test "isValidProxyPage accepts 1..10 and nothing else" {
  assertTrue(isValidProxyPage("1"), "1 ok")
  assertTrue(isValidProxyPage("5"), "5 ok")
  assertTrue(isValidProxyPage("9"), "9 ok")
  assertTrue(isValidProxyPage("10"), "10 ok")
  assertTrue(not isValidProxyPage(""), "empty rejected")
  assertTrue(not isValidProxyPage("0"), "0 rejected")
  assertTrue(not isValidProxyPage("11"), "11 rejected")
  assertTrue(not isValidProxyPage("100"), "3 digits rejected")
  assertTrue(not isValidProxyPage("-1"), "sign rejected")
  assertTrue(not isValidProxyPage("1a"), "trailing letter rejected")
  assertTrue(not isValidProxyPage("a"), "letter rejected")
  assertTrue(not isValidProxyPage(" 1"), "space rejected")
  // A leading zero is harmless: "01" parses to 1, stays in range, and GitHub
  // treats page=01 as page 1 — accepted by the value rule.
  assertTrue(isValidProxyPage("01"), "leading-zero form of an in-range page accepted")
}

test "isValidOwnerOrRepo enforces the GitHub-name charset" {
  assertTrue(isValidOwnerOrRepo("nichobbs"), "plain owner ok")
  assertTrue(isValidOwnerOrRepo("cloud-agents"), "hyphenated ok")
  assertTrue(isValidOwnerOrRepo("repo.name"), "dotted ok")
  assertTrue(isValidOwnerOrRepo("under_score"), "underscore ok")
  assertTrue(isValidOwnerOrRepo("A1"), "alnum ok")
  assertTrue(not isValidOwnerOrRepo(""), "empty rejected")
  assertTrue(not isValidOwnerOrRepo("-leading"), "leading hyphen rejected")
  assertTrue(not isValidOwnerOrRepo(".leading"), "leading dot rejected")
  assertTrue(not isValidOwnerOrRepo("a/b"), "slash rejected")
  assertTrue(not isValidOwnerOrRepo("a b"), "space rejected")
  assertTrue(not isValidOwnerOrRepo("a\"b"), "quote rejected")
  assertTrue(not isValidOwnerOrRepo("a\\b"), "backslash rejected")
  assertTrue(not isValidOwnerOrRepo("a?b"), "question mark rejected")
  assertTrue(not isValidOwnerOrRepo("a#b"), "hash rejected")
  assertTrue(not isValidOwnerOrRepo("a%b"), "percent rejected")
  var oversized = ""
  var i = 0
  while i < 101 {
    oversized = oversized + "a"
    i = i + 1
  }
  assertTrue(not isValidOwnerOrRepo(oversized), "101 chars rejected")
  assertTrue(isValidOwnerOrRepo(oversized.substring(0, 100)), "100 chars ok")
}

test "isValidProxyBranch allows slashes but stays URL-safe" {
  assertTrue(isValidProxyBranch("main"), "main ok")
  assertTrue(isValidProxyBranch("feature/one"), "one slash ok")
  assertTrue(isValidProxyBranch("a/b/c"), "nested ok")
  assertTrue(isValidProxyBranch("v1.2.3"), "dots ok")
  assertTrue(isValidProxyBranch("fix-42_x"), "hyphen underscore ok")
  assertTrue(not isValidProxyBranch(""), "empty rejected")
  assertTrue(not isValidProxyBranch("-flag"), "leading hyphen rejected")
  assertTrue(not isValidProxyBranch(".hidden"), "leading dot rejected")
  assertTrue(not isValidProxyBranch("a..b"), "double dot rejected")
  assertTrue(not isValidProxyBranch("a b"), "space rejected")
  assertTrue(not isValidProxyBranch("a\"b"), "quote rejected")
  assertTrue(not isValidProxyBranch("a\\b"), "backslash rejected")
  assertTrue(not isValidProxyBranch("a#b"), "hash rejected")
  assertTrue(not isValidProxyBranch("a?b"), "question mark rejected")
  assertTrue(not isValidProxyBranch("a%b"), "percent rejected")
  assertTrue(not isValidProxyBranch("a:b"), "colon rejected")
  assertTrue(not isValidProxyBranch("a~b"), "tilde rejected")
  assertTrue(not isValidProxyBranch("a^b"), "caret rejected")
  var oversized = ""
  var i = 0
  while i < 256 {
    oversized = oversized + "b"
    i = i + 1
  }
  assertTrue(not isValidProxyBranch(oversized), "256 chars rejected")
  assertTrue(isValidProxyBranch(oversized.substring(0, 255)), "255 chars ok")
}

test "isKnownProxyHarness knows exactly the five harnesses" {
  assertTrue(isKnownProxyHarness("claude"), "claude ok")
  assertTrue(isKnownProxyHarness("codex"), "codex ok")
  assertTrue(isKnownProxyHarness("opencode"), "opencode ok")
  assertTrue(isKnownProxyHarness("gemini"), "gemini ok")
  assertTrue(isKnownProxyHarness("antigravity"), "antigravity ok")
  assertTrue(not isKnownProxyHarness(""), "empty rejected")
  assertTrue(not isKnownProxyHarness("vim"), "unknown rejected")
  assertTrue(not isKnownProxyHarness("Claude"), "case-sensitive")
}

// ── Harness availability (#523) ────────────────────────────────────────────
//
// Env.SetEnvironmentVariable("CLOUD_AGENTS_ENABLED_HARNESSES", "") unsets it
// (.NET treats an empty value as removal) — used to reset the process-global
// var back to its default "unset" state so these tests can't leak into
// whichever test runs next.

test "isHarnessEnabled reports every harness enabled when unset (fail open)" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ENABLED_HARNESSES", "")
  assertTrue(isHarnessEnabled("claude"), "claude enabled by default")
  assertTrue(isHarnessEnabled("codex"), "codex enabled by default")
  assertTrue(isHarnessEnabled("opencode"), "opencode enabled by default")
  assertTrue(isHarnessEnabled("gemini"), "gemini enabled by default")
  assertTrue(isHarnessEnabled("antigravity"), "antigravity enabled by default")
}

test "isHarnessEnabled restricts to the configured comma-separated list" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ENABLED_HARNESSES", "claude, codex")
  assertTrue(isHarnessEnabled("claude"), "claude listed")
  assertTrue(isHarnessEnabled("codex"), "codex listed (surrounding whitespace trimmed)")
  assertTrue(not isHarnessEnabled("opencode"), "opencode not listed")
  assertTrue(not isHarnessEnabled("gemini"), "gemini not listed")
  assertTrue(not isHarnessEnabled("antigravity"), "antigravity not listed")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ENABLED_HARNESSES", "")
}

test "harnessesHandler reports the JSON enabled list, restricted or not" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ENABLED_HARNESSES", "")
  val allEnabled = harnessesHandler()
  assertTrue(allEnabled.contains("\"claude\""), "claude present when unset")
  assertTrue(allEnabled.contains("\"codex\""), "codex present when unset")
  assertTrue(allEnabled.contains("\"opencode\""), "opencode present when unset")
  assertTrue(allEnabled.contains("\"gemini\""), "gemini present when unset")
  assertTrue(allEnabled.contains("\"antigravity\""), "antigravity present when unset")

  Env.SetEnvironmentVariable("CLOUD_AGENTS_ENABLED_HARNESSES", "claude,gemini")
  val restricted = harnessesHandler()
  assertTrue(restricted.contains("\"claude\""), "claude present")
  assertTrue(restricted.contains("\"gemini\""), "gemini present")
  assertTrue(not restricted.contains("\"codex\""), "codex absent")
  assertTrue(not restricted.contains("\"opencode\""), "opencode absent")
  assertTrue(not restricted.contains("\"antigravity\""), "antigravity absent")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ENABLED_HARNESSES", "")
}

// ── Handler validation (no DB, no network) ────────────────────────────────────

test "proxy handlers reject invalid inputs with 400 before any lookup" {
  match githubReposHandler("0") {
    case Ok(_) -> assertTrue(false, "page 0 must fail")
    case Err(e) -> assertEqualInt(e.status, 400, "page 0 -> 400")
  }
  match githubReposHandler("abc") {
    case Ok(_) -> assertTrue(false, "non-numeric page must fail")
    case Err(e) -> assertEqualInt(e.status, 400, "non-numeric page -> 400")
  }
  match githubRepoHandler("-bad", "repo") {
    case Ok(_) -> assertTrue(false, "bad owner must fail")
    case Err(e) -> assertEqualInt(e.status, 400, "bad owner -> 400")
  }
  match githubRepoHandler("owner", "re po") {
    case Ok(_) -> assertTrue(false, "bad repo must fail")
    case Err(e) -> assertEqualInt(e.status, 400, "bad repo -> 400")
  }
  match githubPullsHandler("owner", "repo", "a..b") {
    case Ok(_) -> assertTrue(false, "bad branch must fail")
    case Err(e) -> assertEqualInt(e.status, 400, "bad branch -> 400")
  }
  match githubChecksHandler("owner", "repo", "a#b") {
    case Ok(_) -> assertTrue(false, "unsafe ref must fail")
    case Err(e) -> assertEqualInt(e.status, 400, "unsafe ref -> 400")
  }
  match modelsHandler("vim") {
    case Ok(_) -> assertTrue(false, "unknown harness must fail")
    case Err(e) -> assertEqualInt(e.status, 400, "unknown harness -> 400")
  }
}

// ── No-credential paths (live Postgres, fresh user with an empty vault, no network) ───────────────

test "GitHub proxy answers 404 when the vault has no GITHUB_TOKEN" {
  if not live() {
    return
  }
  val me = freshUser("proxy-no-github-token")
  match githubReposHandler("1") {
    case Ok(_) -> assertTrue(false, "empty vault must not reach GitHub")
    case Err(e) -> assertEqualInt(e.status, 404, "no vault token -> 404")
  }
  match githubRepoHandler("owner", "repo") {
    case Ok(_) -> assertTrue(false, "empty vault must not reach GitHub")
    case Err(e) -> assertEqualInt(e.status, 404, "no vault token -> 404")
  }
  match githubPullsHandler("owner", "repo", "main") {
    case Ok(_) -> assertTrue(false, "empty vault must not reach GitHub")
    case Err(e) -> assertEqualInt(e.status, 404, "no vault token -> 404")
  }
  match githubChecksHandler("owner", "repo", "main") {
    case Ok(_) -> assertTrue(false, "empty vault must not reach GitHub")
    case Err(e) -> assertEqualInt(e.status, 404, "no vault token -> 404")
  }
}

test "models proxy answers 404 when the vault has no provider keys" {
  if not live() {
    return
  }
  val me = freshUser("proxy-no-model-keys")
  match modelsHandler("claude") {
    case Ok(_) -> assertTrue(false, "empty vault must not reach any provider")
    case Err(e) -> assertEqualInt(e.status, 404, "no provider keys -> 404")
  }
  // opencode maps to four providers; still 404 with an empty vault.
  match modelsHandler("opencode") {
    case Ok(_) -> assertTrue(false, "empty vault must not reach any provider")
    case Err(e) -> assertEqualInt(e.status, 404, "no provider keys -> 404")
  }
}

test "decryptedCredentialValue is Ok(None) on an empty vault without crypto" {
  if not live() {
    return
  }
  val me = freshUser("proxy-cred-lookup")
  // ENCRYPTION_KEY is not set in this suite: absence must be decided before
  // any decryption, so this returns Ok(None) rather than a crypto error.
  match CloudAgents.Repository.decryptedCredentialValue(CloudAgents.Scope.userScope(me), "GITHUB_TOKEN") {
    case Ok(None) -> ()
    case Ok(Some(_)) -> assertTrue(false, "empty vault must have no value")
    case Err(e) -> assertTrue(false, "lookup failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
}

test "providersForHarness returns correct provider mappings" {
  val claude = providersForHarness("claude")
  assertEqualInt(claude.length.toInt(), 1, "claude length")
  assertEqual(claude[0], "anthropic", "claude content")

  val gemini = providersForHarness("gemini")
  assertEqualInt(gemini.length.toInt(), 1, "gemini length")
  assertEqual(gemini[0], "google", "gemini content")

  val antigravity = providersForHarness("antigravity")
  assertEqualInt(antigravity.length.toInt(), 1, "antigravity length")
  assertEqual(antigravity[0], "google", "antigravity content")

  val opencode = providersForHarness("opencode")
  assertEqualInt(opencode.length.toInt(), 4, "opencode length")
  assertEqual(opencode[0], "anthropic", "opencode[0]")
  assertEqual(opencode[1], "openai", "opencode[1]")
  assertEqual(opencode[2], "google", "opencode[2]")
  assertEqual(opencode[3], "opencode", "opencode[3]")
}

test "keyForProvider returns None for absent keys when vault is empty" {
  if not live() {
    return
  }
  val me = freshUser("proxy-key-lookup-empty")
  match keyForProvider("opencode") {
    case Some(_) -> assertTrue(false, "empty vault must return None")
    case None -> ()
  }
  match keyForProvider("google") {
    case Some(_) -> assertTrue(false, "empty vault must return None for google")
    case None -> ()
  }
}

test "validateKeyHandler rejects unknown providers with 400" {
  match validateKeyHandler("vim", "key") {
    case Ok(_) -> assertTrue(false, "unknown provider must fail")
    case Err(e) -> assertEqualInt(e.status, 400, "unknown provider -> 400")
  }
}


// ── The GitHub proxy's allowlist ──────────────────────────────────────────────
// The proxy may fetch exactly four GitHub reads on api.github.com (see the module's
// "whole outbound surface" comment). These tests attack that surface: the builders
// refuse hostile parts, and `isAllowedGitHubUrl` refuses every URL that is not one of
// the four shapes, however it was assembled.
func urlOf(r: in Result[String, String]): String {
  return match r {
    case Ok(u) -> u
    case Err(m) -> "ERR:" + m
  }
}

func refusedBy(r: in Result[String, String]): Bool {
  return match r {
    case Ok(_) -> false
    case Err(_) -> true
  }
}

test "the four builders produce exactly the four allowlisted URLs" {
  assertEqual(urlOf(reposPageUrl("3")), "https://api.github.com/user/repos?per_page=100&sort=pushed&direction=desc&page=3", "repos page")
  assertEqual(urlOf(repoUrl("acme", "web.app")), "https://api.github.com/repos/acme/web.app", "one repo")
  assertEqual(urlOf(pullsUrl("acme", "web", "feature/x-1")), "https://api.github.com/repos/acme/web/pulls?state=open&per_page=20&head=acme:feature/x-1", "pulls, a slashed branch")
  assertEqual(urlOf(checksUrl("acme", "web", "feature/x-1")), "https://api.github.com/repos/acme/web/commits/feature/x-1/check-runs?per_page=50", "checks, a slashed branch")
  assertTrue(isAllowedGitHubUrl(urlOf(reposPageUrl("10"))), "page 10 is allowed")
  assertTrue(isAllowedGitHubUrl(urlOf(repoUrl("a", "b"))), "allowed")
  assertTrue(isAllowedGitHubUrl(urlOf(pullsUrl("a", "b", "main"))), "allowed")
  assertTrue(isAllowedGitHubUrl(urlOf(checksUrl("a", "b", "main"))), "allowed")
}

test "hostile owners and repos never reach a URL" {
  val bad: slice[String] = [
    "", "..", ".", ".hidden", "-lead", "a/b", "a\\b", "a b", "a%2fb", "a#b", "a?b", "a&b", "a=b", "a@evil.example",
    "evil.example/x", "a\nb", "a\rb", "a\tb", "a\u{0000}b", "caf\u{00e9}", "a:b", "a;b", "a'b", "a\"b", "a<b", "%2e%2e",
    "https://evil.example", "api.github.com@evil.example"
  ]
  for o in bad {
    assertTrue(refusedBy(repoUrl(o, "repo")), "owner refused: " + o)
    assertTrue(refusedBy(repoUrl("owner", o)), "repo refused: " + o)
    assertTrue(refusedBy(pullsUrl(o, "repo", "main")), "pulls owner refused: " + o)
    assertTrue(refusedBy(checksUrl("owner", o, "main")), "checks repo refused: " + o)
  }
  var long = ""
  var i = 0
  while i < 101 {
    long = long + "a"
    i = i + 1
  }
  assertTrue(refusedBy(repoUrl(long, "r")), "101 characters")
}

test "hostile branches never reach a URL" {
  val bad: slice[String] = [
    "", "-x", ".x", "a..b", "../x", "x/../y", "a b", "a#b", "a?b", "a&b", "a=b", "a%2e%2e", "a%00", "a\\b", "a@b", "a\nb", "a\rb",
    "a:b", "a;b", "a'b", "a\"b", "a//b", "//evil.example", "/x", "x/", "https://evil.example", "x/check-runs?per_page=50&a=b"
  ]
  for b in bad {
    val p = pullsUrl("acme", "web", b)
    val c = checksUrl("acme", "web", b)
    // A branch that passes the charset but would make an unsafe URL ("a//b", "/x") is
    // still refused, by the second layer.
    assertTrue(refusedBy(p) or isAllowedGitHubUrl(urlOf(p)), "pulls: refused or provably allowlisted: " + b)
    assertTrue(refusedBy(c) or isAllowedGitHubUrl(urlOf(c)), "checks: refused or provably allowlisted: " + b)
  }
  assertTrue(refusedBy(pullsUrl("acme", "web", "a//b")), "a double slash")
  assertTrue(refusedBy(checksUrl("acme", "web", "a//b")), "a double slash")
  assertTrue(refusedBy(pullsUrl("acme", "web", "a..b")), "dot dot")
  assertTrue(refusedBy(checksUrl("acme", "web", "x#y")), "a fragment")
  assertTrue(refusedBy(checksUrl("acme", "web", "x/check-runs?per_page=50&a=b")), "an injected query")
  var long = ""
  var i = 0
  while i < 256 {
    long = long + "b"
    i = i + 1
  }
  assertTrue(refusedBy(pullsUrl("acme", "web", long)), "256 characters")
}

test "only pages 1 to 10 reach the repos listing" {
  for p in ["0", "11", "-1", "1.5", "", "01 ", "1;2", "1&x=2", "abc", "100", "1%0a"] {
    assertTrue(refusedBy(reposPageUrl(p)), "page refused: " + p)
  }
  for p in ["1", "9", "10"] {
    assertFalse(refusedBy(reposPageUrl(p)), "page accepted: " + p)
  }
}

test "isAllowedGitHubUrl refuses every URL that is not one of the four shapes" {
  val refused: slice[String] = [
    "", "https://api.github.com", "https://api.github.com/",
    "http://api.github.com/repos/a/b",
    "https://api.github.com.evil.example/repos/a/b",
    "https://api.github.com@evil.example/repos/a/b",
    "https://evil.example/repos/a/b",
    "https://api.github.com:8443/repos/a/b",
    "//api.github.com/repos/a/b",
    "https://api.github.com/user",
    "https://api.github.com/user/repos",
    "https://api.github.com/user/repos?per_page=100&sort=pushed&direction=desc&page=11",
    "https://api.github.com/user/repos?per_page=100&sort=pushed&direction=desc&page=1&x=y",
    "https://api.github.com/user/emails",
    "https://api.github.com/graphql",
    "https://api.github.com/orgs/a/repos",
    "https://api.github.com/search/code?q=secret",
    "https://api.github.com/repos/a/b/contents/.env",
    "https://api.github.com/repos/a/b/actions/secrets",
    "https://api.github.com/repos/a/b/git/refs",
    "https://api.github.com/repos/a/b/issues",
    "https://api.github.com/repos/a/b/pulls?state=all&per_page=20&head=a:x",
    "https://api.github.com/repos/a/b/pulls?state=open&per_page=20&head=other:x",
    "https://api.github.com/repos/a/b/pulls?state=open&per_page=20&head=a:x&sort=updated",
    "https://api.github.com/repos/a/b/pulls?state=open&per_page=20&head=a:",
    "https://api.github.com/repos/a/b/commits/main/status",
    "https://api.github.com/repos/a/b/commits//check-runs?per_page=50",
    "https://api.github.com/repos/a/b/commits/main/check-runs?per_page=50&x=1",
    "https://api.github.com/repos/a/b/commits/main/check-runs?per_page=100",
    "https://api.github.com/repos/a/b/",
    "https://api.github.com/repos/a",
    "https://api.github.com/repos//b",
    "https://api.github.com/repos/a/b/../../user",
    "https://api.github.com/repos/a/b%2f..%2f",
    "https://api.github.com/repos/a/b#frag",
    "https://api.github.com/repos/a/b?x=1",
    "https://api.github.com/repos/a/b c",
    "https://api.github.com/repos/a/b\r\nX-Evil: 1",
    "https://api.github.com/repos/a/b\\x",
    "https://api.github.com/repos/-a/b",
    "https://api.github.com/repos/a/.b",
    "HTTPS://API.GITHUB.COM/repos/a/b",
    "https://api.github.com/repos/a/b/pulls/1/merge"
  ]
  for u in refused {
    assertFalse(isAllowedGitHubUrl(u), "must be refused: " + u)
  }
  val allowed: slice[String] = [
    "https://api.github.com/user/repos?per_page=100&sort=pushed&direction=desc&page=1",
    "https://api.github.com/repos/a/b",
    "https://api.github.com/repos/a/b/pulls?state=open&per_page=20&head=a:main",
    "https://api.github.com/repos/a/b/pulls?state=open&per_page=20&head=a:feat/x.y-z",
    "https://api.github.com/repos/a/b/commits/main/check-runs?per_page=50",
    "https://api.github.com/repos/a/b/commits/feat/x/check-runs?per_page=50"
  ]
  for u in allowed {
    assertTrue(isAllowedGitHubUrl(u), "must be allowed: " + u)
  }
}

test "the handlers refuse hostile parts with 400 before any credential is read" {
  match githubRepoHandler("a/b", "c") {
    case Ok(_) -> assertTrue(false, "must refuse")
    case Err(e) -> assertEqualInt(e.status, 400, "owner with a slash")
  }
  match githubPullsHandler("acme", "web", "../x") {
    case Ok(_) -> assertTrue(false, "must refuse")
    case Err(e) -> assertEqualInt(e.status, 400, "dot-dot branch")
  }
  match githubChecksHandler("acme", "web", "a//b") {
    case Ok(_) -> assertTrue(false, "must refuse")
    case Err(e) -> assertEqualInt(e.status, 400, "double slash")
  }
  match githubReposHandler("99") {
    case Ok(_) -> assertTrue(false, "must refuse")
    case Err(e) -> assertEqualInt(e.status, 400, "page out of range")
  }
}

test "'&', '=', '?', '#' and friends in a branch or ref are refused at both layers" {
  for c in ["&", "=", "?", "#", "%", ";", " ", "+", ":", "@", "\\", "\"", "'", "<", ">", "|", "$", "!"] {
    val branch = "feature" + c + "x"
    assertFalse(isValidProxyBranch(branch), "the validator refuses " + c)
    assertTrue(refusedBy(pullsUrl("acme", "web", branch)), "the pulls builder refuses " + c)
    assertTrue(refusedBy(checksUrl("acme", "web", branch)), "the checks builder refuses " + c)
    // Second layer: the structural check refuses the URL that WOULD result.
    assertFalse(
      isAllowedGitHubUrl("https://api.github.com/repos/acme/web/pulls?state=open&per_page=20&head=acme:" + branch),
      "isAllowedGitHubUrl refuses a pulls URL with " + c
    )
    assertFalse(
      isAllowedGitHubUrl("https://api.github.com/repos/acme/web/commits/" + branch + "/check-runs?per_page=50"),
      "isAllowedGitHubUrl refuses a checks URL with " + c
    )
  }
  assertTrue(isValidProxyBranch("feature/x-1_2.3"), "an ordinary branch is fine")
}

test "the GitHub proxy request never follows a redirect" {
  assertFalse(githubApiGetFollowsRedirects(), "a 3xx is an error: the bearer is never replayed to another host")
}
