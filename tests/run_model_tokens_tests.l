//! The pure rules of the per-run model proxy token (CloudAgents.RunModelTokens,
//! docs/org-model-credentials.md section 2.11.4): shape, hash, lifetime, providers, scope, the closed
//! list of revocation reasons and the lifecycle decision. Offline: no database.
@test_module
package CloudAgents.RunModelTokensTests

import Std.Core
import Std.Testing
import CloudAgents.Crypto
import CloudAgents.RunModelTokens
import CloudAgents.RunnerCredentials

func scopeCode(provider: in String, names: in slice[String]): String {
  return match validateScope(provider, names) {
    case Ok(n) -> "ok:" + scopeJson(n)
    case Err(code) -> code
  }
}

func repeat(piece: in String, times: in Int): String {
  var s = ""
  var i = 0
  while i < times {
    s = s + piece
    i = i + 1
  }
  return s
}

val hex32 = "0123456789abcdef0123456789abcdef"

test "a token is the prefix and 96 lowercase hex characters, and the lifetime is 35 minutes" {
  val t = assemble("01234567-89ab-cdef-0123-456789abcdef", "01234567-89ab-cdef-0123-456789abcdef", "01234567-89ab-cdef-0123-456789abcdef")
  assertTrue(t.startsWith("mrt_"), "prefix")
  assertEqualInt(t.length.toInt(), 100, "four plus 96")
  assertTrue(looksLikeToken(t), "the shape is accepted")
  assertEqual(t, "mrt_" + hex32 + hex32 + hex32, "dashes removed")
  assertEqualInt(lifetimeMinutes(), 35, "the 30-minute run plus a margin")
}

test "values that are not tokens are refused before any lookup" {
  assertFalse(looksLikeToken(""), "empty")
  assertFalse(looksLikeToken("mrt_"), "prefix only")
  assertFalse(looksLikeToken("rf_" + repeat("a", 96)), "another token kind")
  assertFalse(looksLikeToken("mrt_" + repeat("a", 95)), "short")
  assertFalse(looksLikeToken("mrt_" + repeat("a", 97)), "long")
  assertFalse(looksLikeToken("mrt_" + repeat("A", 96)), "upper case is not what is minted")
  assertFalse(looksLikeToken("mrt_" + repeat("g", 96)), "not hex")
  assertFalse(looksLikeToken("Mrt_" + repeat("a", 96)), "prefix is case sensitive")
  assertTrue(looksLikeToken("mrt_" + repeat("a", 96)), "the right shape")
}

test "the stored hash is a 64-character hex digest, stable, different per token and per token kind" {
  val a = "mrt_" + repeat("a", 96)
  val b = "mrt_" + repeat("b", 96)
  assertEqualInt(hashToken(a).length.toInt(), 64, "sha-256 hex")
  assertEqual(hashToken(a), hashToken(a), "stable")
  assertTrue(hashToken(a) != hashToken(b), "different tokens differ")
  assertFalse(hashToken(a).contains(a), "the token is not in its hash")
  assertTrue(hashToken(a) != CloudAgents.Crypto.sha256Hex(a), "a domain prefix separates it from a bare hash")
}

test "providers: harness routing, key names and the provider each name belongs to" {
  assertEqual(providerForHarness("claude"), "anthropic", "claude")
  assertEqual(providerForHarness("gemini"), "google", "gemini")
  assertEqual(providerForHarness("antigravity"), "google", "antigravity")
  assertEqual(providerForHarness("codex"), "", "an unrouted harness")
  assertEqual(providerForHarness(""), "", "none")
  assertEqual(providerForName("ANTHROPIC_API_KEY"), "anthropic", "anthropic key")
  assertEqual(providerForName("GEMINI_API_KEY"), "google", "gemini key")
  assertEqual(providerForName("OPENAI_API_KEY"), "", "not storable")
  assertEqual(keyNameForProvider("anthropic"), "ANTHROPIC_API_KEY", "anthropic")
  assertEqual(keyNameForProvider("google"), "GEMINI_API_KEY", "google")
  assertEqual(keyNameForProvider("openai"), "", "unknown")
  assertTrue(isProvider("anthropic") and isProvider("google"), "two providers")
  assertFalse(isProvider("Anthropic"), "case matters")
}

test "scope: only the provider's own storable names, sorted and de-duplicated" {
  assertEqual(scopeCode("anthropic", ["ANTHROPIC_API_KEY"]), "ok:[\"ANTHROPIC_API_KEY\"]", "one name")
  assertEqual(scopeCode("anthropic", ["ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY"]), "ok:[\"ANTHROPIC_API_KEY\"]", "duplicates collapse")
  assertEqual(scopeCode("google", ["GEMINI_API_KEY"]), "ok:[\"GEMINI_API_KEY\"]", "google")
  assertEqual(scopeCode("anthropic", []), "empty", "no names")
  assertEqual(scopeCode("anthropic", ["GEMINI_API_KEY"]), "wrong_provider", "the other provider's key")
  assertEqual(scopeCode("anthropic", ["ANTHROPIC_API_KEY", "GEMINI_API_KEY"]), "wrong_provider", "one token reaches one provider")
  assertEqual(scopeCode("anthropic", ["GITHUB_TOKEN"]), "not_storable", "github")
  assertEqual(scopeCode("anthropic", ["CLAUDE_CODE_OAUTH_TOKEN"]), "not_storable", "a subscription login")
  assertEqual(scopeCode("anthropic", ["anthropic_api_key"]), "not_storable", "case matters")
  assertEqual(scopeCode("openai", ["ANTHROPIC_API_KEY"]), "provider", "unknown provider")
  assertEqual(scopeCode("", ["ANTHROPIC_API_KEY"]), "provider", "no provider")
}

test "revocation reasons are a closed list and an unknown reason is still recorded" {
  assertEqualInt(allReasons().length.toInt(), 9, "the list")
  assertTrue(isKnownReason("run_end") and isKnownReason("takeover") and isKnownReason("cancel"), "run lifecycle")
  assertTrue(isKnownReason("freeze") and isKnownReason("handoff_revoked") and isKnownReason("start_failed"), "the rest")
  assertTrue(isKnownReason("run_cap") and isKnownReason("tenant"), "proxy and tenant")
  assertFalse(isKnownReason(""), "empty is not a reason")
  assertFalse(isKnownReason("Run_End"), "case matters")
  assertEqual(reasonOrUnknown("cancel"), "cancel", "a known reason stands")
  assertEqual(reasonOrUnknown("because"), "unknown", "an unknown one is recorded as unknown, never skipped")
  assertEqual(reasonOrUnknown(""), "unknown", "empty too")
}

test "the lifecycle decision: revoked, expired, not running, wrong run, in that order" {
  assertEqual(decide("live", 3, true, 3), "ok", "live, running, the same run")
  assertEqual(decide("revoked", 3, true, 3), "revoked", "revoked")
  assertEqual(decide("expired", 3, true, 3), "expired", "expired")
  assertEqual(decide("live", 3, false, 3), "not_running", "the session is not running")
  assertEqual(decide("live", 3, true, 4), "wrong_run", "a newer run")
  assertEqual(decide("live", 4, true, 3), "wrong_run", "an older current run")
  assertEqual(decide("revoked", 3, false, 9), "revoked", "revoked wins over everything")
  assertEqual(decide("expired", 3, false, 9), "expired", "expired wins over the run state")
  assertEqual(decide("live", 3, false, 9), "not_running", "not running wins over the run number")
  assertEqual(decide("", 3, true, 3), "revoked", "an unknown state fails closed")
  assertEqual(decide("unknown", 3, true, 3), "revoked", "so does a made-up one")
}
