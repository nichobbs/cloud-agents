//! Phase 6 (docs/phase6-mcp-callbacks.md): the in-container MCP shim's host
//! endpoints — permission requests, user questions, and progress reports.
//!
//! Two authentication modes on the same session, distinguished by route shape
//! (see CloudAgents.Auth.isContainerCallbackRoute, which routes AuthMiddleware
//! around the endpoints below entirely):
//!
//!   - Container-originated (create a request/question, poll for a decision,
//!     report progress): authenticated with the session's own callback
//!     bearer token (authorizeCallbackToken below), never the user's
//!     OAuth/static token. Minted at container creation in
//!     CloudAgents.Docker, gated by CLOUD_AGENTS_MCP_CALLBACKS.
//!   - User-originated (answer a pending request/question from the UI): flows
//!     through the normal AuthMiddleware bearer check, then an explicit
//!     session-ownership lookup here (CloudAgents.SessionStore.getSession,
//!     owner-scoped by CloudAgents.Auth.currentUserId()) — the same pattern
//!     every other session sub-resource handler in sessions.l/interactions.l
//!     uses.
package CloudAgents.Callbacks

import Std.Core
import Std.Collections
import Std.Errors
import Std.File
import Std.Uuid
import Web
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.SecurityEvents
import CloudAgents.Pg
import CloudAgents.Repository
import CloudAgents.Scope
import CloudAgents.RepoKey
import CloudAgents.PgStore.Freezes
import CloudAgents.RunnerBroker
import CloudAgents.RunnerCredentials
import CloudAgents.SessionStore
import CloudAgents.Db
import CloudAgents.Text
import extern System.Environment as Env
import extern System.String as DotNetString

// Caps below are checked with withinMaxByteLength, not withinMaxLength,
// wherever the field is free text or JSON that could hold multi-byte UTF-8
// (a char-count check alone lets such a payload land up to ~4x over the
// stated budget, #64/#566) — except maxToolNameLen/maxSecretNameLen/
// maxArtifactMimeTypeLen (narrow-charset identifiers, where char vs byte
// doesn't matter) and maxArtifactBase64Len (base64 is pure ASCII by
// construction, so char count and byte count are always equal).
val maxToolNameLen = 256

val maxInputJsonLen = 65536

val maxQuestionLen = 8192

val maxOptionsJsonLen = 8192

val maxNoteLen = 8192

val maxAnswerLen = 8192

val maxProgressSummaryLen = 4096

func dbError(e: in CloudAgents.Db.DbError): Web.ApiError {
  return Web.internalError(CloudAgents.Db.dbErrorMessage(e))
}

/// Host-side fail-closed timeout (docs/phase6 §3 step 4): a still-pending
/// request/question is auto-decided once it has been pending at least this
/// long. Overridable via CLOUD_AGENTS_CALLBACK_TIMEOUT_MS so tests can shrink
/// it to 0 instead of sleeping ten real minutes; defaults to the shim's own
/// documented default (10 minutes) as a host-side backstop in case the shim
/// never enforces its own client-side timeout.
pub func callbackTimeoutMillis(): Long {
  val raw = Env.GetEnvironmentVariable("CLOUD_AGENTS_CALLBACK_TIMEOUT_MS")
  if DotNetString.IsNullOrEmpty(raw) {
    return 600000.toLong()
  }
  val n = tryParseMillis(raw)
  if n < 0 {
    return 600000.toLong()
  }
  return n.toLong()
}

func digitValue(c: in String): Int {
  if c == "0" {
    return 0
  }
  if c == "1" {
    return 1
  }
  if c == "2" {
    return 2
  }
  if c == "3" {
    return 3
  }
  if c == "4" {
    return 4
  }
  if c == "5" {
    return 5
  }
  if c == "6" {
    return 6
  }
  if c == "7" {
    return 7
  }
  if c == "8" {
    return 8
  }
  if c == "9" {
    return 9
  }
  return -1
}

/// Parse a run of decimal digits (only) into an Int, or -1 for anything else
/// (empty, too long, non-digit) — mirrors CloudAgents.Handlers.parseOutputOffset.
/// Bounded to 9 digits so the value fits comfortably in Int (realistic
/// timeouts are minutes, not decades of milliseconds); this only ever reads
/// an operator-set env var, never client input.
func tryParseMillis(s: in String): Int {
  if s.length == 0 or s.length > 9 {
    return -1
  }
  var n = 0
  var i = 0
  while i < s.length {
    val d = digitValue(s.substring(i, 1))
    if d < 0 {
      return -1
    }
    n = n * 10 + d
    i = i + 1
  }
  return n
}

/// Whether `s` is empty (unspecified) or a decimal 0..100. Used to validate
/// report_progress's optional percentComplete.
func isValidPercent(s: in String): Bool {
  if s.length == 0 {
    return true
  }
  if s.length > 3 {
    return false
  }
  var n = 0
  var i = 0
  while i < s.length {
    val d = digitValue(s.substring(i, 1))
    if d < 0 {
      return false
    }
    n = n * 10 + d
    i = i + 1
  }
  return n >= 0 and n <= 100
}

/// Verify the Authorization bearer header carries THIS session's callback
/// token. 404 for an unknown session (mirrors every other session
/// sub-resource route); 401 for a missing/wrong bearer, or for a session that
/// exists but never minted a token (callbacks disabled for it) — both map to
/// the same "invalid callback token" response so a probing container can't
/// distinguish "wrong token" from "callbacks aren't on" for this session.
///
/// On success, returns the scope the container's calls run under: the
/// session's tenant and owner, from its route (spec §5.2). It is the only
/// scope a container-originated handler may use.
/// A refused callback bearer is an authentication failure for the audit trail
/// (docs/security-events.md): the mechanism is the callback token, the reason
/// "missing" when no usable bearer came and "invalid" otherwise. The presented
/// value is never recorded. Successful callbacks are not recorded: containers
/// poll constantly, and the actions that matter (secret delivery) record
/// themselves.
func recordCallbackAuthFailure(sessionId: in String, authHeaderValue: in String): Unit {
  val reason = match CloudAgents.Auth.extractBearerToken(authHeaderValue) {
    case Some(_) -> CloudAgents.Audit.RsInvalid
    case None -> CloudAgents.Audit.reasonForNoBearer(authHeaderValue.length > 0)
  }
  CloudAgents.SecurityEvents.recordAuthFailure(CloudAgents.Audit.MechCallbackToken, reason, "", "", "session:" + sessionId)
  return ()
}

func authorizeCallbackToken(
  sessionId: in String, authHeaderValue: in String
): Result[CloudAgents.Pg.TenantScope, Web.ApiError] {
  val storedHash = match CloudAgents.SessionStore.callbackTokenHashForSession(sessionId) {
    case Ok(Some(t)) -> t
    case Ok(None) -> {
      recordCallbackAuthFailure(sessionId, authHeaderValue)
      return Err(Web.notFound("Session not found"))
    }
    case Err(e) -> return Err(dbError(e))
  }
  if not CloudAgents.Auth.authorizeCallback(authHeaderValue, storedHash) {
    recordCallbackAuthFailure(sessionId, authHeaderValue)
    return Err(Web.unauthorized("invalid callback token"))
  }
  return match CloudAgents.SessionStore.sessionRouteScope(sessionId) {
    case Ok(Some(sc)) -> Ok(sc)
    case Ok(None) -> Err(Web.notFound("Session not found"))
    case Err(e) -> Err(dbError(e))
  }
}

/// The session a permission request/question belongs to, owner-checked
/// against the CURRENT (human, normally-authenticated) caller. Used by the
/// answer handlers below. 404 both when the session doesn't exist and when it
/// exists but belongs to someone else — getSession is already owner-scoped by
/// CloudAgents.Auth.currentUserId(), so both cases look identical here, the
/// same non-leaking shape every other owner-scoped lookup in this codebase
/// has.
func requireOwnedSession(sessionId: in String): Result[Unit, Web.ApiError] {
  match getSession(sessionId, CloudAgents.Auth.requestScope()) {
    case Ok(Some(_)) -> return Ok(())
    case Ok(None) -> return Err(Web.notFound("Session not found"))
    case Err(e) -> return Err(dbError(e))
  }
}

// ─── Permission requests ──────────────────────────────────────────────────────
@generate(Json)
pub record CreatePermissionRequestRequest {
  pub toolName: String
  pub inputJson: String
}

@generate(Json)
pub record CreatePermissionRequestResponse {
  pub id: String
  pub status: String
}

@generate(Json)
pub record PermissionDecision {
  pub status: String
  pub updatedInputJson: String
  pub note: String
}

@generate(Json)
pub record AnswerPermissionRequestRequest {
  pub decision: String
  pub note: String
  pub updatedInputJson: String
}

/// POST /api/sessions/{id}/callbacks/permission — container-originated.
/// Creates a pending permission request, unless an allow-always rule already
/// covers this exact (tool, input) pair for the session, in which case the
/// request is created already 'allowed' so the container's first poll returns
/// the decision immediately (docs/phase6 §3).
pub func createPermissionRequestHandler(
  id: in String,
  authHeaderValue: in String,
  req: in CreatePermissionRequestRequest,
): Result[CreatePermissionRequestResponse, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val sc = authorizeCallbackToken(id, authHeaderValue)?
  if req.toolName.length == 0 {
    return Err(Web.badRequest("toolName is required"))
  }
  if not CloudAgents.Text.withinMaxLength(req.toolName, maxToolNameLen) {
    return Err(Web.badRequest("toolName is too long (max " + toString(maxToolNameLen) + " characters)"))
  }
  if not CloudAgents.Text.withinMaxByteLength(req.inputJson, maxInputJsonLen) {
    return Err(Web.badRequest("inputJson is too long (max " + toString(maxInputJsonLen) + " bytes)"))
  }
  val ruleMatched = match CloudAgents.Repository.permissionRuleMatches(id, sc, req.toolName, req.inputJson) {
    case Ok(b) -> b
    case Err(e) -> return Err(dbError(e))
  }
  match CloudAgents.Repository.createPermissionRequest(id, sc, req.toolName, req.inputJson, ruleMatched) {
    case Ok(pr) -> return Ok(CreatePermissionRequestResponse(id = pr.id, status = pr.status))
    case Err(e) -> return Err(dbError(e))
  }
}

/// GET /api/sessions/{id}/callbacks/permission/{rid} — container-originated
/// long-poll. Applies the host-side timeout backstop before reading (so a
/// request that has been pending too long resolves to 'denied' on this very
/// call, not just on some future sweep), then returns the current decision.
pub func getPermissionRequestHandler(
  id: in String, rid: in String, authHeaderValue: in String
): Result[PermissionDecision, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  if rid.length == 0 {
    return Err(Web.badRequest("request id is required"))
  }
  val sc = authorizeCallbackToken(id, authHeaderValue)?
  match CloudAgents.Repository.timeoutPendingPermissionRequest(rid, sc, callbackTimeoutMillis()) {
    case Ok(_) -> ()
    case Err(_) -> ()
  }
  val pr = match CloudAgents.Repository.getPermissionRequest(rid, sc) {
    case Ok(Some(p)) -> p
    case Ok(None) -> return Err(Web.notFound("permission request not found"))
    case Err(e) -> return Err(dbError(e))
  }
  if pr.sessionId != id {
    return Err(Web.notFound("permission request not found"))
  }
  return Ok(PermissionDecision(status = pr.status, updatedInputJson = pr.updatedInputJson, note = pr.note))
}

/// POST /api/sessions/{id}/callbacks/permission/{rid}/answer —
/// user-originated. `decision` is one of allow/deny/allow_always;
/// allow_always additionally persists a session-scoped rule so a later
/// identical (tool, input) pair auto-approves (docs/phase6 §3).
pub func answerPermissionRequestHandler(
  id: in String, rid: in String, req: in AnswerPermissionRequestRequest
): Result[Unit, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  if rid.length == 0 {
    return Err(Web.badRequest("request id is required"))
  }
  if req.decision != "allow" and req.decision != "deny" and req.decision != "allow_always" {
    return Err(Web.badRequest("decision must be one of: allow, deny, allow_always"))
  }
  if not CloudAgents.Text.withinMaxByteLength(req.note, maxNoteLen) {
    return Err(Web.badRequest("note is too long (max " + toString(maxNoteLen) + " bytes)"))
  }
  if not CloudAgents.Text.withinMaxByteLength(req.updatedInputJson, maxInputJsonLen) {
    return Err(Web.badRequest("updatedInputJson is too long (max " + toString(maxInputJsonLen) + " bytes)"))
  }
  requireOwnedSession(id)?
  val pr = match CloudAgents.Repository.getPermissionRequest(rid, CloudAgents.Auth.requestScope()) {
    case Ok(Some(p)) -> p
    case Ok(None) -> return Err(Web.notFound("permission request not found"))
    case Err(e) -> return Err(dbError(e))
  }
  if pr.sessionId != id {
    return Err(Web.notFound("permission request not found"))
  }
  val status = if req.decision == "deny" { "denied" } else { "allowed" }
  val affected = match CloudAgents.Repository.answerPermissionRequest(rid, CloudAgents.Auth.requestScope(), status, req.updatedInputJson, req.note) {
    case Ok(n) -> n
    case Err(e) -> return Err(dbError(e))
  }
  if affected == 0 {
    return Err(Web.conflict("permission request has already been decided"))
  }
  if req.decision == "allow_always" {
    match CloudAgents.Repository.addPermissionRule(id, CloudAgents.Auth.requestScope(), pr.toolName, pr.inputJson) {
      case Ok(_) -> ()
      case Err(e) -> println("WARNING: failed to persist allow-always rule for session " + id + ": " + CloudAgents.Db.dbErrorMessage(e))
    }
  }
  return Ok(())
}

// ─── User questions ────────────────────────────────────────────────────────────
@generate(Json)
pub record CreateUserQuestionRequest {
  pub question: String
  pub optionsJson: String
}

@generate(Json)
pub record CreateUserQuestionResponse {
  pub id: String
}

@generate(Json)
pub record UserQuestionAnswer {
  pub status: String
  pub answer: String
}

@generate(Json)
pub record AnswerUserQuestionRequest {
  pub answer: String
}

/// POST /api/sessions/{id}/callbacks/question — container-originated.
pub func createUserQuestionHandler(
  id: in String, authHeaderValue: in String, req: in CreateUserQuestionRequest
): Result[CreateUserQuestionResponse, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val sc = authorizeCallbackToken(id, authHeaderValue)?
  if req.question.length == 0 {
    return Err(Web.badRequest("question is required"))
  }
  if not CloudAgents.Text.withinMaxByteLength(req.question, maxQuestionLen) {
    return Err(Web.badRequest("question is too long (max " + toString(maxQuestionLen) + " bytes)"))
  }
  if not CloudAgents.Text.withinMaxByteLength(req.optionsJson, maxOptionsJsonLen) {
    return Err(Web.badRequest("optionsJson is too long (max " + toString(maxOptionsJsonLen) + " bytes)"))
  }
  match CloudAgents.Repository.createUserQuestion(id, sc, req.question, req.optionsJson) {
    case Ok(q) -> return Ok(CreateUserQuestionResponse(id = q.id))
    case Err(e) -> return Err(dbError(e))
  }
}

/// GET /api/sessions/{id}/callbacks/question/{rid} — container-originated
/// long-poll, mirroring getPermissionRequestHandler. A timed-out question
/// reports status 'timed_out' (never a bare 'answered' with an empty string,
/// which would be indistinguishable from a human deliberately answering "").
pub func getUserQuestionHandler(
  id: in String, rid: in String, authHeaderValue: in String
): Result[UserQuestionAnswer, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  if rid.length == 0 {
    return Err(Web.badRequest("question id is required"))
  }
  val sc = authorizeCallbackToken(id, authHeaderValue)?
  match CloudAgents.Repository.timeoutPendingUserQuestion(rid, sc, callbackTimeoutMillis()) {
    case Ok(_) -> ()
    case Err(_) -> ()
  }
  val q = match CloudAgents.Repository.getUserQuestion(rid, sc) {
    case Ok(Some(qq)) -> qq
    case Ok(None) -> return Err(Web.notFound("question not found"))
    case Err(e) -> return Err(dbError(e))
  }
  if q.sessionId != id {
    return Err(Web.notFound("question not found"))
  }
  return Ok(UserQuestionAnswer(status = q.status, answer = q.answer))
}

/// POST /api/sessions/{id}/callbacks/question/{rid}/answer —
/// user-originated.
pub func answerUserQuestionHandler(
  id: in String, rid: in String, req: in AnswerUserQuestionRequest
): Result[Unit, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  if rid.length == 0 {
    return Err(Web.badRequest("question id is required"))
  }
  if not CloudAgents.Text.withinMaxByteLength(req.answer, maxAnswerLen) {
    return Err(Web.badRequest("answer is too long (max " + toString(maxAnswerLen) + " bytes)"))
  }
  requireOwnedSession(id)?
  val q = match CloudAgents.Repository.getUserQuestion(rid, CloudAgents.Auth.requestScope()) {
    case Ok(Some(qq)) -> qq
    case Ok(None) -> return Err(Web.notFound("question not found"))
    case Err(e) -> return Err(dbError(e))
  }
  if q.sessionId != id {
    return Err(Web.notFound("question not found"))
  }
  val affected = match CloudAgents.Repository.answerUserQuestion(rid, CloudAgents.Auth.requestScope(), req.answer) {
    case Ok(n) -> n
    case Err(e) -> return Err(dbError(e))
  }
  if affected == 0 {
    return Err(Web.conflict("question has already been answered"))
  }
  return Ok(())
}

// ─── Progress reports ──────────────────────────────────────────────────────────
@generate(Json)
pub record ReportProgressRequest {
  pub summary: String
  pub percentComplete: String
}

/// POST /api/sessions/{id}/callbacks/progress — container-originated,
/// fire-and-forget. Persists the latest summary/percent on the session row;
/// the run's poll loop (CloudAgents.Docker.streamSessionMessage) picks up the
/// change and pushes a `progress_update` SSE frame.
pub func reportProgressHandler(
  id: in String, authHeaderValue: in String, req: in ReportProgressRequest
): Result[Unit, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val sc = authorizeCallbackToken(id, authHeaderValue)?
  if not CloudAgents.Text.withinMaxByteLength(req.summary, maxProgressSummaryLen) {
    return Err(Web.badRequest("summary is too long (max " + toString(maxProgressSummaryLen) + " bytes)"))
  }
  if not isValidPercent(req.percentComplete) {
    return Err(Web.badRequest("percentComplete must be a decimal 0-100"))
  }
  match CloudAgents.Repository.updateSessionProgress(id, sc, req.summary, req.percentComplete) {
    case Ok(_) -> return Ok(())
    case Err(e) -> return Err(dbError(e))
  }
}

// ─── Runner GitHub token renewal (docs/runner-credentials.md "Renewal") ───────
/// The HTTP answer of a renewal: the JSON `{"token","expiresAt","expiresAtEpoch"}` on success,
/// otherwise the refusal with its status (403 frozen/not permitted/limit, 409 not renewable or
/// no run, 429 too early with `Retry-After` stamped, 5xx for a failure on our side). Pure
/// apart from the stamp, so a test pins every mapping.
pub func renewalResult(o: in CloudAgents.RunnerBroker.RenewOutcome): Result[String, Web.ApiError] {
  return match o {
    case Renewed(token, expiresAt) -> Ok(CloudAgents.RunnerCredentials.renewalResponseJson(token, expiresAt))
    case RenewRefused(status, code, message, retryAfter) -> {
      val text = code + ": " + message
      if status == 429 {
        CloudAgents.Auth.setRetryAfterSeconds(if retryAfter > 0 { retryAfter } else { 60 })
        Err(Web.tooManyRequests(text))
      } else if status == 403 {
        Err(Web.forbidden(text))
      } else if status == 409 {
        Err(Web.conflict(text))
      } else {
        Err(Web.internalError(text))
      }
    }
  }
}

/// POST /api/sessions/{id}/callbacks/github-token — container-originated (callback bearer
/// token). Serves the running run a NEW repository-restricted GitHub App installation token
/// and revokes the one it replaces; see `CloudAgents.RunnerBroker.renewRunTokenWith` for the
/// checks, in order. The response carries a credential: the route sets `Cache-Control:
/// no-store`, and nothing here logs or stores the token.
pub func renewGithubTokenHandler(id: in String, authHeaderValue: in String): Result[String, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val sc = authorizeCallbackToken(id, authHeaderValue)?
  return renewalResult(CloudAgents.RunnerBroker.renewRunToken(id, sc))
}

// ─── Phase 6 §7: request_secret ──────────────────────────────────────────────
//
// docs/phase6-mcp-callbacks.md §7.1. Threat model: the primary risk is
// prompt-injected exfiltration, so the credential VALUE never enters an
// SSE frame, never gets logged, and is returned from the long-poll response
// AT MOST ONCE (CloudAgents.Repository.markSecretRequestDelivered's
// write-once guard). No allow-always — every request prompts a human.
val maxSecretNameLen = 128

val maxSecretReasonLen = 2048

@generate(Json)
pub record CreateSecretRequestRequest {
  pub name: String
  pub reason: String
}

@generate(Json)
pub record CreateSecretRequestResponse {
  pub id: String
  pub status: String
}

@generate(Json)
pub record SecretDecision {
  pub status: String
  pub value: String
}

@generate(Json)
pub record AnswerSecretRequestRequest {
  pub decision: String
}

/// POST /api/sessions/{id}/callbacks/secret — container-originated. Fails
/// fast (400) when the named credential isn't configured for the session
/// owner, instead of creating a pending row a human could only ever deny —
/// the error names the requested name but reveals nothing about which
/// OTHER credentials exist (docs/phase6 §7.1).
pub func createSecretRequestHandler(
  id: in String, authHeaderValue: in String, req: in CreateSecretRequestRequest
): Result[CreateSecretRequestResponse, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val sc = authorizeCallbackToken(id, authHeaderValue)?
  refuseSecretWhileFrozen(sc, id, req.name)?
  if req.name.length == 0 {
    return Err(Web.badRequest("name is required"))
  }
  if not CloudAgents.Text.withinMaxLength(req.name, maxSecretNameLen) {
    return Err(Web.badRequest("name is too long (max " + toString(maxSecretNameLen) + " characters)"))
  }
  if not CloudAgents.Text.withinMaxByteLength(req.reason, maxSecretReasonLen) {
    return Err(Web.badRequest("reason is too long (max " + toString(maxSecretReasonLen) + " bytes)"))
  }
  val ownerUserId = match CloudAgents.SessionStore.sessionOwnerUserId(id) {
    case Ok(Some(u)) -> u
    case Ok(None) -> return Err(Web.notFound("Session not found"))
    case Err(e) -> return Err(dbError(e))
  }
  // The credential policy (docs/runner-credentials.md D5): no GitHub token while App tokens are
  // required or in use, and nothing outside a selected profile's grants.
  val policyRefusal = CloudAgents.RunnerBroker.secretRequestRefusal(id, sc.tenantId, req.name)
  if policyRefusal.length > 0 {
    CloudAgents.SecurityEvents.recordWithMechanism(
      sc.tenantId, sc.userId, CloudAgents.Audit.ActSecretDelivery, "credential:" + req.name + " session:" + id,
      CloudAgents.Audit.OutFailure, CloudAgents.Audit.RsNotAllowed, CloudAgents.Audit.MechCallbackToken
    )
    return Err(Web.forbidden(policyRefusal))
  }
  val credentialExists = match CloudAgents.Repository.credentialNameExists(CloudAgents.Scope.userScope(ownerUserId), req.name) {
    case Ok(b) -> b
    case Err(e) -> return Err(dbError(e))
  }
  if not credentialExists {
    return Err(Web.badRequest("no credential named '" + req.name + "' is configured for this session"))
  }
  match CloudAgents.Repository.createSecretRequest(id, sc, req.name, req.reason) {
    case Ok(sr) -> return Ok(CreateSecretRequestResponse(id = sr.id, status = sr.status))
    case Err(e) -> return Err(dbError(e))
  }
}

/// Refuse a secret request or delivery while the kill switch applies to the session's
/// tenant and owner (docs/kill-switch.md). Recorded as a failed `secret_delivery`
/// with the credential NAME as the target, never a value. Fails closed when the
/// kill-switch state cannot be read.
pub func refuseSecretWhileFrozen(
  sc: in CloudAgents.Pg.TenantScope, sessionId: in String, name: in String
): Result[Unit, Web.ApiError] {
  val g = CloudAgents.PgStore.Freezes.gate(sc.tenantId, sc.userId)
  if g.allowed {
    return Ok(())
  }
  CloudAgents.SecurityEvents.recordWithMechanism(
    sc.tenantId, sc.userId, CloudAgents.Audit.ActSecretDelivery, "credential:" + name + " session:" + sessionId,
    CloudAgents.Audit.OutFailure, CloudAgents.Audit.RsFrozen, CloudAgents.Audit.MechCallbackToken
  )
  return Err(error = Web.forbidden(g.message))
}

/// GET /api/sessions/{id}/callbacks/secret/{rid} — container-originated
/// long-poll. On the FIRST poll to observe an 'approved' decision, decrypts
/// and returns the value; every later poll of the same request sees
/// status='approved' with an empty value (docs/phase6 §7.1 step 3 — the
/// value is handed back exactly once).
pub func getSecretRequestHandler(
  id: in String, rid: in String, authHeaderValue: in String
): Result[SecretDecision, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  if rid.length == 0 {
    return Err(Web.badRequest("request id is required"))
  }
  val sc = authorizeCallbackToken(id, authHeaderValue)?
  // The kill switch (docs/kill-switch.md): checked FIRST and unconditionally, on the
  // session's own tenant and owner, before anything about the request is read and
  // before the one-time delivery slot is consumed. A transient failure reading the
  // request cannot skip it, and an unreadable kill-switch state refuses (the gate
  // fails closed). The credential name is for the audit row only, "" when the
  // request cannot be read.
  var pendingName = ""
  match CloudAgents.Repository.getSecretRequest(rid, sc) {
    case Ok(Some(pending)) -> {
      pendingName = pending.name
    }
    case _ -> ()
  }
  refuseSecretWhileFrozen(sc, id, pendingName)?
  match CloudAgents.Repository.timeoutPendingSecretRequest(rid, sc, callbackTimeoutMillis()) {
    case Ok(_) -> ()
    case Err(_) -> ()
  }
  val sr = match CloudAgents.Repository.getSecretRequest(rid, sc) {
    case Ok(Some(s)) -> s
    case Ok(None) -> return Err(Web.notFound("secret request not found"))
    case Err(e) -> return Err(dbError(e))
  }
  if sr.sessionId != id {
    return Err(Web.notFound("secret request not found"))
  }
  if sr.status != "approved" {
    return Ok(SecretDecision(status = sr.status, value = ""))
  }
  val delivering = match CloudAgents.Repository.markSecretRequestDelivered(rid, sc) {
    case Ok(b) -> b
    case Err(e) -> return Err(dbError(e))
  }
  if not delivering {
    // Already delivered on an earlier poll — same decision, never the value
    // twice.
    return Ok(SecretDecision(status = "approved", value = ""))
  }
  val ownerUserId = match CloudAgents.SessionStore.sessionOwnerUserId(id) {
    case Ok(Some(u)) -> u
    // The session vanished between approval and delivery — nothing sane to
    // decrypt against; fail closed to an empty value rather than erroring
    // out a poll that already consumed its one delivery attempt.
    case Ok(None) -> return Ok(SecretDecision(status = "approved", value = ""))
    case Err(e) -> return Err(dbError(e))
  }
  val deliveryTarget = "credential:" + sr.name + " session:" + id
  // The same policy as at request time (it may have changed since), then the grant record:
  // no value is read, let alone returned, unless the delivery is recorded first. The slot is
  // already consumed, so a refusal or a failed record means the agent must ask again.
  val deliveryRefusal = CloudAgents.RunnerBroker.secretRequestRefusal(id, sc.tenantId, sr.name)
  if deliveryRefusal.length > 0 {
    CloudAgents.SecurityEvents.recordWithMechanism(
      sc.tenantId, ownerUserId, CloudAgents.Audit.ActSecretDelivery, deliveryTarget, CloudAgents.Audit.OutFailure,
      CloudAgents.Audit.RsNotAllowed, CloudAgents.Audit.MechCallbackToken
    )
    return Ok(SecretDecision(status = "approved", value = ""))
  }
  match CloudAgents.RunnerBroker.recordSecretGrant(id, sc.tenantId, ownerUserId, sr.name) {
    case Ok(_) -> ()
    case Err(m) -> {
      println("ERROR: " + m + " (session " + id + "); the secret was not delivered")
      CloudAgents.SecurityEvents.recordWithMechanism(
        sc.tenantId, ownerUserId, CloudAgents.Audit.ActSecretDelivery, deliveryTarget, CloudAgents.Audit.OutFailure,
        CloudAgents.Audit.RsInvalid, CloudAgents.Audit.MechCallbackToken
      )
      return Ok(SecretDecision(status = "approved", value = ""))
    }
  }
  return match CloudAgents.Repository.decryptedCredentialValue(CloudAgents.Scope.userScope(ownerUserId), sr.name) {
    case Ok(Some(v)) -> {
      // The audit row names the credential and session, never the value.
      CloudAgents.SecurityEvents.recordWithMechanism(
        sc.tenantId, ownerUserId, CloudAgents.Audit.ActSecretDelivery, deliveryTarget, CloudAgents.Audit.OutSuccess,
        CloudAgents.Audit.RsNone, CloudAgents.Audit.MechCallbackToken
      )
      Ok(SecretDecision(status = "approved", value = v))
    }
    // Credential deleted between create/approve and this delivery, or
    // undecryptable (rotated key) — fail closed to an empty value; the
    // delivery slot is already consumed either way.
    case Ok(None) -> {
      CloudAgents.SecurityEvents.recordWithMechanism(
        sc.tenantId, ownerUserId, CloudAgents.Audit.ActSecretDelivery, deliveryTarget, CloudAgents.Audit.OutFailure,
        CloudAgents.Audit.RsInvalid, CloudAgents.Audit.MechCallbackToken
      )
      Ok(SecretDecision(status = "approved", value = ""))
    }
    case Err(_) -> {
      CloudAgents.SecurityEvents.recordWithMechanism(
        sc.tenantId, ownerUserId, CloudAgents.Audit.ActSecretDelivery, deliveryTarget, CloudAgents.Audit.OutFailure,
        CloudAgents.Audit.RsInvalid, CloudAgents.Audit.MechCallbackToken
      )
      Ok(SecretDecision(status = "approved", value = ""))
    }
  }
}

/// POST /api/sessions/{id}/callbacks/secret/{rid}/answer — user-originated.
/// `decision` is "approve" or "deny" — no allow-always (docs/phase6 §7.1:
/// "every request prompts"). The secret_requests row IS the audit record
/// (session, name, reason, decision, decidedAt); the value is never written
/// to it or anywhere else outside the existing encrypted credential store.
pub func answerSecretRequestHandler(
  id: in String, rid: in String, req: in AnswerSecretRequestRequest
): Result[Unit, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  if rid.length == 0 {
    return Err(Web.badRequest("request id is required"))
  }
  if req.decision != "approve" and req.decision != "deny" {
    return Err(Web.badRequest("decision must be one of: approve, deny"))
  }
  requireOwnedSession(id)?
  val sr = match CloudAgents.Repository.getSecretRequest(rid, CloudAgents.Auth.requestScope()) {
    case Ok(Some(s)) -> s
    case Ok(None) -> return Err(Web.notFound("secret request not found"))
    case Err(e) -> return Err(dbError(e))
  }
  if sr.sessionId != id {
    return Err(Web.notFound("secret request not found"))
  }
  if req.decision == "approve" {
    // Defensive re-check: the create path already fails fast on a missing
    // credential, so this only fires on the race where it was deleted
    // between create and this answer. requireOwnedSession above already
    // established the current caller owns this session, so currentUserId()
    // IS the session owner here.
    val credentialExists = match CloudAgents.Repository.credentialNameExists(CloudAgents.Auth.requestUserScope(), sr.name) {
      case Ok(b) -> b
      case Err(e) -> return Err(dbError(e))
    }
    if not credentialExists {
      return Err(Web.badRequest("the credential '" + sr.name + "' no longer exists; you can only deny this request"))
    }
  }
  val status = if req.decision == "deny" { "denied" } else { "approved" }
  val affected = match CloudAgents.Repository.answerSecretRequest(rid, CloudAgents.Auth.requestScope(), status) {
    case Ok(n) -> n
    case Err(e) -> return Err(dbError(e))
  }
  if affected == 0 {
    return Err(Web.conflict("secret request has already been decided"))
  }
  CloudAgents.SecurityEvents.recordRequestOk(
    CloudAgents.Audit.ActSecretDecision, "credential:" + sr.name + " session:" + id + " decision:" + status
  )
  return Ok(())
}

// ─── Phase 6 §7: report_artifact ─────────────────────────────────────────────
//
// docs/phase6-mcp-callbacks.md §7.3. Metadata lives in CloudAgents.Repository's
// `artifacts` table; bytes live on disk under artifactsBaseDir()/<sessionId>/
// <storedName> — never in the database. The 8 MiB cap is enforced twice: a cheap
// pre-decode length check on the base64 text, then the authoritative check
// on the actual decoded byte count (non-standard base64 padding can't be
// used to sneak past the first check).
val maxArtifactFileNameLen = 255

val maxArtifactMimeTypeLen = 256

val maxArtifactDescriptionLen = 2048

/// Matches CloudAgents.Handlers.maxRepoUrlLen (sessions.l) — repoKey is a
/// normalized, always-shorter derivative of a repo_url (#612).
val maxRepoKeyQueryLen = 2048

/// 8 MiB, the decoded-bytes cap (docs/phase6 §7.3).
val maxArtifactBytes = 8388608

/// ceil(maxArtifactBytes / 3) * 4 — the largest base64 text that could
/// possibly decode to <= maxArtifactBytes, used as a cheap pre-decode reject
/// so an oversized upload never reaches the (comparatively expensive)
/// base64 decode at all.
val maxArtifactBase64Len = 11184812

@externTarget("System.Convert.FromBase64String")
func decodeBase64Bytes(s: in String): slice[Byte] = []

func tryDecodeArtifactBytes(base64: in String): Result[slice[Byte], String] {
  return try {
    Ok(value = decodeBase64Bytes(base64))
  } catch Bug as b {
    Err(error = "contentBase64 is not valid base64")
  }
}

/// The final path segment of `name`, defending against `../` traversal in a
/// client-supplied fileName (docs/phase6 §7.3: "neutralized server-side —
/// basename only"). None for a result that is empty, '.', or '..' — a name
/// with no separator that would still resolve to a directory entry.
func basenameOf(name: in String): Option[String] {
  var lastSep = -1
  var i = 0
  while i < name.length {
    val c = name.substring(i, 1)
    if c == "/" or c == "\\" {
      lastSep = i
    }
    i = i + 1
  }
  val base = if lastSep < 0 { name } else { name.substring(lastSep + 1, name.length - lastSep - 1) }
  if base.length == 0 or base == "." or base == ".." {
    return None
  }
  return Some(value = base)
}

/// One ASCII letter, uppercase -> lowercase; anything else unchanged. Bound
/// to this package (not shared with CloudAgents.Handlers.lowerAsciiChar) per
/// docs/lyric/gotchas.md's cross-package reuse caveat and this codebase's own
/// small-local-duplication convention (see ArtifactRepoScope's doc comment
/// above) — also matches `String.toLowerCase()` not resolving at runtime
/// (docs/lyric/gotchas.md), so this has to be hand-rolled per package anyway.
func lowerAsciiChar(c: in String): String {
  if c == "A" { return "a" }
  if c == "B" { return "b" }
  if c == "C" { return "c" }
  if c == "D" { return "d" }
  if c == "E" { return "e" }
  if c == "F" { return "f" }
  if c == "G" { return "g" }
  if c == "H" { return "h" }
  if c == "I" { return "i" }
  if c == "J" { return "j" }
  if c == "K" { return "k" }
  if c == "L" { return "l" }
  if c == "M" { return "m" }
  if c == "N" { return "n" }
  if c == "O" { return "o" }
  if c == "P" { return "p" }
  if c == "Q" { return "q" }
  if c == "R" { return "r" }
  if c == "S" { return "s" }
  if c == "T" { return "t" }
  if c == "U" { return "u" }
  if c == "V" { return "v" }
  if c == "W" { return "w" }
  if c == "X" { return "x" }
  if c == "Y" { return "y" }
  if c == "Z" { return "z" }
  return c
}

/// ASCII-lowercase, one character at a time via lowerAsciiChar above — the
/// mime types this feeds into are always ASCII, so that's the only
/// case-folding this needs.
func asciiLowerMimeType(mimeType: in String): String {
  var lowered = ""
  var i = 0
  while i < mimeType.length {
    lowered = lowered + lowerAsciiChar(mimeType.substring(i, 1))
    i = i + 1
  }
  return lowered
}

/// Mime types capable of executing as active content when a browser
/// navigates directly to them (SVG scripts, HTML), rather than merely being
/// decoded as passive image/document bytes. `mimeType` is entirely
/// client-supplied (the container-side report_artifact MCP tool passes it
/// through verbatim) and echoed straight back as the download response's
/// Content-Type (downloadArtifactHandler below); storing/serving one of
/// these would let an uploaded file execute script at this app's own origin
/// the moment anyone opens it (a stored-XSS vector) — reject it at upload
/// time so it's never on disk or in the database at all. This is a
/// deliberate duplicate of CloudAgents.Handlers.isDangerousAttachmentMimeType
/// (sessions.l, added for chat attachments) rather than a shared import,
/// closing the same risk class in this package's own upload path (#1007) —
/// per this codebase's cross-package reuse convention (see lowerAsciiChar's
/// doc comment above), and identical in behavior: strip a MIME parameter
/// suffix (e.g. "image/svg+xml; charset=utf-8") before comparing, and
/// case-insensitive since mimeType is never guaranteed lowercase.
func isDangerousArtifactMimeType(mimeType: in String): Bool {
  val semiIdx = CloudAgents.Text.indexOfFrom(mimeType, ";", 0)
  val bare = if semiIdx < 0 { mimeType } else { mimeType.substring(0, semiIdx) }
  val lower = asciiLowerMimeType(bare.trim())
  return lower == "image/svg+xml" or lower == "text/html" or lower == "application/xhtml+xml"
}

/// The (owner, repo) an artifact upload is scoped to when `scope == "repo"`
/// (docs/phase7-autonomy.md §6). A small duplicate of Phase 7 §4's
/// SessionMemoryScope shape rather than a shared type: the error message
/// below is artifact-specific, and this codebase prefers small local
/// duplication over a premature shared abstraction across unrelated
/// features.
record ArtifactRepoScope {
  ownerScope: CloudAgents.Pg.TenantScope
  repoKey: String
}

/// Whether `s` contains a `..` path-traversal segment. `repoKey` is spliced
/// directly into a filesystem path (artifactsBaseDir()/repo/<repoKey>/...)
/// for repo-scoped artifacts — unlike repo memory, which only ever uses
/// repoKey as a SQL-escaped column value, never a path component. repoKeyOf
/// deliberately preserves every path segment (nested-group hosts like
/// GitLab's owner/subgroup/repo need this — docs/lyric #597), so it does
/// NOT itself reject `..`; a crafted repoUrl (e.g.
/// "https://github.com/../../../etc") that survives isHttpsUrl/isSafeRepoUrl
/// validation in sessions.l can normalize to a repoKey containing `..`
/// segments, which the underlying file APIs then resolve — an arbitrary
/// file write/read on the host via report_artifact.
///
/// Checks each `/`-delimited segment for an EXACT `..` match, not just
/// whether the two characters appear anywhere in the string (#634): a
/// bare substring match would reject a legitimate repoKey with two literal
/// dots inside a longer segment (e.g. a future host/owner naming scheme
/// that permits it) even though that's not a traversal segment at all —
/// over-rejection, not a security hole, but avoidable with a segment-exact
/// check that matches what path traversal actually means.
func containsPathTraversal(s: in String): Bool {
  var segStart = 0
  var i = 0
  while i < s.length {
    if s.substring(i, 1) == "/" {
      if i - segStart == 2 and s.substring(segStart, 2) == ".." {
        return true
      }
      segStart = i + 1
    }
    i = i + 1
  }
  return s.length - segStart == 2 and s.substring(segStart, 2) == ".."
}

/// Resolve the owning user + normalized repo key for a repo-scoped artifact
/// upload, mirroring resolveMemoryScope's lookup exactly (same session ->
/// owner + repo_url -> repoKeyOf pipeline) but with an artifact-specific
/// error message for the no-repo case. Rejects a repoKey containing a `..`
/// path-traversal segment (see containsPathTraversal) since — unlike
/// memory's SQL-only use — this repoKey is about to become a filesystem
/// path component.
func resolveArtifactRepoScope(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[ArtifactRepoScope, Web.ApiError] {
  val ownerRepo = match CloudAgents.Repository.sessionOwnerAndRepo(id, sc) {
    case Ok(Some(sr)) -> sr
    case Ok(None) -> return Err(Web.notFound("Session not found"))
    case Err(e) -> return Err(dbError(e))
  }
  val repoKey = CloudAgents.RepoKey.repoKeyOf(ownerRepo.repoUrl)
  if repoKey.length == 0 {
    return Err(Web.badRequest("this session has no repository to scope this artifact to"))
  }
  if containsPathTraversal(repoKey) {
    return Err(Web.badRequest("this session's repository cannot be used to scope an artifact"))
  }
  return Ok(ArtifactRepoScope(ownerScope = CloudAgents.Scope.TenantScope(tenantId = sc.tenantId, userId = ownerRepo.userId), repoKey = repoKey))
}

@generate(Json)
pub record UploadArtifactRequest {
  pub fileName: String
  pub mimeType: String
  pub description: String
  pub contentBase64: String
  /// "" or "session" (today's exact behavior, unchanged) or "repo"
  /// (docs/phase7-autonomy.md §6 — also durable across later sessions on the
  /// same repo). Validated in uploadArtifactHandler.
  pub artifactScope: String
}

@generate(Json)
pub record UploadArtifactResponse {
  pub id: String
}

/// The API-facing shape of a stored artifact — deliberately omits
/// CloudAgents.Repository.Artifact's internal `storedName` field (an
/// on-disk implementation detail, not something a client needs or should
/// see). Includes `sessionId` (the artifact's ORIGINATING session, not
/// necessarily the caller's current one) because it's required to build the
/// only download route, `GET /api/sessions/{sessionId}/artifacts/{id}` — the
/// repo-scoped listing below (`listRepoArtifactsHandler`) can return an
/// artifact from a session other than the one the caller is currently
/// looking at, so without this field a repo-scoped artifact would be
/// listable but never downloadable (#611).
@generate(Json)
pub record ArtifactSummary {
  pub id: String
  pub sessionId: String
  pub fileName: String
  pub mimeType: String
  pub description: String
  pub sizeBytes: String
  pub createdAt: String
}

@generate(Json)
pub record ArtifactListResponse {
  pub artifacts: slice[ArtifactSummary]
}

func artifactSummaryOf(a: in CloudAgents.Repository.Artifact): ArtifactSummary {
  return ArtifactSummary(
    id = a.id,
    sessionId = a.sessionId,
    fileName = a.fileName,
    mimeType = a.mimeType,
    description = a.description,
    sizeBytes = a.sizeBytes,
    createdAt = a.createdAt
  )
}

/// POST /api/sessions/{id}/callbacks/artifact — container-originated
/// (report_artifact MCP tool).
pub func uploadArtifactHandler(
  id: in String, authHeaderValue: in String, req: in UploadArtifactRequest
): Result[UploadArtifactResponse, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val sc = authorizeCallbackToken(id, authHeaderValue)?
  if req.fileName.length == 0 {
    return Err(Web.badRequest("fileName is required"))
  }
  if not CloudAgents.Text.withinMaxByteLength(req.fileName, maxArtifactFileNameLen) {
    return Err(Web.badRequest("fileName is too long (max " + toString(maxArtifactFileNameLen) + " bytes)"))
  }
  val fileName = match basenameOf(req.fileName) {
    case Some(b) -> b
    case None -> return Err(Web.badRequest("fileName is invalid"))
  }
  if req.mimeType.length == 0 {
    return Err(Web.badRequest("mimeType is required"))
  }
  if not CloudAgents.Text.withinMaxLength(req.mimeType, maxArtifactMimeTypeLen) {
    return Err(Web.badRequest("mimeType is too long (max " + toString(maxArtifactMimeTypeLen) + " characters)"))
  }
  // Reject mime types capable of executing as active content — see
  // isDangerousArtifactMimeType's doc comment (#1007). Checked before
  // anything is written to disk or the database, mirroring
  // CloudAgents.Handlers.storeAttachments' identical check for chat
  // attachments.
  if isDangerousArtifactMimeType(req.mimeType) {
    return Err(Web.badRequest("artifact '" + fileName + "' has an unsupported mimeType (" + req.mimeType + ")"))
  }
  if not CloudAgents.Text.withinMaxByteLength(req.description, maxArtifactDescriptionLen) {
    return Err(Web.badRequest("description is too long (max " + toString(maxArtifactDescriptionLen) + " bytes)"))
  }
  if req.contentBase64.length == 0 {
    return Err(Web.badRequest("contentBase64 is required"))
  }
  if not CloudAgents.Text.withinMaxLength(req.contentBase64, maxArtifactBase64Len) {
    return Err(Web.badRequest("artifact exceeds the 8 MiB size limit"))
  }
  if req.artifactScope != "" and req.artifactScope != "session" and req.artifactScope != "repo" {
    return Err(Web.badRequest("scope must be '', 'session', or 'repo'"))
  }
  val bytes = match tryDecodeArtifactBytes(req.contentBase64) {
    case Ok(b) -> b
    case Err(msg) -> return Err(Web.badRequest(msg))
  }
  val sizeBytes = bytes.length.toInt()
  if sizeBytes > maxArtifactBytes {
    return Err(Web.badRequest("artifact exceeds the 8 MiB size limit"))
  }
  // A repo-scoped artifact is written under a repo-keyed directory and
  // carries the normalized repo_key on its row, plus the reporting session's
  // owner denormalized onto owner_user_id (#619) so the artifact's ownership
  // and listing survive that session being deleted later. A session-scoped
  // one (the default) keeps today's exact on-disk layout, empty repo_key,
  // and empty owner_user_id (ownership stays session-based, unaffected).
  // Either way `id` (the reporting session) stays the row's session_id —
  // repo scope is additive, so the artifact still shows up in this session's
  // own GET /api/sessions/{id}/artifacts listing (docs/phase7-autonomy.md §6).
  val repoScope = if req.artifactScope == "repo" { Some(value = resolveArtifactRepoScope(id, sc)?) } else { None }
  val repoKey = match repoScope { case Some(s) -> s.repoKey; case None -> "" }
  val ownerUserId = match repoScope { case Some(s) -> s.ownerScope.userId; case None -> "" }
  val artifactId = Std.Uuid.uuidToString(Std.Uuid.newUuid())
  val storedName = artifactId + "_" + fileName
  val artifactDir = if repoKey.length > 0 {
    CloudAgents.Repository.artifactsBaseDir() + "/repo/" + repoKey
  } else {
    CloudAgents.Repository.artifactsBaseDir() + "/" + id
  }
  match Std.File.createDir(artifactDir) {
    case Ok(_) -> ()
    case Err(e) -> return Err(Web.internalError("failed to create artifact storage: " + IOError.message(e)))
  }
  match Std.File.writeBytes(artifactDir + "/" + storedName, bytes) {
    case Ok(_) -> ()
    case Err(e) -> return Err(Web.internalError("failed to store artifact: " + IOError.message(e)))
  }
  match CloudAgents.Repository.createArtifact(id, sc, fileName, storedName, req.mimeType, req.description, toString(sizeBytes), repoKey, ownerUserId) {
    case Ok(a) -> return Ok(UploadArtifactResponse(id = a.id))
    case Err(e) -> return Err(dbError(e))
  }
}

/// GET /api/sessions/{id}/artifacts — user-originated.
pub func listArtifactsHandler(id: in String): Result[ArtifactListResponse, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  requireOwnedSession(id)?
  match CloudAgents.Repository.listArtifacts(id, CloudAgents.Auth.requestScope()) {
    case Ok(arts) -> {
      var acc: slice[ArtifactSummary] = []
      for a in arts {
        acc = acc.append(artifactSummaryOf(a))
      }
      return Ok(ArtifactListResponse(artifacts = acc))
    }
    case Err(e) -> return Err(dbError(e))
  }
}

/// GET /api/repos/artifacts?repoKey=... — user-originated
/// (docs/phase7-autonomy.md §6, corrected design). Scoped by BOTH the
/// caller's own user id (CloudAgents.Auth.currentUserId()) AND the given
/// repoKey — never another user's rows, even for the same repoKey. repoKeys
/// are derived from public git remote URLs (CloudAgents.RepoKey), not
/// secret, so repoKey alone would let one user list another user's
/// repo-scoped artifacts just by knowing/guessing a repo URL; the
/// (user_id, repo_key) pair is the real scope, exactly like repo memory.
pub func listRepoArtifactsHandler(repoKey: in String): Result[ArtifactListResponse, Web.ApiError] {
  if repoKey.length == 0 {
    return Err(Web.badRequest("repoKey is required"))
  }
  // repoKey is a normalized, always-shorter derivative of a repo_url — bound
  // it the same as CloudAgents.Handlers.maxRepoUrlLen (#612) for consistency
  // with every other user-supplied string in this file; it reaches SQL only
  // as a bound parameter, so this is a sanity/consistency bound, not a
  // security one.
  if not CloudAgents.Text.withinMaxLength(repoKey, maxRepoKeyQueryLen) {
    return Err(Web.badRequest("repoKey is too long (max " + toString(maxRepoKeyQueryLen) + " characters)"))
  }
  match CloudAgents.Repository.listRepoArtifacts(CloudAgents.Auth.requestScope(), repoKey) {
    case Ok(arts) -> {
      var acc: slice[ArtifactSummary] = []
      for a in arts {
        acc = acc.append(artifactSummaryOf(a))
      }
      return Ok(ArtifactListResponse(artifacts = acc))
    }
    case Err(e) -> return Err(dbError(e))
  }
}

/// Escape a filename for an RFC 6266 `filename="..."` quoted-string: a `"`
/// or `\` in the (already basename-sanitized) name would otherwise break
/// out of the quotes, and a CR/LF would split the header — so backslash-
/// escape the two quoted-string metacharacters and drop control characters
/// (< 0x20) entirely (#547).
pub func contentDispositionQuoted(name: in String): String {
  var escaped = ""
  var i = 0
  while i < name.length {
    val c = name.substring(i, 1)
    if c == "\"" or c == "\\" {
      escaped = escaped + "\\" + c
    } else if c >= " " {
      escaped = escaped + c
    }
    i = i + 1
  }
  return escaped
}

/// Reads an artifact's bytes off disk and builds its download Response.
/// Shared by downloadArtifactHandler (session-scoped route) and
/// downloadRepoArtifactHandler (session-independent repo-scoped route,
/// #619) — both have already resolved and ownership-checked `a` by the time
/// this runs. `sessionDirId` is the reporting session's id, used only to
/// build the legacy session-keyed on-disk path when `a.repoKey` is empty.
func readArtifactBytesResponse(
  a: in CloudAgents.Repository.Artifact, sessionDirId: in String
): Result[Web.Response, Web.ApiError] {
  // repo_key empty -> the original session path (unchanged); non-empty ->
  // the repo-keyed path a repo-scoped upload was written under
  // (docs/phase7-autonomy.md §6). Defense in depth: resolveArtifactRepoScope
  // already rejects a `..`-bearing repoKey at write time (the only path that
  // ever stores one), but re-checking here means a stored row can never
  // walk this read path outside artifactsBaseDir() regardless of how it got
  // written.
  if containsPathTraversal(a.repoKey) {
    return Err(Web.internalError("stored artifact has an invalid repo scope"))
  }
  val artifactDir = if a.repoKey.length > 0 {
    CloudAgents.Repository.artifactsBaseDir() + "/repo/" + a.repoKey
  } else {
    CloudAgents.Repository.artifactsBaseDir() + "/" + sessionDirId
  }
  val path = artifactDir + "/" + a.storedName
  val bytes = match Std.File.readBytes(path) {
    case Ok(b) -> b
    case Err(e) -> return Err(Web.internalError("failed to read artifact: " + IOError.message(e)))
  }
  val resp = Web.bytesResponse(200, a.mimeType, bytes)
  return Ok(
    Web.withResponseHeader(
      resp,
      "Content-Disposition",
      "attachment; filename=\"" + contentDispositionQuoted(a.fileName) + "\""
    )
  )
}

/// GET /api/sessions/{id}/artifacts/{aid} — user-originated. Streams the
/// stored bytes with Content-Disposition set from the sanitized fileName.
/// Returns the full Response directly (not a JSON body) since this is a
/// binary download.
pub func downloadArtifactHandler(id: in String, aid: in String): Result[Web.Response, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  if aid.length == 0 {
    return Err(Web.badRequest("artifact id is required"))
  }
  requireOwnedSession(id)?
  val a = match CloudAgents.Repository.getArtifact(aid, CloudAgents.Auth.requestScope()) {
    case Ok(Some(art)) -> art
    case Ok(None) -> return Err(Web.notFound("artifact not found"))
    case Err(e) -> return Err(dbError(e))
  }
  if a.sessionId != id {
    return Err(Web.notFound("artifact not found"))
  }
  return readArtifactBytesResponse(a, id)
}

/// GET /api/repos/artifacts/{aid} — user-originated, session-independent
/// (#619). Unlike downloadArtifactHandler, ownership is checked via the
/// artifact's own denormalized owner_user_id (CloudAgents.Repository.
/// getRepoArtifactById), never via the reporting session — so a repo-scoped
/// artifact discovered through listRepoArtifactsHandler stays downloadable
/// even after that session is deleted. Only ever matches a repo-scoped
/// artifact (owner_user_id is '' for a session-only one, and currentUserId()
/// is never '' for an authenticated caller, so a session-only artifact can
/// never match here); a session-scoped artifact still downloads exclusively
/// via the session-keyed route above.
pub func downloadRepoArtifactHandler(aid: in String): Result[Web.Response, Web.ApiError] {
  if aid.length == 0 {
    return Err(Web.badRequest("artifact id is required"))
  }
  val a = match CloudAgents.Repository.getRepoArtifactById(aid, CloudAgents.Auth.requestScope()) {
    case Ok(Some(art)) -> art
    case Ok(None) -> return Err(Web.notFound("artifact not found"))
    case Err(e) -> return Err(dbError(e))
  }
  return readArtifactBytesResponse(a, a.sessionId)
}

// ─── Phase 7 §4: repo-scoped memory (remember / recall) ──────────────────────
//
// docs/phase7-autonomy.md §4. A key/value store scoped to
// (session-owner user_id, normalized repo_key) so a later session on the same
// repo can read back what an earlier one learned. Container-originated writes
// and reads authenticate with the callback token; the user-facing list
// endpoint uses normal owner auth. No SSE event — memory is not a live
// notification surface, and the `memory` row's updated_at is its own audit
// trail (docs/phase7 §4.2).
val maxMemoryKeyLen = 256

/// 65,536 characters (UTF-16 code units, as CloudAgents.Text.withinMaxLength
/// counts — not bytes, #596). A memory value is short accumulated context
/// (build quirks, test layout, deploy steps), not a file; report_artifact is
/// the path for bytes.
val maxMemoryValueLen = 65536

/// Per-repo memory entry cap (#575): bounds a repo's store at 256 keys, each
/// up to maxMemoryValueLen characters (not bytes, #596 — actual storage can
/// be larger than the naive "256 x 65,536" character-count product for
/// non-ASCII content), so it can't grow without limit. Overwrites of an
/// existing key are always allowed; only new keys count.
val maxMemoryEntries = 256

@generate(Json)
pub record RememberRequest {
  pub key: String
  pub value: String
}

@generate(Json)
pub record RememberResponse {
  pub key: String
}

@generate(Json)
pub record MemoryEntry {
  pub key: String
  pub value: String
}

@generate(Json)
pub record MemoryListResponse {
  pub entries: slice[MemoryEntry]
}

@generate(Json)
pub record ForgetRequest {
  pub key: String
}

/// `status` is "deleted" (a row was removed) or "absent" (no such key) — a
/// String rather than a Bool since this schema's JSON records are all
/// TEXT-valued.
@generate(Json)
pub record ForgetResponse {
  pub key: String
  pub status: String
}

/// The (owner, repo) a session's memory is scoped to.
record SessionMemoryScope {
  ownerScope: CloudAgents.Pg.TenantScope
  repoKey: String
}

/// Resolve the owning user + normalized repo key for a session, or an
/// ApiError. A session whose repo_url yields no usable key (empty / host-only)
/// is rejected rather than writing an unscoped row.
func resolveMemoryScope(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[SessionMemoryScope, Web.ApiError] {
  val ownerRepo = match CloudAgents.Repository.sessionOwnerAndRepo(id, sc) {
    case Ok(Some(sr)) -> sr
    case Ok(None) -> return Err(Web.notFound("Session not found"))
    case Err(e) -> return Err(dbError(e))
  }
  val repoKey = CloudAgents.RepoKey.repoKeyOf(ownerRepo.repoUrl)
  if repoKey.length == 0 {
    return Err(Web.badRequest("this session has no repository to scope memory to"))
  }
  return Ok(SessionMemoryScope(ownerScope = CloudAgents.Scope.TenantScope(tenantId = sc.tenantId, userId = ownerRepo.userId), repoKey = repoKey))
}

func memoryListFor(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[MemoryListResponse, Web.ApiError] {
  val memScope = resolveMemoryScope(id, sc)?
  match CloudAgents.Repository.listMemory(memScope.ownerScope, memScope.repoKey) {
    case Ok(rows) -> {
      var acc: slice[MemoryEntry] = []
      for m in rows {
        acc = acc.append(MemoryEntry(key = m.memKey, value = m.value))
      }
      return Ok(MemoryListResponse(entries = acc))
    }
    case Err(e) -> return Err(dbError(e))
  }
}

// ─── #593: best-effort rejection of secret-shaped values ─────────────────────
//
// remember's tool description already tells the agent never to store a
// secret/token/credential (memory is kept in plaintext —
// docs/phase7-autonomy.md §4.1) but nothing server-side enforced that; only
// length was validated. These are cheap, narrow shape checks for a handful
// of common credential formats — not a general secret scanner, and
// deliberately not exhaustive: catching a meaningful fraction of accidental
// pastes via a well-known provider prefix (or an obviously
// randomly-generated token) is the explicit goal, not perfect coverage.
// False negatives (a real secret that doesn't match any shape below) are
// expected and fine — this is defense in depth, not the only place a caller
// is told not to do this.
/// Minimum length for the generic "looks randomly generated" check
/// (looksHighEntropy) below — comfortably above an ordinary short label/note
/// while still catching typical API-key/token lengths (most are 32+ chars).
val highEntropySecretMinLen = 32

/// True when `value` starts with a well-known credential/token prefix:
/// OpenAI-style secret keys (`sk-`), GitHub's token prefixes (`ghp_`
/// personal access, `gho_` OAuth, `ghs_` server-to-server), or AWS access
/// key ids (`AKIA`).
func hasKnownSecretPrefix(value: in String): Bool {
  return value.startsWith("sk-") or value.startsWith("ghp_") or value.startsWith("gho_") or value.startsWith("ghs_") or
    value.startsWith("AKIA")
}

/// The base64url alphabet minus padding (`=`) — used by isJwtShaped to check
/// a JWT segment's charset without pulling in a real base64 decoder just for
/// a shape check.
func isBase64UrlChar(c: in String): Bool {
  val isUpper = c >= "A" and c <= "Z"
  val isLower = c >= "a" and c <= "z"
  val isDigit = c >= "0" and c <= "9"
  return isUpper or isLower or isDigit or c == "-" or c == "_"
}

func isNonEmptyBase64UrlSegment(s: in String): Bool {
  if s.length == 0 {
    return false
  }
  var i = 0
  while i < s.length {
    if not isBase64UrlChar(s.substring(i, 1)) {
      return false
    }
    i = i + 1
  }
  return true
}

/// True when `value` has a JSON Web Token's `header.payload.signature`
/// shape: exactly two dots, three non-empty base64url segments, and a
/// header segment starting with `eyJ` (the base64url encoding always begins
/// with, since a JWT header is always a JSON object literal). Doesn't
/// decode or verify anything — the shape alone is distinctive enough for a
/// best-effort check.
func isJwtShaped(value: in String): Bool {
  val firstDot = CloudAgents.Text.indexOfFrom(value, ".", 0)
  if firstDot <= 0 {
    return false
  }
  val secondDot = CloudAgents.Text.indexOfFrom(value, ".", firstDot + 1)
  if secondDot < 0 {
    return false
  }
  // A JWT has exactly two dots — a third rules this out.
  if CloudAgents.Text.indexOfFrom(value, ".", secondDot + 1) >= 0 {
    return false
  }
  val header = value.substring(0, firstDot)
  val payload = value.substring(firstDot + 1, secondDot - firstDot - 1)
  val signature = value.substring(secondDot + 1, value.length - secondDot - 1)
  return header.startsWith("eyJ") and isNonEmptyBase64UrlSegment(header) and isNonEmptyBase64UrlSegment(payload) and
    isNonEmptyBase64UrlSegment(signature)
}

/// True when every character in `value` is a lowercase hex digit or a
/// hyphen — the shape of a git commit SHA (e.g. a 40-char SHA-1, all
/// lowercase hex) or a UUID (hyphenated 8-4-4-4-12 hex groups). Both are
/// common, entirely legitimate things to `remember` (e.g. "last verified
/// commit: <sha>", "deployment id: <uuid>") and neither is a secret — but
/// both are long strings mixing letters and digits that would otherwise trip
/// looksHighEntropy's generic class-mix check (#636). Deliberately narrow:
/// only excludes the specific charset {0-9, a-f, -}, so an actual secret
/// that happens to look like this (rare — real tokens are near-universally
/// mixed-case and/or use base64 punctuation) is still an accepted false
/// negative, consistent with this heuristic's best-effort, non-exhaustive
/// design (see the module comment above).
func isHexIdentifierShaped(value: in String): Bool {
  var i = 0
  while i < value.length {
    val c = value.substring(i, 1)
    val isHexDigit = (c >= "0" and c <= "9") or (c >= "a" and c <= "f")
    if not (isHexDigit or c == "-") {
      return false
    }
    i = i + 1
  }
  return true
}

/// True when `value` "looks randomly generated": at or above
/// highEntropySecretMinLen characters, no whitespace anywhere in it, made up
/// entirely of typical token characters (alphanumeric plus `-_+/=`), and
/// mixing at least two of {uppercase, lowercase, digit}. Deliberately loose
/// rather than a true entropy calculation (no floating point/log needed): an
/// ordinary short label or a sentence-shaped note almost always contains a
/// space and fails immediately, while a pasted API key/token almost always
/// passes. False positives (e.g. a lone long identifier with no spaces) are
/// possible and accepted — see the module comment above. Excludes hex/UUID-
/// shaped identifiers explicitly (isHexIdentifierShaped, #636) since those
/// are common non-secret values that would otherwise always trip the
/// class-mix check below (lowercase hex digits mix "lower" and "digit").
func looksHighEntropy(value: in String): Bool {
  if value.length < highEntropySecretMinLen {
    return false
  }
  if value.contains(" ") or value.contains("\t") or value.contains("\n") or value.contains("\r") {
    return false
  }
  if isHexIdentifierShaped(value) {
    return false
  }
  var hasUpper = false
  var hasLower = false
  var hasDigit = false
  var i = 0
  while i < value.length {
    val c = value.substring(i, 1)
    val isUpper = c >= "A" and c <= "Z"
    val isLower = c >= "a" and c <= "z"
    val isDigit = c >= "0" and c <= "9"
    val isTokenPunct = c == "-" or c == "_" or c == "+" or c == "/" or c == "="
    if not (isUpper or isLower or isDigit or isTokenPunct) {
      return false
    }
    if isUpper {
      hasUpper = true
    }
    if isLower {
      hasLower = true
    }
    if isDigit {
      hasDigit = true
    }
    i = i + 1
  }
  var classCount = 0
  if hasUpper {
    classCount = classCount + 1
  }
  if hasLower {
    classCount = classCount + 1
  }
  if hasDigit {
    classCount = classCount + 1
  }
  return classCount >= 2
}

/// Best-effort check for whether `value` looks like a secret/token/
/// credential rather than ordinary remembered context (#593). Not
/// exhaustive — see the module comment above and docs/phase7-autonomy.md
/// §4.1.
func looksLikeSecret(value: in String): Bool {
  return hasKnownSecretPrefix(value) or isJwtShaped(value) or looksHighEntropy(value)
}

/// POST /api/sessions/{id}/callbacks/memory — container-originated
/// (remember MCP tool). Upserts one entry for the session's repo.
pub func rememberHandler(
  id: in String, authHeaderValue: in String, req: in RememberRequest
): Result[RememberResponse, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val sc = authorizeCallbackToken(id, authHeaderValue)?
  if req.key.length == 0 {
    return Err(Web.badRequest("key is required"))
  }
  if not CloudAgents.Text.withinMaxLength(req.key, maxMemoryKeyLen) {
    return Err(Web.badRequest("key is too long (max " + toString(maxMemoryKeyLen) + " characters)"))
  }
  if req.value.length == 0 {
    return Err(Web.badRequest("value is required"))
  }
  if not CloudAgents.Text.withinMaxLength(req.value, maxMemoryValueLen) {
    return Err(Web.badRequest("value is too long (max " + toString(maxMemoryValueLen) + " characters)"))
  }
  if looksLikeSecret(req.value) {
    return Err(
      Web.badRequest(
        "value looks like a secret, token, or credential and was rejected — memory is stored in plaintext; use request_secret for credentials instead"
      )
    )
  }
  val memScope = resolveMemoryScope(id, sc)?
  // Per-repo entry cap (#575), enforced atomically (#586): overwriting an
  // existing key is always allowed (it doesn't grow the store); a NEW key is
  // written only while the repo is under the cap. A `false` result means the
  // cap blocked a new key.
  match CloudAgents.Repository.upsertMemoryCapped(memScope.ownerScope, memScope.repoKey, req.key, req.value, maxMemoryEntries) {
    case Ok(true) -> return Ok(RememberResponse(key = req.key))
    case Ok(false) -> return Err(
      Web.badRequest(
        "this repository is at the memory limit (max " + toString(maxMemoryEntries) +
          " entries); update or remove an existing key instead"
      )
    )
    case Err(e) -> return Err(dbError(e))
  }
}

/// GET /api/sessions/{id}/callbacks/memory[?key=] — container-originated
/// (recall MCP tool). With a `key` query param, does a targeted single-key
/// lookup (#590) instead of fetching every entry for the repo and filtering
/// client-side in the shim — the common case for `recall(key)`, which used
/// to always GET the whole store (up to maxMemoryEntries entries x
/// maxMemoryValueLen characters each) just to read one. With no `key` (or an
/// empty one), returns every entry, same as before — the "load everything at
/// session start" flow.
pub func recallHandler(
  id: in String, authHeaderValue: in String, keyFilterRaw: in Option[String]
): Result[MemoryListResponse, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val sc = authorizeCallbackToken(id, authHeaderValue)?
  match keyFilterRaw {
    case None -> return memoryListFor(id, sc)
    case Some(key) -> {
      if key.length == 0 {
        return memoryListFor(id, sc)
      }
      if not CloudAgents.Text.withinMaxLength(key, maxMemoryKeyLen) {
        return Err(Web.badRequest("key is too long (max " + toString(maxMemoryKeyLen) + " characters)"))
      }
      val memScope = resolveMemoryScope(id, sc)?
      match CloudAgents.Repository.getMemory(memScope.ownerScope, memScope.repoKey, key) {
        case Ok(Some(m)) -> {
          var acc: slice[MemoryEntry] = []
          acc = acc.append(MemoryEntry(key = m.memKey, value = m.value))
          return Ok(MemoryListResponse(entries = acc))
        }
        case Ok(None) -> return Ok(MemoryListResponse(entries = []))
        case Err(e) -> return Err(dbError(e))
      }
    }
  }
}

/// GET /api/sessions/{id}/memory — user-originated. Lets the UI inspect a
/// session's repo memory.
pub func listMemoryHandler(id: in String): Result[MemoryListResponse, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  requireOwnedSession(id)?
  return memoryListFor(id, CloudAgents.Auth.requestScope())
}

/// POST /api/sessions/{id}/callbacks/memory/forget — container-originated
/// (forget MCP tool, #592). Deletes one entry for the session's repo so a slot
/// can be freed under the cap. Idempotent: forgetting an absent key is a
/// success with status "absent", not an error.
pub func forgetHandler(
  id: in String, authHeaderValue: in String, req: in ForgetRequest
): Result[ForgetResponse, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val sc = authorizeCallbackToken(id, authHeaderValue)?
  if req.key.length == 0 {
    return Err(Web.badRequest("key is required"))
  }
  // Validate the key length the same way rememberHandler does, for
  // consistency (#594) — a valid key can never exceed this, so an over-length
  // key is a malformed request, not a lookup that should quietly miss.
  if not CloudAgents.Text.withinMaxLength(req.key, maxMemoryKeyLen) {
    return Err(Web.badRequest("key is too long (max " + toString(maxMemoryKeyLen) + " characters)"))
  }
  val memScope = resolveMemoryScope(id, sc)?
  match CloudAgents.Repository.deleteMemory(memScope.ownerScope, memScope.repoKey, req.key) {
    case Ok(true) -> return Ok(ForgetResponse(key = req.key, status = "deleted"))
    case Ok(false) -> return Ok(ForgetResponse(key = req.key, status = "absent"))
    case Err(e) -> return Err(dbError(e))
  }
}

// ─── Phase 7 §8: repo-scoped task list (add_task / list_tasks / complete_task)
//
// docs/phase7-autonomy.md §8. A cross-session, repo-scoped worklist with an
// open->done lifecycle: one session leaves a task, a later session on the
// same repo lists the open ones, does one, and marks it done. Distinct from
// the session ledger (docs/session-ledger.md), which tracks THIS session's
// batch of work items and the notes/decisions left for the human; this is a
// REPO-scoped, agent-facing shared backlog for FUTURE sessions, which an
// agent can both create AND complete. Same (user_id, repo_key) scoping, same
// container/user auth split, and the same resolve-scope-then-act shape as
// the memory slice (resolveMemoryScope above); kept as its own small local
// helper (resolveTaskScope) rather than reusing SessionMemoryScope, per this
// codebase's preference for small local duplication over premature shared
// abstraction across unrelated features.
val maxTaskDescriptionLen = 32768

/// Per-repo cap on OPEN tasks (not lifetime total): completing a task frees
/// capacity for a new one, since done tasks are history, not backlog. Reuses
/// maxMemoryEntries' value (256) for consistency with the memory slice's cap.
val maxOpenTasks = 256

@generate(Json)
pub record CreateTaskRequest {
  pub description: String
}

@generate(Json)
pub record CreateTaskResponse {
  pub id: String
}

@generate(Json)
pub record TaskSummary {
  pub id: String
  pub description: String
  pub status: String
  pub createdAt: String
  pub updatedAt: String
}

@generate(Json)
pub record TaskListResponse {
  pub tasks: slice[TaskSummary]
}

@generate(Json)
pub record CompleteTaskResponse {
  pub id: String
  pub status: String
}

/// The (owner, repo) a session's task list is scoped to.
record SessionTaskScope {
  ownerScope: CloudAgents.Pg.TenantScope
  repoKey: String
}

/// Resolve the owning user + normalized repo key for a session's task list,
/// or an ApiError — the same shape as resolveMemoryScope, with a
/// tasks-specific message.
func resolveTaskScope(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[SessionTaskScope, Web.ApiError] {
  val ownerRepo = match CloudAgents.Repository.sessionOwnerAndRepo(id, sc) {
    case Ok(Some(sr)) -> sr
    case Ok(None) -> return Err(Web.notFound("Session not found"))
    case Err(e) -> return Err(dbError(e))
  }
  val repoKey = CloudAgents.RepoKey.repoKeyOf(ownerRepo.repoUrl)
  if repoKey.length == 0 {
    return Err(Web.badRequest("this session has no repository to scope tasks to"))
  }
  return Ok(SessionTaskScope(ownerScope = CloudAgents.Scope.TenantScope(tenantId = sc.tenantId, userId = ownerRepo.userId), repoKey = repoKey))
}

func taskSummaryOf(t: in CloudAgents.Repository.RepoTask): TaskSummary {
  return TaskSummary(
    id = t.id,
    description = t.description,
    status = t.status,
    createdAt = t.createdAt,
    updatedAt = t.updatedAt
  )
}

func taskListFor(id: in String, sc: in CloudAgents.Pg.TenantScope, statusFilter: in Option[String]): Result[TaskListResponse, Web.ApiError] {
  val taskScope = resolveTaskScope(id, sc)?
  match CloudAgents.Repository.listTasks(taskScope.ownerScope, taskScope.repoKey, statusFilter) {
    case Ok(rows) -> {
      var acc: slice[TaskSummary] = []
      for t in rows {
        acc = acc.append(taskSummaryOf(t))
      }
      return Ok(TaskListResponse(tasks = acc))
    }
    case Err(e) -> return Err(dbError(e))
  }
}

/// "" / absent means "every status"; anything else must be exactly "open" or
/// "done" — a malformed filter is a client error, not a silent empty result.
func normalizeStatusFilter(raw: in Option[String]): Result[Option[String], Web.ApiError] {
  match raw {
    case None -> return Ok(value = None)
    case Some(s) -> {
      if s.length == 0 {
        return Ok(value = None)
      }
      if s != "open" and s != "done" {
        return Err(Web.badRequest("status must be 'open' or 'done'"))
      }
      return Ok(value = Some(value = s))
    }
  }
}

/// POST /api/sessions/{id}/callbacks/tasks — container-originated (add_task
/// MCP tool). Creates a new OPEN task for the session's repo, subject to the
/// per-repo open-task cap.
pub func createTaskHandler(
  id: in String, authHeaderValue: in String, req: in CreateTaskRequest
): Result[CreateTaskResponse, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val sc = authorizeCallbackToken(id, authHeaderValue)?
  if req.description.length == 0 {
    return Err(Web.badRequest("description is required"))
  }
  if not CloudAgents.Text.withinMaxLength(req.description, maxTaskDescriptionLen) {
    return Err(Web.badRequest("description is too long (max " + toString(maxTaskDescriptionLen) + " characters)"))
  }
  val taskScope = resolveTaskScope(id, sc)?
  match CloudAgents.Repository.addTaskCapped(taskScope.ownerScope, taskScope.repoKey, req.description, maxOpenTasks) {
    case Ok(r) -> {
      if r.created {
        return Ok(CreateTaskResponse(id = r.id))
      }
      return Err(
        Web.badRequest(
          "this repository is at the open task limit (max " + toString(maxOpenTasks) +
            " open tasks); complete an existing task before adding another"
        )
      )
    }
    case Err(e) -> return Err(dbError(e))
  }
}

/// GET /api/sessions/{id}/callbacks/tasks?status= — container-originated
/// (list_tasks MCP tool). `status` is optional; omit/empty for every task,
/// or pass "open"/"done" to filter.
pub func listTasksHandler(
  id: in String, authHeaderValue: in String, statusFilterRaw: in Option[String]
): Result[TaskListResponse, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val sc = authorizeCallbackToken(id, authHeaderValue)?
  val statusFilter = normalizeStatusFilter(statusFilterRaw)?
  return taskListFor(id, sc, statusFilter)
}

/// GET /api/sessions/{id}/tasks — user-originated. Lets the UI inspect a
/// session's repo task list (mirrors listMemoryHandler).
pub func listSessionTasksHandler(id: in String): Result[TaskListResponse, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  requireOwnedSession(id)?
  return taskListFor(id, CloudAgents.Auth.requestScope(), None)
}

/// POST /api/sessions/{id}/callbacks/tasks/{tid}/complete — container-
/// originated (complete_task MCP tool). Idempotent: completing an
/// already-done task succeeds as a no-op (status "done" either way). A task
/// id that doesn't exist in this exact session's (user, repo) scope 404s —
/// this never leaks whether the id exists under a DIFFERENT scope, mirroring
/// downloadArtifactHandler's session-scope check.
pub func completeTaskHandler(
  id: in String, authHeaderValue: in String, tid: in String
): Result[CompleteTaskResponse, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val sc = authorizeCallbackToken(id, authHeaderValue)?
  if tid.length == 0 {
    return Err(Web.badRequest("task id is required"))
  }
  val taskScope = resolveTaskScope(id, sc)?
  match CloudAgents.Repository.completeTask(taskScope.ownerScope, taskScope.repoKey, tid) {
    case Ok(TaskNotFound) -> return Err(Web.notFound("task not found"))
    case Ok(TaskAlreadyDone) -> return Ok(CompleteTaskResponse(id = tid, status = "done"))
    case Ok(TaskCompleted) -> return Ok(CompleteTaskResponse(id = tid, status = "done"))
    case Err(e) -> return Err(dbError(e))
  }
}

// ─── Phase 7 §5: notify ───────────────────────────────────────────────────────
//
// docs/phase7-autonomy.md §5. Fire-and-forget push to the human that an
// autonomous run reached a milestone. Persists a `notifications` row and the
// run's poll loop (CloudAgents.Docker, same place artifact_reported /
// secret_request are forwarded) emits a `notification` SSE event on the
// session's output stream. Session-scoped only — unlike memory, notify has
// no repo-scoping story in v1.
@generate(Json)
pub record NotifyRequest {
  pub summary: String
  pub level: String
}

@generate(Json)
pub record NotifyResponse {
  pub id: String
}

/// The API-facing shape of a stored notification, for the UI feed.
@generate(Json)
pub record NotificationSummary {
  pub id: String
  pub level: String
  pub summary: String
  pub createdAt: String
}

@generate(Json)
pub record NotificationListResponse {
  pub notifications: slice[NotificationSummary]
}

/// `level` is "" (defaults to "info"), "info", "done", or "blocked" — anything
/// else is a validation error (docs/phase7 §5).
func isValidNotifyLevel(level: in String): Bool {
  return level == "" or level == "info" or level == "done" or level == "blocked"
}

func normalizedNotifyLevel(level: in String): String {
  if level.length == 0 {
    return "info"
  }
  return level
}

func notificationSummaryOf(n: in CloudAgents.Repository.Notification): NotificationSummary {
  return NotificationSummary(id = n.id, level = n.level, summary = n.summary, createdAt = n.createdAt)
}

/// POST /api/sessions/{id}/callbacks/notify — container-originated (notify
/// MCP tool).
pub func createNotificationHandler(
  id: in String, authHeaderValue: in String, req: in NotifyRequest
): Result[NotifyResponse, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val sc = authorizeCallbackToken(id, authHeaderValue)?
  if req.summary.length == 0 {
    return Err(Web.badRequest("summary is required"))
  }
  // Reuses maxProgressSummaryLen (report_progress's summary cap) for
  // consistency — both are short human-facing status strings. Checked by
  // byte length, not char length, matching every other free-text field in
  // this file (see the file header comment) — a char-count check alone lets
  // a multi-byte UTF-8 payload land up to ~4x over the stated budget.
  if not CloudAgents.Text.withinMaxByteLength(req.summary, maxProgressSummaryLen) {
    return Err(Web.badRequest("summary is too long (max " + toString(maxProgressSummaryLen) + " bytes)"))
  }
  if not isValidNotifyLevel(req.level) {
    return Err(Web.badRequest("level must be one of: info, done, blocked"))
  }
  match CloudAgents.Repository.createNotification(id, sc, normalizedNotifyLevel(req.level), req.summary) {
    case Ok(n) -> return Ok(NotifyResponse(id = n.id))
    case Err(e) -> return Err(dbError(e))
  }
}

/// GET /api/sessions/{id}/notifications — user-originated, for the UI feed.
pub func listNotificationsHandler(id: in String): Result[NotificationListResponse, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  requireOwnedSession(id)?
  match CloudAgents.Repository.listNotifications(id, CloudAgents.Auth.requestScope()) {
    case Ok(ns) -> {
      var acc: slice[NotificationSummary] = []
      for n in ns {
        acc = acc.append(notificationSummaryOf(n))
      }
      return Ok(NotificationListResponse(notifications = acc))
    }
    case Err(e) -> return Err(dbError(e))
  }
}

// ─── Human-in-the-loop pending listings ──────────────────────────────────────────
@generate(Json)
pub record PendingCallbacksResponse {
  pub permissionRequests: slice[CloudAgents.Repository.PermissionRequest]
  pub userQuestions: slice[CloudAgents.Repository.UserQuestion]
  pub secretRequests: slice[CloudAgents.Repository.SecretRequest]
}

/// GET /api/sessions/{id}/callbacks/pending — user-originated.
/// Returns all currently active/pending callbacks for a session, so that the
/// frontend UI can sync up instantly on page load or after a manual refresh.
pub func listPendingCallbacksHandler(id: in String): Result[PendingCallbacksResponse, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  requireOwnedSession(id)?

  val prs = match CloudAgents.Repository.permissionRequestsCreatedAfter(id, CloudAgents.Auth.requestScope(), "0") {
    case Ok(items) -> items
    case Err(e) -> return Err(dbError(e))
  }
  val qs = match CloudAgents.Repository.userQuestionsCreatedAfter(id, CloudAgents.Auth.requestScope(), "0") {
    case Ok(items) -> items
    case Err(e) -> return Err(dbError(e))
  }
  val srs = match CloudAgents.Repository.secretRequestsCreatedAfter(id, CloudAgents.Auth.requestScope(), "0") {
    case Ok(items) -> items
    case Err(e) -> return Err(dbError(e))
  }

  var filteredPrs: slice[CloudAgents.Repository.PermissionRequest] = []
  for pr in prs {
    if pr.status == "pending" {
      filteredPrs = filteredPrs.append(pr)
    }
  }

  var filteredQs: slice[CloudAgents.Repository.UserQuestion] = []
  for q in qs {
    if q.status == "pending" {
      filteredQs = filteredQs.append(q)
    }
  }

  var filteredSrs: slice[CloudAgents.Repository.SecretRequest] = []
  for sr in srs {
    if sr.status == "pending" {
      filteredSrs = filteredSrs.append(sr)
    }
  }

  return Ok(
    PendingCallbacksResponse(
      permissionRequests = filteredPrs,
      userQuestions = filteredQs,
      secretRequests = filteredSrs
    )
  )
}
