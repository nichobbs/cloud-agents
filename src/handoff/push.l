//! CloudAgents.HandoffPush: the pure rules of the end-of-run push and draft pull request of a
//! hand-off session (docs/rangefinder-handoff.md decision 1, docs/runner-credentials.md
//! "Hand-off runs").
//!
//! A session started by an `rf_` token has an owner that is not a user (`handoff:<token id>`).
//! The agent in its runner holds a READ-ONLY repository token (`runPermissionsJson`); at the end
//! of a successful run cloud-agents itself pushes the `rf/<KEY>-<NUM>-<slug>` branch and opens a
//! draft pull request, with a second token minted for that one step (`pushPermissionsJson`). This
//! package holds what can be decided without a database, Docker or GitHub: which permission set a
//! token gets, whether a run may be pushed at all (`pushDecision`, through the one credential
//! policy `selectCredentials`), the branch that may be pushed, the grant row that records the
//! push token, how the push container's log is read, and the pull request's title, body and JSON.
//!
//! Nothing here handles a token value except `parsePushLog`, which only ever removes it.
@runtime_checked
package CloudAgents.HandoffPush

import Std.Core
import CloudAgents.Handoff
import CloudAgents.RunnerCredentials
import CloudAgents.Streaming
import CloudAgents.Text

// ─── Permission sets ─────────────────────────────────────────────────────────
/// What the token inside a hand-off run's container may do: read the repository and its pull
/// requests and checks, write nothing. GitHub rejects a push made with it, so the agent cannot
/// push (docs/rangefinder-handoff.md decision 1; answers the question of how the agent is kept
/// from pushing itself).
pub func readOnlyPermissionsJson(): String {
  return "{\"checks\":\"read\",\"contents\":\"read\",\"metadata\":\"read\",\"pull_requests\":\"read\"}"
}

/// What the push token may do: write the branch and open the pull request, on the session's
/// repository only. It is minted for the end-of-run step, never handed to a container that runs
/// the agent, and revoked when the step ends.
pub func pushPermissionsJson(): String {
  return "{\"contents\":\"write\",\"metadata\":\"read\",\"pull_requests\":\"write\"}"
}

/// The permissions of the repository token of a run owned by `ownerUserId`: read-only for a
/// hand-off token's synthetic owner, the ordinary set for everyone else.
pub func runPermissionsJson(ownerUserId: in String): String {
  if CloudAgents.Handoff.isHandoffUserId(ownerUserId) {
    return readOnlyPermissionsJson()
  }
  return CloudAgents.RunnerCredentials.permissionsJson()
}

/// The permissions a RENEWAL of a run's token is minted with, from the permissions its base grant
/// recorded: exactly the ordinary set when that is what was recorded (every row before hand-off
/// sessions existed), otherwise the read-only set. A renewal never widens a run's token, and a
/// value it does not recognise narrows, never widens.
pub func renewalPermissionsJson(recorded: in String): String {
  if recorded == CloudAgents.RunnerCredentials.permissionsJson() {
    return recorded
  }
  return readOnlyPermissionsJson()
}

// ─── The branch ──────────────────────────────────────────────────────────────
/// Why `branch` may not be pushed, or "". Only a hand-off branch (`rf/<KEY>-<NUM>-<slug>`, the
/// shape `CloudAgents.Handoff.branchProblem` enforces when the session is created) is ever
/// pushed, so the default branch, `HEAD`, a ref path and a name with `..` or a space are all
/// refused by construction.
pub func branchProblem(branch: in String): String {
  return CloudAgents.Handoff.branchProblem(branch)
}

/// The one refspec pushed, `refs/heads/<branch>:refs/heads/<branch>`, with no `+` (never forced).
/// Empty when the branch is not a hand-off branch.
pub func pushRefspec(branch: in String): String {
  if branchProblem(branch).length > 0 {
    return ""
  }
  return "refs/heads/" + branch + ":refs/heads/" + branch
}

// ─── The decision ────────────────────────────────────────────────────────────
/// The answer to "may this run's branch be pushed now?". `code` is a stable word (`ok`,
/// `not_handoff`, `bad_branch`, `no_app_token`, `not_permitted`, `repo_not_granted`) and `message`
/// says why in words that carry no credential.
pub record PushDecision {
  pub allowed: Bool
  pub code: String
  pub message: String
}

func refused(code: in String, message: in String): PushDecision {
  return PushDecision(allowed = false, code = code, message = message)
}

func hasName(names: in slice[String], name: in String): Bool {
  for n in names {
    if n == name {
      return true
    }
  }
  return false
}

/// Decide from what the run's BASE grant row says. `ownerUserId` is the session's owner (a
/// hand-off token's synthetic owner, or nothing is pushed); `baseRepoSource`, `mode`, `harness`,
/// `grantedNames` and `baseRepos` are that row's. In order: the owner is a hand-off owner; the
/// branch is a hand-off branch; the run itself used a GitHub App token (a run on the vault token,
/// or on none, is never pushed for: no App token can be minted for it, and the vault token is
/// never used here); the credential policy `selectCredentials`, the one every run's credentials
/// pass through, offers `GITHUB_TOKEN` to this run (a `selected` profile that does not grant it
/// does not); and the session's repository is one the run's own token covered.
pub func pushDecision(
  ownerUserId: in String,
  branch: in String,
  baseRepoSource: in String,
  mode: in String,
  harness: in String,
  grantedNames: in slice[String],
  baseRepos: in slice[String],
  repoRef: in String
): PushDecision {
  if not CloudAgents.Handoff.isHandoffUserId(ownerUserId) {
    return refused("not_handoff", "this session was not started by a hand-off token, so cloud-agents does not push for it")
  }
  val problem = branchProblem(branch)
  if problem.length > 0 {
    return refused("bad_branch", "the session's branch is not a hand-off branch, so it is not pushed: " + problem)
  }
  if not CloudAgents.RunnerCredentials.isAppTokenSource(baseRepoSource) {
    return refused(
      "no_app_token",
      "the run did not use a GitHub App token (it used the vault GITHUB_TOKEN, or none), so no push token is minted: the user's own token is never used to push"
    )
  }
  val offered: slice[String] = [CloudAgents.RunnerCredentials.repoCredentialName]
  val blank: slice[String] = [""]
  val kept = CloudAgents.RunnerCredentials.selectCredentials(false, mode, harness, offered, blank, false, false, grantedNames, "")
  if kept.names.length == 0 or not hasName(grantedNames, CloudAgents.RunnerCredentials.repoCredentialName) {
    return refused("not_permitted", "this run's credential policy does not grant it a GitHub token, so its branch is not pushed")
  }
  var covered = false
  for r in baseRepos {
    if CloudAgents.RunnerCredentials.sameRepoRef(r, repoRef) {
      covered = true
    }
  }
  if not covered {
    return refused("repo_not_granted", "the session's repository is not one the run's own token covered, so its branch is not pushed")
  }
  return PushDecision(allowed = true, code = "ok", message = "")
}

// ─── The grant row ───────────────────────────────────────────────────────────
/// The row that records the push token before it is used: source `handoff_push`, the one name
/// `GITHUB_TOKEN`, the one repository, the push permissions and the token's expiry. `mode` and
/// `harness` are the run's own, so the row reads as part of that run.
pub func pushGrant(
  sessionId: in String,
  runSeq: in Int,
  tenantId: in String,
  userId: in String,
  harness: in String,
  mode: in String,
  repoRef: in String,
  expiresAt: in String,
  installationId: in String
): CloudAgents.RunnerCredentials.GrantRecord {
  val names: slice[String] = [CloudAgents.RunnerCredentials.repoCredentialName]
  val repos: slice[String] = [repoRef]
  return CloudAgents.RunnerCredentials.GrantRecord(
    sessionId = sessionId, runSeq = runSeq, tenantId = tenantId, userId = userId, harness = harness, mode = mode,
    credentialNames = names, repoSource = CloudAgents.RunnerCredentials.pushGrantSource, appRepos = repos,
    appPermissions = pushPermissionsJson(), appTokenExpiresAt = expiresAt, installationId = installationId, appFallback = "", modelSource = ""
  )
}

// ─── The push container's log ────────────────────────────────────────────────
/// What the push container reported. `code` is `ok` or one of `unknown`, `bad_input`,
/// `no_workspace`, `fetch_failed`, `no_commits`, `push_rejected`, `push_denied`, `push_failed`;
/// `sha` is the pushed commit; `commits` how many it is ahead of the default branch (-1 when the
/// script could not tell); `detail` is a single sanitised line, empty on success.
pub record PushResult {
  pub ok: Bool
  pub code: String
  pub sha: String
  pub commits: Int
  pub detail: String
}

val okMarker = "CLOUD_AGENTS_PUSH_OK "
val errMarker = "CLOUD_AGENTS_PUSH_ERR "
val detailMarker = "CLOUD_AGENTS_PUSH_DETAIL "

func failedResult(code: in String, detail: in String): PushResult {
  return PushResult(ok = false, code = code, sha = "", commits = 0, detail = detail)
}

func isHexChar(c: in Int): Bool {
  return (c >= 48 and c <= 57) or (c >= 97 and c <= 102)
}

func isHexSha(s: in String): Bool {
  if s.length != 40 and s.length != 64 {
    return false
  }
  var i = 0
  while i < s.length {
    if not isHexChar(s.codeUnitAt(i)) {
      return false
    }
    i = i + 1
  }
  return true
}

func allDigits(s: in String): Bool {
  if s.length == 0 or s.length > 9 {
    return false
  }
  var i = 0
  while i < s.length {
    val c = s.codeUnitAt(i)
    if c < 48 or c > 57 {
      return false
    }
    i = i + 1
  }
  return true
}

func digitsValue(s: in String): Int {
  var n = 0
  var i = 0
  while i < s.length {
    n = n * 10 + (s.codeUnitAt(i) - 48)
    i = i + 1
  }
  return n
}

func knownErrorCode(code: in String): Bool {
  return code == "bad_input" or code == "no_workspace" or code == "fetch_failed" or code == "no_commits" or
    code == "push_rejected" or code == "push_denied" or code == "push_failed"
}

/// The rest of the line that starts with `marker`, if the log has one at the start of a line.
func lineAfter(log: in String, marker: in String): Option[String] {
  var from = 0
  while true {
    val idx = CloudAgents.Text.indexOfFrom(log, marker, from)
    if idx < 0 {
      return None
    }
    if idx == 0 or log.substring(idx - 1, 1) == "\n" {
      val start = idx + marker.length.toInt()
      var nl = CloudAgents.Text.indexOfFrom(log, "\n", start)
      if nl < 0 {
        nl = log.length.toInt()
      }
      return Some(value = log.substring(start, nl - start).trim())
    }
    from = idx + marker.length.toInt()
  }
  return None
}

/// One line of printable text, at most 200 characters, with `token` and the headers git could
/// echo removed. Anything else a log carried is dropped.
pub func sanitiseDetail(text: in String, token: in String): String {
  var t = text
  if token.length > 0 {
    while t.contains(token) {
      t = t.replace(token, "***")
    }
  }
  var acc = ""
  var i = 0
  while i < t.length and acc.length < 200 {
    val c = t.substring(i, 1)
    if not CloudAgents.Text.isControlChar(c) {
      acc = acc + c
    }
    i = i + 1
  }
  return acc.trim()
}

/// Read the push container's log (the `CLOUD_AGENTS_PUSH_*` marker lines `docker/handoff-push.sh`
/// prints). Fails closed: a log with no recognised success line is a failure, an unrecognised
/// error word becomes `unknown`, a sha that is not 40 or 64 hex characters is not a success.
/// `token` is removed from the detail in case a message echoed it.
pub func parsePushLog(log: in String, token: in String): PushResult {
  val detail = match lineAfter(log, detailMarker) {
    case Some(d) -> sanitiseDetail(d, token)
    case None -> ""
  }
  match lineAfter(log, errMarker) {
    case Some(code) -> {
      val word = if knownErrorCode(code) { code } else { "unknown" }
      return failedResult(word, detail)
    }
    case None -> ()
  }
  match lineAfter(log, okMarker) {
    case Some(rest) -> {
      val sp = rest.indexOf(" ")
      if sp < 0 {
        return failedResult("unknown", "the push container's success line was malformed")
      }
      val sha = rest.substring(0, sp)
      val countText = rest.substring(sp + 1, rest.length.toInt() - sp - 1).trim()
      if not isHexSha(sha) {
        return failedResult("unknown", "the push container's success line carried no commit id")
      }
      var commits = -1
      if allDigits(countText) {
        commits = digitsValue(countText)
      }
      return PushResult(ok = true, code = "ok", sha = sha, commits = commits, detail = "")
    }
    case None -> return failedResult("unknown", "the push container reported nothing")
  }
}

// ─── The container's environment ─────────────────────────────────────────────
/// The environment of the push container (docs/runner-credentials.md "Hand-off runs"): the inspect
/// mode `push` and the four inputs `docker/handoff-push.sh` reads. `base` may be "" (the commit
/// count is then not checked). Nothing else: no run credential, no callback token, no vault value.
pub func pushEnvs(token: in String, repoRef: in String, branch: in String, base: in String): slice[String] {
  var envs: slice[String] = [
    "CLOUD_AGENTS_INSPECT_MODE=push",
    "CLOUD_AGENTS_PUSH_TOKEN=" + token,
    "CLOUD_AGENTS_PUSH_REPO=" + repoRef,
    "CLOUD_AGENTS_PUSH_BRANCH=" + branch
  ]
  if base.length > 0 {
    envs = envs.append("CLOUD_AGENTS_PUSH_BASE=" + base)
  }
  return envs
}

// ─── The pull request ────────────────────────────────────────────────────────
/// A readable title from `rf/PROJ-123-add-login`: `PROJ-123: add login`. The branch as given when
/// it is not a hand-off branch.
pub func prTitle(branch: in String): String {
  if branchProblem(branch).length > 0 {
    return branch
  }
  val rest = branch.substring(3, branch.length.toInt() - 3)
  val d1 = rest.indexOf("-")
  val afterKey = rest.substring(d1 + 1, rest.length.toInt() - d1 - 1)
  val d2 = afterKey.indexOf("-")
  val ticket = rest.substring(0, d1) + "-" + afterKey.substring(0, d2)
  val slug = afterKey.substring(d2 + 1, afterKey.length.toInt() - d2 - 1)
  var words = ""
  var i = 0
  while i < slug.length {
    val c = slug.substring(i, 1)
    words = words + (if c == "-" { " " } else { c })
    i = i + 1
  }
  return ticket + ": " + words
}

/// The body of the draft pull request. It says who opened it and why it is a draft, and claims
/// nothing about the work: nothing in it is a verification, an approval or a test result.
pub func prBody(sessionId: in String, branch: in String, runSeq: in Int, commits: in Int): String {
  val ahead = if commits >= 0 { toString(commits) + " commit(s) ahead of the default branch" } else { "commits not counted" }
  return "Opened as a **draft** by cloud-agents at the end of run " + toString(runSeq) + " of session `" + sessionId + "`, from branch `" +
    branch + "` (" + ahead + ").\n\n" +
    "- The agent that did the work held a read-only repository token. cloud-agents pushed this branch itself, and no other branch.\n" +
    "- Nothing here is approved, verified or tested by cloud-agents. A person reviews it, marks it ready for review and merges it with their own tools.\n"
}

/// The body of `POST /repos/{owner}/{repo}/pulls`: always a draft.
pub func createPullJson(title: in String, head: in String, base: in String, body: in String): String {
  return "{\"title\":\"" + CloudAgents.Streaming.jsonEscape(title) + "\",\"head\":\"" + CloudAgents.Streaming.jsonEscape(head) +
    "\",\"base\":\"" + CloudAgents.Streaming.jsonEscape(base) + "\",\"body\":\"" + CloudAgents.Streaming.jsonEscape(body) +
    "\",\"draft\":true,\"maintainer_can_modify\":false}"
}

/// Whether `name` is usable as the PR's base branch from GitHub's `default_branch`: a plain
/// branch name of safe characters (it goes into a JSON body and a container environment).
pub func baseBranchOk(name: in String): Bool {
  if name.length == 0 or name.length > 100 or name.startsWith("-") or name.startsWith("/") or name.endsWith("/") or name.contains("..") {
    return false
  }
  var i = 0
  while i < name.length {
    val c = name.codeUnitAt(i)
    val ok = (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 45 or c == 46 or c == 47 or c == 95
    if not ok {
      return false
    }
    i = i + 1
  }
  return true
}
