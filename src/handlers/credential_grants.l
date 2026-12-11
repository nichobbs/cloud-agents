//! CloudAgents.CredentialGrantHandlers — `GET /api/sessions/{id}/credential-grants`: which
//! credentials each run of a session received (docs/runner-credentials.md D5). Read-only.
//!
//! The rows are the session's, in the tenant the request acts in. A caller sees the rows of
//! runs started by THEM, and an owner or admin of the organisation sees every member's. A
//! plain member sees no one else's runs. Names, sources, repositories and expiry only; no
//! value or token exists to return.
@runtime_checked
package CloudAgents.CredentialGrantHandlers

import Std.Core
import Web
import CloudAgents.Auth
import CloudAgents.Db
import CloudAgents.PgStore.CredentialGrants
import CloudAgents.PgStore.Orgs
import CloudAgents.Streaming

func str(s: in String): String {
  return "\"" + CloudAgents.Streaming.jsonEscape(s) + "\""
}

func rawOr(text: in String, fallback: in String): String {
  return if text.length.toInt() == 0 { fallback } else { text }
}

/// Whether `role` may see other members' runs.
pub func mayViewOthers(role: in String): Bool {
  return role == "owner" or role == "admin"
}

/// The rows `callerId` may see: their own, or all of them for an owner or admin.
pub func visibleTo(
  rows: in slice[CloudAgents.PgStore.CredentialGrants.StoredGrant], callerId: in String, role: in String
): slice[CloudAgents.PgStore.CredentialGrants.StoredGrant] {
  var acc: slice[CloudAgents.PgStore.CredentialGrants.StoredGrant] = []
  for r in rows {
    if r.userId == callerId or mayViewOthers(role) {
      acc = acc.append(r)
    }
  }
  return acc
}

func grantJson(g: in CloudAgents.PgStore.CredentialGrants.StoredGrant): String {
  return "{\"id\":" + str(g.id) + ",\"occurredAt\":" + str(g.occurredAt) + ",\"runSeq\":" + toString(g.runSeq) + ",\"userId\":" +
    str(g.userId) +
    ",\"harness\":" +
    str(g.harness) +
    ",\"mode\":" +
    str(g.mode) +
    ",\"credentialNames\":" +
    rawOr(g.credentialNames, "[]") +
    ",\"repoSource\":" +
    str(g.repoSource) +
    ",\"appRepos\":" +
    rawOr(g.appRepos, "[]") +
    ",\"appPermissions\":" +
    rawOr(g.appPermissions, "{}") +
    ",\"appTokenExpiresAt\":" +
    str(g.appTokenExpiresAt) +
    ",\"installationId\":" +
    str(g.installationId) +
    ",\"appFallback\":" +
    str(g.appFallback) +
    ",\"modelSource\":" +
    str(g.modelSource) +
    ",\"digest\":" +
    str(g.grantDigest) +
    "}"
}

/// The list as the JSON the endpoint returns.
pub func grantsJson(rows: in slice[CloudAgents.PgStore.CredentialGrants.StoredGrant]): String {
  var parts = ""
  var first = true
  for r in rows {
    val item = grantJson(r)
    parts = if first { item } else { parts + "," + item }
    first = false
  }
  return "{\"grants\":[" + parts + "]}"
}

/// GET /api/sessions/{id}/credential-grants.
pub func listGrantsHandler(sessionId: in String): Result[String, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val callerId = CloudAgents.Auth.currentUserId()
  val rows = match CloudAgents.PgStore.CredentialGrants.listForSession(sessionId, sc.tenantId) {
    case Ok(v) -> v
    case Err(e) -> {
      println("ERROR: could not read credential grants: " + CloudAgents.Db.dbErrorMessage(e))
      return Err(error = Web.internalError("database unavailable"))
    }
  }
  // Only a caller who might see someone else's rows needs the role.
  var role = ""
  var anyoneElses = false
  for r in rows {
    if r.userId != callerId {
      anyoneElses = true
    }
  }
  if anyoneElses {
    role = match CloudAgents.PgStore.Orgs.activeRoleOf(callerId, sc.tenantId) {
      case Ok(r) -> r
      case Err(e) -> {
        println("ERROR: could not read the caller's role: " + CloudAgents.Db.dbErrorMessage(e))
        return Err(error = Web.internalError("database unavailable"))
      }
    }
  }
  return Ok(value = grantsJson(visibleTo(rows, callerId, role)))
}
