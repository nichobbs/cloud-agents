//! CloudAgents.Throttle — the pure core of the per-source failed-authentication
//! throttle (docs/auth-throttle.md): strict settings parsing, the derivation of a
//! source key from the (unverified) `X-Forwarded-For` header, and fixed-window
//! bucket arithmetic over an explicit `now`. No clock, environment, lock or
//! request state is read here, so everything is unit-testable;
//! `CloudAgents.SourceThrottle` holds the bounded table and the glue.
//!
//! The source is the `X-Forwarded-For` text. `Lyric.Web`'s request has no peer
//! address, so it is client-controllable whenever no trusted proxy overwrites it
//! (the Caddyfiles in `deploy/` do). Everything below is built so that a forged,
//! rotating or absent value can only make the throttle less effective, never turn
//! it into a lever against other callers:
//! - an absent, malformed or over-long value has NO key (`""`), is never
//!   throttled and shares no bucket with anyone; such callers are limited only by
//!   the global backstop in `CloudAgents.OAuth`;
//! - a key must look like an IP address (hex digits, `.` and `:`), so arbitrary
//!   text cannot create table entries.
@runtime_checked
package CloudAgents.Throttle

import Std.Core
import Std.Parse

/// The length of the fixed window, in milliseconds.
pub func windowMillis(): Long {
  return 60000.toLong()
}

/// Failed authentications one source may make per window before it is refused
/// with 429 (until the window passes).
pub func defaultBudget(): Int {
  return 10
}

/// How many `X-Forwarded-For` entries, counted from the RIGHT, to skip to find the
/// client: 1 means "the rightmost entry is the client" (one trusted proxy, which
/// appends the address it saw: the shipped Caddyfiles).
pub func defaultHops(): Int {
  return 1
}

/// The most distinct source keys held at once.
pub func maxSources(): Int {
  return 4096
}

/// A count setting: unset or empty is `fallback`; exactly digits (at most 6) is
/// that number; anything else (garbage, a sign, spaces, a decimal) is `fallback`,
/// never a silently disabled limit. Only an explicit `0` is zero.
pub func parseCountSetting(raw: in String, fallback: in Int): Int {
  if raw.length.toInt() == 0 or raw.length.toInt() > 6 {
    return fallback
  }
  var n = 0
  var i = 0
  while i < raw.length.toInt() {
    val c = raw.codeUnitAt(i)
    if c < 48 or c > 57 {
      return fallback
    }
    n = n * 10 + (c - 48)
    i = i + 1
  }
  return n
}

/// The per-source budget from `CLOUD_AGENTS_AUTH_FAIL_PER_SOURCE_PER_MINUTE`;
/// `0` disables the per-source throttle (the global backstop still applies).
pub func budgetFrom(raw: in String): Int {
  return parseCountSetting(raw, defaultBudget())
}

/// The hop count from `CLOUD_AGENTS_TRUSTED_PROXY_HOPS`, 0 to 8; `0` means the
/// header is not used (every source is unknown). An out-of-range value is the default.
pub func hopsFrom(raw: in String): Int {
  val n = parseCountSetting(raw, defaultHops())
  if n > 8 {
    return defaultHops()
  }
  return n
}

func isAddrChar(c: in Int): Bool {
  return (c >= 48 and c <= 57) or (c >= 97 and c <= 102) or (c >= 65 and c <= 70) or c == 46 or c == 58
}

/// Whether `s` is shaped like an IPv4 or IPv6 address text: 2 to 45 characters of
/// hex digits, `.` and `:`, with at least one `.` or `:`. Not a full parse: it
/// bounds what can become a key.
pub func looksLikeAddress(s: in String): Bool {
  val n = s.length.toInt()
  if n < 2 or n > 45 {
    return false
  }
  var sep = false
  var i = 0
  while i < n {
    val c = s.codeUnitAt(i)
    if not isAddrChar(c) {
      return false
    }
    if c == 46 or c == 58 {
      sep = true
    }
    i = i + 1
  }
  return sep
}

/// The source key of an `X-Forwarded-For` value: the `hops`-th entry from the
/// right (1 = rightmost), lower-cased, when it looks like an address; otherwise
/// `""`, "unknown". `hops` 0, an empty header or a chain shorter than `hops` is unknown.
pub func sourceKey(forwardedFor: in String, hops: in Int): String {
  if hops <= 0 or forwardedFor.length.toInt() == 0 or forwardedFor.length.toInt() > 1000 {
    return ""
  }
  var entries: slice[String] = []
  var current = ""
  var i = 0
  while i < forwardedFor.length.toInt() {
    val c = forwardedFor.substring(i, 1)
    if c == "," {
      entries = entries.append(current.trim())
      current = ""
    } else {
      current = current + c
    }
    i = i + 1
  }
  entries = entries.append(current.trim())
  val idx = entries.length.toInt() - hops
  if idx < 0 {
    return ""
  }
  val candidate = entries[idx]
  if not looksLikeAddress(candidate) {
    return ""
  }
  return candidate.toLower()
}

/// A fixed window: when it started (epoch ms) and how many failures it holds.
pub record Bucket {
  pub start: Long
  pub count: Int
}

pub func freshBucket(now: in Long): Bucket {
  return Bucket(start = now, count = 0)
}

/// The bucket as of `now`: a window that has passed (or one that starts in the
/// future, a clock that moved backwards) is replaced by a fresh one.
pub func advance(b: in Bucket, now: in Long): Bucket {
  if now < b.start or now - b.start >= windowMillis() {
    return freshBucket(now)
  }
  return b
}

/// The bucket after one more failure at `now`.
pub func charged(b: in Bucket, now: in Long): Bucket {
  val a = advance(b, now)
  return Bucket(start = a.start, count = a.count + 1)
}

/// Whether the source has used its `budget` of failures in the current window.
/// A budget of 0 is "disabled", never exceeded.
pub func isExceeded(b: in Bucket, now: in Long, budget: in Int): Bool {
  if budget <= 0 {
    return false
  }
  return advance(b, now).count >= budget
}

/// Seconds until the window passes, at least 1.
pub func retryAfterSeconds(b: in Bucket, now: in Long): Int {
  val a = advance(b, now)
  val remaining = a.start + windowMillis() - now
  if remaining <= 0.toLong() {
    return 1
  }
  val secs = (remaining + 999.toLong()) / 1000.toLong()
  return secs.toInt()
}

/// The text form held in the table: `<start>:<count>`.
pub func encodeBucket(b: in Bucket): String {
  return toString(b.start) + ":" + toString(b.count)
}

/// The bucket of a stored text, None when it is not one.
pub func decodeBucket(text: in String): Option[Bucket] {
  val i = text.indexOf(":")
  if i <= 0 {
    return None
  }
  val startText = text.substring(0, i)
  val countText = text.substring(i + 1, text.length.toInt() - i - 1)
  val start = match tryParseLong(startText) {
    case Ok(v) -> v
    case Err(_) -> return None
  }
  val count = match tryParseInt(countText) {
    case Ok(v) -> v
    case Err(_) -> return None
  }
  if count < 0 {
    return None
  }
  return Some(value = Bucket(start = start, count = count))
}
