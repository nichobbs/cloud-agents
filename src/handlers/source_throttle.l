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

  /// Start a new generation when the current one is `windowMillis` old (or the clock
  /// went backwards): the current table becomes the previous one, and nothing is
  /// ever cleared earlier than that. The ONE place the rotation happens.
  func rotate(now: in Long): Unit {
    if now < curStart or now - curStart >= CloudAgents.Throttle.windowMillis() {
      prev = cur
      cur = CloudAgents.KeyCache.newTable()
      curStart = now
    }
  }

  /// The stored bucket text for `key`: the current generation first, then the
  /// previous one ("" when untracked). The ONE place the two generations are read.
  func lookup(key: in String): String {
    val inCur = CloudAgents.KeyCache.textIn(cur, key)
    if inCur.length.toInt() > 0 {
      return inCur
    }
    return CloudAgents.KeyCache.textIn(prev, key)
  }

  /// The bucket of `key` as of `now` (fresh when untracked).
  entry bucketOf(key: in String, now: in Long): CloudAgents.Throttle.Bucket {
    rotate(now)
    val text = lookup(key)
    return match CloudAgents.Throttle.decodeBucket(text) {
      case Some(b) -> CloudAgents.Throttle.advance(b, now)
      case None -> CloudAgents.Throttle.freshBucket(now)
    }
  }

  /// ONE atomic step: if `key`'s bucket has used its `budget`, return the seconds to
  /// wait (> 0) and change nothing; otherwise count one failure against it and
  /// return 0. The key is looked up in BOTH generations first, so a heavy source
  /// that is only in the previous generation keeps being charged (and is moved
  /// forward); a key absent from both is refused (not tracked, returns 0) when the
  /// current generation already holds `maxEntries`. A promoted key can take the
  /// current generation past `maxEntries`, so the table holds at most twice that.
  entry chargeOrRefuse(key: in String, now: in Long, budget: in Int, maxEntries: in Int): Int {
    rotate(now)
    val text = lookup(key)
    val known = text.length.toInt() > 0
    val base = match CloudAgents.Throttle.decodeBucket(text) {
      case Some(b) -> CloudAgents.Throttle.advance(b, now)
      case None -> CloudAgents.Throttle.freshBucket(now)
    }
    if CloudAgents.Throttle.isExceeded(base, now, budget) {
      return CloudAgents.Throttle.retryAfterSeconds(base, now)
    }
    if not known and CloudAgents.KeyCache.countIn(cur) >= maxEntries {
      return 0
    }
    val next = CloudAgents.Throttle.charged(base, now)
    CloudAgents.KeyCache.putTextIn(cur, key, CloudAgents.Throttle.encodeBucket(next))
    return 0
  }

  /// Give back one charge (a validation that succeeded was not a failure).
  entry refund(key: in String, now: in Long): Unit {
    rotate(now)
    val text = lookup(key)
    match CloudAgents.Throttle.decodeBucket(text) {
      case Some(b) -> {
        val a = CloudAgents.Throttle.advance(b, now)
        if a.count > 0 {
          CloudAgents.KeyCache.putTextIn(cur, key, CloudAgents.Throttle.encodeBucket(CloudAgents.Throttle.Bucket(start = a.start, count = a.count - 1)))
        }
      }
      case None -> ()
    }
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

/// Whether a failed authentication is credential guessing, the only kind charged to
/// a source: a bad, unknown or revoked credential (or one already throttled). Not
/// charged: a missing bearer, a valid identity refused by policy (not whitelisted)
/// and an unconfigured deployment, which a legitimate client can produce on every poll.
pub func isGuessFailure(e: in CloudAgents.Auth.AuthError): Bool {
  return match e {
    case InvalidToken -> true
    case Throttled -> true
    case MissingToken -> false
    case NotWhitelisted -> false
    case AuthNotConfigured -> false
    case SessionEnded -> false
  }
}

/// A failed credential-guessing authentication happened for the current request.
/// Atomically: 0 means it was counted against the source (answer 401 as usual; or it
/// was counted already by `reserveValidation`), or > 0 the seconds to wait (also stamped
/// for `Retry-After`) because the source had used its budget (answer 429, nothing
/// charged). An unknown source returns 0 and is not tracked.
pub func onAuthFailure(): Int {
  if CloudAgents.Auth.currentThrottleCharged() {
    return 0
  }
  val key = currentKey()
  if key.length.toInt() == 0 {
    return 0
  }
  val wait = sourceBuckets.chargeOrRefuse(key, CloudAgents.KeyCache.nowMillis(), budget(), CloudAgents.Throttle.maxSources())
  if wait > 0 {
    CloudAgents.Auth.setRetryAfterSeconds(wait)
  }
  return wait
}

/// Called before an uncached bearer is validated with GitHub: atomically refuses
/// (> 0 seconds, stamped) when the source has used its budget, otherwise COUNTS the
/// attempt now, before it can reach GitHub, so at most `budget` validations per
/// window start from one source however many run in parallel. `refundValidation` gives
/// the charge back when the bearer turns out valid.
pub func reserveValidation(): Int {
  val key = currentKey()
  if key.length.toInt() == 0 {
    return 0
  }
  val wait = sourceBuckets.chargeOrRefuse(key, CloudAgents.KeyCache.nowMillis(), budget(), CloudAgents.Throttle.maxSources())
  if wait > 0 {
    CloudAgents.Auth.setRetryAfterSeconds(wait)
    return wait
  }
  CloudAgents.Auth.setThrottleCharged(true)
  return 0
}

/// The reserved validation succeeded: it was not a failed attempt.
pub func refundValidation(): Unit {
  if not CloudAgents.Auth.currentThrottleCharged() {
    return
  }
  val key = currentKey()
  if key.length.toInt() > 0 {
    sourceBuckets.refund(key, CloudAgents.KeyCache.nowMillis())
  }
  CloudAgents.Auth.setThrottleCharged(false)
}

/// The startup log line for the throttle's configuration.
pub func bannerFor(budgetValue: in Int, hopsValue: in Int): String {
  if budgetValue <= 0 {
    return "NOTE: the per-source failed-authentication throttle is disabled (CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE=0); only the global backstop applies"
  }
  if hopsValue <= 0 {
    return "NOTE: per-source failed-authentication throttle: X-Forwarded-For is ignored (CLOUD_AGENTS_TRUSTED_PROXY_HOPS=0), so no source is identified and only the global backstop applies"
  }
  return "NOTE: per-source failed-authentication throttle: " + toString(budgetValue) +
    " guessed credentials per source per minute; the source is entry " + toString(hopsValue) +
    " from the right of X-Forwarded-For, which must be set by a proxy you control (docs/auth-throttle.md)"
}

pub func banner(): String {
  return bannerFor(budget(), hops())
}
