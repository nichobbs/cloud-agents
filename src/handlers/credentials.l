//! HTTP handlers for the per-user credential store.
//!
//! Write-only by design: values can be stored and deleted, and their *names*
//! listed, but a stored secret is never returned to any response. Values are
//! encrypted at rest (CloudAgents.Crypto) and only ever decrypted
//! server-side when building a runner container's environment
//! (CloudAgents.Docker). Every route is scoped to the caller's identity
//! (CloudAgents.Auth.currentUserId()).
//!
//! NB: because these endpoints expose/accept secrets, they must never run on
//! an unauthenticated deployment. Enforcement uses CloudAgents.Auth's
//! authorizeSecret once Lyric.Web exposes request headers to handlers
//! (docs/BUILD.md "Dependencies"); the validation/storage logic is complete
//! and unit-tested now.
package CloudAgents.Credentials

import Std.Core
import Web
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.SecurityEvents
import CloudAgents.Repository
import CloudAgents.Scope
import CloudAgents.Db

val maxCredentialNameLen = 128

val maxCredentialValueLen = 65536

@generate(Json)
pub record PutCredentialRequest {
  pub name: String
  pub value: String
}

/// Env-var names a credential must never claim, because injecting them into the
/// runner container would either break it or hijack it. Three groups:
///   1. Vars the runner itself sets (see src/docker_manager.l) — a duplicate key
///      is appended after the runner's value and, since Docker keeps the last
///      value, would silently override something the container depends on.
///   2. System- and loader-critical vars every process inherits. A credential
///      named PATH or HOME would break command resolution / the home directory;
///      LD_PRELOAD / LD_LIBRARY_PATH are worse — they let an injected value load
///      arbitrary shared objects into the runner, so they are blocked as a
///      hardening measure, not just for correctness.
///   3. The whole CLOUD_AGENTS_ prefix (#1041): every var this project's own
///      scripts read under that name is either a runner-computed input or a
///      privileged control knob, never something a user should be able to
///      supply — e.g. CLOUD_AGENTS_ENTRYPOINT_STAGE, which docker/entrypoint.sh
///      used to (incorrectly) trust to decide whether it had already dropped
///      root privilege; that decision is now gated on process identity
///      (`id -u`) instead, so a same-named credential can no longer bypass the
///      privilege drop, but the prefix is denylisted here too as defense in
///      depth. Mirrors docker/inject-library.sh's expand_env_value deny-list,
///      which already blocks the whole `CLOUD_AGENTS_[A-Z0-9_]*` prefix from
///      envsubst substitution for the same reason.
/// GITHUB_TOKEN is deliberately NOT reserved: uploading it is the whole point of
/// the credential store, and the entrypoint renders it into mcp.json safely.
func isReservedEnvName(name: in String): Bool {
  return name == "PROMPT" or name == "REPO_URL" or name == "BRANCH" or name == "HARNESS" or name == "MODEL" or
    name == "NATIVE_SESSION_ID" or
    name == "SESSION_ID" or
    name == "EXTRA_REPOS" or
    name == "NODE_OPTIONS" or
    name == "PATH" or
    name == "HOME" or
    name == "USER" or
    name == "SHELL" or
    name == "PWD" or
    name == "IFS" or
    name == "LD_PRELOAD" or
    name == "LD_LIBRARY_PATH" or
    name.startsWith("CLOUD_AGENTS_")
}

/// Env-var name rules: a leading letter or underscore, then letters, digits
/// or underscores. Keeps injected names shell- and Docker-safe.
func isValidCredentialName(name: in String): Bool {
  if name.length == 0 or name.length > maxCredentialNameLen {
    return false
  }
  var i = 0
  while i < name.length {
    val c = name.substring(i, 1)
    val isUpper = c >= "A" and c <= "Z"
    val isLower = c >= "a" and c <= "z"
    val isDigit = c >= "0" and c <= "9"
    val isUnderscore = c == "_"
    if i == 0 {
      if not (isUpper or isLower or isUnderscore) {
        return false
      }
    } else {
      if not (isUpper or isLower or isDigit or isUnderscore) {
        return false
      }
    }
    i = i + 1
  }
  return true
}

/// List the caller's stored credential names (never values).
pub func listCredentialsHandler(): Result[CredentialNameList, Web.ApiError] {
  match listCredentialNames(CloudAgents.Auth.requestUserScope()) {
    case Ok(names) -> return Ok(CredentialNameList(credentials = names))
    case Err(e) -> return Err(Web.internalError(CloudAgents.Db.dbErrorMessage(e)))
  }
}

/// Store or replace a credential.
pub func putCredentialHandler(req: in PutCredentialRequest): Result[Unit, Web.ApiError] {
  if not isValidCredentialName(req.name) {
    return Err(
      Web.badRequest(
        "name must be a valid environment variable name (letters, digits, underscore; no leading digit)"
      )
    )
  }
  if isReservedEnvName(req.name) {
    return Err(Web.badRequest("name is reserved by the runner and cannot be used as a credential"))
  }
  if req.value.length == 0 {
    return Err(Web.badRequest("value is required"))
  }
  if req.value.length > maxCredentialValueLen {
    return Err(Web.badRequest("value is too long (max 65536 characters)"))
  }
  val existed = match credentialNameExists(CloudAgents.Auth.requestUserScope(), req.name) {
    case Ok(b) -> b
    case Err(_) -> false
  }
  match putCredential(CloudAgents.Auth.requestUserScope(), req.name, req.value) {
    case Ok(_) -> {
      // The audit row names the credential, never its value.
      CloudAgents.SecurityEvents.recordRequestOk(
        if existed { CloudAgents.Audit.ActCredentialUpdate } else { CloudAgents.Audit.ActCredentialCreate },
        "credential:" + req.name
      )
      return Ok(())
    }
    case Err(e) -> return Err(Web.internalError("failed to store credential: " + credentialErrorMessage(e)))
  }
}

/// Delete a credential by name.
pub func deleteCredentialHandler(name: in String): Result[Unit, Web.ApiError] {
  if name.length == 0 {
    return Err(Web.badRequest("credential name is required"))
  }
  val affected = match deleteCredential(CloudAgents.Auth.requestUserScope(), name) {
    case Ok(n) -> n
    case Err(e) -> return Err(Web.internalError(CloudAgents.Db.dbErrorMessage(e)))
  }
  if affected == 0 {
    return Err(Web.notFound("credential not found"))
  }
  CloudAgents.SecurityEvents.recordRequestOk(CloudAgents.Audit.ActCredentialDelete, "credential:" + name)
  return Ok(())
}
