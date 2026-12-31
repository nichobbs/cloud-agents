//! HTTP handlers for organisations (docs/phase11-postgres-tenancy.md §6.3,
//! §6.4): list the caller's organisations, create a native organisation,
//! manage its members and invitations, and accept an invitation. Storage and
//! authorisation live in CloudAgents.PgStore.Orgs; these handlers read the
//! caller's identity once at entry and shape the JSON.
package CloudAgents.Orgs

import Std.Core
import Web
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.SecurityEvents
import CloudAgents.Scope
import CloudAgents.Streaming
import CloudAgents.PgStore.Orgs
import CloudAgents.Pg
import CloudAgents.Repository
import CloudAgents.Db
import CloudAgents.GitHubApp
import CloudAgents.PgStore.TenantGithubApps
import CloudAgents.RunnerCredentials
import CloudAgents.IngressRegistry
import CloudAgents.PlatformMint

@generate(Json)
pub record CreateOrgRequest {
  pub name: String
}

@generate(Json)
pub record SetRoleRequest {
  pub role: String
}

@generate(Json)
pub record CreateInvitationRequest {
  pub githubLogin: String
  pub role: String
}

@generate(Json)
pub record SetGraphIngestTokenRequest {
  pub token: String
}

@generate(Json)
pub record SetIngressKeyRequest {
  pub key: String
}

@generate(Json)
pub record SetPlatformMintKeyRequest {
  pub key: String
}

@generate(Json)
pub record SetGithubAppRequest {
  pub appId: String
  pub privateKey: String
  pub requireTokens: Bool
  pub strictIsolation: Bool
}

@generate(Json)
pub record AcceptInvitationRequest {
  pub token: String
}

pub func apiErrorOf(f: in CloudAgents.PgStore.Orgs.OrgFailure): Web.ApiError {
  return match f {
    case Db(e) -> {
      println("ERROR: organisation store: " + CloudAgents.PgStore.Orgs.orgFailureMessage(f))
      Web.internalError("database unavailable")
    }
    case Forbidden(m) -> Web.forbidden(m)
    case NotFound(m) -> Web.notFound(m)
    case Invalid(m) -> Web.badRequest(m)
    case Conflict(m) -> Web.conflict(m)
  }
}

/// Record a refused organisation operation when the refusal is about permission
/// (not a malformed request or a store failure), so permission probing leaves a
/// trace. `orgId` is `""` when the operation names no organisation.
func auditRefusal(orgId: in String, action: in CloudAgents.Audit.Action, target: in String, f: in CloudAgents.PgStore.Orgs.OrgFailure): Unit {
  if CloudAgents.SecurityEvents.isPermissionRefusal(f) {
    CloudAgents.SecurityEvents.recordOrgRefusal(orgId, action, target, f)
  }
  return ()
}

func str(s: in String): String {
  return "\"" + CloudAgents.Streaming.jsonEscape(s) + "\""
}

func boolJson(b: in Bool): String {
  return if b { "true" } else { "false" }
}

pub func orgJson(o: in CloudAgents.PgStore.Orgs.Org): String {
  return "{\"id\":" + str(o.id) + ",\"name\":" + str(o.name) + ",\"kind\":" + str(o.kind) + ",\"role\":" + str(o.role) +
    ",\"source\":" +
    str(o.source) +
    ",\"suspended\":" +
    boolJson(o.suspended) +
    "}"
}

func memberJson(m: in CloudAgents.PgStore.Orgs.Member): String {
  return "{\"userId\":" + str(m.userId) + ",\"githubLogin\":" + str(m.githubLogin) + ",\"role\":" + str(m.role) +
    ",\"source\":" +
    str(m.source) +
    ",\"suspended\":" +
    boolJson(m.suspended) +
    "}"
}

func invitationJson(i: in CloudAgents.PgStore.Orgs.Invitation): String {
  return "{\"id\":" + str(i.id) + ",\"githubLogin\":" + str(i.githubLogin) + ",\"role\":" + str(i.role) +
    ",\"createdAt\":" +
    str(i.createdAt) +
    ",\"expiresAt\":" +
    str(i.expiresAt) +
    "}"
}

func commaJoin(parts: in slice[String]): String {
  var acc = ""
  var first = true
  for p in parts {
    if not first {
      acc = acc + ","
    }
    acc = acc + p
    first = false
  }
  return acc
}

func okJson(): String {
  return "{\"ok\":true}"
}

/// `GET /api/orgs`: the caller's organisations, personal first.
pub func listOrgsHandler(): Result[String, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  val orgs = match CloudAgents.PgStore.Orgs.listOrgs(userId) {
    case Ok(v) -> v
    case Err(f) -> return Err(apiErrorOf(f))
  }
  var parts: slice[String] = []
  for o in orgs {
    parts = parts.append(orgJson(o))
  }
  return Ok(
    value = "{\"personal\":" + str(CloudAgents.Scope.personalTenantId(userId)) + ",\"orgs\":[" + commaJoin(parts) +
      "]}"
  )
}

/// `POST /api/orgs`: create a native organisation owned by the caller.
pub func createOrgHandler(req: in CreateOrgRequest): Result[String, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  return match CloudAgents.PgStore.Orgs.createNativeOrg(userId, req.name) {
    case Ok(o) -> {
      CloudAgents.SecurityEvents.recordOrgOk(o.id, CloudAgents.Audit.ActOrgCreate, "org:" + o.id)
      Ok(value = "{\"org\":" + orgJson(o) + "}")
    }
    case Err(f) -> Err(apiErrorOf(f))
  }
}

/// `GET /api/orgs/{id}/members`.
pub func listMembersHandler(orgId: in String): Result[String, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  val members = match CloudAgents.PgStore.Orgs.listMembers(userId, orgId) {
    case Ok(v) -> v
    case Err(f) -> return Err(apiErrorOf(f))
  }
  var parts: slice[String] = []
  for m in members {
    parts = parts.append(memberJson(m))
  }
  return Ok(value = "{\"members\":[" + commaJoin(parts) + "]}")
}

/// `POST /api/orgs/{id}/members/{userId}`: change a member's role.
pub func setRoleHandler(orgId: in String, targetId: in String, req: in SetRoleRequest): Result[String, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  val target = "user:" + targetId + " role:" + req.role
  return match CloudAgents.PgStore.Orgs.setMemberRole(userId, orgId, targetId, req.role) {
    case Ok(_) -> {
      CloudAgents.SecurityEvents.recordOrgOk(orgId, CloudAgents.Audit.ActOrgMemberRoleChange, target)
      Ok(value = okJson())
    }
    case Err(f) -> {
      auditRefusal(orgId, CloudAgents.Audit.ActOrgMemberRoleChange, target, f)
      Err(apiErrorOf(f))
    }
  }
}

/// `DELETE /api/orgs/{id}/members/{userId}`: remove a member, or leave.
pub func removeMemberHandler(orgId: in String, targetId: in String): Result[String, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  val target = "user:" + targetId
  return match CloudAgents.PgStore.Orgs.removeMember(userId, orgId, targetId) {
    case Ok(_) -> {
      CloudAgents.SecurityEvents.recordOrgOk(orgId, CloudAgents.Audit.ActOrgMemberRemove, target)
      Ok(value = okJson())
    }
    case Err(f) -> {
      auditRefusal(orgId, CloudAgents.Audit.ActOrgMemberRemove, target, f)
      Err(apiErrorOf(f))
    }
  }
}

/// `POST /api/orgs/{id}/invitations`. The token is in this response only.
pub func createInvitationHandler(orgId: in String, req: in CreateInvitationRequest): Result[String, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  val login = req.githubLogin.trim()
  return match CloudAgents.PgStore.Orgs.createInvitation(userId, orgId, login, req.role) {
    case Ok(c) -> {
      // The invitation's id and role are recorded; its token never is.
      CloudAgents.SecurityEvents.recordOrgOk(
        orgId, CloudAgents.Audit.ActOrgInvitationCreate, "invitation:" + c.invitation.id + " login:" + login + " role:" + req.role
      )
      Ok(
        value = "{\"invitation\":" + invitationJson(c.invitation) + ",\"token\":" + str(c.token) +
          "}"
      )
    }
    case Err(f) -> {
      auditRefusal(orgId, CloudAgents.Audit.ActOrgInvitationCreate, "login:" + login + " role:" + req.role, f)
      Err(apiErrorOf(f))
    }
  }
}

/// `GET /api/orgs/{id}/invitations`: pending invitations.
pub func listInvitationsHandler(orgId: in String): Result[String, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  val invs = match CloudAgents.PgStore.Orgs.listInvitations(userId, orgId) {
    case Ok(v) -> v
    case Err(f) -> return Err(apiErrorOf(f))
  }
  var parts: slice[String] = []
  for i in invs {
    parts = parts.append(invitationJson(i))
  }
  return Ok(value = "{\"invitations\":[" + commaJoin(parts) + "]}")
}

/// `DELETE /api/orgs/{id}/invitations/{invitationId}`.
pub func revokeInvitationHandler(orgId: in String, invitationId: in String): Result[String, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  val target = "invitation:" + invitationId
  return match CloudAgents.PgStore.Orgs.revokeInvitation(userId, orgId, invitationId) {
    case Ok(_) -> {
      CloudAgents.SecurityEvents.recordOrgOk(orgId, CloudAgents.Audit.ActOrgInvitationRevoke, target)
      Ok(value = okJson())
    }
    case Err(f) -> {
      auditRefusal(orgId, CloudAgents.Audit.ActOrgInvitationRevoke, target, f)
      Err(apiErrorOf(f))
    }
  }
}

/// `POST /api/invitations/accept`.
pub func acceptInvitationHandler(req: in AcceptInvitationRequest): Result[String, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  return match CloudAgents.PgStore.Orgs.acceptInvitation(userId, req.token.trim()) {
    case Ok(o) -> {
      CloudAgents.SecurityEvents.recordOrgOk(o.id, CloudAgents.Audit.ActOrgInvitationAccept, "org:" + o.id + " role:" + o.role)
      Ok(value = "{\"org\":" + orgJson(o) + "}")
    }
    case Err(f) -> {
      // The invitation token is never recorded, and an unknown or used one has no
      // organisation: this row has no tenant.
      auditRefusal("", CloudAgents.Audit.ActOrgInvitationAccept, "", f)
      Err(apiErrorOf(f))
    }
  }
}

/// Largest accepted graph-ingest token (an opaque bearer; cloud-agents does not interpret it).
pub val maxGraphIngestTokenLen = 4096

/// The scope an owner/admin acts under on `orgId`'s graph-ingest token, or the failure.
func graphIngestScope(orgId: in String): Result[CloudAgents.Pg.TenantScope, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  match CloudAgents.PgStore.Orgs.requireGraphIngestManager(userId, orgId) {
    case Ok(_) -> ()
    case Err(f) -> return Err(apiErrorOf(f))
  }
  return Ok(value = CloudAgents.Scope.TenantScope(tenantId = orgId, userId = userId))
}

/// The scope for SETTING or CLEARING the token, recording a permission refusal
/// as `action`.
func graphIngestScopeAudited(orgId: in String, action: in CloudAgents.Audit.Action): Result[CloudAgents.Pg.TenantScope, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  match CloudAgents.PgStore.Orgs.requireGraphIngestManager(userId, orgId) {
    case Ok(_) -> ()
    case Err(f) -> {
      auditRefusal(orgId, action, "org:" + orgId, f)
      return Err(apiErrorOf(f))
    }
  }
  return Ok(value = CloudAgents.Scope.TenantScope(tenantId = orgId, userId = userId))
}

func graphIngestStatusJson(updatedAt: in Option[String]): String {
  return match updatedAt {
    case Some(t) -> "{\"configured\":true,\"updatedAt\":" + str(t) + "}"
    case None -> "{\"configured\":false}"
  }
}

/// `GET /api/orgs/{id}/graph-ingest-token`: whether a token is set. Owner/admin
/// only. The token itself is never returned.
pub func getGraphIngestTokenHandler(orgId: in String): Result[String, Web.ApiError] {
  val sc = graphIngestScope(orgId)?
  return match CloudAgents.Repository.tenantGraphIngestTokenStatus(sc) {
    case Ok(s) -> Ok(value = graphIngestStatusJson(s))
    case Err(e) -> {
      println("ERROR: graph ingest token status: " + CloudAgents.Db.dbErrorMessage(e))
      Err(Web.internalError("database unavailable"))
    }
  }
}

/// `POST /api/orgs/{id}/graph-ingest-token`: set or replace the token (encrypted
/// at rest). Owner/admin only; the response never echoes it.
pub func setGraphIngestTokenHandler(orgId: in String, req: in SetGraphIngestTokenRequest): Result[String, Web.ApiError] {
  val sc = graphIngestScopeAudited(orgId, CloudAgents.Audit.ActGraphIngestTokenSet)?
  val token = req.token.trim()
  if token.length == 0 {
    return Err(Web.badRequest("token is required"))
  }
  if token.length > maxGraphIngestTokenLen {
    return Err(Web.badRequest("token is too long (max 4096 characters)"))
  }
  match CloudAgents.Repository.putTenantGraphIngestToken(token, sc) {
    case Ok(_) -> ()
    case Err(e) -> {
      println("ERROR: graph ingest token store: " + CloudAgents.Repository.credentialErrorMessage(e))
      return Err(Web.internalError("failed to store the graph ingest token"))
    }
  }
  CloudAgents.SecurityEvents.recordOrgOk(orgId, CloudAgents.Audit.ActGraphIngestTokenSet, "org:" + orgId)
  return getGraphIngestTokenHandler(orgId)
}

/// `DELETE /api/orgs/{id}/graph-ingest-token`: clear it (the env fallback then applies).
pub func clearGraphIngestTokenHandler(orgId: in String): Result[String, Web.ApiError] {
  val sc = graphIngestScopeAudited(orgId, CloudAgents.Audit.ActGraphIngestTokenClear)?
  return match CloudAgents.Repository.deleteTenantGraphIngestToken(sc) {
    case Ok(_) -> {
      CloudAgents.SecurityEvents.recordOrgOk(orgId, CloudAgents.Audit.ActGraphIngestTokenClear, "org:" + orgId)
      Ok(value = okJson())
    }
    case Err(e) -> {
      println("ERROR: graph ingest token clear: " + CloudAgents.Db.dbErrorMessage(e))
      Err(Web.internalError("database unavailable"))
    }
  }
}

// ─── The organisation's ingress-proxy key (docs/ingress-registry.md) ─────────
/// The scope an owner/admin acts under on `orgId`'s ingress key, recording a permission refusal as `action`.
func ingressKeyScope(orgId: in String, action: in CloudAgents.Audit.Action): Result[CloudAgents.Pg.TenantScope, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  match CloudAgents.PgStore.Orgs.requireIngressKeyManager(userId, orgId) {
    case Ok(_) -> ()
    case Err(f) -> {
      auditRefusal(orgId, action, "org:" + orgId, f)
      return Err(apiErrorOf(f))
    }
  }
  return Ok(value = CloudAgents.Scope.TenantScope(tenantId = orgId, userId = userId))
}

/// `GET /api/orgs/{id}/ingress-key`: whether a key is set, and whether the deployment points runs at a registry
/// proxy at all. Owner/admin only. The key itself is never returned.
pub func getIngressKeyHandler(orgId: in String): Result[String, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  match CloudAgents.PgStore.Orgs.requireIngressKeyManager(userId, orgId) {
    case Ok(_) -> ()
    case Err(f) -> return Err(apiErrorOf(f))
  }
  val sc = CloudAgents.Scope.TenantScope(tenantId = orgId, userId = userId)
  val active = CloudAgents.IngressRegistry.configuredUrl().length.toInt() > 0
  return match CloudAgents.Repository.tenantIngressKeyStatus(sc) {
    case Ok(Some(t)) -> Ok(value = "{\"configured\":true,\"updatedAt\":" + str(t) + ",\"proxyEnabled\":" + boolJson(active) + "}")
    case Ok(None) -> Ok(value = "{\"configured\":false,\"proxyEnabled\":" + boolJson(active) + "}")
    case Err(e) -> {
      println("ERROR: ingress key status: " + CloudAgents.Db.dbErrorMessage(e))
      Err(Web.internalError("database unavailable"))
    }
  }
}

/// `POST /api/orgs/{id}/ingress-key`: set or replace the key (encrypted at rest). Owner/admin only; the response
/// never echoes it.
pub func setIngressKeyHandler(orgId: in String, req: in SetIngressKeyRequest): Result[String, Web.ApiError] {
  val sc = ingressKeyScope(orgId, CloudAgents.Audit.ActIngressKeySet)?
  val key = req.key.trim()
  if key.length == 0 {
    return Err(Web.badRequest("key is required"))
  }
  if not CloudAgents.IngressRegistry.isValidKey(key) {
    return Err(Web.badRequest("key must be 1 to 4096 printable ASCII characters with no whitespace"))
  }
  match CloudAgents.Repository.putTenantIngressKey(key, sc) {
    case Ok(_) -> ()
    case Err(e) -> {
      println("ERROR: ingress key store: " + CloudAgents.Repository.credentialErrorMessage(e))
      return Err(Web.internalError("failed to store the ingress key"))
    }
  }
  CloudAgents.SecurityEvents.recordOrgOk(orgId, CloudAgents.Audit.ActIngressKeySet, "org:" + orgId)
  return getIngressKeyHandler(orgId)
}

/// `DELETE /api/orgs/{id}/ingress-key`: clear it. Later runs are not pointed at the registry proxy.
pub func clearIngressKeyHandler(orgId: in String): Result[String, Web.ApiError] {
  val sc = ingressKeyScope(orgId, CloudAgents.Audit.ActIngressKeyClear)?
  return match CloudAgents.Repository.deleteTenantIngressKey(sc) {
    case Ok(_) -> {
      CloudAgents.SecurityEvents.recordOrgOk(orgId, CloudAgents.Audit.ActIngressKeyClear, "org:" + orgId)
      Ok(value = okJson())
    }
    case Err(e) -> {
      println("ERROR: ingress key clear: " + CloudAgents.Db.dbErrorMessage(e))
      Err(Web.internalError("database unavailable"))
    }
  }
}

// ─── The organisation's platform mint key (docs/runner-credentials.md "Platform-minted tokens") ──────
/// The scope an owner/admin acts under on `orgId`'s platform mint key, recording a refusal as `action`.
func platformMintKeyScope(orgId: in String, action: in CloudAgents.Audit.Action): Result[CloudAgents.Pg.TenantScope, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  match CloudAgents.PgStore.Orgs.requirePlatformMintKeyManager(userId, orgId) {
    case Ok(_) -> ()
    case Err(f) -> {
      auditRefusal(orgId, action, "org:" + orgId, f)
      return Err(apiErrorOf(f))
    }
  }
  return Ok(value = CloudAgents.Scope.TenantScope(tenantId = orgId, userId = userId))
}

/// `GET /api/orgs/{id}/platform-mint-key`: whether a key is set, and whether the deployment has a platform to
/// ask at all (`CLOUD_AGENTS_PLATFORM_URL`). Owner/admin only. The key itself is never returned.
pub func getPlatformMintKeyHandler(orgId: in String): Result[String, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  match CloudAgents.PgStore.Orgs.requirePlatformMintKeyManager(userId, orgId) {
    case Ok(_) -> ()
    case Err(f) -> return Err(apiErrorOf(f))
  }
  val sc = CloudAgents.Scope.TenantScope(tenantId = orgId, userId = userId)
  val active = CloudAgents.PlatformMint.configuredUrl().length.toInt() > 0
  return match CloudAgents.Repository.tenantPlatformMintKeyStatus(sc) {
    case Ok(Some(t)) -> Ok(value = "{\"configured\":true,\"updatedAt\":" + str(t) + ",\"platformEnabled\":" + boolJson(active) + "}")
    case Ok(None) -> Ok(value = "{\"configured\":false,\"platformEnabled\":" + boolJson(active) + "}")
    case Err(e) -> {
      println("ERROR: platform mint key status: " + CloudAgents.Db.dbErrorMessage(e))
      Err(Web.internalError("database unavailable"))
    }
  }
}

/// `POST /api/orgs/{id}/platform-mint-key`: set or replace the key (encrypted at rest). Owner/admin only; the
/// response never echoes it.
pub func setPlatformMintKeyHandler(orgId: in String, req: in SetPlatformMintKeyRequest): Result[String, Web.ApiError] {
  val sc = platformMintKeyScope(orgId, CloudAgents.Audit.ActPlatformMintKeySet)?
  val key = req.key.trim()
  if key.length == 0 {
    return Err(Web.badRequest("key is required"))
  }
  if not CloudAgents.PlatformMint.isValidKey(key) {
    return Err(Web.badRequest("key must be 1 to 4096 printable ASCII characters with no whitespace"))
  }
  match CloudAgents.Repository.putTenantPlatformMintKey(key, sc) {
    case Ok(_) -> ()
    case Err(e) -> {
      println("ERROR: platform mint key store: " + CloudAgents.Repository.credentialErrorMessage(e))
      return Err(Web.internalError("failed to store the platform mint key"))
    }
  }
  CloudAgents.SecurityEvents.recordOrgOk(orgId, CloudAgents.Audit.ActPlatformMintKeySet, "org:" + orgId)
  return getPlatformMintKeyHandler(orgId)
}

/// `DELETE /api/orgs/{id}/platform-mint-key`: clear it. Later runs skip the platform step.
pub func clearPlatformMintKeyHandler(orgId: in String): Result[String, Web.ApiError] {
  val sc = platformMintKeyScope(orgId, CloudAgents.Audit.ActPlatformMintKeyClear)?
  return match CloudAgents.Repository.deleteTenantPlatformMintKey(sc) {
    case Ok(_) -> {
      CloudAgents.SecurityEvents.recordOrgOk(orgId, CloudAgents.Audit.ActPlatformMintKeyClear, "org:" + orgId)
      Ok(value = okJson())
    }
    case Err(e) -> {
      println("ERROR: platform mint key clear: " + CloudAgents.Db.dbErrorMessage(e))
      Err(Web.internalError("database unavailable"))
    }
  }
}

// ─── The organisation's own GitHub App (docs/tenant-github-apps.md) ──────────
/// Largest accepted private key (a PEM RSA key is under 4 KiB).
pub val maxGithubAppKeyLen = 8192

/// The scope an owner/admin acts under on `orgId`'s GitHub App, or the failure.
func githubAppScope(orgId: in String): Result[CloudAgents.Pg.TenantScope, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  match CloudAgents.PgStore.Orgs.requireGithubAppManager(userId, orgId) {
    case Ok(_) -> ()
    case Err(f) -> return Err(apiErrorOf(f))
  }
  return Ok(value = CloudAgents.Scope.TenantScope(tenantId = orgId, userId = userId))
}

/// The scope for SETTING or CLEARING the App, recording a permission refusal as `action`.
func githubAppScopeAudited(orgId: in String, action: in CloudAgents.Audit.Action): Result[CloudAgents.Pg.TenantScope, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  match CloudAgents.PgStore.Orgs.requireGithubAppManager(userId, orgId) {
    case Ok(_) -> ()
    case Err(f) -> {
      auditRefusal(orgId, action, "org:" + orgId, f)
      return Err(apiErrorOf(f))
    }
  }
  return Ok(value = CloudAgents.Scope.TenantScope(tenantId = orgId, userId = userId))
}

func githubAppStatusJson(s: in Option[CloudAgents.PgStore.TenantGithubApps.TenantGithubAppStatus]): String {
  return match s {
    case Some(v) -> "{\"configured\":true,\"appId\":" + str(v.appId) + ",\"requireTokens\":" +
      (if v.requireTokens { "true" } else { "false" }) + ",\"strictIsolation\":" +
      (if v.strictIsolation { "true" } else { "false" }) + ",\"updatedAt\":" + str(v.updatedAt) + "}"
    case None -> "{\"configured\":false}"
  }
}

/// The App status, or a database failure.
func getGithubAppFor(sc: in CloudAgents.Pg.TenantScope): Result[String, Web.ApiError] {
  return match CloudAgents.Repository.tenantGithubAppStatus(sc) {
    case Ok(s) -> Ok(value = githubAppStatusJson(s))
    case Err(e) -> {
      println("ERROR: github app status: " + CloudAgents.Db.dbErrorMessage(e))
      Err(Web.internalError("database unavailable"))
    }
  }
}

/// `GET /api/orgs/{id}/github-app`: whether the organisation has its own App. Owner/admin
/// only. The key is never returned.
pub func getGithubAppHandler(orgId: in String): Result[String, Web.ApiError] {
  val sc = githubAppScope(orgId)?
  return getGithubAppFor(sc)
}

/// Validate, check against GitHub, store and audit an App in `sc`'s tenant; `target` is the
/// audit target. A definite GitHub rejection or an id/key mismatch is a 400 and stores nothing;
/// an unreachable GitHub stores the App and the answer says `verified:false` with a note.
func storeGithubApp(
  sc: in CloudAgents.Pg.TenantScope, target: in String, req: in SetGithubAppRequest, port: in CloudAgents.GitHubApp.GitHubPort
): Result[String, Web.ApiError] {
  val appId = req.appId.trim()
  val pem = req.privateKey.replace("\\n", "\n").trim()
  if not CloudAgents.RunnerCredentials.isValidAppId(appId) {
    return Err(Web.badRequest("appId is not a valid GitHub App id"))
  }
  if pem.length == 0 {
    return Err(Web.badRequest("privateKey is required"))
  }
  if pem.length > maxGithubAppKeyLen {
    return Err(Web.badRequest("privateKey is too long (max 8192 characters)"))
  }
  val cfg = CloudAgents.GitHubApp.AppConfig(appId = appId, keyPem = pem)
  match CloudAgents.GitHubApp.selfCheck(cfg) {
    case Ok(_) -> ()
    case Err(_) -> return Err(Web.badRequest("privateKey is not a usable PEM RSA private key"))
  }
  var verified = false
  var note = ""
  match CloudAgents.GitHubApp.checkAppLive(port, cfg, CloudAgents.Repository.nowMillisLong() / 1000.toLong()) {
    case AppVerified -> {
      verified = true
    }
    case AppRejected(message) -> return Err(Web.badRequest(message))
    case AppMismatch -> return Err(Web.badRequest("the private key belongs to a different GitHub App than this id"))
    case AppUnverified(message) -> {
      note = message
    }
  }
  match CloudAgents.Repository.putTenantGithubApp(appId, pem, req.requireTokens, req.strictIsolation, sc) {
    case Ok(_) -> ()
    case Err(e) -> {
      println("ERROR: github app store: " + CloudAgents.Repository.credentialErrorMessage(e))
      return Err(Web.internalError("failed to store the GitHub App"))
    }
  }
  CloudAgents.SecurityEvents.recordOrgOk(sc.tenantId, CloudAgents.Audit.ActGithubAppSet, target)
  val status = getGithubAppFor(sc)?
  // `status` ends with "}": add the check outcome as two more fields.
  val body = status.substring(0, status.length.toInt() - 1)
  return Ok(value = body + ",\"verified\":" + (if verified { "true" } else { "false" }) + ",\"verifyNote\":" + str(note) + "}")
}

/// `POST /api/orgs/{id}/github-app`: set or replace the App, checked against GitHub. The id
/// must be a valid App id and the key a PEM RSA key that signs and verifies a test JWT; the
/// key is encrypted at rest and the response never echoes it. Owner/admin only.
pub func setGithubAppHandlerWith(
  orgId: in String, req: in SetGithubAppRequest, port: in CloudAgents.GitHubApp.GitHubPort
): Result[String, Web.ApiError] {
  val sc = githubAppScopeAudited(orgId, CloudAgents.Audit.ActGithubAppSet)?
  return storeGithubApp(sc, "org:" + orgId, req, port)
}

pub func setGithubAppHandler(orgId: in String, req: in SetGithubAppRequest): Result[String, Web.ApiError] {
  return setGithubAppHandlerWith(orgId, req, CloudAgents.GitHubApp.RealGitHubPort())
}

func clearGithubAppFor(sc: in CloudAgents.Pg.TenantScope, target: in String): Result[String, Web.ApiError] {
  return match CloudAgents.Repository.deleteTenantGithubApp(sc) {
    case Ok(_) -> {
      CloudAgents.SecurityEvents.recordOrgOk(sc.tenantId, CloudAgents.Audit.ActGithubAppClear, target)
      Ok(value = okJson())
    }
    case Err(e) -> {
      println("ERROR: github app clear: " + CloudAgents.Db.dbErrorMessage(e))
      Err(Web.internalError("database unavailable"))
    }
  }
}

/// `DELETE /api/orgs/{id}/github-app`: remove it (runs then use the platform App or the
/// vault token). Owner/admin only.
pub func clearGithubAppHandler(orgId: in String): Result[String, Web.ApiError] {
  val sc = githubAppScopeAudited(orgId, CloudAgents.Audit.ActGithubAppClear)?
  return clearGithubAppFor(sc, "org:" + orgId)
}

// ─── The user's own GitHub App, for their personal tenant ────────────────────
// The same table and broker, keyed on `personal:<user id>`: only the caller can reach their
// own personal tenant, so there is no membership check.
func personalAppScope(): CloudAgents.Pg.TenantScope {
  return CloudAgents.Pg.personalScope(CloudAgents.Auth.currentUserId())
}

/// `GET /api/me/github-app`.
pub func getMyGithubAppHandler(): Result[String, Web.ApiError] {
  return getGithubAppFor(personalAppScope())
}

/// `POST /api/me/github-app`, with the same checks as the organisation's.
pub func setMyGithubAppHandlerWith(
  req: in SetGithubAppRequest, port: in CloudAgents.GitHubApp.GitHubPort
): Result[String, Web.ApiError] {
  return storeGithubApp(personalAppScope(), "personal", req, port)
}

pub func setMyGithubAppHandler(req: in SetGithubAppRequest): Result[String, Web.ApiError] {
  return setMyGithubAppHandlerWith(req, CloudAgents.GitHubApp.RealGitHubPort())
}

/// `DELETE /api/me/github-app`.
pub func clearMyGithubAppHandler(): Result[String, Web.ApiError] {
  return clearGithubAppFor(personalAppScope(), "personal")
}
