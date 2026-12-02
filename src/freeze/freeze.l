//! CloudAgents.Freeze — the pure core of the kill switch (docs/kill-switch.md):
//! the scopes a freeze can have, validation of a scope named by a request, the
//! decision "is this tenant and user frozen", and who may freeze or unfreeze what.
//!
//! Nothing here touches the database, the environment or the request thread, so it
//! is unit-testable. `CloudAgents.PgStore.Freezes` stores the state and answers the
//! one question every run and credential path asks; `CloudAgents.FreezeHandlers`
//! serves the routes.
//!
//! A freeze has a scope:
//! - `global`: every tenant and user;
//! - `tenant`: one tenant (an organisation, or a personal tenant);
//! - `user`: one user, in one tenant (`tenantId` set) or in every tenant
//!   (`tenantId` empty, operator only).
//! A run or credential delivery for `(tenantId, userId)` is refused when ANY active
//! freeze applies to it.
@runtime_checked
package CloudAgents.Freeze

import Std.Core
import CloudAgents.Audit

pub val maxIdLen = 200

pub val maxReasonLen = 500

pub val scopeGlobal = "global"

pub val scopeTenant = "tenant"

pub val scopeUser = "user"

/// What a freeze applies to. `kind` is `global`, `tenant` or `user`; the ids that
/// do not belong to the kind are `""`.
pub record FreezeKey {
  pub kind: String
  pub tenantId: String
  pub userId: String
}

/// One active freeze as stored.
pub record ActiveFreeze {
  pub kind: String
  pub tenantId: String
  pub userId: String
  pub reason: String
  pub frozenBy: String
  pub frozenAt: String
  pub byOperator: Bool
  /// Who placed it: `operator`, `owner` or `admin` ("" for none recorded).
  pub placedByRole: String
}

pub func isKnownKind(kind: in String): Bool {
  return kind == scopeGlobal or kind == scopeTenant or kind == scopeUser
}

/// A request's scope as a key, or the reason it is not acceptable. An id must
/// survive `CloudAgents.Audit.sanitize` unchanged (printable ASCII, none of the
/// characters an audit line reserves), so what is stored is exactly what was named.
pub func validateKey(kind: in String, tenantId: in String, userId: in String): Result[FreezeKey, String] {
  if not isKnownKind(kind) {
    return Err(error = "scope must be one of: global, tenant, user")
  }
  if tenantId.length > 0 and CloudAgents.Audit.sanitize(tenantId, maxIdLen) != tenantId {
    return Err(error = "tenantId is not acceptable")
  }
  if userId.length > 0 and CloudAgents.Audit.sanitize(userId, maxIdLen) != userId {
    return Err(error = "userId is not acceptable")
  }
  if kind == scopeGlobal {
    if tenantId.length > 0 or userId.length > 0 {
      return Err(error = "a global freeze names no tenant or user")
    }
  }
  if kind == scopeTenant {
    if tenantId.length == 0 {
      return Err(error = "tenantId is required for a tenant freeze")
    }
    if userId.length > 0 {
      return Err(error = "a tenant freeze names no user")
    }
  }
  if kind == scopeUser {
    if userId.length == 0 {
      return Err(error = "userId is required for a user freeze")
    }
  }
  return Ok(value = FreezeKey(kind = kind, tenantId = tenantId, userId = userId))
}

/// The reason text as stored: sanitised and capped.
pub func cleanReason(reason: in String): String {
  return CloudAgents.Audit.sanitize(reason, maxReasonLen)
}

/// The audit target for a key: `global`, `tenant:<id>`, `user:<id>` or
/// `user:<id>@<tenant>`.
pub func targetLabel(k: in FreezeKey): String {
  if k.kind == scopeGlobal {
    return "global"
  }
  if k.kind == scopeTenant {
    return "tenant:" + k.tenantId
  }
  if k.tenantId.length > 0 {
    return "user:" + k.userId + "@" + k.tenantId
  }
  return "user:" + k.userId
}

/// Whether the freeze applies to a run or delivery for `tenantId` and `userId`.
pub func appliesTo(f: in ActiveFreeze, tenantId: in String, userId: in String): Bool {
  if f.kind == scopeGlobal {
    return true
  }
  if f.kind == scopeTenant {
    return f.tenantId == tenantId
  }
  if f.kind == scopeUser {
    return f.userId == userId and (f.tenantId.length == 0 or f.tenantId == tenantId)
  }
  return false
}

/// The freeze that applies, widest first (global, then tenant, then user), or None.
pub func firstMatch(actives: in slice[ActiveFreeze], tenantId: in String, userId: in String): Option[ActiveFreeze] {
  val order: slice[String] = [scopeGlobal, scopeTenant, scopeUser]
  for kind in order {
    for f in actives {
      if f.kind == kind and appliesTo(f, tenantId, userId) {
        return Some(value = f)
      }
    }
  }
  return None
}

/// What a refused run or delivery is told: the scope only, never the reason text
/// or who placed it.
pub func refusalMessage(f: in ActiveFreeze): String {
  var scopeWord = "this user"
  if f.kind == scopeGlobal {
    scopeWord = "the deployment"
  }
  if f.kind == scopeTenant {
    scopeWord = "this organisation"
  }
  return "frozen: the kill switch is active for " + scopeWord + "; no new runs or secret deliveries until it is lifted"
}

/// The message when the freeze state could not be read: refused, because a run
/// that cannot be shown to be allowed is not started.
pub func unknownStateMessage(): String {
  return "frozen: the kill switch state could not be read, so the request is refused"
}

// ─── Who may freeze or unfreeze what ─────────────────────────────────────────
/// The outcome of an authorisation check. `kind` is `forbidden` or `not_found`
/// when refused (a caller with no membership of the organisation learns nothing,
/// as the organisation routes do).
pub record Authz {
  pub allowed: Bool
  pub kind: String
  pub message: String
}

func allow(): Authz {
  return Authz(allowed = true, kind = "", message = "")
}

func forbid(message: in String): Authz {
  return Authz(allowed = false, kind = "forbidden", message = message)
}

/// The rank of a placer's role: the operator above an owner above an admin.
pub func roleRank(role: in String): Int {
  if role == "operator" {
    return 3
  }
  if role == "owner" {
    return 2
  }
  if role == "admin" {
    return 1
  }
  return 0
}

/// The role recorded on a freeze a caller places: `operator` for the operator
/// token, else their organisation role.
pub func placerRole(isOperator: in Bool, callerRole: in String): String {
  if isOperator {
    return "operator"
  }
  return callerRole
}

/// May a caller of `callerRole` (`operator`, `owner` or `admin`) lift a freeze placed
/// by `placedByRole`? Only the same role or a higher one: an operator freeze only by
/// the operator, an owner's by an owner or the operator, an admin's by an admin, an
/// owner or the operator.
pub func mayLift(callerRole: in String, placedByRole: in String): Bool {
  return roleRank(callerRole) >= roleRank(placedByRole)
}

/// May the caller freeze (or, with `lifting`, unfreeze) `key`?
/// - the operator token may touch any scope and lift any freeze;
/// - an organisation owner or admin may touch their own tenant's USERS, and an
///   owner also the tenant as a whole, in that tenant only. A tenant-wide freeze
///   stops the owners' own runs, so an admin may neither place nor lift one;
/// - an admin may not freeze an owner;
/// - a plain member, or a caller with no active role, may touch nothing;
/// - nobody but the operator may touch `global`, or a user across all tenants;
/// - a freeze is lifted only by the role that placed it or a higher one;
/// - a caller who is currently frozen (`callerFrozen`) may not unfreeze anything
///   unless they are the operator, so a frozen account cannot lift its own freeze.
/// `callerRole` is the caller's active role in `callerTenantId` (`""` when none);
/// `targetRole` is the target user's active role in `key.tenantId` (`""` when
/// not a member); `placedByRole` is the stored freeze's placer, when lifting.
pub func authorize(
  isOperator: in Bool,
  callerRole: in String,
  callerTenantId: in String,
  key: in FreezeKey,
  targetRole: in String,
  placedByRole: in String,
  lifting: in Bool,
  callerFrozen: in Bool
): Authz {
  if isOperator {
    return allow()
  }
  if callerRole.length == 0 {
    return Authz(allowed = false, kind = "not_found", message = "organisation not found")
  }
  if callerRole != "owner" and callerRole != "admin" {
    return forbid("only an owner or admin can use the kill switch")
  }
  if key.kind == scopeGlobal {
    return forbid("only the operator can use the global kill switch")
  }
  if key.tenantId != callerTenantId {
    return forbid("an owner or admin can only use the kill switch for their own organisation")
  }
  if lifting and callerFrozen {
    return forbid("you are frozen; only the operator or another owner can lift it")
  }
  if key.kind == scopeTenant and callerRole != "owner" {
    return forbid("only an owner can freeze or unfreeze the whole organisation")
  }
  if key.kind == scopeUser {
    if targetRole.length == 0 {
      return forbid("that user is not an active member of this organisation")
    }
    if targetRole == "owner" and callerRole != "owner" {
      return forbid("only an owner can freeze an owner")
    }
  }
  if lifting and not mayLift(callerRole, placedByRole) {
    return forbid("this freeze was placed by a higher role; only that role or the operator can lift it")
  }
  return allow()
}

// ─── Stopping running containers: the summary ────────────────────────────────
/// What a freeze's stop sweep did. `listed` is how many sessions it handled with a
/// run or a container in scope; `stopped` how many containers it stopped, `failed`
/// how many it could not, `noContainer` how many were mid-start with no container
/// yet (they are cancelled, and the start path refuses them), `unknown` how many
/// have been running for longer than the start grace with NO container id on
/// record (the sweep cannot find their container: look on the Docker host) and
/// `skipped` how many it left for another call because the time budget ran out.
pub record StopSummary {
  pub listed: Int
  pub stopped: Int
  pub failed: Int
  pub noContainer: Int
  pub unknown: Int
  pub skipped: Int
}

pub func emptySummary(): StopSummary {
  return StopSummary(listed = 0, stopped = 0, failed = 0, noContainer = 0, unknown = 0, skipped = 0)
}

pub func addStopped(s: in StopSummary): StopSummary {
  return StopSummary(listed = s.listed + 1, stopped = s.stopped + 1, failed = s.failed, noContainer = s.noContainer, unknown = s.unknown, skipped = s.skipped)
}

pub func addFailed(s: in StopSummary): StopSummary {
  return StopSummary(listed = s.listed + 1, stopped = s.stopped, failed = s.failed + 1, noContainer = s.noContainer, unknown = s.unknown, skipped = s.skipped)
}

pub func addNoContainer(s: in StopSummary): StopSummary {
  return StopSummary(listed = s.listed + 1, stopped = s.stopped, failed = s.failed, noContainer = s.noContainer + 1, unknown = s.unknown, skipped = s.skipped)
}

pub func addUnknown(s: in StopSummary): StopSummary {
  return StopSummary(listed = s.listed + 1, stopped = s.stopped, failed = s.failed, noContainer = s.noContainer, unknown = s.unknown + 1, skipped = s.skipped)
}

pub func addSkipped(s: in StopSummary): StopSummary {
  return StopSummary(listed = s.listed + 1, stopped = s.stopped, failed = s.failed, noContainer = s.noContainer, unknown = s.unknown, skipped = s.skipped + 1)
}

/// The sweep's time budget, in milliseconds: past it the rest are skipped.
pub val stopBudgetMs: Long = 240000.toLong()

/// How many sessions one sweep handles at most (the store is asked for one more, to
/// know whether anything was left).
pub val maxSweep: Int = 5000

/// A run with no container id on record is "mid-start" for this long (seconds); a
/// run that has been RUNNING longer than this and still has no container id is one
/// the sweep cannot find a container for.
pub val startGraceSeconds: Int = 120

/// Whether a listing of `returned` rows, asked for `cap + 1`, left sessions behind.
pub func batchTruncated(returned: in Int, cap: in Int): Bool {
  return returned > cap
}

/// Whether a session with no container id is past the start grace.
pub func isUnknownNoContainer(containerId: in String, ageSeconds: in Int): Bool {
  return containerId.length == 0 and ageSeconds > startGraceSeconds
}
