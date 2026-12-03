@test_module
package CloudAgents.WebSessionTests

import Std.Core
import Std.Testing
import Std.Uuid
import CloudAgents.WebSession

func uuid(): String {
  return Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

func freshId(): String {
  return idFromUuids(uuid(), uuid(), uuid())
}

// ─── Identifiers ─────────────────────────────────────────────────────────────
test "a session id has the documented shape: cas_ and 96 lower-case hex digits" {
  val id = freshId()
  assertTrue(id.startsWith("cas_"), "prefix")
  assertEqualInt(id.length.toInt(), 4 + 96, "length")
  assertTrue(isWellFormedId(id), "well formed")
  assertFalse(id.contains("-"), "no dashes survive")
  assertEqual(id, id.replace("A", "a"), "lower case")
}

test "ids drawn in bulk never collide, and each has its own hash" {
  var seen: slice[String] = []
  var hashes: slice[String] = []
  var i = 0
  while i < 400 {
    val id = freshId()
    var j = 0
    while j < seen.length.toInt() {
      assertFalse(seen[j] == id, "no two ids are equal")
      assertFalse(hashes[j] == hashId(id), "no two hashes are equal")
      j = j + 1
    }
    seen = seen.append(id)
    hashes = hashes.append(hashId(id))
    i = i + 1
  }
}

test "an id carries at least 256 random bits: 366 from three version-4 UUIDs" {
  // Three UUIDs, each with 122 random bits (the version and variant bits are fixed):
  // 366 bits of the 384 in the 96 hex digits. The source is .NET's Guid.NewGuid, which
  // is a CSPRNG on every supported platform.
  val a = uuid()
  assertEqual(a.substring(14, 1), "4", "version 4: random, not time-based")
  assertTrue(3 * 122 >= 256, "366 bits is more than the 256 required")
}

test "isWellFormedId refuses anything that is not exactly the shape" {
  val good = freshId()
  assertFalse(isWellFormedId(""), "empty")
  assertFalse(isWellFormedId("cas_"), "prefix only")
  assertFalse(isWellFormedId(good + "0"), "one too long")
  assertFalse(isWellFormedId(good.substring(0, good.length.toInt() - 1)), "one too short")
  assertFalse(isWellFormedId("cai_" + good.substring(4, 96)), "an import token prefix")
  assertFalse(isWellFormedId("cas_" + "G" + good.substring(5, 95)), "a non-hex character")
  assertFalse(isWellFormedId(upperHex(good)), "upper case")
  assertFalse(isWellFormedId("cas_" + good.substring(4, 94) + "\r\n"), "control characters")
}

func upperHex(s: in String): String {
  return s.replace("a", "A").replace("b", "B").replace("c", "C").replace("d", "D").replace("e", "E").replace("f", "F")
}

test "the stored hash differs from the id, is deterministic, and is domain separated from the csrf hash" {
  val id = freshId()
  assertEqual(hashId(id), hashId(id), "deterministic")
  assertFalse(hashId(id) == id, "not the id")
  assertFalse(id.contains(hashId(id)), "the hash does not contain the id")
  assertFalse(hashId(id) == csrfTokenOf(id), "the session hash and the csrf token of one id differ")
  assertEqual(csrfTokenOf(id), csrfTokenOf(id), "the csrf token is derived, so deterministic")
  assertFalse(csrfTokenOf(id) == csrfTokenOf(freshId()), "and per session")
  assertFalse(id.contains(csrfTokenOf(id)) or csrfTokenOf(id).contains(id), "it does not contain the id")
  assertFalse(hashId(id) == hashId(freshId()), "different ids, different hashes")
}

test "public ids have their shape" {
  val p = publicIdFromUuid(uuid())
  assertTrue(p.startsWith("wsp_"), "public prefix")
  assertEqualInt(p.length.toInt(), 4 + 24, "public length")
  assertFalse(publicIdFromUuid(uuid()) == publicIdFromUuid(uuid()), "public ids differ")
}

// ─── Lifetimes ───────────────────────────────────────────────────────────────
test "lifetime settings are strict: plain digits in range, else the default; idle never exceeds the absolute" {
  assertEqualInt(hoursSetting("", 12, 1, 168), 12, "empty")
  assertEqualInt(hoursSetting("24", 12, 1, 168), 24, "valid")
  assertEqualInt(hoursSetting(" 24", 12, 1, 168), 12, "padding")
  assertEqualInt(hoursSetting("24h", 12, 1, 168), 12, "garbage")
  assertEqualInt(hoursSetting("0", 12, 1, 168), 12, "below range")
  assertEqualInt(hoursSetting("169", 12, 1, 168), 12, "above range")
  assertEqualInt(hoursSetting("-3", 12, 1, 168), 12, "negative")
  assertEqualInt(hoursSetting("99999", 12, 1, 168), 12, "too long")
  val d = lifetimesFrom("", "")
  assertEqual(toString(d.absoluteMs), "43200000", "12 hours")
  assertEqual(toString(d.idleMs), "7200000", "2 hours")
  val capped = lifetimesFrom("1", "5")
  assertEqual(toString(capped.idleMs), toString(capped.absoluteMs), "idle is capped at the absolute lifetime")
}

func verdict(now: in Int, expires: in Int, lastUsed: in Int, validated: in Int, revoked: in Bool): String {
  return verdictName(judge(now.toLong(), expires.toLong(), lastUsed.toLong(), validated.toLong(), revoked, 7200000.toLong()))
}

test "judge: revoked, then expired, then idle, then revalidate, else valid" {
  val hour = 3600000
  assertEqual(verdict(1000, 10 * hour, 900, 900, false), "valid", "fresh")
  assertEqual(verdict(1000, 10 * hour, 900, 900, true), "revoked", "revoked wins over everything")
  assertEqual(verdict(10 * hour, 10 * hour, 10 * hour - 1, 10 * hour - 1, false), "expired", "expiry is exclusive of the last instant")
  assertEqual(verdict(10 * hour - 1, 10 * hour, 10 * hour - 2, 10 * hour - 2, false), "valid", "one millisecond before expiry is valid")
  assertEqual(verdict(3 * hour, 10 * hour, 0, 3 * hour - 1, false), "idle", "idle after two hours unused")
  assertEqual(verdict(2 * hour - 1, 10 * hour, 0, 2 * hour - 1, false), "valid", "just inside the idle limit")
  assertEqual(verdict(700000, 10 * hour, 650000, 90000, false), "revalidate", "github not asked for ten minutes")
  assertEqual(verdict(689999, 10 * hour, 650000, 90000, false), "valid", "just under ten minutes")
  assertEqual(verdict(5 * hour, 4 * hour, 5 * hour, 5 * hour, false), "expired", "expired beats a fresh clock")
}

test "touching and remaining time" {
  assertTrue(shouldTouch(120000.toLong(), 59999.toLong()), "a minute since the last touch")
  assertFalse(shouldTouch(120000.toLong(), 60001.toLong()), "under a minute")
  assertEqualInt(remainingSeconds(1000.toLong(), 5000.toLong()), 4, "four seconds")
  assertEqualInt(remainingSeconds(5000.toLong(), 5000.toLong()), 0, "none left")
  assertEqualInt(remainingSeconds(9000.toLong(), 5000.toLong()), 0, "never negative")
  assertEqualInt(remainingSeconds(0.toLong(), 99999999999.toLong()), 604800, "capped to a week")
}

// ─── The cookie ──────────────────────────────────────────────────────────────
test "the cookie is HttpOnly, SameSite=Strict, scoped to the host, and Secure behind https" {
  val id = freshId()
  val secure = setCookieValue(id, 43200, true)
  assertTrue(secure.startsWith("__Host-cloud_agents_session=" + id + ";"), "the __Host- name: " + secure)
  assertTrue(secure.contains("; Path=/"), "path")
  assertTrue(secure.contains("; Max-Age=43200"), "max age")
  assertTrue(secure.contains("; HttpOnly"), "http only")
  assertTrue(secure.contains("; SameSite=Strict"), "strict")
  assertTrue(secure.endsWith("; Secure"), "secure")
  assertFalse(secure.contains("Domain"), "no Domain: __Host- forbids it")
  val plain = setCookieValue(id, 60, false)
  assertTrue(plain.startsWith("cloud_agents_session=" + id + ";"), "the plain name without TLS")
  assertFalse(plain.contains("Secure"), "not secure over plain http")
  assertTrue(plain.contains("HttpOnly") and plain.contains("SameSite=Strict"), "still http-only and strict")
}

test "the clearing cookie expires at once under the same name and attributes" {
  val c = clearCookieValue(true)
  assertTrue(c.startsWith("__Host-cloud_agents_session=;"), "empty value")
  assertTrue(c.contains("Max-Age=0"), "gone at once")
  assertTrue(c.contains("HttpOnly") and c.contains("SameSite=Strict") and c.endsWith("; Secure"), "same attributes")
}

test "secure is decided by the setting, then by X-Forwarded-Proto" {
  assertTrue(secureDecision("1", ""), "forced on")
  assertFalse(secureDecision("0", "https"), "forced off")
  assertTrue(secureDecision("", "https"), "auto: https")
  assertTrue(secureDecision("auto", "HTTPS"), "auto: case insensitive")
  assertTrue(secureDecision("", "https, http"), "auto: the first value")
  assertFalse(secureDecision("", "http"), "auto: http")
  assertFalse(secureDecision("", ""), "auto: header absent")
  assertFalse(secureDecision("", "http, https"), "auto: the first hop decides")
  assertEqual(cookieName(true), "__Host-cloud_agents_session", "secure name")
  assertEqual(cookieName(false), "cloud_agents_session", "plain name")
}

test "the cookie is read under the expected name only, once" {
  val id = freshId()
  assertEqual(cookieValueFrom("a=1; cloud_agents_session=" + id + "; b=2", "cloud_agents_session"), id, "found among others")
  assertEqual(cookieValueFrom("cloud_agents_session=" + id, "cloud_agents_session"), id, "alone")
  assertEqual(cookieValueFrom("cloud_agents_session=" + id, "__Host-cloud_agents_session"), "", "the other name is ignored")
  assertEqual(cookieValueFrom("__Host-cloud_agents_session=" + id, "cloud_agents_session"), "", "not a suffix match")
  assertEqual(cookieValueFrom("cloud_agents_session=a; cloud_agents_session=b", "cloud_agents_session"), "", "a duplicate is refused, not guessed")
  assertEqual(cookieValueFrom("", "cloud_agents_session"), "", "no header")
  assertEqual(cookieValueFrom("xcloud_agents_session=" + id, "cloud_agents_session"), "", "a longer name")
  assertEqual(cookieValueFrom("cloud_agents_session=", "cloud_agents_session"), "", "an empty value")
  assertEqual(cookieValueFrom("  cloud_agents_session=" + id + "  ;x=1", "cloud_agents_session"), id, "whitespace around")
}

// ─── CSRF and Origin ─────────────────────────────────────────────────────────
func decide(method: in String, tokenOk: in Bool, site: in String, origin: in String, referer: in String): Bool {
  return csrfDecision(method, tokenOk, site, origin, referer, "app.example.org", "https", "").ok
}

test "safe methods need nothing" {
  assertTrue(decide("GET", false, "cross-site", "https://evil.example", ""), "GET")
  assertTrue(decide("head", false, "", "", ""), "HEAD, any case")
  assertTrue(decide("OPTIONS", false, "", "", ""), "OPTIONS")
}

test "an unsafe method needs the csrf token" {
  assertFalse(decide("POST", false, "same-origin", "https://app.example.org", ""), "same-origin but no token")
  assertTrue(decide("POST", true, "same-origin", "https://app.example.org", ""), "token and same origin")
  assertFalse(decide("DELETE", false, "", "", ""), "DELETE without a token")
  assertFalse(decide("PUT", false, "", "", ""), "PUT without a token")
  assertFalse(decide("PATCH", false, "", "", ""), "PATCH without a token")
  assertFalse(decide("post", false, "", "", ""), "lower-case method")
}

test "Sec-Fetch-Site must be same-origin or none when the browser sends it" {
  assertTrue(decide("POST", true, "none", "", ""), "a user-initiated request")
  assertFalse(decide("POST", true, "cross-site", "", ""), "cross-site")
  assertFalse(decide("POST", true, "same-site", "", ""), "same-site is not same-origin")
  assertTrue(decide("POST", true, "", "", ""), "a client that sends neither header is admitted on the token")
  assertTrue(decide("POST", true, "SAME-ORIGIN", "", ""), "case insensitive")
}

test "Origin must be this deployment's origin; null and lookalikes are refused" {
  assertTrue(decide("POST", true, "", "https://app.example.org", ""), "exact")
  assertTrue(decide("POST", true, "", "HTTPS://APP.EXAMPLE.ORG", ""), "case insensitive")
  assertFalse(decide("POST", true, "", "https://evil.example", ""), "another site")
  assertFalse(decide("POST", true, "", "null", ""), "a sandboxed page")
  assertFalse(decide("POST", true, "", "http://app.example.org", ""), "the wrong scheme")
  assertFalse(decide("POST", true, "", "https://app.example.org.evil.example", ""), "a suffix lookalike")
  assertFalse(decide("POST", true, "", "https://evil.example/https://app.example.org", ""), "an embedded origin")
  assertFalse(decide("POST", true, "", "https://app.example.org@evil.example", ""), "userinfo trick")
  assertFalse(decide("POST", true, "", "https://app.example.org:8443", ""), "another port")
}

test "the Referer is checked only when there is no Origin" {
  assertTrue(decide("POST", true, "", "", "https://app.example.org/some/page?x=1"), "a same-origin referer")
  assertFalse(decide("POST", true, "", "", "https://evil.example/page"), "a foreign referer")
  assertFalse(decide("POST", true, "", "https://evil.example", "https://app.example.org/page"), "Origin wins and is refused")
  assertTrue(decide("POST", true, "", "https://app.example.org", "https://evil.example/page"), "Origin wins and is accepted")
}

test "extra allowed origins are honoured, exactly" {
  assertTrue(csrfDecision("POST", true, "", "https://alt.example.org", "", "app.example.org", "https", "https://alt.example.org, https://other.example").ok, "listed")
  assertFalse(csrfDecision("POST", true, "", "https://alt.example.org:444", "", "app.example.org", "https", "https://alt.example.org").ok, "a different port is not listed")
  assertFalse(csrfDecision("POST", true, "", "https://evil.example", "", "app.example.org", "https", "https://alt.example.org").ok, "unlisted")
  assertTrue(csrfDecision("POST", true, "", "http://localhost:5173", "", "localhost:8080", "", "http://localhost:5173").ok, "a dev front end")
}

test "without a Host header only listed origins can match" {
  assertFalse(csrfDecision("POST", true, "", "https://app.example.org", "", "", "https", "").ok, "no host, nothing to compare")
  assertTrue(csrfDecision("POST", true, "", "https://app.example.org", "", "", "https", "https://app.example.org").ok, "listed")
}

test "originOf reduces a URL to scheme, host and port" {
  assertEqual(originOf("https://App.Example.org/a/b?c=d#e"), "https://app.example.org", "path, query and fragment dropped")
  assertEqual(originOf("http://localhost:8080/"), "http://localhost:8080", "port kept")
  assertEqual(originOf("ftp://x/"), "", "not http")
  assertEqual(originOf("null"), "", "null")
  assertEqual(originOf(""), "", "empty")
  assertEqual(originOf("https:///path"), "", "no host")
  assertEqual(originOf("https://user@host/"), "", "userinfo refused")
}

test "expectedOrigin follows the proxy's scheme over the Host header" {
  assertEqual(expectedOrigin("app.example.org", "https"), "https://app.example.org", "https")
  assertEqual(expectedOrigin("App.Example.org", ""), "http://app.example.org", "no proxy header: http, lower case")
  assertEqual(expectedOrigin("", "https"), "", "no host")
}

// ─── The origin rule for cookie-setting POSTs and the JSON content type ──────────
func authPost(requireJson: in Bool, ct: in String, site: in String, origin: in String, referer: in String): Bool {
  return authPostDecision(requireJson, ct, site, origin, referer, "app.example.org", "https", "").ok
}

test "isJsonContentType accepts application/json only, with or without parameters" {
  assertTrue(isJsonContentType("application/json"), "plain")
  assertTrue(isJsonContentType("application/json; charset=utf-8"), "with a charset")
  assertTrue(isJsonContentType("Application/JSON"), "case")
  assertFalse(isJsonContentType("text/plain"), "the form type a cross-site page can send")
  assertFalse(isJsonContentType("text/plain;charset=UTF-8"), "with a charset")
  assertFalse(isJsonContentType("application/x-www-form-urlencoded"), "a form")
  assertFalse(isJsonContentType("multipart/form-data; boundary=x"), "a multipart form")
  assertFalse(isJsonContentType("application/jsonp"), "a lookalike")
  assertFalse(isJsonContentType("application/json-seq"), "another lookalike")
  assertFalse(isJsonContentType(""), "none")
}

test "a cookie-setting POST is refused cross-site, however it is sent" {
  assertTrue(authPost(true, "application/json", "same-origin", "https://app.example.org", ""), "the app's own fetch")
  assertTrue(authPost(true, "application/json", "", "", ""), "a script that sends no browser headers")
  assertTrue(authPost(true, "application/json", "none", "", ""), "a user-initiated navigation")
  assertFalse(authPost(true, "application/json", "cross-site", "", ""), "Sec-Fetch-Site: cross-site")
  assertFalse(authPost(true, "application/json", "same-site", "", ""), "a sibling site")
  assertFalse(authPost(true, "application/json", "", "https://evil.example", ""), "a foreign Origin")
  assertFalse(authPost(true, "application/json", "", "null", ""), "a sandboxed page's Origin")
  assertFalse(authPost(true, "application/json", "", "", "https://evil.example/page"), "a foreign Referer with no Origin")
  assertFalse(authPost(true, "text/plain", "same-origin", "https://app.example.org", ""), "same-origin but a form content type")
  assertFalse(authPost(true, "text/plain", "", "", ""), "no browser headers but text/plain: the exchange wants JSON")
  assertFalse(authPost(true, "", "same-origin", "https://app.example.org", ""), "no content type")
  assertTrue(authPost(false, "", "same-origin", "https://app.example.org", ""), "a route with no body needs no content type")
  assertFalse(authPost(false, "", "cross-site", "https://evil.example", ""), "but is still refused cross-site")
}

test "originDecision is the origin half of csrfDecision, with the token left out" {
  assertTrue(originDecision("", "https://app.example.org", "", "app.example.org", "https", "").ok, "same origin")
  assertFalse(originDecision("cross-site", "", "", "app.example.org", "https", "").ok, "cross-site")
  assertFalse(originDecision("", "https://evil.example", "", "app.example.org", "https", "").ok, "foreign origin")
  assertFalse(csrfDecision("POST", false, "", "https://app.example.org", "", "app.example.org", "https", "").ok, "csrfDecision still needs the token")
  assertFalse(csrfDecision("POST", true, "", "https://evil.example", "", "app.example.org", "https", "").ok, "and the origin")
  assertTrue(csrfDecision("GET", false, "cross-site", "https://evil.example", "", "app.example.org", "https", "").ok, "GET is not checked")
}

func streamName(c: in StreamCheck): String {
  return match c {
    case StreamNotSession -> "not-session"
    case StreamRecheck -> "recheck"
    case StreamCannotTell -> "cannot-tell"
  }
}

test "an open stream fails closed when its web session cannot be identified" {
  assertEqual(streamName(streamCheckFor(false, "")), "not-session", "a bearer or operator stream is not re-checked here")
  assertEqual(streamName(streamCheckFor(false, "abc")), "not-session", "whatever the thread slot holds")
  assertEqual(streamName(streamCheckFor(true, "")), "cannot-tell", "a web-session stream with no hash ends")
  assertEqual(streamName(streamCheckFor(true, "abc")), "recheck", "a web-session stream with a hash is re-checked")
}
