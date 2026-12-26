//! CloudAgents.EgressCollectorHandlers: the internal endpoint the egress log collector posts
//! to (docs/egress-policy.md "Collection"). SECURITY-SENSITIVE: whoever holds its token
//! writes what any run connected to. It sits under `/api/maintenance/`, which the public
//! listener never serves, and takes only its own token.
@runtime_checked
package CloudAgents.EgressCollectorHandlers

import Std.Core
import Std.Collections
import Std.Environment
import Web
import CloudAgents.Db
import CloudAgents.Scope
import CloudAgents.Text
import CloudAgents.EgressLines
import CloudAgents.PgStore.Egress as Store

pub val route = "/api/maintenance/egress-lines"

val tokenEnv = "CLOUD_AGENTS_EGRESS_COLLECTOR_TOKEN"

val maxBodyChars = 1048576

/// Whether `header` is `Bearer <the configured token>`; false when the token is unset or
/// under 32 characters.
pub func authorised(header: in String, configured: in String): Bool {
  if configured.length < 32 or not header.startsWith("Bearer ") {
    return false
  }
  return CloudAgents.Text.constantTimeEquals(header.substring(7, header.length - 7), configured)
}

/// Store one batch. Lines are grouped by the tenant of their session; a session that does
/// not exist is skipped. Each tenant applies a batch at most once, so a retry after a
/// partial failure completes it without counting anything twice.
pub func apply(batch: in CloudAgents.EgressLines.EgressBatch): Result[Unit, String] {
  // Each session is resolved once; `owners` and `ids` are parallel.
  val ids: List[String] = newList()
  val owners: List[CloudAgents.Scope.TenantScope] = newList()
  val unknown: List[String] = newList()
  var i = 0
  while i < batch.lines.count {
    val id = batch.lines[i].sessionId
    if not ids.contains(id) and not unknown.contains(id) {
      match Store.sessionScope(id) {
        case Ok(Some(owner)) -> {
          ids.add(id)
          owners.add(owner)
        }
        case Ok(None) -> match Store.runScopeOf(id) {
          case Ok(Some(owner)) -> {
            ids.add(id)
            owners.add(owner)
          }
          case Ok(None) -> unknown.add(id)
          case Err(e) -> return Err(CloudAgents.Db.dbErrorMessage(e))
        }
        case Err(e) -> return Err(CloudAgents.Db.dbErrorMessage(e))
      }
    }
    i = i + 1
  }
  val done: List[String] = newList()
  var s = 0
  while s < ids.count {
    val owner = owners[s]
    if not done.contains(owner.tenantId) {
      done.add(owner.tenantId)
      val mine: List[CloudAgents.EgressLines.EgressLine] = newList()
      var k = 0
      while k < batch.lines.count {
        var j = 0
        while j < ids.count {
          if ids[j] == batch.lines[k].sessionId and owners[j].tenantId == owner.tenantId {
            mine.add(batch.lines[k])
          }
          j = j + 1
        }
        k = k + 1
      }
      match Store.addLines(owner, batch.batch, mine) {
        case Ok(_) -> ()
        case Err(e) -> return Err(CloudAgents.Db.dbErrorMessage(e))
      }
      match Store.pruneBatches(owner) {
        case Ok(_) -> ()
        case Err(e) -> println("WARNING: egress batch names were not pruned: " + CloudAgents.Db.dbErrorMessage(e))
      }
    }
    s = s + 1
  }
  // Lines of a session that no longer exists cannot be attributed: the record has a hole.
  if unknown.count > 0 {
    println("WARNING: egress lines of " + toString(unknown.count) + " unknown session(s) were dropped")
  }
  return match Store.recordProgress(batch.readThrough, batch.gap or unknown.count > 0) {
    case Ok(_) -> Ok(())
    case Err(e) -> Err(CloudAgents.Db.dbErrorMessage(e))
  }
}

// Refs are letters, digits, '.', '-' and '_', so they need no escaping.
func refList(refs: in List[String]): String {
  var acc = "["
  var i = 0
  while i < refs.count {
    acc = acc + (if i == 0 { "\"" } else { ",\"" }) + refs[i] + "\""
    i = i + 1
  }
  return acc + "]"
}

/// `POST /api/maintenance/egress-lines`: 404 with no token configured, 401 for a wrong one.
pub func handle(authHeader: in String, body: in String): Web.Response {
  val configured = Std.Environment.getVarOrDefault(tokenEnv, "")
  if configured.length < 32 {
    return Web.errorResponse(Web.notFound("not found"))
  }
  if not authorised(authHeader, configured) {
    return Web.errorResponse(Web.unauthorized("invalid or missing bearer token"))
  }
  if body.length > maxBodyChars {
    return Web.errorResponse(Web.badRequest("batch too large"))
  }
  val batch = match CloudAgents.EgressLines.decodeBatch(body) {
    case Ok(b) -> b
    case Err(msg) -> return Web.errorResponse(Web.badRequest(msg))
  }
  return match apply(batch) {
    case Ok(_) -> match Store.revocations(batch.applied) {
      case Ok(refs) -> Web.json(200, "{\"ok\":true,\"revoked\":" + refList(refs) + "}")
      case Err(e) -> {
        println("WARNING: egress revocations not read: " + CloudAgents.Db.dbErrorMessage(e))
        Web.errorResponse(Web.internalError("database unavailable"))
      }
    }
    case Err(msg) -> {
      println("WARNING: an egress batch was not stored: " + msg)
      Web.errorResponse(Web.internalError("database unavailable"))
    }
  }
}
