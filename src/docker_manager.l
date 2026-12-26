package CloudAgents.Docker

import Std.Core
import CloudAgents.Pg
import Std.Environment
import Std.Task
import Web
import Lyric.Docker
import CloudAgents.Db
import CloudAgents.Harnesses
import CloudAgents.DockerPolicy
import CloudAgents.NetworkPolicy
import CloudAgents.PgStore.Freezes
import CloudAgents.PgStore.Sessions
import CloudAgents.GitHubApp
import CloudAgents.Handoff
import CloudAgents.HandoffPush
import CloudAgents.HandoffPushDrain
import CloudAgents.HandoffPushFlow
import CloudAgents.RunnerBroker
import CloudAgents.OrgProxyStart
import CloudAgents.IngressRegistry
import CloudAgents.OrgModelSelection
import CloudAgents.RunnerCredentials
import CloudAgents.PgStore.WebSessions
import CloudAgents.WebSessionHandlers
import CloudAgents.Audit
import CloudAgents.SecurityEvents
import CloudAgents.Repository
import CloudAgents.EgressAuth
import CloudAgents.EgressReport
import CloudAgents.EgressReports
import CloudAgents.PgStore.Egress
import CloudAgents.RunnerEnv
import CloudAgents.SessionStore
import CloudAgents.Streaming
import CloudAgents.Capture
import CloudAgents.Capture.Render
import CloudAgents.CheckpointBridge
import CloudAgents.RunPosture
import CloudAgents.PgStore.RunPostures
import Testamur.CheckpointFormat.Canon.{JsonValue}
import CloudAgents.Detect.Monitor
import CloudAgents.RunCancel
import CloudAgents.GraphIngestDrain
import CloudAgents.Workspace
import CloudAgents.ToolPolicy
import CloudAgents.Ledger.Store
import CloudAgents.Ledger.ObserverPolicy
import CloudAgents.Ledger.Observer
import CloudAgents.Auth
import CloudAgents.Scope

pub ref record ResultCell {
  pub var isSuccess: Bool = false
  pub var output: String = ""
  pub var error: String = ""
  // Carries a value that must survive from one async step to a LATER one in
  // the same async function (see runSessionMessageAsync's doc comment for
  // why this can't just be a local `val`).
  pub var containerId: String = ""
  // Unique per run (CloudAgents.RunnerBroker.newRunKey): keys the run's stashed GitHub
  // token so overlapping runs of one session never revoke each other's (#1369).
  pub var runKey: String = ""
}

// ─── BCL bindings for base64-encoding a JSON blob for env-var transport ───────
// (slice[Byte] ⇄ byte[] pattern mirrored from CloudAgents.Crypto rather than
// imported, matching CloudAgents.Callbacks' own local base64 extern —
// docs/lyric/gotchas.md notes cross-package `pub val`/extern reuse has its own
// sharp edges, so each package that needs this binds it directly.)
extern type Encoding = "System.Text.Encoding"

@externTarget("System.Text.Encoding.get_UTF8")
func utf8(): Encoding = ()

@externInstance
@externTarget("System.Text.Encoding.GetBytes")
func encGetBytes(enc: in Encoding, s: in String): slice[Byte] = []

@externTarget("System.Convert.ToBase64String")
func toBase64(b: in slice[Byte]): String = ""

extern type Process = "System.Diagnostics.Process"

@externTarget("System.Diagnostics.Process.Start")
func processStart(fileName: in String, arguments: in String): Process = ()

/// Encode a JSON string as base64 for env-var transport into a runner
/// container (docker/inject-library.sh decodes it with `base64 -d`) — avoids
/// any shell-quoting hazard from arbitrary user-authored skill/subagent/MCP
/// server content landing directly in an env var value.
func base64Json(json: in String): String {
  return toBase64(encGetBytes(utf8(), json))
}

/// Connect to the Docker daemon. Prefers `CLOUD_AGENTS_DOCKER_TCP_HOST`
/// ("host:port") when set, over the Unix-socket default `makeDockerClient()`
/// uses — the socket transport depends on `Lyric.Cli.Aot.UnixSocketHttpClient`,
/// which is absent from a standalone compiled program's output outside the
/// `lyric` CLI process itself (see `Lyric.Docker.makeDockerClientTcp`'s doc
/// comment). Run `dockerd -H unix:///var/run/docker.sock -H tcp://127.0.0.1:2375`
/// and set `CLOUD_AGENTS_DOCKER_TCP_HOST=127.0.0.1:2375` until that's fixed
/// upstream.
///
/// SECURITY: the Docker Engine API has no authentication of its own — anyone
/// who can reach the TCP host:port can create/exec/delete containers with
/// host-level privileges. Only ever point `CLOUD_AGENTS_DOCKER_TCP_HOST` at
/// `127.0.0.1`/a loopback-only listener, never a host/port reachable from
/// outside this machine (no `0.0.0.0`, no public/LAN interface). This is a
/// local dev/CI workaround, not a deployment-ready transport.
func dockerClient(): DockerClient {
  // The branch decision itself (TCP / empty-falls-back / absent-falls-back)
  // is a pure function in CloudAgents.NetworkPolicy so it's unit-testable
  // (#377) — this function only does the env lookup (normalizing
  // Std.Environment.getVar's Result to an Option so the pure package stays
  // free of Std.Environment's error type) and the actual client construction,
  // neither of which can run outside this async package anyway.
  val hostPortVar = match Std.Environment.getVar("CLOUD_AGENTS_DOCKER_TCP_HOST") {
    case Ok(hostPort) -> Some(value = hostPort)
    case Err(_) -> None
  }
  match CloudAgents.NetworkPolicy.dockerTransportFor(hostPortVar) {
    case Tcp(hostPort) -> makeDockerClientTcp(hostPort)
    case Socket -> makeDockerClient()
  }
}

// A background run on a BCL thread-pool thread, polled with a timeout. A
// direct call to an `async func` awaits in place (docs/01 §7.1), so the call
// is wrapped in a closure handed to `Task.Run`: the worker thread does the
// waiting and the caller keeps a `Task` it can `Wait` on with a timeout.
extern type RunTask = "System.Threading.Tasks.Task"

@externStatic
@externTarget("System.Threading.Tasks.Task.Run")
func taskRun(work: in () -> Unit): RunTask = ()

/// Returns true if the task completed within timeoutMs, false on timeout.
@externInstance
@externTarget("System.Threading.Tasks.Task.Wait")
func taskWaitMs(t: in RunTask, timeoutMs: in Int): Bool = false

// Network-policy resolution (networkModeForPolicy / proxyEnvForPolicy) lives in
// the pure CloudAgents.NetworkPolicy package so it can be unit-tested — a test
// can't invoke functions in this async package without hitting the "signature
// is incorrect" harness limitation (docs/lyric/gotchas.md), even pure ones.
/// Create an ephemeral container for the given session.
/// HARNESS, MODEL, and NATIVE_SESSION_ID are passed as env vars so each
/// container image can invoke the right CLI with the right resume flag. The
/// session's profile (profileId, "" for none) governs which credentials are
/// injected (least privilege) and the container's network access.
///
/// `userId` is passed explicitly (captured on the request thread by the
/// caller) because this async body runs on a worker thread, where the
/// per-request thread-local identity in CloudAgents.Auth does not flow —
/// reading currentUserId() here would silently resolve the wrong tenant.
pub async func createRunnerContainer(
  client: in DockerClient,
  repoUrl: in String,
  branch: in String,
  prompt: in String,
  sessionId: in String,
  harness: in String,
  model: in String,
  nativeSessionId: in String,
  profileId: in String,
  userId: in String,
  extraRepos: in String,
  attachmentsHostDir: in String,
  runKey: in String,
): Result[String, String] {
  // Base env list + EXTRA_REPOS live in the pure CloudAgents.RunnerEnv package
  // so they can be unit-tested — a @test_module can't invoke anything from
  // this async package, even a pure leaf function (docs/lyric/gotchas.md), the
  // same reason network-policy resolution lives in CloudAgents.NetworkPolicy
  // rather than here.
  var envs = CloudAgents.RunnerEnv.baseRunnerEnvs(prompt, repoUrl, branch, harness, model, nativeSessionId, sessionId)
  var binds: slice[String] = [
    CloudAgents.Db.workspaceVolumeBindFor(userId, sessionId),
    CloudAgents.Db.homeVolumeBindFor(userId, harness)
  ]
  // A run of a hand-off session (an `rf_` token's session) holds a read-only token and cloud-agents pushes its
  // branch itself, so the branch policy it is given says "stay on the branch, commit, do not push" instead of
  // "rename and push" (#1440, docs/runner-credentials.md "Hand-off runs"). The API sets this; the agent cannot.
  if CloudAgents.Handoff.isHandoffUserId(userId) {
    envs = envs.append("CLOUD_AGENTS_HANDOFF=1")
  }

  // A ledger observer (docs/session-ledger.md §10) runs with a fixed, minimal
  // surface whatever its profile grants: only the two observer tools, no
  // skills/subagents/MCP servers, no repository credentials, no clone (the
  // entrypoint skips it on CLOUD_AGENTS_OBSERVER=1), and at most a read-only
  // view of the observed workspace. The lookup runs in the tenant the
  // session's route names (#1188), and any failure, including a missing
  // route, fails the run closed rather than starting an observer with the
  // full profile.
  val routeScope = match CloudAgents.SessionStore.sessionRouteScope(sessionId) {
    case Ok(Some(v)) -> v
    case Ok(None) -> return Err(error = "Failed to resolve the session's tenant: no route for session " + sessionId)
    case Err(e) -> return Err(error = "Failed to resolve the session's tenant: " + CloudAgents.Db.dbErrorMessage(e))
  }
  // The kill switch and the cancel marker come before anything is read: a frozen
  // scope gets no credential decrypted and no container.
  val refusedAtStart = CloudAgents.PgStore.Freezes.startRefusal(sessionId, routeScope)
  if refusedAtStart.length > 0 {
    return Err(error = refusedAtStart)
  }
  val observer = match CloudAgents.Ledger.Store.observerRunInfo(sessionId, routeScope) {
    case Ok(o) -> o
    case Err(e) -> return Err(error = "Failed to resolve the observer settings: " + CloudAgents.Db.dbErrorMessage(e))
  }
  var isObserver = false
  match observer {
    case Some(o) -> {
      isObserver = true
      envs = envs.append("CLOUD_AGENTS_OBSERVER=1")
      if o.repoAccess == "workspace" {
        binds = binds.append(CloudAgents.Db.observedWorkspaceBindFor(userId, o.observedSessionId))
      }
    }
    case _ -> ()
  }

  // Does this run use its organisation's model key through the model proxy (docs/org-model-credentials.md section 4,
  // PR 6)? Only the run of a hand-off token minted with the opt-in does, and only when the organisation stored a key for
  // the harness; every other run (an ordinary user, a token without the flag, an observer) is `notApplicable` and
  // proceeds exactly as before. The freeze gate above has already run. A refusal (no stored key, no proxy, an
  // unsupported or gated harness, a run cap, a state that cannot be read) ends the run here: it never falls back to
  // a vault or a direct key. The caps are checked inside `plan`, before any token is minted.
  var orgPlan = CloudAgents.OrgProxyStart.notApplicable()
  if not isObserver {
    match CloudAgents.OrgProxyStart.plan(routeScope.tenantId, userId, harness) {
      case Ok(p) -> {
        orgPlan = p
      }
      case Err(e) -> return Err(error = "Failed to resolve the run's model credential source, so it was not started: " + CloudAgents.Db.dbErrorMessage(e))
    }
  }
  if orgPlan.applies and orgPlan.code.length > 0 {
    CloudAgents.OrgProxyStart.recordStartRefusal(routeScope.tenantId, userId, sessionId, orgPlan.code)
    return Err(error = orgPlan.message)
  }

  // Chat attachments (docs/chat-attachments.md): the host directory a user's
  // uploaded files for THIS message were written to
  // (CloudAgents.Repository.attachmentsBaseDir()/<sessionId>/ —
  // CloudAgents.Handlers.storeAttachments), bind-mounted READ-ONLY at
  // /workspace/.attachments — the agent's own (already multimodal) Read tool
  // only ever needs to read these files, never write them, matching the
  // read-only NODE_EXTRA_CA_CERTS bind a few lines below (`:ro`). The
  // directory is per-SESSION, not per-message, and accumulates every
  // attachment ever uploaded to it, and downloadAttachmentHandler reads
  // directly from the same host path — a writable mount would let a
  // compromised/prompt-injected run delete or overwrite an earlier upload,
  // silently breaking that file's future downloads. Files land with the
  // default (world-readable) permissions Std.File.writeBytes/createDir
  // produce, so claude-user can read them without needing the chown the rest
  // of /workspace gets (a read-only mount couldn't be chowned anyway).
  // Empty when this message carried no attachments, the common case, so a
  // plain text-only send gets no extra bind.
  if attachmentsHostDir.length > 0 {
    binds = binds.append(attachmentsHostDir + ":/workspace/.attachments:ro")
  }

  // Additional repositories linked to this session (multi-repo sessions): a
  // single space-separated "url|branch ..." value the entrypoint clones into
  // /workspace/repos/<name>. Only set when non-empty so single-repo sessions
  // pass no EXTRA_REPOS at all. Values are validated at link time, so they are
  // safe to embed in the env value verbatim.
  envs = CloudAgents.RunnerEnv.withExtraRepos(envs, extraRepos)

  // Always on (not read from the host environment, unlike the two NODE_*
  // passthroughs just below) — see withIpv4DnsOrder's doc comment.
  envs = CloudAgents.RunnerEnv.withIpv4DnsOrder(envs)

  match Std.Environment.getVar("NODE_TLS_REJECT_UNAUTHORIZED") {
    case Ok(v) -> if v.length > 0 { envs = envs.append("NODE_TLS_REJECT_UNAUTHORIZED=" + v) }
    case Err(_) -> ()
  }
  match Std.Environment.getVar("NODE_EXTRA_CA_CERTS") {
    case Ok(v) -> if v.length > 0 {
      envs = envs.append("NODE_EXTRA_CA_CERTS=/etc/host-ca.pem")
      binds = binds.append(v + ":/etc/host-ca.pem:ro")
    }
    case Err(_) -> ()
  }

  // Phase 6 (docs/phase6-mcp-callbacks.md §2/§5/§6 stage 2, §8 stage 4): mint
  // a per-session callback bearer token and inject it plus the host API's
  // callback origin, so the in-container MCP shim (cloud-agents-shim,
  // shipped in every runner image since stage 3) can request permission
  // decisions, ask the human a question, and report progress mid-run.
  // Gated behind CLOUD_AGENTS_MCP_CALLBACKS — on by default as of stage 4;
  // an operator opts out with =0 (docker/entrypoint.sh/mcp.json.template are
  // gated by the same flag with the same on-unless-"0" default in shell).
  // Best-effort: a mint failure must not abort the run — callbacks simply
  // won't work for this one run (the entrypoint's own guards mean a run with
  // no minted token behaves exactly as it did before Phase 6 existed), same
  // tolerance as the credential/network resolution failures logged elsewhere
  // in this function.
  if CloudAgents.NetworkPolicy.callbacksFeatureEnabled() {
    match CloudAgents.SessionStore.mintCallbackToken(sessionId, runScope(sessionId, userId)) {
      case Ok(token) -> {
        envs = envs.append("CLOUD_AGENTS_API_URL=" + CloudAgents.NetworkPolicy.callbackApiUrl())
        envs = envs.append("CLOUD_AGENTS_CALLBACK_TOKEN=" + token)
        val timeoutOverride = CloudAgents.NetworkPolicy.callbackTimeoutOverride()
        if timeoutOverride.length > 0 {
          envs = envs.append("CLOUD_AGENTS_CALLBACK_TIMEOUT_MS=" + timeoutOverride)
        }
      }
      case Err(e) -> println(
        "WARNING: failed to mint MCP-callback token for session " + sessionId + ": " +
          CloudAgents.Db.dbErrorMessage(e)
      )
    }
  }

  // Whether the cloned repository's own .mcp.json is trusted (docs/runner-isolation.md): off
  // unless the deployment says `always` or the session's profile opts in (and the deployment
  // does not say `never`). The entrypoint reads CLOUD_AGENTS_TRUST_REPO_MCP=1, nothing else.
  val repoMcpSetting = match Std.Environment.getVar("CLOUD_AGENTS_REPO_MCP_TRUST") {
    case Ok(v) -> v
    case Err(_) -> ""
  }
  var profileTrustsRepoMcp = false
  if not isObserver and profileId.length > 0 {
    match CloudAgents.Repository.profileRepoMcpTrust(CloudAgents.Pg.personalScope(userId), profileId) {
      case Ok(b) -> {
        profileTrustsRepoMcp = b
      }
      case Err(e) -> println(
        "WARNING: could not read the repository-MCP trust of a profile (treated as off): " + CloudAgents.Db.dbErrorMessage(e)
      )
    }
  }
  envs = CloudAgents.RunnerEnv.withRepoMcpTrust(envs, CloudAgents.RunnerEnv.repoMcpTrusted(repoMcpSetting, profileTrustsRepoMcp))

  // Which credentials reach the runner (docs/runner-credentials.md). In order: decide
  // the mode, decide the repository credential (a per-run GitHub App installation
  // token restricted to the session's repositories, or today's vault token where the
  // App is not configured or installed, or a refusal), then read only the vault
  // credentials that mode allows. The freeze gate above has already run, so a frozen
  // scope mints and decrypts nothing. Nothing here logs a value or a token.
  val credScope = CloudAgents.Pg.personalScope(userId)
  val legacyInjection = CloudAgents.RunnerBroker.legacyInjection()
  // Whether the tenant forbids the vault token comes from the status row, which never
  // decrypts the key (docs/tenant-github-apps.md). A status that cannot be read refuses the run.
  val tenantStatus = match CloudAgents.Repository.tenantGithubAppStatus(routeScope) {
    case Ok(v) -> v
    case Err(e) -> return Err(error = "Failed to read the organisation's GitHub App configuration: " + CloudAgents.Db.dbErrorMessage(e))
  }
  val tenantRequires = match tenantStatus {
    case Some(t) -> t.requireTokens
    case None -> false
  }
  val requireApp = CloudAgents.RunnerBroker.requireAppTokens() or tenantRequires
  val profileInfo = match CloudAgents.Repository.profileCredentialInfo(credScope, profileId) {
    case Ok(i) -> i
    case Err(e) -> return Err(error = "Failed to load credentials: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
  // A profile id that no longer resolves injects nothing (fail closed, #231).
  val danglingProfile = profileId.length > 0 and not profileInfo.found
  val credMode = if danglingProfile { "profile" } else { CloudAgents.RunnerCredentials.resolveMode(legacyInjection, profileId, profileInfo.mode) }
  val needsRepoCredential = not isObserver and not danglingProfile and
    CloudAgents.RunnerCredentials.needsRepoCredential(credMode, profileInfo.grants)
  // The key is decrypted only for a run that needs a repository credential. A stored App that
  // cannot be read refuses that run: it never degrades to the vault token.
  var tenantApp: Option[CloudAgents.RunnerBroker.TenantApp] = None
  if needsRepoCredential {
    match tenantStatus {
      case Some(_) -> {
        match CloudAgents.Repository.tenantGithubApp(routeScope) {
          case Ok(Some(t)) -> {
            tenantApp = Some(value = CloudAgents.RunnerBroker.TenantApp(
              cfg = CloudAgents.GitHubApp.AppConfig(appId = t.appId, keyPem = t.keyPem), requireTokens = t.requireTokens,
              strictIsolation = t.strictIsolation
            ))
          }
          case Ok(None) -> ()
          case Err(e) -> return Err(error = "Failed to read the organisation's GitHub App configuration: " + CloudAgents.Repository.credentialErrorMessage(e))
        }
      }
      case None -> ()
    }
  }
  val appConfig = match CloudAgents.GitHubApp.configFromEnv() {
    case Ok(c) -> c
    case Err(msg) -> {
      println("WARNING: GitHub App configuration is unusable: " + msg)
      None
    }
  }
  // The agent of a hand-off session (an `rf_` token's synthetic owner) never holds a write token:
  // its repository token is read-only, and cloud-agents pushes the branch itself after the run, from a
  // queue (CloudAgents.HandoffPushDrain, docs/runner-credentials.md "Hand-off runs").
  // The platform key is read only for a run that may ask the platform; one that cannot be read
  // refuses the run, like the organisation's own App.
  var platform: Option[CloudAgents.RunnerBroker.PlatformAccess] = None
  val strict = match tenantApp {
    case Some(t) -> t.strictIsolation
    case None -> false
  }
  if needsRepoCredential and not strict {
    match CloudAgents.RunnerBroker.loadPlatformAccess(routeScope) {
      case Ok(x) -> {
        platform = x
      }
      case Err(msg) -> return Err(error = "Failed to read the organisation's platform key: " + msg)
    }
  }
  val repoCredential = CloudAgents.RunnerBroker.resolveRepoCredentialFrom(
    CloudAgents.GitHubApp.RealGitHubPort(), tenantApp, platform, appConfig, requireApp, needsRepoCredential, repoUrl, extraRepos,
    CloudAgents.HandoffPush.runPermissionsJson(routeScope.userId), CloudAgents.Repository.nowMillisLong() / 1000.toLong()
  )
  var appTokenInUse = false
  var vaultRepoCredential = false
  match repoCredential {
    case RepoRefused(message) -> return Err(error = message)
    case AppToken(token, expiresAt, _, _, _, _) -> {
      appTokenInUse = true
      envs = CloudAgents.RunnerEnv.withRepoToken(envs, token)
      envs = CloudAgents.RunnerEnv.withRepoTokenExpiry(envs, CloudAgents.RunnerCredentials.parseRfc3339Utc(expiresAt))
      // Held in this process's memory only, so the run's own end path can revoke it at GitHub.
      CloudAgents.RunnerBroker.stashRunToken(sessionId, runKey, token)
    }
    case VaultFallback(kind, reason) -> {
      vaultRepoCredential = true
      // A configured App that did not give this run a token is worth a loud line: the run
      // is about to use the user's own, broader token.
      if kind != "not_configured" {
        println(
          "WARNING: GitHub App configured but session " + sessionId + " falls back to the vault GitHub token (" + kind + "): " + reason
        )
      }
    }
    case NoRepoCredential -> ()
  }

  // Inject the vault credentials the mode allows. Decrypted here and never logged.
  // Best-effort per credential: an individual undecryptable secret (rotated
  // ENCRYPTION_KEY, tampered value) is skipped with a warning so one bad row can't
  // block every run, while a database-read failure (can't reach the store at all)
  // still aborts the run. GITHUB_TOKEN in particular flows on to the container's
  // mcp.json via the entrypoint template, finally wiring up the GitHub MCP server.
  //
  // The DB/crypto fetch itself can't be unit-tested from CloudAgents.Docker (same
  // async-package harness limitation as above), but the DECISION of which names are
  // allowed is CloudAgents.RunnerCredentials.credentialAllowed (pure, tested), the
  // fetches are tested in tests/profile_tests.l, and what's tested here, via
  // CloudAgents.RunnerEnv, is the NAME=VALUE formatting/ordering (#221).
  val fetchChoice = CloudAgents.OrgModelSelection.vaultFetchChoice(orgPlan.applies, credMode, isObserver)
  val fetched = if fetchChoice == CloudAgents.OrgModelSelection.fetchProfileWithoutModel {
    // An org-proxy run in profile or all mode: the profile's credentials as usual, but never the vault's model keys. They
    // are removed from the environment afterwards (`withModelProxy`), so decrypting them would only expose them in memory,
    // and they must not be recorded as delivered (#1473).
    CloudAgents.Repository.decryptedCredentialsForProfileWithout(credScope, profileId, CloudAgents.OrgModelSelection.modelEnvNames())
  } else if fetchChoice == CloudAgents.OrgModelSelection.fetchProfile {
    CloudAgents.Repository.decryptedCredentialsForProfile(credScope, profileId)
  } else {
    // An org-proxy run asks the vault for no model key at all (its model access is the proxy token alone).
    CloudAgents.Repository.decryptedCredentialsByName(
      CloudAgents.Scope.userScope(userId),
      if fetchChoice == CloudAgents.OrgModelSelection.fetchByNameWithoutModel {
        CloudAgents.OrgModelSelection.vaultNamesWithoutModel(vaultRepoCredential)
      } else {
        CloudAgents.RunnerCredentials.defaultCredentialNames(harness, vaultRepoCredential)
      }
    )
  }
  var deliveredNames: slice[String] = []
  match fetched {
    case Ok(creds) -> {
      var allNames: slice[String] = []
      var allValues: slice[String] = []
      var i = 0
      while i < creds.length {
        allNames = allNames.append(creds[i].name)
        allValues = allValues.append(creds[i].value)
        i = i + 1
      }
      // An observer receives only its harness's model credentials
      // (docs/session-ledger.md §10): never a repository or cloud token.
      val chosen = CloudAgents.RunnerCredentials.selectCredentials(
        isObserver, credMode, harness, allNames, allValues, appTokenInUse, requireApp, profileInfo.grants, ""
      )
      envs = CloudAgents.RunnerEnv.withCredentialEnvs(envs, chosen.names, chosen.values)
      deliveredNames = chosen.names
    }
    case Err(e) -> return Err(error = "Failed to load credentials: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
  if appTokenInUse {
    deliveredNames = deliveredNames.append(CloudAgents.RunnerCredentials.repoCredentialName)
  }
  if CloudAgents.RunnerEnv.hasEnvName(envs, "CLOUD_AGENTS_CALLBACK_TOKEN") {
    deliveredNames = deliveredNames.append("CLOUD_AGENTS_CALLBACK_TOKEN")
  }

  // Phase 7 §7 per-profile tool enablement: inject CLOUD_AGENTS_ENABLED_TOOLS
  // only when the profile actually restricts the tool set. Absence means
  // "register every tool" (byte-for-byte the pre-phase-7 shim behaviour), so
  // an 'all'-mode profile or a pre-phase-7 container is unchanged. Unlike the
  // credential path above, a resolution failure here is best-effort (log and
  // continue with no restriction) rather than aborting the run — tool
  // enablement is not a hard security boundary in v1 (see
  // CloudAgents.Repository.enabledToolsForProfile's doc comment).
  if isObserver {
    envs = envs.append(
      "CLOUD_AGENTS_ENABLED_TOOLS=" +
        CloudAgents.ToolPolicy.enabledToolsEnvValue(
          "selected",
          CloudAgents.Ledger.ObserverPolicy.observerToolNames()
        )
    )
  } else {
    match CloudAgents.Repository.enabledToolsForProfile(CloudAgents.Pg.personalScope(userId), profileId) {
      case Ok(toolsEnv) -> {
        if toolsEnv.length > 0 {
          envs = envs.append("CLOUD_AGENTS_ENABLED_TOOLS=" + toolsEnv)
        }
      }
      case Err(e) -> println(
        "WARNING: failed to resolve enabled tools for session " + sessionId + ": " +
          CloudAgents.Db.dbErrorMessage(e)
      )
    }
  }

  // Inject the library items the profile grants (skills, subagents, MCP
  // servers): each resolved list is base64(JSON)-encoded and handed to
  // docker/inject-library.sh (invoked by every harness's entrypoint script),
  // which renders it into that harness's own native skills/agents/MCP config
  // location. Unlike credentials/network policy above, these are optional
  // capability grants rather than an access-control boundary, so a read
  // failure is best-effort (log and continue with no grants for that kind)
  // rather than aborting the run.
  if not isObserver {
    match CloudAgents.Repository.skillsForProfile(CloudAgents.Pg.personalScope(userId), profileId) {
      case Ok(skills) -> {
        if skills.length > 0 {
          envs = envs.append("CLOUD_AGENTS_SKILLS_B64=" + base64Json(SkillList(skills = skills).toJson()))
        }
      }
      case Err(e) -> println(
        "WARNING: failed to load granted skills for session " + sessionId + ": " +
          CloudAgents.Db.dbErrorMessage(e)
      )
    }
    match CloudAgents.Repository.subagentsForProfile(CloudAgents.Pg.personalScope(userId), profileId) {
      case Ok(subagents) -> {
        if subagents.length > 0 {
          envs = envs.append("CLOUD_AGENTS_SUBAGENTS_B64=" + base64Json(SubagentList(subagents = subagents).toJson()))
        }
      }
      case Err(e) -> println(
        "WARNING: failed to load granted subagents for session " + sessionId + ": " +
          CloudAgents.Db.dbErrorMessage(e)
      )
    }
    match CloudAgents.Repository.mcpServersForProfile(CloudAgents.Pg.personalScope(userId), profileId) {
      case Ok(mcpServers) -> {
        if mcpServers.length > 0 {
          envs = envs.append("CLOUD_AGENTS_MCP_SERVERS_B64=" + base64Json(McpServerList(mcpServers = mcpServers).toJson()))
        }
      }
      case Err(e) -> println(
        "WARNING: failed to load granted MCP servers for session " + sessionId + ": " +
          CloudAgents.Db.dbErrorMessage(e)
      )
    }
    // The profile's setup script (docs/tool-installs.md), run by
    // docker/user-tools.sh before the harness. Best-effort like the library
    // grants: without it the run goes ahead with whatever the home volume
    // already has installed.
    match CloudAgents.Repository.setupScriptForProfile(CloudAgents.Pg.personalScope(userId), profileId) {
      case Ok(script) -> {
        if script.length > 0 {
          envs = CloudAgents.RunnerEnv.withSetupScript(envs, base64Json(script))
        }
      }
      case Err(e) -> println(
        "WARNING: failed to load the profile setup script for session " + sessionId + ": " +
          CloudAgents.Db.dbErrorMessage(e)
      )
    }
    // Which harnesses/models delegate-task may hand work to. A read failure
    // limits delegation to nothing rather than lifting the profile's limit.
    match CloudAgents.Repository.delegateAllowForProfile(CloudAgents.Pg.personalScope(userId), profileId) {
      case Ok(allow) -> {
        envs = CloudAgents.RunnerEnv.withDelegateAllow(envs, allow)
      }
      case Err(e) -> {
        println(
          "WARNING: failed to load the delegation allowlist for session " + sessionId + "; delegation disabled: " +
            CloudAgents.Db.dbErrorMessage(e)
        )
        envs = CloudAgents.RunnerEnv.withDelegateAllow(envs, "none:")
      }
    }
  }

  // Resolve the profile's network policy: sets the container NetworkMode and,
  // for 'restricted', any proxy env vars. A DB error must FAIL the run, not
  // fall open to full network: a transient read failure on a locked-down
  // session must never silently re-open its network (#233), mirroring the
  // credential path above (which propagates its DB error). Both privilege
  // boundaries fail closed together.
  val policy = match CloudAgents.Repository.profileNetworkPolicy(CloudAgents.Pg.personalScope(userId), profileId) {
    case Ok(p) -> p
    case Err(e) -> return Err(error = "Failed to resolve network policy: " + CloudAgents.Db.dbErrorMessage(e))
  }
  val callbackWarning = CloudAgents.NetworkPolicy.callbackUnreachableWarning(
    policy,
    CloudAgents.NetworkPolicy.callbacksFeatureEnabled(),
    CloudAgents.NetworkPolicy.callbackApiUrlConfigured()
  )
  if callbackWarning.length > 0 {
    println(callbackWarning + " (session " + sessionId + ")")
  }
  // A `full` run needs the dedicated full network; without one, refuse with the reason
  // (never the shared default bridge, never a silent downgrade to isolation; #1374).
  val fullNetProblem = CloudAgents.NetworkPolicy.fullNetworkProblem(policy)
  if fullNetProblem.length > 0 {
    return Err(error = fullNetProblem)
  }
  val npmProblem = CloudAgents.IngressRegistry.npmProxyOnlyProblem(
    CloudAgents.IngressRegistry.npmProxyOnly(), CloudAgents.NetworkPolicy.effectivePolicy(policy)
  )
  if npmProblem.length > 0 {
    return Err(error = npmProblem)
  }
  val proxyEnv = CloudAgents.NetworkPolicy.proxyEnvForPolicy(policy)
  var pi = 0
  while pi < proxyEnv.length {
    envs = envs.append(proxyEnv[pi])
    pi = pi + 1
  }

  // The tenant's registry proxy (docs/ingress-registry.md): with CLOUD_AGENTS_INGRESS_URL set and an ingress key
  // stored, the run's package manager is pointed at the proxy. Like the callback token this is infrastructure,
  // not a vault credential, so a profile's grants do not govern it, and it is recorded in the run's grant. A stored
  // key that cannot be read refuses the run: starting it without the proxy would quietly lose the protection the
  // tenant asked for. An observer runs no package manager and a `none` run cannot reach the proxy.
  var registryProxied = false
  val ingressUrl = CloudAgents.IngressRegistry.configuredUrl()
  if ingressUrl.length > 0 and not isObserver and CloudAgents.NetworkPolicy.effectivePolicy(policy) != "none" {
    match CloudAgents.Repository.tenantIngressKey(routeScope) {
      case Ok(Some(ingressKey)) -> {
        if CloudAgents.IngressRegistry.isValidKey(ingressKey) {
          envs = CloudAgents.IngressRegistry.withRegistry(envs, ingressUrl, ingressKey)
          registryProxied = true
          deliveredNames = deliveredNames.append(CloudAgents.IngressRegistry.keyEnvName)
        } else {
          return Err(error = "the organisation's ingress key is not usable, so the run was not started; set it again")
        }
      }
      case Ok(None) -> ()
      case Err(e) -> return Err(error = "the organisation's ingress key could not be read, so the run was not started: " + CloudAgents.Repository.credentialErrorMessage(e))
    }
  }

  // Extends "none" to also admit the callback origin when callbacks are
  // enabled AND an operator has provisioned a dedicated callback-only network
  // (CLOUD_AGENTS_CALLBACK_NETWORK) — a no-op, identical to
  // networkModeForPolicy, in every other configuration (docs/phase6 §5).
  val networkMode = CloudAgents.NetworkPolicy.networkModeForPolicyWithCallbacks(
    policy,
    CloudAgents.NetworkPolicy.callbacksFeatureEnabled()
  )
  // Explicit DNS servers for the 'full' policy's dedicated-network
  // container (empty for 'restricted'/'none' — see runnerDnsServers' doc
  // comment). createContainerWithNetworkAndDns with an empty dns list is
  // byte-identical to createContainerWithNetwork, so this always calls the
  // Dns-aware constructor rather than branching on whether dnsServers is
  // empty.
  val dnsServers = CloudAgents.NetworkPolicy.runnerDnsServers(policy)

  val image = CloudAgents.Harnesses.imageForHarness(harness)
  // Credentials are in `envs` by now: check again, as late as possible, so a freeze
  // that landed while they were being gathered stops the container being created.
  val refusedBeforeCreate = CloudAgents.PgStore.Freezes.startRefusal(sessionId, routeScope)
  if refusedBeforeCreate.length > 0 {
    return Err(error = refusedBeforeCreate)
  }
  // Record what this run receives BEFORE the container exists: a run whose grant cannot
  // be recorded is not started, so no credential is delivered without a record.
  // An unreadable run number refuses the run (fail closed); a session not marked RUNNING
  // (e.g. an observer pass) is recorded as run -1 rather than as a number it is not.
  val grantRunSeq = match CloudAgents.PgStore.Sessions.currentRunSeq(sessionId, routeScope) {
    case Ok(Some(n)) -> n
    case Ok(None) -> -1
    case Err(e) -> return Err(error = "could not determine the run's number, so its credential grant was not recorded and the run was not started: " + CloudAgents.Db.dbErrorMessage(e))
  }
  // Name this run to the egress proxy (CloudAgents.EgressAuth), so its destinations are attributable.
  val issuedAt = CloudAgents.Repository.nowMillisLong() / 1000i64
  match CloudAgents.EgressAuth.credentialEnvs(
    envs, CloudAgents.EgressAuth.configuredSecret(), CloudAgents.NetworkPolicy.proxyUrlForPolicy(policy), sessionId,
    grantRunSeq, issuedAt,
  ) {
    case Ok(withRun) -> envs = withRun
    case Err(msg) -> return Err(error = msg)
  }
  match recordEgressCredential(routeScope, harness, sessionId, grantRunSeq, CloudAgents.NetworkPolicy.proxyUrlForPolicy(policy), issuedAt) {
    case Ok(_) -> ()
    case Err(msg) -> return Err(error = msg)
  }
  // Remember the run, so what it connected to is reported however it ends (CloudAgents.EgressReports).
  if grantRunSeq >= 0 and CloudAgents.EgressReports.destination() != None {
    val effective = CloudAgents.NetworkPolicy.effectivePolicy(policy)
    val otherPaths = orgPlan.applies or registryProxied or
      Std.Environment.getVarOrDefault("CLOUD_AGENTS_EGRESS_NO_PROXY", "").length > 0
    match CloudAgents.PgStore.Egress.recordRunStart(
      routeScope,
      CloudAgents.EgressReport.ReportRun(
        sessionId = sessionId, runSeq = grantRunSeq, harness = harness, repoUrl = CloudAgents.EgressReport.withoutSecrets(repoUrl), policy = effective,
        otherPaths = otherPaths, startedAt = "",
      ),
    ) {
      case Ok(_) -> ()
      case Err(e) -> return Err(error = "the run could not be recorded for egress reporting, so it was not started: " + CloudAgents.Db.dbErrorMessage(e))
    }
  }
  if orgPlan.applies {
    // Mint the per-run proxy token, then record the grant (model_source = org_proxy), in that order; a grant that cannot
    // be recorded revokes the token again and the run is not started. The token reaches the container only here, and
    // `withModelProxy` removes every model key variable before it adds the proxy's (docs/org-model-credentials.md 2.11.4).
    match CloudAgents.OrgProxyStart.mintAndRecord(
      orgPlan, routeScope.tenantId, sessionId, grantRunSeq, userId, harness, credMode, deliveredNames, repoCredential
    ) {
      case Ok(runToken) -> {
        envs = CloudAgents.OrgModelSelection.withModelProxy(envs, harness, orgPlan.baseUrl, runToken)
      }
      case Err(msg) -> return Err(error = msg)
    }
  } else {
    match CloudAgents.RunnerBroker.recordRunGrant(
      sessionId, grantRunSeq, routeScope.tenantId, userId, harness, credMode, deliveredNames, repoCredential
    ) {
      case Ok(_) -> ()
      case Err(msg) -> return Err(error = msg)
    }
  }
  // How this run is started, for its provenance (testamur#375). Read from the final environment, so it matches
  // what the container gets. Not a control: a failure only leaves those facts unknown.
  if not isObserver {
    recordRunPosture(
      sessionId, grantRunSeq, routeScope.tenantId,
      CloudAgents.RunPosture.recordedNetwork(CloudAgents.NetworkPolicy.effectivePolicy(policy), networkMode),
      CloudAgents.RunPosture.oversightMode(harness, envs)
    )
  }
  val createRes = await createContainerWithNetworkAndDns(client, image, envs, binds, networkMode, dnsServers)
  match createRes {
    case Ok(id) -> Ok(value = id.toString())
    case Err(e) -> {
      // Previously silent server-side (only the caller's SSE error frame
      // carried any detail, and even that was just e.message verbatim) —
      // a missing runner image ("no such image") is the single most common
      // cause (Coolify deploys don't build these automatically; see
      // deploy/COOLIFY.md), so name which image was being created in both
      // the log line and the returned message rather than making an
      // operator guess or reproduce from the frontend to find out.
      //
      // e.message is a generic caller-supplied literal ("Create container
      // failed") — lyric-docker's sendAndReadBody always fills e.details
      // with the raw Docker daemon HTTP response body on failure, which is
      // where the actually-useful text lives (e.g. `{"message":"No such
      // image: opencode:base"}`). CloudAgents.DockerPolicy.formatDockerError
      // appends it whenever non-empty instead of making the operator guess
      // or reproduce from the frontend to find out.
      val fullError = CloudAgents.DockerPolicy.formatDockerError(e.message, e.details)
      println("WARNING: container creation failed for session " + sessionId + " (image " + image + "): " + fullError)
      // A proxy token minted for a run whose container never existed is ended at once (reason start_failed).
      if orgPlan.applies {
        CloudAgents.OrgProxyStart.revokeRun(routeScope.tenantId, sessionId, grantRunSeq)
      }
      return Err(error = "Docker API error creating container from image '" + image + "': " + fullError)
    }
  }
}

// Lyric.Docker 0.7+ takes a validated, opaque `ContainerId` rather than a raw
// string. This project keeps container ids as strings (the sessions table,
// ResultCell), so each wrapper below validates at the Docker boundary: an id
// read back from the database that is not a Docker id or name is rejected
// here, before any request is built from it.
/// `raw` as a `ContainerId`, or a caller-facing error naming the bad value.
func dockerContainerId(raw: in String): Result[ContainerId, String] {
  match ContainerId.tryFrom(raw) {
    case Ok(id) -> Ok(value = id)
    case Err(e) -> Err(error = e.message + ": '" + raw + "'")
  }
}

/// Docker's own default stop grace period (the `/stop` endpoint's `t`
/// parameter, seconds): SIGTERM, then SIGKILL after this long. The
/// pre-0.7 `stopContainer` sent no `t`, so Docker applied this default.
val stopGraceSec: Int = 10

/// Start the created runner container.
pub async func startRunnerContainer(client: in DockerClient, containerId: in String): Result[Unit, String] {
  val cid = dockerContainerId(containerId)?
  val startRes = await startContainer(client, cid)
  match startRes {
    case Ok(_) -> Ok(value = ())
    case Err(e) -> {
      println("WARNING: failed to start container " + containerId + ": " + e.message)
      return Err(error = "Failed to start container: " + e.message)
    }
  }
}

/// Stop the running container.
pub async func stopRunnerContainer(client: in DockerClient, containerId: in String): Result[Unit, String] {
  return await stopRunnerContainerWithGrace(client, containerId, stopGraceSec)
}

/// Stop the running container, giving it `graceSec` seconds between SIGTERM and SIGKILL.
pub async func stopRunnerContainerWithGrace(
  client: in DockerClient, containerId: in String, graceSec: in Int
): Result[Unit, String] {
  val cid = dockerContainerId(containerId)?
  val stopRes = await stopContainer(client, cid, graceSec)
  match stopRes {
    case Ok(_) -> Ok(value = ())
    case Err(e) -> {
      println("WARNING: failed to stop container " + containerId + ": " + e.message)
      return Err(error = "Failed to stop container: " + e.message + CloudAgents.DockerPolicy.unlabelledContainerHint(e.statusCode))
    }
  }
}

// 30-minute hard cap on a run's total wall-clock time (matches the old
// runSessionMessage), in milliseconds. Shared between waitForContainer's retry
// deadline and the run-timeout checks of streamSessionMessage and
// runSessionMessageBlocking.
val runWallClockCapMs: Long = 1800000.toLong()

/// How often an open stream re-checks that the browser session it was opened under is
/// still live (ms): the longest a stream outlives a revocation or an expiry.
val sessionCheckIntervalMs = 15000

/// How often a running session checks whether a mid-run observer pass is due.
val observerCheckIntervalMs = 60000

// Pause between waitForContainer's /wait retry attempts (#556): retries
// previously fired back-to-back with no delay — bounded (20 attempts,
// 30-minute deadline) so not a correctness bug, but a struggling Docker
// daemon got hammered with immediate retries instead of a short breather. 1
// second is negligible against both the attempt cap and the wall-clock
// deadline, so it cannot meaningfully erode either bound.
val containerWaitRetryDelayMs = 1000

val maxContainerWaitAttempts = 20

/// Wait for a container's process to exit before reading its output.
///
/// Retries a `/wait` failure (bounded two independent ways — an attempt cap
/// and a 30-minute wall-clock deadline) instead of surfacing it immediately,
/// since a failure here could be the underlying `Std.Http.HttpClient`'s own
/// request timeout firing before the container actually finished rather
/// than a real Docker-reported error. See
/// `CloudAgents.DockerPolicy.shouldRetryContainerWait`'s doc comment for the
/// rationale (#56) for the retry decision (attempt cap OR wall-clock
/// deadline, whichever trips first) — this project cannot configure
/// `DockerClient`'s HTTP timeout directly, so retrying is the only available
/// mitigation.
///
/// The actual retry loop is `waitForContainerAttempt` below, recursive
/// rather than a `while` loop (#635). This just computes the wall-clock
/// deadline once and kicks off attempt 1.
pub async func waitForContainer(client: in DockerClient, containerId: in String): Result[Unit, String] {
  val deadlineMs = CloudAgents.Repository.nowMillisLong() + runWallClockCapMs
  return await waitForContainerAttempt(client, containerId, 1, deadlineMs)
}

/// One `/wait` attempt for `waitForContainer`, retrying itself by recursing
/// rather than looping (#635 — replaces a prior blocking `Thread.Sleep`
/// between attempts with a real `await Std.Task.delay`).
///
/// #6249-SAFE SHAPE: each retry attempt is a fresh recursive call, and
/// `attempt`/`deadlineTickMs` are carried as function PARAMETERS, never as a
/// `val`/`var` local read after the delay await. This matters because this
/// function body now has TWO different-callee awaits per attempt
/// (`waitContainer`, then `Std.Task.delay`) — exactly the shape
/// lyric-lang#6249 warned can silently lose a local's value, but which was
/// always safe for a function *parameter*. `e.message` (the one local bound
/// by the `match`) is only ever read BEFORE the delay await (to log/return
/// on the non-retry path), never after it, so it never crosses the hazard.
/// Proven both ways in a throwaway scratch project before this rewrite:
/// `Std.Task.delay` really pauses (measured elapsed time close to the
/// requested delay) and this exact recursive shape correctly threads
/// attempt state through 3 retries to a delayed success, and separately
/// through 3 exhausted retries to the final error, on the toolchain this
/// project builds with (0.6.2); the older, `val`-loses-value shape of
/// lyric-lang#6249 was also independently reconfirmed to still reproduce on
/// lyric 0.4.36 in that same scratch session. lyric-lang#6249 is now
/// CONFIRMED FIXED as of lyric 0.7.3 (verified directly via
/// `./scripts/repro-compiler-bug.sh` check 8; this project now pins 0.7.5,
/// which also has the fix) — `docs/lyric/
/// gotchas.md` no longer documents it for that reason — but this function
/// keeps the parameter-carrying-recursion shape anyway rather than reverting
/// to a plain loop: it costs nothing, and staying structurally #6249-safe
/// means this code doesn't regress if a future toolchain change ever moves
/// the pin backward.
async func waitForContainerAttempt(
  client: in DockerClient, containerId: in String, attempt: in Int, deadlineMs: in Long
): Result[Unit, String] {
  val cid = match dockerContainerId(containerId) {
    case Ok(id) -> id
    case Err(msg) -> {
      println("WARNING: failed to wait for container: " + msg)
      return Err(error = "Failed to wait for container: " + msg)
    }
  }
  // Each attempt's client-side timeout is the time left before the run's
  // wall-clock deadline, so a single `/wait` can't outlive the cap.
  match await waitContainer(client, cid, CloudAgents.RunnerEnv.waitTimeoutSec(deadlineMs, CloudAgents.Repository.nowMillisLong())) {
    case Ok(_) -> {
      return Ok(value = ())
    }
    case Err(e) -> {
      val retry = CloudAgents.DockerPolicy.shouldRetryContainerWait(
        attempt,
        maxContainerWaitAttempts,
        CloudAgents.Repository.nowMillisLong(),
        deadlineMs
      )
      if not retry {
        println("WARNING: failed to wait for container " + containerId + ": " + e.message)
        return Err(error = "Failed to wait for container: " + e.message)
      }
      // Brief, non-blocking pause before the next attempt (#556, #635) —
      // see containerWaitRetryDelayMs's doc comment above. Nothing bound in
      // this frame is read after this await; the recursive call below reads
      // only its own fresh parameters.
      await Std.Task.delay(containerWaitRetryDelayMs)
      return await waitForContainerAttempt(client, containerId, attempt + 1, deadlineMs)
    }
  }
}

/// Delete the container.
/// Remove a container. One that no longer exists (Docker 404) counts as
/// removed: every caller wants it gone, and after a Docker or host restart it
/// already is. Without this a stranded run's sweep could never free its
/// session (#1210).
pub async func deleteRunnerContainer(client: in DockerClient, containerId: in String): Result[Unit, String] {
  val cid = dockerContainerId(containerId)?
  val deleteRes = await removeContainer(client, cid)
  match deleteRes {
    case Ok(_) -> Ok(value = ())
    case Err(e) -> {
      if CloudAgents.DockerPolicy.containerAlreadyGone(e.statusCode) {
        Ok(value = ())
      } else {
        Err(error = "Failed to delete container: " + e.message + CloudAgents.DockerPolicy.unlabelledContainerHint(e.statusCode))
      }
    }
  }
}

/// Best-effort teardown of an ephemeral runner container: remove it and clear
/// the session's stored container id. A delete failure is logged (not fatal)
/// rather than silently dropped (#42) — the run's own outcome is decided by the
/// caller. Factored out of the three identical cleanup sites below (#322).
/// `userId` is explicit for the same worker-thread reason as
/// createRunnerContainer.
async func cleanupRunnerContainer(
  client: in DockerClient,
  containerId: in String,
  sessionId: in String,
  userId: in String,
): Unit {
  match await deleteRunnerContainer(client, containerId) {
    case Ok(_) -> ()
    case Err(e) -> println("WARNING: failed to remove container " + containerId + ": " + e)
  }
  val _ = CloudAgents.SessionStore.clearSessionContainerIfMatchesFor(
    sessionId,
    runScope(sessionId, userId),
    containerId
  )
}

// A credential that cannot be recorded could never be revoked, so the container is not started.
func recordEgressCredential(
  sc: in CloudAgents.Pg.TenantScope, harness: in String, sessionId: in String, runSeq: in Int, proxyUrl: in String,
  issuedAt: in Long,
): Result[Unit, String] {
  return match CloudAgents.EgressAuth.issuedRef(CloudAgents.EgressAuth.configuredSecret(), proxyUrl, sessionId, runSeq, issuedAt) {
    case None -> Ok(())
    case Some(ref) -> match CloudAgents.PgStore.Egress.recordCredential(
      sc, ref, harness, sessionId, runSeq, CloudAgents.EgressAuth.lifetimeSeconds
    ) {
      case Ok(_) -> Ok(())
      case Err(e) -> Err("the run's egress credential could not be recorded, so it was not started: " + CloudAgents.Db.dbErrorMessage(e))
    }
  }
}

/// Retrieve output logs of the runner container.
pub async func getRunnerLogs(client: in DockerClient, containerId: in String): Result[String, String] {
  val cid = dockerContainerId(containerId)?
  val logsRes = await getContainerLogs(client, cid)
  match logsRes {
    case Ok(logs) -> Ok(value = logs)
    case Err(e) -> Err(error = "Failed to retrieve logs: " + e.message)
  }
}

/// Read a running (or just-finished) container's logs-so-far synchronously,
/// without waiting for it to exit. Docker's logs endpoint returns the current
/// buffered output immediately, so this is safe to poll while a run is in
/// flight to drive incremental output. Returns "" (not an error) if the logs
/// cannot be fetched — a transient fetch failure during polling should not
/// surface as a hard error to the client.
pub func partialContainerLogs(containerId: in String): String {
  val cell = ResultCell(isSuccess = false, output = "", error = "")
  val t = taskRun({ -> partialContainerLogsAsync(containerId, cell) })
  // Cap the block at the client's ~1.5s poll interval, not 10s (#227): partial
  // log fetches are normally sub-second, and a longer block lets requests pile
  // up faster than they drain once Lyric.Web dispatches them concurrently. A
  // fetch that doesn't finish in time returns "" — partial logs are best-effort
  // and the next poll retries.
  val completed = taskWaitMs(t, 1500)
  if not completed {
    return ""
  }
  if cell.isSuccess {
    return cell.output
  }
  return ""
}

async func partialContainerLogsAsync(containerId: in String, cell: in ResultCell): Unit {
  // A standalone poll (called repeatedly on a timer while a run is in
  // flight), not part of one sequential lifecycle chain, so it creates its
  // own client rather than sharing one threaded through runSessionMessageAsync.
  val client = dockerClient()
  val logsResult = await getRunnerLogs(client, containerId)
  match logsResult {
    case Ok(logs) -> {
      cell.isSuccess = true
      cell.output = logs
    }
    case Err(_) -> {
      cell.isSuccess = false
    }
  }
}

/// The scope a session's run acts in: the tenant and owner recorded on its route
/// (an organisation session lives in the organisation's tenant, where a personal
/// scope matches no row). Everything on the run path that reads or writes the
/// session's own state (container id, heartbeat, callback token, event cursors) uses
/// this; a lookup failure falls back to the owner's personal scope, which is only
/// right for a personal session, so the failure is logged. The profile and credential
/// reads in `createRunnerContainer` still use the personal scope (a pre-existing
/// limitation, docs/kill-switch.md).
pub func runScope(sessionId: in String, userId: in String): CloudAgents.Pg.TenantScope {
  return match CloudAgents.SessionStore.sessionRouteScope(sessionId) {
    case Ok(Some(sc)) -> sc
    case Ok(None) -> CloudAgents.Pg.personalScope(userId)
    case Err(e) -> {
      println("WARNING: could not resolve the scope of session " + sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
      CloudAgents.Pg.personalScope(userId)
    }
  }
}

/// Write the session's container id and read it back: true only when the stored id
/// is `containerId`. The scope is the session's own (`runScope`), so an organisation
/// session's row is found.
func containerIdRecorded(sessionId: in String, userId: in String, containerId: in String): Bool {
  val sc = runScope(sessionId, userId)
  match CloudAgents.SessionStore.updateSessionContainerFor(sessionId, sc, containerId) {
    case Ok(_) -> ()
    case Err(e) -> {
      println("WARNING: could not store the container id of session " + sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
      return false
    }
  }
  return match CloudAgents.SessionStore.getSession(sessionId, sc) {
    case Ok(Some(found)) -> found.containerId == containerId
    case _ -> false
  }
}

/// Renew the heartbeat of a run this instance drives
/// (docs/phase11-postgres-tenancy.md §5.3a). Best-effort: a failed write is
/// logged; a run that misses heartbeats for
/// `CloudAgents.SessionStore.strandedRunAfterMs` is freed by the maintenance
/// sweep.
func renewRunHeartbeat(sessionId: in String, userId: in String): Unit {
  match CloudAgents.SessionStore.heartbeatRun(sessionId, runScope(sessionId, userId)) {
    case Ok(_) -> ()
    case Err(e) -> println(
      "WARNING: run heartbeat failed for session " + sessionId + ": " + CloudAgents.Db.dbErrorMessage(e)
    )
  }
}

/// The session's current container id ("" when unknown / not owned by the
/// caller). Owner-scoped via getSession; runs on the request thread where the
/// identity is stamped, matching getRunOutputFrom.
// The container id as the run's own scope sees it: a job or observer run's
// request identity is the owner's personal tenant, where an organisation
// session has no row.
func sessionContainerIdIn(sessionId: in String, sc: in CloudAgents.Pg.TenantScope): String {
  return match CloudAgents.SessionStore.getSession(sessionId, sc) {
    case Ok(Some(s)) -> s.containerId
    case Ok(None) -> ""
    case Err(_) -> ""
  }
}

// How many times a rule's cancel is tried before giving up.
val maxCancelAttempts = 3

func sessionContainerId(sessionId: in String): String {
  return match CloudAgents.SessionStore.getSession(sessionId, CloudAgents.Auth.requestScope()) {
    case Ok(Some(s)) -> s.containerId
    case Ok(None) -> ""
    case Err(_) -> ""
  }
}

/// Run a session message and stream the container's output to `w` as SSE
/// `data:` frames while it runs, returning the full captured logs on success
/// (for transcript persistence) or an error. `userId` must be the request's
/// authenticated identity, captured on the request thread.
///
/// The run itself is driven by the unchanged `runSessionMessageAsync`
/// (create → start → wait → logs → cleanup); this wrapper only OBSERVES that
/// task's container, polling its logs-so-far on a short interval and writing
/// just the new bytes. `taskWaitMs` on the run task doubles as the poll timer
/// AND the completion signal. A bug in this loop can't corrupt the run or the
/// persisted transcript — worst case the live view is imperfect and the client
/// reloads the transcript. On a client disconnect (writeChunk `Err`) the
func captureCheckpointsEnabled(): Bool {
  // Best-effort end-of-run provenance emission (Testamur ADR-0016;
  // docs/capture-checkpoint.md §8). After a SUCCESSFUL run, capture the workspace
  // `git diff HEAD` via the existing inspect container, build the runner's
  // invocation context, and emit the Testamur checkpoint-format objects from the
  // raw NDJSON (`cell.output`) threaded with the diff. Logs a structured summary;
  // the objects' real destination is the platform graph — that cross-repo handoff
  // stays deferred, so for now they are logged, never persisted.
  //
  // OPT-IN (#1020): gated behind the `CLOUDAGENTS_CAPTURE_CHECKPOINTS` env flag,
  // OFF by default. Until the graph handoff makes the emitted objects useful (today
  // `treeHash` is `None`, so no terminal checkpoint is produced and the objects are
  // only logged), the emission would add a synchronous second inspect-container
  // round trip (`runInspectContainer`, up to `inspectWallClockCapMs`) to the hot
  // path of EVERY successful run — a real latency cost for a currently-inert result.
  // So with the flag unset this returns immediately (zero added cost); operators
  // running provenance capture set the flag to opt in. `enabled` values: "1"/"true".
  //
  // NEVER fails the run: an inspect/diff-capture or mapping failure is logged and
  // swallowed. This helper is a plain sync func (no new `await`), so it is not
  // exposed to the lyric-lang#6249 await-value-loss trap; keep it out of
  // `runSessionMessageAsync`. Not directly unit-testable (its `CloudAgents.Docker`/
  // `CloudAgents.Workspace` reach makes it unreachable from a @test_module); the pure
  // logic it delegates to (`emitFromRunnerCapture`) IS unit-tested on real fixtures.
  val v = Std.Environment.getVarOrDefault("CLOUDAGENTS_CAPTURE_CHECKPOINTS", "")
  return v == "1" or v == "true"
}

/// Best-effort end-of-run write-back of a Claude login the CLI refreshed on the
/// home volume (docs/credentials.md "Refreshable Claude login"). Only for users
/// who opted in by storing `CLAUDE_CREDENTIALS_JSON`, so every other run pays
/// nothing. A short-lived, network-less helper container (the inspect
/// container's "claude-login" mode) reads `.credentials.json` from the home
/// volume read-only; the store then writes it to the vault only if it is newer
/// than the stored copy (compare-and-swap, so concurrent runs and hosts cannot
/// lose an update). The credentials are never logged. Failures are logged and
/// swallowed, never fail the run. A plain sync func (no `await`), so it is not
/// exposed to the lyric-lang#6249 await-value-loss trap.
func writeBackClaudeLogin(sessionId: in String, harness: in String, userId: in String): Unit {
  if harness != "" and harness != "claude" {
    return ()
  }
  val owner = CloudAgents.Scope.userScope(userId)
  val opted = match CloudAgents.Repository.credentialNameExists(owner, "CLAUDE_CREDENTIALS_JSON") {
    case Ok(b) -> b
    case Err(_) -> false
  }
  if not opted {
    return ()
  }
  match runInspectContainer(sessionId, harness, userId, "claude-login", "") {
    case Ok(logs) -> {
      val outcome = CloudAgents.Workspace.parseInspectLog(logs)
      if outcome.ok and outcome.sections.length.toInt() >= 1 {
        val fresh = outcome.sections[0].trim()
        if fresh.length > 0 {
          match CloudAgents.Repository.refreshClaudeLogin(owner, fresh) {
            case Ok(changed) -> {
              if changed {
                println("NOTE: wrote a refreshed Claude login back to the vault (session " + sessionId + ")")
              }
            }
            case Err(e) -> println(
              "WARNING: could not write the refreshed Claude login back to the vault: " +
                CloudAgents.Repository.credentialErrorMessage(e)
            )
          }
        }
      }
    }
    case Err(_) -> ()
  }
}

/// Queue the end-of-run push of a hand-off session's branch and its draft pull request
/// (docs/rangefinder-handoff.md decision 1, docs/runner-credentials.md "Hand-off runs", "The push is
/// queued"). Called after a SUCCESSFUL run only, and only does anything for a session owned by an `rf_`
/// token's synthetic owner. It writes one queue row for the run and returns: the push itself (token, grant
/// row, container, pull request) is made later by `POST /api/maintenance/drain-handoff-push`
/// (`CloudAgents.HandoffPushDocker`), so a slow GitHub or a hung push container no longer holds the run's
/// result back. The agent's own token is read-only (createRunnerContainer), so the queue is the only way
/// the branch is pushed. It never fails the run. A plain sync func (no `await`, so #6249-safe).
func queueHandoffPush(
  repoUrl: in String,
  branch: in String,
  sessionId: in String,
  harness: in String,
  profileId: in String,
  userId: in String,
): Unit {
  if not CloudAgents.Handoff.isHandoffUserId(userId) {
    return ()
  }
  val sc = match CloudAgents.SessionStore.sessionRouteScope(sessionId) {
    case Ok(Some(v)) -> v
    case Ok(None) -> {
      println("WARNING: hand-off push not queued: no route for session " + sessionId)
      return ()
    }
    case Err(e) -> {
      println("WARNING: hand-off push not queued for session " + sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
      return ()
    }
  }
  CloudAgents.HandoffPushDrain.enqueueRun(sc, sessionId, repoUrl, branch, harness, profileId)
}

func recordRunPosture(sessionId: in String, runSeq: in Int, tenantId: in String, network: in String, mode: in String): Unit {
  match CloudAgents.PgStore.RunPostures.record(sessionId, runSeq, tenantId, network, mode) {
    case Ok(_) -> ()
    case Err(e) -> println(
      "WARNING: could not record how the run of session " + sessionId + " was started: " + CloudAgents.Db.dbErrorMessage(e)
    )
  }
}

// The finished run's `run` object, or None (no attestation of run facts) when they cannot be read.
// `runSeq` is this run's own number, read while it was in progress (-1 if it could not be), so a
// later run of the session can never lend this checkpoint its posture.
func runObjectFor(
  sessionId: in String, harness: in String, userId: in String, runSeq: in Int, toolUses: in Int
): Option[JsonValue] {
  if runSeq < 0 {
    return None
  }
  val sc = runScope(sessionId, userId)
  return match CloudAgents.PgStore.RunPostures.factsFor(sessionId, runSeq, sc, if harness == "" { "claude" } else { harness }) {
    case Ok(facts) -> Some(value = CloudAgents.RunPosture.runObject(facts, toolUses))
    case Err(e) -> {
      println("WARNING: could not read the run facts of session " + sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
      None
    }
  }
}

func emitRunnerCheckpoint(
  sessionId: in String,
  harness: in String,
  userId: in String,
  model: in String,
  prompt: in String,
  rawNdjson: in String,
  runSeq: in Int,
): Unit {
  // Opt-in only (#1020): no cost on the hot path unless provenance capture is on.
  if not captureCheckpointsEnabled() {
    return ()
  }
  var diffText = ""
  var treeHash = ""
  match runInspectContainer(sessionId, harness, userId, "diff", "") {
    case Ok(logs) -> {
      val outcome = CloudAgents.Workspace.parseInspectLog(logs)
      // Section 2 is the raw unified `git diff HEAD` (same as getWorkspaceDiffHandler).
      if outcome.ok and outcome.sections.length.toInt() >= 3 {
        diffText = outcome.sections[2]
      }
      // Section 3 (M1.2, docs/capture-runtime-handoff.md §4) is the workspace tree
      // hash from the inspect `diff` mode: the committed tree (`git rev-parse
      // HEAD^{tree}`), or — when the workspace has no HEAD yet (a fresh repo before
      // its first commit) — a throwaway-index working-tree `git write-tree` fallback
      // so a terminal checkpoint still lands (dogfood F3). Empty only if even that
      // fallback fails; then the mapping stops at steps (no terminal checkpoint).
      if outcome.ok and outcome.sections.length.toInt() >= 4 {
        treeHash = outcome.sections[3].trim()
      }
    }
    case Err(_) -> ()
  }
  var tree: Option[String] = None
  if treeHash != "" {
    tree = Some(value = treeHash)
  }
  // Principal is the AGENT (#1019): id carries the `agent:` convention the mapper
  // relies on, display is the harness name; the model is its own separate arg.
  // Passing Some(tree) (M1.2) makes the vendored mapper emit a terminal checkpoint.
  val ctx = runnerContext(
    "agent:" + harness,
    harness,
    "/workspace",
    CloudAgents.Repository.nowRfc3339Utc(),
    prompt,
    model,
    "auto",
    tree
  )
  match emitFromRunnerCapture(rawNdjson, diffText, ctx) {
    case Ok(mapping) -> {
      var cpid = "(steps-only)"
      match mapping.checkpointId {
        case Some(c) -> {
          cpid = c
        }
        case None -> ()
      }
      println(
        "checkpoint: session=" + sessionId + " objects=" + toString(mapping.objects.count) + " mapped=" +
          toString(mapping.mappedEvents) +
          " notes=" +
          toString(mapping.noteEvents) +
          " checkpoint=" +
          cpid
      )
      // Durable runtime graph handoff (docs/capture-ingest-outbox.md, superseding
      // the at-most-once fire-and-forget POST docs/capture-runtime-handoff.md §5
      // originally shipped): serialize the emitted objects, then hand the body to
      // the durable outbox (CloudAgents.GraphIngestDrain), which enqueues it
      // BEFORE attempting one immediate delivery — so a delivery failure leaves a
      // row for POST /api/maintenance/drain-graph-ingest to retry with backoff,
      // instead of silently dropping the session's provenance. Still best-effort
      // (every failure logged and swallowed, never fails the run) and synchronous
      // (no new `await`, so #6249-safe). Serialize is inlined here (not a typed
      // helper) so docker_manager needn't name the vendored `StreamJsonMapping`/
      // `ProvenanceObject` types — `mapping` is accessed structurally, and
      // `objectsToIngestJson` (CloudAgents.CheckpointBridge) takes/returns
      // already-in-scope shapes. Env var reads (URL/token) and the "no
      // destination configured" no-op live inside
      // CloudAgents.GraphIngestDrain.enqueueAndAttemptDelivery — see its doc
      // comment — so this call site no longer duplicates that logic.
      // The reported `run` facts (testamur#375) go with a checkpoint only: there is nothing to attest without one.
      val runFacts = match mapping.checkpointId {
        case Some(_) -> runObjectFor(sessionId, harness, userId, runSeq, CloudAgents.RunPosture.toolUseCount(mapping.objects))
        case None -> None
      }
      match objectsToIngestJsonWithRun(mapping.objects, runFacts) {
        case Err(se) -> println(
          "WARNING: checkpoint serialize failed for session " + sessionId + ": " + bridgeErrorMessage(se)
        )
        case Ok(body) -> CloudAgents.GraphIngestDrain.enqueueAndAttemptDelivery(
          sessionId,
          body,
          runScope(sessionId, userId)
        )
      }
    }
    case Err(e) -> println(
      "WARNING: checkpoint emission failed for session " + sessionId + ": " + bridgeErrorMessage(e)
    )
  }
}

/// Record what redaction replaced in the lines just consumed (docs/capture-redaction.md §4): one
/// `secret_detected` event for the whole batch, naming the session, the event range and the kinds
/// with counts, never a value. Called when the batch is consumed (it is not re-parsed after that),
/// whether or not persisting the events worked, so a retried write cannot record it twice and a
/// failed one does not hide that a credential was present. Best-effort; returns the new count.
func recordCaptureSignals(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, detections: in slice[CloudAgents.Capture.Detection], recorded: in Int
): Int {
  if detections.length.toInt() == 0 {
    return recorded
  }
  val decision = CloudAgents.Capture.signalDecision(recorded)
  if decision != "record" {
    if decision == "warn" {
      println("WARNING: session " + sessionId + " keeps producing secret detections; further ones in this run are not recorded individually")
    }
    return recorded + 1
  }
  val target = CloudAgents.Capture.detectionTarget(sessionId, detections)
  val _ = CloudAgents.SecurityEvents.recordWithMechanism(
    sc.tenantId, sc.userId, CloudAgents.Audit.ActSecretDetected, CloudAgents.Audit.sanitize(target, 400),
    CloudAgents.Audit.OutSuccess, CloudAgents.Audit.RsNone, CloudAgents.Audit.MechNone
  )
  return recorded + 1
}

/// container is terminated so the run doesn't continue into the void.
pub func streamSessionMessage(
  repoUrl: in String,
  branch: in String,
  prompt: in String,
  sessionId: in String,
  harness: in String,
  model: in String,
  nativeSessionId: in String,
  profileId: in String,
  userId: in String,
  extraRepos: in String,
  attachmentsHostDir: in String,
  w: in Web.ResponseWriter,
): Result[String, String] {
  val cell = ResultCell(isSuccess = false, output = "", error = "")
  // Resolved once: the poll loop below reads this session's state every second.
  val pollScope = runScope(sessionId, userId)
  // The work since the run was claimed (attachments, run record) happened
  // outside any poll loop; start this one with a fresh heartbeat (#1194).
  renewRunHeartbeat(sessionId, userId)
  val t = taskRun(
    { ->
      runSessionMessageAsync(
        repoUrl,
        branch,
        prompt,
        sessionId,
        harness,
        model,
        nativeSessionId,
        profileId,
        userId,
        extraRepos,
        attachmentsHostDir,
        cell
      )
    }
  )
  val startMs = CloudAgents.Repository.nowMillisLong()
  // Give up on the client only after several CONSECUTIVE failed writes, not the
  // first (#491): a single writeChunk Err can be a transient proxy/network blip,
  // and terminating on it would discard an in-progress run the old buffered
  // handler would have survived. On a failure we keep the offset put so the same
  // delta is retried next tick; a genuinely-gone client fails every retry and is
  // concluded gone within a few seconds.
  val maxConsecutiveWriteFailures = 3
  var writeFailures = 0
  // `secret_detected` events recorded for this run (docs/capture-redaction.md §4): capped.
  var secretSignals = 0
  // Session ledger observer (docs/session-ledger.md §10): about once a minute,
  // ask whether this run is due a mid-run observer pass. The start time
  // travels as text.
  val runStartedAt = toString(startMs)
  var observerCheckMs = 0
  var heartbeatMs = 0
  // Adaptive poll cadence (#495): poll responsively while output is flowing,
  // but back off toward maxPollMs during quiet stretches so a long, idle run
  // doesn't refetch the whole container log every second (each tick opens a
  // fresh Docker client + refetches the full log), matching the frontend's own
  // 1.5s->6s backoff. Reset to minPollMs the moment new output appears.
  val minPollMs = 1000
  val maxPollMs = 5000
  var pollMs = minPollMs
  var offset = 0
  // The runner now emits `--output-format stream-json` NDJSON, so each tick's
  // log delta is parsed into CaptureEvents (persisted for provenance) and the
  // visible assistant text is reconstructed for the PWA — see
  // CloudAgents.Capture.Render.renderLogDelta. `nextSeq`/`lastHash` carry the
  // capture hash chain across ticks; `offset` advances only past COMPLETE NDJSON
  // lines (a partial trailing line is re-read next tick).
  //
  // Seeded from the session's own stored cursor, NOT restarted at (0, ""):
  // this container's log starts at byte 0, but `session_events` accumulates
  // across every run for this session. A session's first run has no stored
  // events yet, so latestSessionEventCursor correctly returns (0, "") — the
  // fresh-chain start this used to hardcode. Every LATER run must resume from
  // where the previous run's capture left off, or its seq-0.. events collide
  // with what's already stored and CloudAgents.Repository.appendSessionEvents'
  // tamper-evidence check (#965) rejects the whole batch, dropping that run's
  // capture provenance silently save for a WARNING.
  var nextSeq = 0.toLong()
  var lastHash = ""
  match CloudAgents.Repository.latestSessionEventCursor(sessionId, pollScope) {
    case Ok(cursor) -> {
      nextSeq = cursor.nextSeq
      lastHash = cursor.lastHash
    }
    // Best-effort: a lookup failure must never block the run. Falling back to
    // (0, "") reproduces the prior always-restart behavior for this one run
    // rather than blocking it, at the cost of the same collision this fix
    // targets — but it's a DB read failing, not the normal path, so worth a
    // WARNING (matches this file's other best-effort log lines).
    case Err(e) -> println(
      "WARNING: failed to resume capture hash-chain cursor for session " + sessionId + ": " +
        CloudAgents.Db.dbErrorMessage(e)
    )
  }
  // Behaviour rules over the run's own captured events (docs/sequence-detection.md).
  val detector = CloudAgents.Detect.Monitor.begin(sessionId, pollScope, harness, prompt, runStartedAt, profileId)
  // The run number a behaviour rule's cancel is aimed at, and the rule once it fired.
  val detectRunSeq = runSeqOf(sessionId, pollScope)
  var ruleCancel = ""
  var cancelAttempts = 0
  var finished = false
  var clientGone = false
  var timedOut = false
  // The browser session this stream was opened under (docs/browser-sessions.md), "" when
  // the request was authenticated some other way. It is re-checked while the stream is
  // open: a session revoked (logout, the operator, GitHub rejecting its token) or past
  // its absolute lifetime ends the stream, and the run is terminated exactly as for a
  // client that went away, within `sessionCheckIntervalMs` of the change.
  val streamIsWebSession = CloudAgents.Auth.currentMechanism() == CloudAgents.Audit.mechanismName(CloudAgents.Audit.MechWebSession)
  val streamSessionHash = CloudAgents.Auth.currentWebSessionHash()
  var sessionCheckMs = 0
  var sessionEnded = false
  // The container id is stored by the async task via updateSessionContainerFor
  // shortly after creation. Resolve it once and cache it — re-querying the DB
  // every ~400ms tick for the whole run is needless load (#483). getSession is
  // owner-scoped and runs on the request thread where the identity is stamped,
  // matching getRunOutputFrom.
  var containerId = ""
  // Phase 6 (docs/phase6-mcp-callbacks.md §5): when MCP callbacks are enabled,
  // this same poll loop also watches for new permission requests / user
  // questions / progress reports the container's MCP calls create mid-run,
  // and forwards each as its own SSE event. This is the only place in the
  // whole request lifecycle holding an open ResponseWriter for the session's
  // active stream — the callback HANDLERS themselves (CloudAgents.Callbacks)
  // run on a SEPARATE HTTP request from the container and have no writer to
  // push through directly. Cursors start at the run's own start time so a
  // request/question/progress report from a PRIOR run is never re-emitted.
  val callbacksOn = CloudAgents.NetworkPolicy.callbacksFeatureEnabled()
  var permissionCursor = toString(startMs)
  var questionCursor = toString(startMs)
  var lastProgressSummary = ""
  var lastProgressPercent = ""
  // Phase 6 §7 (docs/phase6-mcp-callbacks.md): same cursor pattern as
  // permission/question above, for the v2 tools' secret_request and
  // artifact_reported events.
  var secretCursor = toString(startMs)
  var artifactCursor = toString(startMs)
  // Phase 7 §5 (docs/phase7-autonomy.md): same cursor pattern, for the
  // notify tool's `notification` event.
  var notificationCursor = toString(startMs)
  // Same cursor pattern, for the todo panel's `todo_update` event (human
  // todo edits made from another tab or device while this run streams; the
  // agent reports through the session ledger instead, docs/session-ledger.md)
  // — keyed on todos.updated_at (migration
  // 0024) rather than created_at, since a status flip on an existing row is
  // exactly what the panel needs to hear about.
  var todoCursor = toString(startMs)
  // Poll on a ~1s cadence. taskWaitMs blocks up to that waiting for the run to
  // finish (true = the whole run completed), so the loop wakes on either a
  // timer tick or run completion. The interval is deliberately NOT tighter
  // (#489): each tick's partialContainerLogs blocks up to ~1.5s AND refetches
  // the WHOLE container log (Lyric.Docker's logs wrapper has no incremental
  // fetch), so a shorter interval just multiplies full-log refetches for a
  // long, chatty run without meaningfully improving perceived latency.
  while not finished and not clientGone and not timedOut and ruleCancel.length == 0 {
    // Capture the interval this tick actually waited on BEFORE pollMs is
    // mutated below (reset to minPollMs on fresh output, or backed off via
    // nextPollMs on a quiet tick) — the heartbeat accumulator at the bottom
    // of the loop must count the tick just waited, not the tick that's about
    // to happen next (#704).
    val ticked = pollMs
    finished = taskWaitMs(t, pollMs)
    if containerId.length == 0 {
      containerId = sessionContainerId(sessionId)
    }
    if containerId.length > 0 {
      // Parse the NDJSON log delta into CaptureEvents + the visible text to
      // stream. Only complete lines are consumed; a partial trailing line is
      // re-read next tick (renderLogDelta). Works uniformly across Claude,
      // Gemini, Codex, and OpenCode NDJSON streams.
      val rd = CloudAgents.Capture.Render.renderLogDelta(
        partialContainerLogs(containerId),
        offset,
        nextSeq,
        lastHash,
        false
      )
      // Persist newly-captured events (idempotent batch append — safe to re-run
      // on a write-failure retry). Best-effort: a persistence failure must never
      // break the live stream, the same posture as the callback events below.
      if rd.events.length.toInt() > 0 {
        CloudAgents.Detect.Monitor.observe(detector, rd.events)
        match CloudAgents.Repository.appendSessionEventsRedacted(sessionId, pollScope, rd.events, rd.detections) {
          case Ok(_) -> ()
          // Best-effort: a persistence failure must never break the live stream.
          // But log it (#976) — a silent failure here is an unretried GAP in the
          // audit hash chain, not just a dropped log line, so a real DB problem
          // on this path must not be invisible (matches this file's other
          // best-effort WARNING paths).
          case Err(e) -> println(
            "WARNING: failed to persist " + toString(rd.events.length.toInt()) +
              " capture event(s) for session " +
              sessionId +
              ": " +
              CloudAgents.Db.dbErrorMessage(e)
          )
        }
      }
      // Outside the events block, so a failed cancel is retried on quiet ticks too.
      val wanted = CloudAgents.Detect.Monitor.wantsCancel(detector)
      if not finished and wanted.length > 0 {
        cancelAttempts = cancelAttempts + 1
        if cancelForRule(sessionId, pollScope, detectRunSeq, containerId) {
          ruleCancel = wanted
          CloudAgents.Detect.Monitor.cancelDone(detector, true)
        } else if cancelAttempts >= maxCancelAttempts {
          CloudAgents.Detect.Monitor.cancelDone(detector, false)
        }
      }
      if rd.displayText.length > 0 {
        // Fresh visible output — stay responsive.
        pollMs = minPollMs
        match Web.writeChunk(w, CloudAgents.Streaming.toSseChunk(rd.displayText)) {
          case Ok(_) -> {
            // Only advance PAST complete lines actually delivered, so a failed
            // write re-parses+re-sends the same delta next tick rather than
            // losing it (#491); the re-parse is deterministic and the persist is
            // idempotent, so the retry is safe.
            offset = offset + rd.consumed
            nextSeq = rd.nextSeq
            lastHash = rd.lastHash
            writeFailures = 0
            secretSignals = recordCaptureSignals(sessionId, pollScope, rd.detections, secretSignals)
          }
          case Err(_) -> {
            writeFailures = writeFailures + 1
            if writeFailures >= maxConsecutiveWriteFailures {
              clientGone = true
            }
          }
        }
      } else {
        // No visible text this tick. If we DID consume events with no display
        // text (control/tool-only events), advance past them (they're persisted)
        // so they are not re-parsed; then fall through to the keepalive probe.
        if rd.consumed > 0 {
          offset = offset + rd.consumed
          nextSeq = rd.nextSeq
          lastHash = rd.lastHash
          secretSignals = recordCaptureSignals(sessionId, pollScope, rd.detections, secretSignals)
        }
        // Quiet tick — no visible output. Send a keepalive comment frame (#499):
        // the only way to learn the client has vanished is to attempt a write,
        // and visible writes happen solely when there IS text, so a client that
        // disconnects during a long silence (or a run of control-only events)
        // would go undetected until the next text chunk or the 30-minute cap. The
        // keepalive carries no data (the frontend parser skips it) but exercises
        // the connection — a gone client fails it and is concluded gone via the
        // same consecutive-failure counter as a real chunk.
        match Web.writeChunk(w, CloudAgents.Streaming.sseKeepalive()) {
          case Ok(_) -> {
            writeFailures = 0
          }
          case Err(_) -> {
            writeFailures = writeFailures + 1
            if writeFailures >= maxConsecutiveWriteFailures {
              clientGone = true
            }
          }
        }
        // Back off (doubling, capped) to spare the Docker daemon. The
        // doubling-and-cap math lives in a pure, unit-tested helper so the
        // backoff has coverage without Docker (#498).
        pollMs = CloudAgents.Streaming.nextPollMs(pollMs, maxPollMs)
      }
    }
    // Phase 6 (docs/phase6-mcp-callbacks.md §5): forward any permission
    // requests / user questions / progress reports the container's MCP calls
    // created since the last tick. Best-effort — a write or read failure here
    // must never affect the run's own success/failure or trip the
    // output-stream disconnect counter above, since these are supplementary
    // events on top of the primary output stream.
    if callbacksOn {
      match CloudAgents.Repository.permissionRequestsCreatedAfter(sessionId, pollScope, permissionCursor) {
        case Ok(reqs) -> {
          var ri = 0
          while ri < reqs.length {
            val pr = reqs[ri]
            match Web.writeChunk(w, CloudAgents.Streaming.ssePermissionRequest(pr.id, pr.toolName, pr.inputJson)) {
              case Ok(_) -> ()
              case Err(_) -> ()
            }
            permissionCursor = pr.createdAt
            ri = ri + 1
          }
        }
        case Err(_) -> ()
      }
      match CloudAgents.Repository.userQuestionsCreatedAfter(sessionId, pollScope, questionCursor) {
        case Ok(qs) -> {
          var qi = 0
          while qi < qs.length {
            val q = qs[qi]
            match Web.writeChunk(w, CloudAgents.Streaming.sseUserQuestion(q.id, q.question, q.optionsJson)) {
              case Ok(_) -> ()
              case Err(_) -> ()
            }
            questionCursor = q.createdAt
            qi = qi + 1
          }
        }
        case Err(_) -> ()
      }
      match CloudAgents.Repository.sessionProgress(sessionId, pollScope) {
        case Ok(p) -> {
          if p.summary.length > 0 and (p.summary != lastProgressSummary or p.percent != lastProgressPercent) {
            lastProgressSummary = p.summary
            lastProgressPercent = p.percent
            match Web.writeChunk(w, CloudAgents.Streaming.sseProgressUpdate(p.summary, p.percent)) {
              case Ok(_) -> ()
              case Err(_) -> ()
            }
          }
        }
        case Err(_) -> ()
      }
      // Phase 6 §7: v2 tools' secret_request / artifact_reported events,
      // same best-effort forwarding as permission/question/progress above.
      match CloudAgents.Repository.secretRequestsCreatedAfter(sessionId, pollScope, secretCursor) {
        case Ok(reqs) -> {
          var si = 0
          while si < reqs.length {
            val sr = reqs[si]
            match Web.writeChunk(w, CloudAgents.Streaming.sseSecretRequest(sr.id, sr.name, sr.reason)) {
              case Ok(_) -> ()
              case Err(_) -> ()
            }
            secretCursor = sr.createdAt
            si = si + 1
          }
        }
        case Err(_) -> ()
      }
      match CloudAgents.Repository.artifactsCreatedAfter(sessionId, pollScope, artifactCursor) {
        case Ok(arts) -> {
          var ai = 0
          while ai < arts.length {
            val art = arts[ai]
            match Web.writeChunk(w, CloudAgents.Streaming.sseArtifactReported(art.id, art.fileName, art.mimeType)) {
              case Ok(_) -> ()
              case Err(_) -> ()
            }
            artifactCursor = art.createdAt
            ai = ai + 1
          }
        }
        case Err(_) -> ()
      }
      // Phase 7 §5: notify tool's notification events, same best-effort
      // forwarding as the others above.
      match CloudAgents.Repository.notificationsCreatedAfter(sessionId, pollScope, notificationCursor) {
        case Ok(notes) -> {
          var ni = 0
          while ni < notes.length {
            val note = notes[ni]
            match Web.writeChunk(w, CloudAgents.Streaming.sseNotification(note.id, note.level, note.summary)) {
              case Ok(_) -> ()
              case Err(_) -> ()
            }
            notificationCursor = note.createdAt
            ni = ni + 1
          }
        }
        case Err(_) -> ()
      }
      // Todo panel: forward todos created/status-changed since the last tick
      // (human edits from another tab or device), same best-effort
      // forwarding as the others above, cursored on updated_at. Like every
      // strictly-greater cursor in this loop, an update landing in the SAME
      // millisecond as the cursor after its read can be skipped (#803) —
      // benign here by design: the frame only triggers a panel reload, and
      // the panel's own polling (its reattach/other-tab fallback) picks up
      // anything a dropped frame missed within one poll interval.
      match CloudAgents.Repository.todosUpdatedAfter(sessionId, pollScope, todoCursor) {
        case Ok(tds) -> {
          var ti = 0
          while ti < tds.length {
            val td = tds[ti]
            match Web.writeChunk(w, CloudAgents.Streaming.sseTodoUpdate(td.id, td.status, td.note)) {
              case Ok(_) -> ()
              case Err(_) -> ()
            }
            todoCursor = td.updatedAt
            ti = ti + 1
          }
        }
        case Err(_) -> ()
      }
    }
    // Hard cap the whole run (#481): a hung container with a still-connected
    // client would otherwise hold the session's RUNNING claim forever. The
    // boundary condition is pinned by a direct test against the pure
    // CloudAgents.DockerPolicy.hasExceededRunTimeout (#67) — this async
    // package's functions can't be reached from a @test_module at all, pure
    // or not (docs/lyric/gotchas.md).
    if CloudAgents.DockerPolicy.hasExceededRunTimeout(CloudAgents.Repository.nowMillisLong(), startMs, runWallClockCapMs) {
      timedOut = true
    }
    heartbeatMs = heartbeatMs + ticked
    if heartbeatMs >= CloudAgents.SessionStore.runHeartbeatIntervalMs {
      heartbeatMs = 0
      renewRunHeartbeat(sessionId, userId)
    }
    if streamIsWebSession {
      sessionCheckMs = sessionCheckMs + ticked
      if sessionCheckMs >= sessionCheckIntervalMs {
        sessionCheckMs = 0
        if not CloudAgents.WebSessionHandlers.streamStillAdmitted(streamIsWebSession, streamSessionHash, userId) {
          sessionEnded = true
          clientGone = true
        }
      }
    }
    observerCheckMs = observerCheckMs + ticked
    if observerCheckMs >= observerCheckIntervalMs {
      observerCheckMs = 0
      CloudAgents.Ledger.Observer.midRunTick(sessionId, runStartedAt)
    }
  }
  // Bail ONLY when the run did not actually finish (#488). A client disconnect
  // is only detectable on an attempted write, and writes only happen when there
  // is new output — so a client that vanished during a quiet stretch is often
  // "discovered" on the run's FINAL flush, the same tick `finished` becomes
  // true. `finished` therefore wins: a completed run's real outcome
  // (cell.isSuccess) must be honoured — its reply persisted and history marked
  // succeeded — even if clientGone/timedOut also flipped on that last tick.
  if not finished {
    // The run is still executing (we bailed early on a mid-run disconnect or the
    // hard cap), so terminate its container.
    //
    // The background run task (runSessionMessageAsync, `t`) is still live and
    // will ALSO try to remove this container in its own cleanup — but that race
    // is benign (#487): removeContainer on an already-removed container is
    // best-effort (Docker 304/404, swallowed), and the container-id clear is a
    // compare-and-clear (clearSessionContainerIfMatchesFor, #45) that only wipes
    // the row if it still points at THIS container, so a newer run's id is never
    // clobbered. Terminating here just makes the still-running task's blocking
    // waitContainer return promptly instead of hanging for the full run.
    if containerId.length == 0 {
      containerId = sessionContainerId(sessionId)
    }
    if ruleCancel.length > 0 {
      CloudAgents.Detect.Monitor.incomplete(detector, "cancelled by rule " + ruleCancel)
      return Err(error = CloudAgents.RunCancel.ruleCancelPrefix() + ruleCancel)
    }
    if containerId.length > 0 {
      val _ = terminateSessionContainer(containerId)
    }
    CloudAgents.Detect.Monitor.incomplete(detector, if timedOut { "timed out" } else if sessionEnded { "session ended" } else { "client disconnected" })
    if timedOut {
      return Err(error = "Container run timed out after 30 minutes")
    }
    if sessionEnded {
      return Err(error = "session ended")
    }
    return Err(error = "client disconnected")
  }
  // The run finished. Honour its real outcome regardless of a last-tick
  // disconnect (a gone client just won't receive the final frames).
  if cell.isSuccess {
    val finalLogs = cell.output
    // Flush any output produced since the last poll (best-effort — the write
    // fails harmlessly if the client is gone). cell.output is the authoritative
    // full NDJSON log. Render its tail delta for the stream, persist any tail
    // events, and RETURN the fully-rendered transcript (not the raw NDJSON):
    // the caller persists this return value as the agent message and parses it
    // for a plan, so it must be the visible text, never the raw stream-json log.
    // atEnd = true: the run has finished, so cell.output is the complete,
    // authoritative log. Consume the trailing line even without a "\n" so the
    // terminal `result` event (often newline-less) is captured and rendered,
    // not dropped — there is no later tick to re-read it (#973).
    val rd = CloudAgents.Capture.Render.renderLogDelta(finalLogs, offset, nextSeq, lastHash, true)
    CloudAgents.Detect.Monitor.observe(detector, rd.events)
    CloudAgents.Detect.Monitor.finish(detector)
    if rd.events.length.toInt() > 0 {
      match CloudAgents.Repository.appendSessionEventsRedacted(sessionId, runScope(sessionId, userId), rd.events, rd.detections) {
        case Ok(_) -> ()
        // Best-effort, but logged (#976): a silent failure to persist the tail
        // events is an unretried gap in the audit hash chain.
        case Err(e) -> println(
          "WARNING: failed to persist " + toString(rd.events.length.toInt()) +
            " final capture event(s) for session " +
            sessionId +
            ": " +
            CloudAgents.Db.dbErrorMessage(e)
        )
      }
    }
    secretSignals = recordCaptureSignals(sessionId, runScope(sessionId, userId), rd.detections, secretSignals)
    if rd.displayText.length > 0 {
      match Web.writeChunk(w, CloudAgents.Streaming.toSseChunk(rd.displayText)) {
        case Ok(_) -> ()
        case Err(_) -> ()
      }
    }
    // End-of-run provenance emission (best-effort; never fails the run).
    // The end-of-run work below runs outside the poll loop; renew first so
    // it starts with a fresh heartbeat (#1194).
    renewRunHeartbeat(sessionId, userId)
    writeBackClaudeLogin(sessionId, harness, userId)
    emitRunnerCheckpoint(sessionId, harness, userId, model, prompt, finalLogs, detectRunSeq)
    queueHandoffPush(repoUrl, branch, sessionId, harness, profileId, userId)
    return Ok(value = CloudAgents.Capture.Render.renderFullLog(finalLogs))
  }
  // Failure path: no final flush is attempted here (#497). runSessionMessageAsync
  // only ever writes cell.output on SUCCESS — on failure cell.output stays "" and
  // cell.error carries the reason — so an outputDelta against it would be a no-op.
  // Any partial container output the run DID produce before failing was already
  // streamed by the loop above (it writes each delta as it appears, independent of
  // the eventual success/failure). The caller (streamSendMessage) turns this Err
  // into a terminal `event: error` SSE frame.
  CloudAgents.Detect.Monitor.incomplete(detector, "the run failed")
  return Err(error = cell.error)
}

// How often a run with no live client is checked mid-run, when it may be cancelled.
val detectPollIntervalMs = 5000

// The number of the run in progress, -1 when it cannot be read (then nothing is cancelled).
func runSeqOf(sessionId: in String, sc: in CloudAgents.Pg.TenantScope): Int {
  return match CloudAgents.SessionStore.currentRunSeq(sessionId, sc) {
    case Ok(Some(n)) -> n
    case _ -> -1
  }
}

// A cancel a behaviour rule was pre-authorised to make: the user's cancel, step
// for step (docs/sequence-detection.md). The marker names the run it was raised
// for, so it never reaches a later one. True when the run was cancelled.
func cancelForRule(sessionId: in String, sc: in CloudAgents.Pg.TenantScope, runSeq: in Int, containerId: in String): Bool {
  if runSeq < 0 {
    return false
  }
  match CloudAgents.SessionStore.requestCancelRun(sessionId, sc, runSeq) {
    case Ok(true) -> ()
    case Ok(false) -> return false
    case Err(e) -> {
      println("WARNING: a behaviour rule could not record a cancel for " + sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
      return false
    }
  }
  val runId = CloudAgents.RunCancel.beforeStop(sessionId, sc)
  // Without the container there is nothing to show the run was stopped.
  if containerId.length == 0 {
    return false
  }
  match terminateSessionContainer(containerId) {
      case Ok(_) -> ()
      case Err(e) -> {
        println("WARNING: a behaviour rule could not stop the container of " + sessionId + ": " + e)
        return false
      }
  }
  CloudAgents.RunCancel.afterStop(sessionId, sc, runId)
  return true
}

// NOTE: all Result inspection below is match-based. The Std.Core convenience
// methods (.isOk(), .unwrapResult(), .unwrapErrOr()) compile as dot-calls but
// fail at runtime with "unsupported method" in the current toolchain — see
// docs/lyric/gotchas.md. This code had used them before any container run
// path had ever actually executed.
//
// KNOWN COMPILER BUG (lyric-lang#6249): a local `val` bound before one
// `await` and read again after a SECOND, later `await` in the same async
// function can silently lose its value (confirmed via a minimal standalone
// repro — even a bare string literal local reads back as "" after a second
// await; contradicts the decision log's own D088/D089, which claims exactly
// this was already fixed and tested). This function's `client`/`containerId`
// locals used to survive exactly this way across every step below (five
// different awaited callees in sequence) and are the leading suspect for the
// recurring streamSessionMessage/AccessViolationException crash. Confirmed
// workaround: a mutable record FIELD (cell.containerId here) survives
// reliably across multiple awaits, unlike a bare local — so containerId is
// threaded through cell.containerId instead. `client` is no longer held in a
// local across steps either — a fresh dockerClient() is created per step
// instead (already the established pattern elsewhere in this file, e.g.
// partialContainerLogsAsync); dockerClient() only resolves a socket path/TCP
// host, it doesn't hold an expensive connection, so this is not the
// meaningful perf tradeoff the removed "one client per lifecycle" comment
// (#372) suggested — correctness comes first here.
async func runSessionMessageAsync(
  repoUrl: in String,
  branch: in String,
  prompt: in String,
  sessionId: in String,
  harness: in String,
  model: in String,
  nativeSessionId: in String,
  profileId: in String,
  userId: in String,
  extraRepos: in String,
  attachmentsHostDir: in String,
  cell: in ResultCell,
): Unit {
  cell.runKey = CloudAgents.RunnerBroker.newRunKey()
  val createResult = await createRunnerContainer(dockerClient(), repoUrl, branch, prompt, sessionId, harness, model, nativeSessionId, profileId, userId, extraRepos, attachmentsHostDir, cell.runKey)
  match createResult {
    case Ok(id) -> {
      cell.containerId = id
    }
    case Err(msg) -> {
      cell.isSuccess = false
      cell.error = msg
      // A token minted for a container that was never created.
      val _ = CloudAgents.RunnerBroker.revokeRunToken(sessionId, cell.runKey)
      return ()
    }
  }

  // Persist the container id to the session store, and VERIFY it was stored: the
  // kill switch and the cancel path find a run's container only through this id, so
  // a container whose id was not recorded (a failed write, a write that matched no
  // row) is removed and the run fails, rather than running where nothing can stop it.
  val storedOk = containerIdRecorded(sessionId, userId, cell.containerId)
  if not storedOk {
    cell.isSuccess = false
    cell.error = "could not record the container for session " + sessionId + "; it was removed, so the run did not start"
    await cleanupRunnerContainer(dockerClient(), cell.containerId, sessionId, userId)
    val _ = CloudAgents.RunnerBroker.revokeRunToken(sessionId, cell.runKey)
    return ()
  }

  // The container exists and its id is stored; a freeze or a cancel recorded since
  // the checks above (or while the container was being created) is honoured here,
  // before it runs anything. The cancel path sets its marker BEFORE reading the
  // container id and this reads the marker AFTER storing it, so one of the two
  // always sees the other.
  val refusedBeforeStart = CloudAgents.PgStore.Freezes.startRefusalFor(sessionId)
  if refusedBeforeStart.length > 0 {
    cell.isSuccess = false
    cell.error = refusedBeforeStart
    await cleanupRunnerContainer(dockerClient(), cell.containerId, sessionId, userId)
    val _ = CloudAgents.RunnerBroker.revokeRunToken(sessionId, cell.runKey)
    return ()
  }

  val startResult = await startRunnerContainer(dockerClient(), cell.containerId)
  match startResult {
    case Ok(_) -> ()
    case Err(msg) -> {
      cell.isSuccess = false
      cell.error = msg
      // Best-effort cleanup: remove the container even if start failed.
      await cleanupRunnerContainer(dockerClient(), cell.containerId, sessionId, userId)
      val _ = CloudAgents.RunnerBroker.revokeRunToken(sessionId, cell.runKey)
      return ()
    }
  }

  // Block until the container process exits. If the wait call itself fails
  // (daemon unreachable, container vanished, etc.) we cannot safely fetch
  // complete logs, so we clean up and surface the error immediately.
  val waitResult = await waitForContainer(dockerClient(), cell.containerId)
  match waitResult {
    case Ok(_) -> ()
    case Err(msg) -> {
      await cleanupRunnerContainer(dockerClient(), cell.containerId, sessionId, userId)
      val _ = CloudAgents.RunnerBroker.revokeRunToken(sessionId, cell.runKey)
      cell.isSuccess = false
      cell.error = msg
      return ()
    }
  }

  // match immediately after this await, before any further await (lyric-lang#6249:
  // logsResult must be read before a SECOND, different-callee await — the
  // cleanup call right below — or it silently loses its value).
  match await getRunnerLogs(dockerClient(), cell.containerId) {
    case Ok(logs) -> {
      cell.isSuccess = true
      cell.output = logs
    }
    case Err(msg) -> {
      println("WARNING: failed to retrieve final logs for container " + cell.containerId + ": " + msg)
      cell.isSuccess = false
      cell.error = msg
    }
  }

  // Always remove the ephemeral container after the run. Session state
  // (workspace and home volumes) persists independently of the container.
  // Doesn't depend on the log-fetch outcome above, so it's safe to run after.
  await cleanupRunnerContainer(dockerClient(), cell.containerId, sessionId, userId)
  val _ = CloudAgents.RunnerBroker.revokeRunToken(sessionId, cell.runKey)
}

/// Run a session message to completion with NO live SSE observer — for
/// host-triggered background work (docs/phase8-scheduling.md's scheduled
/// jobs) where no browser tab is watching. Mirrors streamSessionMessage's
/// create -> poll -> resolve control flow exactly, including the wall-clock
/// cap, but skips every SSE write and the mid-run permission/question/progress/
/// secret/artifact/notification/todo event forwarding: there is no
/// ResponseWriter to forward them to. Those events still land in their own
/// tables via the container's own callback calls — a human reviewing the
/// session later sees them via GET .../callbacks/pending exactly as they
/// would for any other run; only the LIVE push is unavailable for an
/// unattended run, an acceptable degradation since nothing was watching it
/// anyway.
pub func runSessionMessageBlocking(
  repoUrl: in String,
  branch: in String,
  prompt: in String,
  sessionId: in String,
  harness: in String,
  model: in String,
  nativeSessionId: in String,
  profileId: in String,
  userId: in String,
  extraRepos: in String,
): Result[String, String] {
  val cell = ResultCell(isSuccess = false, output = "", error = "")
  // No live browser tab means no attachment upload for this run either
  // (docs/phase8-scheduling.md scheduled jobs have no composer UI) — always
  // "" here, unlike streamSessionMessage's caller-supplied value.
  // The work since the run was claimed (attachments, run record) happened
  // outside any poll loop; start this one with a fresh heartbeat (#1194).
  renewRunHeartbeat(sessionId, userId)
  val t = taskRun(
    { ->
      runSessionMessageAsync(
        repoUrl,
        branch,
        prompt,
        sessionId,
        harness,
        model,
        nativeSessionId,
        profileId,
        userId,
        extraRepos,
        "",
        cell
      )
    }
  )
  val pollMs = 1000
  val startMs = CloudAgents.Repository.nowMillisLong()
  var finished = false
  val runStartedAt = CloudAgents.Repository.nowMillis()
  var observerCheckMs = 0
  var heartbeatMs = 0
  val detectScope = runScope(sessionId, userId)
  val detector = CloudAgents.Detect.Monitor.begin(sessionId, detectScope, harness, prompt, toString(startMs), profileId)
  val detectRunSeq = runSeqOf(sessionId, detectScope)
  // Only a profile that pre-authorises a cancel pays for reading the log mid-run.
  val mayCancel = CloudAgents.Detect.Monitor.mayCancel(detector)
  var ruleCancel = ""
  var cancelAttempts = 0
  var detectMs = 0
  var detectOffset = 0
  var detectSeq = 0.toLong()
  var detectHash = ""
  while not finished and ruleCancel.length == 0 and not CloudAgents.DockerPolicy.hasExceededRunTimeout(CloudAgents.Repository.nowMillisLong(), startMs, runWallClockCapMs) {
    finished = taskWaitMs(t, pollMs)
    heartbeatMs = heartbeatMs + pollMs
    if heartbeatMs >= CloudAgents.SessionStore.runHeartbeatIntervalMs {
      heartbeatMs = 0
      renewRunHeartbeat(sessionId, userId)
    }
    observerCheckMs = observerCheckMs + pollMs
    if observerCheckMs >= observerCheckIntervalMs {
      observerCheckMs = 0
      CloudAgents.Ledger.Observer.midRunTick(sessionId, runStartedAt)
    }
    detectMs = detectMs + pollMs
    if mayCancel and not finished and detectMs >= detectPollIntervalMs {
      detectMs = 0
      val containerId = sessionContainerIdIn(sessionId, detectScope)
      if containerId.length > 0 {
        val rd = CloudAgents.Capture.Render.renderLogDelta(partialContainerLogs(containerId), detectOffset, detectSeq, detectHash, false)
        if rd.consumed > 0 {
          detectOffset = detectOffset + rd.consumed
          detectSeq = rd.nextSeq
          detectHash = rd.lastHash
          CloudAgents.Detect.Monitor.observe(detector, rd.events)
        }
        val wanted = CloudAgents.Detect.Monitor.wantsCancel(detector)
        if wanted.length > 0 {
          cancelAttempts = cancelAttempts + 1
          if cancelForRule(sessionId, detectScope, detectRunSeq, containerId) {
            ruleCancel = wanted
            CloudAgents.Detect.Monitor.cancelDone(detector, true)
          } else if cancelAttempts >= maxCancelAttempts {
            CloudAgents.Detect.Monitor.cancelDone(detector, false)
          }
        }
      }
    }
  }
  if ruleCancel.length > 0 {
    CloudAgents.Detect.Monitor.incomplete(detector, "cancelled by rule " + ruleCancel)
    return Err(error = CloudAgents.RunCancel.ruleCancelPrefix() + ruleCancel)
  }
  if not finished {
    val containerId = sessionContainerIdIn(sessionId, detectScope)
    val logs = if containerId.length > 0 { partialContainerLogs(containerId) } else { "" }
    if containerId.length > 0 {
      val _ = terminateSessionContainer(containerId)
    }
    if logs.length > 0 {
      CloudAgents.Detect.Monitor.observe(detector, CloudAgents.Capture.parseStreamJson(logs, 0.toLong(), "").events)
      CloudAgents.Detect.Monitor.incomplete(detector, "timed out")
    } else {
      CloudAgents.Detect.Monitor.unchecked(detector, "review", "timed out and its output could not be read")
    }
    return Err(error = "Container run timed out after 30 minutes")
  }
  if cell.isSuccess {
    val finalLogs = cell.output
    // End-of-run provenance emission (best-effort; never fails the run).
    // The end-of-run work below runs outside the poll loop; renew first so
    // it starts with a fresh heartbeat (#1194).
    renewRunHeartbeat(sessionId, userId)
    // A run with no live client has no poll-loop capture: check it once, whole.
    CloudAgents.Detect.Monitor.observe(detector, CloudAgents.Capture.parseStreamJson(finalLogs, 0.toLong(), "").events)
    CloudAgents.Detect.Monitor.finish(detector)
    writeBackClaudeLogin(sessionId, harness, userId)
    emitRunnerCheckpoint(sessionId, harness, userId, model, prompt, finalLogs, detectRunSeq)
    queueHandoffPush(repoUrl, branch, sessionId, harness, profileId, userId)
    return Ok(value = CloudAgents.Capture.Render.renderFullLog(finalLogs))
  }
  CloudAgents.Detect.Monitor.unchecked(detector, "info", "the run failed")
  return Err(error = cell.error)
}

/// Terminate and delete a session container synchronously.
pub func terminateSessionContainer(containerId: in String): Result[Unit, String] {
  return terminateSessionContainerWithGrace(containerId, stopGraceSec)
}

/// The kill switch's stop (docs/kill-switch.md): a short grace (SIGKILL after
/// `killSwitchGraceSec`), so stopping many containers that trap SIGTERM takes
/// seconds each, not ten.
pub func terminateSessionContainerFast(containerId: in String): Result[Unit, String] {
  return terminateSessionContainerWithGrace(containerId, killSwitchGraceSec)
}

val killSwitchGraceSec: Int = 1

func terminateSessionContainerWithGrace(containerId: in String, graceSec: in Int): Result[Unit, String] {
  val cell = ResultCell(isSuccess = false, output = "", error = "")
  val t = taskRun({ -> terminateSessionContainerAsync(containerId, graceSec, cell) })
  val completed = taskWaitMs(t, 60000) // 60-second cap for stop+delete
  if not completed {
    return Err(error = "Container terminate timed out after 60 seconds")
  }
  if cell.isSuccess {
    return Ok(value = ())
  } else {
    return Err(error = cell.error)
  }
}

async func terminateSessionContainerAsync(containerId: in String, graceSec: in Int, cell: in ResultCell): Unit {
  // A fresh dockerClient() per call, not one `client` local shared across
  // both awaits below (was #372's optimization) — see runSessionMessageAsync's
  // doc comment (lyric-lang#6249): a local surviving two different-callee
  // awaits in one async function can silently lose its value.
  //
  // Stop is best-effort: the container may already have exited (Docker returns
  // 304/404 in that case). We always attempt remove regardless.
  val _ = await stopRunnerContainerWithGrace(dockerClient(), containerId, graceSec)
  val deleteResult = await deleteRunnerContainer(dockerClient(), containerId)
  match deleteResult {
    case Ok(_) -> {
      cell.isSuccess = true
      cell.output = ""
    }
    case Err(msg) -> {
      cell.isSuccess = false
      cell.error = "Delete failed: " + msg
    }
  }
}

/// Delete named workspace volume asynchronously.
pub func deleteWorkspaceVolume(userId: in String, sessionId: in String): Result[Unit, String] {
  // The name goes to a shell-out, so both ids are validated (pure, tested) and the name follows `--`.
  val name = match CloudAgents.DockerPolicy.workspaceVolumeName(userId, sessionId) {
    case Some(n) -> n
    case None -> return Err(error = "refusing to remove a volume: unsafe session or user id")
  }
  val _ = processStart("docker", CloudAgents.DockerPolicy.volumeRmArgs(name))
  return Ok(value = ())
}

// ─── Hand-off push (short-lived push container) ──────────────────────────────
// Wall-clock cap for one push container: a local fetch and one `git push` of a branch. One attempt of a queued
// push is this plus a token mint and a few GitHub calls, which `CloudAgents.HandoffPushQueue.perAttemptSeconds` covers.
val pushWallClockCapMs = 180000

/// Real `CloudAgents.HandoffPushFlow.PushRunner`: the session's own harness image run in the `push`
/// inspect mode against the session's workspace volume (docs/runner-credentials.md "Hand-off runs").
pub record DockerPushRunner {
  pub sessionId: String
  pub harness: String
  pub userId: String
  pub profileId: String
}

impl PushRunner for DockerPushRunner {
  func runPush(token: in String, repoRef: in String, branch: in String, base: in String): Result[String, String] {
    return runPushContainer(sessionId, harness, userId, profileId, token, repoRef, branch, base)
  }
}

/// Run `docker/handoff-push.sh` (through the harness image's `push` inspect mode) and return its log.
///
/// Least privilege, narrower than a run: the image is the session's own; the only bind is the
/// workspace volume READ-ONLY (no home volume, so no CLI login is mounted); the environment is only
/// `CloudAgents.HandoffPush.pushEnvs` plus the egress proxy variables of the session's network policy
/// (no run credential, no callback token); the network is the session's own policy network, because
/// a push needs github.com, and a session whose policy leaves no route cannot be pushed (the reason is
/// returned and nothing is run). The docker proxy's create-body policy applies to it like to any runner
/// container. The token is in the environment only; the script takes it into a shell variable and
/// unsets it before it touches the agent's repository.
pub func runPushContainer(
  sessionId: in String,
  harness: in String,
  userId: in String,
  profileId: in String,
  token: in String,
  repoRef: in String,
  branch: in String,
  base: in String,
): Result[String, String] {
  val policy = match CloudAgents.Repository.profileNetworkPolicy(CloudAgents.Pg.personalScope(userId), profileId) {
    case Ok(p) -> p
    case Err(e) -> return Err(error = "Failed to resolve network policy: " + CloudAgents.Db.dbErrorMessage(e))
  }
  val networkMode = CloudAgents.NetworkPolicy.networkModeForPolicy(policy)
  if networkMode == "none" {
    return Err(error = "the session's network policy leaves no route to GitHub (policy none, or no runner network is configured), so its branch cannot be pushed")
  }
  val fullNetProblem = CloudAgents.NetworkPolicy.fullNetworkProblem(policy)
  if fullNetProblem.length > 0 {
    return Err(error = fullNetProblem)
  }
  var envs = CloudAgents.HandoffPush.pushEnvs(token, repoRef, branch, base)
  val proxyEnv = CloudAgents.NetworkPolicy.proxyEnvForPolicy(policy)
  var pi = 0
  while pi < proxyEnv.length {
    envs = envs.append(proxyEnv[pi])
    pi = pi + 1
  }
  // A push is not a numbered run (-1); it still has to authenticate to the proxy.
  val pushIssuedAt = CloudAgents.Repository.nowMillisLong() / 1000i64
  match CloudAgents.EgressAuth.credentialEnvs(
    envs, CloudAgents.EgressAuth.configuredSecret(), CloudAgents.NetworkPolicy.proxyUrlForPolicy(policy), sessionId,
    -1, pushIssuedAt,
  ) {
    case Ok(withRun) -> envs = withRun
    case Err(msg) -> return Err(error = msg)
  }
  // Labelled "push": it mounts no home volume, so no run can have kept it.
  match recordEgressCredential(
    runScope(sessionId, userId), "push", sessionId, -1, CloudAgents.NetworkPolicy.proxyUrlForPolicy(policy), pushIssuedAt
  ) {
    case Ok(_) -> ()
    case Err(msg) -> return Err(error = msg)
  }
  val dnsServers = CloudAgents.NetworkPolicy.runnerDnsServers(policy)
  val cell = ResultCell(isSuccess = false, output = "", error = "")
  val t = taskRun({ -> runPushContainerAsync(sessionId, harness, userId, envs, networkMode, dnsServers, cell) })
  val pollMs = 500
  var elapsedPollMs = 0
  var finished = false
  // The push runs from the queue's drain, after its run has ended: there is no run heartbeat to keep alive.
  while not finished and elapsedPollMs <= pushWallClockCapMs {
    finished = taskWaitMs(t, pollMs)
    elapsedPollMs = elapsedPollMs + pollMs
  }
  if not finished {
    if cell.containerId.length > 0 {
      val _ = terminateSessionContainer(cell.containerId)
    }
    revokePushCredential(sessionId, policy, pushIssuedAt)
    return Err(error = "Push container timed out after " + toString(pushWallClockCapMs / 1000) + " seconds")
  }
  revokePushCredential(sessionId, policy, pushIssuedAt)
  if cell.isSuccess {
    return Ok(value = cell.output)
  }
  return Err(error = cell.error)
}

// Unrevoked, later reports of this session's user would say "partial" until it expires.
func revokePushCredential(sessionId: in String, policy: in String, issuedAt: in Long): Unit {
  match CloudAgents.EgressAuth.issuedRef(
    CloudAgents.EgressAuth.configuredSecret(), CloudAgents.NetworkPolicy.proxyUrlForPolicy(policy), sessionId, -1, issuedAt
  ) {
    case Some(ref) -> match CloudAgents.PgStore.Egress.revokeCredential(ref) {
      case Ok(_) -> ()
      case Err(e) -> println("WARNING: push egress credential not revoked: " + CloudAgents.Db.dbErrorMessage(e))
    }
    case None -> ()
  }
}

/// create, start, wait, logs, remove: the same chain and the same lyric-lang#6249 discipline as
/// runInspectContainerAsync (the container id lives in `cell.containerId`, a fresh client per step,
/// each awaited Result consumed straight after its own await). The container id is never persisted to
/// the session row, so a push cannot be confused with, or cancelled as, the session's active run.
async func runPushContainerAsync(
  sessionId: in String,
  harness: in String,
  userId: in String,
  envs: in slice[String],
  networkMode: in String,
  dnsServers: in slice[String],
  cell: in ResultCell,
): Unit {
  val binds: slice[String] = [CloudAgents.Db.workspaceVolumeBindFor(userId, sessionId) + ":ro"]
  val image = CloudAgents.Harnesses.imageForHarness(harness)
  match await createContainerWithNetworkAndDns(dockerClient(), image, envs, binds, networkMode, dnsServers) {
    case Ok(id) -> {
      cell.containerId = id.toString()
    }
    case Err(e) -> {
      cell.isSuccess = false
      cell.error = "Docker API error creating push container from image '" + image + "': " +
        CloudAgents.DockerPolicy.formatDockerError(e.message, e.details)
      return ()
    }
  }

  match await startRunnerContainer(dockerClient(), cell.containerId) {
    case Ok(_) -> ()
    case Err(msg) -> {
      cell.isSuccess = false
      cell.error = msg
      await cleanupRunnerContainer(dockerClient(), cell.containerId, sessionId, userId)
      return ()
    }
  }

  match await waitForContainer(dockerClient(), cell.containerId) {
    case Ok(_) -> ()
    case Err(msg) -> {
      cell.isSuccess = false
      cell.error = msg
      await cleanupRunnerContainer(dockerClient(), cell.containerId, sessionId, userId)
      return ()
    }
  }

  match await getRunnerLogs(dockerClient(), cell.containerId) {
    case Ok(logs) -> {
      cell.isSuccess = true
      cell.output = logs
    }
    case Err(msg) -> {
      cell.isSuccess = false
      cell.error = msg
    }
  }

  await cleanupRunnerContainer(dockerClient(), cell.containerId, sessionId, userId)
}

// ─── Workspace inspector (short-lived inspect containers) ────────────────────
// Wall-clock cap for one inspect container run — an inspect is a few git
// commands over an existing checkout, so two minutes is generous (covers a
// cold image + a large repo's first `git status`) while still bounding a
// wedged daemon.
val inspectWallClockCapMs = 120000

/// Run a short-lived "inspect" container against a session's workspace
/// volume and return its captured logs verbatim. The logs carry the
/// CLOUD_AGENTS_INSPECT_OK / ===CLOUD_AGENTS_SECTION=== /
/// CLOUD_AGENTS_INSPECT_ERR marker protocol printed by the inspect-mode
/// block at the top of every docker/entrypoint*.sh — parsing lives in the
/// pure CloudAgents.Workspace package (a @test_module can't reach anything
/// in this async package, docs/lyric/gotchas.md), not here.
///
/// Least privilege by construction, deliberately narrower than a normal run:
///   - image: the session's own harness image (CloudAgents.Harnesses.imageForHarness — the image
///     whose entrypoint carries the inspect block, and the only one
///     guaranteed pulled for this session);
///   - binds: ONLY the workspace volume (workspaceVolumeBindFor). No home
///     volume, so no ~/.claude / CLI credentials are ever mounted (the one
///     exception is the "claude-login" mode: ONLY the home volume, read-only,
///     no workspace, see writeBackClaudeLogin);
///   - envs: ONLY the two CLOUD_AGENTS_INSPECT_* vars
///     (CloudAgents.RunnerEnv.inspectEnvs — pure, unit-tested). No
///     credentials, no callback token;
///   - NetworkMode "none": full isolation, the same literal
///     CloudAgents.NetworkPolicy.networkModeForPolicy returns for the
///     "none" policy — an inspect never needs egress.
///
/// Mirrors runSessionMessageBlocking's sync-wrapper shape (handlers are
/// sync): spawn the async lifecycle, poll taskWaitMs with an Int
/// poll-accumulator cap, terminate the container if the cap trips.
/// `userId` must be the request's authenticated identity captured on the
/// request thread — this spawns a worker-thread async body where the
/// thread-local identity does not flow (same rationale as
/// createRunnerContainer).
pub func runInspectContainer(
  sessionId: in String,
  harness: in String,
  userId: in String,
  mode: in String,
  path: in String,
): Result[String, String] {
  val cell = ResultCell(isSuccess = false, output = "", error = "")
  val t = taskRun({ -> runInspectContainerAsync(sessionId, harness, userId, mode, path, cell) })
  val pollMs = 500
  var elapsedPollMs = 0
  var finished = false
  var heartbeatMs = 0
  while not finished and elapsedPollMs <= inspectWallClockCapMs {
    finished = taskWaitMs(t, pollMs)
    elapsedPollMs = elapsedPollMs + pollMs
    // An inspect can run inside a run (the end-of-run checkpoint diff), so
    // it keeps that run's heartbeat alive; for an idle session this is a
    // no-op.
    heartbeatMs = heartbeatMs + pollMs
    if heartbeatMs >= CloudAgents.SessionStore.runHeartbeatIntervalMs {
      heartbeatMs = 0
      renewRunHeartbeat(sessionId, userId)
    }
  }
  if not finished {
    if cell.containerId.length > 0 {
      val _ = terminateSessionContainer(cell.containerId)
    }
    return Err(error = "Inspect container timed out after " + toString(inspectWallClockCapMs / 1000) + " seconds")
  }
  if cell.isSuccess {
    return Ok(value = cell.output)
  }
  return Err(error = cell.error)
}

/// The async lifecycle behind runInspectContainer: create → start → wait →
/// logs → remove, the same chain as runSessionMessageAsync — and the same
/// lyric-lang#6249 discipline: the container id is threaded through
/// cell.containerId (a mutable record FIELD survives multiple awaits; a bare
/// local `val` does not), a fresh dockerClient() is created per step, no
/// local bound before one await is read after a second different-callee
/// await (parameters are safe), and each awaited Result is consumed
/// immediately after its own await. Unlike runSessionMessageAsync, the
/// container id is deliberately NEVER persisted to the session row: an
/// inspect must not be cancellable/confusable as the session's active run
/// (cleanupRunnerContainer's compare-and-clear is then a no-op, which is
/// exactly right).
async func runInspectContainerAsync(
  sessionId: in String,
  harness: in String,
  userId: in String,
  mode: in String,
  path: in String,
  cell: in ResultCell,
): Unit {
  // Pure env/bind assembly, all before the first await; every value below is
  // either consumed at that first await or a parameter (safe across awaits).
  val envs = CloudAgents.RunnerEnv.inspectEnvs(mode, path)
  // "claude-login" is the one inspect mode that reads the home volume, not the
  // workspace: read-only, so the helper can never alter the live login.
  var binds: slice[String] = [CloudAgents.Db.workspaceVolumeBindFor(userId, sessionId)]
  if mode == "claude-login" {
    binds = [CloudAgents.Db.homeVolumeBindFor(userId, harness) + ":ro"]
  }
  val image = CloudAgents.Harnesses.imageForHarness(harness)
  match await createContainerWithNetwork(dockerClient(), image, envs, binds, "none") {
    case Ok(id) -> {
      cell.containerId = id.toString()
    }
    case Err(e) -> {
      cell.isSuccess = false
      cell.error = "Docker API error creating inspect container from image '" + image + "': " +
        CloudAgents.DockerPolicy.formatDockerError(e.message, e.details)
      return ()
    }
  }

  match await startRunnerContainer(dockerClient(), cell.containerId) {
    case Ok(_) -> ()
    case Err(msg) -> {
      // cell.error is written BEFORE the cleanup await: `msg` is bound after
      // one await, and reading it after the cleanup's second await is
      // exactly the lyric-lang#6249 hazard.
      cell.isSuccess = false
      cell.error = msg
      await cleanupRunnerContainer(dockerClient(), cell.containerId, sessionId, userId)
      return ()
    }
  }

  match await waitForContainer(dockerClient(), cell.containerId) {
    case Ok(_) -> ()
    case Err(msg) -> {
      // Same #6249 ordering as the start-failure arm above.
      cell.isSuccess = false
      cell.error = msg
      await cleanupRunnerContainer(dockerClient(), cell.containerId, sessionId, userId)
      return ()
    }
  }

  // match immediately after this await, before the cleanup await below
  // (lyric-lang#6249 — same rule as runSessionMessageAsync's log fetch).
  match await getRunnerLogs(dockerClient(), cell.containerId) {
    case Ok(logs) -> {
      cell.isSuccess = true
      cell.output = logs
    }
    case Err(msg) -> {
      cell.isSuccess = false
      cell.error = msg
    }
  }

  // Always remove the ephemeral inspect container; the workspace volume
  // persists independently.
  await cleanupRunnerContainer(dockerClient(), cell.containerId, sessionId, userId)
}
