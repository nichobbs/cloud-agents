//! CloudAgents.Detect.Claude: the Claude stream-json adapter for the behaviour
//! rules (testamur docs/specs/sequence-detection.md §3.2). It turns captured
//! events into `ToolEvent`s: one when a `tool_use` block appears and one when its
//! `tool_result` does. Only Claude has an adapter; a run from another harness
//! is "not_evaluated", never clean.
package CloudAgents.Detect.Claude

import Std.Core
import Std.Collections
import Std.Json
import CloudAgents.Capture
import CloudAgents.Detect
import CloudAgents.Text

/// A permission the operator refused (`permission_requests`): the tool and the
/// command or path of the refused call.
pub record Denial {
  pub tool: String
  pub subject: String
}

/// The adapter's state: calls waiting for their result, plus the denials.
pub record Adapter {
  pub calls: slice[ToolEvent]
  pub denials: slice[Denial]
}

/// `lost` is true when the line looks like an event but could not be read, so
/// the run must not count as fully checked.
pub record Adapted {
  pub adapter: Adapter
  pub events: slice[ToolEvent]
  pub lost: Bool
}

pub func supports(harness: in String): Bool {
  return harness == "claude"
}

pub func start(denials: in slice[Denial]): Adapter {
  val none: slice[ToolEvent] = []
  return Adapter(calls = none, denials = denials)
}

val kindObject = 1

val kindArray = 2

val kindString = 3

val kindTrue = 5

val maxPendingCalls: Int = 200

func str(el: in JsonElement, name: in String): String {
  if Std.Json.valueKind(el) != kindObject {
    return ""
  }
  return match Std.Json.tryGetProperty(el, name) {
    case Some(v) -> if Std.Json.valueKind(v) == kindString { Std.Json.getString(v) } else { "" }
    case None -> ""
  }
}

pub func kindOf(tool: in String): String {
  if tool == "Read" or tool == "Grep" or tool == "NotebookRead" {
    return "read"
  }
  if tool == "Write" {
    return "write"
  }
  if tool == "Edit" or tool == "MultiEdit" or tool == "NotebookEdit" {
    return "edit"
  }
  if tool == "Bash" {
    return "command"
  }
  if tool == "WebFetch" {
    return "fetch"
  }
  return "other"
}

func toolEvent(seq: in Long, id: in String, tool: in String, input: in JsonElement): ToolEvent {
  val kind = kindOf(tool)
  var paths: slice[String] = []
  val names: slice[String] = ["file_path", "path", "notebook_path"]
  var i = 0
  while i < names.length.toInt() {
    val p = str(input, names[i])
    if p.length.toInt() > 0 {
      paths = paths.append(p)
    }
    i = i + 1
  }
  var hosts: slice[String] = []
  val url = str(input, "url")
  val at = CloudAgents.Text.indexOfFrom(url, "://", 0)
  if url.length.toInt() > 0 {
    val rest = if at >= 0 { url.substring(at + 3, url.length.toInt() - at - 3) } else { url }
    val host = cleanHost(rest)
    if host.length.toInt() > 0 {
      hosts = hosts.append(host)
    }
  }
  val command = if kind == "command" { str(input, "command") } else { "" }
  return ToolEvent(
    callId = id,
    seq = seq,
    tool = tool,
    kind = kind,
    paths = paths,
    command = command,
    hosts = hosts,
    outcome = "pending"
  )
}

func isDeniedResult(content: in String): Bool {
  return content.startsWith("Claude requested permissions to") or content.startsWith("Permission to use") or
    content.startsWith("This command requires approval")
}

func resultText(c: in JsonElement): String {
  if Std.Json.valueKind(c) == kindString {
    return Std.Json.getString(c)
  }
  if Std.Json.valueKind(c) != kindArray {
    return ""
  }
  var acc = ""
  var cur = Std.Json.enumerateArray(c)
  while Std.Json.arrayMoveNext(cur) and acc.length.toInt() < 200 {
    acc = acc + str(Std.Json.arrayCurrent(cur), "text")
  }
  return acc
}

func refused(denials: in slice[Denial], call: in ToolEvent): Bool {
  var subject = call.command
  if subject.length.toInt() == 0 and call.paths.length.toInt() > 0 {
    subject = call.paths[0]
  }
  var i = 0
  while i < denials.length.toInt() {
    if denials[i].tool == call.tool and denials[i].subject == subject {
      return true
    }
    i = i + 1
  }
  return false
}

func withOutcome(c: in ToolEvent, outcome: in String): ToolEvent {
  return ToolEvent(
    callId = c.callId,
    seq = c.seq,
    tool = c.tool,
    kind = c.kind,
    paths = c.paths,
    command = c.command,
    hosts = c.hosts,
    outcome = outcome
  )
}

func adaptRoot(a: in Adapter, seq: in Long, root: in JsonElement): Adapted {
  val none: slice[ToolEvent] = []
  val t = str(root, "type")
  if t != "assistant" and t != "user" {
    return Adapted(adapter = a, events = none, lost = t == "redaction_failed")
  }
  val content = match Std.Json.tryGetProperty(root, "message") {
    case Some(m) -> if Std.Json.valueKind(m) == kindObject {
      Std.Json.tryGetProperty(m, "content")
    } else {
      None
    }
    case None -> None
  }
  var calls = a.calls
  var events: slice[ToolEvent] = []
  match content {
    case Some(blocks) -> {
      if Std.Json.valueKind(blocks) == kindArray {
        var cur = Std.Json.enumerateArray(blocks)
        while Std.Json.arrayMoveNext(cur) {
          val b = Std.Json.arrayCurrent(cur)
          val bt = str(b, "type")
          if bt == "tool_use" and t == "assistant" {
            val input = match Std.Json.tryGetProperty(b, "input") { case Some(i) -> i; case None -> b }
            val ev = toolEvent(seq, str(b, "id"), str(b, "name"), input)
            events = events.append(ev)
            // Past the cap the oldest unanswered call is forgotten, not the newest.
            if calls.length.toInt() >= maxPendingCalls {
              var kept: slice[ToolEvent] = []
              var k = 1
              while k < calls.length.toInt() {
                kept = kept.append(calls[k])
                k = k + 1
              }
              calls = kept
            }
            calls = calls.append(ev)
          } else if bt == "tool_result" {
            val id = str(b, "tool_use_id")
            var isError = false
            match Std.Json.tryGetProperty(b, "is_error") {
              case Some(flag) -> {
                isError = Std.Json.valueKind(flag) == kindTrue
              }
              case None -> ()
            }
            val body = match Std.Json.tryGetProperty(b, "content") { case Some(c) -> resultText(c); case None -> "" }
            var rest: slice[ToolEvent] = []
            var k = 0
            while k < calls.length.toInt() {
              val call = calls[k]
              if call.callId == id {
                val outcome = if isError and (isDeniedResult(body) or refused(a.denials, call)) {
                  "denied"
                } else if isError {
                  "error"
                } else {
                  "ok"
                }
                events = events.append(withOutcome(call, outcome))
              } else {
                rest = rest.append(call)
              }
              k = k + 1
            }
            calls = rest
          }
        }
      }
    }
    case None -> ()
  }
  return Adapted(adapter = Adapter(calls = calls, denials = a.denials), events = events, lost = false)
}

// A lone UTF-16 surrogate parses but cannot be read back as a string, which
// would hide the whole line. Surrogate escapes become U+FFFD; the rules match
// ASCII, so nothing they look for is lost.
func withoutSurrogates(payload: in String): String {
  var acc = ""
  var from = 0
  var i = 0
  val n = payload.length.toInt()
  while i + 5 < n {
    if payload.substring(i, 1) == "\\" and payload.substring(i + 1, 1) == "u" and
      "dD".contains(payload.substring(i + 2, 1)) and "89abcdefABCDEF".contains(payload.substring(i + 3, 1)) {
      acc = acc + payload.substring(from, i - from) + "\\ufffd"
      i = i + 6
      from = i
    } else {
      i = i + 1
    }
  }
  return acc + payload.substring(from, n - from)
}

func readLine(a: in Adapter, seq: in Long, payload: in String): Option[Adapted] {
  val doc = match Std.Json.tryParseJson(payload) {
    case Ok(d) -> d
    case Err(_) -> return None
  }
  defer {
    Std.Json.disposeJson(doc)
  }
  return try {
    Some(value = adaptRoot(a, seq, Std.Json.rootElement(doc)))
  } catch Bug as b {
    None
  }
}

/// The tool events one captured event carries. Plain text lines carry none; a
/// JSON line that cannot be read is reported as `lost`.
pub func adapt(a: in Adapter, event: in CaptureEvent): Adapted {
  val none: slice[ToolEvent] = []
  match readLine(a, event.seq, event.payload) {
    case Some(r) -> return r
    case None -> ()
  }
  match readLine(a, event.seq, withoutSurrogates(event.payload)) {
    case Some(r) -> return r
    case None -> return Adapted(adapter = a, events = none, lost = event.payload.startsWith("{"))
  }
}

/// A whole run evaluation in progress.
pub record Evaluation {
  pub supported: Bool
  pub adapter: Adapter
  pub state: State
  /// Some event could not be read.
  pub lost: Bool
}

pub func begin(harness: in String, prompt: in String, denials: in slice[Denial]): Evaluation {
  return Evaluation(supported = supports(harness), adapter = start(denials), state = initial(prompt), lost = false)
}

/// Feed a batch of captured events; the hits are those this batch raised or
/// repeated. A run from an unsupported harness is left untouched.
pub record Evaluated {
  pub evaluation: Evaluation
  pub fired: slice[Hit]
}

pub func consume(ev0: in Evaluation, events: in slice[CaptureEvent]): Evaluated {
  var fired: slice[Hit] = []
  if not ev0.supported {
    return Evaluated(evaluation = ev0, fired = fired)
  }
  var adapter = ev0.adapter
  var state = ev0.state
  var lost = ev0.lost
  var i = 0
  while i < events.length.toInt() {
    val a = adapt(adapter, events[i])
    adapter = a.adapter
    lost = lost or a.lost
    var t = 0
    while t < a.events.length.toInt() {
      val r = step(state, a.events[t])
      state = r.state
      var f = 0
      while f < r.fired.length.toInt() {
        fired = replaceHit(fired, r.fired[f])
        f = f + 1
      }
      t = t + 1
    }
    i = i + 1
  }
  return Evaluated(evaluation = Evaluation(supported = true, adapter = adapter, state = state, lost = lost), fired = fired)
}

func replaceHit(hits: in slice[Hit], hit: in Hit): slice[Hit] {
  var acc: slice[Hit] = []
  var i = 0
  while i < hits.length.toInt() {
    if hits[i].ruleId != hit.ruleId or hits[i].target != hit.target {
      acc = acc.append(hits[i])
    }
    i = i + 1
  }
  return acc.append(hit)
}

/// The same evaluation with the run's permission refusals as they now stand.
pub func withDenials(e: in Evaluation, denials: in slice[Denial]): Evaluation {
  return Evaluation(
    supported = e.supported,
    adapter = Adapter(calls = e.adapter.calls, denials = denials),
    state = e.state,
    lost = e.lost
  )
}

/// "evaluated", or "not_evaluated" for a harness with no adapter.
pub func statusOf(e: in Evaluation): String {
  return if e.supported { "evaluated" } else { "not_evaluated" }
}
