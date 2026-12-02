//! The per-source failed-authentication throttle's pure core and its bounded
//! table (docs/auth-throttle.md). Offline: no database, clock or environment.
@test_module
package CloudAgents.ThrottleTests

import Std.Core
import Std.Testing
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
test "the table keeps one bucket per source and sources do not affect each other" {
  val t = CloudAgents.SourceThrottle.newBuckets()
  val t0 = 9000000.toLong()
  assertEqualInt(t.charge("10.0.0.1", t0, 8), 1, "first failure of A")
  assertEqualInt(t.charge("10.0.0.1", t0 + 10.toLong(), 8), 2, "second failure of A")
  assertEqualInt(t.charge("10.0.0.2", t0 + 20.toLong(), 8), 1, "B starts at its own count")
  assertEqualInt(t.bucketOf("10.0.0.1", t0 + 30.toLong()).count, 2, "A is unchanged by B")
  assertEqualInt(t.bucketOf("10.0.0.3", t0 + 30.toLong()).count, 0, "an untracked source is fresh")
}

test "a full table refuses new sources instead of clearing existing buckets" {
  val t = CloudAgents.SourceThrottle.newBuckets()
  val t0 = 9000000.toLong()
  assertEqualInt(t.charge("10.0.0.1", t0, 2), 1, "A tracked")
  assertEqualInt(t.charge("10.0.0.2", t0, 2), 1, "B tracked")
  assertEqualInt(t.charge("10.0.0.3", t0, 2), -1, "C refused: the table is full")
  assertEqualInt(t.size(), 2, "the table did not grow")
  assertEqualInt(t.charge("10.0.0.1", t0 + 5.toLong(), 2), 2, "A keeps counting")
  assertEqualInt(t.bucketOf("10.0.0.2", t0 + 5.toLong()).count, 1, "B was not reset by the refused C")
}

test "buckets survive a generation change and expire with their window" {
  val t = CloudAgents.SourceThrottle.newBuckets()
  val t0 = 9000000.toLong()
  assertEqualInt(t.charge("10.0.0.1", t0, 8), 1, "charged in the first window")
  // Still inside the window: nothing rotated, nothing lost.
  assertEqualInt(t.bucketOf("10.0.0.1", t0 + 59000.toLong()).count, 1, "kept inside the window")
  // After the window the old bucket no longer counts, and a new failure starts a new one.
  assertEqualInt(t.bucketOf("10.0.0.1", t0 + 61000.toLong()).count, 0, "expired after the window")
  assertEqualInt(t.charge("10.0.0.1", t0 + 61000.toLong(), 8), 1, "a new window starts at 1")
}
