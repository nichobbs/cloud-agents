//! CloudAgents.RunnerBroker — the decision, per run, of which GitHub credential a runner
//! gets (docs/runner-credentials.md D1 and D4): a per-run App installation token
//! restricted to the session's repositories, the vault token as today's fallback, none,
//! or a refusal. The GitHub calls go through `GitHubPort`, so every outcome is testable
//! against a fake; the settings come from the environment through the small readers
//! below, so a test can set them.
//!
//! Nothing here logs, stores or returns a token except in `AppToken`, which the caller
//! puts in the container environment and nowhere else.
@runtime_checked
package CloudAgents.RunnerBroker

import Std.Core
import CloudAgents.Audit
import CloudAgents.Db
import CloudAgents.GitHubApp
import CloudAgents.PgStore.CredentialGrants
import CloudAgents.RunnerCredentials
import CloudAgents.SecurityEvents
import extern System.Environment as Env
import extern System.String as DotNetString

func envOr(name: in String): String {
  val v = Env.GetEnvironmentVariable(name)
  if DotNetString.IsNullOrEmpty(v) {
    return ""
  }
  return v
}

/// `CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION=1`: the old default credential injection.
pub func legacyInjection(): Bool {
  return CloudAgents.RunnerCredentials.isSwitchOn(envOr("CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION"))
}

/// `CLOUD_AGENTS_REQUIRE_APP_TOKENS=1`: no fallback to the user's own GitHub token.
pub func requireAppTokens(): Bool {
  return CloudAgents.RunnerCredentials.isSwitchOn(envOr("CLOUD_AGENTS_REQUIRE_APP_TOKENS"))
}

/// How a run's repository credential was decided.
pub union RepoCredential {
  // A token restricted to `repos` (owner/name), with `permissions` (JSON), valid until `expiresAt`.
  case AppToken(token: String, expiresAt: String, installationId: String, permissions: String, repos: slice[String])
  // No App token: use the user's vault GITHUB_TOKEN exactly as before. `reason` is for the log.
  case VaultFallback(reason: String)
  // This run needs no repository credential (an observer, or a profile that grants none).
  case NoRepoCredential
  // The run must not start: `message` says why (it never contains a token).
  case RepoRefused(message: String)
}

/// Decide the repository credential. `needsRepo`: whether the run gets one at all
/// (`needsRepoCredential`, and not an observer). `app`: the configured App, if any.
pub func resolveRepoCredential(
  port: in CloudAgents.GitHubApp.GitHubPort,
  app: in Option[CloudAgents.GitHubApp.AppConfig],
  requireApp: in Bool,
  needsRepo: in Bool,
  repoUrl: in String,
  extraRepos: in String,
  nowSeconds: in Long
): RepoCredential {
  if not needsRepo {
    return NoRepoCredential
  }
  val cfg = match app {
    case Some(c) -> c
    case None -> {
      if requireApp {
        return RepoRefused(
          message = "CLOUD_AGENTS_REQUIRE_APP_TOKENS=1 but the GitHub App is not configured (CLOUD_AGENTS_GITHUB_APP_ID and a private key): the user's own GitHub token is never given to a runner, so this run was not started"
        )
      }
      return VaultFallback(reason = "the GitHub App is not configured")
    }
  }
  val plan = CloudAgents.RunnerCredentials.planRepos(repoUrl, extraRepos)
  if not plan.coverable {
    if requireApp {
      return RepoRefused(message = "CLOUD_AGENTS_REQUIRE_APP_TOKENS=1 and the session cannot get an App token: " + plan.reason + ", so this run was not started")
    }
    return VaultFallback(reason = plan.reason)
  }
  return match CloudAgents.GitHubApp.mintForRepos(port, cfg, plan, nowSeconds) {
    case Minted(token, expiresAt, installationId) -> AppToken(
      token = token, expiresAt = expiresAt, installationId = installationId,
      permissions = CloudAgents.RunnerCredentials.permissionsJson(), repos = plan.refs
    )
    case MintFailed(kind, message) -> {
      if CloudAgents.RunnerCredentials.mayFallBack(kind, requireApp) {
        VaultFallback(reason = message)
      } else {
        RepoRefused(message = "no GitHub App token for this run (" + message + "), so it was not started")
      }
    }
  }
}

/// Short text of how the repository credential was sourced, for the grant record:
/// `app_token`, `vault` or `none`.
pub func sourceName(c: in RepoCredential): String {
  return match c {
    case AppToken(_, _, _, _, _) -> "app_token"
    case VaultFallback(_) -> "vault"
    case NoRepoCredential -> "none"
    case RepoRefused(_) -> "none"
  }
}

// ─── Startup ─────────────────────────────────────────────────────────────────
/// One log line per setting, stated at startup: the credential mode, whether the App is
/// configured and the fallback policy.
pub func startupBanners(): slice[String] {
  var lines: slice[String] = []
  if legacyInjection() {
    lines = lines.append(
      "Runner credentials: LEGACY injection (CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION=1): a run with no profile, or a profile in 'all' mode, receives EVERY vault credential"
    )
  } else {
    lines = lines.append(
      "Runner credentials: least privilege: a run with no profile receives only its harness's model credentials and its repository credential (CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION=1 restores the old default)"
    )
  }
  val require = requireAppTokens()
  val strictText = "NO fallback to the user's token (CLOUD_AGENTS_REQUIRE_APP_TOKENS=1)"
  val looseText = "falls back to the vault GITHUB_TOKEN where the App is not installed"
  val refusedText = "runs needing a repository credential will be REFUSED (CLOUD_AGENTS_REQUIRE_APP_TOKENS=1)"
  val vaultText = "runs fall back to the vault GITHUB_TOKEN"
  match CloudAgents.GitHubApp.configFromEnv() {
    case Ok(Some(cfg)) -> {
      match CloudAgents.GitHubApp.selfCheck(cfg) {
        case Ok(_) -> {
          val policy = if require { strictText } else { looseText }
          lines = lines.append(
            "GitHub App tokens: CONFIGURED (App " + cfg.appId + "): runs get an installation token restricted to the session's repositories; " + policy
          )
        }
        case Err(e) -> {
          val policy = if require { refusedText } else { vaultText }
          lines = lines.append("WARNING: GitHub App tokens: the private key is unusable (" + e + "); " + policy)
        }
      }
    }
    case Ok(None) -> {
      if require {
        lines = lines.append("WARNING: GitHub App tokens: not configured and CLOUD_AGENTS_REQUIRE_APP_TOKENS=1, so " + refusedText)
      } else {
        lines = lines.append(
          "GitHub App tokens: not configured; runs use the vault GITHUB_TOKEN (set CLOUD_AGENTS_GITHUB_APP_ID and a private key to use installation tokens)"
        )
      }
    }
    case Err(e) -> {
      val policy = if require { refusedText } else { vaultText }
      lines = lines.append("WARNING: GitHub App tokens: " + e + "; " + policy)
    }
  }
  return lines
}

// ─── The grant record ────────────────────────────────────────────────────────
/// Record what a run is about to receive, BEFORE its container is created, and tell the
/// security trail. Err (the row could not be written) means the run must not start: no
/// credential is delivered without a record. `names` are the environment variable names
/// delivered (never values); `repo` is how `GITHUB_TOKEN` was decided.
pub func recordRunGrant(
  sessionId: in String,
  runSeq: in Int,
  tenantId: in String,
  userId: in String,
  harness: in String,
  mode: in String,
  names: in slice[String],
  repo: in RepoCredential
): Result[Unit, String] {
  var repos: slice[String] = []
  var permissions = ""
  var expiresAt = ""
  var installationId = ""
  match repo {
    case AppToken(_, exp, inst, perms, rs) -> {
      repos = rs
      permissions = perms
      expiresAt = exp
      installationId = inst
    }
    case _ -> ()
  }
  val g = CloudAgents.RunnerCredentials.GrantRecord(
    sessionId = sessionId, runSeq = runSeq, tenantId = tenantId, userId = userId, harness = harness, mode = mode,
    credentialNames = names, repoSource = sourceName(repo), appRepos = repos, appPermissions = permissions,
    appTokenExpiresAt = expiresAt, installationId = installationId
  )
  match CloudAgents.PgStore.CredentialGrants.record(g) {
    case Ok(_) -> ()
    case Err(e) -> {
      println("ERROR: could not record the credential grant of a run of session " + sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
      return Err(error = "could not record which credentials this run receives, so it was not started")
    }
  }
  var list = ""
  for n in CloudAgents.RunnerCredentials.sortedNames(names) {
    list = if list.length.toInt() == 0 { n } else { list + "," + n }
  }
  val target = "session:" + sessionId + ";run:" + toString(runSeq) + ";mode:" + mode + ";source:" + sourceName(repo) + ";digest:" +
    CloudAgents.RunnerCredentials.grantDigest(g).substring(0, 16) +
    ";names:" +
    list
  val _ = CloudAgents.SecurityEvents.record(
    tenantId, userId, CloudAgents.Audit.ActRunnerCredentials, CloudAgents.Audit.sanitize(target, 400), CloudAgents.Audit.OutSuccess,
    CloudAgents.Audit.RsNone
  )
  return Ok(value = ())
}
