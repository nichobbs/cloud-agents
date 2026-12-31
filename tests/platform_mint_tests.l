//! The platform-mint client (docs/runner-credentials.md "Platform-minted tokens"): request shaping, the
//! outcome decided by the body's `error` code and not the bare status, the checks on a 2xx reply, the
//! revoke of a token that will not be used, and that no key or token reaches a message. Offline: a fake
//! port stands in for the platform, a fake GitHub port records the revoke.
@test_module
package CloudAgents.PlatformMintTests

import Std.Core
import Std.Environment
import Std.Testing
import CloudAgents.GitHubApp
import CloudAgents.PlatformMint
import CloudAgents.RunnerCredentials
import extern System.Environment as Env

val now: Long = 1700000000.toLong()
val secretToken = "ghs_PLATFORMSECRET0123456789"
val keyText = "tmk_mintkey_SECRETVALUE"
val runJson = "{\"checks\":\"read\",\"contents\":\"write\",\"metadata\":\"read\",\"pull_requests\":\"write\"}"
val readJson = "{\"checks\":\"read\",\"contents\":\"read\",\"metadata\":\"read\",\"pull_requests\":\"read\"}"
val pushJson = "{\"contents\":\"write\",\"metadata\":\"read\",\"pull_requests\":\"write\"}"

func refs1(): slice[String] {
  val r: slice[String] = ["Acme/Web"]
  return r
}

func refs2(): slice[String] {
  val r: slice[String] = ["acme/web", "acme/api"]
  return r
}

func okBody(reposJson: in String, exp: in String): String {
  return "{\"token\":\"" + secretToken + "\",\"expiresAt\":\"" + exp + "\",\"installationId\":\"9002\",\"repos\":" + reposJson +
    ",\"permissions\":{}}"
}

func good(): PlatformReply {
  return PlatformReply(status = 200, body = okBody("[\"acme/web\"]", "2023-11-14T23:13:20Z"))
}

func map(r: in PlatformReply): PlatformOutcome {
  return mapReply(r, refs1(), runJson, now)
}

func label(o: in PlatformOutcome): String {
  return match o {
    case PlatformMinted(_, _, _, _, _) -> "minted"
    case PlatformNotCovered -> "not_covered"
    case PlatformUnavailable(_) -> "unavailable"
    case PlatformRefused(_) -> "refused"
  }
}

func messageOf(o: in PlatformOutcome): String {
  return match o {
    case PlatformRefused(m) -> m
    case PlatformUnavailable(r) -> r
    case _ -> ""
  }
}

// ─── Shaping ─────────────────────────────────────────────────────────────────
test "the request body names the repositories and the profile, nothing else" {
  assertEqual(requestJson(refs2(), "run"), "{\"repos\":[\"acme/web\",\"acme/api\"],\"profile\":\"run\"}", "two repositories")
  assertEqual(requestJson(refs1(), "push"), "{\"repos\":[\"Acme/Web\"],\"profile\":\"push\"}", "one repository")
}

test "profileOf maps exactly the three permission sets and nothing else" {
  assertEqual(profileOf(runJson, runJson, readJson, pushJson), "run", "run")
  assertEqual(profileOf(readJson, runJson, readJson, pushJson), "read", "read")
  assertEqual(profileOf(pushJson, runJson, readJson, pushJson), "push", "push")
  assertEqual(profileOf("{\"contents\":\"admin\"}", runJson, readJson, pushJson), "", "an unknown set has no profile")
  assertEqual(profileOf("", runJson, readJson, pushJson), "", "empty has none")
}

test "the mint-key shape is the opaque-bearer rule" {
  assertTrue(isValidKey("tmk_abc_123"), "a plain key")
  assertFalse(isValidKey(""), "empty")
  assertFalse(isValidKey("a b"), "a space")
  assertFalse(isValidKey("a\nb"), "a newline")
  assertFalse(isValidKey("caf\u{00e9}"), "non-ASCII")
}

test "the platform URL setting is normalised, and an unusable one is reported, never used" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_PLATFORM_URL", "https://platform.example.com/")
  assertEqual(configuredUrl(), "https://platform.example.com", "trailing slash removed")
  assertFalse(urlSettingInvalid(), "valid")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_PLATFORM_URL", "https://user:pw@platform.example.com")
  assertEqual(configuredUrl(), "", "user-info refused")
  assertTrue(urlSettingInvalid(), "reported invalid")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_PLATFORM_URL", "ftp://platform.example.com")
  assertEqual(configuredUrl(), "", "not http(s)")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_PLATFORM_URL", "")
  assertEqual(configuredUrl(), "", "unset")
  assertFalse(urlSettingInvalid(), "unset is not invalid")
}

// ─── The outcome ─────────────────────────────────────────────────────────────
test "a good 2xx reply is a token for exactly the requested repositories" {
  match map(good()) {
    case PlatformMinted(token, expiresAt, installationId, permissions, repos) -> {
      assertEqual(token, secretToken, "the token")
      assertEqual(expiresAt, "2023-11-14T23:13:20Z", "the expiry")
      assertEqual(installationId, "9002", "the installation")
      assertEqual(permissions, runJson, "the permissions are what was asked, not what the reply says")
      assertEqualInt(repos.length, 1, "one repository")
      assertEqual(repos[0], "Acme/Web", "as asked, case kept for the grant record")
    }
    case _ -> assertTrue(false, "expected a token")
  }
}

test "a 2xx reply that does not check out is refused" {
  assertEqual(label(map(PlatformReply(status = 200, body = "not json"))), "refused", "not json")
  assertEqual(label(map(PlatformReply(status = 200, body = "[]"))), "refused", "not an object")
  assertEqual(
    label(map(PlatformReply(status = 200, body = "{\"expiresAt\":\"2023-11-14T23:13:20Z\",\"installationId\":\"1\",\"repos\":[\"acme/web\"]}"))),
    "refused",
    "no token"
  )
  assertEqual(label(map(PlatformReply(status = 200, body = okBody("[\"acme/web\"]", "2023-11-14T21:00:00Z")))), "refused", "already expired")
  assertEqual(label(map(PlatformReply(status = 200, body = okBody("[\"acme/web\"]", "2023-11-15T23:13:20Z")))), "refused", "more than an hour")
  assertEqual(label(map(PlatformReply(status = 200, body = okBody("[\"acme/web\"]", "soon")))), "refused", "not an RFC 3339 time")
  assertEqual(
    label(map(PlatformReply(status = 200, body = "{\"token\":\"t\",\"expiresAt\":\"2023-11-14T23:13:20Z\",\"installationId\":\"x1\",\"repos\":[\"acme/web\"]}"))),
    "refused",
    "an installation id that is not digits"
  )
  assertEqual(label(map(PlatformReply(status = 200, body = okBody("[\"acme/web\",\"acme/other\"]", "2023-11-14T23:13:20Z")))), "refused", "an extra repository")
  assertEqual(label(map(PlatformReply(status = 200, body = okBody("[\"acme/other\"]", "2023-11-14T23:13:20Z")))), "refused", "a different repository")
  assertEqual(label(map(PlatformReply(status = 200, body = okBody("[]", "2023-11-14T23:13:20Z")))), "refused", "no repositories")
  assertEqual(label(map(PlatformReply(status = 200, body = okBody("\"acme/web\"", "2023-11-14T23:13:20Z")))), "refused", "repos not an array")
  assertEqual(label(map(PlatformReply(status = 200, body = okBody("[5]", "2023-11-14T23:13:20Z")))), "refused", "repos not strings")
}

test "a repeated name never stands in for a missing repository, and a repeat is otherwise ignored (#1514)" {
  assertEqual(
    label(mapReply(PlatformReply(status = 200, body = okBody("[\"acme/web\",\"acme/web\"]", "2023-11-14T23:13:20Z")), refs2(), runJson, now)),
    "refused", "one of two repeated"
  )
  assertEqual(
    label(mapReply(PlatformReply(status = 200, body = okBody("[\"acme/web\",\"acme/web\"]", "2023-11-14T23:13:20Z")), refs1(), runJson, now)),
    "minted", "the one repository asked for, named twice"
  )
}

test "two requested repositories match in any order and any case" {
  val reply = PlatformReply(status = 200, body = okBody("[\"ACME/api\",\"acme/WEB\"]", "2023-11-14T23:13:20Z"))
  assertEqual(label(mapReply(reply, refs2(), runJson, now)), "minted", "same set")
}

test "not_covered and unavailable are decided by the body's error code, not the bare status" {
  assertEqual(label(map(PlatformReply(status = 404, body = "{\"error\":\"not_covered\"}"))), "not_covered", "404 not_covered")
  assertEqual(label(map(PlatformReply(status = 503, body = "{\"error\":\"unavailable\"}"))), "unavailable", "503 unavailable")
  assertEqual(label(map(PlatformReply(status = 0, body = ""))), "unavailable", "unreachable or timed out")
  assertEqual(label(map(PlatformReply(status = 404, body = "<html>Not Found</html>"))), "refused", "a 404 from a wrong address is a stop")
  assertEqual(label(map(PlatformReply(status = 404, body = ""))), "refused", "a bare 404 is a stop")
  assertEqual(label(map(PlatformReply(status = 404, body = "{\"error\":\"unavailable\"}"))), "refused", "the code must match the status")
  assertEqual(label(map(PlatformReply(status = 503, body = "{\"error\":\"not_covered\"}"))), "refused", "and the other way round")
  assertEqual(label(map(PlatformReply(status = 503, body = "Service Unavailable"))), "refused", "a proxy's 503 is a stop")
  assertEqual(label(map(PlatformReply(status = 503, body = "{\"error\":\"database unavailable\"}"))), "refused", "the middleware's 503 is a stop")
  assertEqual(label(map(PlatformReply(status = 200, body = "{\"error\":\"not_covered\"}"))), "refused", "a 200 is never a coverage answer")
}

test "every other answer refuses the run, with a fixed message that names no key and no token" {
  val statuses: slice[Int] = [400, 401, 403, 413, 429, 500, 502, 504, 302]
  var i = 0
  while i < statuses.length {
    val o = map(PlatformReply(status = statuses[i], body = "{\"error\":\"mint_failed\",\"echo\":\"" + keyText + "\"}"))
    assertEqual(label(o), "refused", "status " + toString(statuses[i]))
    assertFalse(messageOf(o).contains(keyText), "the message never carries a key")
    assertFalse(messageOf(o).contains("echo"), "nor the body")
    i = i + 1
  }
  assertTrue(messageOf(map(PlatformReply(status = 401, body = ""))).contains("401"), "the status is named")
}

// ─── The call ────────────────────────────────────────────────────────────────
protected type Seen {
  var url: String = ""
  var key: String = ""
  var body: String = ""
  var revoked: String = ""
  entry setCall(u: in String, k: in String, b: in String): Unit {
    url = u
    key = k
    body = b
  }
  entry setRevoked(v: in String): Unit {
    revoked = v
  }
  entry getUrl(): String {
    return url
  }
  entry getKey(): String {
    return key
  }
  entry getBody(): String {
    return body
  }
  entry getRevoked(): String {
    return revoked
  }
}

val seen = Seen()

record CapturingPlatform {
  reply: PlatformReply
}

impl PlatformPort for CapturingPlatform {
  func post(url: in String, key: in String, body: in String): PlatformReply {
    seen.setCall(url, key, body)
    return reply
  }
}

record RecordingGitHub {
}

impl GitHubPort for RecordingGitHub {
  func get(path: in String, jwt: in String): Result[String, String] {
    return Err(error = "GET x failed: (500) unused")
  }

  func post(path: in String, jwt: in String, body: in String): Result[String, String] {
    return Err(error = "POST x failed: (500) unused")
  }

  func delete(path: in String, bearer: in String): Result[String, String] {
    seen.setRevoked(path + "|" + bearer)
    return Ok(value = "")
  }
}

func source(): PlatformSource {
  return PlatformSource(baseUrl = "https://platform.example.com", key = keyText)
}

test "mint posts to the route with the key as the bearer and returns the checked outcome" {
  seen.setCall("", "", "")
  seen.setRevoked("")
  val o = mint(CapturingPlatform(reply = good()), RecordingGitHub(), source(), refs1(), "run", runJson, now)
  assertEqual(label(o), "minted", "minted")
  assertEqual(seen.getUrl(), "https://platform.example.com/api/runner-tokens", "the route")
  assertEqual(seen.getKey(), keyText, "the key is the bearer")
  assertEqual(seen.getBody(), "{\"repos\":[\"Acme/Web\"],\"profile\":\"run\"}", "only repos and the profile")
  assertFalse(seen.getBody().contains(keyText), "the key is not in the body")
  assertEqual(seen.getRevoked(), "", "a good token is not revoked")
}

test "a 2xx token that will not be used is revoked at GitHub, a non-2xx has none to revoke" {
  seen.setRevoked("")
  val wide = PlatformReply(status = 200, body = okBody("[\"acme/web\",\"acme/secret\"]", "2023-11-14T23:13:20Z"))
  val o = mint(CapturingPlatform(reply = wide), RecordingGitHub(), source(), refs1(), "run", runJson, now)
  assertEqual(label(o), "refused", "refused")
  assertEqual(seen.getRevoked(), "/installation/token|" + secretToken, "revoked with the token itself")
  assertFalse(messageOf(o).contains(secretToken), "and the message does not carry it")
  seen.setRevoked("")
  val none = mint(CapturingPlatform(reply = PlatformReply(status = 502, body = "{\"error\":\"mint_failed\"}")), RecordingGitHub(), source(), refs1(), "run", runJson, now)
  assertEqual(label(none), "refused", "refused")
  assertEqual(seen.getRevoked(), "", "nothing to revoke")
}

// The real port against a local fake platform: runs only when PLATFORM_MINT_FAKE_URL is set
// (scripts/test-platform-mint.sh starts the fake and sets it); it checks the HTTP mechanics the pure
// tests cannot: the bearer header, the JSON body, a non-2xx's status and body, a timeout, no redirects,
// the response cap, and an unreachable address.
func fakeUrl(): String {
  return Std.Environment.getVarOrDefault("PLATFORM_MINT_FAKE_URL", "")
}

test "the real port reports the status and body of any reply, and status 0 when it cannot" {
  val base = fakeUrl()
  if base.length.toInt() == 0 {
    println("SKIP: set PLATFORM_MINT_FAKE_URL (scripts/test-platform-mint.sh) to run the real-port checks")
    return
  }
  val port = RealPlatformPort()
  val ok = port.post(base + "/ok", keyText, "{\"repos\":[\"acme/web\"],\"profile\":\"run\"}")
  assertEqualInt(ok.status, 200, "200")
  assertTrue(ok.body.contains("\"echoAuth\":\"Bearer " + keyText + "\""), "the bearer header arrived: " + ok.body)
  assertTrue(ok.body.contains("\"echoBody\":\"{\\\"repos\\\":[\\\"acme/web\\\"],\\\"profile\\\":\\\"run\\\"}\""), "the JSON body arrived: " + ok.body)
  val nc = port.post(base + "/not_covered", keyText, "{}")
  assertEqualInt(nc.status, 404, "a 404 is reported, not thrown")
  assertEqual(errorCodeOf(nc.body), "not_covered", "with its body")
  val un = port.post(base + "/unavailable", keyText, "{}")
  assertEqualInt(un.status, 503, "a 503 is reported")
  assertEqual(errorCodeOf(un.body), "unavailable", "with its body")
  val red = port.post(base + "/redirect", keyText, "{}")
  assertEqualInt(red.status, 302, "a redirect is not followed")
  val slow = port.post(base + "/slow", keyText, "{}")
  assertEqualInt(slow.status, 0, "a reply slower than the bound is status 0")
  val big = port.post(base + "/big", keyText, "{}")
  assertEqualInt(big.status, oversizedStatus, "a response over the cap is told apart from an unreachable platform")
  val gone = port.post("http://127.0.0.1:1/x", keyText, "{}")
  assertEqualInt(gone.status, 0, "an unreachable address is status 0")
}

test "the platform URL must be https, so the key and the token are never sent in clear off this host" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_PLATFORM_URL", "http://platform.example")
  assertEqual(configuredUrl(), "", "plain http is not used")
  assertTrue(urlSettingInvalid(), "and it is reported")
  for url in ["https://platform.example", "http://127.0.0.1:8080", "http://localhost:8080"] {
    Env.SetEnvironmentVariable("CLOUD_AGENTS_PLATFORM_URL", url)
    assertEqual(configuredUrl(), url, "allowed")
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_PLATFORM_URL", "http://127.0.0.1.example.com")
  assertEqual(configuredUrl(), "", "a look-alike of loopback is not loopback")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_PLATFORM_URL", "")
}

test "a reply over the size cap is a refusal, not an unreachable platform" {
  assertEqual(label(map(PlatformReply(status = oversizedStatus, body = ""))), "refused", "no downgrade")
}
