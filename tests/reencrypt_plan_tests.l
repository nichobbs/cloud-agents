@test_module
package CloudAgents.ReencryptPlanTests

import Std.Core
import Std.Testing
import CloudAgents.ReencryptPlan

val cur = "2fcbb1d4"

val prev = "9f8379ec"

val other = "ee5ef0b6"

func build(labels: in slice[String]): Tally {
  var t = emptyTally()
  for l in labels {
    t = tallyAdd(t, l)
  }
  return t
}

test "a tally counts by label and merges" {
  val t = build([cur, prev, cur, "legacy", cur])
  assertEqualInt(tallyCount(t, cur), 3, "three under the current key")
  assertEqualInt(tallyCount(t, prev), 1, "one under the previous key")
  assertEqualInt(tallyCount(t, "legacy"), 1, "one legacy")
  assertEqualInt(tallyCount(t, other), 0, "none under an unseen key")
  assertEqualInt(tallyTotal(t), 5, "total")
  val m = tallyMerge(t, build([prev, other]))
  assertEqualInt(tallyCount(m, prev), 2, "merge adds")
  assertEqualInt(tallyCount(m, other), 1, "merge keeps new labels")
  assertEqualInt(tallyTotal(m), 7, "merged total")
  assertEqualInt(tallyTotal(emptyTally()), 0, "empty")
}

test "labels: legacy is readable or not, malformed is its own, a keyed blob is its id" {
  assertEqual(labelOf("legacy", "", true), "legacy", "readable legacy")
  assertEqual(labelOf("legacy", "", false), "legacy_unreadable", "unreadable legacy")
  assertEqual(labelOf("malformed", "", true), "malformed", "malformed")
  assertEqual(labelOf("current", cur, true), cur, "current")
  assertEqual(labelOf("current", cur, false), "unreadable", "a current-key value that fails authentication")
  assertEqual(labelOf("previous", prev, false), "unreadable", "a previous-key value that fails authentication")
  assertEqual(labelOf("previous", prev, true), prev, "previous")
  assertEqual(labelOf("unknown", other, true), other, "unknown id keeps the id")
}

test "roles: only previous and legacy are rewritten; the rest is current or stuck" {
  assertEqual(roleOf(cur, cur, prev), "current", "current")
  assertEqual(roleOf(prev, cur, prev), "previous", "previous")
  assertEqual(roleOf("legacy", cur, prev), "legacy", "legacy")
  assertEqual(roleOf(other, cur, prev), "stuck", "unknown id")
  assertEqual(roleOf("legacy_unreadable", cur, prev), "stuck", "unreadable legacy")
  assertEqual(roleOf("malformed", cur, prev), "stuck", "malformed")
  assertEqual(roleOf("unreadable", cur, prev), "stuck", "unreadable")
  assertEqual(roleOf(prev, cur, ""), "stuck", "the old key with no previous configured is stuck")
  assertTrue(needsRewrite("previous"), "previous is rewritten")
  assertTrue(needsRewrite("legacy"), "legacy is rewritten")
  assertFalse(needsRewrite("current"), "current is left alone: idempotent")
  assertFalse(needsRewrite("stuck"), "stuck cannot be rewritten")
}

test "pending and stuck counts" {
  val t = build([cur, cur, prev, prev, prev, "legacy", other, "malformed", "legacy_unreadable"])
  assertEqualInt(pendingCount(t, cur, prev), 4, "previous + legacy")
  assertEqualInt(stuckCount(t, cur, prev), 3, "unknown id + malformed + unreadable legacy")
  assertEqualInt(pendingCount(t, cur, ""), 1, "without a previous key only legacy is pending")
  assertEqualInt(stuckCount(t, cur, ""), 6, "and the old key's rows are stuck")
}

test "refuses without ENCRYPTION_KEY, and without a previous key when rows are under another key" {
  assertTrue(refusal(emptyTally(), "", "", false).length > 0, "no current key")
  assertEqual(refusal(build([cur, "legacy"]), cur, "", false), "", "everything readable: no refusal")
  val r = refusal(build([cur, prev, prev, other]), cur, "", false)
  assertTrue(r.length > 0, "rows under another key and no previous: refused")
  assertTrue(r.contains(prev + "=2") and r.contains(other + "=1"), "names key ids and counts")
  assertFalse(r.contains(cur + "="), "the current key's rows are not stuck")
  assertEqual(refusal(build([cur, prev, other]), cur, prev, true), "", "a previous key is set: the run goes ahead (stuck rows are reported after)")
}

test "the report names key ids and counts and never anything else" {
  val lines = renderTally("before", build([cur, cur, prev, other, "legacy"]), cur, prev)
  assertEqual(lines[0], "before (5 value(s))", "title")
  assertTrue(lines[1].contains("(current)") and lines[1].contains(": 2"), "current line")
  assertTrue(lines[2].contains("(previous)"), "previous line")
  assertTrue(lines[3].contains("neither configured key"), "unknown line")
  assertEqual(lines[4], "  legacy: 1", "legacy line")
  assertEqualInt(renderTally("after", emptyTally(), cur, prev).length.toInt(), 1, "an empty tally is one line")
}

test "exit code: 0 only when nothing is pending and nothing is stuck" {
  assertEqualInt(exitCode(build([cur, cur]), cur, prev), 0, "all current")
  assertEqualInt(exitCode(emptyTally(), cur, prev), 0, "empty")
  assertEqualInt(exitCode(build([cur, prev]), cur, prev), 1, "one left under the previous key")
  assertEqualInt(exitCode(build([cur, "legacy"]), cur, prev), 1, "a legacy value left")
  assertEqualInt(exitCode(build([cur, other]), cur, prev), 1, "an unreadable value")
}
