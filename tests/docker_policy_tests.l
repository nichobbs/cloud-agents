@test_module
package CloudAgents.DockerPolicyTests

import Std.Core
import Std.Testing
import CloudAgents.DockerPolicy

test "hasExceededRunTimeout is false at and under the cap, true once strictly over it (#67/#481)" {
  val startMs = 1_000_000.toLong()
  val timeoutMs = 1_800_000.toLong() // 30 minutes, matching streamSessionMessage's runTimeoutMs
  assertFalse(hasExceededRunTimeout(startMs, startMs, timeoutMs), "elapsed 0 is not exceeded")
  assertFalse(
    hasExceededRunTimeout(startMs + timeoutMs, startMs, timeoutMs),
    "elapsed exactly equal to the cap is NOT exceeded (strict >, matching streamSessionMessage)"
  )
  assertTrue(
    hasExceededRunTimeout(startMs + timeoutMs + 1.toLong(), startMs, timeoutMs),
    "elapsed one millisecond over the cap is exceeded"
  )
  assertTrue(
    hasExceededRunTimeout(startMs + (timeoutMs * 2.toLong()), startMs, timeoutMs),
    "elapsed well past the cap is exceeded"
  )
}

test "shouldRetryContainerWait is bounded by both an attempt cap and a wall-clock deadline (#56)" {
  val now = 1_000_000.toLong()
  val deadline = 2_000_000.toLong() // now is well before the deadline in these cases

  // Attempts and time both remain: retry.
  assertTrue(shouldRetryContainerWait(1, 20, now, deadline), "a failure with attempts and time left is retried")

  // The attempt cap is a hard stop independent of the wall-clock deadline —
  // this is what keeps an instantly-and-repeatedly-failing call (e.g. the
  // daemon is simply unreachable, or the container genuinely doesn't exist)
  // from spinning for the whole 30-minute window with no delay between
  // attempts.
  assertFalse(
    shouldRetryContainerWait(20, 20, now, deadline),
    "attempts exhausted (attempts == maxAttempts) stops retrying even with time left"
  )
  assertFalse(shouldRetryContainerWait(25, 20, now, deadline), "attempts already past maxAttempts stops retrying")
  assertTrue(shouldRetryContainerWait(19, 20, now, deadline), "one attempt remaining (19 < 20) still retries")

  // The wall-clock deadline is the other hard stop, independent of attempts
  // remaining — matches the 30-minute cap the rest of the run enforces.
  assertFalse(
    shouldRetryContainerWait(1, 20, deadline, deadline),
    "now == deadline stops retrying even with attempts left"
  )
  assertFalse(shouldRetryContainerWait(1, 20, deadline + 1.toLong(), deadline), "now past the deadline stops retrying")
}

test "formatDockerError appends non-empty details, leaves a bare message untouched" {
  assertEqual(
    formatDockerError("Create container failed", "{\"message\":\"No such image: opencode:base\"}"),
    "Create container failed: {\"message\":\"No such image: opencode:base\"}",
    "non-empty details are appended after the generic message"
  )
  assertEqual(
    formatDockerError("Create container failed", ""),
    "Create container failed",
    "empty details leave the generic message untouched (no trailing separator)"
  )
}

test "a Docker 404 means the container is already gone, and nothing else does" {
  assertTrue(CloudAgents.DockerPolicy.containerAlreadyGone(Some(value = 404)), "404 is gone")
  assertTrue(not CloudAgents.DockerPolicy.containerAlreadyGone(Some(value = 409)), "409 is a conflict, not gone")
  assertTrue(not CloudAgents.DockerPolicy.containerAlreadyGone(Some(value = 500)), "500 is a failure")
  assertTrue(not CloudAgents.DockerPolicy.containerAlreadyGone(None), "no status (connection failure) is a failure")
}

func nameOr(o: in Option[String], d: in String): String {
  return match o { case Some(v) -> v; case None -> d }
}

func isNoneName(o: in Option[String]): Bool {
  return match o { case Some(_) -> false; case None -> true }
}

test "a 403 from the proxy names the unlabelled-container cause, other statuses add nothing" {
  assertTrue(unlabelledContainerHint(Some(value = 403)).length > 40, "403 hint")
  assertEqual(unlabelledContainerHint(Some(value = 404)), "", "404 adds nothing")
  assertEqual(unlabelledContainerHint(Some(value = 500)), "", "500 adds nothing")
  assertEqual(unlabelledContainerHint(None), "", "no status adds nothing")
}

test "workspace volume names are built only from safe ids" {
  assertEqual(nameOr(workspaceVolumeName("u1", "s-2_x"), ""), "session-u1-s-2_x-workspace", "normal")
  assertEqual(nameOr(workspaceVolumeName("default", "s1"), ""), "session-s1-workspace", "default user")
  assertEqual(nameOr(workspaceVolumeName("", "s1"), ""), "session-s1-workspace", "blank user")
  val bad: slice[String] = ["", "-rf", "a b", "a;b", "a/b", "a$(x)", "a..b", "_x", "--force"]
  var i = 0
  while i < bad.length {
    assertTrue(isNoneName(workspaceVolumeName("u1", bad[i])), "session id " + bad[i] + " refused")
    if bad[i].length > 0 {
      assertTrue(isNoneName(workspaceVolumeName(bad[i], "s1")), "user id " + bad[i] + " refused")
    }
    i = i + 1
  }
  var long = ""
  var k = 0
  while k < 129 {
    long = long + "a"
    k = k + 1
  }
  assertTrue(isNoneName(workspaceVolumeName("u1", long)), "129 chars refused")
  assertEqual(
    nameOr(workspaceVolumeName("handoff:abc-1", "s1"), ""),
    "session-handoff-abc-1-s1-workspace",
    "a hand-off owner's volume is named without the colon, as CloudAgents.Db names it"
  )
  assertEqual(volumeRmArgs("session-s1-workspace"), "volume rm -- session-s1-workspace", "name after --")
}
