//! The per-source failed-authentication throttle's pure core and its bounded
//! table (docs/auth-throttle.md). Offline: no database, clock or environment.
@test_module
package CloudAgents.ThrottleTests

import Std.Core
import Std.Testing
import CloudAgents.Auth
import CloudAgents.SourceThrottle
import CloudAgents.Throttle

// ─── Settings ────────────────────────────────────────────────────────────────
test "count settings are strict: only digits count, garbage keeps the default, only 0 disables" {
  assertEqualInt(parseCountSetting("", 10), 10, "unset is the default")
  assertEqualInt(parseCountSetting("25", 10), 25, "digits")
  assertEqualInt(parseCountSetting("0", 10), 0, "an explicit 0 is zero")
  assertEqualInt(parseCountSetting("abc", 10), 10, "garbage keeps the default, not zero")
  assertEqualInt(parseCountSetting("-1", 10), 10, "a sign is garbage")
  assertEqualInt(parseCountSetting(" 5", 10), 10, "padding is garbage")
  assertEqualInt(parseCountSetting("5 ", 10), 10, "padding is garbage")
  assertEqualInt(parseCountSetting("1.5", 10), 10, "a decimal is garbage")
  assertEqualInt(parseCountSetting("1000000", 10), 10, "over six digits is garbage")
  assertEqualInt(budgetFrom(""), 10, "default budget")
  assertEqualInt(budgetFrom("0"), 0, "budget 0 disables")
  assertEqualInt(budgetFrom("off"), 10, "a word does not disable")
  assertEqualInt(hopsFrom(""), 1, "default hops")
  assertEqualInt(hopsFrom("2"), 2, "two hops")
  assertEqualInt(hopsFrom("0"), 0, "0 ignores the header")
  assertEqualInt(hopsFrom("9"), 1, "out of range is the default")
  assertEqualInt(hopsFrom("x"), 1, "garbage is the default")
}

// ─── Source keys ─────────────────────────────────────────────────────────────
test "a source key is the hops-th entry from the right, and only when it looks like an address" {
  assertEqual(sourceKey("203.0.113.9", 1), "203.0.113.9", "a single address")
  assertEqual(sourceKey("203.0.113.9, 10.0.0.2", 1), "10.0.0.2", "hops 1 is the rightmost entry")
  assertEqual(sourceKey("203.0.113.9, 10.0.0.2", 2), "203.0.113.9", "hops 2 skips one proxy")
  assertEqual(sourceKey("203.0.113.9", 2), "", "a chain shorter than the hops is unknown")
  assertEqual(sourceKey("203.0.113.9", 0), "", "hops 0 ignores the header")
  assertEqual(sourceKey("", 1), "", "an absent header is unknown")
  assertEqual(sourceKey("2001:DB8::1", 1), "2001:db8::1", "IPv6, lower-cased")
  assertEqual(sourceKey("  203.0.113.9  ", 1), "203.0.113.9", "entries are trimmed")
}

test "a forged or junk header has no key, so it can neither make table entries nor share a bucket" {
  assertEqual(sourceKey("not-an-ip", 1), "", "text")
  assertEqual(sourceKey("203.0.113.9\r\nX-Evil: 1", 1), "", "line breaks")
  assertEqual(sourceKey("1.2.3.4; DROP", 1), "", "punctuation")
  assertEqual(sourceKey("12345", 1), "", "no separator")
  assertEqual(sourceKey(",", 1), "", "empty entries")
  assertEqual(sourceKey("203.0.113.9,", 1), "", "an empty rightmost entry")
  var long = ""
  var i = 0
  while i < 1200 {
    long = long + "1"
    i = i + 1
  }
  assertEqual(sourceKey(long, 1), "", "an over-long header")
  assertTrue(looksLikeAddress("10.0.0.1"), "v4")
  assertTrue(looksLikeAddress("::1"), "v6 loopback")
  assertFalse(looksLikeAddress("a"), "too short")
  assertFalse(looksLikeAddress("zz.zz"), "non-hex")
}

// ─── Bucket arithmetic ───────────────────────────────────────────────────────
test "buckets count failures inside a window and reset after it" {
  val t0 = 1000000.toLong()
  var b = freshBucket(t0)
  assertEqualInt(b.count, 0, "fresh")
  b = charged(b, t0)
  b = charged(b, t0 + 1000.toLong())
  assertEqualInt(b.count, 2, "two failures in the window")
  assertFalse(isExceeded(b, t0 + 2000.toLong(), 3), "below the budget")
  b = charged(b, t0 + 3000.toLong())
  assertTrue(isExceeded(b, t0 + 3000.toLong(), 3), "at the budget is exceeded")
  assertTrue(isExceeded(b, t0 + 59999.toLong(), 3), "still exceeded at the end of the window")
  assertFalse(isExceeded(b, t0 + 60000.toLong(), 3), "a passed window is fresh")
  assertEqualInt(charged(b, t0 + 60000.toLong()).count, 1, "the first failure of the next window")
}

test "a budget of 0 is disabled, and a clock that moves backwards starts a fresh window" {
  val t0 = 5000000.toLong()
  var b = freshBucket(t0)
  b = charged(b, t0)
  assertFalse(isExceeded(b, t0, 0), "budget 0 is never exceeded")
  assertFalse(isExceeded(b, t0 - 1000.toLong(), 1), "now before the window start: fresh, not exceeded")
  assertEqualInt(advance(b, t0 - 1.toLong()).count, 0, "backwards clock resets")
  assertEqualInt(advance(b, t0 + 99999999999.toLong()).count, 0, "a huge elapsed time resets")
}

test "the retry-after is the time left in the window, between 1 and 60 seconds" {
  val t0 = 1000000.toLong()
  val b = charged(freshBucket(t0), t0)
  assertEqualInt(retryAfterSeconds(b, t0), 60, "a full window left")
  assertEqualInt(retryAfterSeconds(b, t0 + 30000.toLong()), 30, "half left")
  assertEqualInt(retryAfterSeconds(b, t0 + 59001.toLong()), 1, "under a second rounds up to 1")
  assertEqualInt(retryAfterSeconds(b, t0 + 70000.toLong()), 60, "a passed window is a fresh one")
}

test "buckets round-trip through their text form and garbage decodes to nothing" {
  val b = Bucket(start = 1234567890123.toLong(), count = 7)
  match decodeBucket(encodeBucket(b)) {
    case Some(d) -> {
      assertEqual(toString(d.start), "1234567890123", "start")
      assertEqualInt(d.count, 7, "count")
    }
    case None -> assertTrue(false, "a bucket must decode")
  }
  match decodeBucket("") {
    case Some(_) -> assertTrue(false, "empty")
    case None -> assertTrue(true, "empty is nothing")
  }
  match decodeBucket("abc:def") {
    case Some(_) -> assertTrue(false, "garbage")
    case None -> assertTrue(true, "garbage is nothing")
  }
  match decodeBucket("5:-1") {
    case Some(_) -> assertTrue(false, "negative count")
    case None -> assertTrue(true, "a negative count is nothing")
  }
}

// ─── The bounded table ───────────────────────────────────────────────────────
test "the atomic step counts failures up to the budget, then refuses with a wait and counts no more" {
  val t = CloudAgents.SourceThrottle.newBuckets()
  val t0 = 9000000.toLong()
  assertEqualInt(t.chargeOrRefuse("10.0.0.1", t0, 3, 8), 0, "1st failure admitted")
  assertEqualInt(t.chargeOrRefuse("10.0.0.1", t0 + 10.toLong(), 3, 8), 0, "2nd admitted")
  assertEqualInt(t.chargeOrRefuse("10.0.0.1", t0 + 20.toLong(), 3, 8), 0, "3rd admitted (the budget)")
  assertTrue(t.chargeOrRefuse("10.0.0.1", t0 + 30.toLong(), 3, 8) > 0, "4th is refused with a wait")
  assertTrue(t.chargeOrRefuse("10.0.0.1", t0 + 40.toLong(), 3, 8) > 0, "and so is the 5th")
  assertEqualInt(t.bucketOf("10.0.0.1", t0 + 50.toLong()).count, 3, "refusals are not charged")
  assertEqualInt(t.chargeOrRefuse("10.0.0.2", t0 + 60.toLong(), 3, 8), 0, "another source has its own budget")
  assertEqualInt(t.chargeOrRefuse("10.0.0.1", t0 + 61000.toLong(), 3, 8), 0, "a new window admits again")
}

test "a refund gives one charge back and never goes below zero" {
  val t = CloudAgents.SourceThrottle.newBuckets()
  val t0 = 9000000.toLong()
  t.chargeOrRefuse("10.0.0.1", t0, 5, 8)
  t.chargeOrRefuse("10.0.0.1", t0, 5, 8)
  t.refund("10.0.0.1", t0 + 1.toLong())
  assertEqualInt(t.bucketOf("10.0.0.1", t0 + 2.toLong()).count, 1, "one charge back")
  t.refund("10.0.0.1", t0 + 3.toLong())
  t.refund("10.0.0.1", t0 + 4.toLong())
  assertEqualInt(t.bucketOf("10.0.0.1", t0 + 5.toLong()).count, 0, "floored at zero")
  t.refund("10.9.9.9", t0)
  assertEqualInt(t.bucketOf("10.9.9.9", t0 + 1.toLong()).count, 0, "refunding an untracked source is a no-op")
}

test "a full table refuses new sources instead of clearing existing buckets" {
  val t = CloudAgents.SourceThrottle.newBuckets()
  val t0 = 9000000.toLong()
  assertEqualInt(t.chargeOrRefuse("10.0.0.1", t0, 9, 2), 0, "A tracked")
  assertEqualInt(t.chargeOrRefuse("10.0.0.2", t0, 9, 2), 0, "B tracked")
  assertEqualInt(t.chargeOrRefuse("10.0.0.3", t0, 9, 2), 0, "C is admitted but not tracked: the table is full")
  assertEqualInt(t.size(), 2, "the table did not grow")
  assertEqualInt(t.bucketOf("10.0.0.3", t0 + 1.toLong()).count, 0, "C left no bucket")
  assertEqualInt(t.chargeOrRefuse("10.0.0.1", t0 + 5.toLong(), 9, 2), 0, "A keeps counting")
  assertEqualInt(t.bucketOf("10.0.0.1", t0 + 6.toLong()).count, 2, "A counted twice")
  assertEqualInt(t.bucketOf("10.0.0.2", t0 + 6.toLong()).count, 1, "B was not reset by the refused C")
}

test "a bucket survives a generation change, read through bucketOf and carried forward by charging" {
  val t = CloudAgents.SourceThrottle.newBuckets()
  val t0 = 9000000.toLong()
  // Generation 1 starts at t0 with X; Y's bucket starts late in it, at t0 + 50s.
  assertEqualInt(t.chargeOrRefuse("10.0.0.1", t0, 9, 8), 0, "X starts generation 1")
  assertEqualInt(t.chargeOrRefuse("10.0.0.2", t0 + 50000.toLong(), 9, 8), 0, "Y charged late in generation 1")
  assertEqualInt(t.chargeOrRefuse("10.0.0.2", t0 + 51000.toLong(), 9, 8), 0, "Y charged again")
  // At t0 + 65s the generation has rotated, but Y's window (t0+50s .. t0+110s) is still open:
  // Y is found in the PREVIOUS generation with its count.
  assertEqualInt(t.bucketOf("10.0.0.2", t0 + 65000.toLong()).count, 2, "Y survives the rotation (bucketOf)")
  // Charging carries it forward into the new generation.
  assertEqualInt(t.chargeOrRefuse("10.0.0.2", t0 + 66000.toLong(), 9, 8), 0, "Y charged in generation 2")
  assertEqualInt(t.bucketOf("10.0.0.2", t0 + 67000.toLong()).count, 3, "the count continued: 2 + 1")
  // X's window ended at t0 + 60s: it is gone after the rotation.
  assertEqualInt(t.bucketOf("10.0.0.1", t0 + 65000.toLong()).count, 0, "X's expired bucket does not count")
}

test "a heavy source found only in the previous generation keeps being charged even when the current one is full" {
  val t = CloudAgents.SourceThrottle.newBuckets()
  val t0 = 9000000.toLong()
  assertEqualInt(t.chargeOrRefuse("10.0.0.5", t0, 3, 2), 0, "a starter opens generation 1 at t0")
  // H's bucket starts at t0 + 50s and holds 2 failures.
  assertEqualInt(t.chargeOrRefuse("10.0.0.9", t0 + 50000.toLong(), 3, 2), 0, "H 1")
  assertEqualInt(t.chargeOrRefuse("10.0.0.9", t0 + 51000.toLong(), 3, 2), 0, "H 2")
  // Generation 2 (from t0 + 60s) is filled with two other sources: it is full.
  assertEqualInt(t.chargeOrRefuse("10.0.0.1", t0 + 61000.toLong(), 3, 2), 0, "X tracked")
  assertEqualInt(t.chargeOrRefuse("10.0.0.2", t0 + 61000.toLong(), 3, 2), 0, "Y tracked")
  assertEqualInt(t.size(), 2, "generation 2 is full")
  // H is only in generation 1; its window is open until t0 + 110s. It is still charged ...
  assertEqualInt(t.chargeOrRefuse("10.0.0.9", t0 + 62000.toLong(), 3, 2), 0, "H 3 is admitted and counted")
  // ... so its budget of 3 is spent and the next failure is refused.
  assertTrue(t.chargeOrRefuse("10.0.0.9", t0 + 63000.toLong(), 3, 2) > 0, "H 4 is refused: it was not forgotten when the table filled")
}

test "the table is safe under concurrent charging: at most the budget is admitted" {
  val t = CloudAgents.SourceThrottle.newBuckets()
  val tally = newTally()
  val now = 9000000.toLong()
  var tasks: slice[RunTask] = []
  var i = 0
  while i < 16 {
    tasks = tasks.append(taskRun({ -> hammer(t, tally, now) }))
    i = i + 1
  }
  for task in tasks {
    assertTrue(taskWaitMs(task, 30000), "a worker finished")
  }
  assertEqualInt(tally.admittedCount(), 10, "exactly the budget was admitted across 16 threads x 20 attempts")
  assertEqualInt(tally.refusedCount(), 310, "the rest were refused")
}

test "only credential guessing is charged to a source" {
  assertTrue(CloudAgents.SourceThrottle.isGuessFailure(CloudAgents.Auth.InvalidToken), "a bad credential is a guess")
  assertTrue(CloudAgents.SourceThrottle.isGuessFailure(CloudAgents.Auth.Throttled), "an already throttled source stays on the throttled path")
  assertFalse(CloudAgents.SourceThrottle.isGuessFailure(CloudAgents.Auth.MissingToken), "no bearer is not a guess")
  assertFalse(CloudAgents.SourceThrottle.isGuessFailure(CloudAgents.Auth.NotWhitelisted), "a valid identity refused by policy is not a guess")
  assertFalse(CloudAgents.SourceThrottle.isGuessFailure(CloudAgents.Auth.AuthNotConfigured), "an unconfigured deployment is not a guess")
}

test "the startup banner states the throttle's configuration" {
  assertTrue(CloudAgents.SourceThrottle.bannerFor(10, 1).contains("10 guessed credentials per source per minute"), "enabled")
  assertTrue(CloudAgents.SourceThrottle.bannerFor(10, 1).contains("entry 1 from the right"), "names the hop")
  assertTrue(CloudAgents.SourceThrottle.bannerFor(0, 1).contains("disabled"), "disabled")
  assertTrue(CloudAgents.SourceThrottle.bannerFor(10, 0).contains("ignored"), "header ignored")
}

// ─── Concurrency helpers ─────────────────────────────────────────────────────
extern type RunTask = "System.Threading.Tasks.Task"

@externStatic
@externTarget("System.Threading.Tasks.Task.Run")
func taskRun(work: in () -> Unit): RunTask = ()

@externInstance
@externTarget("System.Threading.Tasks.Task.Wait")
func taskWaitMs(t: in RunTask, timeoutMs: in Int): Bool = false

protected type Tally {
  var admitted: Int = 0
  var refused: Int = 0
  entry add(wait: in Int): Unit {
    if wait > 0 {
      refused = refused + 1
    } else {
      admitted = admitted + 1
    }
  }
  entry admittedCount(): Int {
    return admitted
  }
  entry refusedCount(): Int {
    return refused
  }
}

func newTally(): Tally {
  return Tally()
}

func hammer(t: in CloudAgents.SourceThrottle.Buckets, tally: in Tally, now: in Long): Unit {
  var i = 0
  while i < 20 {
    tally.add(t.chargeOrRefuse("10.0.0.1", now, 10, 8))
    i = i + 1
  }
  return ()
}
