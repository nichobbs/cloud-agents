//! Pure runner env-list assembly, extracted from
//! CloudAgents.Docker.createRunnerContainer so it's unit-testable — invoking
//! ANY function from the async CloudAgents.Docker package via the
//! @test_module harness throws "The signature is incorrect." (a documented
//! Lyric runtime limitation, docs/lyric/gotchas.md), even for a pure leaf
//! function, so a test can't reach this logic while it lives there. A test
//! importing this pure package hits no such limitation — same reasoning as
//! CloudAgents.NetworkPolicy, split out of CloudAgents.Docker for exactly
//! this reason.
//!
//! This package intentionally has no dependency on CloudAgents.Repository
//! (the credential store) or its CredentialValue record: credentials are
//! passed as two parallel name/value slices rather than a shared record type,
//! so this pure package doesn't need to import a later-declared package, and
//! callers never construct another package's record type across a package
//! boundary (docs/lyric/gotchas.md's "package-qualified record construction"
//! entry is about the qualified form specifically, but this sidesteps the
//! whole risk class rather than relying on the unqualified workaround).
package CloudAgents.RunnerEnv

import Std.Core
import extern System.Environment as Env
import extern System.String as DotNetString

/// Build the base runner env list, in the order createRunnerContainer has
/// always emitted it. Order is not cosmetic: Docker keeps the LAST value for
/// a repeated key, so anything appended later (EXTRA_REPOS, credentials,
/// proxy vars) can shadow one of these if a credential is ever named the
/// same as a reserved key — see the RESERVED_ENV_NAMES check at the
/// credential-storage boundary (CloudAgents.Credentials), which exists
/// specifically to keep that from happening.
pub func baseRunnerEnvs(
  prompt: in String,
  repoUrl: in String,
  branch: in String,
  harness: in String,
  model: in String,
  nativeSessionId: in String,
  sessionId: in String,
): slice[String] {
  return [
    "PROMPT=" + prompt,
    "REPO_URL=" + repoUrl,
    "BRANCH=" + branch,
    "HARNESS=" + harness,
    "MODEL=" + model,
    "NATIVE_SESSION_ID=" + nativeSessionId,
    "SESSION_ID=" + sessionId
  ]
}

/// Force IPv4-first DNS resolution for the runner's Node-based harness
/// process. api.anthropic.com's DNS advertises both A and AAAA records, but
/// the runner container's Docker network typically has no IPv6 route at
/// all; Node's dual-stack connect logic does not always fall back from a
/// failed IPv6 attempt to IPv4 as cleanly or quickly as curl's
/// Happy-Eyeballs does (especially under the streaming client's connection
/// reuse), producing intermittent, generic "unknown"/null-status retries on
/// the harness's own API calls rather than a clean, consistent failure.
/// Always appended, unconditionally — this is a fact about the runner
/// container's own network shape, not an operator-configurable escape
/// hatch like NODE_TLS_REJECT_UNAUTHORIZED/NODE_EXTRA_CA_CERTS.
pub func withIpv4DnsOrder(envs: in slice[String]): slice[String] {
  return envs.append("NODE_OPTIONS=--dns-result-order=ipv4first")
}

/// Append EXTRA_REPOS only when non-empty, so single-repo sessions pass no
/// EXTRA_REPOS at all (matches docker/reconcile-repos.sh's "unset means no
/// extra repos" contract).
pub func withExtraRepos(envs: in slice[String], extraRepos: in String): slice[String] {
  if extraRepos.length > 0 {
    return envs.append("EXTRA_REPOS=" + extraRepos)
  }
  return envs
}

/// Append the profile's setup script (already base64-encoded by the caller)
/// only when there is one, so a profile without a script passes nothing and
/// docker/user-tools.sh's cloud_agents_run_setup_script stays a no-op.
pub func withSetupScript(envs: in slice[String], setupScriptB64: in String): slice[String] {
  if setupScriptB64.length > 0 {
    return envs.append("CLOUD_AGENTS_SETUP_SCRIPT_B64=" + setupScriptB64)
  }
  return envs
}

/// Append the profile's delegation allowlist (docker/delegate-task.sh reads
/// CLOUD_AGENTS_DELEGATE_ALLOW) only when there is one; none means no limit.
pub func withDelegateAllow(envs: in slice[String], delegateAllow: in String): slice[String] {
  if delegateAllow.length > 0 {
    return envs.append("CLOUD_AGENTS_DELEGATE_ALLOW=" + delegateAllow)
  }
  return envs
}

/// Append one "NAME=VALUE" entry per decrypted credential, preserving the
/// order the credential-injection call returned them in. Never logs a value.
/// `names`/`values` are parallel slices (same index = same credential,
/// exactly how the caller builds them off CredentialValue) and must be the
/// same length — the loop is bounded by `names.length`, matching the
/// pre-extraction code this replaces (which indexed a single creds slice the
/// same way). A length mismatch would only ever be a caller bug (this pair
/// is always built together from the same CredentialValue list, never taken
/// from two independent sources), not a condition a well-formed caller could
/// hit from bad input — exactly what `requires:` is for rather than a
/// `Result` (#578); `pub func`s' `requires:` are checked even in release
/// builds (docs/lyric/reference.md's contracts table), so this is a real
/// guard, not just a debug-mode nicety.
pub func withCredentialEnvs(envs: in slice[String], names: in slice[String], values: in slice[String]): slice[String]
  requires: names.length == values.length
{
  var result = envs
  var i = 0
  while i < names.length {
    result = result.append(names[i] + "=" + values[i])
    i = i + 1
  }
  return result
}

/// Seconds from `nowMs` to `deadlineMs` (epoch milliseconds) as a `waitContainer`
/// client-side timeout: at least 1, and at most the 2147483s its contract allows.
pub func waitTimeoutSec(deadlineMs: in Long, nowMs: in Long): Int {
  val remainingSec = (deadlineMs - nowMs) / 1000.toLong()
  if remainingSec < 1.toLong() {
    return 1
  }
  if remainingSec > 2147483.toLong() {
    return 2147483
  }
  return remainingSec.toInt()
}

/// The COMPLETE env list for a workspace-inspect container
/// (CloudAgents.Docker.runInspectContainer): only CLOUD_AGENTS_INSPECT_MODE
/// plus, for file mode, CLOUD_AGENTS_INSPECT_PATH — never the base runner
/// vars, never credentials, never callback tokens. The inspect-mode block at
/// the top of every docker/entrypoint*.sh keys off MODE being non-empty and
/// exits before any credential/clone/harness logic, so anything extra here
/// would be dead weight at best and a leak at worst. An empty `path` (diff /
/// tree modes) emits no PATH entry at all, matching the entrypoint's
/// `${CLOUD_AGENTS_INSPECT_PATH:-}` unset-tolerant read.
pub func inspectEnvs(mode: in String, path: in String): slice[String] {
  if path.length > 0 {
    return ["CLOUD_AGENTS_INSPECT_MODE=" + mode, "CLOUD_AGENTS_INSPECT_PATH=" + path]
  }
  return ["CLOUD_AGENTS_INSPECT_MODE=" + mode]
}

/// Whether the env list carries an entry for `name` (`NAME=...`). Used to list which
/// credentials a run was handed without reading any value.
pub func hasEnvName(envs: in slice[String], name: in String): Bool {
  val prefix = name + "="
  for e in envs {
    if e.startsWith(prefix) {
      return true
    }
  }
  return false
}

/// The names of the entries of `envs` whose name is in `names`, in the order of `names`.
pub func presentEnvNames(envs: in slice[String], names: in slice[String]): slice[String] {
  var found: slice[String] = []
  for n in names {
    if hasEnvName(envs, n) {
      found = found.append(n)
    }
  }
  return found
}

/// The complete credential-bearing part of a run's environment: base variables first,
/// then credentials, then the callback token, as `createRunnerContainer` assembles it.
/// `names` are the vault credentials delivered; `appToken` (empty for none) is delivered
/// as `GITHUB_TOKEN`. Exposed so a test can assert exactly what a run is handed.
pub func withRepoToken(envs: in slice[String], appToken: in String): slice[String] {
  if appToken.length > 0 {
    return envs.append("GITHUB_TOKEN=" + appToken)
  }
  return envs
}

/// `CLOUD_AGENTS_GITHUB_TOKEN_EXPIRES_AT_EPOCH`: when the run's App token (`GITHUB_TOKEN`) stops
/// working, in epoch seconds. Present only for an App token: it tells the runner's credential
/// helper to renew near that time (docs/runner-credentials.md "Renewal"). A vault token has no
/// expiry we know of, so no variable is set and the helper never asks for a renewal.
pub func withRepoTokenExpiry(envs: in slice[String], expiresAtEpoch: in Long): slice[String] {
  if expiresAtEpoch > 0.toLong() {
    return envs.append("CLOUD_AGENTS_GITHUB_TOKEN_EXPIRES_AT_EPOCH=" + toString(expiresAtEpoch))
  }
  return envs
}

// ─── Repository MCP trust (docs/runner-isolation.md) ─────────────────────────
/// Whether a session trusts the cloned repository's own `.mcp.json`. `setting` is the
/// deployment's `CLOUD_AGENTS_REPO_MCP_TRUST`: `""` or `profile` (the default: the profile's
/// opt-in decides), `always` (every session, the old behaviour) or `never` (nothing can opt in).
/// An unrecognised value fails closed to `never`.
pub func repoMcpTrusted(setting: in String, profileOptsIn: in Bool): Bool {
  if setting == "always" {
    return true
  }
  if setting == "" or setting == "profile" {
    return profileOptsIn
  }
  return false
}

/// Whether the deployment's setting is one of the recognised values.
pub func repoMcpTrustSettingValid(setting: in String): Bool {
  return setting == "" or setting == "profile" or setting == "always" or setting == "never"
}

/// Append `CLOUD_AGENTS_TRUST_REPO_MCP=1` only when the session trusts the repository's MCP
/// config. Absent means untrusted: docker/repo-mcp-trust.sh reads exactly `1`.
pub func withRepoMcpTrust(envs: in slice[String], trusted: in Bool): slice[String] {
  if trusted {
    return envs.append("CLOUD_AGENTS_TRUST_REPO_MCP=1")
  }
  return envs
}

/// One startup line stating the deployment's repository-MCP-trust setting.
pub func repoMcpTrustBanner(setting: in String): String {
  if setting == "always" {
    return "Repository MCP trust: ALWAYS (CLOUD_AGENTS_REPO_MCP_TRUST=always): every session trusts a cloned repository's own .mcp.json, whose servers run commands at startup; the default is off with a per-profile opt-in"
  }
  if setting == "never" {
    return "Repository MCP trust: NEVER (CLOUD_AGENTS_REPO_MCP_TRUST=never): no profile can opt in"
  }
  if setting == "" or setting == "profile" {
    return "Repository MCP trust: off unless a profile opts in (CLOUD_AGENTS_REPO_MCP_TRUST=always trusts every session's repository; =never closes the opt-in)"
  }
  return "WARNING: CLOUD_AGENTS_REPO_MCP_TRUST is set to an unrecognised value, so it is treated as never (use profile, always or never)"
}

/// `repoMcpTrustBanner` over `CLOUD_AGENTS_REPO_MCP_TRUST` in the process environment.
pub func repoMcpTrustBannerNow(): String {
  val v = Env.GetEnvironmentVariable("CLOUD_AGENTS_REPO_MCP_TRUST")
  if DotNetString.IsNullOrEmpty(v) {
    return repoMcpTrustBanner("")
  }
  return repoMcpTrustBanner(v)
}

/// The deployment's `CLOUD_AGENTS_REPO_MCP_TRUST` setting, "" when unset.
pub func repoMcpTrustSettingNow(): String {
  val v = Env.GetEnvironmentVariable("CLOUD_AGENTS_REPO_MCP_TRUST")
  if DotNetString.IsNullOrEmpty(v) {
    return ""
  }
  return v
}
