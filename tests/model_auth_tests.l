//! The pure parts of the model proxy's authorisation service (CloudAgents.ModelAuth, and the rules it adds to
//! CloudAgents.ModelProxy; docs/org-model-credentials.md section 2.11): the front secret, the probe list, the key
//! scope check, which refusals are charged to the source, the audit reasons, the refusal answers and the paths of
//! `decideWith` that are decided before any database is read. Offline.
@test_module
package CloudAgents.ModelAuthTests

import Std.Core
import Std.Testing
import CloudAgents.Audit
import CloudAgents.ModelAuth
import CloudAgents.ModelProxy

val goodSecret = "0123456789abcdef0123456789abcdef-front"

func input(secret: in String, provider: in String, method: in String, uri: in String, credential: in String): AuthInput {
  return AuthInput(
    frontSecret = secret,
    provider = provider,
    method = method,
    uri = uri,
    credential = credential,
    presentHeaders = []
  )
}

func withHeaders(i: in AuthInput, names: in slice[String]): AuthInput {
  return AuthInput(
    frontSecret = i.frontSecret,
    provider = i.provider,
    method = i.method,
    uri = i.uri,
    credential = i.credential,
    presentHeaders = names
  )
}

// ─── The front secret ────────────────────────────────────────────────────────
test "the front secret must be configured, long enough and equal" {
  assertTrue(frontSecretOk(goodSecret, goodSecret), "equal and long enough")
  assertFalse(frontSecretOk(goodSecret, goodSecret + "x"), "a longer value")
  assertFalse(frontSecretOk(goodSecret, goodSecret.substring(0, goodSecret.length.toInt() - 1)), "a shorter value")
  assertFalse(frontSecretOk(goodSecret, ""), "nothing presented")
  assertFalse(frontSecretOk("", ""), "unset and empty authorises nothing")
  assertFalse(frontSecretOk("short", "short"), "a configured secret under 32 characters authorises nothing")
  assertFalse(frontSecretOk("0123456789abcdef0123456789abcde", "0123456789abcdef0123456789abcde"), "31 characters is too short")
  assertTrue(frontSecretOk("0123456789abcdef0123456789abcdef", "0123456789abcdef0123456789abcdef"), "32 is enough")
  assertFalse(frontSecretOk(goodSecret, "0123456789abcdef0123456789abcdef-fronT"), "one character off")
  assertEqualInt(frontSecretMinLength(), 32, "the minimum")
}

test "the key header name and the probe list are fixed" {
  assertEqual(upstreamKeyHeader(), "X-Model-Upstream-Key", "the header Caddy renames")
  val probes = probeHeaderNames()
  var seen = ""
  for p in probes {
    assertFalse(p.contains("X") or p.contains("A") or p.contains("M"), "probe names are lowercase: " + p)
    seen = seen + "," + p
  }
  for must in ["authorization", "x-api-key", "x-goog-api-key", "api-key", "cookie", "proxy-authorization", "upgrade", "x-http-method-override"] {
    assertTrue(seen.contains("," + must), "probes " + must)
  }
  assertFalse(seen.contains("x-forwarded"), "x-forwarded-* is Caddy's, not probed")
}

// ─── Scope and charging ──────────────────────────────────────────────────────
test "a token's scope allows only the names in its JSON array" {
  assertTrue(scopeAllows("[\"ANTHROPIC_API_KEY\"]", "ANTHROPIC_API_KEY"), "listed")
  assertTrue(scopeAllows("[\"ANTHROPIC_API_KEY\",\"GEMINI_API_KEY\"]", "GEMINI_API_KEY"), "second of two")
  assertFalse(scopeAllows("[\"ANTHROPIC_API_KEY\"]", "GEMINI_API_KEY"), "not listed")
  assertFalse(scopeAllows("[\"ANTHROPIC_API_KEY_OTHER\"]", "ANTHROPIC_API_KEY"), "a longer name is not a match")
  assertFalse(scopeAllows("[]", "ANTHROPIC_API_KEY"), "empty scope")
  assertFalse(scopeAllows("[\"ANTHROPIC_API_KEY\"]", ""), "empty name")
}

test "only an unknown or malformed credential is a guess charged to the source" {
  assertTrue(isGuessCode("unauthenticated"), "unknown token")
  assertTrue(isGuessCode("bad_credential"), "malformed token")
  for code in ["revoked", "expired", "frozen", "throttled", "missing_credential", "not_allowed", "minter_inactive", "unavailable", "no_model_credential", "bad_route", "front_secret"] {
    assertFalse(isGuessCode(code), code + " is not a guess")
  }
}

// ─── Refusals ────────────────────────────────────────────────────────────────
test "the added refusal codes have fixed answers and provider-shaped bodies" {
  assertEqualInt(refusal("source_throttled").status, 429, "source throttled is 429")
  assertTrue(refusal("source_throttled").shouldRetry, "and may be retried")
  assertEqualInt(refusal("source_throttled").retryAfterSeconds, 60, "after a minute")
  assertEqualInt(refusal("minter_inactive").status, 403, "minter inactive is 403")
  assertFalse(refusal("minter_inactive").shouldRetry, "and is final")
  assertEqualInt(refusal("unavailable").status, 503, "unavailable is 503")
  assertTrue(refusal("unavailable").shouldRetry, "and may be retried")
  assertEqualInt(refusal("unavailable").retryAfterSeconds, 5, "shortly")
  for code in ["source_throttled", "minter_inactive", "unavailable", "no_model_credential", "model_credential_unreadable", "revoked", "expired"] {
    val a = errorBody("anthropic", code)
    assertTrue(a.startsWith("{\"type\":\"error\",\"error\":{\"type\":\""), "anthropic shape for " + code)
    val g = errorBody("google", code)
    assertTrue(g.startsWith("{\"error\":{\"code\":"), "google shape for " + code)
    assertTrue(g.contains("\"status\":\""), "google status word for " + code)
  }
}

test "audit reasons for each refusal code, and a code with no special reason is not_allowed" {
  assertEqual(reasonName(reasonFor("unauthenticated")), "invalid", "unknown token")
  assertEqual(reasonName(reasonFor("bad_credential")), "malformed", "malformed token")
  assertEqual(reasonName(reasonFor("missing_credential")), "missing", "no token")
  assertEqual(reasonName(reasonFor("revoked")), "revoked", "revoked")
  assertEqual(reasonName(reasonFor("expired")), "expired", "expired")
  assertEqual(reasonName(reasonFor("frozen")), "frozen", "frozen")
  assertEqual(reasonName(reasonFor("throttled")), "throttled", "over a cap")
  assertEqual(reasonName(reasonFor("source_throttled")), "throttled", "source throttled")
  assertEqual(reasonName(reasonFor("no_model_credential")), "no_model_credential", "no key stored")
  assertEqual(reasonName(reasonFor("model_credential_unreadable")), "model_credential_unreadable", "key unreadable")
  assertEqual(reasonName(reasonFor("minter_inactive")), "minter_inactive", "minter inactive")
  assertEqual(reasonName(reasonFor("bad_route")), "not_allowed", "a refused route")
}

test "the refusal target holds identifiers only, and the session only when the token resolved" {
  assertEqual(refusalTarget("anthropic", "", 0, "invalid"), "provider:anthropic reason:invalid", "no token resolved")
  assertEqual(refusalTarget("google", "s-1", 3, "revoked"), "session:s-1 run:3 provider:google reason:revoked", "resolved")
}

// ─── The cap and hand-off mappings ───────────────────────────────────────────
test "request slot outcomes map to refusals" {
  assertEqual(slotRefusalCode("cap"), "throttled", "over the per-run cap")
  assertEqual(slotRefusalCode("revoked"), "revoked", "revoked between the checks")
  assertEqual(slotRefusalCode("expired"), "expired", "expired between the checks")
  assertEqual(slotRefusalCode("unknown"), "unauthenticated", "gone")
  assertEqual(slotRefusalCode("anything else"), "unauthenticated", "never allowed by default")
}

test "a hand-off token's state maps to a refusal, and anything not live is refused" {
  assertEqual(handoffStateCode("live"), "", "live is allowed")
  assertEqual(handoffStateCode("expired"), "expired", "expired")
  assertEqual(handoffStateCode("minter_inactive"), "minter_inactive", "the minter is no longer an owner or admin")
  assertEqual(handoffStateCode("revoked"), "revoked", "revoked")
  assertEqual(handoffStateCode("unknown"), "revoked", "no such token")
  assertEqual(handoffStateCode(""), "revoked", "nothing known fails closed")
  assertEqual(handoffTokenIdOf("handoff:abc-123"), "abc-123", "the id after the prefix")
}

// ─── Decisions made before any database is read ──────────────────────────────
test "a wrong, missing or unconfigured front secret is refused before anything else" {
  val i = input("wrong", "anthropic", "POST", "/v1/messages", "Bearer mrt_x")
  assertFalse(decideWith(i, goodSecret).allowed, "wrong secret")
  assertEqualInt(decideWith(i, goodSecret).status, 403, "403")
  assertEqual(decideWith(i, goodSecret).upstreamKey, "", "no key")
  assertFalse(decideWith(input("", "anthropic", "POST", "/v1/messages", "Bearer mrt_x"), goodSecret).allowed, "no secret presented")
  assertFalse(decideWith(input(goodSecret, "anthropic", "POST", "/v1/messages", "Bearer mrt_x"), "").allowed, "model-auth has no secret configured")
  assertFalse(decideWith(input("short", "anthropic", "POST", "/v1/messages", "Bearer mrt_x"), "short").allowed, "a short configured secret authorises nothing")
}

test "a route outside the table is refused with the route's answer, in the provider's shape" {
  val i = input(goodSecret, "anthropic", "POST", "/v1/organizations", "Bearer mrt_x")
  val o = decideWith(i, goodSecret)
  assertFalse(o.allowed, "refused")
  assertEqualInt(o.status, 403, "403")
  assertTrue(o.body.startsWith("{\"type\":\"error\""), "the Anthropic error shape")
  assertEqual(o.upstreamKey, "", "no key")
  val g = decideWith(input(goodSecret, "google", "GET", "/v1/files", "mrt_x"), goodSecret)
  assertFalse(g.allowed, "google route refused")
  assertTrue(g.body.startsWith("{\"error\":{\"code\":403"), "the Google error shape")
}

test "a header outside the policy and a token that is not a token are refused before any lookup" {
  val base = input(goodSecret, "anthropic", "POST", "/v1/messages", "Bearer mrt_x")
  val withKey = withHeaders(base, ["authorization", "x-api-key"])
  assertFalse(decideWith(withKey, goodSecret).allowed, "an agent-supplied x-api-key")
  val withCookie = withHeaders(base, ["authorization", "cookie"])
  assertFalse(decideWith(withCookie, goodSecret).allowed, "a cookie")
  val withUpgrade = withHeaders(base, ["authorization", "upgrade"])
  assertFalse(decideWith(withUpgrade, goodSecret).allowed, "an upgrade")
  val noToken = input(goodSecret, "anthropic", "POST", "/v1/messages", "")
  assertFalse(decideWith(withHeaders(noToken, ["authorization"]), goodSecret).allowed, "no credential")
}

test "a refusal never carries a key and never echoes the request" {
  val i = input(goodSecret, "anthropic", "POST", "/v1/messages?secret=SENTINEL-QUERY", "Bearer mrt_SENTINEL-TOKEN")
  val o = decideWith(withHeaders(i, ["authorization", "x-api-key"]), goodSecret)
  assertFalse(o.allowed, "refused")
  assertFalse(o.body.contains("SENTINEL"), "no echo of the query or the token")
  assertEqual(o.upstreamKey, "", "no key")
}

// ─── The startup banner ──────────────────────────────────────────────────────
test "the startup banner says whether anything will be authorised and never holds the secret" {
  assertTrue(startupBanner("").contains("is not set"), "unset")
  assertTrue(startupBanner("short-secret").contains("shorter than 32"), "short")
  assertFalse(startupBanner("short-secret").contains("short-secret"), "the secret is not printed")
  assertTrue(startupBanner(goodSecret).contains("authorising requests"), "set")
  assertFalse(startupBanner(goodSecret).contains(goodSecret), "the secret is not printed")
  assertEqual(frontSecretVar, "CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET", "the variable name")
}
