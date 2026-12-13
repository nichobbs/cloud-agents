//! CloudAgents.PgStore.ModelCaps: the counting and the atomic request counter behind the caps on runs that
//! use an organisation's model key through the proxy (docs/org-model-credentials.md sections 2.7 and
//! 2.11.8, migration 0028). The rules (defaults, parsers, boundaries, the verdict) are the pure
//! `CloudAgents.ModelCaps`; this package only reads `run_credential_grants`, takes a request slot on a
//! `run_model_tokens` row, and reads the three settings.
//!
//! Both tables are GLOBAL (no row-level security), so every statement names its tenant (and user) in its own
//! WHERE clause. The window is the database's clock (`now()`), as the grant's `occurred_at` is.
//!
//! WIRED: the start path and admission call `checkRunCapsWith` through `CloudAgents.OrgProxyStart.planWith` (PR 6),
//! and the proxy calls `claimFirstUse`, `checkRunCaps` and `takeRequestSlot` (PR 5). How they are called:
//!
//!  - START PATH (PR 6), after the freeze gate and BEFORE the run's grant row is written:
//!    `checkRunCaps(tenantId, userId, false)`. `Err` refuses the run (fail closed). A verdict of `token` or
//!    `org` refuses it with `CloudAgents.ModelCaps.refusalMessage`, status 429, audit `auth_failure` with
//!    mechanism `handoff_token` and reason `throttled`. Admission (the send handler) asks the same function,
//!    so a send over the cap is answered 429 before a run is queued.
//!  - PROXY (PR 5), per request, after the token is looked up and the run state accepted. The order matters, and was
//!    changed by #1467 and #1470 (the first design claimed the first use BEFORE the re-check and the slot):
//!      1. While the token is UNCLAIMED (`TokenInfo.firstUsed` false, so `first_used_at` is null): call
//!         `checkRunCaps(tenantId, userId, true)` (the grants table already holds this run's own row, so the counts
//!         include it). `Err` or a verdict other than "" refuses the request, revokes the token with
//!         `CloudAgents.RunModelTokens.reasonRunCap` and answers 429 `x-should-retry: false`. Every request of an
//!         unclaimed token runs it, so a proxy that died after an earlier request but before the claim cannot
//!         leave the run unchecked: the next request checks again.
//!      2. `takeRequestSlot(token, requestsPerRunCap())` on EVERY request. Anything but `slotTaken` refuses the
//!         request (`slotCap`: 429 `x-should-retry: false` for the rest of the run; `slotRevoked`, `slotExpired`,
//!         `slotUnknown`: the token is no longer live). A refused request has claimed nothing.
//!      3. Only for an unclaimed token whose slot was taken: `claimFirstUse(token)`. It answers true for exactly one
//!         caller, ever, and that caller writes the `model_proxy_first_use` audit row (the first accepted request).
//!         A claim that fails with `Err` is logged and the request goes ahead; the token stays unclaimed, so the
//!         next accepted request claims it and writes the row.
//!    `takeRequestSlot` never sets `first_used_at`; the claim is the only writer of it.
@runtime_checked
package CloudAgents.PgStore.ModelCaps

import Std.Core
import Std.Environment
import Std.Parse
import Db
import CloudAgents.Db
import CloudAgents.Handoff
import CloudAgents.ModelCaps
import CloudAgents.PgStore
import CloudAgents.RunModelTokens
import CloudAgents.RunnerCredentials

// ─── Settings ────────────────────────────────────────────────────────────────
/// The per-hand-off-token run cap (`CLOUDAGENTS_HANDOFF_MAX_RUNS_PER_TOKEN_PER_DAY`, default 200).
pub func runsPerTokenPerDayCap(): Int {
  return CloudAgents.ModelCaps.runsPerTokenPerDayFrom(Std.Environment.getVarOrDefault(CloudAgents.ModelCaps.runsPerTokenVar, ""))
}

/// The per-organisation run cap (`CLOUDAGENTS_ORG_MODEL_MAX_RUNS_PER_ORG_PER_DAY`, default 500).
pub func runsPerOrgPerDayCap(): Int {
  return CloudAgents.ModelCaps.runsPerOrgPerDayFrom(Std.Environment.getVarOrDefault(CloudAgents.ModelCaps.runsPerOrgVar, ""))
}

/// The per-run model request cap (`CLOUDAGENTS_MODEL_PROXY_MAX_REQUESTS_PER_RUN`, default 1000).
pub func requestsPerRunCap(): Int {
  return CloudAgents.ModelCaps.requestsPerRunFrom(Std.Environment.getVarOrDefault(CloudAgents.ModelCaps.requestsPerRunVar, ""))
}

func col(r: in DbRow, name: in String): String {
  return CloudAgents.PgStore.col(r, name)
}

func parseCount(s: in String): Int {
  return match tryParseInt(s) {
    case Ok(n) -> n
    case Err(_) -> 0
  }
}

// ─── Counting runs ───────────────────────────────────────────────────────────
/// The grant sources that are NOT a run's base row (`CloudAgents.RunnerCredentials.isBaseGrantSource`): a
/// `request_secret` row, a renewal row and a hand-off push row are later, separate credentials of the same run,
/// so they must not be counted as runs.
func notBaseSources(): String {
  return "('request_secret', '" + CloudAgents.RunnerCredentials.renewalGrantSource + "', '" +
    CloudAgents.RunnerCredentials.pushGrantSource + "')"
}

func baseRowsWhere(hoursParam: in String): String {
  return "model_source = '" + CloudAgents.RunnerCredentials.modelSourceOrgProxy + "' AND repo_source NOT IN " + notBaseSources() +
    " AND occurred_at > now() - " + hoursParam + "::integer * interval '1 hour'"
}

func countOne(sqlText: in String, params: in slice[String]): Result[Int, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, sqlText, params)?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = 0)
  }
  return Ok(value = parseCount(col(rows[0], "n")))
}

/// How many runs of `userId` (a hand-off token's synthetic user, `CloudAgents.Handoff.userIdFor`) in `tenantId`
/// started on an organisation key in the last `hours` hours: the base grant rows with `model_source =
/// 'org_proxy'`, never a renewal, push or `request_secret` row. The window is the database clock.
pub func countRunsForUserWithin(tenantId: in String, userId: in String, hours: in Int): Result[Int, CloudAgents.Db.DbError] {
  return countOne(
    "SELECT count(*)::text AS n FROM run_credential_grants WHERE tenant_id = @p0 AND user_id = @p1 AND " + baseRowsWhere("@p2"),
    [tenantId, userId, toString(hours)]
  )
}

/// The same for the whole organisation: every user's org-keyed runs in `tenantId`.
pub func countRunsForTenantWithin(tenantId: in String, hours: in Int): Result[Int, CloudAgents.Db.DbError] {
  return countOne(
    "SELECT count(*)::text AS n FROM run_credential_grants WHERE tenant_id = @p0 AND " + baseRowsWhere("@p1"),
    [tenantId, toString(hours)]
  )
}

/// `countRunsForUserWithin` over the cap window (24 hours).
pub func countRunsForUser(tenantId: in String, userId: in String): Result[Int, CloudAgents.Db.DbError] {
  return countRunsForUserWithin(tenantId, userId, CloudAgents.ModelCaps.windowHours())
}

/// `countRunsForTenantWithin` over the cap window (24 hours).
pub func countRunsForTenant(tenantId: in String): Result[Int, CloudAgents.Db.DbError] {
  return countRunsForTenantWithin(tenantId, CloudAgents.ModelCaps.windowHours())
}

/// What `checkRunCaps` found. `verdict` is "" (within both caps), `token` or `org`
/// (`CloudAgents.ModelCaps.capNone`, `capToken`, `capOrg`); the counts and caps are what it judged, and
/// `message` is the refusal text ("" when allowed). `tokenCount` is 0 for a user that is not a hand-off token.
pub record RunCapCheck {
  pub verdict: String
  pub tokenCount: Int
  pub tokenCap: Int
  pub orgCount: Int
  pub orgCap: Int
  pub message: String
}

/// Judge both run caps with explicit limits. `countIncludesRun` is false at the start path (the counts are of
/// runs already started) and true at the proxy's first request (the run's own base grant row is in the count).
/// The per-token cap applies only to a hand-off token's synthetic user. A failed count is an `Err`: the caller
/// refuses (fail closed, as the freeze gate does).
pub func checkRunCapsWith(
  tenantId: in String, userId: in String, countIncludesRun: in Bool, tokenCap: in Int, orgCap: in Int
): Result[RunCapCheck, CloudAgents.Db.DbError] {
  val applyToken = CloudAgents.Handoff.isHandoffUserId(userId)
  var tokenCount = 0
  if applyToken {
    tokenCount = countRunsForUser(tenantId, userId)?
  }
  val orgCount = countRunsForTenant(tenantId)?
  val verdict = CloudAgents.ModelCaps.runCapVerdict(applyToken, tokenCount, tokenCap, orgCount, orgCap, countIncludesRun)
  var message = ""
  if verdict == CloudAgents.ModelCaps.capToken {
    message = CloudAgents.ModelCaps.refusalMessage(verdict, tokenCount, tokenCap)
  } else if verdict == CloudAgents.ModelCaps.capOrg {
    message = CloudAgents.ModelCaps.refusalMessage(verdict, orgCount, orgCap)
  }
  return Ok(
    value = RunCapCheck(
      verdict = verdict, tokenCount = tokenCount, tokenCap = tokenCap, orgCount = orgCount, orgCap = orgCap, message = message
    )
  )
}

/// `checkRunCapsWith` with the limits from the environment.
pub func checkRunCaps(tenantId: in String, userId: in String, countIncludesRun: in Bool): Result[RunCapCheck, CloudAgents.Db.DbError] {
  return checkRunCapsWith(tenantId, userId, countIncludesRun, runsPerTokenPerDayCap(), runsPerOrgPerDayCap())
}

// ─── The per-token first use and request counter ─────────────────────────────
/// What `takeRequestSlot` answered.
pub val slotTaken: String = "taken"
pub val slotCap: String = "cap"
pub val slotRevoked: String = "revoked"
pub val slotExpired: String = "expired"
pub val slotUnknown: String = "unknown"

/// `outcome` is one of the `slot*` words; `requestCount` is the token's count after a taken slot, or as read
/// when refused (0 for an unknown token).
pub record SlotResult {
  pub outcome: String
  pub requestCount: Int
}

/// Record the token's FIRST use: true for exactly one caller, ever (`first_used_at` is set once, by the database
/// clock, in a single statement that only matches a live token with it still null). False for every later
/// caller, for a revoked or expired token, an unknown one and a value that is not shaped like a token. Call it AFTER a
/// request's slot is taken and the run caps were re-checked (see the package doc): claiming first would lose the
/// first-use audit row to a slot failure and the cap re-check to a crash (#1470, #1467).
pub func claimFirstUse(token: in String): Result[Bool, CloudAgents.Db.DbError] {
  if not CloudAgents.RunModelTokens.looksLikeToken(token) {
    return Ok(value = false)
  }
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val n = CloudAgents.PgStore.ex(
    u,
    "UPDATE run_model_tokens SET first_used_at = now() WHERE token_hash = @p0 AND first_used_at IS NULL " +
      "AND revoked_at IS NULL AND expires_at > now()",
    [CloudAgents.RunModelTokens.hashToken(token)]
  )?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n > 0)
}

/// Take one model request slot on the run's token, atomically. ONE statement: `UPDATE ... SET request_count =
/// request_count + 1 WHERE the token is live and request_count < cap`. Row locking makes concurrent callers queue
/// on the row and re-test the WHERE against the committed count, so the counter never passes `cap` however many
/// requests race, and it moves up by one at a time as the guard trigger requires. Refused (`slotCap`) once
/// `cap` slots have been taken; `slotRevoked`, `slotExpired` (database clock) and `slotUnknown` say why a token is
/// no longer live. A cap below 1 refuses everything (fail closed).
pub func takeRequestSlot(token: in String, cap: in Int): Result[SlotResult, CloudAgents.Db.DbError] {
  if not CloudAgents.RunModelTokens.looksLikeToken(token) {
    return Ok(value = SlotResult(outcome = slotUnknown, requestCount = 0))
  }
  val hash = CloudAgents.RunModelTokens.hashToken(token)
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val taken = CloudAgents.PgStore.q(
    u,
    "UPDATE run_model_tokens SET request_count = request_count + 1, last_used_at = now() " +
      "WHERE token_hash = @p0 AND revoked_at IS NULL AND expires_at > now() AND request_count < @p1::integer " +
      "RETURNING request_count::text AS request_count",
    [hash, toString(cap)]
  )?
  if taken.length > 0 {
    CloudAgents.PgStore.commit(u)?
    return Ok(value = SlotResult(outcome = slotTaken, requestCount = parseCount(col(taken[0], "request_count"))))
  }
  // Nothing taken: say why, from the same unit.
  val why = CloudAgents.PgStore.q(
    u,
    "SELECT request_count::text AS request_count, " +
      "CASE WHEN revoked_at IS NOT NULL THEN 'revoked' WHEN expires_at <= now() THEN 'expired' ELSE 'cap' END AS state " +
      "FROM run_model_tokens WHERE token_hash = @p0",
    [hash]
  )?
  CloudAgents.PgStore.commit(u)?
  if why.length == 0 {
    return Ok(value = SlotResult(outcome = slotUnknown, requestCount = 0))
  }
  return Ok(value = SlotResult(outcome = col(why[0], "state"), requestCount = parseCount(col(why[0], "request_count"))))
}
