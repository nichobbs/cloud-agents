@test_module
package CloudAgents.GitHubAppTests

import Std.Core
import Std.Testing
import CloudAgents.GitHubApp
import CloudAgents.RunnerCredentials

val secretToken = "ghs_SECRETTOKENVALUE0123456789"

// 2023-11-14T22:13:20Z is 1700000000: the clock every mint in this file runs at. A token
// expires an hour later.
val goodReply = "{\"token\":\"ghs_SECRETTOKENVALUE0123456789\",\"expires_at\":\"2023-11-14T23:13:20Z\",\"permissions\":{\"contents\":\"write\"},\"repository_selection\":\"selected\",\"repositories\":[{\"id\":1,\"name\":\"web\"}]}"

val installationBody = "{\"id\":4242,\"account\":{\"login\":\"acme\",\"id\":7},\"app_id\":99}"

protected type RevokeSpy {
  var count: Int = 0
  entry hit(): Unit {
    count = count + 1
  }
  entry total(): Int {
    return count
  }
}

val spy = RevokeSpy()

/// A fake GitHub. It checks the App JWT on every call (a bad signature is a 401, like
/// the real thing), that each repository's installation is looked up on its own path, and
/// that the mint request body is exactly the restricted one; otherwise it answers with the
/// scripted status. A revoke must be `DELETE /installation/token` authenticated by the token.
record FakeGitHub {
  key: String
  lookupStatus: Int
  secondLookupStatus: Int
  secondInstallationBody: String
  mintStatus: Int
  mintBody: String
  wantMintPath: String
  wantMintBody: String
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
    if not verifyJwt(jwt, key) {
      return Err(error = errorText("GET", 401))
    }
    if path == "/repos/acme/web/installation" {
      if lookupStatus != 200 {
        return Err(error = errorText("GET", lookupStatus))
      }
      return Ok(value = installationBody)
    }
    if path == "/repos/acme/api/installation" {
      if secondLookupStatus != 200 {
        return Err(error = errorText("GET", secondLookupStatus))
      }
      return Ok(value = secondInstallationBody)
    }
    return Err(error = errorText("GET", 404))
  }

  func post(path: in String, jwt: in String, body: in String): Result[String, String] {
    if not verifyJwt(jwt, key) {
      return Err(error = errorText("POST", 401))
    }
    if path != wantMintPath {
      return Err(error = errorText("POST", 404))
    }
    if body != wantMintBody {
      return Err(error = errorText("POST", 400))
    }
    if mintStatus != 200 {
      return Err(error = errorText("POST", mintStatus))
    }
    return Ok(value = mintBody)
  }

  func delete(path: in String, bearer: in String): Result[String, String] {
    spy.hit()
    if path != "/installation/token" or bearer != secretToken {
      return Err(error = errorText("DELETE", 401))
    }
    if revokeStatus != 204 {
      return Err(error = errorText("DELETE", revokeStatus))
    }
    return Ok(value = "")
  }
}

val testKey: String = generateKeyPem()

func fakeWith(lookupStatus: in Int, secondLookupStatus: in Int, secondInstallation: in String, mintStatus: in Int, mintBody: in String): FakeGitHub {
  val names: slice[String] = ["web", "api"]
  return FakeGitHub(
    key = testKey, lookupStatus = lookupStatus, secondLookupStatus = secondLookupStatus, secondInstallationBody = secondInstallation,
    mintStatus = mintStatus, mintBody = mintBody, wantMintPath = "/app/installations/4242/access_tokens",
    wantMintBody = mintRequestJson(names), revokeStatus = 204
  )
}

func fake(lookupStatus: in Int, mintStatus: in Int, mintBody: in String): FakeGitHub {
  return fakeWith(lookupStatus, 200, installationBody, mintStatus, mintBody)
}

func plan(): RepoPlan {
  return planRepos("https://github.com/acme/web", "https://github.com/acme/api|main")
}

func cfg(): AppConfig {
  return AppConfig(appId = "123456", keyPem = testKey)
}

func kindOf(o: in MintOutcome): String {
  return match o {
    case Minted(_, _, _) -> "minted"
    case MintFailed(kind, _) -> kind
  }
}

func messageOf(o: in MintOutcome): String {
  return match o {
    case Minted(_, _, _) -> ""
    case MintFailed(_, m) -> m
  }
}

// ─── The JWT ─────────────────────────────────────────────────────────────────
test "the App JWT is RS256, carries the documented claims and verifies under the key" {
  val now = 1700000000.toLong()
  val jwt = match signJwt("123456", testKey, now) {
    case Ok(j) -> j
    case Err(e) -> panic("signing failed: " + e)
  }
  var parts: slice[String] = []
  var start = 0
  var i = 0
  while i <= jwt.length.toInt() {
    if i == jwt.length.toInt() or jwt.substring(i, 1) == "." {
      parts = parts.append(jwt.substring(start, i - start))
      start = i + 1
    }
    i = i + 1
  }
  assertEqual(toString(parts.length.toInt()), "3", "header.claims.signature")
  assertEqual(parts[0], base64UrlOfText(jwtHeaderJson()), "the RS256 header")
  assertEqual(parts[1], base64UrlOfText(jwtClaimsJson("123456", now)), "iat skewed, exp within ten minutes, iss the App")
  assertFalse(jwt.contains("="), "base64url without padding")
  assertFalse(jwt.contains("+") or jwt.contains("/"), "base64url alphabet")
  assertTrue(verifyJwt(jwt, testKey), "the signature verifies under the key")
}

test "a tampered JWT, another key or garbage does not verify" {
  val jwt = match signJwt("123456", testKey, 1700000000.toLong()) {
    case Ok(j) -> j
    case Err(e) -> panic(e)
  }
  val otherKey = generateKeyPem()
  assertFalse(verifyJwt(jwt, otherKey), "another key")
  val tampered = jwt.substring(0, jwt.length.toInt() - 4) + "AAAA"
  assertFalse(verifyJwt(tampered, testKey), "a changed signature")
  val dot = jwt.indexOf(".")
  val rest = jwt.substring(dot + 1, jwt.length.toInt() - dot - 1)
  val dot2 = rest.indexOf(".")
  val otherClaims = jwt.substring(0, dot + 1) + base64UrlOfText("{\"iat\":1,\"exp\":2,\"iss\":\"1\"}") + rest.substring(dot2, rest.length.toInt() - dot2)
  assertFalse(verifyJwt(otherClaims, testKey), "changed claims under the old signature")
  assertFalse(verifyJwt("not.a.jwt", testKey), "garbage")
  assertFalse(verifyJwt("", testKey), "empty")
}

test "a key that is not a key, or an App id that is not an id, signs nothing and leaks nothing" {
  match signJwt("123456", "-----BEGIN RSA PRIVATE KEY-----\nnot a key\n-----END RSA PRIVATE KEY-----", 1700000000.toLong()) {
    case Ok(_) -> assertTrue(false, "a bad key must not sign")
    case Err(e) -> {
      assertFalse(e.contains("not a key"), "the error carries no key material")
      assertTrue(e.contains("private key"), "but says what is wrong: " + e)
    }
  }
  match signJwt("12 34", testKey, 1700000000.toLong()) {
    case Ok(_) -> assertTrue(false, "a bad id must not sign")
    case Err(_) -> assertTrue(true, "refused")
  }
  match selfCheck(cfg()) {
    case Ok(_) -> assertTrue(true, "a real key passes the self-check")
    case Err(e) -> assertTrue(false, "self-check failed: " + e)
  }
}

// ─── Configuration ───────────────────────────────────────────────────────────
func cfgState(id: in String, pem: in String, b64: in String): String {
  return match configFrom(id, pem, b64) {
    case Ok(Some(_)) -> "configured"
    case Ok(None) -> "off"
    case Err(e) -> "error"
  }
}

test "the App is configured only when both the id and a key are present" {
  assertEqual(cfgState("", "", ""), "off", "nothing set: App tokens are off")
  assertEqual(cfgState("123456", testKey, ""), "configured", "id and PEM")
  assertEqual(cfgState("123456", "", "eA=="), "configured", "id and a base64 key (validity is checked later)")
  assertEqual(cfgState("123456", "", ""), "error", "an id without a key is a half configuration")
  assertEqual(cfgState("", testKey, ""), "error", "a key without an id is a half configuration")
  assertEqual(cfgState("bad id", testKey, ""), "error", "a malformed id")
}

test "a key in an env file may carry literal backslash-n instead of newlines" {
  val flat = testKey.replace("\n", "\\n")
  match configFrom("123456", flat, "") {
    case Ok(Some(c)) -> {
      match selfCheck(c) {
        case Ok(_) -> assertTrue(true, "signs")
        case Err(e) -> assertTrue(false, "a flattened PEM must still load: " + e)
      }
    }
    case _ -> assertTrue(false, "configured")
  }
}

// ─── Minting against a fake GitHub ───────────────────────────────────────────
test "a token is minted for exactly the session's repositories and permissions" {
  val o = mintForRepos(fake(200, 200, goodReply), cfg(), plan(), 1700000000.toLong())
  match o {
    case Minted(token, expiresAt, installationId) -> {
      assertEqual(token, secretToken, "the token")
      assertEqual(expiresAt, "2023-11-14T23:13:20Z", "the expiry is recorded")
      assertEqual(installationId, "4242", "the installation")
    }
    case MintFailed(k, m) -> assertTrue(false, "should mint: " + k + " " + m)
  }
}

test "the request body is the restricted one: a fake that wants another body refuses" {
  // The fake answers 400 unless the body is exactly mintRequestJson(["web","api"]).
  val wrong = FakeGitHub(
    key = testKey, lookupStatus = 200, secondLookupStatus = 200, secondInstallationBody = installationBody, mintStatus = 200,
    mintBody = goodReply, wantMintPath = "/app/installations/4242/access_tokens",
    wantMintBody = "{\"permissions\":{\"contents\":\"write\"}}", revokeStatus = 204
  )
  assertEqual(kindOf(mintForRepos(wrong, cfg(), plan(), 1700000000.toLong())), "failed", "an unrestricted body is not what was sent")
}

test "no installation (404 on the lookup) is reported as such, so the caller may fall back" {
  val o = mintForRepos(fake(404, 200, goodReply), cfg(), plan(), 1700000000.toLong())
  assertEqual(kindOf(o), "no_installation", "kind")
  assertTrue(messageOf(o).contains("acme/web"), "names the repository: " + messageOf(o))
}

test "a repository the App is not installed on is not covered, decided from the lookups before any token exists" {
  val second = mintForRepos(fakeWith(200, 404, installationBody, 200, goodReply), cfg(), plan(), 1700000000.toLong())
  assertEqual(kindOf(second), "not_covered", "the second repository is not covered")
  assertTrue(messageOf(second).contains("acme/api"), "names it: " + messageOf(second))
  val other = fakeWith(200, 200, "{\"id\":9999}", 200, goodReply)
  assertEqual(kindOf(mintForRepos(other, cfg(), plan(), 1700000000.toLong())), "not_covered", "two installations cannot share one token")
  assertEqual(kindOf(mintForRepos(fakeWith(200, 200, installationBody, 404, goodReply), cfg(), plan(), 1700000000.toLong())), "no_installation", "the installation vanished between the calls")
}

test "a 422 on the mint never falls back: it is a failure, whatever GitHub says in the body" {
  // GitHub answers 422 both for repositories the installation cannot reach and for permissions
  // the App does not hold. The body is not available to us (the platform's exception carries a
  // message only), so coverage is decided by the per-repository lookups and a 422 after they
  // succeed is a refusal: a misconfigured App must not degrade every run to the user's token.
  val o = mintForRepos(fake(200, 422, goodReply), cfg(), plan(), 1700000000.toLong())
  assertEqual(kindOf(o), "failed", "422 is a failure")
  assertTrue(messageOf(o).contains("permissions"), "says to look at the App's permissions: " + messageOf(o))
}

test "every other failure is a failure the caller must not fall back on" {
  for status in [401, 403, 429, 500, 502, 503, 418] {
    val onLookup = mintForRepos(fake(status, 200, goodReply), cfg(), plan(), 1700000000.toLong())
    assertEqual(kindOf(onLookup), "failed", "lookup " + toString(status))
    val onMint = mintForRepos(fake(200, status, goodReply), cfg(), plan(), 1700000000.toLong())
    assertEqual(kindOf(onMint), "failed", "mint " + toString(status))
    assertFalse(messageOf(onLookup).contains(secretToken), "no token in the message")
  }
  assertTrue(messageOf(mintForRepos(fake(403, 200, goodReply), cfg(), plan(), 1700000000.toLong())).contains("suspended"), "403 says why")
  assertTrue(messageOf(mintForRepos(fake(429, 200, goodReply), cfg(), plan(), 1700000000.toLong())).contains("rate limited"), "429 says why")
  assertTrue(messageOf(mintForRepos(fake(401, 200, goodReply), cfg(), plan(), 1700000000.toLong())).contains("the App id and the private key"), "401 says what to check")
}

test "a transport failure is a failure, not a fallback" {
  val o = mintForRepos(fake(0, 200, goodReply), cfg(), plan(), 1700000000.toLong())
  assertEqual(kindOf(o), "failed", "unreachable")
  assertTrue(messageOf(o).contains("could not be reached"), messageOf(o))
}

test "GitHub rejecting the App's JWT is a 401 failure (a wrong key)" {
  val wrongKey = AppConfig(appId = "123456", keyPem = generateKeyPem())
  val o = mintForRepos(fake(200, 200, goodReply), wrongKey, plan(), 1700000000.toLong())
  assertEqual(kindOf(o), "failed", "the fake verifies the signature against the right key")
  assertTrue(messageOf(o).contains("rejected the App credentials"), messageOf(o))
}

test "a response that is not a restricted token with an expiry is never delivered" {
  val unrestricted = "{\"token\":\"ghs_SECRETTOKENVALUE0123456789\",\"expires_at\":\"2023-11-14T23:13:20Z\",\"repository_selection\":\"all\"}"
  val noSelection = "{\"token\":\"ghs_SECRETTOKENVALUE0123456789\",\"expires_at\":\"2023-11-14T23:13:20Z\"}"
  val noExpiry = "{\"token\":\"ghs_SECRETTOKENVALUE0123456789\",\"repository_selection\":\"selected\"}"
  val noToken = "{\"expires_at\":\"2023-11-14T23:13:20Z\",\"repository_selection\":\"selected\"}"
  for body in [unrestricted, noSelection, noExpiry, noToken, "", "not json"] {
    val o = mintForRepos(fake(200, 200, body), cfg(), plan(), 1700000000.toLong())
    assertEqual(kindOf(o), "failed", "refused: " + body)
    assertFalse(messageOf(o).contains(secretToken), "the refusal never repeats the token")
  }
}

test "an expiry that is missing, past, unparseable or beyond the hour makes the mint fail, and the token is revoked" {
  val past = "{\"token\":\"ghs_SECRETTOKENVALUE0123456789\",\"expires_at\":\"2023-11-14T21:00:00Z\",\"repository_selection\":\"selected\"}"
  val far = "{\"token\":\"ghs_SECRETTOKENVALUE0123456789\",\"expires_at\":\"2030-01-01T00:00:00Z\",\"repository_selection\":\"selected\"}"
  val junk = "{\"token\":\"ghs_SECRETTOKENVALUE0123456789\",\"expires_at\":\"tomorrow\",\"repository_selection\":\"selected\"}"
  for body in [past, far, junk] {
    val before = spy.total()
    val o = mintForRepos(fake(200, 200, body), cfg(), plan(), 1700000000.toLong())
    assertEqual(kindOf(o), "failed", "refused: " + body)
    assertFalse(messageOf(o).contains(secretToken), "never repeats the token")
    assertEqual(toString(spy.total() - before), "1", "the unusable token was revoked at GitHub: " + body)
  }
  val unrestricted = "{\"token\":\"ghs_SECRETTOKENVALUE0123456789\",\"expires_at\":\"2023-11-14T23:13:20Z\",\"repository_selection\":\"all\"}"
  val before = spy.total()
  assertEqual(kindOf(mintForRepos(fake(200, 200, unrestricted), cfg(), plan(), 1700000000.toLong())), "failed", "an unrestricted token")
  assertEqual(toString(spy.total() - before), "1", "and it is revoked too")
}

test "a token is revoked with DELETE /installation/token authenticated by the token itself" {
  val before = spy.total()
  match revokeToken(fake(200, 200, goodReply), secretToken) {
    case Ok(_) -> assertTrue(true, "revoked")
    case Err(e) -> assertTrue(false, "revoke failed: " + e)
  }
  assertEqual(toString(spy.total() - before), "1", "one call")
  match revokeToken(fake(200, 200, goodReply), "ghs_SOMEONE_ELSES") {
    case Ok(_) -> assertTrue(false, "the fake only accepts the token's own bearer")
    case Err(e) -> assertFalse(e.contains("ghs_SOMEONE_ELSES"), "the error never carries a token: " + e)
  }
  match revokeToken(fake(200, 200, goodReply), "") {
    case Ok(_) -> assertTrue(false, "nothing to revoke")
    case Err(_) -> assertTrue(true, "refused before any call")
  }
  val failing = FakeGitHub(
    key = testKey, lookupStatus = 200, secondLookupStatus = 200, secondInstallationBody = installationBody, mintStatus = 200,
    mintBody = goodReply, wantMintPath = "/x", wantMintBody = "", revokeStatus = 500
  )
  match revokeToken(failing, secretToken) {
    case Ok(_) -> assertTrue(false, "a 500 is a failure")
    case Err(e) -> assertTrue(e.contains("500"), "says the status: " + e)
  }
}

test "mintForRepos refuses a plan with no repositories, without any call" {
  val empty: slice[String] = []
  val noRepos = RepoPlan(coverable = true, owner = "acme", names = empty, refs = empty, reason = "")
  val before = spy.total()
  assertEqual(kindOf(mintForRepos(fake(200, 200, goodReply), cfg(), noRepos, 1700000000.toLong())), "not_covered", "an empty plan is not coverable")
  assertEqual(toString(spy.total() - before), "0", "and nothing is revoked or called")
  val notCoverable = planRepos("https://gitlab.com/a/b", "")
  assertEqual(kindOf(mintForRepos(fake(200, 200, goodReply), cfg(), notCoverable, 1700000000.toLong())), "not_covered", "nor a plan marked not coverable")
}

test "a session that cannot be covered never reaches GitHub" {
  val other = planRepos("https://github.com/acme/web", "https://github.com/else/api|main")
  val o = mintForRepos(fake(200, 200, goodReply), cfg(), other, 1700000000.toLong())
  assertEqual(kindOf(o), "not_covered", "two owners")
}

// ─── Independent check: a key made by OpenSSL, in both PEM forms ─────────────────
// The key below is a throwaway generated for this test only. `expectedJwt` was produced by
// `openssl dgst -sha256 -sign` over the same signing input, so a match proves the JWT is a
// real RS256 signature and that both PEM forms (PKCS#1, what GitHub issues, and PKCS#8) load.
val opensslPkcs8 = "-----BEGIN PRIVATE KEY-----\nMIIEvwIBADANBgkqhkiG9w0BAQEFAASCBKkwggSlAgEAAoIBAQDJUpSvndiC/FoZ\nn0h3i2k2dJFTRSZHvJUtbrZMp2nYOpgKDZOosyaauHx/TVq3j3Zoeq1YeStfcnv5\n0F4XdpXDag1B6RYlg3irdaBxepVG9R4deVSP1twTtucUrgZktFB1nvtDverB58SL\n2RMF5l3t06kvBx1sTwBW/DYSjJd+YvhpGu3JymB0ptoA2KJJkR0zOmSOkWyBxjxG\nUikNiMldjz6Iro/22Sc+HpNNuw9wG1aamtXntTLbHgzp0XyMBO0l0ReXYJbfp7JJ\nTMXAabV8kln/xr7DJ0amUVUiJuj5Bpg8pj1LKR0t7N/AcT6HB2gHk9zqhldoqCR2\nwmGKzbidAgMBAAECggEABuVH9/rvWU8089c3l3akOCwGdURzUvYz4t49qsL6NmCN\naBy+b8MRIbALfZ3D63EjxGDdUqA12ttUQUKAkouqhgq6IQWPj2HhLnhFMlXZSpin\nOym2eoXIvHkhkZ0DVYwyjFDReOjGo3Uhj4u0IdnZ4kVDcHutJ5JOJ+yUGo8LulWw\nbyvgjqYUqp4zstfAU71WzXK0hTsu+NMaiNIIzrYE++YaVDpLMWnHSx3c1WzgI0Fp\nBXnLIuO1noWyOeOEi2Kj6e8oxiHDTCROURCSV2j2D6KoGGIUXlH9g3/8eDz4xa/7\nsMXqEovGSptTIxxTvEDe3YCqQOdsr1KWebotf11+QQKBgQDpcF7uqGyxOPiGP9U5\n0gadX8QbJx2jaweLOGE3Km7XgOZRQa/Ziix+LGiDhz7mKqOy08qL9d8veuG99mWg\nPpga2h3pEckUXgL/OKBG9V/k87VOw4Y8yNjAb/A5/Vv44xLT065as3Bo915bsEdS\n9Hp0RCdQBTuynXV9Nzfpz/vIXQKBgQDcx5pbKSmHzu02+zW9M92TUsM9zrIdpsYQ\nQuDSU3RNZDg5vAwJSETp+Nw+VFTsRX2J2Dn3WyUEHonxpz2flcsaBVOW1rrXyylP\nCO56+YiiengWuILo21TYGNeLR8D8f5Wx59vRxpUcv3QAWY4YyBxSAbBDYvKXerzB\nRXQlf82tQQKBgQCWYMcm4uSx/ctLYE+RodSVCJ4iB762CTqg2r71dKZWuTilW7VW\nZAZpeV4SbMt+JjWx+3FdXBRcV8KYRuQMqIX/tkbSX5yzPCSeGPJXA7a0nLJNfPM6\nsP/AZ9vO34GiAVWdk52b3EArvj7QvewUal2ADG9uwxBD7d9DvJCOVGcUGQKBgQCx\nUNIkowOK4mNcRBfd9Djh6JeMHWSqMdZjGwNriMEgovwRSnk0P0mxzEA/AwYNmKYB\nvpqXkilBjLFnVtVERU8Qf/SpcZ4wUCfGJTs7owvcypWGUfw5vmX/BLygTSmu4V09\nvCSs71u08gLdgQ+B0b4FEvwYsvB5Poc4hmqI74MlwQKBgQDJPJhgsmjNAaeA5oGT\nqmi6YlCK1JZCizz1H67tLQeSHDm5ezDHmLVh6eYne82sgNN6h/k9tVILUQhy36fX\nVhuS8i5kxsGWRPC9LeUYa0YjX51F/SuxTNW72nUo5kZwQbMiRdgwa8N4jTz+6ELs\nwmpzx0vuEOts90vulsI1vt0c7g==\n-----END PRIVATE KEY-----"

val opensslPkcs1 = "-----BEGIN RSA PRIVATE KEY-----\nMIIEpQIBAAKCAQEAyVKUr53YgvxaGZ9Id4tpNnSRU0UmR7yVLW62TKdp2DqYCg2T\nqLMmmrh8f01at492aHqtWHkrX3J7+dBeF3aVw2oNQekWJYN4q3WgcXqVRvUeHXlU\nj9bcE7bnFK4GZLRQdZ77Q73qwefEi9kTBeZd7dOpLwcdbE8AVvw2EoyXfmL4aRrt\nycpgdKbaANiiSZEdMzpkjpFsgcY8RlIpDYjJXY8+iK6P9tknPh6TTbsPcBtWmprV\n57Uy2x4M6dF8jATtJdEXl2CW36eySUzFwGm1fJJZ/8a+wydGplFVIibo+QaYPKY9\nSykdLezfwHE+hwdoB5Pc6oZXaKgkdsJhis24nQIDAQABAoIBAAblR/f671lPNPPX\nN5d2pDgsBnVEc1L2M+LeParC+jZgjWgcvm/DESGwC32dw+txI8Rg3VKgNdrbVEFC\ngJKLqoYKuiEFj49h4S54RTJV2UqYpzsptnqFyLx5IZGdA1WMMoxQ0XjoxqN1IY+L\ntCHZ2eJFQ3B7rSeSTifslBqPC7pVsG8r4I6mFKqeM7LXwFO9Vs1ytIU7LvjTGojS\nCM62BPvmGlQ6SzFpx0sd3NVs4CNBaQV5yyLjtZ6FsjnjhItio+nvKMYhw0wkTlEQ\nkldo9g+iqBhiFF5R/YN//Hg8+MWv+7DF6hKLxkqbUyMcU7xA3t2AqkDnbK9Slnm6\nLX9dfkECgYEA6XBe7qhssTj4hj/VOdIGnV/EGycdo2sHizhhNypu14DmUUGv2Yos\nfixog4c+5iqjstPKi/XfL3rhvfZloD6YGtod6RHJFF4C/zigRvVf5PO1TsOGPMjY\nwG/wOf1b+OMS09OuWrNwaPdeW7BHUvR6dEQnUAU7sp11fTc36c/7yF0CgYEA3Mea\nWykph87tNvs1vTPdk1LDPc6yHabGEELg0lN0TWQ4ObwMCUhE6fjcPlRU7EV9idg5\n91slBB6J8ac9n5XLGgVTlta618spTwjuevmIonp4FriC6NtU2BjXi0fA/H+Vsefb\n0caVHL90AFmOGMgcUgGwQ2Lyl3q8wUV0JX/NrUECgYEAlmDHJuLksf3LS2BPkaHU\nlQieIge+tgk6oNq+9XSmVrk4pVu1VmQGaXleEmzLfiY1sftxXVwUXFfCmEbkDKiF\n/7ZG0l+cszwknhjyVwO2tJyyTXzzOrD/wGfbzt+BogFVnZOdm9xAK74+0L3sFGpd\ngAxvbsMQQ+3fQ7yQjlRnFBkCgYEAsVDSJKMDiuJjXEQX3fQ44eiXjB1kqjHWYxsD\na4jBIKL8EUp5ND9JscxAPwMGDZimAb6al5IpQYyxZ1bVREVPEH/0qXGeMFAnxiU7\nO6ML3MqVhlH8Ob5l/wS8oE0pruFdPbwkrO9btPIC3YEPgdG+BRL8GLLweT6HOIZq\niO+DJcECgYEAyTyYYLJozQGngOaBk6poumJQitSWQos89R+u7S0Hkhw5uXswx5i1\nYenmJ3vNrIDTeof5PbVSC1EIct+n11YbkvIuZMbBlkTwvS3lGGtGI1+dRf0rsUzV\nu9p1KOZGcEGzIkXYMGvDeI08/uhC7MJqc8dL7hDrbPdL7pbCNb7dHO4=\n-----END RSA PRIVATE KEY-----"

val expectedJwt = "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.eyJpYXQiOjE2OTk5OTk5NDAsImV4cCI6MTcwMDAwMDU0MCwiaXNzIjoiMTIzNDU2In0.OfeO53RXbnahZic4moJo_2ovqBogxlEr4KrgGROnLBgJk_fVKrDy5E91PlOrF2etMeKxOTOXV_xDLmvlRpvh9QHKXKcfjDrOb_3wiEaNNos-JlO2UE9InoktrCoCuAAdhPFozxB0H0V39iWR0HM8YalNqRSpOxyjC42TeTB32e4xp_KeRVZM6G3XZeWeu_fmIlOZlUVRhpBH5lFEFlAgqhfP8lIhk6G81S4nPT-WDcBHkQuwhK5jSBH1NOtJajev3l-N5oJzDfIMkHM-eXTHuSSeOgysaAx4Mu3plUEcCnXA1gcE2YYaOLf9C-DzYxa5c3TMdkxSDPql-deDQkNrEg"

test "a JWT signed from an OpenSSL key, in either PEM form, is byte-identical to OpenSSL's" {
  for pem in [opensslPkcs8.replace("\\n", "\n"), opensslPkcs1.replace("\\n", "\n")] {
    match signJwt("123456", pem, 1700000000.toLong()) {
      case Ok(jwt) -> {
        assertEqual(jwt, expectedJwt, "RS256 (PKCS#1 v1.5, SHA-256) is deterministic: the same bytes as openssl")
        assertTrue(verifyJwt(jwt, pem), "and it verifies")
      }
      case Err(e) -> assertTrue(false, "the key must load: " + e)
    }
  }
}

// ─── checkAppLive ────────────────────────────────────────────────────────────
record LiveApp {
  mode: String
}

impl GitHubPort for LiveApp {
  func get(path: in String, jwt: in String): Result[String, String] {
    if path != "/app" {
      return Err(error = "unexpected path " + path)
    }
    if self.mode == "ok" {
      return Ok(value = "{\"id\":4242,\"client_id\":\"Iv1.client\"}")
    }
    if self.mode == "401" {
      return Err(error = "GET https://api.github.com/app failed: (401) unexpected status")
    }
    return Err(error = "GET https://api.github.com/app failed: The remote name could not be resolved")
  }
  func post(path: in String, jwt: in String, body: in String): Result[String, String] {
    return Err(error = "not used")
  }
  func delete(path: in String, bearer: in String): Result[String, String] {
    return Ok(value = "")
  }
}

func liveLabel(mode: in String, appId: in String): String {
  val cfg = AppConfig(appId = appId, keyPem = generateKeyPem())
  return match checkAppLive(LiveApp(mode = mode), cfg, 1700000000.toLong()) {
    case AppVerified -> "verified"
    case AppRejected(_) -> "rejected"
    case AppMismatch -> "mismatch"
    case AppUnverified(_) -> "unverified"
  }
}

test "checkAppLive: the numeric id or the client id verifies; anything else is told apart" {
  assertEqual(liveLabel("ok", "4242"), "verified", "numeric id")
  assertEqual(liveLabel("ok", "Iv1.client"), "verified", "client id")
  assertEqual(liveLabel("ok", "9999"), "mismatch", "another App's id")
  assertEqual(liveLabel("401", "4242"), "rejected", "GitHub refused the JWT")
  assertEqual(liveLabel("down", "4242"), "unverified", "GitHub unreachable")
}
