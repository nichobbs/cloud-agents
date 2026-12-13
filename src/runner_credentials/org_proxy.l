//! CloudAgents.OrgProxyStart: the store-backed half of the start-path wiring for runs that use their organisation's
//! model key through the model proxy (docs/org-model-credentials.md section 4, PR 6). The pure rules are
//! `CloudAgents.OrgModelSelection`; this package reads the stores and writes the two rows (the run's proxy token and its
//! grant record), so `createRunnerContainer` (an async package a test cannot call) stays a thin caller.
//!
//! The order, which `createRunnerContainer` keeps, with each step failing closed:
//!
//!  1. the freeze gate (`Freezes.startRefusal`, in `createRunnerContainer`, BEFORE anything here);
//!  2. `plan`: is the run opted in, which key names the organisation stored (names only, never decrypted), the
//!     refusal decision, and the run caps (`CloudAgents.PgStore.ModelCaps.checkRunCaps`; an `Err` refuses);
//!  3. `mintAndRecord`: mint the per-run `mrt_` token (PR 3), then record the grant (`model_source = 'org_proxy'`,
//!     on the BASE row only, which the caps count). A grant that cannot be written revokes the token again and the
//!     run is not started; the token exists only in memory until the container is created, so no request can use
//!     it before the grant is on record;
//!  4. `createRunnerContainer` creates the container with the token in its environment (`withModelProxy`). A create
//!     that fails calls `revokeRun` (reason `start_failed`).
//!
//! The same `plan` answers admission (`POST .../messages` of a hand-off token), so a send that cannot run is refused
//! with 409 or 429 BEFORE a run is queued (decision Q4).
//!
//! Nothing here logs or stores a token, a key or a hash.
@runtime_checked
package CloudAgents.OrgProxyStart

import Std.Core
import Std.Environment
import CloudAgents.Audit
import CloudAgents.Db
import CloudAgents.Handoff
import CloudAgents.OrgModelSelection
import CloudAgents.PgStore.HandoffTokens
import CloudAgents.PgStore.ModelCaps
import CloudAgents.PgStore.RunModelTokens
import CloudAgents.PgStore.TenantModelCredentials
import CloudAgents.RunModelTokens
import CloudAgents.RunnerBroker
import CloudAgents.RunnerCredentials
import CloudAgents.Scope
import CloudAgents.SecurityEvents

/// What `plan` decided. `applies` is false for every run that is not an org-proxy run (not a hand-off owner, a token
/// without the flag, an observer): such a run proceeds exactly as it always has and nothing else here is touched. For an
/// org-proxy run `code` is "" when it may go ahead (then `provider`, `baseUrl` and `keyScope` are set), or a refusal: `code`
/// is machine readable, `message` is for people, `status` is the HTTP status admission answers (409, or 429 for the caps).
pub record Plan {
  pub applies: Bool
  pub code: String
  pub message: String
  pub status: Int
  pub provider: String
  pub baseUrl: String
  pub keyScope: slice[String]
}

/// A run that does not use the organisation's key: nothing changes for it.
pub func notApplicable(): Plan {
  return Plan(applies = false, code = "", message = "", status = 200, provider = "", baseUrl = "", keyScope = [])
}

func refused(code: in String, message: in String, status: in Int): Plan {
  return Plan(applies = true, code = code, message = message, status = status, provider = "", baseUrl = "", keyScope = [])
}

/// The message of a cap check that could not be answered (a failed count): the run is refused, not let through.
pub func capsUnreadableMessage(): String {
  return "the run caps for this organisation's model key could not be checked, so the run was refused; try again shortly"
}

/// The configured base URL for the Anthropic route (`CLOUD_AGENTS_MODEL_PROXY_ANTHROPIC_URL`), "" when unset.
pub func anthropicUrl(): String {
  return Std.Environment.getVarOrDefault(CloudAgents.OrgModelSelection.anthropicUrlVar, "").trim()
}

/// The configured base URL for the Google route (`CLOUD_AGENTS_MODEL_PROXY_GOOGLE_URL`), "" when unset.
pub func googleUrl(): String {
  return Std.Environment.getVarOrDefault(CloudAgents.OrgModelSelection.googleUrlVar, "").trim()
}

/// Whether the genuine Antigravity route is on (`CLOUD_AGENTS_ORG_PROXY_ANTIGRAVITY` exactly `1`). Off by default.
pub func antigravityOn(): Bool {
  return CloudAgents.OrgModelSelection.antigravityRouteOn(
    Std.Environment.getVarOrDefault(CloudAgents.OrgModelSelection.antigravitySwitchVar, "")
  )
}

/// Decide whether the run of `userId` in `tenantId` with `harness` is an org-proxy run, and whether it may go ahead, with the
/// URLs, the Antigravity switch and the cap limits given (so a test sets them without the environment). `Err` only when a
/// store cannot be read (the caller refuses the run).
///
/// Not applicable (the vault path, unchanged): the owner is not a hand-off token's synthetic user, or the token has no row, no
/// flag, or is not live. Applicable: the organisation's stored key NAMES are read (no decryption), `decide` picks the keyScope or
/// a refusal, and only for a run that may go ahead the two run caps are checked (an unreadable count refuses it: fail closed).
pub func planWith(
  tenantId: in String,
  userId: in String,
  harness: in String,
  anthropicBase: in String,
  googleBase: in String,
  antigravityEnabled: in Bool,
  tokenCap: in Int,
  orgCap: in Int
): Result[Plan, CloudAgents.Db.DbError] {
  val tokenId = CloudAgents.Handoff.tokenIdOfUserId(userId)
  if tokenId.length.toInt() == 0 {
    return Ok(value = notApplicable())
  }
  val row = CloudAgents.PgStore.HandoffTokens.optInRow(tenantId, tokenId)?
  if not CloudAgents.OrgModelSelection.optIn(userId, row) {
    return Ok(value = notApplicable())
  }
  val sc = CloudAgents.Scope.TenantScope(tenantId = tenantId, userId = userId)
  val stored = CloudAgents.PgStore.TenantModelCredentials.listNames(sc)?
  var names: slice[String] = []
  for s in stored {
    names = names.append(s.name)
  }
  val d = CloudAgents.OrgModelSelection.decide(harness, names, anthropicBase, googleBase, antigravityEnabled)
  if d.code.length.toInt() > 0 {
    return Ok(value = refused(d.code, d.message, d.status))
  }
  match CloudAgents.PgStore.ModelCaps.checkRunCapsWith(tenantId, userId, false, tokenCap, orgCap) {
    case Ok(c) -> {
      if c.verdict.length.toInt() > 0 {
        return Ok(value = refused(CloudAgents.OrgModelSelection.codeThrottled, c.message, 429))
      }
    }
    case Err(e) -> {
      println("ERROR: could not count the model runs for a cap check: " + CloudAgents.Db.dbErrorMessage(e))
      return Ok(value = refused(CloudAgents.OrgModelSelection.codeThrottled, capsUnreadableMessage(), 429))
    }
  }
  return Ok(
    value = Plan(
      applies = true, code = "", message = "", status = 200, provider = d.provider, baseUrl = d.baseUrl, keyScope = d.keyScope
    )
  )
}

/// `planWith` with the deployment's own settings (the base URLs, the Antigravity switch and the two run caps).
pub func plan(tenantId: in String, userId: in String, harness: in String): Result[Plan, CloudAgents.Db.DbError] {
  return planWith(
    tenantId, userId, harness, anthropicUrl(), googleUrl(), antigravityOn(),
    CloudAgents.PgStore.ModelCaps.runsPerTokenPerDayCap(), CloudAgents.PgStore.ModelCaps.runsPerOrgPerDayCap()
  )
}

/// What one route's configured base URL looks like, for a startup line: the host and port only (never the whole value),
/// whether it is plain http (the documented internal-network hop) and, when it is unusable, why. "off" for an unset one.
pub func routeSummary(name: in String, url: in String): String {
  val problem = CloudAgents.OrgModelSelection.proxyUrlProblem(url)
  if url.length.toInt() == 0 {
    return name + " route off (" + (if name == "anthropic" { CloudAgents.OrgModelSelection.anthropicUrlVar } else { CloudAgents.OrgModelSelection.googleUrlVar }) + " is not set)"
  }
  if problem.length.toInt() > 0 {
    return name + " route UNUSABLE (" + problem + "), opted-in runs for it are refused"
  }
  val scheme = if url.startsWith("https://") { "https" } else { "http" }
  return name + " route " + scheme + "://" + CloudAgents.OrgModelSelection.hostOfBaseUrl(url) + " configured"
}

/// The startup lines for the organisation model proxy settings, from the two base URLs and the Antigravity switch. They say
/// what is CONFIGURED and that the URLs are well formed; they are not a live check: nothing here contacts the proxy, and
/// whether a real harness image sends its first request through it needs a Docker host (scripts/check-model-proxy.sh runs
/// the proxy's front against a stub; docs/org-model-credentials.md says what is not verified). A malformed URL is a WARNING
/// line, because every opted-in run for that provider is refused with `model_proxy_not_configured`.
pub func modelProxyBanners(anthropicBase: in String, googleBase: in String, antigravityEnabled: in Bool): slice[String] {
  var lines: slice[String] = []
  val bad = (anthropicBase.length.toInt() > 0 and not CloudAgents.OrgModelSelection.proxyUrlUsable(anthropicBase)) or
    (googleBase.length.toInt() > 0 and not CloudAgents.OrgModelSelection.proxyUrlUsable(googleBase))
  val prefix = if bad { "WARNING: " } else { "NOTE: " }
  lines = lines.append(
    prefix + "org model proxy: " + routeSummary("anthropic", anthropicBase) + "; " + routeSummary("google", googleBase) +
      "; antigravity route " + (if antigravityEnabled { "on" } else { "off" }) +
      " (settings only, not a live check of the proxy or of a harness through it)"
  )
  return lines
}

/// `modelProxyBanners` for the deployment's own settings.
pub func modelProxyBannersNow(): slice[String] {
  return modelProxyBanners(anthropicUrl(), googleUrl(), antigravityOn())
}

/// The audit reason of a refusal code.
pub func reasonOf(code: in String): CloudAgents.Audit.Reason {
  if code == CloudAgents.OrgModelSelection.codeNoModelCredential {
    return CloudAgents.Audit.RsNoModelCredential
  }
  if code == CloudAgents.OrgModelSelection.codeThrottled {
    return CloudAgents.Audit.RsThrottled
  }
  return CloudAgents.Audit.RsNotAllowed
}

/// Record a run refused at start as a `runner_credentials` failure, with the reason of the refusal and no value (design
/// 2.8). Best effort: the refusal does not depend on it.
pub func recordStartRefusal(tenantId: in String, userId: in String, sessionId: in String, code: in String): Unit {
  val _ = CloudAgents.SecurityEvents.record(
    tenantId, userId, CloudAgents.Audit.ActRunnerCredentials,
    CloudAgents.Audit.sanitize("session:" + sessionId + ";model:org_proxy;refused:" + code, 400), CloudAgents.Audit.OutFailure,
    reasonOf(code)
  )
}

/// Mint the run's proxy token and record its grant, in that order, and return the token (the one place it exists outside the
/// database as its hash). `deliveredNames` are the names of the credentials really delivered to the container (never the
/// model keys); the grant row lists them plus the token's keyScope (`OrgModelSelection.grantNames`), with `model_source =
/// org_proxy`. Err(message) means the run must NOT start: a token that could not be minted, or a grant that could not be
/// recorded (the minted token is revoked again, reason `start_failed`, and the row stays as the audit of the attempt). The
/// message holds no token, key or hash.
pub func mintAndRecord(
  plan: in Plan,
  tenantId: in String,
  sessionId: in String,
  runSeq: in Int,
  userId: in String,
  harness: in String,
  mode: in String,
  deliveredNames: in slice[String],
  repo: in CloudAgents.RunnerBroker.RepoCredential
): Result[String, String] {
  // A second chance for the revoke a previous run's end may have failed (#1465): end the live tokens of this session's
  // earlier runs before the new one is minted. Best effort (the proxy refuses such a token anyway: it is not the running
  // run's) and it spares the token of the session's running run, so it never touches the one minted next.
  match CloudAgents.PgStore.RunModelTokens.revokeEndedRunsOfSession(
    CloudAgents.Scope.TenantScope(tenantId = tenantId, userId = userId), sessionId, CloudAgents.RunModelTokens.reasonRunEnd
  ) {
    case Ok(_) -> ()
    case Err(e) -> println("WARNING: could not end the earlier model proxy tokens of session " + sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
  }
  val minted = match CloudAgents.PgStore.RunModelTokens.mint(tenantId, sessionId, runSeq, userId, harness, plan.provider, plan.keyScope) {
    case Ok(m) -> m
    case Err(e) -> {
      println("ERROR: could not mint the model proxy token of session " + sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
      return Err(error = "could not mint this run's model proxy token, so it was not started")
    }
  }
  if minted.refusal.length.toInt() > 0 {
    println("ERROR: the model proxy token of session " + sessionId + " was refused: " + minted.refusal)
    return Err(error = "could not mint this run's model proxy token (" + minted.refusal + "), so it was not started")
  }
  val names = CloudAgents.OrgModelSelection.grantNames(deliveredNames, plan.keyScope)
  match CloudAgents.RunnerBroker.recordRunGrantFrom(
    sessionId, runSeq, tenantId, userId, harness, mode, names, repo, CloudAgents.RunnerCredentials.modelSourceOrgProxy
  ) {
    case Ok(_) -> return Ok(value = minted.token)
    case Err(msg) -> {
      revokeToken(minted.token)
      return Err(error = msg)
    }
  }
}

/// Revoke a token that never reached a container (reason `start_failed`). A failure to revoke is logged, never the token.
func revokeToken(token: in String): Unit {
  match CloudAgents.PgStore.RunModelTokens.revokeToken(token, CloudAgents.RunModelTokens.reasonStartFailed) {
    case Ok(_) -> ()
    case Err(e) -> println("WARNING: could not revoke a model proxy token that was not used: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

/// Revoke the proxy token of one run whose container could not be created (reason `start_failed`), by session and run
/// number, so the caller need not hold the token. The token is useless without a container, and this ends it at once.
pub func revokeRun(tenantId: in String, sessionId: in String, runSeq: in Int): Unit {
  match CloudAgents.PgStore.RunModelTokens.revokeForRun(tenantId, sessionId, runSeq, CloudAgents.RunModelTokens.reasonStartFailed) {
    case Ok(_) -> ()
    case Err(e) -> println("WARNING: could not revoke the model proxy token of session " + sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
  }
}
