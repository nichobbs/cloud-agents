//! Offline tests for the pure core of the hand-off summary (docs/handoff-token.md "The hand-off
//! summary"): the "captured by the runner" proof label and that nothing can turn it into a
//! ready condition, the paged check of the capture chain (verified, broken, partial, none, the
//! cap), what a recorded push outcome says about the branch and the pull request, which outcomes
//! are kept, the credential-grant view, and the response itself: valid JSON, bounded in size, no
//! credential-shaped content.
@test_module
package CloudAgents.HandoffSummaryTests

import Std.Core
import Std.Json
import Std.Testing
import CloudAgents.Capture
import CloudAgents.HandoffSummary

// ─── Fixtures ────────────────────────────────────────────────────────────────
func ndjson(lines: in Int): String {
  var acc = ""
  var i = 0
  while i < lines {
    acc = acc + "{\"type\":\"assistant\",\"message\":{\"n\":" + toString(i) + "}}\n"
    i = i + 1
  }
  return acc
}

func chainOf(lines: in Int): slice[CaptureEvent] {
  return parseStreamJson(ndjson(lines), 0.toLong(), "").events
}

func slicePart(events: in slice[CaptureEvent], from: in Int, count: in Int): slice[CaptureEvent] {
  var acc: slice[CaptureEvent] = []
  var i = from
  while i < from + count and i < events.length.toInt() {
    acc = acc.append(events[i])
    i = i + 1
  }
  return acc
}

func pushed(status: in String, code: in String, pr: in String, commits: in Int): PushView {
  return PushView(
    recorded = true, runSeq = 3, branch = "rf/PROJ-1-add", status = status, code = code, message = "msg", prNumber = pr,
    prUrl = if pr.length.toInt() > 0 { "https://github.com/acme/web/pull/" + pr } else { "" }, sha = "0123456789abcdef0123456789abcdef01234567",
    commits = commits, recordedAt = "2026-01-02T03:04:05Z"
  )
}

func emptyChain(): ChainView {
  return chainView(startChain(), false)
}

func baseInput(push: in PushView, grants: in slice[GrantView]): SummaryInput {
  return SummaryInput(
    sessionId = "s-1", repoUrl = "https://github.com/acme/web", branch = "rf/PROJ-1-add", runStatus = "IDLE", push = push, queued = noQueued(),
    chain = emptyChain(), ledgerJson = "{\"total\":\"0\"}", grants = grants, grantRowCount = grants.length.toInt()
  )
}

func noGrants(): slice[GrantView] {
  return []
}

func grant(run: in Int, source: in String, names: in slice[String]): GrantView {
  return GrantView(
    runSeq = run, source = source, mode = "default", harness = "claude", names = names, repos = ["acme/web"], expiresAt = "2026-01-02T04:00:00Z", modelSource = ""
  )
}

func parses(body: in String): Bool {
  return match Std.Json.tryParseJson(body) {
    case Ok(d) -> {
      Std.Json.disposeJson(d)
      true
    }
    case Err(_) -> false
  }
}

// ─── The proof label ─────────────────────────────────────────────────────────
test "the third proof status is captured by the runner, and it counts for nothing" {
  assertEqual(proofStatus, "captured_by_runner", "the status word")
  assertEqual(proofLabel, "captured by the runner", "the label a person reads")
  assertFalse(countsTowardReady(), "never counts toward a ready condition")
  assertFalse(isVerified(), "never verified")
}

test "every response carries the proof label explicitly, whatever the data says" {
  val good = renderSummary(baseInput(pushed("draft_opened", "ok", "7", 2), noGrants()))
  assertTrue(good.contains("\"proof\":{\"status\":\"captured_by_runner\",\"label\":\"captured by the runner\",\"verified\":false,\"countsTowardReady\":false"), "proof: " + good)
  // Even a clean, fully verified capture with a draft pull request is not a ready condition.
  val events = chainOf(3)
  val verified = chainView(advanceChain(startChain(), events), false)
  assertEqual(verified.status, "verified", "the chain verifies")
  val withChain = SummaryInput(
    sessionId = "s-1", repoUrl = "r", branch = "rf/PROJ-1-add", runStatus = "IDLE", push = pushed("draft_opened", "ok", "7", 2), queued = noQueued(), chain = verified,
    ledgerJson = "{}", grants = noGrants(), grantRowCount = 0
  )
  assertTrue(renderSummary(withChain).contains("\"countsTowardReady\":false"), "still counts for nothing")
  val none = renderSummary(baseInput(noPush(), noGrants()))
  assertTrue(none.contains("\"countsTowardReady\":false"), "and with nothing captured at all")
}

// ─── The chain ───────────────────────────────────────────────────────────────
test "no captured events is none, not verified" {
  val v = chainView(startChain(), false)
  assertEqual(v.status, "none", "none")
  assertEqualInt(v.eventsChecked, 0, "nothing checked")
  assertFalse(v.truncated, "not truncated")
}

test "an intact chain checked in several pages verifies, with the pages linked by their hashes" {
  val events = chainOf(12)
  var p = startChain()
  p = advanceChain(p, slicePart(events, 0, 5))
  assertTrue(p.intact, "first page")
  assertEqual(p.lastSeq, "4", "the cursor is the last seq")
  p = advanceChain(p, slicePart(events, 5, 5))
  p = advanceChain(p, slicePart(events, 10, 2))
  assertEqualInt(p.checked, 12, "all twelve checked")
  assertEqual(p.lastSeq, "11", "to the end")
  val v = chainView(p, false)
  assertEqual(v.status, "verified", "verified")
  assertFalse(v.truncated, "not truncated")
}

test "a page that does not follow the previous one breaks the chain, and it stays broken" {
  val events = chainOf(12)
  var p = advanceChain(startChain(), slicePart(events, 0, 5))
  // Skip events 5 to 7: a hole.
  p = advanceChain(p, slicePart(events, 8, 4))
  assertFalse(p.intact, "a hole is detected")
  assertEqual(chainView(p, false).status, "broken", "broken")
  // A later good page cannot repair it.
  val q = advanceChain(p, slicePart(events, 5, 3))
  assertFalse(q.intact, "stays broken")
}

test "an altered payload is detected inside a page" {
  val events = chainOf(6)
  val tampered = CaptureEvent(
    seq = events[2].seq, eventType = events[2].eventType, payload = "{\"type\":\"assistant\",\"message\":{\"n\":99}}", prevHash = events[2].prevHash,
    hash = events[2].hash
  )
  var swapped: slice[CaptureEvent] = []
  var i = 0
  while i < events.length.toInt() {
    swapped = swapped.append(if i == 2 { tampered } else { events[i] })
    i = i + 1
  }
  val p = advanceChain(startChain(), swapped)
  assertEqual(chainView(p, false).status, "broken", "altered content is broken")
}

test "a capture that does not start at the genesis is broken" {
  val events = chainOf(6)
  val p = advanceChain(startChain(), slicePart(events, 2, 4))
  assertEqual(chainView(p, false).status, "broken", "the first page must start from the empty genesis hash")
}

test "more events than one request checks is partial, and says only a prefix was checked" {
  val events = chainOf(4)
  val p = advanceChain(startChain(), events)
  val v = chainView(p, true)
  assertEqual(v.status, "partial", "partial")
  assertTrue(v.truncated, "truncated")
  assertEqualInt(v.eventsChecked, 4, "the prefix checked")
  // A broken prefix is broken, not partial.
  val broken = advanceChain(startChain(), slicePart(events, 1, 3))
  assertEqual(chainView(broken, true).status, "broken", "broken wins over partial")
}

test "the page limit shrinks to the cap and then reaches zero" {
  assertEqualInt(nextPageLimit(0), chainPageSize, "a full page at the start")
  assertEqualInt(nextPageLimit(maxChainEvents - 10), 10, "what is left before the cap")
  assertEqualInt(nextPageLimit(maxChainEvents), 0, "nothing at the cap")
  assertEqualInt(nextPageLimit(maxChainEvents + 5), 0, "nothing past it")
  assertTrue(maxChainEvents >= chainPageSize, "the cap is at least a page")
}

// ─── The push outcome ────────────────────────────────────────────────────────
test "what a recorded outcome says about the branch and the pull request" {
  assertFalse(branchPushed(noPush()), "nothing recorded is not pushed")
  assertFalse(hasPullRequest(noPush()), "and has no pull request")
  assertTrue(branchPushed(pushed("draft_opened", "ok", "7", 2)), "opened")
  assertTrue(hasPullRequest(pushed("draft_opened", "ok", "7", 2)), "with a pull request")
  assertTrue(branchPushed(pushed("draft_exists", "ok", "41", 2)), "existing")
  assertTrue(hasPullRequest(pushed("draft_exists", "ok", "41", 2)), "keeps its pull request")
  assertTrue(branchPushed(pushed("pushed_no_pr", "pr_failed", "", 2)), "pushed with no pull request")
  assertFalse(hasPullRequest(pushed("pushed_no_pr", "pr_failed", "", 2)), "none to point at")
  assertFalse(branchPushed(pushed("nothing_to_push", "no_commits", "", 0)), "nothing to push")
  assertFalse(branchPushed(pushed("refused", "frozen", "", 0)), "refused")
  assertFalse(branchPushed(pushed("failed", "push_rejected", "", 0)), "failed")
  assertFalse(hasPullRequest(pushed("draft_opened", "ok", "", 2)), "a pull request with no number is not one")
}

test "pushStateOf: queued is pending, a run going is in_progress, an ended run with nothing is not_recorded, anything else is unknown (#1447)" {
  assertEqual(pushStateOf("RUNNING", false), "in_progress", "running")
  assertEqual(pushStateOf("IDLE", false), "not_recorded", "idle")
  assertEqual(pushStateOf("WARM", false), "not_recorded", "warm")
  // Only a state known to be over reads as settled: a queued, pending or unrecognised status never does.
  assertEqual(pushStateOf("QUEUED", false), "unknown", "queued run")
  assertEqual(pushStateOf("PENDING", false), "unknown", "pending run")
  assertEqual(pushStateOf("ERROR", false), "unknown", "an unrecognised end")
  assertEqual(pushStateOf("", false), "unknown", "no status")
  // A queued push is pending whatever the run says, and never not_recorded.
  assertEqual(pushStateOf("IDLE", true), "pending", "ended run, push queued")
  assertEqual(pushStateOf("RUNNING", true), "pending", "run ending, push queued")
  assertEqual(pushStateOf("", true), "pending", "unknown run, push queued")
}

test "a queued push says pending with its attempts, never not pushed" {
  val queued = SummaryInput(
    sessionId = "s-1", repoUrl = "r", branch = "rf/PROJ-1-add", runStatus = "IDLE", push = noPush(),
    queued = QueuedView(queued = true, attempts = 2, lastCode = "push_container"), chain = emptyChain(), ledgerJson = "{}",
    grants = noGrants(), grantRowCount = 0
  )
  val body = renderSummary(queued)
  assertTrue(parses(body), "valid JSON")
  assertTrue(
    body.contains("\"push\":{\"recorded\":false,\"state\":\"pending\",\"attempts\":2,\"maxAttempts\":4,\"lastCode\":\"push_container\"}"),
    "pending: " + body
  )
  assertTrue(body.contains("\"pushed\":false"), "the branch is not pushed yet")
  assertTrue(body.contains("\"pullRequest\":null"), "and there is no pull request yet")
  assertFalse(body.contains("not_recorded"), "never settled")
  // A recorded outcome wins over a stale queue view.
  val done = SummaryInput(
    sessionId = "s-1", repoUrl = "r", branch = "rf/PROJ-1-add", runStatus = "IDLE", push = pushed("draft_opened", "ok", "7", 2),
    queued = QueuedView(queued = true, attempts = 1, lastCode = ""), chain = emptyChain(), ledgerJson = "{}", grants = noGrants(),
    grantRowCount = 0
  )
  val b2 = renderSummary(done)
  assertFalse(b2.contains("\"state\""), "an outcome has no state: " + b2)
  assertTrue(b2.contains("\"pushed\":true"), "pushed")
}

test "a run in progress with no outcome says in_progress, never pushed; a recorded outcome carries no state" {
  val running = SummaryInput(
    sessionId = "s-1", repoUrl = "https://github.com/acme/web", branch = "rf/PROJ-1-add", runStatus = "RUNNING", push = noPush(),
    chain = emptyChain(), ledgerJson = "{\"total\":\"0\"}", grants = noGrants(), grantRowCount = 0, queued = noQueued())
  val body = renderSummary(running)
  assertTrue(parses(body), "valid JSON")
  assertTrue(body.contains("\"push\":{\"recorded\":false,\"state\":\"in_progress\"}"), "in progress: " + body)
  assertTrue(body.contains("\"pushed\":false"), "not pushed")
  val done = renderSummary(baseInput(pushed("draft_opened", "ok", "7", 2), noGrants()))
  assertFalse(done.contains("\"state\""), "a recorded outcome has no state field: " + done)
}

test "skipped outcomes and a second push in the same run are not kept" {
  assertFalse(shouldRecordOutcome("skipped", "not_handoff"), "skipped")
  assertFalse(shouldRecordOutcome("", ""), "empty")
  assertFalse(shouldRecordOutcome("refused", "already_pushed"), "a second push must not replace the first outcome")
  assertTrue(shouldRecordOutcome("refused", "frozen"), "a refusal is kept")
  assertTrue(shouldRecordOutcome("failed", "push_rejected"), "a failure is kept")
  assertTrue(shouldRecordOutcome("nothing_to_push", "no_commits"), "nothing to push is kept")
  assertTrue(shouldRecordOutcome("pushed_no_pr", "ahead_unknown"), "an uncounted push is kept")
  assertTrue(shouldRecordOutcome("draft_opened", "ok"), "an opened draft is kept")
  assertTrue(shouldRecordOutcome("draft_exists", "ok"), "an existing draft is kept")
}

test "the response states the branch, the pull request and the commits ahead" {
  val body = renderSummary(baseInput(pushed("draft_opened", "ok", "7", 2), noGrants()))
  assertTrue(parses(body), "valid JSON: " + body)
  assertTrue(body.contains("\"branch\":{\"name\":\"rf/PROJ-1-add\",\"pushed\":true,\"commitsAhead\":2,\"sha\":\"0123456789abcdef0123456789abcdef01234567\"}"), "branch: " + body)
  assertTrue(body.contains("\"pullRequest\":{\"number\":7,\"url\":\"https://github.com/acme/web/pull/7\",\"draft\":true}"), "pull request: " + body)
  assertTrue(body.contains("\"push\":{\"recorded\":true,\"runSeq\":3,\"status\":\"draft_opened\""), "push: " + body)
}

test "an unrecorded or failed push says not pushed, with no pull request and no commit count it cannot stand behind" {
  val none = renderSummary(baseInput(noPush(), noGrants()))
  assertTrue(parses(none), "valid JSON")
  assertTrue(none.contains("\"branch\":{\"name\":\"rf/PROJ-1-add\",\"pushed\":false,\"commitsAhead\":null,\"sha\":null}"), "not pushed: " + none)
  assertTrue(none.contains("\"pullRequest\":null"), "no pull request")
  assertTrue(none.contains("\"push\":{\"recorded\":false,\"state\":\"not_recorded\"}"), "nothing recorded: " + none)
  val refused = renderSummary(baseInput(pushed("refused", "frozen", "", 0), noGrants()))
  assertTrue(refused.contains("\"pushed\":false,\"commitsAhead\":null,\"sha\":null"), "a refusal pushed nothing: " + refused)
  val nothing = renderSummary(baseInput(pushed("nothing_to_push", "no_commits", "", 0), noGrants()))
  assertTrue(nothing.contains("\"pushed\":false,\"commitsAhead\":0,\"sha\":null"), "nothing to push is zero commits ahead: " + nothing)
  val uncounted = renderSummary(baseInput(pushed("pushed_no_pr", "ahead_unknown", "", -1), noGrants()))
  assertTrue(uncounted.contains("\"pushed\":true,\"commitsAhead\":null"), "an uncounted push is pushed with an unknown count: " + uncounted)
}

test "the run status is reported, and only RUNNING is running" {
  val idle = renderSummary(baseInput(noPush(), noGrants()))
  assertTrue(idle.contains("\"run\":{\"status\":\"IDLE\",\"running\":false}"), "idle: " + idle)
  val running = SummaryInput(
    sessionId = "s-1", repoUrl = "r", branch = "b", runStatus = "RUNNING", push = noPush(), queued = noQueued(), chain = emptyChain(), ledgerJson = "{}",
    grants = noGrants(), grantRowCount = 0
  )
  assertTrue(renderSummary(running).contains("\"run\":{\"status\":\"RUNNING\",\"running\":true}"), "running")
}

// ─── Bounds ──────────────────────────────────────────────────────────────────
test "a push message is cut and stripped of control characters" {
  var long = ""
  var i = 0
  while i < 1000 {
    long = long + "x"
    i = i + 1
  }
  val p = PushView(
    recorded = true, runSeq = 1, branch = "b", status = "failed", code = "push_failed", message = "line\none\ttwo" + long, prNumber = "", prUrl = "",
    sha = "", commits = 0, recordedAt = "t"
  )
  val body = renderSummary(baseInput(p, noGrants()))
  assertTrue(parses(body), "valid JSON")
  assertFalse(body.contains("\\t"), "control characters are gone")
  assertFalse(body.contains("\\n"), "so are newlines")
  assertEqualInt(boundedText(long, maxMessageLen).length.toInt(), maxMessageLen, "cut to the message limit")
  assertTrue(body.length.toInt() < 4000, "a long message cannot make the response long")
}

test "grant names and rows are capped" {
  var names: slice[String] = []
  var i = 0
  while i < 100 {
    names = names.append("NAME_" + toString(i))
    i = i + 1
  }
  assertEqualInt(capNames(names).length.toInt(), maxGrantNames, "names capped")
  var longName = ""
  var j = 0
  while j < 500 {
    longName = longName + "n"
    j = j + 1
  }
  assertEqualInt(capNames([longName])[0].length.toInt(), maxNameLen, "a long name is cut")
  var grants: slice[GrantView] = []
  var k = 0
  while k < 80 {
    grants = grants.append(grant(k, "app_token", ["GITHUB_TOKEN"]))
    k = k + 1
  }
  val newest = newestGrants(grants)
  assertEqualInt(newest.length.toInt(), maxGrantRows, "rows capped")
  assertEqualInt(newest[maxGrantRows - 1].runSeq, 79, "the newest are kept")
  assertEqualInt(newest[0].runSeq, 30, "from the right place")
  val body = renderSummary(baseInput(noPush(), grants))
  assertTrue(parses(body), "valid JSON")
  assertTrue(body.contains("\"credentialGrants\":{\"rows\":80,\"listed\":50,\"truncated\":true"), "says it left some out: " + body)
}

test "a response that would pass the size bound drops the grants and says so" {
  var names: slice[String] = []
  var i = 0
  while i < 100 {
    names = names.append("N")
    i = i + 1
  }
  var wide = ""
  var w = 0
  while w < 100 {
    wide = wide + "w"
    w = w + 1
  }
  var wideNames: slice[String] = []
  var n = 0
  while n < maxGrantNames {
    wideNames = wideNames.append(wide)
    n = n + 1
  }
  var grants: slice[GrantView] = []
  var k = 0
  while k < maxGrantRows {
    grants = grants.append(GrantView(runSeq = k, source = "app_token", mode = "default", harness = "claude", names = wideNames, repos = wideNames, expiresAt = "t", modelSource = ""))
    k = k + 1
  }
  val body = renderSummary(baseInput(noPush(), grants))
  assertTrue(body.length.toInt() <= maxResponseBytes, "within the bound: " + toString(body.length.toInt()))
  assertTrue(parses(body), "still valid JSON")
  assertTrue(body.contains("\"credentialGrants\":{\"rows\":50,\"listed\":0,\"truncated\":true,\"grants\":[]}"), "the grants were dropped and it says so")
}

// ─── Credentials ─────────────────────────────────────────────────────────────
test "the grants show names, source, repositories and expiry, and nothing that could be a value" {
  val body = renderSummary(baseInput(noPush(), [grant(3, "handoff_push", ["GITHUB_TOKEN"])]))
  assertTrue(parses(body), "valid JSON")
  assertTrue(
    body.contains("{\"runSeq\":3,\"source\":\"handoff_push\",\"mode\":\"default\",\"harness\":\"claude\",\"credentialNames\":[\"GITHUB_TOKEN\"],\"repos\":[\"acme/web\"],\"expiresAt\":\"2026-01-02T04:00:00Z\"}"),
    "the row: " + body
  )
  assertFalse(body.contains("digest"), "no grant digest")
  assertFalse(body.contains("installation"), "no installation id")
  assertFalse(body.contains("permissions"), "no permission set")
}

test "the response is valid JSON for every combination of outcome" {
  for status in ["refused", "failed", "nothing_to_push", "pushed_no_pr", "draft_opened", "draft_exists"] {
    val body = renderSummary(baseInput(pushed(status, "code", "9", 1), noGrants()))
    assertTrue(parses(body), "valid JSON for " + status + ": " + body)
  }
}

test "a grant that came through the model proxy says so and a grant that did not shows no new key" {
  val plain = renderSummary(baseInput(noPush(), [grant(3, "none", ["ANTHROPIC_API_KEY"])]))
  assertFalse(plain.contains("modelSource"), "an ordinary grant is rendered exactly as before: " + plain)
  val proxied = GrantView(
    runSeq = 4, source = "none", mode = "default", harness = "claude", names = ["ANTHROPIC_API_KEY"], repos = [],
    expiresAt = "", modelSource = "org_proxy"
  )
  val body = renderSummary(baseInput(noPush(), [proxied]))
  assertTrue(parses(body), "valid JSON")
  assertTrue(body.contains("\"credentialNames\":[\"ANTHROPIC_API_KEY\"],\"repos\":[],\"expiresAt\":\"\",\"modelSource\":\"org_proxy\"}"), "the source: " + body)
}
