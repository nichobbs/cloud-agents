@test_module
package CloudAgents.RunnerBrokerTests

import Std.Core
import Std.Testing
import CloudAgents.GitHubApp
import CloudAgents.KeyCache
import CloudAgents.RunnerBroker
import CloudAgents.RunnerCredentials
import extern System.Environment as Env

val secretToken = "ghs_BROKERSECRET0123456789"

val goodReply = "{\"token\":\"ghs_BROKERSECRET0123456789\",\"expires_at\":\"2023-11-14T23:13:20Z\",\"repository_selection\":\"selected\"}"

val testKey: String = generateKeyPem()
val tenantKey: String = generateKeyPem()
val noTenant: Option[TenantApp] = None

record FakeGitHub {
  lookupStatus: Int
  mintStatus: Int
  revokeStatus: Int
}

func errorText(method: in String, status: in Int): String {
  if status == 0 {
    return method + " https://api.github.com/x failed: The remote name could not be resolved"
  }
  return method + " https://api.github.com/x failed: (" + toString(status) + ") unexpected status"
}

impl GitHubPort for FakeGitHub {
  func get(path: in String, jwt: in String): Result[String, String] {
    if lookupStatus != 200 {
      return Err(error = errorText("GET", lookupStatus))
    }
    return Ok(value = "{\"id\":4242}")
  }

  func post(path: in String, jwt: in String, body: in String): Result[String, String] {
    if mintStatus != 200 {
      return Err(error = errorText("POST", mintStatus))
    }
    return Ok(value = goodReply)
  }

  func delete(path: in String, bearer: in String): Result[String, String] {
    if path != "/installation/token" or bearer != secretToken {
      return Err(error = errorText("DELETE", 401))
    }
    if revokeStatus != 204 {
      return Err(error = errorText("DELETE", revokeStatus))
    }
    return Ok(value = "")
  }
}

func app(): Option[AppConfig] {
  return Some(value = AppConfig(appId = "123456", keyPem = testKey))
}

func resolve(lookup: in Int, mint: in Int, requireApp: in Bool, needsRepo: in Bool, repoUrl: in String, extra: in String): RepoCredential {
  return resolveRepoCredential(FakeGitHub(lookupStatus = lookup, mintStatus = mint, revokeStatus = 204), noTenant, app(), requireApp, needsRepo, repoUrl, extra, 1700000000.toLong())
}

func label(c: in RepoCredential): String {
  return match c {
    case AppToken(_, _, _, _, _, _) -> "app_token"
    case VaultFallback(_, _) -> "vault"
    case NoRepoCredential -> "none"
    case RepoRefused(_) -> "refused"
  }
}

func textOf(c: in RepoCredential): String {
  return match c {
    case AppToken(_, _, _, _, _, _) -> ""
    case VaultFallback(_, r) -> r
    case NoRepoCredential -> ""
    case RepoRefused(m) -> m
  }
}

test "a run that needs a repository credential gets an App token restricted to its repositories" {
  match resolve(200, 200, false, true, "https://github.com/acme/web", "https://github.com/acme/api|main") {
    case AppToken(token, expiresAt, installationId, permissions, repos, _) -> {
      assertEqual(token, secretToken, "the token")
      assertEqual(expiresAt, "2023-11-14T23:13:20Z", "its expiry")
      assertEqual(installationId, "4242", "the installation")
      assertEqual(permissions, permissionsJson(), "the minimum permissions")
      assertEqual(repos[0], "acme/web", "first repository")
      assertEqual(repos[1], "acme/api", "second repository")
    }
    case _ -> assertTrue(false, "an App token was expected")
  }
}

test "an observer or a profile with no repository grant gets no repository credential, and no token is minted" {
  // The fake would mint if asked: the answer is None regardless.
  assertEqual(label(resolve(200, 200, false, false, "https://github.com/acme/web", "")), "none", "not needed")
  assertEqual(label(resolve(200, 200, true, false, "https://github.com/acme/web", "")), "none", "not needed, even when App tokens are required")
}

test "without an App the vault token is used as today, unless App tokens are required" {
  val none: Option[AppConfig] = None
  val loose = resolveRepoCredential(FakeGitHub(lookupStatus = 200, mintStatus = 200, revokeStatus = 204), noTenant, none, false, true, "https://github.com/acme/web", "", 1700000000.toLong())
  assertEqual(label(loose), "vault", "falls back")
  val strict = resolveRepoCredential(FakeGitHub(lookupStatus = 200, mintStatus = 200, revokeStatus = 204), noTenant, none, true, true, "https://github.com/acme/web", "", 1700000000.toLong())
  assertEqual(label(strict), "refused", "refused")
  assertTrue(textOf(strict).contains("CLOUD_AGENTS_REQUIRE_APP_TOKENS"), "says why: " + textOf(strict))
}

test "no installation and uncovered repositories fall back, and are refused when App tokens are required" {
  assertEqual(label(resolve(404, 200, false, true, "https://github.com/acme/web", "")), "vault", "no installation")
  assertEqual(label(resolve(200, 200, false, true, "https://github.com/acme/web", "https://gitlab.com/x/y|main")), "vault", "not covered")
  assertEqual(label(resolve(404, 200, true, true, "https://github.com/acme/web", "")), "refused", "no installation, required")
  assertEqual(label(resolve(200, 200, true, true, "https://github.com/acme/web", "https://gitlab.com/x/y|main")), "refused", "not covered, required")
  // A 422 from the mint is a refusal, never a fallback: it can mean the App lacks a permission.
  assertEqual(label(resolve(200, 422, false, true, "https://github.com/acme/web", "")), "refused", "422 refuses even without REQUIRE")
}

test "any other failure refuses the run: a GitHub error never silently widens it to the user's token" {
  for status in [401, 403, 422, 429, 500, 503, 0] {
    val onLookup = resolve(status, 200, false, true, "https://github.com/acme/web", "")
    assertEqual(label(onLookup), "refused", "lookup " + toString(status))
    val onMint = resolve(200, status, false, true, "https://github.com/acme/web", "")
    assertEqual(label(onMint), "refused", "mint " + toString(status))
    assertFalse(textOf(onMint).contains(secretToken), "no token in the refusal")
    assertTrue(textOf(onMint).contains("was not started"), "says the run was not started: " + textOf(onMint))
  }
}

test "a session one installation cannot cover falls back, or is refused when required" {
  val twoOwners = "https://github.com/else/api|main"
  assertEqual(label(resolve(200, 200, false, true, "https://github.com/acme/web", twoOwners)), "vault", "two owners")
  assertEqual(label(resolve(200, 200, true, true, "https://github.com/acme/web", twoOwners)), "refused", "two owners, required")
  assertTrue(textOf(resolve(200, 200, true, true, "https://github.com/acme/web", twoOwners)).contains("more than one GitHub owner"), "names the problem")
  assertEqual(label(resolve(200, 200, true, true, "https://gitlab.com/acme/web", "")), "refused", "a non-GitHub repository, required")
}

test "the source names the grant record uses" {
  assertEqual(sourceName(NoRepoCredential), "none", "none")
  assertEqual(sourceName(VaultFallback(kind = "not_configured", reason = "x")), "vault", "vault")
  assertEqual(sourceName(RepoRefused(message = "x")), "none", "a refused run records nothing delivered")
  val names: slice[String] = ["a/b"]
  assertEqual(sourceName(AppToken(token = "t", expiresAt = "e", installationId = "1", permissions = "{}", repos = names, source = "app_token")), "app_token", "app token")
}

// ─── Settings ────────────────────────────────────────────────────────────────
test "the compatibility and requirement switches read exactly 1 from the environment" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION", "1")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_REQUIRE_APP_TOKENS", "1")
  assertTrue(legacyInjection(), "legacy on")
  assertTrue(requireAppTokens(), "required on")
  for v in ["", "0", "true", "yes", "11", " 1"] {
    Env.SetEnvironmentVariable("CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION", v)
    Env.SetEnvironmentVariable("CLOUD_AGENTS_REQUIRE_APP_TOKENS", v)
    assertFalse(legacyInjection(), "legacy off for '" + v + "'")
    assertFalse(requireAppTokens(), "required off for '" + v + "'")
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_REQUIRE_APP_TOKENS", "")
}

func joined(lines: in slice[String]): String {
  var acc = ""
  for l in lines {
    acc = acc + l + "\n"
  }
  return acc
}

test "the startup banners state the credential mode and the App state" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_APP_ID", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY_B64", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_REQUIRE_APP_TOKENS", "")
  val plain = joined(startupBanners())
  assertTrue(plain.contains("least privilege"), "the default mode: " + plain)
  assertTrue(plain.contains("not configured"), "no App: " + plain)
  Env.SetEnvironmentVariable("CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION", "1")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_REQUIRE_APP_TOKENS", "1")
  val strict = joined(startupBanners())
  assertTrue(strict.contains("LEGACY injection"), "legacy: " + strict)
  assertTrue(strict.contains("REFUSED"), "required without an App is loud: " + strict)
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_APP_ID", "123456")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY", testKey)
  val configured = joined(startupBanners())
  assertTrue(configured.contains("CONFIGURED (App 123456)"), "configured: " + configured)
  assertTrue(configured.contains("NO fallback"), "strict policy stated: " + configured)
  assertFalse(configured.contains("BEGIN RSA"), "the key never appears in a banner")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY", "-----BEGIN RSA PRIVATE KEY-----\nnope\n-----END RSA PRIVATE KEY-----")
  val broken = joined(startupBanners())
  assertTrue(broken.contains("unusable"), "a bad key is reported: " + broken)
  assertFalse(broken.contains("nope"), "without echoing it")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_APP_ID", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_REQUIRE_APP_TOKENS", "")
}

func kindOf(c: in RepoCredential): String {
  return match c {
    case VaultFallback(k, _) -> k
    case _ -> "-"
  }
}

test "a fallback records why: not configured, not installed, or repositories not covered" {
  val none: Option[AppConfig] = None
  val unconfigured = resolveRepoCredential(FakeGitHub(lookupStatus = 200, mintStatus = 200, revokeStatus = 204), noTenant, none, false, true, "https://github.com/acme/web", "", 1700000000.toLong())
  assertEqual(kindOf(unconfigured), "not_configured", "no App")
  assertEqual(kindOf(resolve(404, 200, false, true, "https://github.com/acme/web", "")), "no_installation", "not installed")
  assertEqual(kindOf(resolve(200, 200, false, true, "https://github.com/acme/web", "https://github.com/else/api|main")), "repos_not_covered", "two owners")
}

test "a run's stashed token is revoked once at its end, and only its own" {
  val ok = FakeGitHub(lookupStatus = 200, mintStatus = 200, revokeStatus = 204)
  assertTrue(stashRunToken("s-revoke-1", "r1", secretToken), "kept")
  assertEqual(revokeRunTokenWith(ok, "s-revoke-1", "r1"), "revoked", "revoked")
  assertEqual(revokeRunTokenWith(ok, "s-revoke-1", "r1"), "none", "taken out: never revoked twice")
  assertEqual(revokeRunTokenWith(ok, "s-never-stashed", "r1"), "none", "another session's end revokes nothing")
  val _ = stashRunToken("s-revoke-2", "r1", secretToken)
  assertEqual(revokeRunTokenWith(FakeGitHub(lookupStatus = 200, mintStatus = 200, revokeStatus = 500), "s-revoke-2", "r1"), "failed", "a failed revoke is reported, not thrown")
  assertEqual(revokeRunTokenWith(ok, "s-revoke-2", "r1"), "none", "and the token is dropped from memory either way")
}

test "overlapping runs of one session each keep and revoke their own token (#1369)" {
  val ok = FakeGitHub(lookupStatus = 200, mintStatus = 200, revokeStatus = 204)
  val _a = stashRunToken("s-overlap", "run-a", secretToken)
  val _b = stashRunToken("s-overlap", "run-b", secretToken)
  assertEqual(revokeRunTokenWith(ok, "s-overlap", "run-b"), "revoked", "run B's end revokes B's token")
  assertEqual(revokeRunTokenWith(ok, "s-overlap", "run-b"), "none", "B's token is gone")
  assertEqual(revokeRunTokenWith(ok, "s-overlap", "run-a"), "revoked", "A's token survived B's revoke and is revoked at A's end")
}

test "newRunKey is unique per run" {
  assertTrue(newRunKey() != newRunKey(), "two keys differ")
  assertTrue(newRunKey().length.toInt() > 0, "non-empty")
}

test "a full table reports the token was not kept instead of dropping it silently (#1369)" {
  var i = 0
  var lastKept = true
  while i < 2001 {
    lastKept = stashRunToken("s-fill-" + toString(i), "r", secretToken)
    i = i + 1
  }
  assertFalse(lastKept, "past the cap the stash says it was not kept")
  // Drain the shared table so later tests are unaffected.
  var j = 0
  while j < 2001 {
    val _ = revokeRunTokenWith(FakeGitHub(lookupStatus = 200, mintStatus = 200, revokeStatus = 204), "s-fill-" + toString(j), "r")
    j = j + 1
  }
}

test "a renewal swaps the session's newest stashed token and revokes the one it replaces" {
  val gh = FakeGitHub(lookupStatus = 200, mintStatus = 200, revokeStatus = 204)
  assertTrue(stashRunToken("s-swap", "run-a", secretToken), "stashed")
  // The fake accepts a revoke only of secretToken, so "swapped" proves the OLD token was the one revoked.
  assertEqual(swapRunTokenWith(gh, "s-swap", "ghs_NEWER_TOKEN"), "swapped", "the old token was revoked")
  // The stash now holds the newer token: the fake refuses to revoke it, which the end path reports as failed.
  assertEqual(revokeRunTokenWith(gh, "s-swap", "run-a"), "failed", "the run's end revokes the newer token, not the old one")
}

test "a renewal with no stashed run keeps its token, and the next renewal revokes it (#1416)" {
  val gh = FakeGitHub(lookupStatus = 200, mintStatus = 200, revokeStatus = 204)
  // No run is stashed (API restart): the previous token is unknown, but the renewed one is kept.
  assertEqual(swapRunTokenWith(gh, "s-swap-none", secretToken), "untracked", "nothing to revoke, the new token is kept")
  // The fake accepts a revoke only of secretToken, so "swapped" proves the kept token was the one revoked.
  assertEqual(swapRunTokenWith(gh, "s-swap-none", "ghs_NEWER_TOKEN"), "swapped", "the next renewal revokes the token the untracked one left")
  // A new run of the session supersedes the untracked slot (its token is expired by then anyway).
  assertTrue(stashRunToken("s-swap-none", "run-b", secretToken), "a new run stashes")
  assertEqual(revokeRunTokenWith(gh, "s-swap-none", "run-b"), "revoked", "the new run's end revokes its own token")
  assertEqual(swapRunTokenWith(gh, "s-swap-none", "ghs_EVEN_NEWER"), "untracked", "after the run ends a straggler starts a fresh untracked slot")
}

test "a renewal for a run whose stash was full is revoked by that run's end (#1416)" {
  val gh = FakeGitHub(lookupStatus = 200, mintStatus = 200, revokeStatus = 204)
  var i = 0
  while i < 2000 {
    val _ = stashRunToken("s-full-" + toString(i), "r", secretToken)
    i = i + 1
  }
  // The table is full, so the run's own token is not kept (but its key is recorded).
  assertFalse(stashRunToken("s-late", "run-late", secretToken), "not kept at run start")
  // Make room (as another run ending would) and renew: the new token goes under the run's own key.
  assertEqual(revokeRunTokenWith(gh, "s-full-0", "r"), "revoked", "room made")
  assertEqual(swapRunTokenWith(gh, "s-late", secretToken), "untracked", "no previous token, the new one is kept")
  assertEqual(revokeRunTokenWith(gh, "s-late", "run-late"), "revoked", "the run's end revokes the renewed token")
  var j = 1
  while j < 2000 {
    val _ = revokeRunTokenWith(gh, "s-full-" + toString(j), "r")
    j = j + 1
  }
}

test "a renewal when the table is full and nothing is stashed is reported as dropped (#1416)" {
  val gh = FakeGitHub(lookupStatus = 200, mintStatus = 200, revokeStatus = 204)
  var i = 0
  while i < 2000 {
    val _ = stashRunToken("s-dfull-" + toString(i), "r", secretToken)
    i = i + 1
  }
  assertEqual(swapRunTokenWith(gh, "s-dropped", secretToken), "untracked_dropped", "no room: the token is not kept, and that is said")
  var j = 0
  while j < 2000 {
    val _ = revokeRunTokenWith(gh, "s-dfull-" + toString(j), "r")
    j = j + 1
  }
}

test "a failed revoke of the replaced token is reported but the swap stands" {
  val gh = FakeGitHub(lookupStatus = 200, mintStatus = 200, revokeStatus = 500)
  assertTrue(stashRunToken("s-swap-fail", "run-a", secretToken), "stashed")
  assertEqual(swapRunTokenWith(gh, "s-swap-fail", "ghs_NEWER_TOKEN"), "swapped_revoke_failed", "the old token could not be revoked")
  val _ = revokeRunTokenWith(gh, "s-swap-fail", "run-a")
}

test "the startup warns when a switch is set to something other than 1" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_APP_ID", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY_B64", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_REQUIRE_APP_TOKENS", "true")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION", "")
  val typo = joined(startupBanners())
  assertTrue(typo.contains("CLOUD_AGENTS_REQUIRE_APP_TOKENS is set but not to exactly 1"), "the typo is called out: " + typo)
  assertTrue(typo.contains("fall back to the user's own GitHub token"), "and what it means")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_REQUIRE_APP_TOKENS", "1")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION", "yes")
  val legacyTypo = joined(startupBanners())
  assertFalse(legacyTypo.contains("CLOUD_AGENTS_REQUIRE_APP_TOKENS is set but"), "1 is fine")
  assertTrue(legacyTypo.contains("CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION is set but not to exactly 1"), "the legacy typo: " + legacyTypo)
  Env.SetEnvironmentVariable("CLOUD_AGENTS_REQUIRE_APP_TOKENS", "0")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION", "")
  assertFalse(joined(startupBanners()).contains("is set but not"), "an explicit 0 is not a typo")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_REQUIRE_APP_TOKENS", "")
}

// ─── Per-tenant App (docs/tenant-github-apps.md) ─────────────────────────────
/// A GitHub that answers according to which key signed the App JWT: `goodKey` finds an
/// installation and mints; `deniedKey` is rejected with 401; any other key has no
/// installation (404).
record KeyedGitHub {
  goodKey: String
  deniedKey: String
}

impl GitHubPort for KeyedGitHub {
  func get(path: in String, jwt: in String): Result[String, String] {
    if verifyJwt(jwt, goodKey) {
      return Ok(value = "{\"id\":4242}")
    }
    if deniedKey.length > 0 and verifyJwt(jwt, deniedKey) {
      return Err(error = errorText("GET", 401))
    }
    return Err(error = errorText("GET", 404))
  }

  func post(path: in String, jwt: in String, body: in String): Result[String, String] {
    return Ok(value = goodReply)
  }

  func delete(path: in String, bearer: in String): Result[String, String] {
    return Ok(value = "")
  }
}

func tenant(requireTokens: in Bool): Option[TenantApp] {
  return Some(value = TenantApp(cfg = AppConfig(appId = "654321", keyPem = tenantKey), requireTokens = requireTokens, strictIsolation = false))
}

func keyed(good: in String, denied: in String, t: in Option[TenantApp], platform: in Option[AppConfig], requireApp: in Bool): RepoCredential {
  return resolveRepoCredential(KeyedGitHub(goodKey = good, deniedKey = denied), t, platform, requireApp, true, "https://github.com/acme/web", "", 1700000000.toLong())
}

test "a tenant App is used when it is installed, even with no platform App" {
  val noPlatform: Option[AppConfig] = None
  assertEqual(label(keyed(tenantKey, "", tenant(false), noPlatform, false)), "app_token", "tenant App alone")
  assertEqual(label(keyed(tenantKey, "", tenant(false), app(), false)), "app_token", "tenant App first")
}

test "a tenant App that is not installed falls through to the platform App, then the vault" {
  assertEqual(label(keyed(testKey, "", tenant(false), app(), false)), "app_token", "platform App covers it")
  val noPlatform: Option[AppConfig] = None
  assertEqual(label(keyed("", "", tenant(false), noPlatform, false)), "vault", "nothing installed: vault")
  assertEqual(kindOf(keyed("", "", tenant(false), noPlatform, false)), "no_installation", "and why")
}

test "a tenant App that fails hard refuses the run: the platform App is not a substitute" {
  val r = keyed(testKey, tenantKey, tenant(false), app(), false)
  assertEqual(label(r), "refused", "tenant App rejected (401) while the platform App would have worked")
  assertTrue(textOf(r).contains("401"), "says why: " + textOf(r))
}

test "a tenant's requireTokens forbids the vault fallback for that tenant only" {
  val noPlatform: Option[AppConfig] = None
  assertEqual(label(keyed("", "", tenant(true), noPlatform, false)), "refused", "required by the tenant")
  assertEqual(label(keyed(tenantKey, "", tenant(true), noPlatform, false)), "app_token", "still minted when installed")
  assertEqual(label(keyed(testKey, "", tenant(true), app(), false)), "app_token", "the platform App is an App token, so it still counts")
  assertEqual(label(keyed("", "", tenant(false), noPlatform, true)), "refused", "the deployment switch applies too")
}

test "no tenant App and no platform App behaves as before" {
  val noPlatform: Option[AppConfig] = None
  assertEqual(kindOf(keyed("", "", noTenant, noPlatform, false)), "not_configured", "vault")
  assertEqual(label(keyed("", "", noTenant, noPlatform, true)), "refused", "refused when required")
}

func strictTenant(requireTokens: in Bool): Option[TenantApp] {
  return Some(value = TenantApp(cfg = AppConfig(appId = "654321", keyPem = tenantKey), requireTokens = requireTokens, strictIsolation = true))
}

test "strict isolation never tries the platform App" {
  // The platform App would cover the repository; a strict tenant still does not get it.
  assertEqual(label(keyed(testKey, "", strictTenant(false), app(), false)), "vault", "falls to the vault, not the platform App")
  assertEqual(label(keyed(testKey, "", strictTenant(true), app(), false)), "refused", "with requireTokens: refused")
  assertEqual(label(keyed(tenantKey, "", strictTenant(true), app(), false)), "app_token", "its own App still mints")
}

test "the refusal for a missing App names no single source" {
  val noPlatform: Option[AppConfig] = None
  val r = keyed("", "", noTenant, noPlatform, true)
  assertEqual(label(r), "refused", "required and nothing configured")
  assertTrue(textOf(r).contains("organisation's GitHub App setting"), "names both sources: " + textOf(r))
  val t = keyed("", "", tenant(true), noPlatform, false)
  assertEqual(label(t), "refused", "required by the tenant")
}

val retention: Long = 7200000.toLong()

/// Empty the shared table of whatever earlier tests left (evicted as expired by an insert far in the future).
func flushRunTokens(): Unit {
  val gh = FakeGitHub(lookupStatus = 200, mintStatus = 200, revokeStatus = 204)
  val _ = stashRunTokenAt("s-flush", "r", secretToken, nowMillis() + retention * 100.toLong())
  val _r = revokeRunTokenWith(gh, "s-flush", "r")
  return ()
}

test "an untracked straggler renewal is evicted once it is older than the retention (#1430)" {
  flushRunTokens()
  val gh = FakeGitHub(lookupStatus = 200, mintStatus = 200, revokeStatus = 204)
  val t0: Long = nowMillis()
  val before = runTokenCount()
  assertEqual(swapRunTokenAt(gh, "s-strag", secretToken, t0), "untracked", "kept in the untracked slot")
  assertEqualInt(runTokenCount(), before + 1, "it occupies a slot")
  // Within the retention a later insert leaves it alone.
  assertTrue(stashRunTokenAt("s-other-1", "r", secretToken, t0 + retention - 1.toLong()), "stashed")
  assertEqualInt(runTokenCount(), before + 2, "the straggler is still there")
  // Past the retention the next insert drops it (its token expired at GitHub long before).
  assertTrue(stashRunTokenAt("s-other-2", "r", secretToken, t0 + retention + 1.toLong()), "stashed")
  assertEqualInt(runTokenCount(), before + 2, "the straggler was evicted, the two live ones remain")
  assertFalse(runTokenHeld("s-strag"), "no token is held for the straggler session any more")
  val _a = revokeRunTokenWith(gh, "s-other-1", "r")
  val _b = revokeRunTokenWith(gh, "s-other-2", "r")
  assertEqualInt(runTokenCount(), before, "the table is back to where it started")
}

test "a tracked run's token inside the retention is never evicted by other inserts (#1430)" {
  flushRunTokens()
  val gh = FakeGitHub(lookupStatus = 200, mintStatus = 200, revokeStatus = 204)
  val t0: Long = nowMillis()
  assertTrue(stashRunTokenAt("s-live", "run-live", secretToken, t0), "stashed")
  var i = 0
  while i < 50 {
    val _ = stashRunTokenAt("s-noise-" + toString(i), "r", secretToken, t0 + retention - 1000.toLong() + i.toLong())
    i = i + 1
  }
  // A renewal refreshes the age: the swapped-in token survives a later insert that would have evicted the original.
  assertEqual(swapRunTokenAt(gh, "s-live", "ghs_NEWER_TOKEN", t0 + retention - 10.toLong()), "swapped", "old token revoked")
  assertTrue(stashRunTokenAt("s-late", "r", secretToken, t0 + retention + 100.toLong()), "stashed")
  assertEqual(revokeRunTokenWith(gh, "s-live", "run-live"), "failed", "the renewed token is still there for the run's end to revoke")
  var j = 0
  while j < 50 {
    val _ = revokeRunTokenWith(gh, "s-noise-" + toString(j), "r")
    j = j + 1
  }
  val _x = revokeRunTokenWith(gh, "s-late", "r")
}

test "a table full of expired entries makes room for a new run (#1430)" {
  flushRunTokens()
  val gh = FakeGitHub(lookupStatus = 200, mintStatus = 200, revokeStatus = 204)
  val t0: Long = nowMillis()
  var i = 0
  while i < 2000 {
    val _ = stashRunTokenAt("s-old-" + toString(i), "r", secretToken, t0)
    i = i + 1
  }
  assertFalse(stashRunTokenAt("s-new-full", "r", secretToken, t0 + 1.toLong()), "full while the entries are young")
  assertTrue(stashRunTokenAt("s-new", "r", secretToken, t0 + retention + 1.toLong()), "room once they expire")
  assertEqual(revokeRunTokenWith(gh, "s-new", "r"), "revoked", "and it is revoked at its end as usual")
  assertEqual(revokeRunTokenWith(gh, "s-old-0", "r"), "none", "an evicted entry is gone")
}
