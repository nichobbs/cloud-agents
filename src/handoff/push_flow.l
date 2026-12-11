//! CloudAgents.HandoffPushFlow: the end-of-run push of a hand-off session's branch and the draft
//! pull request that follows it (docs/rangefinder-handoff.md decision 1, docs/runner-credentials.md
//! "Hand-off runs").
//!
//! The agent in the runner holds a read-only token (`CloudAgents.HandoffPush.runPermissionsJson`),
//! so it cannot push. When a run of a session started by an `rf_` token succeeds, cloud-agents
//! does the push itself, as a NEW credential path with every rule of the existing ones:
//!
//!  1. the kill switch and cancel marker (`Freezes.startRefusal`, which asks `Freezes.gate`) are
//!     asked first, and again just before the token is used;
//!  2. the run's own base grant row is read, and `CloudAgents.HandoffPush.pushDecision` (through
//!     `RunnerCredentials.selectCredentials`) decides whether this run may be pushed for at all;
//!  3. a token is minted with `contents: write` and `pull_requests: write` on the session's ONE
//!     repository, by the same tenant-App-then-platform-App resolution as a run's token
//!     (`RunnerBroker.resolveRepoCredentialWith`) with the vault token forbidden: no App token,
//!     no push, never a fallback;
//!  4. its own `run_credential_grants` row (source `handoff_push`) is written BEFORE the token is
//!     used; if it cannot be written nothing is pushed and the token is revoked;
//!  5. the token goes only into the push container's environment (`PushRunner`) and to GitHub's
//!     API for the default branch and the pull request; it is never logged or stored, and it is
//!     revoked when the step ends, whatever happened.
//!
//! Only the session's `rf/<KEY>-<NUM>-<slug>` branch is pushed, never forced, never the default
//! branch. The pull request is always a draft; cloud-agents never marks one ready or merges it.
//! The Docker side sits behind `PushRunner` and GitHub behind `GitHubPort`, so every outcome here
//! is testable against fakes; the real runner is `CloudAgents.Docker`.
@runtime_checked
package CloudAgents.HandoffPushFlow

import Std.Core
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.Db
import CloudAgents.GitHubApi
import CloudAgents.GitHubApp
import CloudAgents.Handoff
import CloudAgents.HandoffPush
import CloudAgents.HandoffSummary
import CloudAgents.Pg
import CloudAgents.PgStore.CredentialGrants
import CloudAgents.PgStore.Freezes
import CloudAgents.PgStore.HandoffPushOutcomes
import CloudAgents.PgStore.Sessions
import CloudAgents.RunnerBroker
import CloudAgents.RunnerCredentials
import CloudAgents.SecurityEvents

/// Where the container work happens. `runPush` runs the push container (`docker/handoff-push.sh`)
/// against the session's workspace with the token in its environment and returns its log. Err is a
/// container-level failure (no token in it).
pub interface PushRunner {
  func runPush(token: in String, repoRef: in String, branch: in String, base: in String): Result[String, String]
}

/// How the step ended. `status`: `skipped` (not a hand-off session), `refused` (a gate said no
/// before any token was minted or used), `failed` (a token was minted and a later step failed),
/// `nothing_to_push` (the branch has no commits ahead), `pushed_no_pr` (pushed, the draft pull
/// request could not be opened), `draft_opened`, `draft_exists` (the branch already had an open
/// pull request, left as it is). `code` is a stable word; `message` carries no credential.
pub record PushOutcome {
  pub status: String
  pub code: String
  pub message: String
  pub prNumber: String
  pub prUrl: String
  pub sha: String
  pub commits: Int
}

func outcome(status: in String, code: in String, message: in String): PushOutcome {
  return PushOutcome(status = status, code = code, message = message, prNumber = "", prUrl = "", sha = "", commits = 0)
}

func refusedOutcome(code: in String, message: in String): PushOutcome {
  return outcome("refused", code, message)
}

/// The security-trail line of a push: names the session, the run, the source and what happened,
/// never a value.
func recordEvent(
  sc: in CloudAgents.Pg.TenantScope,
  sessionId: in String,
  runSeq: in Int,
  detail: in String,
  result: in CloudAgents.Audit.Outcome
): Unit {
  val target = CloudAgents.Audit.sanitize(
    "session:" + sessionId + ";run:" + toString(runSeq) + ";source:" + CloudAgents.RunnerCredentials.pushGrantSource + ";" + detail, 400
  )
  val _ = CloudAgents.SecurityEvents.record(
    sc.tenantId, sc.userId, CloudAgents.Audit.ActRunnerCredentials, target, result, CloudAgents.Audit.RsNone
  )
  return ()
}

func refuseRecorded(sc: in CloudAgents.Pg.TenantScope, sessionId: in String, runSeq: in Int, code: in String, message: in String): PushOutcome {
  recordEvent(sc, sessionId, runSeq, "refused:" + code, CloudAgents.Audit.OutFailure)
  println("hand-off push refused for session " + sessionId + " (" + code + "): " + message)
  return refusedOutcome(code, message)
}

func statusText(what: in String, e: in String): String {
  val status = CloudAgents.GitHubApi.httpStatusOf(e)
  if status == 0 {
    return what + ": GitHub could not be reached"
  }
  return what + ": GitHub answered " + toString(status)
}

/// The part of the step that holds the token. The caller revokes it afterwards, always.
func withToken(
  port: in CloudAgents.GitHubApp.GitHubPort,
  runner: in PushRunner,
  sc: in CloudAgents.Pg.TenantScope,
  sessionId: in String,
  runSeq: in Int,
  branch: in String,
  base: in CloudAgents.PgStore.CredentialGrants.StoredGrant,
  repoRef: in String,
  owner: in String,
  token: in String,
  expiresAt: in String,
  installationId: in String
): PushOutcome {
  // 4. Its own grant row, BEFORE the token is used for anything.
  val g = CloudAgents.HandoffPush.pushGrant(
    sessionId, runSeq, sc.tenantId, sc.userId, base.harness, base.mode, repoRef, expiresAt, installationId
  )
  match CloudAgents.PgStore.CredentialGrants.record(g) {
    case Ok(_) -> ()
    case Err(e) -> {
      println("ERROR: could not record the push credential grant of session " + sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
      return outcome("failed", "grant_not_recorded", "could not record the push credential, so nothing was pushed")
    }
  }
  recordEvent(
    sc, sessionId, runSeq, "mode:" + base.mode + ";repo:" + repoRef + ";digest:" + CloudAgents.RunnerCredentials.grantDigest(g).substring(0, 16),
    CloudAgents.Audit.OutSuccess
  )
  // A freeze or cancel that landed while the token was being minted and recorded still wins.
  val late = CloudAgents.PgStore.Freezes.startRefusal(sessionId, sc)
  if late.length > 0 {
    recordEvent(sc, sessionId, runSeq, "refused:frozen_late", CloudAgents.Audit.OutFailure)
    return outcome("failed", "frozen", late)
  }
  // The base of the pull request: the repository's default branch, read with the token.
  val repoBody = match port.get("/repos/" + repoRef, token) {
    case Ok(b) -> b
    case Err(e) -> return outcome("failed", "repo_unreadable", statusText("reading the repository", e))
  }
  val baseBranch = CloudAgents.Auth.parseJsonString(repoBody, "default_branch")
  if not CloudAgents.HandoffPush.baseBranchOk(baseBranch) {
    return outcome("failed", "repo_unreadable", "GitHub named no usable default branch for the repository")
  }
  // 5. The push, in a container that holds the token and nothing the agent controls.
  val logs = match runner.runPush(token, repoRef, branch, baseBranch) {
    case Ok(l) -> l
    case Err(m) -> return outcome("failed", "push_container", CloudAgents.HandoffPush.sanitiseDetail(m, token))
  }
  val pushed = CloudAgents.HandoffPush.parsePushLog(logs, token)
  if not pushed.ok {
    if pushed.code == "no_commits" {
      return outcome("nothing_to_push", "no_commits", "the branch has no commits ahead of the default branch, so nothing was pushed")
    }
    return outcome("failed", pushed.code, "the branch was not pushed (" + pushed.code + ")" + (if pushed.detail.length > 0 { ": " + pushed.detail } else { "" }))
  }
  // The draft pull request. An open one for this branch is left alone.
  val head = owner + ":" + branch
  val existing = match port.get("/repos/" + repoRef + "/pulls?state=open&head=" + head, token) {
    case Ok(b) -> b
    case Err(e) -> return PushOutcome(
      status = "pushed_no_pr", code = "pr_lookup_failed", message = statusText("looking for an existing pull request", e), prNumber = "",
      prUrl = "", sha = pushed.sha, commits = pushed.commits
    )
  }
  val existingNumber = CloudAgents.Auth.parseJsonNumber(existing, "number")
  if existingNumber.length > 0 {
    return PushOutcome(
      status = "draft_exists", code = "ok", message = "the branch already has an open pull request, which was left as it is",
      prNumber = existingNumber, prUrl = CloudAgents.Auth.parseJsonString(existing, "html_url"), sha = pushed.sha, commits = pushed.commits
    )
  }
  // The script could not count the commits ahead of the default branch (#1441): the branch is pushed,
  // but a pull request with nothing in it would only fail at GitHub (422), so none is opened blindly.
  if pushed.commits < 0 {
    return PushOutcome(
      status = "pushed_no_pr", code = "ahead_unknown",
      message = "the branch was pushed, but the number of commits ahead of the default branch could not be counted, so no pull request was opened",
      prNumber = "", prUrl = "", sha = pushed.sha, commits = pushed.commits
    )
  }
  val request = CloudAgents.HandoffPush.createPullJson(
    CloudAgents.HandoffPush.prTitle(branch), head, baseBranch, CloudAgents.HandoffPush.prBody(sessionId, branch, runSeq, pushed.commits)
  )
  match port.post("/repos/" + repoRef + "/pulls", token, request) {
    case Ok(reply) -> {
      return PushOutcome(
        status = "draft_opened", code = "ok", message = "", prNumber = CloudAgents.Auth.parseJsonNumber(reply, "number"),
        prUrl = CloudAgents.Auth.parseJsonString(reply, "html_url"), sha = pushed.sha, commits = pushed.commits
      )
    }
    case Err(e) -> {
      return PushOutcome(
        status = "pushed_no_pr", code = "pr_failed", message = statusText("opening the draft pull request", e), prNumber = "", prUrl = "",
        sha = pushed.sha, commits = pushed.commits
      )
    }
  }
}

/// The push step itself (see `pushAndOpenDraftPr`, which also keeps the outcome).
func pushStep(
  port: in CloudAgents.GitHubApp.GitHubPort,
  runner: in PushRunner,
  tenantApp: in Option[CloudAgents.RunnerBroker.TenantApp],
  app: in Option[CloudAgents.GitHubApp.AppConfig],
  sc: in CloudAgents.Pg.TenantScope,
  sessionId: in String,
  repoUrl: in String,
  branch: in String,
  nowSeconds: in Long
): PushOutcome {
  if not CloudAgents.Handoff.isHandoffUserId(sc.userId) {
    return outcome("skipped", "not_handoff", "not a hand-off session")
  }
  val problem = CloudAgents.HandoffPush.branchProblem(branch)
  if problem.length > 0 {
    return refuseRecorded(sc, sessionId, -1, "bad_branch", "the session's branch is not a hand-off branch, so it is not pushed: " + problem)
  }
  // 1. The kill switch and the cancel marker.
  val early = CloudAgents.PgStore.Freezes.startRefusal(sessionId, sc)
  if early.length > 0 {
    return refuseRecorded(sc, sessionId, -1, "frozen", early)
  }
  // 2. The run's own base grant.
  val runSeq = match CloudAgents.PgStore.Sessions.currentRunSeq(sessionId, sc) {
    case Ok(Some(n)) -> n
    case Ok(None) -> return refuseRecorded(sc, sessionId, -1, "no_run", "no run is in progress for this session, so nothing is pushed")
    case Err(e) -> {
      println("ERROR: could not read the run number for a hand-off push: " + CloudAgents.Db.dbErrorMessage(e))
      return refuseRecorded(sc, sessionId, -1, "unavailable", "could not determine the run in progress")
    }
  }
  val rows = match CloudAgents.PgStore.CredentialGrants.listForSession(sessionId, sc.tenantId) {
    case Ok(r) -> r
    case Err(e) -> {
      println("ERROR: could not read the credential grants for a hand-off push: " + CloudAgents.Db.dbErrorMessage(e))
      return refuseRecorded(sc, sessionId, runSeq, "unavailable", "the run's credential grant could not be read")
    }
  }
  var baseRow: Option[CloudAgents.PgStore.CredentialGrants.StoredGrant] = None
  var alreadyPushed = false
  for r in rows {
    if r.runSeq == runSeq {
      if r.repoSource == CloudAgents.RunnerCredentials.pushGrantSource {
        alreadyPushed = true
      } else if CloudAgents.RunnerCredentials.isBaseGrantSource(r.repoSource) {
        baseRow = Some(value = r)
      }
    }
  }
  if alreadyPushed {
    return refuseRecorded(sc, sessionId, runSeq, "already_pushed", "this run's branch was already pushed once; a new message starts a new run")
  }
  val base = match baseRow {
    case Some(b) -> b
    case None -> return refuseRecorded(sc, sessionId, runSeq, "no_grant", "this run has no credential grant on record, so nothing is pushed")
  }
  val plan = CloudAgents.RunnerCredentials.planRepos(repoUrl, "")
  if not plan.coverable or plan.refs.length != 1 {
    return refuseRecorded(sc, sessionId, runSeq, "repo_not_covered", "the session's repository is not one GitHub repository an App token can cover")
  }
  val repoRef = plan.refs[0]
  val decision = CloudAgents.HandoffPush.pushDecision(
    sc.userId, branch, base.repoSource, base.mode, base.harness,
    CloudAgents.RunnerCredentials.namesFromJsonArray(base.credentialNames),
    CloudAgents.RunnerCredentials.namesFromJsonArray(base.appRepos), repoRef
  )
  if not decision.allowed {
    return refuseRecorded(sc, sessionId, runSeq, decision.code, decision.message)
  }
  // 3. The token: an App token or nothing. `requireApp` is true so a vault fallback cannot happen.
  val credential = CloudAgents.RunnerBroker.resolveRepoCredentialWith(
    port, tenantApp, app, true, true, repoUrl, "", CloudAgents.HandoffPush.pushPermissionsJson(), nowSeconds
  )
  match credential {
    case AppToken(token, expiresAt, installationId, _, _) -> {
      val result = withToken(
        port, runner, sc, sessionId, runSeq, branch, base, repoRef, plan.owner, token, expiresAt, installationId
      )
      // Whatever happened, the push token ends here.
      match CloudAgents.GitHubApp.revokeToken(port, token) {
        case Ok(_) -> ()
        case Err(e) -> println("WARNING: could not revoke the push token of session " + sessionId + " (it expires on its own): " + e)
      }
      val ok = result.status == "draft_opened" or result.status == "draft_exists" or result.status == "nothing_to_push"
      recordEvent(
        sc, sessionId, runSeq, "result:" + result.status + ":" + result.code + (if result.prNumber.length > 0 { ";pr:" + result.prNumber } else { "" }),
        if ok { CloudAgents.Audit.OutSuccess } else { CloudAgents.Audit.OutFailure }
      )
      if not ok {
        println("hand-off push of session " + sessionId + " ended " + result.status + " (" + result.code + "): " + result.message)
      }
      return result
    }
    case RepoRefused(message) -> return refuseRecorded(sc, sessionId, runSeq, "no_app_token", message)
    case VaultFallback(_, reason) -> return refuseRecorded(
      sc, sessionId, runSeq, "no_app_token", "no GitHub App token could be minted for the push (" + reason + "); the user's own token is never used to push"
    )
    case NoRepoCredential -> return refuseRecorded(sc, sessionId, runSeq, "no_app_token", "no GitHub App token could be minted for the push")
  }
}

/// The run number a push outcome is kept against: the run in progress (a hand-off push runs while the
/// run is still in progress, so normally this), else the session's latest run (a push refused because no
/// run is in progress belongs to the run that just ended), else -1 when neither can be read, which matches
/// no run in the summary (#1443: the summary shows only the current run's outcome).
func runSeqOf(sc: in CloudAgents.Pg.TenantScope, sessionId: in String): Int {
  return match CloudAgents.PgStore.Sessions.currentRunSeq(sessionId, sc) {
    case Ok(Some(n)) -> n
    case _ -> match CloudAgents.PgStore.Sessions.latestRunSeq(sessionId, sc) {
      case Ok(Some(n)) -> n
      case _ -> -1
    }
  }
}

/// Keep the outcome of a push step in `handoff_push_outcomes`, for `GET /api/sessions/{id}/handoff-summary`.
/// Best-effort like the rest of the step: a failure to record is logged, never changes the outcome and
/// never fails the run. A `skipped` outcome and the refusal of a second push in one run are not recorded
/// (`CloudAgents.HandoffSummary.shouldRecordOutcome`), so they never replace what the first push did.
func keepOutcome(sc: in CloudAgents.Pg.TenantScope, sessionId: in String, branch: in String, result: in PushOutcome): Unit {
  if not CloudAgents.HandoffSummary.shouldRecordOutcome(result.status, result.code) {
    return ()
  }
  match CloudAgents.PgStore.HandoffPushOutcomes.recordOutcome(
    sc, sessionId, runSeqOf(sc, sessionId), branch, result.status, result.code, result.message, result.prNumber, result.prUrl, result.sha,
    result.commits
  ) {
    case Ok(_) -> ()
    case Err(e) -> println("WARNING: could not record the hand-off push outcome of session " + sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
  }
  return ()
}

/// Push the session's hand-off branch and open its draft pull request, at the end of a
/// SUCCESSFUL run (the caller guarantees that; a failed run is never pushed). Never throws; the
/// outcome says what happened, the security trail records it and `handoff_push_outcomes` keeps it
/// for the hand-off summary. See the package comment for the order of the steps. `tenantApp` and
/// `app` are the organisation's own App and the platform App, as
/// `RunnerBroker.resolveRepoCredentialWith` takes them; the deployment's
/// `CLOUD_AGENTS_REQUIRE_APP_TOKENS` is not consulted because the push always requires an App token.
pub func pushAndOpenDraftPr(
  port: in CloudAgents.GitHubApp.GitHubPort,
  runner: in PushRunner,
  tenantApp: in Option[CloudAgents.RunnerBroker.TenantApp],
  app: in Option[CloudAgents.GitHubApp.AppConfig],
  sc: in CloudAgents.Pg.TenantScope,
  sessionId: in String,
  repoUrl: in String,
  branch: in String,
  nowSeconds: in Long
): PushOutcome {
  val result = pushStep(port, runner, tenantApp, app, sc, sessionId, repoUrl, branch, nowSeconds)
  keepOutcome(sc, sessionId, branch, result)
  return result
}
