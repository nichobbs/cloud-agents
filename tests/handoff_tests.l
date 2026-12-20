//! Offline tests for the pure rules of the hand-off service token (docs/handoff-token.md):
//! lifetime, per-organisation cap, label, the synthetic owner identity, the branch a session it
//! creates must use, and the closed list of routes it may call.
@test_module
package CloudAgents.HandoffTests

import Std.Core
import Std.Testing
import CloudAgents.Handoff
import CloudAgents.HandoffHandlers
import CloudAgents.Audit

func routeOf(method: in String, path: in String): String {
  return routeName(classifyRoute(method, path).route)
}

func sessionOf(method: in String, path: in String): String {
  return classifyRoute(method, path).sessionId
}

// ─── Token, lifetime, cap, label ─────────────────────────────────────────────
test "the token prefix is rf_ and is not the import prefix" {
  assertEqual(tokenPrefix, "rf_", "prefix")
  assertFalse("rf_abc".startsWith("cai_"), "distinct from import tokens")
}

test "ttlDaysFor: 0 is the default, 1 to the maximum is taken as asked, anything else is refused" {
  assertEqualInt(defaultTtlDays(), 30, "default is 30 days")
  assertEqualInt(maxTtlDays(), 90, "maximum is 90 days")
  assertEqualInt(unwrapResultOr(ttlDaysFor(0), -1), 30, "0 means the default")
  assertEqualInt(unwrapResultOr(ttlDaysFor(1), -1), 1, "one day")
  assertEqualInt(unwrapResultOr(ttlDaysFor(45), -1), 45, "forty-five")
  assertEqualInt(unwrapResultOr(ttlDaysFor(90), -1), 90, "the maximum")
  assertTrue(isErr(ttlDaysFor(91)), "one over the maximum is refused, never shortened")
  assertTrue(isErr(ttlDaysFor(365)), "a year is refused")
  assertTrue(isErr(ttlDaysFor(-1)), "negative is refused")
  assertTrue(isErr(ttlDaysFor(-30)), "negative thirty is refused")
}

test "maxSessionsPerDayFrom: unset, malformed or out of range is the default, never a larger cap" {
  assertEqualInt(defaultMaxSessionsPerDay(), 100, "default")
  assertEqualInt(maxSessionsPerDayFrom(""), 100, "unset")
  assertEqualInt(maxSessionsPerDayFrom("  "), 100, "blank")
  assertEqualInt(maxSessionsPerDayFrom("1"), 1, "one")
  assertEqualInt(maxSessionsPerDayFrom(" 250 "), 250, "trimmed")
  assertEqualInt(maxSessionsPerDayFrom("1000"), 1000, "the ceiling")
  assertEqualInt(maxSessionsPerDayFrom("1001"), 100, "over the ceiling")
  assertEqualInt(maxSessionsPerDayFrom("12345"), 100, "too long")
  assertEqualInt(maxSessionsPerDayFrom("0"), 100, "zero")
  assertEqualInt(maxSessionsPerDayFrom("-5"), 100, "negative")
  assertEqualInt(maxSessionsPerDayFrom("ten"), 100, "words")
  assertEqualInt(maxSessionsPerDayFrom("5.5"), 100, "fraction")
}

test "sessionCapReached: the cap-th session is allowed, the next is not" {
  assertFalse(sessionCapReached(0, 2), "none yet")
  assertFalse(sessionCapReached(1, 2), "one of two")
  assertTrue(sessionCapReached(2, 2), "two of two: no third")
  assertTrue(sessionCapReached(7, 2), "over")
}

test "the minter of a token: the operator has none, anyone else is the created_by label" {
  assertEqual(operatorMinter, "operator", "the label the operator's mints carry")
  assertEqual(minterUserId("operator"), "", "no person to check or freeze")
  assertEqual(minterUserId("github:42"), "github:42", "a person")
  assertEqual(minterUserId(""), "", "empty is no person")
}

test "isCreateRoute is true for session creation only" {
  assertTrue(isCreateRoute(classifyRoute("POST", "/api/sessions").route), "create")
  assertFalse(isCreateRoute(classifyRoute("POST", "/api/sessions/abc/messages").route), "send")
  assertFalse(isCreateRoute(classifyRoute("GET", "/api/sessions/abc").route), "get")
  assertFalse(isCreateRoute(classifyRoute("GET", "/api/sessions").route), "list is not a route")
}

test "maxLiveTokensFrom: unset, malformed or out of range is the default, never a larger cap" {
  assertEqualInt(maxLiveTokensFrom(""), 5, "unset")
  assertEqualInt(maxLiveTokensFrom("   "), 5, "blank")
  assertEqualInt(maxLiveTokensFrom("1"), 1, "one")
  assertEqualInt(maxLiveTokensFrom("12"), 12, "twelve")
  assertEqualInt(maxLiveTokensFrom(" 7 "), 7, "trimmed")
  assertEqualInt(maxLiveTokensFrom("50"), 50, "the ceiling")
  assertEqualInt(maxLiveTokensFrom("51"), 5, "over the ceiling is the default")
  assertEqualInt(maxLiveTokensFrom("0"), 5, "zero")
  assertEqualInt(maxLiveTokensFrom("-3"), 5, "negative")
  assertEqualInt(maxLiveTokensFrom("5x"), 5, "suffix")
  assertEqualInt(maxLiveTokensFrom("1e1"), 5, "exponent")
  assertEqualInt(maxLiveTokensFrom("9999"), 5, "four digits")
  assertEqualInt(maxLiveTokensFrom("many"), 5, "words")
}

test "labelProblem accepts 1 to 100 printable characters only" {
  assertEqual(labelProblem("rangefinder prod"), "", "ordinary")
  assertEqual(labelProblem("  padded  "), "", "padding is trimmed")
  assertTrue(labelProblem("").length > 0, "empty")
  assertTrue(labelProblem("    ").length > 0, "blank")
  var long = ""
  var i = 0
  while i < 101 {
    long = long + "a"
    i = i + 1
  }
  assertTrue(labelProblem(long).length > 0, "101 characters")
  assertEqual(labelProblem(long.substring(0, 100)), "", "100 characters")
  assertTrue(labelProblem("bad\u{0007}bell").length > 0, "a control character")
}

// ─── The synthetic owner ─────────────────────────────────────────────────────
test "a token's sessions are owned by a synthetic identity derived from its id" {
  assertEqual(userIdFor("abc"), "handoff:abc", "derived")
  assertTrue(isHandoffUserId(userIdFor("abc")), "recognised")
  assertFalse(isHandoffUserId("handoff:"), "no id")
  assertFalse(isHandoffUserId("default"), "the operator")
  assertFalse(isHandoffUserId("gh-12345"), "a GitHub user")
  assertFalse(isHandoffUserId("personal:handoff:abc"), "a personal tenant id")
  assertFalse(userIdFor("a") == userIdFor("b"), "one identity per token")
}

// ─── The branch ──────────────────────────────────────────────────────────────
test "branchProblem accepts rf/<ticket-key>-<slug> and nothing else" {
  assertEqual(branchProblem("rf/PROJ-123-add-login"), "", "typical")
  assertEqual(branchProblem("rf/rf-7-x"), "", "short key, short slug")
  assertEqual(branchProblem("rf/ABC1-1-a1-b2-c3"), "", "digits in the key and slug")
  assertEqual(branchProblem("rf/Proj-123456789-fix"), "", "mixed-case key, nine-digit number")
  assertTrue(branchProblem("main").length > 0, "main")
  assertTrue(branchProblem("rf").length > 0, "bare rf")
  assertTrue(branchProblem("rf/").length > 0, "empty after rf/")
  assertTrue(branchProblem("rf/x").length > 0, "no number or slug")
  assertTrue(branchProblem("rf/PROJ-123").length > 0, "no slug")
  assertTrue(branchProblem("rf/PROJ-123-").length > 0, "empty slug")
  assertTrue(branchProblem("rf/PROJ-abc-slug").length > 0, "the ticket number is digits")
  assertTrue(branchProblem("rf/123-4-slug").length > 0, "the key starts with a letter")
  assertTrue(branchProblem("rf/-1-slug").length > 0, "empty key")
  assertTrue(branchProblem("rf/PROJ--1-slug").length > 0, "empty key part")
  assertTrue(branchProblem("rf/PROJ-123-Add-Login").length > 0, "upper case in the slug")
  assertTrue(branchProblem("rf/PROJ-123-add_login").length > 0, "underscore in the slug")
  assertTrue(branchProblem("rf/PROJ-123-add--login").length > 0, "doubled hyphen")
  assertTrue(branchProblem("rf/PROJ-123-add-login-").length > 0, "trailing hyphen")
  assertTrue(branchProblem("rf/PROJ-123-add/login").length > 0, "a slash in the slug")
  assertTrue(branchProblem("rf/PROJ-123-add.login").length > 0, "a dot in the slug")
  assertTrue(branchProblem("rf/PROJ-123-add login").length > 0, "a space")
  assertTrue(branchProblem("rf/PROJ-123-..").length > 0, "dots")
  assertTrue(branchProblem("rf/PROJ-1234567890-slug").length > 0, "a ten-digit number")
  assertTrue(branchProblem("RF/PROJ-123-slug").length > 0, "the prefix is lower case")
  assertTrue(branchProblem("refs/heads/rf/PROJ-123-slug").length > 0, "a full ref")
  assertTrue(branchProblem("feature/rf/PROJ-123-slug").length > 0, "a prefix before rf/")
  assertTrue(branchProblem("rf/ABCDEFGHIJKLMNOPQ-1-slug").length > 0, "a 17-character key")
}

test "branchProblem caps the slug at 60 characters" {
  var slug = ""
  var i = 0
  while i < 60 {
    slug = slug + "a"
    i = i + 1
  }
  assertEqual(branchProblem("rf/PROJ-1-" + slug), "", "60 characters")
  assertTrue(branchProblem("rf/PROJ-1-" + slug + "a").length > 0, "61 characters")
}

// ─── The routes ──────────────────────────────────────────────────────────────
test "the allowlist is exactly the eight routes" {
  assertEqual(routeOf("POST", "/api/sessions"), "create_session", "create")
  assertEqual(routeOf("POST", "/api/sessions/s1/messages"), "send_message", "send")
  assertEqual(routeOf("GET", "/api/sessions/s1"), "get_session", "get")
  assertEqual(routeOf("GET", "/api/sessions/s1/events"), "events", "events")
  assertEqual(routeOf("GET", "/api/sessions/s1/credential-grants"), "credential_grants", "grants")
  assertEqual(routeOf("GET", "/api/sessions/s1/handoff-summary"), "handoff_summary", "hand-off summary")
  assertEqual(routeOf("GET", "/api/sessions/s1/ledger"), "ledger", "ledger")
  assertEqual(routeOf("GET", "/api/sessions/s1/ledger/entries/e1"), "ledger_entry", "ledger entry")
  assertEqual(sessionOf("POST", "/api/sessions"), "", "create names no session")
  assertEqual(sessionOf("GET", "/api/sessions/abc-123_x/events"), "abc-123_x", "the id segment is returned")
  assertEqual(sessionOf("GET", "/api/sessions/abc-123_x"), "abc-123_x", "the id of a get")
  assertEqual(sessionOf("GET", "/api/sessions/s1/ledger/entries/e1"), "s1", "the session of a ledger entry")
  assertEqual(sessionOf("GET", "/api/sessions/abc-1/handoff-summary"), "abc-1", "the session of the summary")
}

test "a route is refused unless method and path both match exactly" {
  assertEqual(routeOf("GET", "/api/sessions"), "none", "listing sessions")
  assertEqual(routeOf("DELETE", "/api/sessions"), "none", "deleting at the collection")
  assertEqual(routeOf("PUT", "/api/sessions"), "none", "put at the collection")
  assertEqual(routeOf("DELETE", "/api/sessions/s1"), "none", "deleting a session")
  assertEqual(routeOf("POST", "/api/sessions/s1"), "none", "post to a session")
  assertEqual(routeOf("GET", "/api/sessions/s1/messages"), "none", "reading the transcript is not allowed")
  assertEqual(routeOf("POST", "/api/sessions/s1/events"), "none", "post to events")
  assertEqual(routeOf("GET", "/api/sessions/s1/output"), "none", "live output")
  assertEqual(routeOf("GET", "/api/sessions/s1/output/0"), "none", "live output from an offset")
  assertEqual(routeOf("POST", "/api/sessions/s1/cancel"), "none", "cancel")
  assertEqual(routeOf("POST", "/api/sessions/s1/branch"), "none", "branch")
  assertEqual(routeOf("POST", "/api/sessions/s1/profile"), "none", "set a profile")
  assertEqual(routeOf("POST", "/api/sessions/s1/repos"), "none", "add a repository")
  assertEqual(routeOf("POST", "/api/sessions/s1/open-pr"), "none", "open a pull request")
  assertEqual(routeOf("POST", "/api/sessions/s1/ledger/feedback"), "none", "ledger feedback is a write")
  assertEqual(routeOf("POST", "/api/sessions/s1/ledger/items"), "none", "ledger items are a write")
  assertEqual(routeOf("POST", "/api/sessions/s1/ledger/entries/e1/review"), "none", "reviewing an entry is a write")
  assertEqual(routeOf("GET", "/api/sessions/s1/ledger/observer"), "none", "observer status")
  assertEqual(routeOf("GET", "/api/ledger/inbox"), "none", "the cross-session inbox")
  assertEqual(routeOf("POST", "/api/sessions/s1/ledger"), "none", "post to the ledger")
  assertEqual(routeOf("GET", "/api/sessions/s1/ledger/entries"), "none", "no entry id")
  assertEqual(routeOf("GET", "/api/sessions/s1/ledger/entries/"), "none", "empty entry id")
  assertEqual(routeOf("GET", "/api/sessions/s1/ledger/entries/e1/extra"), "none", "extra segment")
  assertEqual(routeOf("GET", "/api/sessions/s1/callbacks/pending"), "none", "agent callback routes")
  assertEqual(routeOf("POST", "/api/sessions/s1/callbacks/progress"), "none", "agent callback routes (post)")
  assertEqual(routeOf("GET", "/api/sessions/s1/credentials"), "none", "no such thing")
  assertEqual(routeOf("POST", "/api/sessions/s1/handoff-summary"), "none", "post to the summary")
  assertEqual(routeOf("PUT", "/api/sessions/s1/handoff-summary"), "none", "put to the summary")
  assertEqual(routeOf("DELETE", "/api/sessions/s1/handoff-summary"), "none", "delete the summary")
  assertEqual(routeOf("GET", "/api/sessions/s1/handoff-summary/"), "none", "trailing slash on the summary")
  assertEqual(routeOf("GET", "/api/sessions/s1/handoff-summary/x"), "none", "an extra segment after the summary")
  assertEqual(routeOf("GET", "/api/sessions/s1/handoff_summary"), "none", "another spelling")
  assertEqual(routeOf("GET", "/api/sessions/s1/Handoff-Summary"), "none", "case matters")
  assertEqual(routeOf("GET", "/api/sessions//handoff-summary"), "none", "an empty session id")
  assertEqual(routeOf("GET", "/api/sessions/../handoff-summary"), "none", "a dot segment for the id")
  assertEqual(routeOf("GET", "/api/handoff-summary"), "none", "not under a session")
}

test "other routes are never on the list: maintenance, admin, organisations, credentials, vault, freeze, imports, tokens" {
  assertEqual(routeOf("POST", "/api/maintenance/reap"), "none", "maintenance")
  assertEqual(routeOf("POST", "/api/maintenance/drain-graph-ingest"), "none", "maintenance drain")
  assertEqual(routeOf("POST", "/api/admin/freeze"), "none", "freeze")
  assertEqual(routeOf("POST", "/api/admin/unfreeze"), "none", "unfreeze")
  assertEqual(routeOf("GET", "/api/orgs"), "none", "organisations")
  assertEqual(routeOf("GET", "/api/orgs/o1/handoff-tokens"), "none", "listing hand-off tokens")
  assertEqual(routeOf("POST", "/api/orgs/o1/handoff-tokens"), "none", "minting a hand-off token")
  assertEqual(routeOf("DELETE", "/api/orgs/o1/handoff-tokens/t1"), "none", "revoking a hand-off token")
  assertEqual(routeOf("GET", "/api/orgs/o1/github-app"), "none", "the organisation's GitHub App")
  assertEqual(routeOf("GET", "/api/orgs/o1/ingress-key"), "none", "the organisation's ingress key")
  assertEqual(routeOf("GET", "/api/orgs/o1/model-credentials"), "none", "listing the organisation's model keys")
  assertEqual(routeOf("PUT", "/api/orgs/o1/model-credentials/ANTHROPIC_API_KEY"), "none", "storing an organisation model key")
  assertEqual(routeOf("DELETE", "/api/orgs/o1/model-credentials/ANTHROPIC_API_KEY"), "none", "revoking an organisation model key")
  assertEqual(routeOf("POST", "/api/orgs/o1/graph-ingest-token"), "none", "the graph-ingest token")
  assertEqual(routeOf("GET", "/api/credentials"), "none", "credentials")
  assertEqual(routeOf("POST", "/api/credentials"), "none", "storing a credential")
  assertEqual(routeOf("GET", "/api/profiles"), "none", "profiles")
  assertEqual(routeOf("GET", "/api/security-events"), "none", "security events")
  assertEqual(routeOf("GET", "/api/me/github-app"), "none", "the personal GitHub App")
  assertEqual(routeOf("GET", "/api/imports/claude/state"), "none", "an import route")
  assertEqual(routeOf("POST", "/api/imports/tokens"), "none", "import tokens")
  assertEqual(routeOf("GET", "/api/spaces"), "none", "spaces")
  assertEqual(routeOf("GET", "/api/search/messages"), "none", "search")
  assertEqual(routeOf("GET", "/api/health"), "none", "health")
  assertEqual(routeOf("GET", "/"), "none", "root")
  assertEqual(routeOf("GET", ""), "none", "empty")
}

test "spelling tricks do not reach the allowlist: trailing slash, case, dot segments, empty or odd ids, doubled slashes" {
  assertEqual(routeOf("POST", "/api/sessions/"), "none", "trailing slash on create")
  assertEqual(routeOf("GET", "/api/sessions/s1/"), "none", "trailing slash on a session")
  assertEqual(routeOf("GET", "/api/sessions/s1/events/"), "none", "trailing slash on events")
  assertEqual(routeOf("GET", "/API/sessions/s1/events"), "none", "upper-case prefix")
  assertEqual(routeOf("GET", "/api/Sessions/s1/events"), "none", "mixed-case collection")
  assertEqual(routeOf("GET", "/api/sessions/s1/Events"), "none", "mixed-case action")
  assertEqual(routeOf("get", "/api/sessions/s1/events"), "none", "lower-case method")
  assertEqual(routeOf("GET", "/api/sessions//events"), "none", "empty id")
  assertEqual(routeOf("GET", "/api/sessions/../maintenance/reap"), "none", "dot-dot as the id")
  assertEqual(routeOf("GET", "/api/sessions/./events"), "none", "dot as the id")
  assertEqual(routeOf("GET", "/api/sessions/s1/../../orgs"), "none", "dot-dot after the id")
  assertEqual(routeOf("GET", "/api/sessions/s%2e%2e/events"), "none", "an escaped id")
  assertEqual(routeOf("GET", "/api/sessions/s1;x/events"), "none", "a matrix parameter")
  assertEqual(routeOf("GET", "/api/sessions/s 1/events"), "none", "a space in the id")
  assertEqual(routeOf("GET", "//api/sessions/s1/events"), "none", "doubled leading slash")
  assertEqual(routeOf("GET", "/api//sessions/s1/events"), "none", "doubled inner slash")
  assertEqual(routeOf("GET", "api/sessions/s1/events"), "none", "no leading slash")
  var long = ""
  var i = 0
  while i < 65 {
    long = long + "a"
    i = i + 1
  }
  assertEqual(routeOf("GET", "/api/sessions/" + long + "/events"), "none", "a 65-character id")
  assertEqual(routeOf("GET", "/api/sessions/" + long.substring(0, 64) + "/events"), "events", "a 64-character id")
}

test "only creating a session and sending a message start work" {
  assertTrue(startsWork(classifyRoute("POST", "/api/sessions").route), "create")
  assertTrue(startsWork(classifyRoute("POST", "/api/sessions/s1/messages").route), "send")
  assertFalse(startsWork(classifyRoute("GET", "/api/sessions/s1").route), "get")
  assertFalse(startsWork(classifyRoute("GET", "/api/sessions/s1/events").route), "events")
  assertFalse(startsWork(classifyRoute("GET", "/api/sessions/s1/credential-grants").route), "grants")
  assertFalse(startsWork(classifyRoute("GET", "/api/sessions/s1/handoff-summary").route), "the summary only reads")
  assertFalse(startsWork(classifyRoute("GET", "/api/sessions/s1/ledger").route), "ledger")
  assertFalse(startsWork(classifyRoute("GET", "/api/sessions/s1/ledger/entries/e1").route), "ledger entry")
  assertFalse(startsWork(classifyRoute("DELETE", "/api/sessions/s1").route), "none")
  assertFalse(isAllowedRoute(classifyRoute("DELETE", "/api/sessions/s1").route), "none is not allowed")
  assertTrue(isAllowedRoute(classifyRoute("GET", "/api/sessions/s1").route), "get is allowed")
}

// ─── The audit vocabulary ────────────────────────────────────────────────────
test "the hand-off token has its own audit mechanism and actions" {
  assertEqual(mechanismName(MechHandoffToken), "handoff_token", "mechanism")
  assertEqual(actionName(ActHandoffTokenCreate), "handoff_token_create", "create")
  assertEqual(actionName(ActHandoffTokenRevoke), "handoff_token_revoke", "revoke")
  var found = 0
  for a in allActions() {
    if a == ActHandoffTokenCreate or a == ActHandoffTokenRevoke {
      found = found + 1
    }
  }
  assertEqualInt(found, 2, "both are in allActions")
  assertFalse(mechanismName(MechHandoffToken) == mechanismName(MechImportToken), "not the import mechanism")
}

// ─── The mint request ────────────────────────────────────────────────────────
test "patchMissingTtlDays adds ttlDays to an object that lacks it and leaves everything else alone" {
  assertEqual(patchMissingTtlDays("{\"label\":\"x\"}"), "{\"label\":\"x\",\"ttlDays\":0}", "added")
  assertEqual(patchMissingTtlDays("{\"label\":\"x\",\"ttlDays\":7}"), "{\"label\":\"x\",\"ttlDays\":7}", "present: unchanged")
  assertEqual(patchMissingTtlDays("{}"), "{\"ttlDays\":0}", "an empty object")
  assertEqual(patchMissingTtlDays("not json"), "not json", "not JSON")
  assertEqual(patchMissingTtlDays("[1]"), "[1]", "an array")
  assertEqual(patchMissingTtlDays("null"), "null", "null")
  match CreateHandoffTokenRequest.fromJson(patchMissingUseOrgModelCredentials(patchMissingTtlDays("{\"label\":\"rangefinder\"}"))) {
    case Ok(r) -> {
      assertEqual(r.label, "rangefinder", "label decoded")
      assertEqualInt(r.ttlDays, 0, "the default lifetime")
      assertTrue(not r.useOrgModelCredentials, "the opt-in defaults to false")
    }
    case Err(_) -> assertTrue(false, "the patched body must decode")
  }
}

test "patchMissingUseOrgModelCredentials adds the flag as false to an object that lacks it and leaves everything else alone" {
  assertEqual(patchMissingUseOrgModelCredentials("{\"label\":\"x\"}"), "{\"label\":\"x\",\"useOrgModelCredentials\":false}", "added")
  assertEqual(
    patchMissingUseOrgModelCredentials("{\"label\":\"x\",\"useOrgModelCredentials\":true}"),
    "{\"label\":\"x\",\"useOrgModelCredentials\":true}", "present: unchanged"
  )
  assertEqual(patchMissingUseOrgModelCredentials("{}"), "{\"useOrgModelCredentials\":false}", "an empty object")
  assertEqual(patchMissingUseOrgModelCredentials("not json"), "not json", "not JSON")
  assertEqual(patchMissingUseOrgModelCredentials("[1]"), "[1]", "an array")
  match CreateHandoffTokenRequest.fromJson(
    patchMissingUseOrgModelCredentials(patchMissingTtlDays("{\"label\":\"rf\",\"useOrgModelCredentials\":true}"))
  ) {
    case Ok(r) -> assertTrue(r.useOrgModelCredentials, "an explicit opt-in decodes as true")
    case Err(_) -> assertTrue(false, "the body must decode")
  }
  // A flag that is not a boolean does not decode: a 400 at the route, never a silent false.
  match CreateHandoffTokenRequest.fromJson(
    patchMissingUseOrgModelCredentials(patchMissingTtlDays("{\"label\":\"rf\",\"useOrgModelCredentials\":\"yes\"}"))
  ) {
    case Ok(_) -> assertTrue(false, "a non-boolean flag must not decode")
    case Err(_) -> assertTrue(true, "refused")
  }
}
