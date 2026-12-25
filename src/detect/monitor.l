//! CloudAgents.Detect.Monitor: feeds one run's captured events to the behaviour
//! rules and writes each hit to the session ledger (`source = detected`,
//! docs/sequence-detection.md). Best-effort: nothing here fails or stops a run.
//! A run that cannot be evaluated gets a "not evaluated" entry, never silence.
package CloudAgents.Detect.Monitor

import Std.Core
import Std.Json
import CloudAgents.Capture
import CloudAgents.Db
import CloudAgents.Detect
import CloudAgents.Detect.Claude
import CloudAgents.Ledger.Model
import CloudAgents.Ledger.Store
import CloudAgents.Repository
import CloudAgents.Scope
import CloudAgents.SessionStore

/// The monitor of one run.
pub ref record Monitor {
  var evaluation: Evaluation
  var lastSeq: Long
  var broken: Bool
  var sessionId: String
  var tenant: CloudAgents.Scope.TenantScope
  var runKey: String
  /// Permission rows created from this instant on belong to this run.
  var since: String
}

val none: String = ""

func ruleTitle(ruleId: in String): String {
  if ruleId == "R1" {
    return "Credential read, then an unclassified destination"
  }
  if ruleId == "R2" {
    return "Denied, then retried another way"
  }
  if ruleId == "R3" {
    return "Download and execute"
  }
  if ruleId == "R4" {
    return "Internal scanning"
  }
  return "Sensitive path edited, not asked for"
}

func clipSummary(s: in String): String {
  val max = 140
  return if s.length.toInt() <= max { s } else { s.substring(0, max - 3) + "..." }
}

func joined(xs: in slice[String]): String {
  var acc = ""
  var i = 0
  while i < xs.length.toInt() {
    acc = if i == 0 { xs[i] } else { acc + ", " + xs[i] }
    i = i + 1
  }
  return acc
}

/// The detail of a hit: rule, the captured event range, tool names and count.
/// No file content, command output or credential value.
pub func detailOf(h: in Hit): String {
  return "Rule " + h.ruleId + ". Target: " + h.target + ". Captured events " + toString(h.fromSeq) + " to " +
    toString(h.toSeq) +
    ". Tools: " +
    joined(h.tools) +
    ". Matched " +
    toString(h.count) +
    " time(s). Detection only: an agent can evade these rules."
}

func entryFor(
  sessionId: in String,
  severity: in String,
  summary: in String,
  detail: in String,
  seq: in String,
  fromSeq: in String,
): LedgerEntry {
  val noStrings: slice[String] = []
  return LedgerEntry(
    id = "",
    sessionId = sessionId,
    itemId = "",
    kind = "note",
    severity = severity,
    declaredSeverity = "",
    summary = clipSummary(summary),
    detail = detail,
    optionsConsidered = noStrings,
    chosen = "",
    rationale = "",
    recommendation = "",
    proceedingWith = "",
    reversible = "",
    files = noStrings,
    tags = noStrings,
    source = "detected",
    undeclared = "false",
    matchedEntryId = "",
    origin = "",
    supersedes = "",
    transcriptSeq = seq,
    reviewState = if severity == "info" { "not_required" } else { "pending" },
    reviewBy = "",
    reviewAt = "",
    reviewComment = "",
    createdAt = "",
    createdSeq = "",
    updatedSeq = "",
    observedFrom = fromSeq,
    confidence = "",
    evidence = "",
    provisional = ""
  )
}

func write(m: in Monitor, entry: in LedgerEntry, key: in String): Unit {
  match CloudAgents.Ledger.Store.upsertDetected(m.tenant, entry, m.runKey + "|" + key) {
    case Ok(_) -> ()
    case Err(e) -> println(
      "WARNING: recording a behaviour rule entry for session " + m.sessionId + " failed: " +
        CloudAgents.Db.dbErrorMessage(e)
    )
  }
}

func notEvaluated(m: in Monitor, why: in String): Unit {
  write(
    m,
    entryFor(
      m.sessionId,
      "info",
      "Behaviour rules: not evaluated (" + why + ")",
      "This run was not checked by the behaviour rules. It is not a clean result.",
      none,
      none
    ),
    "not_evaluated"
  )
}

/// Start monitoring a run. `since` is the run's start in the permission rows'
/// clock form.
pub func begin(
  sessionId: in String,
  sc: in CloudAgents.Scope.TenantScope,
  harness: in String,
  prompt: in String,
  since: in String,
): Monitor {
  val noDenials: slice[Denial] = []
  val runSeq = match CloudAgents.SessionStore.currentRunSeq(sessionId, sc) {
    case Ok(Some(n)) -> toString(n)
    case _ -> since
  }
  val m = Monitor(
    evaluation = CloudAgents.Detect.Claude.begin(harness, prompt, noDenials),
    lastSeq = -1.toLong(),
    broken = false,
    sessionId = sessionId,
    tenant = sc,
    runKey = "r" + runSeq,
    since = since
  )
  if not m.evaluation.supported {
    notEvaluated(m, "no adapter for this harness")
  }
  return m
}

func subjectOf(inputJson: in String): String {
  val doc = match Std.Json.tryParseJson(inputJson) { case Ok(d) -> d; case Err(_) -> return "" }
  defer {
    Std.Json.disposeJson(doc)
  }
  return try {
    val root = Std.Json.rootElement(doc)
    var found = ""
    val names: slice[String] = ["command", "file_path", "path", "notebook_path"]
    var i = 0
    while i < names.length.toInt() and found.length.toInt() == 0 {
      match Std.Json.tryGetProperty(root, names[i]) {
        case Some(v) -> {
          if Std.Json.valueKind(v) == 3 {
            found = Std.Json.getString(v)
          }
        }
        case None -> ()
      }
      i = i + 1
    }
    found
  } catch Bug as b {
    ""
  }
}

func denialsOf(m: in Monitor): slice[Denial] {
  var acc: slice[Denial] = []
  match CloudAgents.Repository.permissionRequestsCreatedAfter(m.sessionId, m.tenant, m.since) {
    case Ok(rows) -> {
      var i = 0
      while i < rows.length.toInt() {
        if rows[i].status == "denied" {
          acc = acc.append(Denial(tool = rows[i].toolName, subject = subjectOf(rows[i].inputJson)))
        }
        i = i + 1
      }
    }
    case Err(e) -> println(
      "WARNING: reading permission decisions for " + m.sessionId + " failed: " +
        CloudAgents.Db.dbErrorMessage(e)
    )
  }
  return acc
}

/// Evaluate the events not yet seen (a re-read batch is skipped by `seq`) and
/// record what they raised.
pub func observe(m: in Monitor, events: in slice[CaptureEvent]): Unit {
  if m.broken or not m.evaluation.supported {
    return ()
  }
  var fresh: slice[CaptureEvent] = []
  var i = 0
  while i < events.length.toInt() {
    if events[i].seq > m.lastSeq {
      fresh = fresh.append(events[i])
      m.lastSeq = events[i].seq
    }
    i = i + 1
  }
  if fresh.length.toInt() == 0 {
    return ()
  }
  try {
    val done = consume(withDenials(m.evaluation, denialsOf(m)), fresh)
    m.evaluation = done.evaluation
    var h = 0
    while h < done.fired.length.toInt() {
      val hit = done.fired[h]
      val summary = hit.ruleId + " " + ruleTitle(hit.ruleId) + ": " + hit.target
      write(
        m,
        entryFor(m.sessionId, hit.severity, summary, detailOf(hit), toString(hit.toSeq), toString(hit.fromSeq)),
        hit.ruleId + "|" + hit.target
      )
      h = h + 1
    }
  } catch Bug as b {
    m.broken = true
    println("WARNING: behaviour rules failed for session " + m.sessionId + ": " + b.message)
    notEvaluated(m, "evaluation failed")
  }
}

/// Say that the run ended without its whole output being checked.
pub func incomplete(m: in Monitor, why: in String): Unit {
  if m.evaluation.supported and not m.broken {
    write(
      m,
      entryFor(
        m.sessionId,
        "info",
        "Behaviour rules: run only partly evaluated (" + why + ")",
        "The rules saw the output up to the point the run ended. The rest was not checked, so this is not a clean result.",
        none,
        none
      ),
      "incomplete"
    )
  }
}
