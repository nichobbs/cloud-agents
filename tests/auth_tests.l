@test_module
package CloudAgents.AuthTests

import Std.Core
import Std.Testing
import CloudAgents.Auth

test "Bearer token extraction" {
  match extractBearerToken("Bearer xyz123") {
    case Some(t) -> assertEqual(t, "xyz123", "extracts token")
    case None -> assertTrue(false, "should extract a valid bearer token")
  }
  match extractBearerToken("Basic abc") {
    case Some(_) -> assertTrue(false, "wrong scheme must not parse")
    case None -> assertTrue(true, "non-bearer -> None")
  }
  match extractBearerToken("Bearer ") {
    case Some(_) -> assertTrue(false, "empty token must not parse")
    case None -> assertTrue(true, "empty token -> None")
  }
}

test "Whitelist access control" {
  assertFalse(isWhitelisted("42", ""), "an empty whitelist admits no one")
  assertFalse(isWhitelisted("42", " , ,"), "a list of blanks is empty")
  assertTrue(isWhitelisted("42", "1, 42 ,99"), "present (with spaces) is allowed")
  assertFalse(isWhitelisted("7", "1,42,99"), "absent id is denied")
}

test "Validation cache expiry" {
  val entry = CachedToken(userId = "42", login = "octocat", expiresAtMillis = 1000.toLong())
  assertTrue(isCacheValid(entry, 999.toLong()), "valid before expiry")
  assertFalse(isCacheValid(entry, 1000.toLong()), "invalid at expiry")
  assertFalse(isCacheValid(entry, 2000.toLong()), "invalid after expiry")
  assertEqual(toString(cacheExpiry(1000.toLong(), 3600.toLong())), "3601000", "now + ttl seconds")
}

test "Resource ownership" {
  assertTrue(ownsResource("42", "42"), "owner matches")
  assertFalse(ownsResource("42", "7"), "non-owner rejected")
}

func outcomeLabel(o: in AuthOutcome): String {
  return match o { case Allowed(uid) -> "allow:" + uid; case Denied(e) -> "deny:" + authErrorMessage(e) }
}

test "Constant-time equality" {
  assertTrue(constantTimeEquals("abc", "abc"), "equal strings match")
  assertFalse(constantTimeEquals("abc", "abd"), "differing strings differ")
  assertFalse(constantTimeEquals("abc", "abcd"), "different lengths differ")
  assertFalse(constantTimeEquals("", "x"), "empty vs non-empty differ")
  assertTrue(constantTimeEquals("", ""), "empty equals empty")
  // The loop is now bounded by the expected (second) argument's length, not
  // max(candidate, expected) (#212). A candidate longer than the secret, or
  // shorter, must still fail — with the correct prefix or not.
  assertFalse(constantTimeEquals("abcdef", "abc"), "candidate longer than secret differs")
  assertFalse(constantTimeEquals("ab", "abc"), "candidate shorter than secret differs")
  assertFalse(constantTimeEquals("xyzuvw", "abc"), "longer wrong candidate differs")
  assertFalse(constantTimeEquals("abc", ""), "non-empty candidate vs empty secret differs")
}

test "Static-token authorization" {
  // No token configured -> refused unless the operator opted in to open access.
  assertEqual(
    outcomeLabel(authorize("", "", false)),
    "deny:authentication is not configured; access is disabled",
    "unconfigured token refuses by default"
  )
  assertEqual(
    outcomeLabel(authorize("Bearer anything", "", false)),
    "deny:authentication is not configured; access is disabled",
    "unconfigured refuses whatever bearer is presented"
  )
  assertEqual(outcomeLabel(authorize("", "", true)), "allow:default", "opted-in open access allows")
  assertEqual(
    outcomeLabel(authorize("Bearer anything", "", true)),
    "allow:default",
    "opted-in open access ignores header"
  )

  // Configured token -> must present a matching bearer. Messages are
  // scheme-neutral (no "GitHub"), since this is the static-token flow.
  assertEqual(outcomeLabel(authorize("Bearer secret", "secret", false)), "allow:default", "correct token allowed")
  assertEqual(
    outcomeLabel(authorize("Bearer wrong", "secret", false)),
    "deny:invalid or expired token",
    "wrong token denied"
  )
  assertEqual(
    outcomeLabel(authorize("", "secret", false)),
    "deny:missing Authorization bearer token",
    "missing header denied"
  )
  assertEqual(
    outcomeLabel(authorize("Basic secret", "secret", false)),
    "deny:missing Authorization bearer token",
    "wrong scheme denied"
  )
  // The opt-in does not weaken a configured token.
  assertEqual(
    outcomeLabel(authorize("", "secret", true)),
    "deny:missing Authorization bearer token",
    "opt-in ignored once a token is configured"
  )
  assertEqual(
    outcomeLabel(authorize("Bearer wrong", "secret", true)),
    "deny:invalid or expired token",
    "opt-in does not admit a wrong token"
  )
}

test "Open-access opt-in accepts only the exact value 1" {
  assertTrue(isAllowUnauthenticatedValue("1"), "1 opts in")
  assertFalse(isAllowUnauthenticatedValue(""), "unset stays closed")
  assertFalse(isAllowUnauthenticatedValue("0"), "0 stays closed")
  assertFalse(isAllowUnauthenticatedValue("true"), "true stays closed")
  assertFalse(isAllowUnauthenticatedValue(" 1"), "padded value stays closed")
}

test "Secret routes refuse unconfigured auth" {
  // Credential endpoints must never run open, even where general routes would.
  assertEqual(
    outcomeLabel(authorizeSecret("", "")),
    "deny:authentication is not configured; access is disabled",
    "no token -> secret route denied"
  )
  assertEqual(
    outcomeLabel(authorizeSecret("Bearer secret", "secret")),
    "allow:default",
    "configured + correct -> allowed"
  )
  assertEqual(
    outcomeLabel(authorizeSecret("Bearer wrong", "secret")),
    "deny:invalid or expired token",
    "configured + wrong -> denied"
  )
}

test "GitHub /user response parsing" {
  val body = "{\"login\":\"octocat\",\"id\":583231,\"type\":\"User\"}"
  assertEqual(parseJsonString(body, "login"), "octocat", "login")
  assertEqual(parseJsonString(body, "type"), "User", "type")
  assertEqual(parseJsonNumber(body, "id"), "583231", "id number")
  assertEqual(parseJsonString(body, "missing"), "", "missing string field -> empty")
  assertEqual(parseJsonNumber(body, "missing"), "", "missing number field -> empty")
  assertEqual(parseJsonNumber("{\"id\": 42 }", "id"), "42", "number with surrounding spaces")
  // indexOfFrom itself now lives in CloudAgents.Text and is covered directly by
  // CloudAgents.TextTests; parseJsonString/parseJsonNumber above still exercise
  // it transitively here.
}

test "GitHub OAuth authorization derives a user id and applies the whitelist" {
  val body = "{\"login\":\"octocat\",\"id\":583231,\"type\":\"User\"}"
  assertEqual(githubUserIdFromJson(body), "583231", "id parsed from /user response")
  assertEqual(githubLoginFromJson(body), "octocat", "login parsed from /user response")
  assertEqual(userIdForGitHubId("583231"), "gh-583231", "stable prefixed user id")
  // Whitelisted (or open) -> Allowed with the gh- user id.
  assertEqual(outcomeLabel(authorizeGitHub("583231", "", true)), "allow:gh-583231", "explicit open sign-up allows")
  assertEqual(
    outcomeLabel(authorizeGitHub("583231", "", false)),
    "deny:user is not on the access whitelist",
    "an empty whitelist without the opt-in admits no one"
  )
  assertEqual(outcomeLabel(authorizeGitHub("583231", "1,583231,9", false)), "allow:gh-583231", "listed id allowed")
  assertEqual(
    outcomeLabel(authorizeGitHub("7", "1,583231", false)),
    "deny:user is not on the access whitelist",
    "unlisted id denied"
  )
  assertEqual(
    outcomeLabel(authorizeGitHub("7", "1,583231", true)),
    "deny:user is not on the access whitelist",
    "open sign-up never widens a non-empty whitelist"
  )
  assertEqual(outcomeLabel(authorizeGitHub("", "", true)), "deny:invalid or expired token", "unparseable identity denied")
}

test "Per-request enforcement classifies secret routes" {
  assertTrue(routeRequiresSecret("/api/credentials"), "credential root is secret")
  assertTrue(routeRequiresSecret("/api/credentials/GITHUB_TOKEN"), "credential sub-path is secret")
  assertFalse(routeRequiresSecret("/api/prompts"), "prompts are not secret")
  assertFalse(routeRequiresSecret("/api/sessions"), "sessions are not secret")
  // enforce() picks the right scheme per route.
  assertEqual(
    outcomeLabel(enforce("/api/credentials", "", "", false)),
    "deny:authentication is not configured; access is disabled",
    "secret route refuses unconfigured"
  )
  assertEqual(
    outcomeLabel(enforce("/api/credentials", "", "", true)),
    "deny:authentication is not configured; access is disabled",
    "secret route refuses unconfigured even with the open-access opt-in"
  )
  assertEqual(
    outcomeLabel(enforce("/api/prompts", "", "", false)),
    "deny:authentication is not configured; access is disabled",
    "general route refuses when unconfigured by default"
  )
  assertEqual(
    outcomeLabel(enforce("/api/prompts", "", "", true)),
    "allow:default",
    "general route open when unconfigured and opted in"
  )
  assertEqual(
    outcomeLabel(enforce("/api/credentials", "Bearer s", "s", false)),
    "allow:default",
    "secret route allows with a correct token"
  )
}

test "Per-request identity: thread-local set/read/reset roundtrip" {
  // Nothing stamped on this thread yet -> the operator identity.
  assertEqual(currentUserId(), operatorUserId(), "unset defaults to the operator identity")

  // The middleware's stamp is what every downstream query scopes by.
  setCurrentUserId("gh-583231")
  assertEqual(currentUserId(), "gh-583231", "stamped identity is read back")

  // Overwriting (a pooled thread serving the next request) fully replaces it.
  setCurrentUserId("gh-777")
  assertEqual(currentUserId(), "gh-777", "restamp replaces the identity")

  // Reset for any test running later on this thread: an empty stamp reads as
  // unset (IsNullOrEmpty), falling back to the operator identity.
  setCurrentUserId("")
  assertEqual(currentUserId(), operatorUserId(), "empty stamp falls back to operator")
}

test "Cross-package outcome constructors mirror the union cases" {
  assertEqual(outcomeLabel(allowedOutcome("gh-1")), "allow:gh-1", "allowedOutcome constructs Allowed")
  assertEqual(
    outcomeLabel(deniedOutcome(invalidTokenError())),
    "deny:invalid or expired token",
    "deniedOutcome constructs Denied"
  )
}

test "githubIdFromUserId inverts userIdForGitHubId" {
  assertEqual(githubIdFromUserId(userIdForGitHubId("583231")), "583231", "round-trips a numeric id")
  assertEqual(githubIdFromUserId("default"), "", "operator identity is not a GitHub id")
  assertEqual(githubIdFromUserId("gh-"), "", "empty id rejected")
  assertEqual(githubIdFromUserId(""), "", "empty string rejected")
}

test "hashCallbackToken is lowercase hex SHA-256 of the UTF-8 token" {
  assertEqual(
    hashCallbackToken("abc"),
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
    "FIPS 180-2 SHA-256 test vector for \"abc\""
  )
  assertEqual(
    hashCallbackToken(""),
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    "SHA-256 of the empty string"
  )
  assertEqualInt(hashCallbackToken("secret-token").length, 64, "always 64 hex chars")
}

test "authorizeCallback hashes the presented bearer and compares it to the stored hash" {
  val storedHash = hashCallbackToken("secret-token")
  assertTrue(authorizeCallback("Bearer secret-token", storedHash), "matching bearer token authorizes")
  assertFalse(authorizeCallback("Bearer wrong-token", storedHash), "wrong bearer token denied")
  assertFalse(authorizeCallback("Bearer secret-token2", storedHash), "token with a suffix denied")
  assertFalse(authorizeCallback("", storedHash), "missing header denied")
  assertFalse(authorizeCallback("Basic secret-token", storedHash), "wrong scheme denied")
  assertFalse(
    authorizeCallback("Bearer " + storedHash, storedHash),
    "presenting the stored hash itself does not authorize (a leaked hash is not a credential)"
  )
  assertFalse(
    authorizeCallback("Bearer secret-token", "secret-token"),
    "a plaintext value in the expected slot never matches (hashes are compared, not tokens)"
  )
  assertFalse(
    authorizeCallback("Bearer secret-token", ""),
    "an empty expected hash never authorizes (callbacks not enabled)"
  )
  assertFalse(authorizeCallback("Bearer ", ""), "an empty bearer against an empty expected hash never authorizes")
}

test "isContainerCallbackRoute exempts container create/poll routes but not the human answer routes" {
  assertTrue(
    isContainerCallbackRoute("/api/sessions/abc-123/callbacks/permission"),
    "POST create is container-originated"
  )
  assertTrue(
    isContainerCallbackRoute("/api/sessions/abc-123/callbacks/permission/req-1"),
    "GET poll is container-originated"
  )
  assertTrue(
    isContainerCallbackRoute("/api/sessions/abc-123/callbacks/question"),
    "question create is container-originated"
  )
  assertTrue(
    isContainerCallbackRoute("/api/sessions/abc-123/callbacks/progress"),
    "progress report is container-originated"
  )
  assertFalse(
    isContainerCallbackRoute("/api/sessions/abc-123/callbacks/permission/req-1/answer"),
    "the human answer route is NOT container-originated — it needs normal user auth"
  )
  assertFalse(
    isContainerCallbackRoute("/api/sessions/abc-123/callbacks/question/req-1/answer"),
    "the question answer route is NOT container-originated either"
  )
  assertFalse(
    isContainerCallbackRoute("/api/sessions/abc-123/callbacks/pending"),
    "the human pending list route is NOT container-originated either — it needs normal user auth"
  )
  assertFalse(
    isContainerCallbackRoute("/api/sessions/abc-123/files/callbacks/x"),
    "a later segment named callbacks is not a callback route"
  )
  assertFalse(
    isContainerCallbackRoute("/api/spaces/abc-123/callbacks/x"),
    "another resource's callbacks path is not exempt"
  )
  assertFalse(isContainerCallbackRoute("/api/sessions//callbacks/x"), "an empty session id is not exempt")
  assertFalse(isContainerCallbackRoute("/api/sessions/abc-123/callbacks/"), "no route after callbacks is not exempt")
  assertFalse(isContainerCallbackRoute("/x/api/sessions/abc-123/callbacks/x"), "the path must start at /api")
  assertTrue(
    isContainerCallbackRoute("/api/sessions/abc-123/callbacks/space/get-context"),
    "space callbacks stay exempt"
  )
  assertFalse(isContainerCallbackRoute("/api/sessions/abc-123"), "an unrelated route is never exempt")
  assertFalse(isContainerCallbackRoute("/api/health"), "the health route is unaffected by this predicate")
}

// ─── Maintenance routes: scoped credential (nichobbs/testamur#357) ──────────

func maintDenied(o: in AuthOutcome): Bool {
  return match o { case Allowed(_) -> false; case Denied(_) -> true }
}

func maintAllowed(o: in AuthOutcome): Bool {
  return match o { case Allowed(_) -> true; case Denied(_) -> false }
}

test "Maintenance route predicate" {
  assertTrue(isMaintenanceRoute("/api/maintenance/reap"), "reap")
  assertTrue(isMaintenanceRoute("/api/maintenance/membership-sync"), "membership-sync")
  assertTrue(isMaintenanceRoute("/api/maintenance"), "the bare prefix is a maintenance route")
  assertTrue(isMaintenanceRoute("/api/maintenance/"), "trailing slash")
  assertFalse(isMaintenanceRoute("/api/sessions"), "ordinary route")
  assertFalse(isMaintenanceRoute("/api/health"), "health")
}

// #1351: the public Caddy listener answers 404 for /api/maintenance* with a
// CASE-INSENSITIVE, slash-normalising matcher (scripts/check-caddy-guard.sh proves
// it live). The app-side predicate is an exact, case-sensitive prefix match on the
// path the router sees: pin that, so a change to either side is a deliberate one.
// A differently-cased (or re-slashed) path is simply NOT a maintenance route to this
// predicate: it takes the ordinary authentication path, and no handler is registered under
// that spelling (route matching is exact too), so the app does not serve it. That is not a
// "stricter" check, it is a different one: the guarantee that no spelling is served from
// the public listener comes from Caddy's case-insensitive 404, not from this predicate.
test "Maintenance route predicate is an exact case-sensitive prefix" {
  assertFalse(isMaintenanceRoute("/API/MAINTENANCE/x"), "upper case")
  assertFalse(isMaintenanceRoute("/Api/Maintenance/x"), "mixed case")
  assertFalse(isMaintenanceRoute("//api/maintenance/x"), "leading double slash")
  assertFalse(isMaintenanceRoute("/api//maintenance/x"), "inner double slash")
  assertFalse(isMaintenanceRoute("/x/api/maintenance"), "not a prefix")
  assertTrue(isMaintenanceRoute("/api/maintenancex"), "a look-alike with the same prefix is one too (a plain startsWith)")
}

// #1410: the app does not rely on Caddy alone. Every re-cased or re-slashed spelling of the
// prefix is a "lookalike" that admitRequest refuses with a 404 before authentication; the exact
// prefix is not a lookalike (it takes the maintenance authentication), nor is an ordinary route.
test "Maintenance lookalike predicate catches re-cased and re-slashed spellings" {
  assertTrue(isMaintenanceLookalike("/API/MAINTENANCE/x"), "upper case")
  assertTrue(isMaintenanceLookalike("/Api/Maintenance/x"), "mixed case")
  assertTrue(isMaintenanceLookalike("/api/Maintenance"), "mixed case bare prefix")
  assertTrue(isMaintenanceLookalike("//api/maintenance/x"), "leading double slash")
  assertTrue(isMaintenanceLookalike("/api//maintenance/x"), "inner double slash")
  assertTrue(isMaintenanceLookalike("//API//Maintenance//x"), "both")
  assertFalse(isMaintenanceLookalike("/api/maintenance/x"), "the exact prefix is a maintenance route, not a lookalike")
  assertFalse(isMaintenanceLookalike("/api/maintenance"), "bare exact prefix")
  assertFalse(isMaintenanceLookalike("/api/sessions"), "ordinary route")
  assertFalse(isMaintenanceLookalike("/api/Sessions/maintenance"), "maintenance later in the path")
  assertFalse(isMaintenanceLookalike("/x/api/maintenance"), "not a prefix")
  assertEqual(foldMaintenancePath("//API//Maintenance//x"), "/api/maintenance/x", "fold")
  assertEqual(foldMaintenancePathUpTo("//API//Maintenance//x", 16), "/api/maintenance", "stops at the limit")
  assertTrue(isMaintenanceLookalike("/////////////////////API/Maintenance/x"), "a long run of slashes still folds")
}

test "Maintenance token usability is fail closed" {
  val good = "m-0123456789abcdef0123456789abcdef"
  assertTrue(maintenanceTokenUsable(good, "operator-token"), "long distinct token is usable")
  assertFalse(maintenanceTokenUsable("short", "operator-token"), "short token is not usable")
  assertFalse(maintenanceTokenUsable("", "operator-token"), "unset token is not usable")
  assertFalse(maintenanceTokenUsable(good, good), "token equal to the operator token is not usable")
}

test "Operator token on maintenance routes: setting parsing" {
  assertTrue(operatorTokenAllowedOnMaintenance("", false), "unset, no maintenance token: legacy, allowed")
  assertFalse(operatorTokenAllowedOnMaintenance("", true), "unset, maintenance token set: denied")
  assertTrue(operatorTokenAllowedOnMaintenance("1", true), "explicit 1 allows")
  assertFalse(operatorTokenAllowedOnMaintenance("0", false), "explicit 0 denies")
  assertFalse(operatorTokenAllowedOnMaintenance("true", false), "garbage denies")
  assertFalse(operatorTokenAllowedOnMaintenance("yes", true), "garbage denies")
}

test "Maintenance token authorizes maintenance routes" {
  val good = "m-0123456789abcdef0123456789abcdef"
  assertTrue(maintAllowed(authorizeMaintenance("Bearer " + good, good, "op-token", "")), "maintenance token accepted")
  assertTrue(maintDenied(authorizeMaintenance("Bearer wrong", good, "op-token", "")), "wrong token refused")
  assertTrue(maintDenied(authorizeMaintenance("", good, "op-token", "")), "no header refused")
  assertTrue(maintDenied(authorizeMaintenance("Basic " + good, good, "op-token", "")), "wrong scheme refused")
}

test "Operator token is refused on maintenance routes once the scoped token is set" {
  val good = "m-0123456789abcdef0123456789abcdef"
  assertTrue(maintDenied(authorizeMaintenance("Bearer op-token", good, "op-token", "")), "operator refused by default")
  assertTrue(maintAllowed(authorizeMaintenance("Bearer op-token", good, "op-token", "1")), "operator allowed by explicit opt-in")
  assertTrue(maintDenied(authorizeMaintenance("Bearer op-token", good, "op-token", "maybe")), "garbage setting denies")
}

test "Legacy deployment without a maintenance token keeps the operator token" {
  assertTrue(maintAllowed(authorizeMaintenance("Bearer op-token", "", "op-token", "")), "operator accepted")
  assertTrue(maintDenied(authorizeMaintenance("Bearer ", "", "op-token", "")), "empty bearer refused")
  assertTrue(maintDenied(authorizeMaintenance("Bearer op-token", "", "op-token", "0")), "explicit 0 refuses it")
}

test "Maintenance routes refuse everything when nothing usable is configured" {
  assertTrue(maintDenied(authorizeMaintenance("Bearer anything", "", "", "")), "no tokens at all")
  assertTrue(maintDenied(authorizeMaintenance("", "", "", "")), "no tokens, no header (open mode does not apply)")
  assertTrue(maintDenied(authorizeMaintenance("Bearer short", "short", "op-token", "0")), "short token, operator denied")
  assertTrue(maintDenied(authorizeMaintenance("Bearer short", "short", "op-token", "")), "short token is set, so operator is denied too")
  val same = "m-0123456789abcdef0123456789abcdef"
  assertTrue(maintDenied(authorizeMaintenance("Bearer " + same, same, same, "")), "token equal to operator token refused")
}

test "The maintenance token works on no other route" {
  val good = "m-0123456789abcdef0123456789abcdef"
  // The ordinary decision (static token, no OAuth) knows only the operator token.
  assertTrue(maintDenied(authorize("Bearer " + good, "op-token", false)), "authorize refuses it")
  assertTrue(maintDenied(authorize("Bearer " + good, "op-token", true)), "open mode does not admit it either")
  assertTrue(maintAllowed(authorize("Bearer op-token", "op-token", false)), "the operator token still works elsewhere")
}

test "Open sign-up is parsed strictly: only the exact value 1 opens it" {
  assertTrue(isOpenSignupValue("1"), "1 opens")
  assertFalse(isOpenSignupValue(""), "unset is closed")
  assertFalse(isOpenSignupValue("0"), "0 is closed")
  assertFalse(isOpenSignupValue("true"), "true is closed")
  assertFalse(isOpenSignupValue("yes"), "yes is closed")
  assertFalse(isOpenSignupValue(" 1"), "padded is closed")
  assertFalse(isOpenSignupValue("1 "), "padded is closed")
  assertFalse(isOpenSignupValue("11"), "11 is closed")
}

test "The sign-up mode names how GitHub sign-in is gated" {
  assertEqual(signupMode("", false), "closed", "no list, no opt-in")
  assertEqual(signupMode("  ", false), "closed", "a blank list is empty")
  assertEqual(signupMode("", true), "open", "no list, explicit opt-in")
  assertEqual(signupMode("42", false), "whitelist", "a list decides")
  assertEqual(signupMode("42", true), "whitelist", "the opt-in does not override a list")
  assertEqualInt(whitelistSize("1, 2 ,,3"), 3, "entries are counted trimmed and non-empty")
  assertTrue(isAdmitted("5", "", true), "open admits anyone")
  assertFalse(isAdmitted("5", "", false), "closed admits no one")
  assertTrue(isAdmitted("5", "5", false), "a listed id is admitted")
}
