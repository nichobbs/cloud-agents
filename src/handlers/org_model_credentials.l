//! HTTP handlers for an organisation's stored model API keys (docs/org-model-credentials.md
//! sections 2.2, 2.3 and 2.8): `GET /api/orgs/{id}/model-credentials` lists the names,
//! `PUT /api/orgs/{id}/model-credentials/{name}` stores or replaces one value (this is rotation) and
//! `DELETE /api/orgs/{id}/model-credentials/{name}` revokes one name.
//!
//! Who: an active owner or admin of the organisation and nobody else. The operator token is refused
//! (decision Q1), a personal tenant reads as not found, a plain member is forbidden and a
//! non-member or suspended member sees not found (`PgStore.Orgs.requireModelCredentialManager`).
//! A hand-off token (`rf_`) is refused before it reaches a handler: these routes are not on its
//! allowlist (`CloudAgents.Handoff.classifyRoute`).
//!
//! The value: it arrives in the request body, is validated and encrypted by
//! `PgStore.TenantModelCredentials.putModelCredential`, and goes nowhere else. No response carries
//! it, a prefix of it, a suffix, a hash or the ciphertext; the listing never decrypts; no refusal
//! message echoes a name or a value the caller sent; no audit row records one. These handlers never
//! call the store's value reader: the only reader of a stored value is the model proxy's
//! authorisation service (a test pins it).
//!
//! The kill switch: setting and revoking are NOT blocked by a freeze (docs/org-model-credentials.md
//! section 2.3). A revoke is itself a brake, so refusing it during an incident would remove the
//! quickest containment an owner has, and storing a value delivers nothing: use is gated per
//! request at the proxy and per run at start (`Freezes.gate`), never at the route. Admission already
//! lets a frozen user or organisation call routes that do not start a run.
//!
//! Audit: `org_model_credential_set` and `org_model_credential_revoke`, written after the real
//! action, targeting `org:<id> name:<NAME>` and never a value. A refused permission attempt is a
//! failure row (as for the other organisation routes); a refused name or value is a failure row with
//! reason `invalid`. A name that is not on the allowlist is never written into a target (it could be
//! a key pasted into the URL by mistake), so such a row names the organisation only.
package CloudAgents.OrgModelCredentialHandlers

import Std.Core
import Web
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.Db
import CloudAgents.Orgs
import CloudAgents.OrgModelCredentials
import CloudAgents.Pg
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.TenantModelCredentials
import CloudAgents.Repository
import CloudAgents.Scope
import CloudAgents.SecurityEvents
import CloudAgents.Streaming

@generate(Json)
pub record PutModelCredentialRequest {
  pub value: String
}

func str(s: in String): String {
  return "\"" + CloudAgents.Streaming.jsonEscape(s) + "\""
}

func commaJoin(parts: in slice[String]): String {
  var acc = ""
  var i = 0
  while i < parts.length.toInt() {
    if i > 0 {
      acc = acc + ","
    }
    acc = acc + parts[i]
    i = i + 1
  }
  return acc
}

func dbError(e: in CloudAgents.Db.DbError): Web.ApiError {
  println("ERROR: organisation model credential store: " + CloudAgents.Db.dbErrorMessage(e))
  return Web.internalError("database unavailable")
}

/// A stored key as the API shows it: its name and who last wrote it, never a value.
pub func credentialJson(c: in CloudAgents.PgStore.TenantModelCredentials.ModelCredentialName): String {
  return "{\"name\":" + str(c.name) + ",\"updatedAt\":" + str(c.updatedAt) + ",\"updatedBy\":" + str(c.updatedBy) + "}"
}

/// The audit target for `name` in `orgId`: the name only when it is one of the storable names, so a
/// string the caller typed into the URL never reaches a row.
pub func targetFor(orgId: in String, name: in String): String {
  if CloudAgents.OrgModelCredentials.isStorableName(name) {
    return "org:" + orgId + " name:" + name
  }
  return "org:" + orgId
}

func allowedNamesText(): String {
  var acc = ""
  for n in CloudAgents.OrgModelCredentials.storableNames() {
    acc = if acc.length == 0 then n else acc + ", " + n
  }
  return acc
}

/// The caller's scope in `orgId` when they may manage its model keys, or the failure.
func managerScope(orgId: in String): Result[CloudAgents.Pg.TenantScope, CloudAgents.PgStore.Orgs.OrgFailure] {
  val userId = CloudAgents.Auth.currentUserId()
  CloudAgents.PgStore.Orgs.requireModelCredentialManager(userId, orgId, CloudAgents.SecurityEvents.isOperatorRequest())?
  return Ok(value = CloudAgents.Scope.TenantScope(tenantId = orgId, userId = userId))
}

/// `managerScope` for a change, recording a permission refusal as `action`.
func managerScopeAudited(
  orgId: in String, name: in String, action: in CloudAgents.Audit.Action
): Result[CloudAgents.Pg.TenantScope, Web.ApiError] {
  return match managerScope(orgId) {
    case Ok(sc) -> Ok(value = sc)
    case Err(f) -> {
      if CloudAgents.SecurityEvents.isPermissionRefusal(f) {
        CloudAgents.SecurityEvents.recordOrgRefusal(orgId, action, targetFor(orgId, name), f)
      }
      Err(error = CloudAgents.Orgs.apiErrorOf(f))
    }
  }
}

/// A refused name or value: a failure row (reason `invalid`) and a 400 whose message is fixed text.
func invalidRequest(orgId: in String, name: in String, action: in CloudAgents.Audit.Action, message: in String): Web.ApiError {
  CloudAgents.SecurityEvents.record(
    orgId, CloudAgents.SecurityEvents.actorLabel(CloudAgents.Auth.currentUserId()), action, targetFor(orgId, name),
    CloudAgents.Audit.OutFailure, CloudAgents.Audit.RsInvalid
  )
  return Web.badRequest(message)
}

/// The fixed message for a refused name (never the name).
pub func nameMessage(code: in String): String {
  if code == "subscription_login" {
    return "a subscription login cannot be stored as an organisation model key"
  }
  return "this name cannot be stored as an organisation model key (allowed: " + allowedNamesText() + ")"
}

/// The fixed message for a refusal code of the store (never the name or the value).
pub func refusalMessage(code: in String): String {
  if code == "value_empty" {
    return "value is required"
  }
  if code == "value_too_long" {
    return "value is too long (max " + toString(CloudAgents.OrgModelCredentials.maxValueLength()) + " characters)"
  }
  if code == "value_control_characters" {
    return "value must not contain control characters"
  }
  if code.startsWith("name_") {
    return nameMessage(code.substring(5, code.length.toInt() - 5))
  }
  return "the key could not be stored"
}

/// `GET /api/orgs/{id}/model-credentials`: the names the organisation has stored, with when and by
/// whom each was last written. Owner or admin only. Never decrypts and never returns a value.
pub func listModelCredentialsHandler(orgId: in String): Result[String, Web.ApiError] {
  val sc = match managerScope(orgId) {
    case Ok(s) -> s
    case Err(f) -> return Err(error = CloudAgents.Orgs.apiErrorOf(f))
  }
  val names = match CloudAgents.PgStore.TenantModelCredentials.listNames(sc) {
    case Ok(v) -> v
    case Err(e) -> return Err(error = dbError(e))
  }
  var parts: slice[String] = []
  for n in names {
    parts = parts.append(credentialJson(n))
  }
  return Ok(value = "{\"credentials\":[" + commaJoin(parts) + "]}")
}

/// `PUT /api/orgs/{id}/model-credentials/{name}`: store or replace the value under `name`, one atomic
/// upsert. The answer is the name's listing entry; the value is never echoed. Owner or admin only.
pub func putModelCredentialHandler(orgId: in String, name: in String, req: in PutModelCredentialRequest): Result[String, Web.ApiError] {
  val action = CloudAgents.Audit.ActOrgModelCredentialSet
  val sc = managerScopeAudited(orgId, name, action)?
  match CloudAgents.OrgModelCredentials.validateName(name) {
    case Ok(_) -> ()
    case Err(code) -> return Err(error = invalidRequest(orgId, name, action, nameMessage(code)))
  }
  val outcome = match CloudAgents.PgStore.TenantModelCredentials.putModelCredential(sc, name, req.value) {
    case Ok(o) -> o
    case Err(e) -> {
      println("ERROR: organisation model credential store: " + CloudAgents.Repository.credentialErrorMessage(e))
      return Err(error = Web.internalError("failed to store the model key"))
    }
  }
  if not outcome.stored {
    if outcome.refusal == "too_many_names" {
      CloudAgents.SecurityEvents.record(
        orgId, CloudAgents.SecurityEvents.actorLabel(sc.userId), action, targetFor(orgId, name), CloudAgents.Audit.OutFailure,
        CloudAgents.Audit.RsInvalid
      )
      return Err(
        error = Web.conflict(
          "this organisation already stores the most model keys allowed (" + toString(CloudAgents.OrgModelCredentials.maxNamesPerOrg()) +
            "); revoke one first"
        )
      )
    }
    return Err(error = invalidRequest(orgId, name, action, refusalMessage(outcome.refusal)))
  }
  CloudAgents.SecurityEvents.recordOrgOk(orgId, action, targetFor(orgId, name))
  val names = match CloudAgents.PgStore.TenantModelCredentials.listNames(sc) {
    case Ok(v) -> v
    case Err(e) -> return Err(error = dbError(e))
  }
  for n in names {
    if n.name == name {
      return Ok(value = credentialJson(n))
    }
  }
  return Err(error = Web.internalError("the stored key could not be read back"))
}

/// `DELETE /api/orgs/{id}/model-credentials/{name}`: revoke the name (delete its row). Owner or admin
/// only. A name with nothing stored is a 404 and writes no success row.
pub func revokeModelCredentialHandler(orgId: in String, name: in String): Result[Unit, Web.ApiError] {
  val action = CloudAgents.Audit.ActOrgModelCredentialRevoke
  val sc = managerScopeAudited(orgId, name, action)?
  match CloudAgents.OrgModelCredentials.validateName(name) {
    case Ok(_) -> ()
    case Err(code) -> return Err(error = invalidRequest(orgId, name, action, nameMessage(code)))
  }
  return match CloudAgents.PgStore.TenantModelCredentials.deleteModelCredential(sc, name) {
    case Ok(n) -> {
      if n == 0 {
        Err(error = Web.notFound("no such model key"))
      } else {
        CloudAgents.SecurityEvents.recordOrgOk(orgId, action, targetFor(orgId, name))
        Ok(value = ())
      }
    }
    case Err(e) -> Err(error = dbError(e))
  }
}
