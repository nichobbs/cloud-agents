//! CloudAgents.SourceThrottle — the per-source failed-authentication throttle
//! (docs/auth-throttle.md): a bounded, two-generation table of per-source
//! buckets behind a lock, and the glue that reads the settings and the current
//! request's source. The arithmetic and key derivation are pure and live in
//! `CloudAgents.Throttle`.
//!
//! Behaviour: each failed authentication from a known source is charged to that
//! source; once a source has used its budget in the window, its further failures
//! are answered 429 with `Retry-After` and are NOT charged to the global
//! flood backstop in `CloudAgents.OAuth` (so one source cannot trip that for
//! everyone), and an uncached bearer from it is not validated with GitHub. A
//! credential the server can recognise without an outbound call (the operator
//! token, a cached GitHub token) is still honoured: the throttle changes how a
//! FAILURE is answered, not whether a valid credential works.
//!
//! A source that cannot be identified (header absent, malformed, or hops = 0) has
//! no bucket and is never throttled here: it is limited only by the global
//! backstop. A shared "unknown" bucket would let one anonymous flood lock out
//! every other anonymous caller.
package CloudAgents.SourceThrottle

import Std.Core
import Std.Environment
import CloudAgents.Auth
import CloudAgents.KeyCache
import CloudAgents.Throttle

/// Bounded table of buckets in two generations. Entries are never cleared early:
/// every `windowMillis` the current generation becomes the previous one (a bucket
/// there is still honoured and is moved forward when charged), and when the
/// current generation holds `maxEntries` sources new sources are refused (they
/// are simply not tracked), so filling the table cannot reset anyone's bucket.
pub protected type Buckets {
  var cur: CloudAgents.KeyCache.Hashtable = CloudAgents.KeyCache.newTable()
  var prev: CloudAgents.KeyCache.Hashtable = CloudAgents.KeyCache.newTable()
  var curStart: Long = 0.toLong()

  /// The bucket of `key` as of `now` (fresh when untracked).
  entry bucketOf(key: in String, now: in Long): CloudAgents.Throttle.Bucket {
    if now < curStart or now - curStart >= CloudAgents.Throttle.windowMillis() {
      prev = cur
      cur = CloudAgents.KeyCache.newTable()
      curStart = now
    }
    var text = CloudAgents.KeyCache.textIn(cur, key)
    if text.length.toInt() == 0 {
      text = CloudAgents.KeyCache.textIn(prev, key)
    }
    return match CloudAgents.Throttle.decodeBucket(text) {
      case Some(b) -> CloudAgents.Throttle.advance(b, now)
      case None -> CloudAgents.Throttle.freshBucket(now)
    }
  }

  /// Charge one failure to `key`. Returns the new count, or -1 when the key is
  /// untracked and the table is full.
  entry charge(key: in String, now: in Long, maxEntries: in Int): Int {
    if now < curStart or now - curStart >= CloudAgents.Throttle.windowMillis() {
      prev = cur
      cur = CloudAgents.KeyCache.newTable()
      curStart = now
    }
    var text = CloudAgents.KeyCache.textIn(cur, key)
    val inCur = text.length.toInt() > 0
    if not inCur and CloudAgents.KeyCache.countIn(cur) >= maxEntries {
      return -1
    }
    if not inCur {
      text = CloudAgents.KeyCache.textIn(prev, key)
    }
    val base = match CloudAgents.Throttle.decodeBucket(text) {
      case Some(b) -> b
      case None -> CloudAgents.Throttle.freshBucket(now)
    }
    val next = CloudAgents.Throttle.charged(base, now)
    CloudAgents.KeyCache.putTextIn(cur, key, CloudAgents.Throttle.encodeBucket(next))
    return next.count
  }

  entry size(): Int {
    return CloudAgents.KeyCache.countIn(cur)
  }
}

/// A fresh, empty table (a protected type with state cannot be constructed from another package).
pub func newBuckets(): Buckets {
  return Buckets()
}

val sourceBuckets = Buckets()

// ─── Settings (read per call, strictly) ──────────────────────────────────────
func envText(name: in String): String {
  return Std.Environment.getVarOrDefault(name, "")
}

/// Failures per source per minute before 429 (`CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE`,
/// default 10; exactly `0` disables the per-source throttle).
pub func budget(): Int {
  return CloudAgents.Throttle.budgetFrom(envText("CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE"))
}

/// How many `X-Forwarded-For` entries from the right to skip (`CLOUD_AGENTS_TRUSTED_PROXY_HOPS`,
/// default 1; `0` ignores the header).
pub func hops(): Int {
  return CloudAgents.Throttle.hopsFrom(envText("CLOUD_AGENTS_TRUSTED_PROXY_HOPS"))
}

/// The current request's source key, "" when unknown or the throttle is off.
pub func currentKey(): String {
  if budget() <= 0 {
    return ""
  }
  return CloudAgents.Throttle.sourceKey(CloudAgents.Auth.currentSource(), hops())
}

/// Whether the current request's source has used its budget in this window.
pub func currentlyExceeded(): Bool {
  val key = currentKey()
  if key.length.toInt() == 0 {
    return false
  }
  val now = CloudAgents.KeyCache.nowMillis()
  return CloudAgents.Throttle.isExceeded(sourceBuckets.bucketOf(key, now), now, budget())
}

/// A failed authentication happened for the current request. Returns 0 when it
/// was counted against the source (answer 401 as usual), or the seconds to wait
/// (> 0, also stamped for the `Retry-After` header) when the source was already over
/// its budget (answer 429; nothing more is charged). An unknown source returns 0
/// and is not tracked.
pub func onAuthFailure(): Int {
  val key = currentKey()
  if key.length.toInt() == 0 {
    return 0
  }
  val now = CloudAgents.KeyCache.nowMillis()
  val b = sourceBuckets.bucketOf(key, now)
  if CloudAgents.Throttle.isExceeded(b, now, budget()) {
    val wait = CloudAgents.Throttle.retryAfterSeconds(b, now)
    CloudAgents.Auth.setRetryAfterSeconds(wait)
    return wait
  }
  sourceBuckets.charge(key, now, CloudAgents.Throttle.maxSources())
  return 0
}
