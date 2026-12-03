@test_module
package CloudAgents.RunnerBrokerTests

import Std.Core
import Std.Testing
import CloudAgents.GitHubApp
import CloudAgents.RunnerBroker
import CloudAgents.RunnerCredentials
import extern System.Environment as Env

val secretToken = "ghs_BROKERSECRET0123456789"

val goodReply = "{\"token\":\"ghs_BROKERSECRET0123456789\",\"expires_at\":\"2026-12-03T10:00:00Z\",\"repository_selection\":\"selected\"}"

val testKey: String = generateKeyPem()

record FakeGitHub {
  lookupStatus: Int
  mintStatus: Int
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
}

func app(): Option[AppConfig] {
  return Some(value = AppConfig(appId = "123456", keyPem = testKey))
}

func resolve(lookup: in Int, mint: in Int, requireApp: in Bool, needsRepo: in Bool, repoUrl: in String, extra: in String): RepoCredential {
  return resolveRepoCredential(FakeGitHub(lookupStatus = lookup, mintStatus = mint), app(), requireApp, needsRepo, repoUrl, extra, 1700000000.toLong())
}

func label(c: in RepoCredential): String {
  return match c {
    case AppToken(_, _, _, _, _) -> "app_token"
    case VaultFallback(_) -> "vault"
    case NoRepoCredential -> "none"
    case RepoRefused(_) -> "refused"
  }
}

func textOf(c: in RepoCredential): String {
  return match c {
    case AppToken(_, _, _, _, _) -> ""
    case VaultFallback(r) -> r
    case NoRepoCredential -> ""
    case RepoRefused(m) -> m
  }
}

test "a run that needs a repository credential gets an App token restricted to its repositories" {
  match resolve(200, 200, false, true, "https://github.com/acme/web", "https://github.com/acme/api|main") {
    case AppToken(token, expiresAt, installationId, permissions, repos) -> {
      assertEqual(token, secretToken, "the token")
      assertEqual(expiresAt, "2026-12-03T10:00:00Z", "its expiry")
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
  val loose = resolveRepoCredential(FakeGitHub(lookupStatus = 200, mintStatus = 200), none, false, true, "https://github.com/acme/web", "", 1700000000.toLong())
  assertEqual(label(loose), "vault", "falls back")
  val strict = resolveRepoCredential(FakeGitHub(lookupStatus = 200, mintStatus = 200), none, true, true, "https://github.com/acme/web", "", 1700000000.toLong())
  assertEqual(label(strict), "refused", "refused")
  assertTrue(textOf(strict).contains("CLOUD_AGENTS_REQUIRE_APP_TOKENS=1"), "says why: " + textOf(strict))
}

test "no installation and uncovered repositories fall back, and are refused when App tokens are required" {
  assertEqual(label(resolve(404, 200, false, true, "https://github.com/acme/web", "")), "vault", "no installation")
  assertEqual(label(resolve(200, 422, false, true, "https://github.com/acme/web", "")), "vault", "not covered")
  assertEqual(label(resolve(404, 200, true, true, "https://github.com/acme/web", "")), "refused", "no installation, required")
  assertEqual(label(resolve(200, 422, true, true, "https://github.com/acme/web", "")), "refused", "not covered, required")
}

test "any other failure refuses the run: a GitHub error never silently widens it to the user's token" {
  for status in [401, 403, 429, 500, 503, 0] {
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
  assertEqual(sourceName(VaultFallback(reason = "x")), "vault", "vault")
  assertEqual(sourceName(RepoRefused(message = "x")), "none", "a refused run records nothing delivered")
  val names: slice[String] = ["a/b"]
  assertEqual(sourceName(AppToken(token = "t", expiresAt = "e", installationId = "1", permissions = "{}", repos = names)), "app_token", "app token")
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
