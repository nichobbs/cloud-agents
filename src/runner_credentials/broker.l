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
import CloudAgents.HandoffPush
import CloudAgents.KeyCache
import CloudAgents.PgStore.CredentialGrants
import CloudAgents.PgStore.Freezes
import CloudAgents.PgStore.Sessions
import CloudAgents.PlatformMint
import CloudAgents.Pg
import CloudAgents.Repository
import CloudAgents.RunnerCredentials
import CloudAgents.SecurityEvents
import Std.Uuid
import extern System.Environment as Env
import extern System.String as DotNetString
import extern System.Threading.Thread as DotNetThread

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
  case AppToken(
    token: String, expiresAt: String, installationId: String, permissions: String, repos: slice[String], source: String
  )
  // No App token: use the user's vault GITHUB_TOKEN exactly as before. `reason` is for the log.
  case VaultFallback(kind: String, reason: String)
  // This run needs no repository credential (an observer, or a profile that grants none).
  case NoRepoCredential
  // The run must not start: `message` says why (it never contains a token).
  case RepoRefused(message: String)
}

/// A tenant's own GitHub App (docs/tenant-github-apps.md): its credentials and whether the
/// tenant forbids the vault-token fallback for its runs.
pub record TenantApp {
  pub cfg: CloudAgents.GitHubApp.AppConfig
  pub requireTokens: Bool
  /// Never fall through to the platform App: this tenant's runs use its own App or the
  /// vault token (unless `requireTokens`), nothing else.
  pub strictIsolation: Bool
}

/// The platform as a token source for one tenant: where to ask, with the tenant's stored `mint` key,
/// and the port that asks.
pub record PlatformAccess {
  pub port: CloudAgents.PlatformMint.PlatformPort
  pub source: CloudAgents.PlatformMint.PlatformSource
}

/// `resolveRepoCredentialWith` with an ordinary run's permissions.
pub func resolveRepoCredential(
  port: in CloudAgents.GitHubApp.GitHubPort,
  tenantApp: in Option[TenantApp],
  app: in Option[CloudAgents.GitHubApp.AppConfig],
  requireApp: in Bool,
  needsRepo: in Bool,
  repoUrl: in String,
  extraRepos: in String,
  nowSeconds: in Long
): RepoCredential {
  return resolveRepoCredentialWith(
    port, tenantApp, app, requireApp, needsRepo, repoUrl, extraRepos, CloudAgents.RunnerCredentials.permissionsJson(), nowSeconds
  )
}

/// `resolveRepoCredential` with an explicit permission object for the minted token: a hand-off
/// run's read-only set, or the end-of-run push token's write set (`CloudAgents.HandoffPush`).
/// The same candidates, the same coverage rules, the same refusals; only the permissions differ.
pub func resolveRepoCredentialWith(
  port: in CloudAgents.GitHubApp.GitHubPort,
  tenantApp: in Option[TenantApp],
  app: in Option[CloudAgents.GitHubApp.AppConfig],
  requireApp: in Bool,
  needsRepo: in Bool,
  repoUrl: in String,
  extraRepos: in String,
  permissions: in String,
  nowSeconds: in Long
): RepoCredential {
  val noPlatform: Option[PlatformAccess] = None
  return resolveRepoCredentialFrom(
    port, tenantApp, noPlatform, app, requireApp, needsRepo, repoUrl, extraRepos, permissions, nowSeconds
  )
}

/// Why an App did not cover the session's repositories.
record AppMiss {
  kind: String
  message: String
}

/// Ask one App. `Ok` ends the search (a token, or a hard failure that refuses the run); `Err` is a
/// coverage miss, so the next source may be asked.
func tryApp(
  port: in CloudAgents.GitHubApp.GitHubPort,
  cfg: in CloudAgents.GitHubApp.AppConfig,
  plan: in CloudAgents.RunnerCredentials.RepoPlan,
  permissions: in String,
  nowSeconds: in Long
): Result[RepoCredential, AppMiss] {
  return match CloudAgents.GitHubApp.mintForReposWith(port, cfg, plan, permissions, nowSeconds) {
    case Minted(token, expiresAt, installationId) -> Ok(value = AppToken(
      token = token, expiresAt = expiresAt, installationId = installationId,
      permissions = permissions, repos = plan.refs, source = CloudAgents.RunnerCredentials.appTokenSource
    ))
    case MintFailed(kind, message) -> if kind == "no_installation" or kind == "not_covered" {
      Err(error = AppMiss(kind = kind, message = message))
    } else {
      // A hard failure of this App ends the search: the next source is not a substitute.
      Ok(value = RepoRefused(message = "no GitHub App token for this run (" + message + "), so it was not started"))
    }
  }
}

/// The platform's profile name for a permission object, "" when it serves none for it.
func platformProfile(permissions: in String): String {
  return CloudAgents.PlatformMint.profileOf(
    permissions, CloudAgents.RunnerCredentials.permissionsJson(), CloudAgents.HandoffPush.readOnlyPermissionsJson(),
    CloudAgents.HandoffPush.pushPermissionsJson()
  )
}

/// The most repositories the platform's route accepts in one request.
val platformMaxRepos = 10

/// Decide the repository credential. `needsRepo`: whether the run gets one at all
/// (`needsRepoCredential`, and not an observer). Sources are tried in order: the tenant's own App,
/// the platform (`platform`), then cloud-agents' own App (`app`). Only a coverage failure
/// (`no_installation`, `not_covered`) or an unreachable platform moves on; any other failure stops
/// there and refuses the run, so a tenant never silently gets a broader credential. `requireApp`
/// (the deployment switch) and the tenant's own flag both forbid the vault fallback, and a tenant
/// with `strictIsolation` asks only its own App.
pub func resolveRepoCredentialFrom(
  port: in CloudAgents.GitHubApp.GitHubPort,
  tenantApp: in Option[TenantApp],
  platform: in Option[PlatformAccess],
  app: in Option[CloudAgents.GitHubApp.AppConfig],
  requireApp: in Bool,
  needsRepo: in Bool,
  repoUrl: in String,
  extraRepos: in String,
  permissions: in String,
  nowSeconds: in Long
): RepoCredential {
  if not needsRepo {
    return NoRepoCredential
  }
  var require = requireApp
  var strict = false
  var sources = 0
  match tenantApp {
    case Some(t) -> {
      sources = sources + 1
      if t.requireTokens {
        require = true
      }
      strict = t.strictIsolation
    }
    case None -> ()
  }
  val profile = platformProfile(permissions)
  var usePlatform = false
  match platform {
    case Some(_) -> {
      usePlatform = not strict and profile.length.toInt() > 0
    }
    case None -> ()
  }
  if usePlatform {
    sources = sources + 1
  }
  var useOwnApp = false
  match app {
    case Some(_) -> {
      useOwnApp = not strict
    }
    case None -> ()
  }
  if useOwnApp {
    sources = sources + 1
  }
  if sources == 0 {
    if require {
      return RepoRefused(
        message = "GitHub App tokens are required for this run (by the deployment's CLOUD_AGENTS_REQUIRE_APP_TOKENS setting or by the organisation's GitHub App setting) but no GitHub App is available to it: the user's own GitHub token is never given to a runner, so this run was not started"
      )
    }
    return VaultFallback(kind = "not_configured", reason = "the GitHub App is not configured")
  }
  val plan = CloudAgents.RunnerCredentials.planRepos(repoUrl, extraRepos)
  if not plan.coverable {
    if require {
      return RepoRefused(message = "GitHub App tokens are required and the session cannot get one: " + plan.reason + ", so this run was not started")
    }
    return VaultFallback(kind = "repos_not_covered", reason = plan.reason)
  }
  var lastKind = "no_installation"
  var lastMessage = ""
  var platformDown = false
  match tenantApp {
    case Some(t) -> match tryApp(port, t.cfg, plan, permissions, nowSeconds) {
      case Ok(c) -> return c
      case Err(miss) -> {
        lastKind = miss.kind
        lastMessage = miss.message
      }
    }
    case None -> ()
  }
  if usePlatform and plan.refs.length > platformMaxRepos {
    lastKind = "not_covered"
    lastMessage = "the session names more repositories than the platform serves in one token"
  } else if usePlatform {
    match platform {
      case Some(p) -> match CloudAgents.PlatformMint.mint(p.port, port, p.source, plan.refs, profile, permissions, nowSeconds) {
        case PlatformMinted(token, expiresAt, installationId, granted, repos) -> return AppToken(
          token = token, expiresAt = expiresAt, installationId = installationId, permissions = granted, repos = repos,
          source = CloudAgents.RunnerCredentials.platformTokenSource
        )
        case PlatformNotCovered -> {
          lastKind = "not_covered"
          lastMessage = "the platform's runner App does not cover the session's repositories"
        }
        case PlatformUnavailable(reason) -> {
          platformDown = true
          lastMessage = reason
        }
        case PlatformRefused(message) -> return RepoRefused(
          message = "no GitHub App token for this run (" + message + "), so it was not started"
        )
      }
      case None -> ()
    }
  }
  if useOwnApp {
    match app {
      case Some(c) -> match tryApp(port, c, plan, permissions, nowSeconds) {
        case Ok(cred) -> return cred
        case Err(miss) -> {
          lastKind = miss.kind
          lastMessage = miss.message
        }
      }
      case None -> ()
    }
  }
  // An unreachable platform is recorded as such even if a later App also missed: it is the reason
  // the run may end up with the broader vault token.
  if platformDown and not require {
    return VaultFallback(kind = "platform_unavailable", reason = lastMessage)
  }
  if CloudAgents.RunnerCredentials.mayFallBack(lastKind, require) {
    return VaultFallback(kind = if lastKind == "no_installation" { "no_installation" } else { "repos_not_covered" }, reason = lastMessage)
  }
  return RepoRefused(message = "no GitHub App token for this run (" + lastMessage + "), so it was not started")
}

/// The platform as a token source for `sc`: the deployment's `CLOUD_AGENTS_PLATFORM_URL` and the
/// tenant's stored `mint` key. `None` when either is absent. Err when the stored key cannot be read:
/// the caller refuses rather than move to another source.
pub func loadPlatformAccess(sc: in CloudAgents.Pg.TenantScope): Result[Option[PlatformAccess], String] {
  val url = CloudAgents.PlatformMint.configuredUrl()
  if url.length.toInt() == 0 {
    return Ok(value = None)
  }
  val key = match CloudAgents.Repository.tenantPlatformMintKey(sc) {
    case Ok(v) -> v
    case Err(_) -> return Err(error = "the organisation's platform key could not be read")
  }
  return match key {
    case Some(k) -> Ok(value = Some(value = PlatformAccess(
      port = CloudAgents.PlatformMint.RealPlatformPort(), source = CloudAgents.PlatformMint.PlatformSource(baseUrl = url, key = k)
    )))
    case None -> Ok(value = None)
  }
}

/// Short text of how the repository credential was sourced, for the grant record:
/// `app_token`, `vault` or `none`.
pub func sourceName(c: in RepoCredential): String {
  return match c {
    case AppToken(_, _, _, _, _, source) -> source
    case VaultFallback(_, _) -> "vault"
    case NoRepoCredential -> "none"
    case RepoRefused(_) -> "none"
  }
}

/// The organisation's own GitHub App for `sc`, if it set one (docs/tenant-github-apps.md). Err when the
/// stored App cannot be read: the caller refuses rather than fall back to the platform App.
pub func loadTenantApp(sc: in CloudAgents.Pg.TenantScope): Result[Option[TenantApp], String] {
  val row = match CloudAgents.Repository.tenantGithubApp(sc) {
    case Ok(v) -> v
    case Err(_) -> return Err(error = "the organisation's GitHub App configuration could not be read")
  }
  return match row {
    case Some(t) -> Ok(value = Some(value = TenantApp(
      cfg = CloudAgents.GitHubApp.AppConfig(appId = t.appId, keyPem = t.keyPem), requireTokens = t.requireTokens,
      strictIsolation = t.strictIsolation
    )))
    case None -> Ok(value = None)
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
  val platformOn = CloudAgents.PlatformMint.configuredUrl().length.toInt() > 0
  if platformOn {
    val policy = if require { strictText } else { looseText.replace("the App is not installed", "no source covers the repositories, or the platform cannot be reached,") }
    lines = lines.append(
      "Platform-minted tokens: ENABLED for organisations with a stored platform key (after their own App, before cloud-agents' App); " + policy
    )
  } else if CloudAgents.PlatformMint.urlSettingInvalid() {
    lines = lines.append("WARNING: CLOUD_AGENTS_PLATFORM_URL is set but unusable (an https URL is needed; http only for loopback), so no run asks the platform")
  }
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
      if platformOn {
        lines = lines.append("GitHub App tokens: cloud-agents has no App of its own configured")
      } else if require {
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
  return recordRunGrantFrom(sessionId, runSeq, tenantId, userId, harness, mode, names, repo, "")
}

/// `recordRunGrant` for a run whose model access came from `modelSource` (`""`, or `org_proxy` when the
/// container receives only a model proxy token and `names` is that token's scope; docs/org-model-credentials.md
/// 2.5). With `""` it is exactly `recordRunGrant`. The security event's target gains `;model:<source>` only
/// for a non-empty source. Nothing passes a source yet (the start-path wiring is a later change).
pub func recordRunGrantFrom(
  sessionId: in String,
  runSeq: in Int,
  tenantId: in String,
  userId: in String,
  harness: in String,
  mode: in String,
  names: in slice[String],
  repo: in RepoCredential,
  modelSource: in String
): Result[Unit, String] {
  var repos: slice[String] = []
  var permissions = ""
  var expiresAt = ""
  var installationId = ""
  var fallback = ""
  match repo {
    case AppToken(_, exp, inst, perms, rs, _) -> {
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
    appTokenExpiresAt = expiresAt, installationId = installationId, appFallback = fallback, modelSource = modelSource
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
    (if modelSource.length.toInt() > 0 { ";model:" + modelSource } else { "" }) +
    ";names:" +
    list
  val _ = CloudAgents.SecurityEvents.record(
    tenantId, userId, CloudAgents.Audit.ActRunnerCredentials, CloudAgents.Audit.sanitize(target, 400), CloudAgents.Audit.OutSuccess,
    CloudAgents.Audit.RsNone
  )
  return Ok(value = ())
}

// ─── Revoking a run's token ──────────────────────────────────────────────────
/// The slot of a session's renewed token when its run's key is unknown (see `RunTokens.swapLatest`).
val untrackedRunKey = "untracked-renewal"

/// How long a stashed token stays in the table, in milliseconds: twice the token's own lifetime
/// (about 1 hour), so an entry past it holds a token GitHub already refuses and revoking it would
/// do nothing. Every insert first drops the entries past it (#1430), so a token that nothing ever
/// takes out (a straggler renewal after its run ended, an untracked renewal after a restart)
/// cannot occupy a slot for good. A swap refreshes the entry's age.
val runTokenRetentionMs: Long = 7200000.toLong()

/// A stored value is `KeyCache.stamp(expiry)` (19 characters) followed by the token.
val runTokenStampWidth: Int = 19

func tokenOfEntry(value: in String): String {
  if value.length < runTokenStampWidth {
    return ""
  }
  return value.substring(runTokenStampWidth, value.length - runTokenStampWidth)
}

/// Drop `key` from the table and from the age order.
func dropRunTokenKey(
  table: in CloudAgents.KeyCache.Hashtable, order: in CloudAgents.KeyCache.Hashtable,
  seqOf: in CloudAgents.KeyCache.Hashtable, key: in String
): Unit {
  val seq = CloudAgents.KeyCache.textIn(seqOf, key)
  if seq.length > 0 {
    CloudAgents.KeyCache.forgetIn(order, seq)
  }
  CloudAgents.KeyCache.forgetIn(seqOf, key)
  CloudAgents.KeyCache.forgetIn(table, key)
}

/// Store `token` under `key` as the newest entry (age `nowMs`), replacing any earlier one.
func storeRunToken(
  table: in CloudAgents.KeyCache.Hashtable, order: in CloudAgents.KeyCache.Hashtable,
  seqOf: in CloudAgents.KeyCache.Hashtable, key: in String, token: in String, nowMs: in Long, seq: in Int
): Unit {
  dropRunTokenKey(table, order, seqOf, key)
  CloudAgents.KeyCache.putTextIn(table, key, CloudAgents.KeyCache.stamp(nowMs + runTokenRetentionMs) + token)
  CloudAgents.KeyCache.putTextIn(seqOf, key, toString(seq))
  CloudAgents.KeyCache.putTextIn(order, toString(seq), key)
}

/// Evict, oldest first, every entry whose retention has run out at `nowMs`; returns the new head
/// of the order. An entry that was taken or refreshed has no order slot at its old position, so
/// only entries that are really that old are evicted.
func pruneRunTokens(
  table: in CloudAgents.KeyCache.Hashtable, order: in CloudAgents.KeyCache.Hashtable,
  seqOf: in CloudAgents.KeyCache.Hashtable, head: in Int, tail: in Int, nowMs: in Long
): Int {
  val now = CloudAgents.KeyCache.stamp(nowMs)
  var h = head
  var go = true
  while go and h < tail {
    val key = CloudAgents.KeyCache.textIn(order, toString(h))
    if key.length == 0 {
      h = h + 1
    } else {
      val value = CloudAgents.KeyCache.textIn(table, key)
      if value.length >= runTokenStampWidth and value.substring(0, runTokenStampWidth) > now {
        go = false
      } else {
        dropRunTokenKey(table, order, seqOf, key)
        h = h + 1
      }
    }
  }
  return h
}

/// The installation tokens of runs in flight, by run key (`newRunKey`, unique per run),
/// in this process's memory ONLY: never persisted, never logged. Keyed per run, not per
/// session, so two overlapping runs of one session each keep their own token and one run's
/// end (or early-error revoke) never revokes the other's mid-run (#1369). A run's own end
/// path takes its token out and revokes it at GitHub. A run that ends in another process
/// (or after a restart) is not revoked here; its token simply expires within the hour.
/// An entry older than `runTokenRetentionMs` is evicted by the next insert (#1430).
protected type RunTokens {
  var table: CloudAgents.KeyCache.Hashtable = CloudAgents.KeyCache.newTable()
  /// session id -> the run key of its newest stashed run, so a renewal (which knows only the
  /// session) finds the token to swap. Only the newest run of a session can renew: a new run
  /// mints a new callback token, so an older run's container no longer authenticates.
  var latest: CloudAgents.KeyCache.Hashtable = CloudAgents.KeyCache.newTable()
  /// Insertion order of the table's entries (sequence number -> key) and its inverse, so the
  /// oldest can be found without iterating the table. One slot per live entry.
  var order: CloudAgents.KeyCache.Hashtable = CloudAgents.KeyCache.newTable()
  var seqOf: CloudAgents.KeyCache.Hashtable = CloudAgents.KeyCache.newTable()
  var head: Int = 0
  var tail: Int = 0
  /// False when the table is full and the token was NOT kept (so it is never revoked early).
  /// The session's newest run key is recorded even then, so a renewal can still stash its token
  /// under the run's own key and the run's end path revokes it (#1416).
  entry put(key: in String, sessionId: in String, runKey: in String, token: in String, nowMs: in Long): Bool {
    head = pruneRunTokens(table, order, seqOf, head, tail, nowMs)
    // A new run supersedes whatever an earlier untracked renewal left for this session.
    dropRunTokenKey(table, order, seqOf, sessionId + "/" + untrackedRunKey)
    if CloudAgents.KeyCache.countIn(latest) < 4000 {
      CloudAgents.KeyCache.putTextIn(latest, sessionId, runKey)
    }
    if CloudAgents.KeyCache.countIn(table) < 2000 {
      storeRunToken(table, order, seqOf, key, token, nowMs, tail)
      tail = tail + 1
      return true
    }
    return false
  }
  entry take(key: in String, sessionId: in String, runKey: in String): String {
    val t = tokenOfEntry(CloudAgents.KeyCache.textIn(table, key))
    dropRunTokenKey(table, order, seqOf, key)
    if CloudAgents.KeyCache.textIn(latest, sessionId) == runKey {
      CloudAgents.KeyCache.forgetIn(latest, sessionId)
    }
    return t
  }
  /// Replace the newest run's token of `sessionId` with `token`; returns the previous token
  /// ("" when there was none to replace). `token` is kept whenever the table has room, so it
  /// is never left live and unknown: under the newest run's own key when the session has one
  /// (its end path revokes it), else under the session's `untrackedRunKey` slot (an API restart
  /// lost the run's key; the next renewal revokes it, so at most one such token is live).
  entry swapLatest(sessionId: in String, token: in String, nowMs: in Long): String {
    head = pruneRunTokens(table, order, seqOf, head, tail, nowMs)
    var runKey = CloudAgents.KeyCache.textIn(latest, sessionId)
    if runKey.length == 0 {
      runKey = untrackedRunKey
    }
    val key = sessionId + "/" + runKey
    val previous = tokenOfEntry(CloudAgents.KeyCache.textIn(table, key))
    if previous.length > 0 or CloudAgents.KeyCache.countIn(table) < 2000 {
      storeRunToken(table, order, seqOf, key, token, nowMs, tail)
      tail = tail + 1
    }
    return previous
  }
  /// True when `sessionId` currently has a token stashed for renewals to replace.
  entry holdsLatest(sessionId: in String): Bool {
    var runKey = CloudAgents.KeyCache.textIn(latest, sessionId)
    if runKey.length == 0 {
      runKey = untrackedRunKey
    }
    return tokenOfEntry(CloudAgents.KeyCache.textIn(table, sessionId + "/" + runKey)).length > 0
  }
  /// How many tokens are stashed (for tests and diagnostics; never the tokens).
  entry size(): Int {
    return CloudAgents.KeyCache.countIn(table)
  }
}

val runTokens = RunTokens()

/// Whether a token is stashed for `sessionId`'s renewals to replace (never the token).
pub func runTokenHeld(sessionId: in String): Bool {
  return runTokens.holdsLatest(sessionId)
}

/// How many tokens are in the run-token table.
pub func runTokenCount(): Int {
  return runTokens.size()
}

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
  return stashRunTokenAt(sessionId, runKey, token, CloudAgents.KeyCache.nowMillis())
}

/// `stashRunToken` at an explicit time (epoch milliseconds), so the eviction of old entries is testable.
pub func stashRunTokenAt(sessionId: in String, runKey: in String, token: in String, nowMs: in Long): Bool {
  val kept = runTokens.put(runTokenKey(sessionId, runKey), sessionId, runKey, token, nowMs)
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
  val token = runTokens.take(runTokenKey(sessionId, runKey), sessionId, runKey)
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
/// The base grant of the run now in progress for `sessionId` (the latest row that is neither a
/// request_secret nor a renewal row), if any.
func currentRunGrant(
  sessionId: in String, tenantId: in String
): Result[Option[CloudAgents.PgStore.CredentialGrants.StoredGrant], CloudAgents.Db.DbError] {
  val rows = CloudAgents.PgStore.CredentialGrants.listForSession(sessionId, tenantId)?
  var found: Option[CloudAgents.PgStore.CredentialGrants.StoredGrant] = None
  for r in rows {
    if CloudAgents.RunnerCredentials.isBaseGrantSource(r.repoSource) {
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
      appToken = CloudAgents.RunnerCredentials.isAppTokenSource(g.repoSource)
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
    installationId = "", appFallback = "", modelSource = ""
  )
  match CloudAgents.PgStore.CredentialGrants.record(g) {
    case Ok(_) -> return Ok(value = ())
    case Err(e) -> return Err(error = "could not record the credential: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

// ─── Renewal (docs/runner-credentials.md "Renewal") ──────────────────────────
/// How a renewal ended. `Renewed` carries the new token (served to the caller, never logged
/// or stored here beyond the in-memory stash); `RenewRefused` the HTTP status, a stable code
/// and a message with no token in it; `retryAfter` is non-zero only for `too_early`.
pub union RenewOutcome {
  case Renewed(token: String, expiresAt: String)
  case RenewRefused(status: Int, code: String, message: String, retryAfter: Int)
}

func refusedRenewal(status: in Int, code: in String, message: in String): RenewOutcome {
  return RenewRefused(status = status, code = code, message = message, retryAfter = 0)
}

/// Put the new token of `sessionId`'s newest run in the stash and revoke the one it replaces
/// (best effort, logged without either token). Returns `swapped`; `untracked` (nothing was
/// stashed for the session before, e.g. after an API restart, so the previous token is unknown
/// and just expires, but the new one IS kept and the next renewal or the run's end revokes it);
/// `untracked_dropped` (as `untracked`, and the table was full so the new token is not kept
/// either: it expires on its own); or `swapped_revoke_failed`.
pub func swapRunTokenWith(port: in CloudAgents.GitHubApp.GitHubPort, sessionId: in String, newToken: in String): String {
  return swapRunTokenAt(port, sessionId, newToken, CloudAgents.KeyCache.nowMillis())
}

/// `swapRunTokenWith` at an explicit time (epoch milliseconds), so the eviction of old entries is testable.
pub func swapRunTokenAt(
  port: in CloudAgents.GitHubApp.GitHubPort, sessionId: in String, newToken: in String, nowMs: in Long
): String {
  val previous = runTokens.swapLatest(sessionId, newToken, nowMs)
  if previous.length == 0 {
    if runTokens.holdsLatest(sessionId) {
      println("NOTICE: renewed the GitHub App token of session " + sessionId + " with no earlier token stashed (API restarted?); the previous one expires on its own")
      return "untracked"
    }
    println("WARNING: renewed the GitHub App token of session " + sessionId + " with no earlier token stashed and the run-token table full; the new token will not be revoked (it expires on its own)")
    return "untracked_dropped"
  }
  match CloudAgents.GitHubApp.revokeToken(port, previous) {
    case Ok(_) -> return "swapped"
    case Err(e) -> {
      println("WARNING: could not revoke the replaced GitHub App token of a run of session " + sessionId + " (it expires on its own): " + e)
      return "swapped_revoke_failed"
    }
  }
}

func renewalTarget(sessionId: in String, runSeq: in Int, code: in String): String {
  return CloudAgents.Audit.sanitize("session:" + sessionId + ";run:" + toString(runSeq) + ";source:" + CloudAgents.RunnerCredentials.renewalGrantSource + ";" + code, 400)
}

func recordRenewalEvent(
  tenantId: in String, userId: in String, sessionId: in String, runSeq: in Int, code: in String,
  outcome: in CloudAgents.Audit.Outcome, reason: in CloudAgents.Audit.Reason
): Unit {
  val _ = CloudAgents.SecurityEvents.recordWithMechanism(
    tenantId, userId, CloudAgents.Audit.ActRunnerCredentials, renewalTarget(sessionId, runSeq, code), outcome, reason,
    CloudAgents.Audit.MechCallbackToken
  )
  return ()
}

/// What a renewal's mint came to.
union RenewalMint {
  case RenewalMinted(token: String, expiresAt: String, installationId: String)
  case RenewalFailed(message: String)
  case RenewalUnconfigured
}

func renewFromPlatform(
  port: in CloudAgents.GitHubApp.GitHubPort,
  tenantApp: in Option[TenantApp],
  platform: in Option[PlatformAccess],
  refs: in slice[String],
  permissions: in String,
  nowSeconds: in Long
): RenewalMint {
  match tenantApp {
    case Some(t) -> {
      if t.strictIsolation {
        return RenewalUnconfigured
      }
    }
    case None -> ()
  }
  val profile = platformProfile(permissions)
  if profile.length.toInt() == 0 {
    return RenewalUnconfigured
  }
  return match platform {
    case Some(p) -> match CloudAgents.PlatformMint.mint(p.port, port, p.source, refs, profile, permissions, nowSeconds) {
      case PlatformMinted(token, expiresAt, installationId, _, _) -> RenewalMinted(
        token = token, expiresAt = expiresAt, installationId = installationId
      )
      case PlatformNotCovered -> RenewalFailed(message = "the platform's runner App no longer covers the run's repositories")
      case PlatformUnavailable(reason) -> RenewalFailed(message = reason)
      case PlatformRefused(message) -> RenewalFailed(message = message)
    }
    case None -> RenewalUnconfigured
  }
}

/// The same Apps, in the same order, as the start of the run: the organisation's own App, then
/// cloud-agents' own. Only a coverage failure moves on; any other failure stops there.
func renewFromApps(
  port: in CloudAgents.GitHubApp.GitHubPort,
  tenantApp: in Option[TenantApp],
  app: in Option[CloudAgents.GitHubApp.AppConfig],
  refs: in slice[String],
  permissions: in String,
  nowSeconds: in Long
): RenewalMint {
  var cands: slice[CloudAgents.GitHubApp.AppConfig] = []
  var strict = false
  match tenantApp {
    case Some(t) -> {
      cands = cands.append(t.cfg)
      strict = t.strictIsolation
    }
    case None -> ()
  }
  if not strict {
    match app {
      case Some(c) -> {
        cands = cands.append(c)
      }
      case None -> ()
    }
  }
  if cands.length == 0 {
    return RenewalUnconfigured
  }
  val plan = CloudAgents.RunnerCredentials.planFromRefs(refs)
  var last = ""
  var i = 0
  while i < cands.length {
    match CloudAgents.GitHubApp.mintForReposWith(port, cands[i], plan, permissions, nowSeconds) {
      case Minted(token, expiresAt, installationId) -> return RenewalMinted(
        token = token, expiresAt = expiresAt, installationId = installationId
      )
      case MintFailed(kind, message) -> {
        last = message
        if kind != "no_installation" and kind != "not_covered" {
          return RenewalFailed(message = message)
        }
      }
    }
    i = i + 1
  }
  return RenewalFailed(message = last)
}

/// The body of a renewal, run while holding the session's renewal lease (`leaseToken`): every
/// read of the run's grant rows, the decision, the mint and the recording happen under it.
func renewHeld(
  port: in CloudAgents.GitHubApp.GitHubPort,
  tenantApp: in Option[TenantApp],
  platform: in Option[PlatformAccess],
  app: in Option[CloudAgents.GitHubApp.AppConfig],
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  nowSeconds: in Long,
  leaseToken: in String
): RenewOutcome {
  val refusal = CloudAgents.PgStore.Freezes.startRefusal(sessionId, sc)
  if refusal.length > 0 {
    recordRenewalEvent(sc.tenantId, sc.userId, sessionId, -1, "refused", CloudAgents.Audit.OutFailure, CloudAgents.Audit.RsFrozen)
    return refusedRenewal(403, "refused", refusal)
  }
  val runSeq = match CloudAgents.PgStore.Sessions.currentRunSeq(sessionId, sc) {
    case Ok(Some(n)) -> n
    case Ok(None) -> {
      recordRenewalEvent(sc.tenantId, sc.userId, sessionId, -1, "no_run", CloudAgents.Audit.OutFailure, CloudAgents.Audit.RsNotAllowed)
      return refusedRenewal(409, "no_run", "no run is in progress for this session, so its GitHub token is not renewed")
    }
    case Err(e) -> {
      println("ERROR: could not read the run number for a GitHub token renewal: " + CloudAgents.Db.dbErrorMessage(e))
      return refusedRenewal(500, "unavailable", "could not determine the run in progress")
    }
  }
  val rows = match CloudAgents.PgStore.CredentialGrants.listForSession(sessionId, sc.tenantId) {
    case Ok(r) -> r
    case Err(e) -> {
      println("ERROR: could not read the credential grants for a GitHub token renewal: " + CloudAgents.Db.dbErrorMessage(e))
      return refusedRenewal(500, "unavailable", "the run's credential grant could not be read")
    }
  }
  // The run's base grant (newest row of this run that is not a renewal or a request_secret),
  // the expiry of the newest token served to it, and how many renewals it has had.
  var base: Option[CloudAgents.PgStore.CredentialGrants.StoredGrant] = None
  var currentExpiresAt = ""
  var renewals = 0
  for r in rows {
    if r.runSeq == runSeq {
      if r.repoSource == CloudAgents.RunnerCredentials.renewalGrantSource {
        renewals = renewals + 1
        currentExpiresAt = r.appTokenExpiresAt
      } else if CloudAgents.RunnerCredentials.isBaseGrantSource(r.repoSource) {
        base = Some(value = r)
        currentExpiresAt = r.appTokenExpiresAt
        renewals = 0
      }
    }
  }
  val grant = match base {
    case Some(g) -> g
    case None -> return refusedRenewal(409, "no_grant", "this run has no credential grant on record, so its GitHub token is not renewed")
  }
  val decision = CloudAgents.RunnerCredentials.renewalDecision(
    grant.repoSource, grant.mode, grant.harness, CloudAgents.RunnerCredentials.namesFromJsonArray(grant.credentialNames),
    currentExpiresAt, renewals, nowSeconds
  )
  if not decision.allowed {
    if decision.code != "too_early" {
      recordRenewalEvent(sc.tenantId, sc.userId, sessionId, runSeq, decision.code, CloudAgents.Audit.OutFailure, CloudAgents.Audit.RsNotAllowed)
    }
    return RenewRefused(status = decision.status, code = decision.code, message = decision.message, retryAfter = decision.retryAfterSeconds)
  }
  val refs = CloudAgents.RunnerCredentials.namesFromJsonArray(grant.appRepos)
  // The renewed token has the permissions the run's own token was minted with, never more: a
  // hand-off run's read-only token is renewed read-only (CloudAgents.HandoffPush).
  val renewPermissions = CloudAgents.HandoffPush.renewalPermissionsJson(grant.appPermissions)
  // A platform run renews only through the platform, and an App run only through an App: a renewal
  // never changes where a run's credential comes from.
  val minted = if grant.repoSource == CloudAgents.RunnerCredentials.platformTokenSource {
    renewFromPlatform(port, tenantApp, platform, refs, renewPermissions, nowSeconds)
  } else {
    renewFromApps(port, tenantApp, app, refs, renewPermissions, nowSeconds)
  }
  match minted {
    case RenewalUnconfigured -> return refusedRenewal(409, "app_not_configured", "no GitHub App is configured for this run, so its token cannot be renewed")
    case RenewalFailed(message) -> {
      recordRenewalEvent(sc.tenantId, sc.userId, sessionId, runSeq, "mint_failed", CloudAgents.Audit.OutFailure, CloudAgents.Audit.RsNone)
      return refusedRenewal(502, "mint_failed", "could not mint a new GitHub token: " + message)
    }
    case RenewalMinted(token, expiresAt, installationId) -> {
      val names: slice[String] = [CloudAgents.RunnerCredentials.repoCredentialName]
      val g = CloudAgents.RunnerCredentials.GrantRecord(
        sessionId = sessionId, runSeq = runSeq, tenantId = sc.tenantId, userId = sc.userId, harness = grant.harness,
        mode = grant.mode, credentialNames = names, repoSource = CloudAgents.RunnerCredentials.renewalGrantSource,
        appRepos = refs, appPermissions = renewPermissions, appTokenExpiresAt = expiresAt,
        installationId = installationId, appFallback = "", modelSource = ""
      )
      match CloudAgents.PgStore.CredentialGrants.recordRenewalUnderLease(g, sc, leaseToken) {
        case Ok(true) -> ()
        case Ok(false) -> {
          // The lease ran out during the mint and may be someone else's now: this renewal was
          // never counted, so it is not served (the new token is revoked, the run keeps its old one).
          println("WARNING: the renewal lease of session " + sessionId + " expired during the mint; the renewal is not served")
          val _ = CloudAgents.GitHubApp.revokeToken(port, token)
          return refusedRenewal(409, "renewal_lease_lost", "the renewal took too long and was not recorded, so no token was served; ask again")
        }
        case Err(e) -> {
          println("ERROR: could not record the GitHub token renewal of session " + sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
          // The token was minted but must not be served: revoke it rather than leave it live.
          val _ = CloudAgents.GitHubApp.revokeToken(port, token)
          return refusedRenewal(500, "grant_not_recorded", "could not record the renewal, so no token was served")
        }
      }
      recordRenewalEvent(sc.tenantId, sc.userId, sessionId, runSeq, "renewed;digest:" + CloudAgents.RunnerCredentials.grantDigest(g).substring(0, 16), CloudAgents.Audit.OutSuccess, CloudAgents.Audit.RsNone)
      val _swap = swapRunTokenWith(port, sessionId, token)
      return Renewed(token = token, expiresAt = expiresAt)
    }
  }
}

/// Seconds a renewal may hold the session's lease: more than the two GitHub calls of a mint
/// (15 s timeout each, `GitHubApi.requestTimeoutMillis`) plus the database round trips. A renewal
/// that overruns it cannot record (`recordRenewalUnderLease`) and is not served.
val renewalLeaseSeconds = 60

/// How long a second renewal of the same session waits for the first to finish before it is
/// answered `429 renewal_in_progress`, and how often it looks. The first usually finishes in well
/// under a second, after which the waiter is judged on the grants it left (typically `too_early`).
val renewalLeaseWaitMillis = 2000
val renewalLeasePollMillis = 100

/// Retry-After for `renewal_in_progress`.
val renewalInProgressRetrySeconds = 5

/// Take the renewal lease, waiting up to `renewalLeaseWaitMillis`. `Ok("")` when it stayed held.
func takeRenewalLease(sessionId: in String, sc: in CloudAgents.Pg.TenantScope): Result[String, CloudAgents.Db.DbError] {
  var waited = 0
  while true {
    val t = CloudAgents.PgStore.CredentialGrants.acquireRenewalLease(sessionId, sc, renewalLeaseSeconds)?
    if t.length.toInt() > 0 or waited >= renewalLeaseWaitMillis {
      return Ok(value = t)
    }
    DotNetThread.Sleep(renewalLeasePollMillis)
    waited = waited + renewalLeasePollMillis
  }
  return Ok(value = "")
}

/// Renew the repository token of the RUNNING run of `sessionId` (the one whose container
/// holds the callback token; the caller has authenticated it). In order, each step failing
/// closed: the kill switch / cancel marker (`Freezes.startRefusal`); the session must have a
/// run in progress; the run's base grant says it uses an App token (a vault-token run is
/// answered 409 `not_renewable`, and the runner keeps the token in its environment);
/// `RunnerCredentials.renewalDecision` (policy through `selectCredentials`, at most
/// `maxRenewalsPerRun`, only within `renewalWindowSeconds` of expiry); a new token restricted
/// to exactly the grant's repositories; the append-only grant row for the renewal, written
/// BEFORE the token is served (no row, no token: the new token is revoked and the call
/// refused); then the stash swap, which revokes the previous token. Never logs a token.
/// The whole sequence runs under a per-session lease (`acquireRenewalLease`, migration 0019), so two
/// simultaneous requests cannot both pass the cap or the window: the second waits (bounded, then
/// `429 renewal_in_progress`) and is judged on the grants the first left. The recording consumes the
/// lease in the same transaction, and no database connection is held across the mint.
pub func renewRunTokenWith(
  port: in CloudAgents.GitHubApp.GitHubPort,
  tenantApp: in Option[TenantApp],
  app: in Option[CloudAgents.GitHubApp.AppConfig],
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  nowSeconds: in Long
): RenewOutcome {
  val noPlatform: Option[PlatformAccess] = None
  return renewRunTokenFrom(port, tenantApp, noPlatform, app, sessionId, sc, nowSeconds)
}

/// `renewRunTokenWith` with the platform, for a run whose token came from it.
pub func renewRunTokenFrom(
  port: in CloudAgents.GitHubApp.GitHubPort,
  tenantApp: in Option[TenantApp],
  platform: in Option[PlatformAccess],
  app: in Option[CloudAgents.GitHubApp.AppConfig],
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  nowSeconds: in Long
): RenewOutcome {
  // Cheap refusal first, so a frozen tenant never takes the lease; renewHeld asks again under it.
  val early = CloudAgents.PgStore.Freezes.startRefusal(sessionId, sc)
  if early.length > 0 {
    recordRenewalEvent(sc.tenantId, sc.userId, sessionId, -1, "refused", CloudAgents.Audit.OutFailure, CloudAgents.Audit.RsFrozen)
    return refusedRenewal(403, "refused", early)
  }
  val token = match takeRenewalLease(sessionId, sc) {
    case Ok(t) -> t
    case Err(e) -> {
      println("ERROR: could not take the renewal lease of session " + sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
      return refusedRenewal(500, "unavailable", "could not serialise the renewal")
    }
  }
  if token.length.toInt() == 0 {
    return RenewRefused(
      status = 429, code = "renewal_in_progress", message = "another renewal of this run's GitHub token is in progress",
      retryAfter = renewalInProgressRetrySeconds
    )
  }
  val outcome = renewHeld(port, tenantApp, platform, app, sessionId, sc, nowSeconds, token)
  // Already consumed on a recorded renewal (then a no-op); otherwise freed now so the next
  // legitimate renewal is not blocked until the lease expires. A failure here only delays that.
  match CloudAgents.PgStore.CredentialGrants.releaseRenewalLease(sessionId, sc, token) {
    case Ok(_) -> ()
    case Err(e) -> println("WARNING: could not release the renewal lease of session " + sessionId + " (it expires on its own): " + CloudAgents.Db.dbErrorMessage(e))
  }
  return outcome
}

/// `renewRunTokenWith` against GitHub with the configured App.
pub func renewRunToken(sessionId: in String, sc: in CloudAgents.Pg.TenantScope): RenewOutcome {
  val app = match CloudAgents.GitHubApp.configFromEnv() {
    case Ok(c) -> c
    case Err(msg) -> {
      println("WARNING: GitHub App configuration is unusable: " + msg)
      None
    }
  }
  // The organisation's own App, if it set one; one that cannot be read refuses the renewal
  // rather than falling back to the platform App.
  val tenantRow = match CloudAgents.Repository.tenantGithubApp(sc) {
    case Ok(v) -> v
    case Err(e) -> return refusedRenewal(500, "unavailable", "the organisation's GitHub App configuration could not be read")
  }
  val tenantApp = match tenantRow {
    case Some(t) -> Some(value = TenantApp(
      cfg = CloudAgents.GitHubApp.AppConfig(appId = t.appId, keyPem = t.keyPem), requireTokens = t.requireTokens,
      strictIsolation = t.strictIsolation
    ))
    case None -> None
  }
  // The platform key is decrypted only when the run's own token came from the platform, so a key
  // that cannot be read does not change the answer any other run gets.
  val current = match currentRunGrant(sessionId, sc.tenantId) {
    case Ok(c) -> c
    case Err(_) -> return refusedRenewal(500, "unavailable", "the run's credential grant could not be read")
  }
  val platformRun = match current {
    case Some(g) -> g.repoSource == CloudAgents.RunnerCredentials.platformTokenSource
    case None -> false
  }
  var platform: Option[PlatformAccess] = None
  if platformRun {
    match loadPlatformAccess(sc) {
      case Ok(p) -> {
        platform = p
      }
      case Err(msg) -> return refusedRenewal(500, "unavailable", msg)
    }
  }
  return renewRunTokenFrom(
    CloudAgents.GitHubApp.RealGitHubPort(), tenantApp, platform, app, sessionId, sc, CloudAgents.Repository.nowMillisLong() / 1000.toLong()
  )
}
