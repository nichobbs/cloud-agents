//! CloudAgents.EgressLines: the collector's payload and the destination rules
//! (docs/egress-policy.md "Collection"). Pure. SECURITY-SENSITIVE: hosts are chosen by the
//! agent, and the platform refuses a whole run report that carries one bad host, so every
//! host is normalised here by the platform's own rules (testamur docs/specs/egress-events.md
//! §7) or replaced by `invalidHost`.
@runtime_checked
package CloudAgents.EgressLines

import Std.Core
import Std.Collections
import Std.Json

/// What a host the platform would refuse is recorded as.
pub val invalidHost = "invalid-host.invalid"

/// The most lines one batch may carry (the collector sends at most 128 KiB).
pub val maxLines = 2000

/// One log line of a verified run. `host` is normalised.
pub record EgressLine {
  pub sessionId: String
  pub runSeq: Int
  pub decision: String
  pub host: String
  pub port: Int
  pub bytes: Long
  pub at: String
  pub failed: Bool
}

/// One batch from the collector. `readThrough` is "" when the read did not reach the end.
pub record EgressBatch {
  pub batch: String
  pub readThrough: String
  pub gap: Bool
  pub lines: List[EgressLine]
  pub applied: List[String]    // revoked refs the collector has written for the proxy
}

extern type IpAddr = "System.Net.IPAddress"

@externTarget("System.Net.IPAddress.Parse")
func ipParse(s: in String): IpAddr = ()

@externInstance
@externTarget("System.Net.IPAddress.ToString")
func ipText(a: in IpAddr): String = ""

@externInstance
@externTarget("System.Net.IPAddress.get_IsIPv4MappedToIPv6")
func ipIsV4Mapped(a: in IpAddr): Bool = false

@externInstance
@externTarget("System.Net.IPAddress.MapToIPv4")
func ipToV4(a: in IpAddr): IpAddr = ()

func canonicalIp(host: in String): Option[String] {
  return try {
    val a = ipParse(host)
    val c = if ipIsV4Mapped(a) { ipToV4(a) } else { a }
    Some(ipText(c))
  } catch Bug as b {
    None
  }
}

func isHostChar(code: in Int): Bool {
  // a-z 0-9 . - _ : [ ]
  return (code >= 97 and code <= 122) or (code >= 48 and code <= 57) or code == 46 or code == 45 or
    code == 95 or code == 58 or code == 91 or code == 93
}

/// The same rules as testamur's `Egress.Model.normaliseHost`: lower-case, one trailing dot
/// removed, at most 253 of `a-z 0-9 . - _ : [ ]`, IP literals in one spelling. `None` when
/// the platform would refuse it.
pub func normaliseHost(raw: in String): Option[String] {
  val n = raw.length
  if n == 0 or n > 254 {
    return None
  }
  var i = 0
  while i < n {
    if raw.codeUnitAt(i) >= 128 {
      return None
    }
    i = i + 1
  }
  var host = raw.toLower()
  if host.endsWith(".") {
    host = host.substring(0, host.length - 1)
  }
  val len = host.length
  if len == 0 or len > 253 or host.startsWith(".") or host.endsWith(".") or host.contains("..") {
    return None
  }
  var colons = 0
  var brackets = false
  var j = 0
  while j < len {
    val code = host.codeUnitAt(j)
    if not isHostChar(code) {
      return None
    }
    if code == 58 {
      colons = colons + 1
    }
    if code == 91 or code == 93 {
      brackets = true
    }
    j = j + 1
  }
  if (colons > 0 and colons < 2) or (brackets and colons == 0) {
    return None
  }
  if colons > 0 {
    val bare = if host.startsWith("[") and host.endsWith("]") { host.substring(1, len - 2) } else { host }
    if bare.contains("[") or bare.contains("]") {
      return None
    }
    return canonicalIp(bare)
  }
  return match canonicalIp(host) { case Some(ip) -> Some(ip); case None -> Some(host) }
}

/// The session and run number a verified proxy user names: `r1.<session>.<seq>.<expiry>`.
pub func parseRunRef(ref: in String): Option[(String, Int)] {
  val parts = ref.split(".")
  if parts.length != 4 or parts[0] != "r1" or parts[1].length == 0 or parts[1].length > 64 {
    return None
  }
  if parts[2] == "-1" {
    return Some((parts[1], -1))
  }
  val n = parts[2].length
  if n == 0 or n > 9 {
    return None
  }
  val seq = digits(parts[2], 0, n)
  return if seq >= 0 { Some((parts[1], seq)) } else { None }
}

// Exactly YYYY-MM-DDTHH:MM:SSZ with in-range fields, so the database cast cannot fail.
func digits(s: in String, from: in Int, count: in Int): Int {
  var acc = 0
  var i = from
  while i < from + count {
    val d = s.codeUnitAt(i) - 48
    if d < 0 or d > 9 {
      return -1
    }
    acc = acc * 10 + d
    i = i + 1
  }
  return acc
}

/// A UTC second-precision timestamp from 1970 on, days 1 to 28 checked exactly and later
/// days only in months that have them.
pub func isTimestamp(s: in String): Bool {
  if s.length != 20 or s.substring(4, 1) != "-" or s.substring(7, 1) != "-" or s.substring(10, 1) != "T" or
    s.substring(13, 1) != ":" or s.substring(16, 1) != ":" or s.substring(19, 1) != "Z" {
    return false
  }
  val year = digits(s, 0, 4)
  val month = digits(s, 5, 2)
  val day = digits(s, 8, 2)
  val hour = digits(s, 11, 2)
  val minute = digits(s, 14, 2)
  val second = digits(s, 17, 2)
  if year < 1970 or month < 1 or month > 12 or day < 1 or hour < 0 or hour > 23 or minute < 0 or minute > 59 or
    second < 0 or second > 59 {
    return false
  }
  val leap = (year % 4 == 0 and year % 100 != 0) or year % 400 == 0
  val last = if month == 2 {
    if leap { 29 } else { 28 }
  } else if month == 4 or month == 6 or month == 9 or month == 11 {
    30
  } else {
    31
  }
  return day <= last
}

func textOf(el: in JsonElement, name: in String): String {
  return match Std.Json.tryGetProperty(el, name) {
    case Some(v) -> if Std.Json.valueKind(v) == 3 { Std.Json.getString(v) } else { "" }
    case None -> ""
  }
}

func longOf(el: in JsonElement, name: in String): Long {
  return match Std.Json.tryGetProperty(el, name) {
    case Some(v) -> match Std.Json.tryGetLong(v) { case Some(n) -> n; case None -> -1i64 }
    case None -> -1i64
  }
}

// A line the collector sent, or None when it names no run or is not well formed.
func lineOf(el: in JsonElement): Option[EgressLine] {
  if Std.Json.valueKind(el) != 1 {
    return None
  }
  val (sessionId, runSeq) = match parseRunRef(textOf(el, "run")) {
    case Some(r) -> r
    case None -> return None
  }
  val decision = textOf(el, "decision")
  val at = textOf(el, "ts")
  if (decision != "allow" and decision != "deny") or not isTimestamp(at) {
    return None
  }
  val port = longOf(el, "port")
  val size = longOf(el, "bytes")
  val (host, verdict) = match normaliseHost(textOf(el, "host")) {
    case Some(h) -> (h, decision)
    case None -> (invalidHost, "invalid")
  }
  return Some(
    EgressLine(
      sessionId = sessionId,
      runSeq = runSeq,
      decision = verdict,
      host = host,
      port = if port >= 0i64 and port <= 65535i64 { port.toInt() } else { 0 },
      bytes = if size >= 0i64 and size <= 1000000000000000i64 { size } else { 0i64 },
      at = at,
      failed = match Std.Json.tryGetProperty(el, "failed") { case Some(v) -> Std.Json.valueKind(v) == 5; case None -> false }
    )
  )
}

func isBatchName(s: in String): Bool {
  val n = s.length
  if n == 0 or n > 64 {
    return false
  }
  var i = 0
  while i < n {
    val c = s.codeUnitAt(i)
    if not ((c >= 48 and c <= 57) or (c >= 97 and c <= 122) or c == 45 or c == 58) {
      return false
    }
    i = i + 1
  }
  return true
}

/// Decode `{"batch":"…","readThrough":"…","gap":false,"lines":[…]}`. Lines that name no run
/// are dropped; a malformed envelope is an error.
pub func decodeBatch(body: in String): Result[EgressBatch, String] {
  val doc = match Std.Json.tryParseJson(body) {
    case Ok(d) -> d
    case Err(_) -> return Err("the body is not JSON")
  }
  defer {
    Std.Json.disposeJson(doc)
  }
  val root = Std.Json.rootElement(doc)
  if Std.Json.valueKind(root) != 1 {
    return Err("the body is not an object")
  }
  val batch = textOf(root, "batch")
  if not isBatchName(batch) {
    return Err("batch is missing or malformed")
  }
  val readThrough = textOf(root, "readThrough")
  if readThrough.length > 0 and not isTimestamp(readThrough) {
    return Err("readThrough is not a timestamp")
  }
  val gap = match Std.Json.tryGetProperty(root, "gap") { case Some(v) -> Std.Json.valueKind(v) == 5; case None -> false }
  val items = match Std.Json.tryGetProperty(root, "lines") {
    case Some(v) -> if Std.Json.valueKind(v) == 2 { v } else { return Err("lines is not an array") }
    case None -> return Err("lines is missing")
  }
  val lines: List[EgressLine] = newList()
  var cur = Std.Json.enumerateArray(items)
  var seen = 0
  while Std.Json.arrayMoveNext(cur) {
    seen = seen + 1
    if seen > maxLines {
      return Err("too many lines")
    }
    match lineOf(Std.Json.arrayCurrent(cur)) {
      case Some(l) -> lines.add(l)
      case None -> ()
    }
  }
  // The revoked refs the collector has written for the proxy.
  val applied: List[String] = newList()
  match Std.Json.tryGetProperty(root, "applied") {
    case Some(v) -> if Std.Json.valueKind(v) == 2 {
      var refs = Std.Json.enumerateArray(v)
      while Std.Json.arrayMoveNext(refs) and applied.count < 1000 {
        val item = Std.Json.arrayCurrent(refs)
        if Std.Json.valueKind(item) == 3 {
          val ref = Std.Json.getString(item)
          match parseRunRef(ref) {
            case Some(_) -> applied.add(ref)
            case None -> ()
          }
        }
      }
    }
    case None -> ()
  }
  return Ok(EgressBatch(batch = batch, readThrough = readThrough, gap = gap, lines = lines, applied = applied))
}
