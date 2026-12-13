//! CloudAgents.Capture — stream-json event capture core
//! (docs/capture-stream-json.md; docs/CAPABILITY_AUDIT.md WP4). Pure and
//! offline: turn `claude -p --output-format stream-json` NDJSON into typed,
//! sequence-numbered, hash-chained `CaptureEvent` records, incrementally and
//! losslessly. This is the structured input the checkpoint-format emitter (WP6)
//! later normalises; it does no Docker, DB, or HTTP work.
//!
//! Fidelity over interpretation: the `"type"` discriminator is recorded
//! verbatim (an open set), the whole line is kept as the payload, a malformed
//! line is captured as `"malformed"` (never dropped), and every event is linked
//! into a SHA-256 hash chain so any edit/insert/reorder/drop is detectable
//! (`verifyChain`) — the same tamper-evidence posture as the platform's
//! checkpoint chain.
//!
//! In-repo idioms: hashing reuses `CloudAgents.Crypto.sha256Base64` (the same
//! proven SHA-256 binding used for the token cache); JSON is read through the
//! `Std.Json` DOM (`tryParseJson`/`rootElement`/`tryGetProperty`, as in
//! `handlers/profiles.l` and `handlers/library.l`); event lists are exposed as
//! `slice[CaptureEvent]` (built with `newList()`/`.add`, then `.toArray()`).
@runtime_checked
package CloudAgents.Capture

import Std.Core
import Std.Collections
import Std.Json
import CloudAgents.Crypto
import CloudAgents.Text
import CloudAgents.Capture.Redact

// ─── Model (spec §3) ─────────────────────────────────────────────────────────
/// One captured stream-json event. `payload` is the raw NDJSON line verbatim;
/// `eventType` is the line's `"type"` (verbatim) or `"malformed"`. `prevHash`/
/// `hash` link the event into the capture's tamper-evident chain.
pub record CaptureEvent {
  pub seq: Long
  pub eventType: String
  pub payload: String
  pub prevHash: String
  pub hash: String
}

/// The result of parsing one stream-json chunk: the events it produced plus the
/// `nextSeq`/`lastHash` to feed into the next chunk so one chain spans the whole
/// session capture.
pub record CaptureBatch {
  pub events: slice[CaptureEvent]
  pub nextSeq: Long
  pub lastHash: String
  /// What redaction replaced in this batch, one entry per (event, kind): never a value.
  pub detections: slice[Detection]
}

/// A kind of secret found in one event: how many replacements of it (docs/capture-redaction.md §4).
pub record Detection {
  pub seq: Long
  pub kind: String
  pub count: Int
}

/// One `Detection` per distinct kind in `kinds`, in first-seen order.
pub func detectionsFor(seq: in Long, kinds: in slice[String]): slice[Detection] {
  val found: List[Detection] = newList()
  var seen: slice[String] = []
  var i = 0
  while i < kinds.length.toInt() {
    var already = false
    var s = 0
    while s < seen.length.toInt() {
      if seen[s] == kinds[i] {
        already = true
      }
      s = s + 1
    }
    if not already {
      seen = seen.append(kinds[i])
      var count = 0
      var j = 0
      while j < kinds.length.toInt() {
        if kinds[j] == kinds[i] {
          count = count + 1
        }
        j = j + 1
      }
      found.add(Detection(seq = seq, kind = kinds[i], count = count))
    }
    i = i + 1
  }
  return found.toArray()
}

/// The audit target of one batch's detections (docs/capture-redaction.md §4):
/// `session:<id>;seq:<lo>-<hi>;kinds:<kind>:<count>,...`, kinds in first-seen order with their
/// counts summed over the batch, "" when there are none. Kinds and counts only, never a value.
pub func detectionTarget(sessionId: in String, detections: in slice[Detection]): String {
  if detections.length.toInt() == 0 {
    return ""
  }
  var lo = detections[0].seq
  var hi = detections[0].seq
  var kinds: slice[String] = []
  var counts: slice[Int] = []
  var i = 0
  while i < detections.length.toInt() {
    val d = detections[i]
    if d.seq < lo {
      lo = d.seq
    }
    if d.seq > hi {
      hi = d.seq
    }
    var at = -1
    var k = 0
    while k < kinds.length.toInt() {
      if kinds[k] == d.kind {
        at = k
      }
      k = k + 1
    }
    if at < 0 {
      kinds = kinds.append(d.kind)
      counts = counts.append(d.count)
    } else {
      var next: slice[Int] = []
      var c = 0
      while c < counts.length.toInt() {
        next = next.append(if c == at { counts[c] + d.count } else { counts[c] })
        c = c + 1
      }
      counts = next
    }
    i = i + 1
  }
  var kindText = ""
  var j = 0
  while j < kinds.length.toInt() {
    kindText = if kindText.length.toInt() == 0 { kinds[j] + ":" + toString(counts[j]) } else { kindText + "," + kinds[j] + ":" + toString(counts[j]) }
    j = j + 1
  }
  return "session:" + sessionId + ";seq:" + toString(lo) + "-" + toString(hi) + ";kinds:" + kindText
}

/// The most `secret_detected` events one run records individually; past it they are only counted.
pub func maxSecretSignalsPerRun(): Int {
  return 20
}

/// What to do with one more batch of detections, given how many of the run's batches were already
/// counted: "record" (below the cap), "warn" (the batch that first passes it, so the run logs one
/// warning), or "count" (silently counted). The caller adds one to its count each time.
pub func signalDecision(recorded: in Int): String {
  if recorded < maxSecretSignalsPerRun() {
    return "record"
  }
  if recorded == maxSecretSignalsPerRun() {
    return "warn"
  }
  return "count"
}

/// The `eventType` given to a line that is not valid JSON, or is JSON with no
/// string `"type"` — captured, never dropped.
pub func malformedType(): String {
  return "malformed"
}

// ─── Hashing (spec §4) ───────────────────────────────────────────────────────
// Length-prefix each variable field (`<len>:<value>`) before joining, so the
// hash preimage is UNAMBIGUOUS: no crafted `eventType`/`payload` (even one
// containing a delimiter or a decoded newline) can produce the same material as
// a different field tuple. Every stored field is covered, so a tamper that
// mutates only `seq` or `eventType` (not just `payload`) also breaks the chain.
// Reuses the proven `CloudAgents.Crypto.sha256Base64` (base64 SHA-256 of UTF-8).
func lenPrefixed(s: in String): String {
  return toString(s.length.toInt()) + ":" + s
}

func chainHash(prev: in String, seq: in Long, eventType: in String, payload: in String): String {
  val material = lenPrefixed(prev) + ";" + toString(seq) + ";" + lenPrefixed(eventType) + ";" + lenPrefixed(payload)
  return CloudAgents.Crypto.sha256Base64(material)
}

// Strip a single trailing carriage return so CRLF-framed NDJSON parses the same
// as LF-framed (a bare "\r" blank line collapses to "" and is skipped; a real
// line's trailing "\r" is dropped before it becomes the payload).
func stripCr(line: in String): String {
  if line.endsWith("\r") {
    return line.substring(0, line.length.toInt() - 1)
  }
  return line
}

// System.Text.Json.JsonValueKind.String — guard `getString` (which throws on a
// non-string element) so `eventTypeOf` stays total.
val jsonKindString = 3

// A present "type" element's string value, or malformedType() if it is not a
// JSON string. Guards getString on valueKind so a `{"type":123}` cannot throw.
func stringOrMalformed(el: in JsonElement): String {
  if Std.Json.valueKind(el) == jsonKindString {
    return Std.Json.getString(el)
  }
  return malformedType()
}

// The line's "type" as a string, via the Std.Json DOM — or malformedType() when
// the line is not valid JSON, has no "type", or "type" is not a string. Total:
// never throws on bad input.
func eventTypeOf(line: in String): String {
  return match Std.Json.tryParseJson(line) { case Err(_) -> malformedType(); case Ok(doc) -> typeFromDoc(doc) }
}

func typeFromDoc(doc: in JsonDoc): String {
  defer {
    Std.Json.disposeJson(doc)
  }
  val root = Std.Json.rootElement(doc)
  return match Std.Json.tryGetProperty(root, "type") {
    case None -> malformedType()
    case Some(el) -> stringOrMalformed(el)
  }
}

// ─── parseStreamJson (spec §4) ───────────────────────────────────────────────
/// Parse one stream-json chunk (NDJSON) into hash-chained `CaptureEvent`s,
/// continuing from `startSeq` / `prevHash`. Blank lines are skipped; every other
/// line becomes one event (a malformed line is captured as `malformedType()`).
/// Total: returns a batch, never an error. The caller (runner) buffers any
/// partial trailing line so chunks split on line boundaries.
pub func parseStreamJson(ndjson: in String, startSeq: in Long, prevHash: in String): CaptureBatch {
  return parseWith(ndjson, startSeq, prevHash, true)
}

/// The parse WITHOUT redaction: every payload is the line as written. Only
/// `src/capture/` and tests may call it (a test enforces this), to pin the fidelity
/// of the parse itself. Anything that stores, serves or hands off a line uses
/// `parseStreamJson`.
pub func parseStreamJsonVerbatim(ndjson: in String, startSeq: in Long, prevHash: in String): CaptureBatch {
  return parseWith(ndjson, startSeq, prevHash, false)
}

func parseWith(ndjson: in String, startSeq: in Long, prevHash: in String, redact: in Bool): CaptureBatch {
  val events: List[CaptureEvent] = newList()
  val detections: List[Detection] = newList()
  var seq = startSeq
  var prev = prevHash
  // Split on "\n" with the proven character-scan idiom
  // (CloudAgents.Text.indexOfFrom) rather than String.split(), which this repo
  // treats as an unproven runtime landmine (see handlers/search.l).
  val n = ndjson.length.toInt()
  var start = 0
  while start <= n {
    val nl = CloudAgents.Text.indexOfFrom(ndjson, "\n", start)
    var stop = n
    if nl >= 0 {
      stop = nl
    }
    val rawLen = stop - start
    if rawLen > 0 {
      val raw = stripCr(ndjson.substring(start, rawLen))
      if raw.length.toInt() > 0 {
        // Redact BEFORE the type is read and before the hash is taken, so the chain
        // is over the redacted line (docs/capture-redaction.md §2).
        var line = raw
        if redact {
          val r = redactLine(raw)
          line = r.line
          val found = detectionsFor(seq, r.kinds)
          var d = 0
          while d < found.length.toInt() {
            detections.add(found[d])
            d = d + 1
          }
        }
        val etype = eventTypeOf(line)
        val h = chainHash(prev, seq, etype, line)
        events.add(CaptureEvent(seq = seq, eventType = etype, payload = line, prevHash = prev, hash = h))
        seq = seq + 1
        prev = h
      }
    }
    if nl < 0 {
      start = n + 1
    } else {
      start = nl + 1
    }
  }
  return CaptureBatch(events = events.toArray(), nextSeq = seq, lastHash = prev, detections = detections.toArray())
}

// ─── verifyChain (spec §4) ───────────────────────────────────────────────────
/// Recompute the chain from `genesisPrevHash` and return `false` on the first
/// `prevHash` discontinuity or `hash` mismatch — the tamper check a consumer
/// runs before trusting a captured stream. Detects payload/seq/eventType
/// mutation, reordering, and dropped events.
pub func verifyChain(events: in slice[CaptureEvent], genesisPrevHash: in String): Bool {
  var prev = genesisPrevHash
  var i = 0
  while i < events.length.toInt() {
    val e = events[i]
    if e.prevHash != prev {
      return false
    }
    val h = chainHash(prev, e.seq, e.eventType, e.payload)
    if e.hash != h {
      return false
    }
    prev = h
    i = i + 1
  }
  return true
}
