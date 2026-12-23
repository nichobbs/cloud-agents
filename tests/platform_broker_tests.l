//! The broker's choice between the tenant's App, the platform and cloud-agents' own App
//! (testamur `docs/specs/runner-tokens.md` section 7), against a fake platform and a fake GitHub.
@test_module
package CloudAgents.PlatformBrokerTests

import Std.Core
import Std.Testing
import CloudAgents.GitHubApp
import CloudAgents.PlatformMint
import CloudAgents.RunnerBroker
import CloudAgents.RunnerCredentials
import extern System.Environment as Env

val testKey: String = generateKeyPem()

val tenantKey: String = generateKeyPem()

val now: Long = 1700000000.toLong()

val web = "https://github.com/acme/web"

val platformReply = "{\"token\":\"ghs_PLATFORM\",\"expiresAt\":\"2023-11-14T23:13:20Z\",\"installationId\":\"77\",\"repos\":[\"acme/web\"],\"permissions\":{}}"

val appReply = "{\"token\":\"ghs_APP\",\"expires_at\":\"2023-11-14T23:13:20Z\",\"repository_selection\":\"selected\"}"

record FakePlatform {
  status: Int
  body: String
}

impl PlatformPort for FakePlatform {
  func post(url: in String, key: in String, body: in String): PlatformReply {
    return PlatformReply(status = self.status, body = self.body)
  }
}

record FakeGitHub {
  lookupStatus: Int
}

impl GitHubPort for FakeGitHub {
  func get(path: in String, jwt: in String): Result[String, String] {
    if lookupStatus != 200 {
      return Err(error = "GET x failed: (" + toString(lookupStatus) + ") unexpected status")
    }
    return Ok(value = "{\"id\":4242}")
  }

  func post(path: in String, jwt: in String, body: in String): Result[String, String] {
    return Ok(value = appReply)
  }

  func delete(path: in String, bearer: in String): Result[String, String] {
    return Ok(value = "")
  }
}

func platform(status: in Int, body: in String): Option[PlatformAccess] {
  return Some(
    value = PlatformAccess(
      port = FakePlatform(status = status, body = body),
      source = PlatformSource(baseUrl = "https://platform.example", key = "tmk_x")
    )
  )
}

val ok: Option[PlatformAccess] = platform(200, platformReply)

val notCovered: Option[PlatformAccess] = platform(404, "{\"error\":\"not_covered\"}")

val down: Option[PlatformAccess] = platform(0, "")

val revoked: Option[PlatformAccess] = platform(401, "")

val noPlatform: Option[PlatformAccess] = None

val noTenant: Option[TenantApp] = None

val noApp: Option[AppConfig] = None

func ownApp(): Option[AppConfig] {
  return Some(value = AppConfig(appId = "123456", keyPem = testKey))
}

func tenant(strict: in Bool): Option[TenantApp] {
  return Some(
    value = TenantApp(
      cfg = AppConfig(appId = "9", keyPem = tenantKey),
      requireTokens = false,
      strictIsolation = strict
    )
  )
}

func pick(
  t: in Option[TenantApp],
  p: in Option[PlatformAccess],
  a: in Option[AppConfig],
  require: in Bool,
  lookup: in Int,
): String {
  val c = resolveRepoCredentialFrom(
    FakeGitHub(lookupStatus = lookup),
    t,
    p,
    a,
    require,
    true,
    web,
    "",
    permissionsJson(),
    now
  )
  return match c {
    case AppToken(token, _, _, _, _, source) -> source + ":" + token
    case VaultFallback(kind, _) -> "vault:" + kind
    case NoRepoCredential -> "none"
    case RepoRefused(_) -> "refused"
  }
}

test "the platform is asked before cloud-agents' own App, after the tenant's own App" {
  assertEqual(pick(noTenant, ok, ownApp(), false, 200), "platform_token:ghs_PLATFORM", "platform first")
  assertEqual(pick(tenant(false), ok, ownApp(), false, 200), "app_token:ghs_APP", "tenant App first")
  assertEqual(pick(tenant(false), ok, ownApp(), false, 404), "platform_token:ghs_PLATFORM", "tenant App not installed")
}

test "not covered or unavailable falls to the next source" {
  assertEqual(pick(noTenant, notCovered, ownApp(), false, 200), "app_token:ghs_APP", "not covered, own App")
  assertEqual(pick(noTenant, down, ownApp(), false, 200), "app_token:ghs_APP", "down, own App")
  assertEqual(pick(noTenant, notCovered, noApp, false, 200), "vault:repos_not_covered", "not covered, vault")
  assertEqual(pick(noTenant, down, noApp, false, 200), "vault:platform_unavailable", "down, vault, recorded as such")
  assertEqual(
    pick(noTenant, down, ownApp(), false, 404),
    "vault:platform_unavailable",
    "stays recorded after the own App misses"
  )
}

test "requireTokens never reaches the vault token" {
  assertEqual(pick(noTenant, notCovered, noApp, true, 200), "refused", "not covered")
  assertEqual(pick(noTenant, down, noApp, true, 200), "refused", "down")
}

test "any other platform answer refuses the run even with another source available" {
  assertEqual(pick(noTenant, revoked, ownApp(), false, 200), "refused", "revoked key")
  assertEqual(pick(noTenant, platform(429, ""), ownApp(), false, 200), "refused", "rate limited")
  assertEqual(pick(noTenant, platform(404, "not found"), ownApp(), false, 200), "refused", "a wrong address")
}

test "a strict tenant never asks the platform" {
  assertEqual(pick(tenant(true), ok, ownApp(), false, 404), "vault:no_installation", "strict")
}

test "a permission set the platform has no profile for skips the platform" {
  val c = resolveRepoCredentialFrom(
    FakeGitHub(lookupStatus = 200),
    noTenant,
    ok,
    noApp,
    false,
    true,
    web,
    "",
    "{\"contents\":\"read\"}",
    now
  )
  assertEqual(sourceName(c), "vault", "skipped")
}

test "without a platform the choice is what it was" {
  assertEqual(pick(noTenant, noPlatform, ownApp(), false, 200), "app_token:ghs_APP", "own App")
  assertEqual(pick(noTenant, noPlatform, noApp, false, 200), "vault:not_configured", "nothing")
}

func banners(): String {
  var acc = ""
  for l in startupBanners() {
    acc = acc + l + "\n"
  }
  return acc
}

test "the startup banners say when runs can get tokens from the platform" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_GITHUB_APP_ID", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_REQUIRE_APP_TOKENS", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_PLATFORM_URL", "https://platform.example")
  val on = banners()
  assertTrue(on.contains("Platform-minted tokens: ENABLED"), on)
  assertTrue(on.contains("vault GITHUB_TOKEN"), "states the fallback: " + on)
  Env.SetEnvironmentVariable("CLOUD_AGENTS_REQUIRE_APP_TOKENS", "1")
  val strict = banners()
  assertFalse(strict.contains("will be REFUSED"), "a platform is a source, so not every run is refused: " + strict)
  Env.SetEnvironmentVariable("CLOUD_AGENTS_PLATFORM_URL", "ftp://nope")
  assertTrue(banners().contains("CLOUD_AGENTS_PLATFORM_URL is set but unusable"), "a bad URL is loud")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_PLATFORM_URL", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_REQUIRE_APP_TOKENS", "")
}
