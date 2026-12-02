//! CloudAgents.FreezeHandlers — the kill switch's routes (docs/kill-switch.md):
//! `POST /api/admin/freeze`, `POST /api/admin/unfreeze` and `GET /api/admin/freeze`.
//!
//! Storage is `CloudAgents.PgStore.Freezes`, the rules are the pure
//! `CloudAgents.Freeze`. This package authorises the caller (the operator token for
//! any scope; an owner or admin of the ACTIVE organisation for that organisation
//! and its active members; never a plain member), records the state BEFORE it
//! stops anything, then sweeps: callback tokens in scope are invalidated and every
//! running session in scope is cancelled and its container stopped, best-effort per
//! session, with a summary. Every freeze, unfreeze and refused attempt is recorded
//! as a security event (`freeze` / `unfreeze`), never with more than identifiers.
//!
//! Stopping a container goes through the `ContainerStopper` interface so the sweep
//! is tested against a fake; `CloudAgents.FreezeDocker` is the real one.
package CloudAgents.FreezeHandlers

import Std.Core
import Std.Json
import Web
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.Db
import CloudAgents.Freeze
import CloudAgents.PgStore.Freezes
import CloudAgents.PgStore.Orgs
import CloudAgents.Repository
import CloudAgents.Scope
import CloudAgents.SecurityEvents
import CloudAgents.SessionStore
import CloudAgents.Streaming

/// What the sweep needs from the container world: stop (and remove) one container.
/// Stopping a container that is already gone succeeds.
pub interface ContainerStopper {
  func stopContainer(containerId: in String): Result[Unit, String]
}

/// A freeze or unfreeze request: `{"scope":"tenant","tenantId":"...","userId":"...","reason":"..."}`.
/// Only `scope` is required; a missing `tenantId`, `userId` or `reason` is "". The
/// wire key is `scope` (a reserved word in Lyric, hence `scopeKind` here).
pub record FreezeRequest {
  pub scopeKind: String
  pub tenantId: String
  pub userId: String
  pub reason: String
}

func stringField(root: in Std.Json.JsonElement, name: in String): Result[String, String] {
  return match Std.Json.tryGetProperty(root, name) {
    case None -> Ok(value = "")
    case Some(el) -> {
      if Std.Json.valueKind(el) == 3 {
        Ok(value = Std.Json.getString(el))
      } else {
        Err(error = name + " must be a string")
      }
    }
  }
}

/// Decode a request body without ever throwing: invalid JSON, a non-object body or
/// a mistyped field is an `Err` naming the problem.
pub func parseFreezeRequest(body: in String): Result[FreezeRequest, String] {
  val doc = match Std.Json.tryParseJson(body) {
    case Ok(d) -> d
    case Err(_) -> return Err(error = "the body is not valid JSON")
  }
  defer {
    Std.Json.disposeJson(doc)
  }
  val root = Std.Json.rootElement(doc)
  if Std.Json.valueKind(root) != 1 {
    return Err(error = "the body must be a JSON object")
  }
  val kind = stringField(root, "scope")?
  if kind.length == 0 {
    return Err(error = "scope is required (global, tenant or user)")
  }
  val tenantId = stringField(root, "tenantId")?
  val userId = stringField(root, "userId")?
  val reason = stringField(root, "reason")?
  return Ok(value = FreezeRequest(scopeKind = kind, tenantId = tenantId, userId = userId, reason = reason))
}

/// The sweep's outcome: the counts, and why the listing failed when it did (the
/// scope is frozen regardless).
pub record SweepResult {
  pub summary: CloudAgents.Freeze.StopSummary
  pub tokensInvalidated: Int
  pub listError: String
}

func str(s: in String): String {
  return "\"" + CloudAgents.Streaming.jsonEscape(s) + "\""
}

func boolJson(b: in Bool): String {
  return if b { "true" } else { "false" }
}

func dbFailure(e: in CloudAgents.Db.DbError): Web.ApiError {
  println("ERROR: kill switch: " + CloudAgents.Db.dbErrorMessage(e))
  return Web.internalError("database unavailable")
}

func refusal(a: in CloudAgents.Freeze.Authz): Web.ApiError {
  if a.kind == "not_found" {
    return Web.notFound(a.message)
  }
  return Web.forbidden(a.message)
}

func activeJson(f: in CloudAgents.Freeze.ActiveFreeze): String {
  return "{\"scope\":" + str(f.kind) + ",\"tenantId\":" + str(f.tenantId) + ",\"userId\":" + str(f.userId) +
    ",\"reason\":" +
    str(f.reason) +
    ",\"frozenBy\":" +
    str(f.frozenBy) +
    ",\"frozenAt\":" +
    str(f.frozenAt) +
    ",\"byOperator\":" +
    boolJson(f.byOperator) +
    "}"
}

pub func summaryJson(r: in SweepResult): String {
  val s = r.summary
  return "{\"listed\":" + toString(s.listed) + ",\"stopped\":" + toString(s.stopped) + ",\"failed\":" + toString(s.failed) +
    ",\"noContainer\":" +
    toString(s.noContainer) +
    ",\"skipped\":" +
    toString(s.skipped) +
    ",\"tokensInvalidated\":" +
    toString(r.tokensInvalidated) +
    ",\"listError\":" +
    str(r.listError) +
    "}"
}

// ─── The sweep ───────────────────────────────────────────────────────────────
/// Stop everything in `key`'s scope. Idempotent and safe to repeat: tokens are
/// cleared, each session's cancel marker is set (a run that has no container yet
/// never starts one), and each container is stopped. One session's failure never
/// stops the rest; a time budget (`stopBudgetMs`) leaves the remainder `skipped`
/// for the next call.
pub func sweep(key: in CloudAgents.Freeze.FreezeKey, stopper: in ContainerStopper): SweepResult {
  var summary = CloudAgents.Freeze.emptySummary()
  var tokens = 0
  match CloudAgents.PgStore.Freezes.invalidateTokensInScope(key) {
    case Ok(n) -> {
      tokens = n
    }
    case Err(e) -> println("ERROR: kill switch: could not invalidate callback tokens: " + CloudAgents.Db.dbErrorMessage(e))
  }
  val refs = match CloudAgents.PgStore.Freezes.sessionsInScope(key, CloudAgents.Freeze.maxSweep) {
    case Ok(v) -> v
    case Err(e) -> {
      println("ERROR: kill switch: could not list sessions to stop: " + CloudAgents.Db.dbErrorMessage(e))
      return SweepResult(summary = summary, tokensInvalidated = tokens, listError = "could not list running sessions")
    }
  }
  val started = CloudAgents.Repository.nowMillisLong()
  for r in refs {
    if CloudAgents.Repository.nowMillisLong() - started > CloudAgents.Freeze.stopBudgetMs {
      summary = CloudAgents.Freeze.addSkipped(summary)
    } else {
      val sc = CloudAgents.Scope.TenantScope(tenantId = r.tenantId, userId = r.userId)
      match CloudAgents.SessionStore.requestCancel(r.id, sc) {
        case Ok(_) -> ()
        case Err(e) -> println("WARNING: kill switch: could not mark session " + r.id + " cancelled: " + CloudAgents.Db.dbErrorMessage(e))
      }
      if r.containerId.length == 0 {
        // Mid-start: no container to stop. The cancel marker and the freeze check on
        // the start path keep one from ever being started.
        val _ = CloudAgents.Repository.finishSessionRuns(r.id, sc, "cancelled")
        summary = CloudAgents.Freeze.addNoContainer(summary)
      } else {
        match stopper.stopContainer(r.containerId) {
          case Ok(_) -> {
            val _ = CloudAgents.Repository.finishSessionRuns(r.id, sc, "cancelled")
            summary = CloudAgents.Freeze.addStopped(summary)
          }
          case Err(msg) -> {
            println("WARNING: kill switch: could not stop the container of session " + r.id + ": " + msg)
            summary = CloudAgents.Freeze.addFailed(summary)
          }
        }
      }
    }
  }
  return SweepResult(summary = summary, tokensInvalidated = tokens, listError = "")
}

// ─── Resolving the request ───────────────────────────────────────────────────
/// Everything about the caller an authorisation needs, read once at entry.
record Caller {
  userId: String
  actor: String
  tenantId: String
  isOperator: Bool
  role: String
}

func readCaller(): Result[Caller, Web.ApiError] {
  val sc = CloudAgents.Auth.requestScope()
  val isOp = CloudAgents.SecurityEvents.isOperatorRequest()
  var role = ""
  if not isOp {
    role = match CloudAgents.PgStore.Orgs.activeRoleOf(sc.userId, sc.tenantId) {
      case Ok(r) -> r
      case Err(e) -> return Err(error = dbFailure(e))
    }
  }
  return Ok(
    value = Caller(
      userId = sc.userId,
      actor = CloudAgents.SecurityEvents.actorLabel(sc.userId),
      tenantId = sc.tenantId,
      isOperator = isOp,
      role = role
    )
  )
}

/// The request's key. An owner or admin does not have to repeat their own
/// organisation: an empty `tenantId` means the active one for them (never "every
/// tenant", which only the operator can name).
func keyOf(req: in FreezeRequest, caller: in Caller): Result[CloudAgents.Freeze.FreezeKey, Web.ApiError] {
  var tenantId = req.tenantId
  if not caller.isOperator and tenantId.length == 0 and req.scopeKind != CloudAgents.Freeze.scopeGlobal {
    tenantId = caller.tenantId
  }
  return match CloudAgents.Freeze.validateKey(req.scopeKind, tenantId, req.userId) {
    case Ok(k) -> Ok(value = k)
    case Err(m) -> Err(error = Web.badRequest(m))
  }
}

/// The target user's role in the key's tenant, for a user freeze by a non-operator.
func targetRoleOf(key: in CloudAgents.Freeze.FreezeKey, caller: in Caller): Result[String, Web.ApiError] {
  if caller.isOperator or key.kind != CloudAgents.Freeze.scopeUser {
    return Ok(value = "")
  }
  return match CloudAgents.PgStore.Orgs.activeRoleOf(key.userId, key.tenantId) {
    case Ok(r) -> Ok(value = r)
    case Err(e) -> Err(error = dbFailure(e))
  }
}

/// The tenant a security event about `key` is filed under: the key's own tenant,
/// or "" for global and for a user across tenants.
func eventTenant(key: in CloudAgents.Freeze.FreezeKey): String {
  return key.tenantId
}

/// Record a refused attempt. Filed under the organisation only when the caller is
/// one of its active members (they were refused a right they lack); any other
/// refusal has no tenant, so a stranger can never write into another organisation's
/// trail (the same rule as `recordOrgRefusal`).
func auditRefused(
  action: in CloudAgents.Audit.Action, key: in CloudAgents.Freeze.FreezeKey, caller: in Caller, a: in CloudAgents.Freeze.Authz
): Unit {
  val member = caller.role.length > 0 and a.kind == "forbidden"
  val tenant = if member { caller.tenantId } else { "" }
  val reason = if a.kind == "forbidden" { CloudAgents.Audit.RsNotAllowed } else { CloudAgents.Audit.RsInvalid }
  CloudAgents.SecurityEvents.record(
    tenant, caller.actor, action, CloudAgents.Freeze.targetLabel(key), CloudAgents.Audit.OutFailure, reason
  )
  return ()
}

// ─── The routes ──────────────────────────────────────────────────────────────
/// `POST /api/admin/freeze`: freeze `scope`, then stop what runs in it.
pub func freezeHandler(req: in FreezeRequest, stopper: in ContainerStopper): Result[String, Web.ApiError] {
  val caller = readCaller()?
  val key = keyOf(req, caller)?
  val targetRole = targetRoleOf(key, caller)?
  val a = CloudAgents.Freeze.authorize(caller.isOperator, caller.role, caller.tenantId, key, targetRole, false, false)
  if not a.allowed {
    auditRefused(CloudAgents.Audit.ActFreeze, key, caller, a)
    return Err(error = refusal(a))
  }
  val already = match CloudAgents.PgStore.Freezes.setFreeze(key, caller.actor, caller.isOperator, CloudAgents.Freeze.cleanReason(req.reason)) {
    case Ok(was) -> was
    case Err(e) -> return Err(error = dbFailure(e))
  }
  // The state is durable from here: whatever the sweep manages, the scope is frozen.
  CloudAgents.SecurityEvents.record(
    eventTenant(key), caller.actor, CloudAgents.Audit.ActFreeze, CloudAgents.Freeze.targetLabel(key),
    CloudAgents.Audit.OutSuccess, CloudAgents.Audit.RsNone
  )
  val swept = sweep(key, stopper)
  return Ok(
    value = "{\"frozen\":true,\"alreadyFrozen\":" + boolJson(already) + ",\"scope\":" + str(key.kind) + ",\"tenantId\":" +
      str(key.tenantId) +
      ",\"userId\":" +
      str(key.userId) +
      ",\"sweep\":" +
      summaryJson(swept) +
      "}"
  )
}

/// `POST /api/admin/unfreeze`: lift the freeze on `scope`. Nothing is restarted: a
/// cancelled run stays cancelled and a user sends again.
pub func unfreezeHandler(req: in FreezeRequest): Result[String, Web.ApiError] {
  val caller = readCaller()?
  val key = keyOf(req, caller)?
  val targetRole = targetRoleOf(key, caller)?
  val placedByOperator = match CloudAgents.PgStore.Freezes.currentState(key) {
    case Ok(Some(f)) -> f.byOperator
    case Ok(None) -> false
    case Err(e) -> return Err(error = dbFailure(e))
  }
  val a = CloudAgents.Freeze.authorize(caller.isOperator, caller.role, caller.tenantId, key, targetRole, placedByOperator, true)
  if not a.allowed {
    auditRefused(CloudAgents.Audit.ActUnfreeze, key, caller, a)
    return Err(error = refusal(a))
  }
  val lifted = match CloudAgents.PgStore.Freezes.clearFreeze(key, caller.actor, caller.isOperator) {
    case Ok(b) -> b
    case Err(e) -> return Err(error = dbFailure(e))
  }
  if lifted {
    CloudAgents.SecurityEvents.record(
      eventTenant(key), caller.actor, CloudAgents.Audit.ActUnfreeze, CloudAgents.Freeze.targetLabel(key),
      CloudAgents.Audit.OutSuccess, CloudAgents.Audit.RsNone
    )
  }
  return Ok(
    value = "{\"unfrozen\":" + boolJson(lifted) + ",\"scope\":" + str(key.kind) + ",\"tenantId\":" + str(key.tenantId) +
      ",\"userId\":" +
      str(key.userId) +
      "}"
  )
}

/// `GET /api/admin/freeze`: whether the caller is frozen, and (for the operator, an
/// owner or an admin) the active freezes they may see: the operator sees all; an
/// owner or admin sees their organisation's tenant and user freezes, and only the
/// fact of a global one. A plain member sees only whether they are frozen.
pub func statusHandler(): Result[String, Web.ApiError] {
  val caller = readCaller()?
  val actives = match CloudAgents.PgStore.Freezes.listActive() {
    case Ok(v) -> v
    case Err(e) -> return Err(error = dbFailure(e))
  }
  val mine = CloudAgents.Freeze.firstMatch(actives, caller.tenantId, caller.userId)
  val frozen = match mine {
    case Some(_) -> true
    case None -> false
  }
  val effective = match mine {
    case Some(f) -> f.kind
    case None -> ""
  }
  val canManage = caller.isOperator or caller.role == "owner" or caller.role == "admin"
  var parts: slice[String] = []
  if canManage {
    for f in actives {
      val visible = caller.isOperator or (f.kind != CloudAgents.Freeze.scopeGlobal and f.tenantId == caller.tenantId)
      if visible {
        parts = parts.append(activeJson(f))
      }
    }
  }
  var list = ""
  var first = true
  for p in parts {
    list = if first { p } else { list + "," + p }
    first = false
  }
  var globalActive = false
  for f in actives {
    if f.kind == CloudAgents.Freeze.scopeGlobal {
      globalActive = true
    }
  }
  return Ok(
    value = "{\"frozen\":" + boolJson(frozen) + ",\"effectiveScope\":" + str(effective) + ",\"canManage\":" +
      boolJson(canManage) +
      ",\"tenantId\":" +
      str(caller.tenantId) +
      ",\"globalActive\":" +
      boolJson(globalActive and canManage) +
      ",\"freezes\":[" +
      list +
      "]}"
  )
}
