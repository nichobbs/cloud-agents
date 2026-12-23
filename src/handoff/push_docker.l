//! CloudAgents.HandoffPushDocker: the real side of the queued end-of-run push of hand-off sessions
//! (docs/runner-credentials.md "The push is queued"): the Docker push container, the real GitHub and the
//! configured Apps behind `CloudAgents.HandoffPushDrain.PushAttempter`, and the handler of
//! `POST /api/maintenance/drain-handoff-push`.
//!
//! Kept apart from `CloudAgents.HandoffPushDrain` (the queue logic, tested against a scripted attempter)
//! because it imports `CloudAgents.Docker`, which a `@test_module` cannot. The decisions are all in the
//! pure `CloudAgents.HandoffPush` / `CloudAgents.HandoffPushQueue` and the tested
//! `CloudAgents.HandoffPushFlow`; this only supplies the real GitHub, the real Docker runner and the
//! Apps. It is Docker-dependent, so it is not unit-tested (docs/runner-credentials.md says how it is
//! checked by hand).
package CloudAgents.HandoffPushDocker

import Std.Core
import Std.Environment
import Web
import CloudAgents.Auth
import CloudAgents.Db
import CloudAgents.Docker
import CloudAgents.GitHubApp
import CloudAgents.HandoffPushDrain
import CloudAgents.HandoffPushFlow
import CloudAgents.HandoffPushQueue
import CloudAgents.PgStore.HandoffPushQueue
import CloudAgents.Repository
import CloudAgents.RunnerBroker

/// The real attempter: one push of one queued row, on the session's own harness image against its
/// workspace volume, with a token minted for the step by the tenant's App then the platform's.
pub record DockerPushAttempter {
  pub unused: String
}

pub func dockerPushAttempter(): DockerPushAttempter {
  return DockerPushAttempter(unused = "")
}

func unavailable(code: in String, message: in String): CloudAgents.HandoffPushFlow.PushOutcome {
  return PushOutcome(status = "refused", code = code, message = message, prNumber = "", prUrl = "", sha = "", commits = 0)
}

impl PushAttempter for DockerPushAttempter {
  func attempt(job: in CloudAgents.PgStore.HandoffPushQueue.QueuedPush): CloudAgents.HandoffPushFlow.PushOutcome {
    val tenantApp = match CloudAgents.RunnerBroker.loadTenantApp(job.tenant) {
      case Ok(t) -> t
      case Err(msg) -> {
        println("WARNING: hand-off push of session " + job.sessionId + ": the organisation's GitHub App could not be read: " + msg)
        return unavailable(CloudAgents.HandoffPushQueue.appUnavailableCode, "the organisation's GitHub App could not be read, so nothing was pushed")
      }
    }
    // A strict organisation never asks the platform, so its key is not read.
    val strict = match tenantApp {
      case Some(t) -> t.strictIsolation
      case None -> false
    }
    var platform: Option[CloudAgents.RunnerBroker.PlatformAccess] = None
    if not strict {
      match CloudAgents.RunnerBroker.loadPlatformAccess(job.tenant) {
        case Ok(x) -> {
          platform = x
        }
        case Err(msg) -> {
          println("WARNING: hand-off push of session " + job.sessionId + ": " + msg)
          return unavailable(CloudAgents.HandoffPushQueue.appUnavailableCode, msg + ", so nothing was pushed")
        }
      }
    }
    val appConfig = match CloudAgents.GitHubApp.configFromEnv() {
      case Ok(c) -> c
      case Err(msg) -> {
        println("WARNING: GitHub App configuration is unusable: " + msg)
        None
      }
    }
    val runner = CloudAgents.Docker.DockerPushRunner(
      sessionId = job.sessionId, harness = job.harness, userId = job.tenant.userId, profileId = job.profileId
    )
    val result = CloudAgents.HandoffPushFlow.pushAndOpenDraftPrFrom(
      CloudAgents.GitHubApp.RealGitHubPort(), runner, tenantApp, platform, appConfig, job.tenant, job.sessionId, job.runSeq, job.repoUrl, job.branch,
      CloudAgents.Repository.nowMillisLong() / 1000.toLong()
    )
    println(
      "hand-off push: session=" + job.sessionId + " run=" + toString(job.runSeq) + " attempt=" + toString(job.attempts) + " status=" +
        result.status +
        " code=" +
        result.code +
        (if result.prNumber.length > 0 { " pr=" + result.prNumber } else { "" })
    )
    return result
  }
}

func digitValue(c: in String): Int {
  if c == "0" {
    return 0
  }
  if c == "1" {
    return 1
  }
  if c == "2" {
    return 2
  }
  if c == "3" {
    return 3
  }
  if c == "4" {
    return 4
  }
  if c == "5" {
    return 5
  }
  if c == "6" {
    return 6
  }
  if c == "7" {
    return 7
  }
  if c == "8" {
    return 8
  }
  if c == "9" {
    return 9
  }
  return -1
}

/// Rows one drain takes: `CLOUD_AGENTS_HANDOFF_PUSH_DRAIN_LIMIT`, a whole number, clamped to
/// `CloudAgents.HandoffPushQueue.maxDrainLimit`; blank or anything else is the default.
func drainLimit(): Int {
  val v = Std.Environment.getVarOrDefault("CLOUD_AGENTS_HANDOFF_PUSH_DRAIN_LIMIT", "")
  var n = 0
  var i = 0
  while i < v.length and i < 6 {
    val d = digitValue(v.substring(i, 1))
    if d < 0 {
      return CloudAgents.HandoffPushQueue.defaultDrainLimit
    }
    n = n * 10 + d
    i = i + 1
  }
  return CloudAgents.HandoffPushQueue.clampDrainLimit(n)
}

/// `POST /api/maintenance/drain-handoff-push`: an operator-only maintenance endpoint for the poller
/// (deploy/maintenance.sh), like `drain-graph-ingest`: no in-process timer, a system-wide sweep, restricted
/// to the operator identity (the maintenance token maps to it). Each call claims at most `drainLimit()`
/// due rows (their claim lasts as long as that many attempts could take), so it is bounded in time; what
/// is left is picked up on the next poll. Answers `{"claimed":N,"closed":N,"retried":N,"gave_up":N,
/// "interrupted":N,"lost":N,"failed_writes":N}`.
pub func drainHandler(): Result[String, Web.ApiError] {
  if CloudAgents.Auth.currentUserId() != CloudAgents.Auth.operatorUserId() {
    return Err(Web.unauthorized("the hand-off push queue may only be drained by the operator identity"))
  }
  match CloudAgents.HandoffPushDrain.drain(dockerPushAttempter(), drainLimit()) {
    case Ok(report) -> return Ok(value = CloudAgents.HandoffPushDrain.reportJson(report))
    case Err(e) -> return Err(Web.internalError("hand-off push drain failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
}
