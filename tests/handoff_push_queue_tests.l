//! Offline tests for the pure rules of the QUEUED end-of-run push of a hand-off session
//! (docs/runner-credentials.md "The push is queued"): the bounded attempts and backoff, which
//! outcomes are retried and which end the push, that a push that reached GitHub is never retried
//! (so no second token is minted for it), the wording of a push that gave up or was interrupted,
//! the lease size, and the state machine the database trigger also enforces.
@test_module
package CloudAgents.HandoffPushQueueTests

import Std.Core
import Std.Testing
import CloudAgents.HandoffPushQueue

func hasEmDash(s: in String): Bool {
  var i = 0
  while i < s.length {
    if s.codeUnitAt(i) == 8212 {
      return true
    }
    i = i + 1
  }
  return false
}

// ─── Attempts and backoff ────────────────────────────────────────────────────
test "a push has a small fixed number of attempts, and the waits grow to a cap" {
  assertEqualInt(maxAttempts, 4, "four attempts, the first included")
  assertEqualInt(retryDelaySeconds(1), 60, "a minute after the first failure")
  assertEqualInt(retryDelaySeconds(2), 300, "five minutes after the second")
  assertEqualInt(retryDelaySeconds(3), 900, "a quarter of an hour after the third")
  assertEqualInt(retryDelaySeconds(9), 900, "never more")
  assertEqualInt(retryDelaySeconds(0), 60, "and never less than a minute, whatever it is asked")
}

// ─── What each outcome means for the queue ───────────────────────────────────
test "a push that reached GitHub, or had nothing to push, is closed and never retried" {
  for status in ["draft_opened", "draft_exists", "pushed_no_pr", "nothing_to_push", "skipped"] {
    assertEqual(disposition(status, "ok", 1), dispositionDone, status + " is done on the first attempt")
    assertEqual(disposition(status, "ok", maxAttempts), dispositionDone, status + " is done on the last")
    assertFalse(isRetryable(status, "ok"), status + " is never retryable: no second token for a push that succeeded")
  }
  // Even with a failure-looking code, a status that says the branch is on GitHub is final.
  assertEqual(disposition("pushed_no_pr", "pr_failed", 1), dispositionDone, "pushed with no pull request is final")
  assertEqual(disposition("pushed_no_pr", "ahead_unknown", 1), dispositionDone, "so is pushed with an unknown count")
}

test "a failure that a later attempt could cure is retried until the attempts run out" {
  for code in ["grant_not_recorded", "repo_unreadable", "push_container", "push_failed", "unknown"] {
    assertTrue(isRetryable("failed", code), code + " is retryable")
    assertEqual(disposition("failed", code, 1), dispositionRetry, code + " retries after the first attempt")
    assertEqual(disposition("failed", code, maxAttempts - 1), dispositionRetry, code + " retries before the last")
    assertEqual(disposition("failed", code, maxAttempts), dispositionGiveUp, code + " ends after the last attempt")
    assertEqual(disposition("failed", code, maxAttempts + 3), dispositionGiveUp, code + " never goes past it")
  }
  assertTrue(isRetryable("refused", appTokenFailedCode), "a failed token mint is retryable")
  assertEqual(disposition("refused", appTokenFailedCode, 2), dispositionRetry, "and retried")
  assertEqual(disposition("refused", appTokenFailedCode, maxAttempts), dispositionGiveUp, "within the same bound")
  assertTrue(isRetryable("refused", appUnavailableCode), "an unreadable tenant App is retryable")
}

test "an older run's push waits for a newer run that is going, and runs when the newer run ended with no push queued (#1449)" {
  assertTrue(isRetryable("refused", supersededWaitingCode), "waiting for a newer run is retryable")
  assertEqual(disposition("refused", supersededWaitingCode, 1), dispositionRetry, "and retried")
  assertEqual(disposition("refused", supersededWaitingCode, maxAttempts), dispositionGiveUp, "within the same bound")
  assertEqual(supersededAction(true, "IDLE"), supersededCovered, "a newer run with its own push covers the branch")
  assertEqual(supersededAction(true, "RUNNING"), supersededCovered, "whatever the session is doing now")
  for status in ["RUNNING", "CREATED", "CLONING"] {
    assertEqual(supersededAction(false, status), supersededWait, status + ": the newer run may still queue a push")
  }
  for status in ["STOPPING", "AWAITING", ""] {
    assertEqual(supersededAction(false, status), supersededWait, "'" + status + "': an unknown status waits, never pushes")
  }
  for status in ["IDLE", "WARM", "DESTROYED"] {
    assertEqual(supersededAction(false, status), supersededPush, status + ": nothing else will push the branch")
  }
}

test "a refusal by policy, a rejected push and a missing workspace end the push on the first attempt" {
  for code in ["frozen", "not_permitted", "bad_branch", "no_app_token", "repo_not_covered", "no_grant", "no_run", "not_handoff", "already_pushed", "attempts_exhausted", supersededCode, "unavailable"] {
    assertFalse(isRetryable("refused", code), "refused " + code + " is not retried")
    assertEqual(disposition("refused", code, 1), dispositionGiveUp, "refused " + code + " ends the push")
  }
  for code in ["push_rejected", "push_denied", "bad_input", "no_workspace", "fetch_failed", "frozen", "ahead_unknown", interruptedCode, "mystery"] {
    assertFalse(isRetryable("failed", code), "failed " + code + " is not retried")
    assertEqual(disposition("failed", code, 1), dispositionGiveUp, "failed " + code + " ends the push")
  }
  // An unknown status is never retried, and is never "done".
  assertEqual(disposition("weird", "push_container", 1), dispositionGiveUp, "an unrecognised status ends the push")
  assertEqual(disposition("", "", 1), dispositionGiveUp, "so does an empty one")
}

test "the broker's refusal message decides whether a failed token mint is retried, and anything unrecognised is not" {
  assertEqual(
    appTokenRefusalCode("no GitHub App token for this run (GitHub answered 500), so it was not started"), appTokenFailedCode,
    "a mint failure is retryable"
  )
  assertEqual(
    appTokenRefusalCode("GitHub App tokens are required for this run (by the deployment's CLOUD_AGENTS_REQUIRE_APP_TOKENS setting) but no GitHub App is available to it"),
    "no_app_token", "no App at all is permanent"
  )
  assertEqual(appTokenRefusalCode("GitHub App tokens are required and the session cannot get one: not one repository"), "no_app_token", "an uncoverable repository is permanent")
  assertEqual(appTokenRefusalCode(""), "no_app_token", "an empty message is permanent")
}

test "the endpoint is bounded: the attempts plus their waits fit well inside two hours" {
  var total = 0
  var n = 1
  while n < maxAttempts {
    total = total + retryDelaySeconds(n) + perAttemptSeconds
    n = n + 1
  }
  total = total + perAttemptSeconds
  assertTrue(total < 7200, "all attempts and waits take " + toString(total) + " seconds")
}

// ─── Wording ─────────────────────────────────────────────────────────────────
test "a push that gave up says how many attempts it had when it was retried, and stays bounded" {
  assertEqual(exhaustedMessage("the push container did not run", 1, true), "the push container did not run", "one attempt: unchanged")
  assertEqual(exhaustedMessage("the push container did not run", 4, true), "the push container did not run (gave up after 4 attempts)", "after retries")
  assertEqual(exhaustedMessage("the push was rejected", 1, false), "the push was rejected", "a permanent failure keeps its own words")
  assertEqual(exhaustedMessage("the push was rejected", 3, false), "the push was rejected", "and is not blamed on retries")
  var long = ""
  var i = 0
  while i < 400 {
    long = long + "x"
    i = i + 1
  }
  assertEqualInt(exhaustedMessage(long, 4, true).length.toInt(), maxMessageLen, "cut to the stored length")
}

test "an interrupted push says it was not tried again, and carries no em dash" {
  val m = interruptedMessage(2)
  assertTrue(m.contains("not tried again"), "says so: " + m)
  assertTrue(m.contains("attempt 2"), "names the attempt: " + m)
  assertTrue(m.contains("second token"), "says why: " + m)
  assertFalse(hasEmDash(m), "no em dash")
  assertEqual(interruptedCode, "interrupted", "a stable code")
  assertEqual(disposition("failed", interruptedCode, 1), dispositionGiveUp, "an interrupted push is never retried")
}

// ─── The lease and the drain size ────────────────────────────────────────────
test "a claim holds a row long enough for every attempt in the batch in turn" {
  assertEqualInt(leaseSeconds(1), perAttemptSeconds + leaseMarginSeconds, "one row")
  assertEqualInt(leaseSeconds(3), 3 * perAttemptSeconds + leaseMarginSeconds, "three rows")
  assertEqualInt(leaseSeconds(0), perAttemptSeconds + leaseMarginSeconds, "never less than one attempt")
  assertEqualInt(leaseSeconds(-4), perAttemptSeconds + leaseMarginSeconds, "whatever it is asked")
  assertTrue(perAttemptSeconds > 180, "an attempt may use the push container's whole 180 second cap")
}

test "the drain size is clamped, and a bad one is the default" {
  assertEqualInt(clampDrainLimit(0), defaultDrainLimit, "zero is the default")
  assertEqualInt(clampDrainLimit(-5), defaultDrainLimit, "negative is the default")
  assertEqualInt(clampDrainLimit(1), 1, "one")
  assertEqualInt(clampDrainLimit(7), 7, "seven")
  assertEqualInt(clampDrainLimit(500), maxDrainLimit, "never more than the cap")
}

// ─── The state machine ───────────────────────────────────────────────────────
test "the queue's states move only the way the trigger allows" {
  assertTrue(transitionAllowed(statePending, statePushing), "a claim")
  assertFalse(transitionAllowed(statePending, stateDone), "a pending row is not closed without an attempt")
  assertFalse(transitionAllowed(statePending, stateGivenUp), "nor given up")
  assertTrue(transitionAllowed(statePending, statePending), "a pending row may only have its due time moved")
  assertTrue(transitionAllowed(statePushing, statePending), "a retry")
  assertTrue(transitionAllowed(statePushing, stateDone), "done")
  assertTrue(transitionAllowed(statePushing, stateGivenUp), "given up")
  assertTrue(transitionAllowed(statePushing, statePushing), "a lease taken over")
  for from in [stateDone, stateGivenUp] {
    for to in [statePending, statePushing, stateDone, stateGivenUp] {
      assertFalse(transitionAllowed(from, to), from + " is final, so not to " + to)
    }
  }
  assertTrue(isOpenState(statePending), "pending is open")
  assertTrue(isOpenState(statePushing), "pushing is open")
  assertFalse(isOpenState(stateDone), "done is not")
  assertFalse(isOpenState(stateGivenUp), "given up is not")
  assertFalse(isOpenState("whatever"), "nor is an unknown state")
}
