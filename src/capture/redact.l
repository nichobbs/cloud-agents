//! CloudAgents.Capture.Redact — redact-then-chain for captured stream-json lines
//! (docs/capture-redaction.md §2.1). Pure.
//!
//! A line is NEVER run through `Ledger.Redact` as raw JSON text: its unquoted-value
//! rule would swallow a closing quote and break the structure. Instead a small
//! tokenizer finds the string literals, each is decoded one level, redacted as
//! text, and only a string that CHANGED is re-encoded and spliced back, so every
//! other byte of the line (and every clean line, whole) stays exactly as written.
//!
//! Decoding is deliberately partial: `\"`, `\n`, `\t`, `\r`, `\/` and a `\u00XX` escape of
//! printable ASCII (other than `"` and `\`) are decoded, so a token written with escapes is
//! still seen; `\\`, every other `\uXXXX` (and `\b`, `\f`) stay as written. That keeps the pass
//! total (a lone surrogate, a control character or `\u0000` is never materialised, so nothing
//! can throw or reach Postgres as a NUL) and keeps the round trip exact: a backslash in the decoded
//! text always begins a preserved escape, so re-encoding copies it with its next
//! character untouched.
//!
//! Key awareness: when an object key is a secret name (`isSecretKeyName`), its
//! string value is replaced whole; `{"name":"DB_PASSWORD","value":"..."}` pairs
//! (a secret-named `name`/`key` and a `value`, in either order) are covered the same way.
//! Values under structural keys (`signature`, `data`, ids) skip the high-entropy
//! rule only.
//!
//! Fail closed: a line over the size cap, or one that throws, is never stored raw;
//! it becomes `{"type":"redaction_failed"}` and the chain goes on.
package CloudAgents.Capture.Redact

import Std.Core
import CloudAgents.Ledger.Redact

/// One redacted line: what to chain, one kind per replacement, and whether the
/// fail-closed placeholder had to be used.
pub record RedactedLine {
  pub line: String
  pub kinds: slice[String]
  pub failed: Bool
}

/// Bumped with any change to what a rule redacts (docs/capture-redaction.md §3).
pub func redactionVersion(): Int {
  return 2
}

/// Lines longer than this are not scanned (docs/capture-redaction.md §2.1 item 7).
pub func maxLineChars(): Int {
  return 1048576
}

pub func failedPlaceholder(): String {
  return "{\"type\":\"redaction_failed\"}"
}

pub func failedKind(): String {
  return "redaction-failed"
}

func unchanged(line: in String): RedactedLine {
  return RedactedLine(line = line, kinds = [], failed = false)
}

func failClosed(): RedactedLine {
  return RedactedLine(line = failedPlaceholder(), kinds = [failedKind()], failed = true)
}

/// `line` with every secret replaced, structure intact. Total, pure, idempotent.
pub func redactLine(line: in String): RedactedLine {
  if line.length.toInt() > maxLineChars() {
    return failClosed()
  }
  return try {
    redactLineUnchecked(line)
  } catch Bug as b {
    failClosed()
  }
}

func redactLineUnchecked(line: in String): RedactedLine {
  val n = line.length.toInt()
  var first = 0
  while first < n and isSpaceCode(line.codeUnitAt(first)) {
    first = first + 1
  }
  if first >= n {
    return unchanged(line)
  }
  val c0 = line.codeUnitAt(first)
  if c0 != 123 and c0 != 91 {
    // Not a JSON object or array (a stderr line, a truncated line): raw text.
    return rawRedact(line)
  }
  val r = redactJson(line)
  if r.valid {
    return RedactedLine(line = r.line, kinds = r.kinds, failed = false)
  }
  return rawRedact(line)
}

func rawRedact(line: in String): RedactedLine {
  val h = redactTextHits(line)
  if h.kinds.length.toInt() == 0 {
    return unchanged(line)
  }
  return RedactedLine(line = h.text, kinds = h.kinds, failed = false)
}

// ─── Character codes ─────────────────────────────────────────────────────────
func isSpaceCode(c: in Int): Bool {
  return c == 32 or c == 9 or c == 10 or c == 13
}

// ─── Partial decode / encode of one string's content ─────────────────────────
/// `\"` `\n` `\t` `\r` `\/` and `\u00XX` for printable ASCII (except `"` and `\`) decoded; every other escape (`\\`, other `\uXXXX`, `\b`, `\f`) kept as written.
func decodeLight(content: in String): String {
  if not content.contains("\\") {
    return content
  }
  var acc = ""
  var copyFrom = 0
  var i = 0
  val n = content.length.toInt()
  while i < n {
    if content.codeUnitAt(i) == 92 {
      if i + 1 >= n {
        i = i + 1
      } else {
        val e = content.codeUnitAt(i + 1)
        var rep = ""
        var width = 2
        if e == 117 {
          val ch = printableEscape(content, i)
          if ch != "" {
            rep = ch
            width = 6
          }
        } else if e == 34 {
          rep = "\""
        } else if e == 110 {
          rep = "\n"
        } else if e == 116 {
          rep = "\t"
        } else if e == 114 {
          rep = "\r"
        } else if e == 47 {
          rep = "/"
        }
        if rep != "" {
          acc = acc + content.substring(copyFrom, i - copyFrom) + rep
          copyFrom = i + width
        }
        i = i + width
      }
    } else {
      i = i + 1
    }
  }
  return acc + content.substring(copyFrom, n - copyFrom)
}

val digitChars: String = "0123456789"
val upperChars: String = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
val lowerChars: String = "abcdefghijklmnopqrstuvwxyz"

func hexValue(c: in Int): Int {
  if c >= 48 and c <= 57 {
    return c - 48
  }
  if c >= 97 and c <= 102 {
    return c - 87
  }
  if c >= 65 and c <= 70 {
    return c - 55
  }
  return -1
}

/// The printable ASCII characters U+0020 to U+007E in code order, with `?` standing in for the two that are never decoded (`"` at 34 and `\` at 92).
func asciiTable(): String {
  return " !?#$%&'()*+,-./" + digitChars + ":;<=>?@" + upperChars + "[?]^_`" + lowerChars + "{|}~"
}

/// The character of a `\u00XX` escape at `i` when it is printable ASCII other than `"` and `\`, else "".
/// `"` and `\` stay escaped so the structure and the round trip are exact; everything else is safe to
/// materialise, and a token written with such escapes would otherwise hide from every rule
/// (docs/capture-redaction.md §7). Control characters and non-ASCII escapes are never decoded.
func printableEscape(content: in String, i: in Int): String {
  if i + 6 > content.length.toInt() or content.codeUnitAt(i + 2) != 48 or content.codeUnitAt(i + 3) != 48 {
    return ""
  }
  val hi = hexValue(content.codeUnitAt(i + 4))
  val lo = hexValue(content.codeUnitAt(i + 5))
  if hi < 0 or lo < 0 {
    return ""
  }
  val code = hi * 16 + lo
  if code < 32 or code > 126 or code == 34 or code == 92 {
    return ""
  }
  return asciiTable().substring(code - 32, 1)
}

/// The inverse of `decodeLight` on its own output: `"`, newline, tab and carriage
/// return are escaped; a backslash begins a preserved escape and is copied with the
/// character after it (a trailing lone backslash is doubled).
func encodeLight(decoded: in String): String {
  var acc = ""
  var copyFrom = 0
  var i = 0
  val n = decoded.length.toInt()
  while i < n {
    val c = decoded.codeUnitAt(i)
    if c == 92 {
      if i + 1 >= n {
        acc = acc + decoded.substring(copyFrom, i - copyFrom) + "\\\\"
        copyFrom = i + 1
      }
      i = i + 2
    } else if c == 34 or c == 10 or c == 9 or c == 13 {
      val rep = if c == 34 { "\\\"" } else if c == 10 { "\\n" } else if c == 9 { "\\t" } else { "\\r" }
      acc = acc + decoded.substring(copyFrom, i - copyFrom) + rep
      copyFrom = i + 1
      i = i + 1
    } else {
      i = i + 1
    }
  }
  if copyFrom < n {
    acc = acc + decoded.substring(copyFrom, n - copyFrom)
  }
  return acc
}

// ─── The structural pass ─────────────────────────────────────────────────────
record JsonPass {
  pub valid: Bool
  pub line: String
  pub kinds: slice[String]
}

/// Keys whose string values are structure (base64 signatures, opaque ids), judged
/// without the high-entropy rule. Every other rule still applies to them.
func entropyExempt(key: in String): Bool {
  return key == "signature" or key == "data" or key == "uuid" or key == "session_id" or key == "tool_use_id" or key == "id" or key == "parent_tool_use_id"
}

/// Keys that name a variable in a `{"name":"X","value":"..."}` pair.
func namesVariable(key: in String): Bool {
  return key == "name" or key == "key" or key == "variable" or key == "env_name"
}

/// What `secretNameAhead` found, and how many characters it read.
record Lookahead {
  pub found: Bool
  pub cost: Int
}

/// Whether the object that holds the string value ending just before `from` also has a secret-named
/// `name`/`key`/`variable` entry later on (`{"value":"x","name":"DB_PASSWORD"}`). It reads to the end of
/// that object, at most `limit` characters; a longer read gives up and reports `found = true`, so a
/// pathological line redacts too much, never too little, and the whole pass stays linear.
func secretNameAhead(line: in String, from: in Int, limit: in Int): Lookahead {
  val n = line.length.toInt()
  var depth = 0
  var i = from
  var pendingName = false
  var lastKeyAhead = ""
  while i < n {
    if i - from > limit {
      return Lookahead(found = true, cost = i - from)
    }
    val c = line.codeUnitAt(i)
    if c == 34 {
      var j = i + 1
      while j < n and line.codeUnitAt(j) != 34 {
        if line.codeUnitAt(j) == 92 {
          j = j + 2
        } else {
          j = j + 1
        }
      }
      if j >= n {
        return Lookahead(found = false, cost = n - from)
      }
      if depth == 0 {
        var k = j + 1
        while k < n and isSpaceCode(line.codeUnitAt(k)) {
          k = k + 1
        }
        val content = line.substring(i + 1, j - i - 1)
        if k < n and line.codeUnitAt(k) == 58 {
          lastKeyAhead = decodeLight(content)
        } else {
          if namesVariable(lastKeyAhead) and isSecretKeyName(decodeLight(content)) {
            return Lookahead(found = true, cost = j - from)
          }
          lastKeyAhead = ""
        }
      }
      i = j + 1
    } else {
      if c == 123 or c == 91 {
        depth = depth + 1
      } else if c == 125 or c == 93 {
        if depth == 0 {
          return Lookahead(found = false, cost = i - from)
        }
        depth = depth - 1
      } else if c == 44 and depth == 0 {
        lastKeyAhead = ""
      }
      i = i + 1
    }
  }
  return Lookahead(found = false, cost = n - from)
}

func redactJson(line: in String): JsonPass {
  val n = line.length.toInt()
  var acc = ""
  var kinds: slice[String] = []
  var copyFrom = 0
  var lastKey = ""
  var keyIsSecret = false
  var secretNamePending = false
  // Depth inside an object or array that is the value of a secret-named key: every string in it is redacted whole.
  var secretDepth = 0
  // Characters the `value`-before-`name` lookahead may read in total on this line.
  var lookBudget = n * 2 + 4096
  var i = 0
  while i < n {
    val c = line.codeUnitAt(i)
    if c == 34 {
      var j = i + 1
      while j < n and line.codeUnitAt(j) != 34 {
        if line.codeUnitAt(j) == 92 {
          j = j + 2
        } else {
          j = j + 1
        }
      }
      if j >= n {
        return JsonPass(valid = false, line = line, kinds = [])
      }
      val content = line.substring(i + 1, j - i - 1)
      var k = j + 1
      while k < n and isSpaceCode(line.codeUnitAt(k)) {
        k = k + 1
      }
      val isKey = k < n and line.codeUnitAt(k) == 58
      val decoded = decodeLight(content)
      var replaced = decoded
      if isKey {
        // A key is rewritten only when its own text matches a token rule.
        val h = redactTextHitsNoEntropy(decoded)
        if h.kinds.length.toInt() > 0 {
          replaced = h.text
          kinds = concat(kinds, h.kinds)
        }
        lastKey = decoded
        keyIsSecret = isSecretKeyName(decoded)
      } else {
        var nameAhead = false
        if lastKey == "value" and not keyIsSecret and secretDepth == 0 and not secretNamePending and decoded.length.toInt() >= 4 and not isPlaceholder(decoded) {
          // `{"value":"...","name":"DB_PASSWORD"}`: the name may come after the value.
          val look = secretNameAhead(line, j + 1, lookBudget)
          lookBudget = lookBudget - look.cost
          if lookBudget < 0 {
            lookBudget = 0
          }
          nameAhead = look.found
        }
        val wholeValue = keyIsSecret or secretDepth > 0 or (secretNamePending and lastKey == "value") or nameAhead
        if wholeValue and decoded.length.toInt() >= 4 and not isPlaceholder(decoded) {
          replaced = "[redacted:secret]"
          kinds = kinds.append("secret")
        } else if not wholeValue {
          val h = if entropyExempt(lastKey) { redactTextHitsNoEntropy(decoded) } else { redactTextHits(decoded) }
          if h.kinds.length.toInt() > 0 {
            replaced = h.text
            kinds = concat(kinds, h.kinds)
          }
        }
        if namesVariable(lastKey) and isSecretKeyName(decoded) {
          secretNamePending = true
        }
        lastKey = ""
        keyIsSecret = false
      }
      if replaced != decoded {
        acc = acc + line.substring(copyFrom, i + 1 - copyFrom) + encodeLight(replaced)
        copyFrom = j
      }
      i = j + 1
    } else {
      if c == 123 or c == 91 {
        if secretDepth > 0 {
          secretDepth = secretDepth + 1
        } else if keyIsSecret {
          secretDepth = 1
        }
      } else if (c == 125 or c == 93) and secretDepth > 0 {
        secretDepth = secretDepth - 1
      }
      if c == 123 or c == 125 {
        secretNamePending = false
        lastKey = ""
        keyIsSecret = false
      } else if c == 44 or c == 91 or c == 93 {
        lastKey = ""
        keyIsSecret = false
      }
      i = i + 1
    }
  }
  if copyFrom == 0 {
    return JsonPass(valid = true, line = line, kinds = kinds)
  }
  return JsonPass(valid = true, line = acc + line.substring(copyFrom, n - copyFrom), kinds = kinds)
}

func concat(a: in slice[String], b: in slice[String]): slice[String] {
  var merged = a
  var i = 0
  while i < b.length.toInt() {
    merged = merged.append(b[i])
    i = i + 1
  }
  return merged
}
