//! Offline tests for secret redaction on the capture path (docs/capture-redaction.md §2, §9):
//! redact-then-chain keeps lines valid JSON with an unchanged `type`, never stores the
//! planted values, leaves clean fixtures byte-identical, fails closed, and keeps the
//! hash chain verifiable.
@test_module
package CloudAgents.CaptureRedactTests

import Std.Core
import Std.Collections
import Std.File
import Std.Testing
import CloudAgents.Capture
import CloudAgents.Capture.Redact
import CloudAgents.Capture.Render
import CloudAgents.Text
import extern System.Text.Encoding as Encoding

@externStatic
@externTarget("System.Text.Encoding.get_UTF8")
func utf8Encoding(): Encoding = ()

@externInstance
@externTarget("System.Text.Encoding.GetString")
func utf8FromBytes(enc: in Encoding, bytes: in slice[Byte]): String = ""

func readFixture(path: in String): String {
  return match Std.File.readBytes(path) {
    case Ok(bytes) -> utf8FromBytes(utf8Encoding(), bytes)
    case Err(_) -> ""
  }
}

val ghp = "ghp_abcdefghijklmnopqrstuvwxyz0123"
val akia = "AKIAABCDEFGHIJKLMNOP"

func toolResult(content: in String): String {
  return "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_01ABC\",\"content\":\"" + content + "\"}]}}"
}

func lineKinds(line: in String): slice[String] {
  return redactLine(line).kinds
}

func typeOfPayload(line: in String): String {
  val b = parseStreamJson(line, 0.toLong(), "")
  return b.events[0].eventType
}

test "an env dump in a tool result is redacted and the line stays valid JSON of the same type" {
  val line = toolResult("GITHUB_TOKEN=" + ghp + "\\nMY_TOKEN=abcd1234efgh\\nHOME=/root")
  val r = redactLine(line)
  assertTrue(not r.line.contains(ghp), "the token is gone")
  assertTrue(not r.line.contains("abcd1234efgh"), "the second value is gone")
  assertTrue(r.line.contains("HOME=/root"), "clean text stays")
  assertEqual(typeOfPayload(r.line), "user", "type is read from the redacted line")
  assertTrue(r.kinds.length.toInt() >= 2, "both hits are reported")
  assertEqual(redactLine(r.line).line, r.line, "idempotent")
}

test "a secret ending a string does not swallow the closing quote" {
  val line = "{\"type\":\"result\",\"result\":\"set MY_TOKEN=abcd1234efgh\"}"
  val r = redactLine(line)
  assertEqual(r.line, "{\"type\":\"result\",\"result\":\"set MY_TOKEN=[redacted:secret]\"}", "exact output")
  assertEqual(typeOfPayload(r.line), "result", "still typed")
}

test "a token after an escaped newline and a quote inside a secret value are caught" {
  val line = "{\"type\":\"assistant\",\"text\":\"keys:\\n" + akia + "\\n\",\"password\":\"a\\\"bSECRETTAIL1\"}"
  val r = redactLine(line)
  assertTrue(not r.line.contains(akia), "AWS key id after \\n")
  assertTrue(not r.line.contains("SECRETTAIL1"), "the tail after an escaped quote")
  assertEqual(typeOfPayload(r.line), "assistant", "still typed")
}

test "a PEM block spread over escaped newlines is redacted" {
  val line = toolResult("-----BEGIN PRIVATE KEY-----\\nMIIEvQIBADANBgkq\\nhkiG9w0BAQEFAASC\\n-----END PRIVATE KEY-----\\n")
  val r = redactLine(line)
  assertTrue(not r.line.contains("MIIEvQIBADANBgkq"), "key material gone")
  assertTrue(r.line.contains("[redacted:private-key]"), "marker present")
  assertEqual(typeOfPayload(r.line), "user", "still typed")
}

test "a secret-named key redacts its whole value, and name/value pairs are covered" {
  val a = redactLine("{\"type\":\"system\",\"password\":\"hunter22 with spaces\"}")
  assertEqual(a.line, "{\"type\":\"system\",\"password\":\"[redacted:secret]\"}", "secret-named key")
  val b = redactLine("{\"type\":\"system\",\"env\":[{\"name\":\"DB_PASSWORD\",\"value\":\"hunter2hunter2\"}]}")
  assertTrue(not b.line.contains("hunter2hunter2"), "name/value pair")
  val c = redactLine("{\"type\":\"result\",\"usage\":{\"input_tokens\":120,\"max_tokens\":4096}}")
  assertEqual(c.line, "{\"type\":\"result\",\"usage\":{\"input_tokens\":120,\"max_tokens\":4096}}", "token counts are not secrets")
}

test "lone surrogates and NUL escapes survive untouched, and a secret next to them is still caught" {
  val line = "{\"type\":\"assistant\",\"text\":\"x \\ud83d y \\u0000 z " + ghp + "\"}"
  val r = redactLine(line)
  assertTrue(r.line.contains("\\ud83d"), "the lone surrogate escape is kept as written")
  assertTrue(r.line.contains("\\u0000"), "the NUL escape is kept as written")
  assertTrue(not r.line.contains(ghp), "the token is gone")
  assertTrue(not r.failed, "not a failure")
}

test "a clean line is returned byte for byte, escapes and all" {
  val line = "{\"type\":\"assistant\",\"text\":\"caf\\u00e9 <b>\\/path\\\\ \\\"q\\\" \\t tab\"}"
  val r = redactLine(line)
  assertEqual(r.line, line, "unchanged")
  assertEqualInt(r.kinds.length.toInt(), 0, "no kinds")
}

test "signature and id strings are exempt from the entropy rule only" {
  val sig = "EqgCCqgBCBEYAipAZtq3suUkIPhI1c9IEKC2c3eOabcdefghijklmnopqrstuvwxyz0123456789ABCDEF=="
  val line = "{\"type\":\"assistant\",\"signature\":\"" + sig + "\",\"note\":\"" + ghp + "\"}"
  val r = redactLine(line)
  assertTrue(r.line.contains(sig), "the signature is kept")
  assertTrue(not r.line.contains(ghp), "a token elsewhere is not")
  val tok = redactLine("{\"type\":\"assistant\",\"id\":\"" + ghp + "\"}")
  assertTrue(not tok.line.contains(ghp), "the other rules still apply under an exempt key")
}

test "a line that is not JSON is redacted as text, and a cut-off PEM block goes to the end" {
  val r = redactLine("fatal: could not read from https://bob:pa55word@host/x.git")
  assertEqual(r.line, "fatal: could not read from https://[redacted:credentials]@host/x.git", "stderr line")
  val cut = redactLine("{\"type\":\"user\",\"content\":\"-----BEGIN PRIVATE KEY-----\\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7VJTUt9Us8cKjMzEfYyjiWA4R4/M2bS1GB4t7")
  assertTrue(not cut.line.contains("MIIEvQIBADANBgkq"), "truncated JSON line")
}

test "an oversize line fails closed with a placeholder and the chain continues" {
  var big = "{\"type\":\"user\",\"x\":\"a"
  var k = 0
  while k < 21 {
    big = big + big
    k = k + 1
  }
  val r = redactLine(big)
  assertTrue(r.failed, "failed")
  assertEqual(r.line, failedPlaceholder(), "placeholder")
  val b = parseStreamJson(big + "\n" + toolResult("ok"), 0.toLong(), "")
  assertEqualInt(b.events.length.toInt(), 2, "both lines are events")
  assertTrue(verifyChain(b.events, ""), "chain verifies")
  assertEqual(b.detections[0].kind, "redaction-failed", "reported")
}

test "the chain is over the redacted payload, persists in order, and verifies" {
  val ndjson = toolResult("A=" + ghp) + "\n" + toolResult("clean") + "\n" + toolResult("GITHUB_TOKEN=abcd1234efgh") + "\n"
  val b = parseStreamJson(ndjson, 0.toLong(), "")
  assertEqualInt(b.events.length.toInt(), 3, "three events")
  assertTrue(verifyChain(b.events, ""), "verifies")
  assertTrue(not b.events[0].payload.contains(ghp), "payload is redacted")
  assertEqualInt(b.detections.length.toInt(), 2, "events 0 and 2 have hits")
  assertEqualInt(b.detections[0].seq.toInt(), 0, "first seq")
  assertEqualInt(b.detections[1].seq.toInt(), 2, "second seq")
  // chunked == whole, with detections
  val first = parseStreamJson(toolResult("A=" + ghp) + "\n", 0.toLong(), "")
  val rest = parseStreamJson(toolResult("clean") + "\n" + toolResult("GITHUB_TOKEN=abcd1234efgh") + "\n", first.nextSeq, first.lastHash)
  assertEqual(rest.lastHash, b.lastHash, "chunked parse ends at the same hash")
}

test "display text carries the marker, not the secret, and the terminal result is kept" {
  val ndjson = "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"use token " + ghp + " here\"}]}}\n" + "{\"type\":\"result\",\"result\":\"done MY_TOKEN=abcd1234efgh\"}"
  val d = renderLogDelta(ndjson, 0, 0.toLong(), "", true)
  assertTrue(not d.displayText.contains(ghp), "no token in the visible text")
  assertTrue(d.displayText.contains("[redacted:github-token]"), "marker in the visible text")
  assertEqual(d.events[1].eventType, "result", "the terminal result line is still typed")
  assertTrue(d.events[1].payload.contains("done MY_TOKEN=[redacted:secret]"), "result line survives with the marker")
  assertEqualInt(d.detections.length.toInt(), 2, "both reported")
}

test "the three checked-in fixtures are byte-identical with zero detections" {
  val paths: slice[String] = [
    "tests/fixtures/stream-json/simple-turn.ndjson",
    "tests/fixtures/stream-json/tool-use-turn.ndjson",
    "tests/fixtures/stream-json/live-edit-turn.ndjson"
  ]
  var i = 0
  while i < paths.length.toInt() {
    val text = readFixture(paths[i])
    assertTrue(text.length.toInt() > 0, "fixture loads: " + paths[i])
    val red = parseStreamJson(text, 0.toLong(), "")
    val raw = parseStreamJsonVerbatim(text, 0.toLong(), "")
    assertEqualInt(red.detections.length.toInt(), 0, "no detections: " + paths[i])
    assertEqual(red.lastHash, raw.lastHash, "same chain: " + paths[i])
    assertEqualInt(red.events.length.toInt(), raw.events.length.toInt(), "same events: " + paths[i])
    i = i + 1
  }
}

// ── Only src/capture/ may call the verbatim parse (docs/capture-redaction.md §2.2, §9.9) ──
@externStatic
@externTarget("System.IO.Directory.GetFiles")
func dirFiles(path: in String, pattern: in String): slice[String] = []

@externStatic
@externTarget("System.IO.Directory.GetDirectories")
func dirDirs(path: in String): slice[String] = []

func filesUnder(dir: in String, depth: in Int): slice[String] {
  var found = dirFiles(dir, "*.l")
  if depth > 6 {
    return found
  }
  val subs = dirDirs(dir)
  var i = 0
  while i < subs.length.toInt() {
    val inner = filesUnder(subs[i], depth + 1)
    var k = 0
    while k < inner.length.toInt() {
      found = found.append(inner[k])
      k = k + 1
    }
    i = i + 1
  }
  return found
}

test "nothing outside src/capture calls the verbatim parse" {
  val files = filesUnder("src", 0)
  assertTrue(files.length.toInt() > 50, "the source tree is listed")
  var offenders = ""
  var i = 0
  while i < files.length.toInt() {
    val path = files[i]
    if not path.contains("src/capture/") {
      val text = readFixture(path)
      if text.contains("parseStreamJsonVerbatim") {
        offenders = offenders + " " + path
      }
    }
    i = i + 1
  }
  assertEqual(offenders, "", "files calling parseStreamJsonVerbatim")
}

test "a secret-named key redacts every string in an array or object value" {
  val a = redactLine("{\"type\":\"system\",\"tokens\":[\"plain\"],\"api_token\":[\"first-secret-1\",\"second-secret-2\"],\"after\":\"fine\"}")
  assertTrue(not a.line.contains("first-secret-1"), "first element")
  assertTrue(not a.line.contains("second-secret-2"), "second element")
  assertTrue(a.line.contains("\"after\":\"fine\""), "the key after the container is untouched")
  assertTrue(a.line.contains("\"tokens\":[\"plain\"]"), "a non-secret key keeps its array")
  val o = redactLine("{\"type\":\"system\",\"credentials\":{\"user\":\"alice\",\"pass\":\"hunter22secret\"},\"x\":\"y\"}")
  assertTrue(not o.line.contains("hunter22secret"), "nested object value")
  assertTrue(o.line.contains("\"x\":\"y\""), "sibling after the object")
  assertEqual(typeOfPayload(o.line), "system", "still typed")
}

test "a token written with printable-ASCII unicode escapes is still caught" {
  val line = "{\"type\":\"assistant\",\"text\":\"k=\\u0067hp_Zq3Xk9Lm2Vb7Nc4Rt8Yw1Hd6Fs5Gj0Pa2Ue and \\u00e9\"}"
  val r = redactLine(line)
  assertTrue(not r.line.contains("Zq3Xk9Lm2Vb7Nc4Rt8Yw1Hd6Fs5Gj0Pa2Ue"), "the token is gone")
  assertTrue(r.line.contains("\\u00e9"), "a non-ASCII escape is left as written")
  assertEqual(typeOfPayload(r.line), "assistant", "still typed")
  val clean = "{\"type\":\"assistant\",\"text\":\"a\\u0041b \\u0022q\\u0022\"}"
  assertEqual(redactLine(clean).line, clean, "a clean line with escapes is byte-identical")
}

test "cloud-agents#1404: a token written with escaped punctuation is caught; control and structural escapes stay" {
  val esc = "{\"type\":\"assistant\",\"text\":\"key Zk9QmT3v\\u002fLp7Rw2Xy5Bn8\\u002bCd1Fg4Hj6Ks0Ae end\"}"
  val r = redactLine(esc)
  assertTrue(not r.line.contains("Zk9QmT3v"), "the escaped-slash base64 secret is gone")
  assertTrue(r.line.contains("[redacted:high-entropy]"), "marker present")
  val upper = redactLine("{\"type\":\"assistant\",\"text\":\"\\u0041KIAABCDEFGHIJKLMNOP\"}")
  assertTrue(not upper.line.contains("KIAABCDEFGHIJKLMNOP"), "an escaped first letter of an AWS key id")
  val pwd = redactLine("{\"type\":\"assistant\",\"text\":\"db_password\\u003dhunter22x\"}")
  assertTrue(not pwd.line.contains("hunter22x"), "an escaped = after a secret-named key")
  val kept = "{\"type\":\"assistant\",\"text\":\"bell \\u0007 backslash \\u005c quote \\u0022 nbsp \\u00a0\"}"
  assertEqual(redactLine(kept).line, kept, "control, backslash, quote and non-ASCII escapes are neither decoded nor changed")
  assertEqual(redactLine(r.line).line, r.line, "idempotent")
}

test "cloud-agents#1403: a secret name after its value, plural names, and nested values are covered" {
  val rev = redactLine("{\"type\":\"system\",\"env\":[{\"value\":\"correct horse\",\"name\":\"DB_PASSWORD\"},{\"name\":\"HOME\",\"value\":\"/root/work\"}]}")
  assertTrue(not rev.line.contains("correct horse"), "value before a secret-named name")
  assertTrue(rev.line.contains("\"value\":\"/root/work\""), "an ordinary pair keeps its value")
  val plural = redactLine("{\"type\":\"system\",\"secrets\":[\"hunter2hunter2\"],\"passwords\":{\"a\":\"hunter3hunter3\"}}")
  assertTrue(not plural.line.contains("hunter2hunter2"), "an array under secrets")
  assertTrue(not plural.line.contains("hunter3hunter3"), "an object under passwords")
  val obj = redactLine("{\"type\":\"system\",\"token\":{\"v\":\"hunter4hunter4\"}}")
  assertTrue(not obj.line.contains("hunter4hunter4"), "an object under token")
  // A name that belongs to a nested or sibling object does not pair with this value.
  val other = "{\"type\":\"system\",\"a\":{\"value\":\"plain words here\"},\"b\":{\"name\":\"DB_PASSWORD\"}}"
  assertEqual(redactLine(other).line, other, "a name in another object is not this value's name")
  val nested = "{\"type\":\"system\",\"value\":\"plain words here\",\"meta\":{\"name\":\"DB_PASSWORD\"}}"
  assertEqual(redactLine(nested).line, nested, "a nested name is not this object's name")
  assertEqual(typeOfPayload(rev.line), "system", "still typed")
  assertEqual(redactLine(rev.line).line, rev.line, "idempotent")
}

test "the value-before-name lookahead stays bounded and does not touch ordinary pairs" {
  var big = "{\"type\":\"system\",\"items\":["
  var i = 0
  while i < 20000 {
    big = big + "{\"value\":\"plain text\",\"name\":\"title\"},"
    i = i + 1
  }
  big = big + "{}]}"
  assertEqual(redactLine(big).line, big, "20000 ordinary pairs are left byte for byte")
  // Deeply nested values: the lookahead budget runs out and the pass over-redacts rather than going quadratic.
  var deep = "{\"type\":\"system\","
  var d = 0
  while d < 3000 {
    deep = deep + "\"value\":\"abcdefgh\",\"x\":{"
    d = d + 1
  }
  val dr = redactLine(deep)
  assertFalse(dr.failed, "returns without failing closed")
  // Fail closed once the budget is spent (#1488): an early value is read in full and left alone, a late one is
  // redacted because the lookahead gave up (`found = true`). If that fallback regressed, no value would be redacted.
  assertTrue(dr.line.startsWith("{\"type\":\"system\",\"value\":\"abcdefgh\",\"x\":{"), "an early value is left alone")
  assertTrue(dr.line.contains("\"value\":\"[redacted:secret]\""), "a late value is redacted once the lookahead budget is gone")
  assertTrue(dr.line.length.toInt() <= deep.length.toInt() + 9 * 3000, "and each value grows by at most the 9 characters of its replacement")
}

test "signal aggregation: one target per batch with kinds in first-seen order and summed counts" {
  assertEqual(detectionTarget("s1", []), "", "no detections, no target")
  val ds = [
    Detection(seq = 5.toLong(), kind = "github-token", count = 1),
    Detection(seq = 3.toLong(), kind = "secret", count = 2),
    Detection(seq = 9.toLong(), kind = "github-token", count = 3)
  ]
  assertEqual(detectionTarget("s1", ds), "session:s1;seq:3-9;kinds:github-token:4,secret:2", "range and sums")
  assertEqual(detectionTarget("s1", [Detection(seq = 7.toLong(), kind = "redaction-failed", count = 1)]), "session:s1;seq:7-7;kinds:redaction-failed:1", "a single detection")
  val b = parseStreamJson("{\"type\":\"user\",\"x\":\"GITHUB_TOKEN=" + ghp + "\"}\n", 0.toLong(), "")
  val t = detectionTarget("s1", b.detections)
  assertTrue(t.contains("kinds:"), "a real detection yields a target")
  assertTrue(not t.contains(ghp), "no value in the target")
}

test "the per-run cap records 20 batches, warns once on the next, then only counts" {
  assertEqualInt(maxSecretSignalsPerRun(), 20, "cap")
  assertEqual(signalDecision(0), "record", "first")
  assertEqual(signalDecision(19), "record", "last recorded")
  assertEqual(signalDecision(20), "warn", "first past the cap")
  assertEqual(signalDecision(21), "count", "silent after")
  assertEqual(signalDecision(500), "count", "still silent")
}
