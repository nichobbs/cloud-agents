@test_module
package CloudAgents.AuditTests

import Std.Core
import Std.Testing
import CloudAgents.Audit

func containsText(haystack: in String, needle: in String): Bool {
  return haystack.contains(needle)
}

func hostileEvent(): SecurityEvent {
  return newEvent(
    "org\r\nINJECT",
    "bob\"\nAUDIT security_event action=\"freeze\"",
    ActAuthFailure,
    "credential:NAME\r\nextra=1 \\ \"q\"",
    OutFailure,
    RsInvalid,
    MechGitHubOAuth,
    "1.2.3.4\r\n, evil=\"x\" 5.6.7.8",
    "agent\u{0000}/1.0 key=\"v\"\n"
  )
}

// ─── The action set ──────────────────────────────────────────────────────────
test "the action set is closed, named uniquely and round-trips through parseAction" {
  val all = allActions()
  assertEqualInt(all.length.toInt(), 41, "every action is listed (update this count with the set)")
  var i = 0
  while i < all.length.toInt() {
    val name = actionName(all[i])
    assertTrue(name.length.toInt() > 0, "an action has a name")
    var j = i + 1
    while j < all.length.toInt() {
      assertFalse(name == actionName(all[j]), "action names are unique: " + name)
      j = j + 1
    }
    match parseAction(name) {
      case Some(a) -> assertEqual(actionName(a), name, "round trip of " + name)
      case None -> assertTrue(false, "parseAction must accept " + name)
    }
    i = i + 1
  }
  match parseAction("drop_table") {
    case Some(_) -> assertTrue(false, "an unknown action must not parse")
    case None -> assertTrue(true, "unknown action rejected")
  }
  match parseAction("") {
    case Some(_) -> assertTrue(false, "the empty action must not parse")
    case None -> assertTrue(true, "empty action rejected")
  }
  match parseAction("AUTH_SUCCESS") {
    case Some(_) -> assertTrue(false, "action names are case sensitive")
    case None -> assertTrue(true, "case sensitive")
  }
}

test "secret_detected is a named, parseable, non-reserved action" {
  assertEqual(actionName(ActSecretDetected), "secret_detected", "name")
  match parseAction("secret_detected") {
    case Some(a) -> assertEqual(actionName(a), "secret_detected", "parses back")
    case None -> assertTrue(false, "secret_detected must parse")
  }
  assertFalse(isReservedAction(ActSecretDetected), "it is written by the capture path")
}

test "no action is reserved now that the kill switch writes freeze and unfreeze" {
  assertFalse(isReservedAction(ActFreeze), "freeze is written by the kill switch")
  assertFalse(isReservedAction(ActUnfreeze), "unfreeze is written by the kill switch")
  assertEqual(actionName(ActFreeze), "freeze", "freeze name")
  assertEqual(actionName(ActUnfreeze), "unfreeze", "unfreeze name")
  assertFalse(isReservedAction(ActAuthSuccess), "auth_success is written today")
  assertFalse(isReservedAction(ActSecretDelivery), "secret_delivery is written today")
}

test "outcomes, reasons and mechanisms have fixed names" {
  assertEqual(outcomeName(OutSuccess), "success", "success")
  assertEqual(outcomeName(OutFailure), "failure", "failure")
  assertEqual(reasonName(RsMissing), "missing", "missing")
  assertEqual(reasonName(RsMalformed), "malformed", "malformed")
  assertEqual(reasonName(RsInvalid), "invalid", "invalid")
  assertEqual(reasonName(RsNotAllowed), "not_allowed", "not_allowed")
  assertEqual(reasonName(RsThrottled), "throttled", "throttled")
  assertEqual(reasonName(RsFrozen), "frozen", "frozen")
  assertEqual(reasonName(RsMinterInactive), "minter_inactive", "a hand-off token whose minter left")
  assertEqual(reasonName(RsExpired), "expired", "a run model token past its expiry")
  assertEqual(reasonName(RsRevoked), "revoked", "a revoked run model token")
  assertEqual(reasonName(RsNoModelCredential), "no_model_credential", "no stored organisation key")
  assertEqual(reasonName(RsModelCredentialUnreadable), "model_credential_unreadable", "a stored key that cannot be decrypted")
  assertEqual(actionName(ActModelProxyFirstUse), "model_proxy_first_use", "model_proxy_first_use")
  assertEqual(actionName(ActModelProxyRefused), "model_proxy_refused", "model_proxy_refused")
  assertEqual(mechanismName(MechModelProxyToken), "model_proxy_token", "the run model token mechanism")
  assertEqual(mechanismName(parseMechanism("model_proxy_token")), "model_proxy_token", "model_proxy_token parses back")
  assertEqual(actionName(ActAuthThrottled), "auth_throttled", "auth_throttled")
  assertEqual(reasonName(RsNone), "", "no reason")
  assertEqual(mechanismName(parseMechanism("operator_token")), "operator_token", "operator_token")
  assertEqual(mechanismName(parseMechanism("github_oauth")), "github_oauth", "github_oauth")
  assertEqual(mechanismName(parseMechanism("import_token")), "import_token", "import_token")
  assertEqual(mechanismName(parseMechanism("handoff_token")), "handoff_token", "handoff_token")
  assertEqual(actionName(ActHandoffTokenCreate), "handoff_token_create", "handoff_token_create")
  assertEqual(actionName(ActHandoffTokenRevoke), "handoff_token_revoke", "handoff_token_revoke")
  assertEqual(mechanismName(parseMechanism("maintenance_token")), "maintenance_token", "maintenance_token")
  assertEqual(mechanismName(parseMechanism("callback_token")), "callback_token", "callback_token")
  assertEqual(mechanismName(parseMechanism("open_mode")), "open_mode", "open_mode")
  assertEqual(mechanismName(parseMechanism("anything else")), "", "unknown mechanism is none")
  match parseOutcome("other") {
    case Some(_) -> assertTrue(false, "unknown outcome must not parse")
    case None -> assertTrue(true, "unknown outcome rejected")
  }
}

// ─── Sanitising ──────────────────────────────────────────────────────────────
test "sanitize keeps printable ASCII and replaces everything else" {
  assertEqual(sanitize("abc XYZ-09_./:", 100), "abc XYZ-09_./:", "plain text is untouched")
  assertEqual(sanitize("a\r\nb", 100), "a__b", "CR and LF are replaced")
  assertEqual(sanitize("a\tb", 100), "a_b", "tab replaced")
  assertEqual(sanitize("a\u{0000}b", 100), "a_b", "NUL replaced")
  assertEqual(sanitize("a\u{007F}b", 100), "a_b", "DEL replaced")
  assertEqual(sanitize("café", 100), "caf_", "non-ASCII replaced")
  assertEqual(sanitize("a b c", 100), "a_b_c", "Unicode line separators replaced")
}

test "sanitize drops the characters the key=value line form depends on" {
  assertEqual(sanitize("a\"b", 100), "a_b", "double quote replaced")
  assertEqual(sanitize("a\\b", 100), "a_b", "backslash replaced")
  assertEqual(sanitize("a=b", 100), "a_b", "equals replaced")
  assertEqual(sanitize("x=\"y\" z=1", 100), "x__y_ z_1", "a forged field cannot survive")
}

test "sanitize caps the length before trimming and trims the result" {
  assertEqual(sanitize("abcdef", 3), "abc", "cut to the cap")
  assertEqual(sanitize("  ab  ", 100), "ab", "surrounding spaces trimmed")
  assertEqual(sanitize("", 10), "", "empty stays empty")
  assertEqual(sanitize("abc", 0), "", "a zero cap yields nothing")
  var long = ""
  var i = 0
  while i < 5000 {
    long = long + "x"
    i = i + 1
  }
  assertEqualInt(sanitize(long, 120).length.toInt(), 120, "a long header is cut to the cap")
}

test "sanitize survives a surrogate pair" {
  val s = "a\u{1F600}b"
  assertEqual(sanitize(s, 100), "a__b", "each UTF-16 half becomes an underscore, no crash")
}

test "sourceFromForwarded records the header as given, sanitised and capped" {
  assertEqual(sourceFromForwarded("203.0.113.9"), "203.0.113.9", "a plain address")
  assertEqual(sourceFromForwarded("203.0.113.9, 10.0.0.2"), "203.0.113.9, 10.0.0.2", "a chain is kept whole")
  assertEqual(sourceFromForwarded(""), "", "absent stays empty")
  assertEqual(sourceFromForwarded("1.2.3.4\r\nX-Evil: y"), "1.2.3.4__X-Evil: y", "CR/LF cannot split")
}

test "sourceFromForwarded keeps the proxy-appended tail of an over-long header, not its front (#1415)" {
  var pad = ""
  var i = 0
  while i < 30 {
    pad = pad + "9.9.9.9, "
    i = i + 1
  }
  val kept = sourceFromForwarded(pad + "203.0.113.7")
  assertTrue(kept.length.toInt() <= maxSourceLen, "still capped")
  assertTrue(kept.endsWith("9.9.9.9, 203.0.113.7"), "the right-hand (trusted-proxy) entries survive padding: " + kept)
  assertEqual(sourceFromForwarded("203.0.113.7"), "203.0.113.7", "a short header is unchanged")
}

// ─── Event shaping and the log line ──────────────────────────────────────────
test "newEvent sanitises every free-form field and defaults the actor" {
  val e = hostileEvent()
  assertFalse(containsText(e.tenantId, "\r") or containsText(e.tenantId, "\n"), "tenant clean")
  assertFalse(containsText(e.actor, "\"") or containsText(e.actor, "\n") or containsText(e.actor, "="), "actor clean")
  assertFalse(containsText(e.target, "\r") or containsText(e.target, "=") or containsText(e.target, "\\"), "target clean")
  assertFalse(containsText(e.source, "\n") or containsText(e.source, "=") or containsText(e.source, "\""), "source clean")
  assertFalse(containsText(e.userAgent, "\n") or containsText(e.userAgent, "=") or containsText(e.userAgent, "\""), "user agent clean")
  val anon = newEvent("", "", ActAuthFailure, "", OutFailure, RsMissing, MechNone, "", "")
  assertEqual(anon.actor, "anonymous", "an empty actor is anonymous")
}

test "the log line is one line and a hostile value cannot add a field" {
  val line = eventLine(hostileEvent(), "stored")
  assertFalse(containsText(line, "\n") or containsText(line, "\r"), "one line")
  // Every quote in the line is one the formatter put there: 10 key="value" pairs.
  var quotes = 0
  var i = 0
  while i < line.length.toInt() {
    if line.codeUnitAt(i) == 34 {
      quotes = quotes + 1
    }
    i = i + 1
  }
  assertEqualInt(quotes, 20, "ten quoted values, two quotes each, none injected")
  assertTrue(line.startsWith("AUDIT security_event action=\"auth_failure\" outcome=\"failure\" reason=\"invalid\""), "fixed prefix")
  assertFalse(containsText(line, "action=\"freeze\""), "the injected action text did not survive")
}

test "the log line carries the store outcome and never a secret-shaped field" {
  val e = newEvent("t1", "alice", ActCredentialCreate, "credential:GITHUB_TOKEN", OutSuccess, RsNone, MechGitHubOAuth, "9.9.9.9", "curl/8")
  val line = eventLine(e, "rate_capped")
  assertTrue(containsText(line, "store=\"rate_capped\""), "store outcome")
  assertTrue(containsText(line, "target=\"credential:GITHUB_TOKEN\""), "the credential NAME is recorded")
  assertTrue(containsText(line, "source_xff_unverified=\"9.9.9.9\""), "the source field says it is unverified")
  assertFalse(containsText(line, "Authorization"), "no header name")
  assertFalse(containsText(line, "Bearer"), "no bearer")
}

// ─── Cap logic ───────────────────────────────────────────────────────────────
test "the failure cap admits below the limit and refuses at it" {
  assertTrue(capAdmits(0, 600), "empty minute")
  assertTrue(capAdmits(599, 600), "one below")
  assertFalse(capAdmits(600, 600), "at the cap")
  assertFalse(capAdmits(5000, 600), "over the cap")
  assertEqualInt(failureEventsPerMinute(), 600, "the documented default")
  assertEqualInt(failureEventsPerSourcePerMinute(), 60, "the documented per-source default")
  assertTrue(failureEventsPerSourcePerMinute() < failureEventsPerMinute(), "one source is a fraction of the global budget")
}

test "failures and successes are charged to separate budgets" {
  val ok = newEvent("", "a", ActAuthSuccess, "", OutSuccess, RsNone, MechGitHubOAuth, "", "")
  val bad = newEvent("", "a", ActAuthFailure, "", OutFailure, RsInvalid, MechGitHubOAuth, "", "")
  assertEqual(budgetName(ok), "success", "success budget")
  assertEqual(budgetName(bad), "failure", "failure budget")
  assertEqualInt(successEventsPerMinute(), 600, "the documented success default")
}

// ─── Success de-duplication and classification ──────────────────────────────
test "the success de-duplication key is mechanism, actor and tenant, never the source" {
  val a = newEvent("t", "alice", ActAuthSuccess, "", OutSuccess, RsNone, MechGitHubOAuth, "1.1.1.1", "ua1")
  val otherSource = newEvent("t", "alice", ActAuthSuccess, "", OutSuccess, RsNone, MechGitHubOAuth, "2.2.2.2", "ua1")
  val otherUa = newEvent("t", "alice", ActAuthSuccess, "", OutSuccess, RsNone, MechGitHubOAuth, "1.1.1.1", "ua2")
  val otherActor = newEvent("t", "bob", ActAuthSuccess, "", OutSuccess, RsNone, MechGitHubOAuth, "1.1.1.1", "ua1")
  val otherTenant = newEvent("t2", "alice", ActAuthSuccess, "", OutSuccess, RsNone, MechGitHubOAuth, "1.1.1.1", "ua1")
  val otherMech = newEvent("t", "alice", ActAuthSuccess, "", OutSuccess, RsNone, MechImportToken, "1.1.1.1", "ua1")
  assertEqual(successDedupeKey(a), successDedupeKey(otherSource), "a spoofed source does not make a new key")
  assertEqual(successDedupeKey(a), successDedupeKey(otherUa), "the user agent does not split the key")
  assertFalse(successDedupeKey(a) == successDedupeKey(otherActor), "a new actor is a new key")
  assertFalse(successDedupeKey(a) == successDedupeKey(otherTenant), "a new tenant is a new key")
  assertFalse(successDedupeKey(a) == successDedupeKey(otherMech), "a new mechanism is a new key")
  assertEqualInt(successDedupeMaxKeys(), 4096, "the bound on held keys")
}

test "attemptedMechanism judges only the shape of what was presented" {
  assertEqual(mechanismName(attemptedMechanism(true, "x", "cai_", true)), "maintenance_token", "maintenance route")
  assertEqual(mechanismName(attemptedMechanism(false, "cai_abc", "cai_", true)), "import_token", "import prefix")
  assertEqual(mechanismName(attemptedMechanism(false, "ghp_abc", "cai_", true)), "github_oauth", "oauth on")
  assertEqual(mechanismName(attemptedMechanism(false, "abc", "cai_", false)), "operator_token", "oauth off")
  assertEqual(mechanismName(attemptedMechanism(false, "", "cai_", true)), "", "no bearer")
}

test "successMechanism tells the operator token from open mode and OAuth" {
  assertEqual(mechanismName(successMechanism("gh-1", "default", false)), "github_oauth", "a user identity is oauth")
  assertEqual(mechanismName(successMechanism("default", "default", true)), "operator_token", "operator with a matching bearer")
  assertEqual(mechanismName(successMechanism("default", "default", false)), "open_mode", "operator without one is open mode")
}

test "a missing bearer is missing or malformed depending on the header" {
  assertEqual(reasonName(reasonForNoBearer(false)), "missing", "no header")
  assertEqual(reasonName(reasonForNoBearer(true)), "malformed", "a header without a bearer")
}

// ─── Paging and detection parameters ─────────────────────────────────────────
test "clampLimit defaults, floors and caps" {
  assertEqualInt(clampLimit(0), 50, "zero is the default")
  assertEqualInt(clampLimit(-3), 50, "negative is the default")
  assertEqualInt(clampLimit(7), 7, "in range")
  assertEqualInt(clampLimit(200), 200, "the maximum")
  assertEqualInt(clampLimit(5000), 200, "capped")
}

test "detection parameters have documented defaults and hard ranges" {
  val d = defaultDetectionParams()
  assertEqualInt(d.lookbackHours, 720, "lookback")
  assertEqualInt(d.windowHours, 24, "window")
  assertEqualInt(d.minPriorSources, 1, "prior sources")
  assertEqualInt(d.burstThreshold, 10, "burst threshold")
  assertEqualInt(d.burstMinutes, 5, "burst minutes")
  assertEqualInt(d.horizonHours, 24, "horizon")
  val wild = clampDetectionParams(
    DetectionParams(lookbackHours = -1, windowHours = 999999, minPriorSources = -5, burstThreshold = 0, burstMinutes = 99999, horizonHours = 0)
  )
  assertEqualInt(wild.lookbackHours, 1, "lookback floor")
  assertEqualInt(wild.windowHours, 720, "window cap")
  assertEqualInt(clampDetectionParams(DetectionParams(lookbackHours = 99999, windowHours = 24, minPriorSources = 1, burstThreshold = 10, burstMinutes = 5, horizonHours = 24)).lookbackHours, 720, "lookback cap bounds the query")
  assertEqualInt(wild.minPriorSources, 0, "prior floor")
  assertEqualInt(wild.burstThreshold, 1, "threshold floor")
  assertEqualInt(wild.burstMinutes, 1440, "minutes cap")
  assertEqualInt(wild.horizonHours, 1, "horizon floor")
}

// ─── Retention window ────────────────────────────────────────────────────────
test "the retention window is opt-in, can be switched off, and an invalid value deletes nothing" {
  assertEqualInt(retentionDaysFrom(""), 0, "unset is off: pruning is opt-in")
  assertEqualInt(retentionDaysFrom("  "), 0, "blank is unset, so off")
  assertEqualInt(retentionDaysFrom("90"), 90, "a number of days")
  assertEqualInt(retentionDaysFrom(" 365 "), 365, "surrounding space is ignored")
  assertEqualInt(retentionDaysFrom("30"), 30, "the floor itself is allowed")
  assertEqualInt(retentionDaysFrom("0"), 0, "0 is the explicit opt-out")
  assertEqualInt(retentionDaysFrom("29"), 0, "below the floor is invalid, not clamped up")
  assertEqualInt(retentionDaysFrom("-90"), 0, "a sign is invalid")
  assertEqualInt(retentionDaysFrom("90d"), 0, "text is invalid")
  assertEqualInt(retentionDaysFrom("1.5"), 0, "a decimal is invalid")
  assertEqualInt(retentionDaysFrom("999999999999"), 0, "an absurd number is invalid")
  assertEqualInt(minRetentionDays(), 30, "the floor matches the database function")
}
