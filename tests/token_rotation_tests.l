@test_module
package CloudAgents.TokenRotationTests

import Std.Core
import Std.Testing
import CloudAgents.Auth
import CloudAgents.OAuth

val opNew = "operator-new-token-value"

val opOld = "operator-old-token-value"

val maintNew = "maintenance-new-0123456789abcdef0123456789"

val maintOld = "maintenance-old-0123456789abcdef0123456789"

func allowed(o: in AuthOutcome): Bool {
  return match o { case Allowed(_) -> true; case Denied(_) -> false }
}

test "matchGeneration names which configured value matched, and never matches an empty one" {
  assertEqualInt(matchGeneration(opNew, opNew, opOld), generationCurrent(), "current")
  assertEqualInt(matchGeneration(opOld, opNew, opOld), generationPrevious(), "previous")
  assertEqualInt(matchGeneration("other", opNew, opOld), generationNone(), "neither")
  assertEqualInt(matchGeneration("", opNew, opOld), generationNone(), "empty candidate")
  assertEqualInt(matchGeneration("", "", ""), generationNone(), "empty candidate against empty config")
  assertEqualInt(matchGeneration(opOld, opNew, ""), generationNone(), "no previous configured")
  assertEqualInt(matchGeneration(opNew, "", opOld), generationNone(), "no current configured")
  assertEqualInt(matchGeneration(opNew + "x", opNew, opOld), generationNone(), "longer candidate")
  assertEqualInt(matchGeneration("operator-new", opNew, opOld), generationNone(), "prefix of current")
}

test "a previous value equal to the current one is the current one" {
  assertEqualInt(matchGeneration(opNew, opNew, opNew), generationCurrent(), "equal values: current wins")
  assertEqual(effectiveOperatorPrevious(opNew, opNew), "", "equal previous is dropped")
  assertEqual(effectiveOperatorPrevious("", opOld), "", "previous without a current is dropped")
  assertEqual(effectiveOperatorPrevious(opNew, ""), "", "empty previous")
  assertEqual(effectiveOperatorPrevious(opNew, opOld), opOld, "a distinct previous is kept")
}

test "generation labels" {
  assertEqual(generationActorSuffix(generationCurrent()), "", "current: actor unchanged")
  assertEqual(generationActorSuffix(generationPrevious()), ":previous", "previous is labelled")
  assertEqual(generationActorSuffix(generationNone()), "", "none")
}

test "operator token: current and previous both authenticate, a retired one does not" {
  assertTrue(allowed(authorizeRotating("Bearer " + opNew, opNew, opOld, false)), "current accepted")
  assertTrue(allowed(authorizeRotating("Bearer " + opOld, opNew, opOld, false)), "previous accepted")
  assertFalse(allowed(authorizeRotating("Bearer " + opOld, opNew, "", false)), "previous dropped: old token refused")
  assertFalse(allowed(authorizeRotating("Bearer nope", opNew, opOld, false)), "unknown refused")
  assertFalse(allowed(authorizeRotating("", opNew, opOld, false)), "no header refused")
}

test "a previous value never opens an unconfigured deployment" {
  assertFalse(allowed(authorizeRotating("Bearer " + opOld, "", opOld, false)), "no current: refused, previous is not a token")
  assertFalse(allowed(authorizeSecretRotating("Bearer " + opOld, "", opOld)), "secret routes too")
  assertTrue(allowed(authorizeSecretRotating("Bearer " + opOld, opNew, opOld)), "secret route accepts the previous with a current")
  assertTrue(allowed(authorizeRotating("", "", opOld, true)), "open mode is the explicit opt-in, unchanged")
}

test "enforceRotating applies the secret-route rule to the previous value too" {
  assertTrue(allowed(enforceRotating("/api/sessions", "Bearer " + opOld, opNew, opOld, false)), "ordinary route, previous")
  assertTrue(allowed(enforceRotating("/api/credentials", "Bearer " + opOld, opNew, opOld, false)), "secret route, previous")
  assertFalse(allowed(enforceRotating("/api/credentials", "", "", opOld, true)), "secret routes never open")
}

test "the operator previous value works through the full request decision, current and previous" {
  assertTrue(allowed(authenticateRequestRotating("/api/sessions", "Bearer " + opNew, opNew, opOld, false, false)), "current, no oauth")
  assertTrue(allowed(authenticateRequestRotating("/api/sessions", "Bearer " + opOld, opNew, opOld, false, false)), "previous, no oauth")
  assertFalse(allowed(authenticateRequestRotating("/api/sessions", "Bearer " + opOld, opNew, "", false, false)), "retired, no oauth")
  assertTrue(allowed(authenticateRequestRotating("/api/sessions", "Bearer " + opOld, opNew, opOld, true, false)), "previous, oauth on: never sent to GitHub")
  assertFalse(allowed(authenticateRequestRotating("/api/sessions", "", opNew, opOld, true, false)), "oauth on, no bearer: refused")
  assertTrue(allowed(authenticateRequestWith("/api/sessions", "Bearer " + opNew, opNew, false, false)), "the old signature still works")
}

test "maintenance token: previous value rules" {
  assertTrue(maintenancePreviousUsable(maintNew, maintOld, opNew, opOld), "distinct, long, different from the operator values")
  assertFalse(maintenancePreviousUsable(maintNew, "", opNew, opOld), "empty")
  assertFalse(maintenancePreviousUsable(maintNew, "short", opNew, opOld), "below the 32 character floor")
  assertFalse(maintenancePreviousUsable(maintNew, maintNew, opNew, opOld), "equal to the current maintenance token")
  assertFalse(maintenancePreviousUsable(maintNew, opNew, opNew, opOld), "equal to the operator token")
  assertFalse(maintenancePreviousUsable("", maintOld, opNew, opOld), "no current maintenance token")
  assertFalse(maintenancePreviousUsable("short", maintOld, opNew, opOld), "current maintenance token unusable")
  val long = "operator-old-token-value-0123456789abcdef0123456789"
  assertFalse(maintenancePreviousUsable(maintNew, long, opNew, long), "equal to the previous operator value")
  assertFalse(maintenancePreviousUsable(long, maintOld, opNew, long), "current maintenance equals the previous operator value")
}

test "maintenance routes accept the previous maintenance value and the label says which" {
  assertEqual(maintenanceMatchLabel(maintNew, maintNew, maintOld, opNew, "", ""), "maintenance", "current")
  assertEqual(maintenanceMatchLabel(maintOld, maintNew, maintOld, opNew, "", ""), "maintenance:previous", "previous")
  assertEqual(maintenanceMatchLabel("nope", maintNew, maintOld, opNew, "", ""), "", "unknown")
  assertEqual(maintenanceMatchLabel(maintOld, maintNew, "", opNew, "", ""), "", "previous not configured")
  assertEqual(maintenanceMatchLabel(maintOld, maintNew, "short", opNew, "", ""), "", "an unusable previous is ignored")
  assertTrue(allowed(authorizeMaintenanceRotating("Bearer " + maintOld, maintNew, maintOld, opNew, "", "")), "previous accepted")
  assertTrue(allowed(authorizeMaintenanceRotating("Bearer " + maintNew, maintNew, maintOld, opNew, "", "")), "current accepted")
  assertFalse(allowed(authorizeMaintenanceRotating("Bearer " + maintOld, maintNew, "", opNew, "", "")), "retired refused")
}

test "the operator token on maintenance routes: its previous value follows the same setting" {
  // A maintenance token is configured and the operator token is not allowed there (the default).
  assertEqual(maintenanceMatchLabel(opNew, maintNew, "", opNew, opOld, ""), "", "operator current refused")
  assertEqual(maintenanceMatchLabel(opOld, maintNew, "", opNew, opOld, ""), "", "operator previous refused too: never wider")
  // Explicitly allowed.
  assertEqual(maintenanceMatchLabel(opNew, maintNew, "", opNew, opOld, "1"), "operator", "allowed: current")
  assertEqual(maintenanceMatchLabel(opOld, maintNew, "", opNew, opOld, "1"), "operator:previous", "allowed: previous")
  // Legacy single-token deployment (no maintenance token): the operator token works, and so does its previous.
  assertEqual(maintenanceMatchLabel(opOld, "", "", opNew, opOld, ""), "operator:previous", "legacy: previous")
  assertFalse(allowed(authorizeMaintenanceRotating("Bearer " + opOld, maintNew, "", opNew, opOld, "")), "decision agrees")
}

test "the previous maintenance value is no operator token, and is not accepted off the maintenance routes" {
  // On an ordinary route the maintenance values are just unknown bearers.
  assertFalse(allowed(authorizeRotating("Bearer " + maintOld, opNew, opOld, false)), "ordinary route: previous maintenance refused")
  assertFalse(allowed(authorizeRotating("Bearer " + maintNew, opNew, opOld, false)), "ordinary route: current maintenance refused")
}

test "startup banners say what is honoured and never print a value" {
  assertEqualInt(rotationBannerLines(opNew, "", maintNew, "").length.toInt(), 0, "nothing configured: silent")
  val lines = rotationBannerLines(opNew, opOld, maintNew, maintOld)
  assertEqualInt(lines.length.toInt(), 2, "two honoured previous values")
  assertFalse(lines[0].contains(opOld) or lines[0].contains(opNew), "operator line has no value")
  assertFalse(lines[1].contains(maintOld) or lines[1].contains(maintNew), "maintenance line has no value")
  val bad = rotationBannerLines(opNew, opNew, maintNew, "short")
  assertEqualInt(bad.length.toInt(), 2, "two ignored values")
  assertTrue(bad[0].startsWith("WARNING"), "an ignored operator previous warns")
  assertTrue(bad[1].startsWith("WARNING"), "an ignored maintenance previous warns")
}

test "the import token lifetime setting: 1 to 365 days, anything else is the default 30" {
  assertEqualInt(importTokenTtlDays(""), 30, "unset")
  assertEqualInt(importTokenTtlDays("  "), 30, "blank")
  assertEqualInt(importTokenTtlDays("1"), 1, "one day")
  assertEqualInt(importTokenTtlDays("90"), 90, "ninety")
  assertEqualInt(importTokenTtlDays(" 7 "), 7, "trimmed")
  assertEqualInt(importTokenTtlDays("365"), 365, "the cap")
  assertEqualInt(importTokenTtlDays("366"), 30, "over the cap is the default, never a longer lifetime")
  assertEqualInt(importTokenTtlDays("99999"), 30, "five digits")
  assertEqualInt(importTokenTtlDays("0"), 30, "zero would mean no expiry: default")
  assertEqualInt(importTokenTtlDays("-1"), 30, "negative")
  assertEqualInt(importTokenTtlDays("30d"), 30, "suffix")
  assertEqualInt(importTokenTtlDays("1e3"), 30, "exponent")
  assertEqualInt(importTokenTtlDays("forever"), 30, "words")
  assertEqualInt(importTokenTtlDays("7.5"), 30, "decimals")
}
