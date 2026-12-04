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
import CloudAgents.KeyCache
import CloudAgents.PgStore.CredentialGrants
import CloudAgents.RunnerCredentials
import CloudAgents.SecurityEvents
import Std.Uuid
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
  case VaultFallback(kind: String, reason: String)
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
      return VaultFallback(kind = "not_configured", reason = "the GitHub App is not configured")
    }
  }
  val plan = CloudAgents.RunnerCredentials.planRepos(repoUrl, extraRepos)
  if not plan.coverable {
    if requireApp {
      return RepoRefused(message = "CLOUD_AGENTS_REQUIRE_APP_TOKENS=1 and the session cannot get an App token: " + plan.reason + ", so this run was not started")
    }
    return VaultFallback(kind = "repos_not_covered", reason = plan.reason)
  }
  return match CloudAgents.GitHubApp.mintForRepos(port, cfg, plan, nowSeconds) {
    case Minted(token, expiresAt, installationId) -> AppToken(
      token = token, expiresAt = expiresAt, installationId = installationId,
      permissions = CloudAgents.RunnerCredentials.permissionsJson(), repos = plan.refs
    )
    case MintFailed(kind, message) -> {
      if CloudAgents.RunnerCredentials.mayFallBack(kind, requireApp) {
        VaultFallback(kind = if kind == "no_installation" { "no_installation" } else { "repos_not_covered" }, reason = message)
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
    case VaultFallback(_, _) -> "vault"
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
  for name in ["CLOUD_AGENTS_REQUIRE_APP_TOKENS", "CLOUD_AGENTS_LEGACY_CREDENTIAL_INJECTION"] {
    if CloudAgents.RunnerCredentials.switchValueSuspicious(envOr(name)) {
      lines = lines.append(
        "WARNING: " + name + " is set but not to exactly 1, so it is OFF (" +
          (if name == "CLOUD_AGENTS_REQUIRE_APP_TOKENS" { "runs may fall back to the user's own GitHub token" } else { "the least-privilege default applies" }) +
          "); only the value 1 turns it on"
      )
    }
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
  var fallback = ""
  match repo {
    case AppToken(_, exp, inst, perms, rs) -> {
      repos = rs
      permissions = perms
      expiresAt = exp
      installationId = inst
    }
    case VaultFallback(kind, _) -> {
      fallback = kind
    }
    case _ -> ()
  }
  val g = CloudAgents.RunnerCredentials.GrantRecord(
    sessionId = sessionId, runSeq = runSeq, tenantId = tenantId, userId = userId, harness = harness, mode = mode,
    credentialNames = names, repoSource = sourceName(repo), appRepos = repos, appPermissions = permissions,
    appTokenExpiresAt = expiresAt, installationId = installationId, appFallback = fallback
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
    (if fallback.length.toInt() > 0 { ";fallback:" + fallback } else { "" }) +
    ";names:" +
    list
  val _ = CloudAgents.SecurityEvents.record(
    tenantId, userId, CloudAgents.Audit.ActRunnerCredentials, CloudAgents.Audit.sanitize(target, 400), CloudAgents.Audit.OutSuccess,
    CloudAgents.Audit.RsNone
  )
  return Ok(value = ())
}

// ─── Revoking a run's token ──────────────────────────────────────────────────
/// The installation tokens of runs in flight, by run key (`newRunKey`, unique per run),
/// in this process's memory ONLY: never persisted, never logged. Keyed per run, not per
/// session, so two overlapping runs of one session each keep their own token and one run's
/// end (or early-error revoke) never revokes the other's mid-run (#1369). A run's own end
/// path takes its token out and revokes it at GitHub. A run that ends in another process
/// (or after a restart) is not revoked here; its token simply expires within the hour.
protected type RunTokens {
  var table: CloudAgents.KeyCache.Hashtable = CloudAgents.KeyCache.newTable()
  /// False when the table is full and the token was NOT kept (so it is never revoked early).
  entry put(key: in String, token: in String): Bool {
    if CloudAgents.KeyCache.countIn(table) < 2000 {
      CloudAgents.KeyCache.putTextIn(table, key, token)
      return true
    }
    return false
  }
  entry take(key: in String): String {
    val t = CloudAgents.KeyCache.textIn(table, key)
    CloudAgents.KeyCache.forgetIn(table, key)
    return t
  }
}

val runTokens = RunTokens()

/// A key unique to one run, generated by the caller before the container is created.
pub func newRunKey(): String {
  return Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

func runTokenKey(sessionId: in String, runKey: in String): String {
  return sessionId + "/" + runKey
}

/// Remember the token of the run `runKey` now starting for `sessionId` so its end path can
/// revoke it. Returns false (after a log line without the token) when the table is full:
/// that token is not revoked early, it expires on its own.
pub func stashRunToken(sessionId: in String, runKey: in String, token: in String): Bool {
  val kept = runTokens.put(runTokenKey(sessionId, runKey), token)
  if not kept {
    println("WARNING: run-token table is full (2000); the GitHub App token of a run of session " + sessionId + " will not be revoked at its end (it expires on its own)")
  }
  return kept
}

/// Revoke the stashed token of run `runKey` of `sessionId`, if any. `none` (nothing stashed),
/// `revoked`, or `failed` (logged without the token; it expires within the hour regardless).
pub func revokeRunTokenWith(
  port: in CloudAgents.GitHubApp.GitHubPort, sessionId: in String, runKey: in String
): String {
  val token = runTokens.take(runTokenKey(sessionId, runKey))
  if token.length.toInt() == 0 {
    return "none"
  }
  match CloudAgents.GitHubApp.revokeToken(port, token) {
    case Ok(_) -> return "revoked"
    case Err(e) -> {
      println("WARNING: could not revoke the GitHub App token of a run of session " + sessionId + " (it expires on its own): " + e)
      return "failed"
    }
  }
}

/// `revokeRunTokenWith` against GitHub.
pub func revokeRunToken(sessionId: in String, runKey: in String): String {
  return revokeRunTokenWith(CloudAgents.GitHubApp.RealGitHubPort(), sessionId, runKey)
}

// ─── request_secret ──────────────────────────────────────────────────────────
/// The base grant of the run now in progress for `sessionId` (the latest row that is not a
/// request_secret row), if any.
func currentRunGrant(
  sessionId: in String, tenantId: in String
): Result[Option[CloudAgents.PgStore.CredentialGrants.StoredGrant], CloudAgents.Db.DbError] {
  val rows = CloudAgents.PgStore.CredentialGrants.listForSession(sessionId, tenantId)?
  var found: Option[CloudAgents.PgStore.CredentialGrants.StoredGrant] = None
  for r in rows {
    if r.repoSource != "request_secret" {
      found = Some(value = r)
    }
  }
  return Ok(value = found)
}

/// Why the credential `name` may not be offered or delivered through request_secret for this
/// session's current run, or "" (see `CloudAgents.RunnerCredentials.secretRequestRefusal`).
/// Fails closed: a grant that cannot be read refuses.
pub func secretRequestRefusal(sessionId: in String, tenantId: in String, name: in String): String {
  val current = match currentRunGrant(sessionId, tenantId) {
    case Ok(c) -> c
    case Err(e) -> {
      println("ERROR: could not read the credential grant for a secret request: " + CloudAgents.Db.dbErrorMessage(e))
      return "the session's credential grant could not be read"
    }
  }
  var mode = "default"
  var delivered: slice[String] = []
  var appToken = false
  match current {
    case Some(g) -> {
      mode = g.mode
      delivered = CloudAgents.RunnerCredentials.namesFromJsonArray(g.credentialNames)
      appToken = g.repoSource == "app_token"
    }
    case None -> ()
  }
  return CloudAgents.RunnerCredentials.secretRequestRefusal(name, mode, delivered, requireAppTokens(), appToken)
}

/// Record a credential delivered through request_secret as a grant row of the current run
/// (source `request_secret`, the one name). Err means it was not recorded, and the value
/// must not be delivered.
pub func recordSecretGrant(sessionId: in String, tenantId: in String, userId: in String, name: in String): Result[Unit, String] {
  val current = match currentRunGrant(sessionId, tenantId) {
    case Ok(c) -> c
    case Err(e) -> return Err(error = "the session's credential grant could not be read: " + CloudAgents.Db.dbErrorMessage(e))
  }
  var runSeq = 0
  var harness = ""
  var mode = "default"
  match current {
    case Some(g) -> {
      runSeq = g.runSeq
      harness = g.harness
      mode = g.mode
    }
    case None -> ()
  }
  val names: slice[String] = [name]
  val none: slice[String] = []
  val g = CloudAgents.RunnerCredentials.GrantRecord(
    sessionId = sessionId, runSeq = runSeq, tenantId = tenantId, userId = userId, harness = harness, mode = mode,
    credentialNames = names, repoSource = "request_secret", appRepos = none, appPermissions = "", appTokenExpiresAt = "",
    installationId = "", appFallback = ""
  )
  match CloudAgents.PgStore.CredentialGrants.record(g) {
    case Ok(_) -> return Ok(value = ())
    case Err(e) -> return Err(error = "could not record the credential: " + CloudAgents.Db.dbErrorMessage(e))
  }
}
