//! CloudAgents.PgStore.Reencrypt — `dotnet bin/CloudAgents.dll --reencrypt`
//! (docs/secret-rotation.md): rewrites every stored ciphertext under the CURRENT
//! ENCRYPTION_KEY, so the previous key can be retired.
//!
//! Every column that holds ciphertext, and only those, is listed in `targets()`:
//! `credentials.value_encrypted` and `github_oauth_refresh.refresh_token` (user-owned),
//! `tenant_graph_ingest_tokens.value_encrypted`, `tenant_ingress_keys.value_encrypted`, `tenant_platform_mint_keys.value_encrypted`, `tenant_github_apps.key_encrypted` and
//! `tenant_model_credentials.value_encrypted` (tenant-owned, the last with several rows a tenant, keyed by `name`) and
//! `web_sessions.github_token_encrypted` (global). A test enumerates the schema and fails when
//! a new `*_encrypted` column is not listed here.
//!
//! The command runs as the SERVICE role (LYRIC_CONFIG_DB_CONNECTION_URL), not the owner. Row-level
//! security binds every role, the owner included, so no role can read all tenants at once; the
//! service role is the one that already reads and writes exactly these rows, it can list `users`
//! and `tenants`, and it needs no extra grant. The command visits each user and each tenant in its
//! own scoped transaction (one batch), so isolation is exactly what the running service has.
//!
//! Idempotent and resumable: a row already under the current key is left alone, so a run that is
//! interrupted (or capped with `--limit N`) is finished by running it again. Each rewrite is a
//! compare-and-swap (`WHERE value = <the old blob>`), so a value changed by the running service
//! meanwhile is not overwritten with stale plaintext. Nothing here prints or logs a value.
@runtime_checked
package CloudAgents.PgStore.Reencrypt

import Std.Core
import Db
import CloudAgents.Crypto
import CloudAgents.Db
import CloudAgents.Pg
import CloudAgents.PgStore
import CloudAgents.ReencryptPlan
import CloudAgents.Scope

/// One column that holds ciphertext.
pub record Target {
  pub name: String
  pub table: String
  /// `user`, `tenant` or `global`.
  pub kind: String
  pub ownerCol: String
  pub keyCol: String
  pub valueCol: String
}

pub func targets(): slice[Target] {
  return [
    Target(name = "credentials", table = "credentials", kind = "user", ownerCol = "user_id", keyCol = "id", valueCol = "value_encrypted"),
    Target(
      name = "github_oauth_refresh", table = "github_oauth_refresh", kind = "user", ownerCol = "user_id", keyCol = "",
      valueCol = "refresh_token"
    ),
    Target(
      name = "tenant_graph_ingest_tokens", table = "tenant_graph_ingest_tokens", kind = "tenant", ownerCol = "tenant_id",
      keyCol = "", valueCol = "value_encrypted"
    ),
    Target(
      name = "tenant_ingress_keys", table = "tenant_ingress_keys", kind = "tenant", ownerCol = "tenant_id", keyCol = "",
      valueCol = "value_encrypted"
    ),
    Target(
      name = "tenant_platform_mint_keys", table = "tenant_platform_mint_keys", kind = "tenant", ownerCol = "tenant_id",
      keyCol = "", valueCol = "value_encrypted"
    ),
    Target(
      name = "tenant_github_apps", table = "tenant_github_apps", kind = "tenant", ownerCol = "tenant_id", keyCol = "",
      valueCol = "key_encrypted"
    ),
    Target(
      name = "tenant_model_credentials", table = "tenant_model_credentials", kind = "tenant", ownerCol = "tenant_id",
      keyCol = "name", valueCol = "value_encrypted"
    ),
    Target(
      name = "web_sessions", table = "web_sessions", kind = "global", ownerCol = "", keyCol = "token_hash",
      valueCol = "github_token_encrypted"
    )
  ]
}

/// What one unit of work (one user, one tenant, or one batch of global rows) found and did.
record UnitResult {
  found: Tally
  rewritten: Int
  failed: Int
  lastKey: String
  rows: Int
}

/// What one decrypt of a stored value yielded: the plaintext and whether it could be read.
record Decoded {
  plain: String
  readable: Bool
}

/// Decrypt `blob` ONCE (only when its standing says it is ours to read); the plaintext and the
/// readability verdict both come from this single call.
func decodeOnce(blob: in String, standing: in String): Decoded {
  if standing == "legacy" or standing == "current" or standing == "previous" {
    return match CloudAgents.Crypto.decrypt(blob) {
      case Ok(p) -> Decoded(plain = p, readable = true)
      case Err(_) -> Decoded(plain = "", readable = false)
    }
  }
  return Decoded(plain = "", readable = true)
}

func label(blob: in String, standing: in String, readable: in Bool): String {
  return CloudAgents.ReencryptPlan.labelOf(standing, CloudAgents.Crypto.blobKeyId(blob), readable)
}

func selectSql(t: in Target, global: in Bool): String {
  var cols = t.valueCol + " AS v"
  if t.keyCol.length > 0 {
    cols = t.keyCol + " AS k, " + cols
  }
  if global {
    return "SELECT " + cols + " FROM " + t.table + " WHERE " + t.keyCol + " > @p0 ORDER BY " + t.keyCol + " LIMIT 200"
  }
  return "SELECT " + cols + " FROM " + t.table
}

func updateSql(t: in Target, owner: in Bool): String {
  var sqlText = "UPDATE " + t.table + " SET " + t.valueCol + " = @p0 WHERE " + t.valueCol + " = @p1"
  var n = 2
  if owner and t.ownerCol.length > 0 {
    sqlText = sqlText + " AND " + t.ownerCol + " = @p" + toString(n)
    n = n + 1
  }
  if t.keyCol.length > 0 {
    sqlText = sqlText + " AND " + t.keyCol + " = @p" + toString(n)
  }
  return sqlText
}

/// Classify (and, unless `dryRun`, rewrite) the rows of one target visible in `u`.
func processRows(
  u: in CloudAgents.PgStore.PgUnit,
  t: in Target,
  ownerValue: in String,
  cursor: in String,
  dryRun: in Bool,
  budget: in Int,
  curId: in String,
  prevId: in String
): Result[UnitResult, CloudAgents.Db.DbError] {
  val global = t.kind == "global"
  var qparams: slice[String] = []
  if global {
    qparams = [cursor]
  }
  val rows = CloudAgents.PgStore.q(u, selectSql(t, global), qparams)?
  var found = CloudAgents.ReencryptPlan.emptyTally()
  var rewritten = 0
  var failed = 0
  var last = cursor
  for r in rows {
    val blob = CloudAgents.PgStore.col(r, "v")
    val key = if t.keyCol.length > 0 { CloudAgents.PgStore.col(r, "k") } else { "" }
    if global {
      last = key
    }
    // Every value is decrypted exactly once; that one result gives the readability (a tampered or
    // corrupt value shows up as `unreadable`, not as a healthy count) and the plaintext to re-encrypt.
    val standing = CloudAgents.Crypto.blobStanding(blob, curId, prevId)
    val dec = decodeOnce(blob, standing)
    val lbl = label(blob, standing, dec.readable)
    found = CloudAgents.ReencryptPlan.tallyAdd(found, lbl)
    val role = CloudAgents.ReencryptPlan.roleOf(lbl, curId, prevId)
    if not dryRun and CloudAgents.ReencryptPlan.needsRewrite(role) and (budget <= 0 or rewritten < budget) {
      val plain = dec.plain
      if not dec.readable {
        failed = failed + 1
      } else {
        val fresh = match CloudAgents.Crypto.encrypt(plain) {
          case Ok(b) -> b
          case Err(_) -> ""
        }
        if fresh.length == 0 {
          failed = failed + 1
        } else {
          var params: slice[String] = [fresh, blob]
          if not global and t.ownerCol.length > 0 {
            params = params.append(ownerValue)
          }
          if t.keyCol.length > 0 {
            params = params.append(key)
          }
          val n = CloudAgents.PgStore.ex(u, updateSql(t, not global), params)?
          if n == 1 {
            rewritten = rewritten + 1
          }
        }
      }
    }
  }
  return Ok(value = UnitResult(found = found, rewritten = rewritten, failed = failed, lastKey = last, rows = rows.length))
}

func mergeUnit(a: in UnitResult, b: in UnitResult): UnitResult {
  return UnitResult(
    found = CloudAgents.ReencryptPlan.tallyMerge(a.found, b.found),
    rewritten = a.rewritten + b.rewritten,
    failed = a.failed + b.failed,
    lastKey = b.lastKey,
    rows = a.rows + b.rows
  )
}

func emptyUnit(): UnitResult {
  return UnitResult(found = CloudAgents.ReencryptPlan.emptyTally(), rewritten = 0, failed = 0, lastKey = "", rows = 0)
}

func ids(sqlText: in String): Result[slice[String], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, sqlText, [])?
  var idsOut: slice[String] = []
  for r in rows {
    idsOut = idsOut.append(CloudAgents.PgStore.col(r, "id"))
  }
  return Ok(value = idsOut)
}

func openFor(t: in Target, owner: in String): Result[CloudAgents.PgStore.PgUnit, CloudAgents.Db.DbError] {
  if t.kind == "user" {
    return CloudAgents.PgStore.openUser(CloudAgents.Scope.UserScope(userId = owner))
  }
  return CloudAgents.PgStore.open(CloudAgents.Scope.TenantScope(tenantId = owner, userId = "reencrypt"))
}

/// Owners visited per transaction.
val ownerBatch: Int = 100

/// One pass over a target: every owner (or every batch of global rows), one transaction each.
/// `budget` caps the rewrites of the whole pass (0 = no cap).
func passTarget(
  t: in Target, dryRun: in Bool, budget: in Int, curId: in String, prevId: in String
): Result[UnitResult, CloudAgents.Db.DbError] {
  var total = emptyUnit()
  if t.kind == "global" {
    var cursor = ""
    var more = true
    while more {
      val left = if budget <= 0 { 0 } else { budget - total.rewritten }
      if budget > 0 and left <= 0 {
        break
      }
      val u = CloudAgents.PgStore.openUnscoped()?
      val res = match processRows(u, t, "", cursor, dryRun, left, curId, prevId) {
        case Ok(x) -> x
        case Err(e) -> {
          CloudAgents.PgStore.release(u)
          return Err(error = e)
        }
      }
      match CloudAgents.PgStore.commit(u) {
        case Ok(_) -> ()
        case Err(e) -> {
          CloudAgents.PgStore.release(u)
          return Err(error = e)
        }
      }
      CloudAgents.PgStore.release(u)
      total = mergeUnit(total, res)
      cursor = res.lastKey
      more = res.rows >= 200
    }
    return Ok(value = total)
  }
  val ownerSql = if t.kind == "user" { "SELECT id FROM users ORDER BY id" } else { "SELECT id FROM tenants ORDER BY id" }
  val owners = ids(ownerSql)?
  val setting = if t.kind == "user" { "app.current_user" } else { "app.current_tenant" }
  // Owners are visited in batches: ONE transaction per batch of ownerBatch owners, switching the
  // scope with a transaction-local set_config before each owner (the same setting a scoped unit
  // sets), so the cost is two statements per owner, not a connection.
  var at = 0
  while at < owners.length {
    val left = if budget <= 0 { 0 } else { budget - total.rewritten }
    if budget > 0 and left <= 0 {
      break
    }
    val u = openFor(t, owners[at])?
    var batchLeft = left
    var batchTotal = emptyUnit()
    var n = 0
    while n < ownerBatch and at + n < owners.length {
      val owner = owners[at + n]
      match CloudAgents.PgStore.q(u, "SELECT set_config('" + setting + "', @p0, true)", [owner]) {
        case Ok(_) -> ()
        case Err(e) -> {
          CloudAgents.PgStore.release(u)
          return Err(error = e)
        }
      }
      val res = match processRows(u, t, owner, "", dryRun, batchLeft, curId, prevId) {
        case Ok(x) -> x
        case Err(e) -> {
          CloudAgents.PgStore.release(u)
          return Err(error = e)
        }
      }
      batchTotal = mergeUnit(batchTotal, res)
      if budget > 0 {
        batchLeft = left - batchTotal.rewritten
        if batchLeft <= 0 {
          n = n + 1
          break
        }
      }
      n = n + 1
    }
    match CloudAgents.PgStore.commit(u) {
      case Ok(_) -> ()
      case Err(e) -> {
        CloudAgents.PgStore.release(u)
        return Err(error = e)
      }
    }
    CloudAgents.PgStore.release(u)
    total = mergeUnit(total, batchTotal)
    at = at + n
  }
  return Ok(value = total)
}

/// The outcome of a run, for the command and for tests.
pub record Report {
  pub before: CloudAgents.ReencryptPlan.Tally
  pub after: CloudAgents.ReencryptPlan.Tally
  pub rewritten: Int
  pub failed: Int
  pub refusal: String
  pub exitCode: Int
}

/// Count every stored blob by key id, without changing anything.
pub func scan(curId: in String, prevId: in String): Result[CloudAgents.ReencryptPlan.Tally, CloudAgents.Db.DbError] {
  var all = CloudAgents.ReencryptPlan.emptyTally()
  for t in targets() {
    val r = passTarget(t, true, 0, curId, prevId)?
    all = CloudAgents.ReencryptPlan.tallyMerge(all, r.found)
  }
  return Ok(value = all)
}

/// The whole command against the configured keys and database. `limit` caps the rewrites (0 = none),
/// which is how a test (or an operator) interrupts a run to resume it later.
pub func run(dryRun: in Bool, limit: in Int): Result[Report, CloudAgents.Db.DbError] {
  val curId = CloudAgents.Crypto.currentKeyId()
  val prevId = CloudAgents.Crypto.previousKeyId()
  val empty = CloudAgents.ReencryptPlan.emptyTally()
  if curId.length == 0 {
    return Ok(
      value = Report(
        before = empty, after = empty, rewritten = 0, failed = 0,
        refusal = CloudAgents.ReencryptPlan.refusal(empty, "", "", false), exitCode = 2
      )
    )
  }
  val before = scan(curId, prevId)?
  val refuse = CloudAgents.ReencryptPlan.refusal(before, curId, prevId, prevId.length > 0)
  if refuse.length > 0 {
    return Ok(value = Report(before = before, after = before, rewritten = 0, failed = 0, refusal = refuse, exitCode = 2))
  }
  if dryRun {
    // 1 when anything would be rewritten or is stuck, so a script can gate on the code.
    return Ok(
      value = Report(
        before = before, after = before, rewritten = 0, failed = 0, refusal = "",
        exitCode = CloudAgents.ReencryptPlan.exitCode(before, curId, prevId)
      )
    )
  }
  var rewritten = 0
  var failed = 0
  for t in targets() {
    val left = if limit <= 0 { 0 } else { limit - rewritten }
    if limit > 0 and left <= 0 {
      break
    }
    val r = passTarget(t, false, left, curId, prevId)?
    rewritten = rewritten + r.rewritten
    failed = failed + r.failed
  }
  val after = scan(curId, prevId)?
  return Ok(
    value = Report(
      before = before, after = after, rewritten = rewritten, failed = failed, refusal = "",
      exitCode = CloudAgents.ReencryptPlan.exitCode(after, curId, prevId)
    )
  )
}

/// The command-line entry: print the report (key ids and counts only) and return the exit code:
/// 0 done (or a clean dry run), 1 something is still unreadable or left to rewrite, 2 refused.
pub func runCommand(dryRun: in Bool, limit: in Int): Int {
  if not CloudAgents.Pg.serviceConfigured() {
    println("ERROR: --reencrypt needs " + CloudAgents.Pg.serviceDsnVar() + " (the cloudagents_app DSN)")
    return 2
  }
  val curId = CloudAgents.Crypto.currentKeyId()
  val prevId = CloudAgents.Crypto.previousKeyId()
  val rep = match run(dryRun, limit) {
    case Ok(r) -> r
    case Err(e) -> {
      println("ERROR: --reencrypt failed: " + CloudAgents.Db.dbErrorMessage(e))
      return 1
    }
  }
  println("current key id: " + (if curId.length > 0 { curId } else { "(none)" }) + ", previous key id: " + (if prevId.length > 0 { prevId } else { "(none)" }))
  for line in CloudAgents.ReencryptPlan.renderTally("before", rep.before, curId, prevId) {
    println(line)
  }
  if rep.refusal.length > 0 {
    println("REFUSED: " + rep.refusal)
    return rep.exitCode
  }
  if dryRun {
    println("dry run: nothing was changed; " + toString(CloudAgents.ReencryptPlan.pendingCount(rep.before, curId, prevId)) + " value(s) would be rewritten")
    return rep.exitCode
  }
  println("rewritten: " + toString(rep.rewritten) + ", failed: " + toString(rep.failed))
  for line in CloudAgents.ReencryptPlan.renderTally("after", rep.after, curId, prevId) {
    println(line)
  }
  if rep.exitCode == 0 {
    println("done: every value this command can see is under key id " + curId + "; before removing ENCRYPTION_KEY_PREVIOUS run the orphan check in docs/secret-rotation.md (rows whose owner has no users/tenants row are invisible here)")
  } else {
    println("INCOMPLETE: values remain under another key or are unreadable (counts above); keep ENCRYPTION_KEY_PREVIOUS and run again")
  }
  return rep.exitCode
}
