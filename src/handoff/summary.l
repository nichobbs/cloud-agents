//! CloudAgents.HandoffSummary: the pure part of `GET /api/sessions/{id}/handoff-summary`
//! (docs/handoff-token.md "The hand-off summary", docs/rangefinder-handoff.md build step 3), the one
//! bounded response a separate product (Rangefinder) reads when a hand-off run has ended.
//!
//! Nothing here touches the database, the environment or the request thread. It holds:
//!
//!  - the PROOF LABEL: everything in the response is "captured by the runner", a third proof status
//!    next to "stand-in" and "real" (docs/rangefinder-handoff.md decision 4). It shows what happened
//!    and verifies nothing about the work; it counts for nothing in a reader's ready conditions. The
//!    response carries the label, `verified: false` and `countsTowardReady: false` explicitly, and
//!    the values are constants, never derived from the data;
//!  - the paged check of the capture hash chain over stored `session_events` (`advanceChain`),
//!    bounded by `maxChainEvents` so a huge session cannot make one request unbounded, and
//!    honest about it (`partial` says only a prefix was checked);
//!  - the durable push outcome (`PushView`) and what it says about the branch and the draft pull request;
//!  - the credential-grant summary (names, source, repositories and expiry only, capped);
//!  - the response itself (`renderSummary`), with a hard size bound: the variable parts are capped
//!    structurally and, if the body still exceeds `maxResponseBytes`, the grants are dropped and the
//!    response says so (`grantsTruncated`).
//!
//! A token, a JWT, an installation id, a permission set, a grant digest or any credential value is
//! never an input here, so none can be in the output.
@runtime_checked
package CloudAgents.HandoffSummary

import Std.Core
import CloudAgents.Capture
import CloudAgents.HandoffPushQueue
import CloudAgents.Streaming
import CloudAgents.Text

// ─── Bounds ──────────────────────────────────────────────────────────────────
/// Captured events checked per request. More than this and only the first this many are checked
/// and the chain status is `partial`.
pub val maxChainEvents: Int = 10000

/// Events read per database round trip while checking the chain.
pub val chainPageSize: Int = 500

/// Credential-grant rows returned (the newest ones; older rows are counted, not listed).
pub val maxGrantRows: Int = 50

/// Names listed per grant row, and the longest name kept.
pub val maxGrantNames: Int = 20
pub val maxNameLen: Int = 100

/// The longest free text the response carries (a push outcome's message).
pub val maxMessageLen: Int = 300

/// The most bytes the response body may have. The structure above keeps it well under; this is the
/// guard that makes it a promise.
pub val maxResponseBytes: Int = 65536

// ─── The proof label ─────────────────────────────────────────────────────────
/// The third proof status, beside "stand-in" and "real".
pub val proofStatus: String = "captured_by_runner"

/// What a person reads for it.
pub val proofLabel: String = "captured by the runner"

/// Whether material with this status counts toward a reader's ready conditions. It never does: only a
/// person's answers do (docs/rangefinder-handoff.md decision 4). A function, not a flag a caller
/// could pass, so no input can turn it on.
pub func countsTowardReady(): Bool {
  return false
}

/// Whether the material has been verified by anyone. It has not: it was captured, not checked, and
/// the review of the pull request is still the check.
pub func isVerified(): Bool {
  return false
}

// ─── The capture chain ───────────────────────────────────────────────────────
/// Where the paged chain check has got to: how many events were checked, the hash and sequence
/// number of the last one (the next page's genesis and cursor), and whether every page so far held.
pub record ChainProgress {
  pub checked: Int
  pub lastHash: String
  pub lastSeq: String
  pub intact: Bool
}

/// Nothing checked yet, genesis `prevHash` "" (a capture starts at seq 0 with no previous hash).
pub func startChain(): ChainProgress {
  return ChainProgress(checked = 0, lastHash = "", lastSeq = "", intact = true)
}

/// Check `page` (the next events, oldest first) against what has been checked, using
/// `CloudAgents.Capture.verifyChain` with the previous page's last hash as the genesis. A broken
/// page marks the whole chain broken and stays broken. Each page's last hash was itself verified
/// as the hash of its content, so chaining pages is as strong as checking the whole in one go.
pub func advanceChain(progress: in ChainProgress, page: in slice[CaptureEvent]): ChainProgress {
  if not progress.intact or page.length.toInt() == 0 {
    return progress
  }
  if not CloudAgents.Capture.verifyChain(page, progress.lastHash) {
    return ChainProgress(
      checked = progress.checked + page.length.toInt(), lastHash = progress.lastHash, lastSeq = progress.lastSeq, intact = false
    )
  }
  val last = page[page.length.toInt() - 1]
  return ChainProgress(
    checked = progress.checked + page.length.toInt(), lastHash = last.hash, lastSeq = toString(last.seq), intact = true
  )
}

/// How many events the next page may ask for, given `checked` so far: a full page, or what is left
/// before the cap. 0 means the cap is reached.
pub func nextPageLimit(checked: in Int): Int {
  val left = maxChainEvents - checked
  if left <= 0 {
    return 0
  }
  return if left < chainPageSize { left } else { chainPageSize }
}

/// The chain check as the response states it. `status` is `none` (nothing captured), `verified`
/// (every captured event checked and the chain holds), `broken` (a hash or link does not match: the
/// capture was altered, reordered or has a hole) or `partial` (the first `eventsChecked` events hold
/// but more exist than one request checks). `truncated` is true only for `partial`.
pub record ChainView {
  pub status: String
  pub eventsChecked: Int
  pub truncated: Bool
}

/// `moreExist` is whether stored events remain beyond those checked.
pub func chainView(progress: in ChainProgress, moreExist: in Bool): ChainView {
  if progress.checked == 0 {
    return ChainView(status = "none", eventsChecked = 0, truncated = false)
  }
  if not progress.intact {
    return ChainView(status = "broken", eventsChecked = progress.checked, truncated = false)
  }
  if moreExist {
    return ChainView(status = "partial", eventsChecked = progress.checked, truncated = true)
  }
  return ChainView(status = "verified", eventsChecked = progress.checked, truncated = false)
}

// ─── The push outcome ────────────────────────────────────────────────────────
/// The durable record of the end-of-run push (`CloudAgents.PgStore.HandoffPushOutcomes`), as the
/// summary reads it. `recorded` is false when no push step has been recorded for the session (the
/// run has not ended, it did not succeed, or the session is not a hand-off session); then every
/// other field is empty. `commits` is -1 when the script could not count them.
pub record PushView {
  pub recorded: Bool
  pub runSeq: Int
  pub branch: String
  pub status: String
  pub code: String
  pub message: String
  pub prNumber: String
  pub prUrl: String
  pub sha: String
  pub commits: Int
  pub recordedAt: String
}

pub func noPush(): PushView {
  return PushView(
    recorded = false, runSeq = -1, branch = "", status = "", code = "", message = "", prNumber = "", prUrl = "", sha = "", commits = -1,
    recordedAt = ""
  )
}

/// Whether the branch reached GitHub: the push succeeded, whatever happened to the pull request
/// afterwards (`pushed_no_pr`, `draft_opened`, `draft_exists`). `nothing_to_push`, `refused`,
/// `failed` and `skipped` mean it did not.
pub func branchPushed(p: in PushView): Bool {
  return p.recorded and (p.status == "draft_opened" or p.status == "draft_exists" or p.status == "pushed_no_pr")
}

/// Whether there is a pull request to point at: one the step opened or found, with its number.
pub func hasPullRequest(p: in PushView): Bool {
  return p.recorded and (p.status == "draft_opened" or p.status == "draft_exists") and p.prNumber.length > 0
}

/// Whether the push outcome is worth keeping as a durable row: not a `skipped` (not a hand-off
/// session, nothing happened) and not the refusal of a SECOND push of the same run
/// (`already_pushed`), which must never replace the first outcome in what the summary reads.
pub func shouldRecordOutcome(status: in String, code: in String): Bool {
  if status == "skipped" or status.length == 0 {
    return false
  }
  if status == "refused" and code == "already_pushed" {
    return false
  }
  return true
}

/// The longest prefix of `text` of at most `limit` characters with control characters removed:
/// what a stored or served message is held to.
pub func boundedText(text: in String, limit: in Int): String {
  var acc = ""
  var i = 0
  val n = text.length.toInt()
  while i < n and acc.length.toInt() < limit {
    val c = text.substring(i, 1)
    if not CloudAgents.Text.isControlChar(c) {
      acc = acc + c
    }
    i = i + 1
  }
  return acc
}

// ─── The credential grants ───────────────────────────────────────────────────
/// One run's grant as the summary shows it: what the run was given and until when, never a value.
/// `names` and `repos` are already capped (`maxGrantNames`).
pub record GrantView {
  pub runSeq: Int
  pub source: String
  pub mode: String
  pub harness: String
  pub names: slice[String]
  pub repos: slice[String]
  pub expiresAt: String
  /// "" or `org_proxy`: for `org_proxy` the names are the proxy token's scope, not names delivered to the run.
  pub modelSource: String
}

/// `names` capped at `maxGrantNames` entries of at most `maxNameLen` characters.
pub func capNames(names: in slice[String]): slice[String] {
  var acc: slice[String] = []
  var i = 0
  while i < names.length.toInt() and i < maxGrantNames {
    acc = acc.append(boundedText(names[i], maxNameLen))
    i = i + 1
  }
  return acc
}

/// The newest `maxGrantRows` of `grants` (given oldest first), in the same order.
pub func newestGrants(grants: in slice[GrantView]): slice[GrantView] {
  val n = grants.length.toInt()
  if n <= maxGrantRows {
    return grants
  }
  var acc: slice[GrantView] = []
  var i = n - maxGrantRows
  while i < n {
    acc = acc.append(grants[i])
    i = i + 1
  }
  return acc
}

// ─── The response ────────────────────────────────────────────────────────────
/// Everything the response is made of. Plain values, so a test builds one without a database.
pub record SummaryInput {
  pub sessionId: String
  pub repoUrl: String
  pub branch: String
  pub runStatus: String
  pub push: PushView
  /// The queue's view of the current run's push; only read when `push` is not recorded.
  pub queued: QueuedView
  pub chain: ChainView
  /// `LedgerSummary.toJson()`, a fixed-size object.
  pub ledgerJson: String
  pub grants: slice[GrantView]
  /// How many grant rows exist in total (those beyond `maxGrantRows` are counted, not listed).
  pub grantRowCount: Int
}

func str(s: in String): String {
  return "\"" + CloudAgents.Streaming.jsonEscape(s) + "\""
}

func boolJson(b: in Bool): String {
  return if b { "true" } else { "false" }
}

func stringsJson(xs: in slice[String]): String {
  var acc = ""
  var i = 0
  while i < xs.length.toInt() {
    acc = if i == 0 { str(xs[i]) } else { acc + "," + str(xs[i]) }
    i = i + 1
  }
  return "[" + acc + "]"
}

/// An integer field that is a JSON number, or `null` when unknown (negative).
func countOrNull(n: in Int): String {
  return if n < 0 { "null" } else { toString(n) }
}

func grantJson(g: in GrantView): String {
  return "{\"runSeq\":" + toString(g.runSeq) + ",\"source\":" + str(g.source) + ",\"mode\":" + str(g.mode) + ",\"harness\":" +
    str(g.harness) +
    ",\"credentialNames\":" +
    stringsJson(g.names) +
    ",\"repos\":" +
    stringsJson(g.repos) +
    ",\"expiresAt\":" +
    str(g.expiresAt) +
    // Only when set, so a summary of runs that did not use the proxy is byte for byte what it was.
    (if g.modelSource.length.toInt() > 0 { ",\"modelSource\":" + str(g.modelSource) } else { "" }) +
    "}"
}

func grantsJson(grants: in slice[GrantView]): String {
  var acc = ""
  var i = 0
  while i < grants.length.toInt() {
    acc = if i == 0 { grantJson(grants[i]) } else { acc + "," + grantJson(grants[i]) }
    i = i + 1
  }
  return "[" + acc + "]"
}

func proofJson(): String {
  return "{\"status\":" + str(proofStatus) + ",\"label\":" + str(proofLabel) + ",\"verified\":" + boolJson(isVerified()) +
    ",\"countsTowardReady\":" +
    boolJson(countsTowardReady()) +
    ",\"note\":\"Captured by the runner: it shows what happened and verifies nothing. It counts for nothing in a ready condition; the review of the pull request is still the check.\"}"
}

/// A push that is queued or being made for the session's current run (`handoff_push_queue`, state
/// `pending` or `pushing`), as the summary reads it: how many attempts have started and the code of the
/// last failed one (empty before the first failure).
pub record QueuedView {
  pub queued: Bool
  pub attempts: Int
  pub lastCode: String
}

pub func noQueued(): QueuedView {
  return QueuedView(queued = false, attempts = 0, lastCode = "")
}

/// The run states in which a run is over: nothing of it is still being worked on.
func runEnded(runStatus: in String): Bool {
  return runStatus == "IDLE" or runStatus == "WARM"
}

/// Why no push outcome is shown for the session's current run. `pending`: the push is queued or being
/// made (it will end in an outcome; read it as "not pushed YET", never as "not pushed"). `in_progress`:
/// the run is still going. `not_recorded`: the run has ended (`IDLE`, `WARM`) with no push queued or
/// recorded for it: it did not succeed, the push step did not run for it, or the queueing failed. Any
/// other status is `unknown` (never `not_recorded`, which would read as settled). None of these is
/// "pushed", and an earlier run's outcome is not shown in their place.
pub func pushStateOf(runStatus: in String, queued: in Bool): String {
  if queued {
    return "pending"
  }
  if runStatus == "RUNNING" {
    return "in_progress"
  }
  if runEnded(runStatus) {
    return "not_recorded"
  }
  return "unknown"
}

func pushJson(p: in PushView, runStatus: in String, q: in QueuedView): String {
  if not p.recorded {
    val state = pushStateOf(runStatus, q.queued)
    if state == "pending" {
      return "{\"recorded\":false,\"state\":\"pending\",\"attempts\":" + toString(q.attempts) + ",\"maxAttempts\":" +
        toString(CloudAgents.HandoffPushQueue.maxAttempts) +
        ",\"lastCode\":" +
        str(boundedText(q.lastCode, 64)) +
        "}"
    }
    return "{\"recorded\":false,\"state\":" + str(state) + "}"
  }
  return "{\"recorded\":true,\"runSeq\":" + toString(p.runSeq) + ",\"status\":" + str(p.status) + ",\"code\":" + str(p.code) + ",\"message\":" +
    str(boundedText(p.message, maxMessageLen)) +
    ",\"recordedAt\":" +
    str(p.recordedAt) +
    "}"
}

func pullRequestJson(p: in PushView): String {
  if not hasPullRequest(p) {
    return "null"
  }
  return "{\"number\":" + p.prNumber + ",\"url\":" + str(p.prUrl) + ",\"draft\":true}"
}

func body(input: in SummaryInput, grants: in slice[GrantView], grantsTruncated: in Bool): String {
  val p = input.push
  return "{\"sessionId\":" + str(input.sessionId) + ",\"repoUrl\":" + str(input.repoUrl) + ",\"proof\":" + proofJson() + ",\"run\":{\"status\":" +
    str(input.runStatus) +
    ",\"running\":" +
    boolJson(input.runStatus == "RUNNING") +
    "},\"branch\":{\"name\":" +
    str(input.branch) +
    ",\"pushed\":" +
    boolJson(branchPushed(p)) +
    ",\"commitsAhead\":" +
    (if branchPushed(p) or (p.recorded and p.status == "nothing_to_push") { countOrNull(p.commits) } else { "null" }) +
    ",\"sha\":" +
    (if branchPushed(p) { str(p.sha) } else { "null" }) +
    "},\"pullRequest\":" +
    pullRequestJson(p) +
    ",\"push\":" +
    pushJson(p, input.runStatus, input.queued) +
    ",\"ledger\":" +
    input.ledgerJson +
    ",\"capture\":{\"chain\":" +
    str(input.chain.status) +
    ",\"eventsChecked\":" +
    toString(input.chain.eventsChecked) +
    ",\"truncated\":" +
    boolJson(input.chain.truncated) +
    ",\"maxEvents\":" +
    toString(maxChainEvents) +
    "},\"credentialGrants\":{\"rows\":" +
    toString(input.grantRowCount) +
    ",\"listed\":" +
    toString(grants.length.toInt()) +
    ",\"truncated\":" +
    boolJson(grantsTruncated) +
    ",\"grants\":" +
    grantsJson(grants) +
    "}}"
}

/// The response body. The grants are capped (`newestGrants`) and, should the body still exceed
/// `maxResponseBytes`, dropped altogether and reported as truncated: the answer is always within
/// the bound, and says when it left something out.
pub func renderSummary(input: in SummaryInput): String {
  val kept = newestGrants(input.grants)
  val cut = kept.length.toInt() < input.grantRowCount
  val full = body(input, kept, cut)
  if full.length.toInt() <= maxResponseBytes {
    return full
  }
  val none: slice[GrantView] = []
  return body(input, none, true)
}
