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

/// A ledger write that failed, to be tried again.
pub record Unsaved {
  pub ledgerEntry: LedgerEntry
  pub key: String
}

/// The monitor of one run.
pub ref record Monitor {
  var unsaved: slice[Unsaved]
  var lossNoted: Bool
  /// Rules the profile pre-authorises to cancel the run.
  var cancelRules: slice[String]
  /// The hit that asks for a cancel (at most one), and what came of it.
  var cancelHit: slice[Hit]
  var cancelNote: String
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

func save(m: in Monitor, entry: in LedgerEntry, key: in String): Bool {
  match CloudAgents.Ledger.Store.upsertDetected(m.tenant, entry, m.runKey + "|" + key) {
    case Ok(_) -> return true
    case Err(e) -> {
      println(
        "WARNING: recording a behaviour rule entry for session " + m.sessionId + " failed: " +
          CloudAgents.Db.dbErrorMessage(e)
      )
      return false
    }
  }
}

// Keeps at most one unsaved entry per key: the latest.
func keep(unsaved: in slice[Unsaved], next: in Unsaved): slice[Unsaved] {
  var acc: slice[Unsaved] = []
  var i = 0
  while i < unsaved.length.toInt() {
    if unsaved[i].key != next.key {
      acc = acc.append(unsaved[i])
    }
    i = i + 1
  }
  return acc.append(next)
}

func write(m: in Monitor, entry: in LedgerEntry, key: in String): Unit {
  if not save(m, entry, key) {
    m.unsaved = keep(m.unsaved, Unsaved(ledgerEntry = entry, key = key))
  }
}

func retryUnsaved(m: in Monitor): Unit {
  var left: slice[Unsaved] = []
  var i = 0
  while i < m.unsaved.length.toInt() {
    val u = m.unsaved[i]
    if not save(m, u.ledgerEntry, u.key) {
      left = left.append(u)
    }
    i = i + 1
  }
  m.unsaved = left
}

// `severity` "review" puts the note in the owner's inbox: nothing was checked.
func note(m: in Monitor, severity: in String, key: in String, summary: in String, detail: in String): Unit {
  write(m, entryFor(m.sessionId, severity, summary, detail, none, none), key)
}

func notEvaluated(m: in Monitor, severity: in String, why: in String): Unit {
  note(
    m,
    severity,
    "not_evaluated",
    "Behaviour rules: not evaluated (" + why + ")",
    "This run was not checked by the behaviour rules. It is not a clean result."
  )
}

func partly(m: in Monitor, severity: in String, why: in String): Unit {
  note(
    m,
    severity,
    "incomplete",
    "Behaviour rules: run only partly evaluated (" + why + ")",
    "Some of this run's output was not checked, so this is not a clean result."
  )
}

// The profile's pre-authorisation. No profile, no setting, or a failed read all
// mean never cancel.
func cancelRulesOf(sessionId: in String, sc: in CloudAgents.Scope.TenantScope, profileId: in String): slice[String] {
  val never: slice[String] = []
  if profileId.length.toInt() == 0 {
    return never
  }
  // Profiles live in the owner's personal tenant, whatever tenant the session is in.
  return match CloudAgents.Repository.detectCancelRules(CloudAgents.Scope.personalScope(sc.userId), profileId) {
    case Ok(Some(stored)) -> match parseRuleList(stored) { case Some(xs) -> xs; case None -> never }
    case Ok(None) -> never
    case Err(e) -> {
      println("WARNING: reading the cancel rules for session " + sessionId + " failed: " + CloudAgents.Db.dbErrorMessage(e))
      never
    }
  }
}

func recordHit(m: in Monitor, hit: in Hit): Unit {
  val summary = hit.ruleId + " " + ruleTitle(hit.ruleId) + ": " + hit.target
  var detail = detailOf(hit)
  if m.cancelNote.length.toInt() > 0 and m.cancelHit.length.toInt() > 0 and m.cancelHit[0].ruleId == hit.ruleId and m.cancelHit[0].target == hit.target {
    detail = detail + " " + m.cancelNote
  }
  write(
    m,
    entryFor(m.sessionId, hit.severity, summary, detail, toString(hit.toSeq), toString(hit.fromSeq)),
    hit.ruleId + "|" + hit.target
  )
}

/// Whether this monitor can ever ask for a cancel.
pub func mayCancel(m: in Monitor): Bool {
  return m.evaluation.supported and m.cancelRules.length.toInt() > 0
}

/// The rule asking for the run to be cancelled, "" for none or once acted on.
pub func wantsCancel(m: in Monitor): String {
  return if m.cancelHit.length.toInt() > 0 and m.cancelNote.length.toInt() == 0 { m.cancelHit[0].ruleId } else { "" }
}

/// Record on the hit's entry what the pre-authorised cancel did.
pub func cancelDone(m: in Monitor, cancelled: in Bool): Unit {
  if m.cancelHit.length.toInt() == 0 {
    return ()
  }
  m.cancelNote = if cancelled {
    "The profile pre-authorises cancel for this rule: the run was cancelled."
  } else {
    "The profile pre-authorises cancel for this rule, but the run was not cancelled (it had ended, or stopping it failed)."
  }
  recordHit(m, m.cancelHit[0])
}

/// Start monitoring a run. `since` is the run's start in the permission rows'
/// clock form.
pub func begin(
  sessionId: in String,
  sc: in CloudAgents.Scope.TenantScope,
  harness: in String,
  prompt: in String,
  since: in String,
  profileId: in String,
): Monitor {
  val noDenials: slice[Denial] = []
  val runSeq = match CloudAgents.SessionStore.currentRunSeq(sessionId, sc) {
    case Ok(Some(n)) -> toString(n)
    case _ -> since
  }
  val noneUnsaved: slice[Unsaved] = []
  val noHits: slice[Hit] = []
  val m = Monitor(
    unsaved = noneUnsaved,
    lossNoted = false,
    cancelRules = cancelRulesOf(sessionId, sc, profileId),
    cancelHit = noHits,
    cancelNote = "",
    evaluation = CloudAgents.Detect.Claude.begin(harness, prompt, noDenials),
    lastSeq = -1.toLong(),
    broken = false,
    sessionId = sessionId,
    tenant = sc,
    runKey = "r" + runSeq,
    since = since
  )
  if not m.evaluation.supported {
    notEvaluated(m, "info", "no adapter for this harness")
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
  retryUnsaved(m)
  var fresh: slice[CaptureEvent] = []
  var refusals = false
  var i = 0
  while i < events.length.toInt() {
    if events[i].seq > m.lastSeq {
      if events[i].payload.contains("\"is_error\":true") {
        refusals = true
      }
      fresh = fresh.append(events[i])
      m.lastSeq = events[i].seq
    }
    i = i + 1
  }
  if fresh.length.toInt() == 0 {
    return ()
  }
  try {
    // Only a failed result can be a refusal, so only then ask the database.
    val before = if refusals { withDenials(m.evaluation, denialsOf(m)) } else { m.evaluation }
    val done = consume(before, fresh)
    m.evaluation = done.evaluation
    var h = 0
    while h < done.fired.length.toInt() {
      val hit = done.fired[h]
      if m.cancelHit.length.toInt() == 0 and containsString(m.cancelRules, hit.ruleId) {
        m.cancelHit = [hit]
      }
      recordHit(m, hit)
      h = h + 1
    }
    if m.evaluation.lost and not m.lossNoted {
      m.lossNoted = true
      partly(m, "review", "an event could not be read")
    }
  } catch Bug as b {
    m.broken = true
    println("WARNING: behaviour rules failed for session " + m.sessionId + ": " + b.message)
    notEvaluated(m, "review", "evaluation failed")
  }
}

/// The run is over: try failed writes once more, and say so if one is still lost.
pub func finish(m: in Monitor): Unit {
  // A hit that asked for a cancel too late (in the last output of the run) says so.
  if wantsCancel(m).length.toInt() > 0 {
    cancelDone(m, false)
  }
  retryUnsaved(m)
  if m.unsaved.length.toInt() > 0 {
    partly(m, "review", "a result could not be saved")
  }
}

/// The run ended and only the output read so far was checked.
pub func incomplete(m: in Monitor, why: in String): Unit {
  if m.evaluation.supported and not m.broken {
    partly(m, "info", why)
  }
  finish(m)
}

/// The run ended and none of its output could be read.
pub func unchecked(m: in Monitor, severity: in String, why: in String): Unit {
  if m.evaluation.supported and not m.broken {
    notEvaluated(m, severity, why)
  }
  finish(m)
}
