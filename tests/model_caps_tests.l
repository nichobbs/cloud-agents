//! The pure rules of the caps on runs that use an organisation's model key (CloudAgents.ModelCaps,
//! docs/org-model-credentials.md sections 2.7 and 2.11.8): the three settings parsers (defaults, bounds, invalid
//! means default), the boundary arithmetic the start path and the proxy share (199/200/201), the verdict of the
//! two run caps and its refusal messages. Offline: no database.
@test_module
package CloudAgents.ModelCapsTests

import Std.Core
import Std.Testing
import CloudAgents.ModelCaps

test "the documented defaults, ceilings and window" {
  assertEqualInt(defaultRunsPerTokenPerDay(), 200, "per token")
  assertEqualInt(runsPerTokenPerDayCeiling(), 5000, "per token ceiling")
  assertEqualInt(defaultRunsPerOrgPerDay(), 500, "per organisation")
  assertEqualInt(runsPerOrgPerDayCeiling(), 20000, "per organisation ceiling")
  assertEqualInt(defaultRequestsPerRun(), 1000, "per run")
  assertEqualInt(requestsPerRunCeiling(), 100000, "per run ceiling")
  assertEqualInt(windowHours(), 24, "the window")
  assertEqual(runsPerTokenVar, "CLOUDAGENTS_HANDOFF_MAX_RUNS_PER_TOKEN_PER_DAY", "token variable")
  assertEqual(runsPerOrgVar, "CLOUDAGENTS_ORG_MODEL_MAX_RUNS_PER_ORG_PER_DAY", "organisation variable")
  assertEqual(requestsPerRunVar, "CLOUDAGENTS_MODEL_PROXY_MAX_REQUESTS_PER_RUN", "request variable")
}

test "runsPerTokenPerDayFrom: unset, malformed or out of range is the default, never a larger cap" {
  assertEqualInt(runsPerTokenPerDayFrom(""), 200, "unset")
  assertEqualInt(runsPerTokenPerDayFrom("   "), 200, "blank")
  assertEqualInt(runsPerTokenPerDayFrom("1"), 1, "the floor")
  assertEqualInt(runsPerTokenPerDayFrom(" 250 "), 250, "trimmed")
  assertEqualInt(runsPerTokenPerDayFrom("5000"), 5000, "the ceiling")
  assertEqualInt(runsPerTokenPerDayFrom("5001"), 200, "over the ceiling")
  assertEqualInt(runsPerTokenPerDayFrom("99999999"), 200, "far too long")
  assertEqualInt(runsPerTokenPerDayFrom("0"), 200, "zero")
  assertEqualInt(runsPerTokenPerDayFrom("-5"), 200, "negative")
  assertEqualInt(runsPerTokenPerDayFrom("+5"), 200, "signed")
  assertEqualInt(runsPerTokenPerDayFrom("ten"), 200, "words")
  assertEqualInt(runsPerTokenPerDayFrom("5.5"), 200, "fraction")
  assertEqualInt(runsPerTokenPerDayFrom("1e3"), 200, "exponent")
  assertEqualInt(runsPerTokenPerDayFrom("1 000"), 200, "inner space")
  assertEqualInt(runsPerTokenPerDayFrom("0042"), 42, "leading zeros are still a whole number")
}

test "runsPerOrgPerDayFrom: 1 to 20000, else 500" {
  assertEqualInt(runsPerOrgPerDayFrom(""), 500, "unset")
  assertEqualInt(runsPerOrgPerDayFrom("1"), 1, "the floor")
  assertEqualInt(runsPerOrgPerDayFrom("750"), 750, "a value")
  assertEqualInt(runsPerOrgPerDayFrom("20000"), 20000, "the ceiling")
  assertEqualInt(runsPerOrgPerDayFrom("20001"), 500, "over the ceiling")
  assertEqualInt(runsPerOrgPerDayFrom("0"), 500, "zero")
  assertEqualInt(runsPerOrgPerDayFrom("-1"), 500, "negative")
  assertEqualInt(runsPerOrgPerDayFrom("lots"), 500, "words")
}

test "requestsPerRunFrom: 1 to 100000, else 1000" {
  assertEqualInt(requestsPerRunFrom(""), 1000, "unset")
  assertEqualInt(requestsPerRunFrom("1"), 1, "the floor")
  assertEqualInt(requestsPerRunFrom("2500"), 2500, "a value")
  assertEqualInt(requestsPerRunFrom("100000"), 100000, "the ceiling")
  assertEqualInt(requestsPerRunFrom("100001"), 1000, "over the ceiling")
  assertEqualInt(requestsPerRunFrom("0"), 1000, "zero")
  assertEqualInt(requestsPerRunFrom("-1"), 1000, "negative")
  assertEqualInt(requestsPerRunFrom("1k"), 1000, "suffix")
}

test "capState and capReached at the 199, 200 and 201 boundaries of the 200 cap" {
  assertEqual(capState(199, 200), "below", "199 is below")
  assertEqual(capState(200, 200), "at", "200 is at")
  assertEqual(capState(201, 200), "over", "201 is over")
  assertFalse(capReached(0, 200), "none yet")
  assertFalse(capReached(199, 200), "the 200th run may start")
  assertTrue(capReached(200, 200), "the 201st may not")
  assertTrue(capReached(201, 200), "over")
}

test "a cap that is not positive refuses every count (fail closed)" {
  assertEqual(capState(0, 0), "over", "zero cap")
  assertTrue(capReached(0, 0), "zero cap refuses a first run")
  assertTrue(capReached(0, -3), "a negative cap refuses")
  assertTrue(capExceeded(1, 0), "and the proxy recheck refuses")
}

test "capExceeded judges a count that already includes the run itself: allowed at the cap, refused past it" {
  assertFalse(capExceeded(1, 200), "the first run")
  assertFalse(capExceeded(199, 200), "199 including itself")
  assertFalse(capExceeded(200, 200), "this run IS the 200th: allowed")
  assertTrue(capExceeded(201, 200), "this run is the 201st: refused")
  assertTrue(capExceeded(250, 200), "far over")
  // The two are the same arithmetic: the start path's count is the proxy's count minus the run itself.
  var n = 0
  while n < 6 {
    assertTrue(capExceeded(n + 1, 3) == capReached(n, 3), "capExceeded(n + 1) == capReached(n) at " + toString(n))
    n = n + 1
  }
}

test "requestCapReached: the cap-th request is allowed, the next is not" {
  assertFalse(requestCapReached(0, 1000), "the first")
  assertFalse(requestCapReached(999, 1000), "the 1000th")
  assertTrue(requestCapReached(1000, 1000), "the 1001st")
  assertTrue(requestCapReached(5000, 1000), "far over")
  assertTrue(requestCapReached(0, 0), "a zero cap refuses")
}

test "runCapVerdict at the start path: the count excludes the run, the token is judged first" {
  assertEqual(runCapVerdict(true, 199, 200, 499, 500, false), capNone, "both below")
  assertEqual(runCapVerdict(true, 200, 200, 10, 500, false), capToken, "token at cap")
  assertEqual(runCapVerdict(true, 10, 200, 500, 500, false), capOrg, "organisation at cap")
  assertEqual(runCapVerdict(true, 200, 200, 500, 500, false), capToken, "both at cap names the token")
  assertEqual(runCapVerdict(true, 5, 200, 499, 500, false), capNone, "organisation one short")
}

test "runCapVerdict at the proxy: the count includes the run, so the cap-th run still passes" {
  assertEqual(runCapVerdict(true, 200, 200, 500, 500, true), capNone, "the 200th and the 500th runs are allowed")
  assertEqual(runCapVerdict(true, 201, 200, 10, 500, true), capToken, "the 201st on a token")
  assertEqual(runCapVerdict(true, 10, 200, 501, 500, true), capOrg, "the 501st in an organisation")
}

test "the per-token cap is not applied to a user that is not a hand-off token" {
  assertEqual(runCapVerdict(false, 9999, 200, 10, 500, false), capNone, "a person has no per-token cap")
  assertEqual(runCapVerdict(false, 9999, 200, 500, 500, false), capOrg, "but the organisation cap still applies")
}

test "the independence of the two caps: raising one never changes the other's verdict" {
  assertEqual(runCapVerdict(true, 200, 200, 0, 20000, false), capToken, "a large organisation cap does not free a token")
  assertEqual(runCapVerdict(true, 0, 5000, 500, 500, false), capOrg, "a large token cap does not free an organisation")
}

test "refusal messages name the cap, the count and the window and carry nothing secret" {
  val t = refusalMessage(capToken, 200, 200)
  assertTrue(t.contains("hand-off token"), "names the token")
  assertTrue(t.contains("200"), "the count and cap")
  assertTrue(t.contains("24 hours"), "the window")
  val o = refusalMessage(capOrg, 500, 500)
  assertTrue(o.contains("organisation"), "names the organisation")
  assertTrue(o.contains("500"), "the count and cap")
  assertFalse(o.contains("rf_") or t.contains("rf_") or t.contains("mrt_"), "no token text")
}
