//! CloudAgents.SecurityEvents — recording security events and serving them
//! (docs/security-events.md). The handlers elsewhere call `recordRequestOk` /
//! `recordRequestDenied` after the action they audit; the auth middleware calls
//! `recordAuthSuccess` / `recordAuthFailure`; the read routes call
//! `listEventsHandler` and `detectionsHandler`.
//!
//! Recording NEVER changes a response and never fails a request: every write is
//! best-effort on its own unit (`CloudAgents.PgStore.SecurityEvents.insertEvent`),
//! a store failure is logged and swallowed, and the one-line structured copy goes
//! to stdout whether or not the row was stored. The request's client address text
//! and user agent are read from the request thread (`CloudAgents.Auth`), so
//! record from the request's own thread, before any `await`.
package CloudAgents.SecurityEvents

import Std.Core
import Std.Environment
import Std.Parse
import Web
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.KeyCache
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.SecurityEvents
import CloudAgents.Scope
import CloudAgents.SourceThrottle
import CloudAgents.Streaming
import CloudAgents.Db

// ─── Process state: success de-duplication and the cap summary latch ───────
/// A bounded set of "already done recently" keys behind a lock, in two
/// generations. A key is reserved for `ttlMs`; reserving a live key fails. The
/// current generation holds at most `maxEntries` keys and REFUSES new ones when
/// full: entries are never cleared or evicted early, so filling the table cannot
/// reset anyone else's de-duplication. Every `ttlMs` the current generation
/// becomes the previous one (still honoured) and the one before it is dropped; by
/// then its entries have expired. One instance serves one ttl.
pub protected type RecentKeys {
  var cur: CloudAgents.KeyCache.Hashtable = CloudAgents.KeyCache.newTable()
  var prev: CloudAgents.KeyCache.Hashtable = CloudAgents.KeyCache.newTable()
  var curStart: Long = 0.toLong()
  /// 0 = the key is live (already done), 1 = reserved now, 2 = the table is full.
  entry reserve(key: in String, nowMs: in Long, ttlMs: in Long, maxEntries: in Int): Int {
    if nowMs - curStart >= ttlMs {
      prev = cur
      cur = CloudAgents.KeyCache.newTable()
      curStart = nowMs
    }
    if CloudAgents.KeyCache.liveIn(cur, key, nowMs) or CloudAgents.KeyCache.liveIn(prev, key, nowMs) {
      return 0
    }
    if CloudAgents.KeyCache.countIn(cur) >= maxEntries {
      return 2
    }
    CloudAgents.KeyCache.rememberIn(cur, key, nowMs + ttlMs, maxEntries + 1)
    return 1
  }
  /// Give back a reservation whose write did not happen.
  entry forget(key: in String): Unit {
    CloudAgents.KeyCache.forgetIn(cur, key)
  }
}

/// A fresh, empty table (a protected type with state cannot be constructed from another package).
pub func newRecentKeys(): RecentKeys {
  return RecentKeys()
}

val dedupeKeys = RecentKeys()

/// One throttled-answer event per source per window: the 429 path must not turn a
/// hammering source into a row (or a log line) per request.
val throttleLatch = RecentKeys()

val capLatch = RecentKeys()

// ─── Recording ───────────────────────────────────────────────────────────────
/// Write `e`, with the per-minute budgets `failureCap` and `successCap`, and log
/// its line. Returns what the database write did: `stored`, `rate_capped` or
/// `store_failed`. Never throws.
pub func recordEventCapped(e: in CloudAgents.Audit.SecurityEvent, failureCap: in Int, successCap: in Int): String {
  val stored = storeOutcome(e, failureCap, successCap)
  if stored == "rate_capped" {
    val budget = CloudAgents.Audit.budgetName(e)
    val cap = if budget == "failure" { failureCap } else { successCap }
    if capLatch.reserve("cap-summary:" + budget, CloudAgents.KeyCache.nowMillis(), 60000.toLong(), 16) == 1 {
      println(CloudAgents.Audit.capSummaryLine(budget, cap))
    }
  }
  println(CloudAgents.Audit.eventLine(e, stored))
  return stored
}

func storeOutcome(e: in CloudAgents.Audit.SecurityEvent, failureCap: in Int, successCap: in Int): String {
  return try {
    match CloudAgents.PgStore.SecurityEvents.insertEvent(e, failureCap, successCap) {
      case Ok(true) -> "stored"
      case Ok(false) -> "rate_capped"
      case Err(err) -> {
        println("WARNING: security event not stored: " + CloudAgents.Db.dbErrorMessage(err))
        "store_failed"
      }
    }
  } catch Bug as b {
    println("WARNING: security event not stored: unexpected failure")
    "store_failed"
  }
}

/// Write `e` with the production budgets.
pub func recordEvent(e: in CloudAgents.Audit.SecurityEvent): String {
  return recordEventCapped(e, CloudAgents.Audit.failureEventsPerMinute(), CloudAgents.Audit.successEventsPerMinute())
}

/// How an actor appears in an event: the operator identity is `operator`.
pub func actorLabel(userId: in String): String {
  if userId == CloudAgents.Auth.operatorUserId() {
    return "operator"
  }
  return userId
}

/// Record an event with the current request's client address text, user agent
/// and authentication mechanism (stamped by the middleware). `tenantId` and
/// `actor` are explicit; `target` must be an identifier, never a value.
pub func record(
  tenantId: in String,
  actor: in String,
  action: in CloudAgents.Audit.Action,
  target: in String,
  outcome: in CloudAgents.Audit.Outcome,
  reason: in CloudAgents.Audit.Reason
): String {
  return recordWithMechanism(
    tenantId, actor, action, target, outcome, reason, CloudAgents.Audit.parseMechanism(CloudAgents.Auth.currentMechanism())
  )
}

/// `record` with the mechanism named by the caller, for paths the middleware
/// does not authenticate (the container callback routes).
pub func recordWithMechanism(
  tenantId: in String,
  actor: in String,
  action: in CloudAgents.Audit.Action,
  target: in String,
  outcome: in CloudAgents.Audit.Outcome,
  reason: in CloudAgents.Audit.Reason,
  mechanism: in CloudAgents.Audit.Mechanism
): String {
  val ev = CloudAgents.Audit.newEvent(
    tenantId,
    actor,
    action,
    target,
    outcome,
    reason,
    mechanism,
    CloudAgents.Auth.currentSource(),
    CloudAgents.Auth.currentUserAgent()
  )
  return recordEvent(ev)
}

/// Record that the current request's caller did `action` to `target` in the
/// active organisation. Call after the action succeeded, on the request thread.
pub func recordRequestOk(action: in CloudAgents.Audit.Action, target: in String): String {
  val sc = CloudAgents.Auth.requestScope()
  return record(sc.tenantId, actorLabel(sc.userId), action, target, CloudAgents.Audit.OutSuccess, CloudAgents.Audit.RsNone)
}

/// Record that the current request's caller was refused `action` on `target`.
pub func recordRequestDenied(action: in CloudAgents.Audit.Action, target: in String, reason: in CloudAgents.Audit.Reason): String {
  val sc = CloudAgents.Auth.requestScope()
  return record(sc.tenantId, actorLabel(sc.userId), action, target, CloudAgents.Audit.OutFailure, reason)
}

/// `recordRequestOk` for an organisation named by the request rather than the
/// active scope (the organisation routes carry the id in the path).
pub func recordOrgOk(orgId: in String, action: in CloudAgents.Audit.Action, target: in String): String {
  return record(orgId, actorLabel(CloudAgents.Auth.currentUserId()), action, target, CloudAgents.Audit.OutSuccess, CloudAgents.Audit.RsNone)
}

/// Record a refused organisation operation. The tenant is the organisation ONLY
/// when the caller is one of its active members (`Forbidden`: they were refused a
/// right they lack). Any other refusal (`NotFound`: not a member) is recorded with
/// no tenant and the attempted organisation in the target, so a stranger can never
/// write a row into another organisation's trail. Only the operator reads those.
pub func recordOrgRefusal(
  orgId: in String, action: in CloudAgents.Audit.Action, target: in String, f: in CloudAgents.PgStore.Orgs.OrgFailure
): String {
  val member = match f {
    case Forbidden(_) -> orgId.length > 0
    case _ -> false
  }
  val reason = reasonOfOrgFailure(f)
  val actor = actorLabel(CloudAgents.Auth.currentUserId())
  if member {
    return record(orgId, actor, action, target, CloudAgents.Audit.OutFailure, reason)
  }
  val attempted = if orgId.length > 0 and not target.contains("org:" + orgId) { target + " org:" + orgId } else { target }
  return record("", actor, action, attempted, CloudAgents.Audit.OutFailure, reason)
}

/// The reason class of a refused organisation operation.
pub func reasonOfOrgFailure(f: in CloudAgents.PgStore.Orgs.OrgFailure): CloudAgents.Audit.Reason {
  return match f {
    case Forbidden(_) -> CloudAgents.Audit.RsNotAllowed
    case NotFound(_) -> CloudAgents.Audit.RsNotAllowed
    case Invalid(_) -> CloudAgents.Audit.RsInvalid
    case Conflict(_) -> CloudAgents.Audit.RsInvalid
    case Db(_) -> CloudAgents.Audit.RsInvalid
  }
}

/// Whether `f` is a refusal worth recording (a permission or visibility refusal,
/// not a malformed request or a store failure).
pub func isPermissionRefusal(f: in CloudAgents.PgStore.Orgs.OrgFailure): Bool {
  return match f {
    case Forbidden(_) -> true
    case NotFound(_) -> true
    case Invalid(_) -> false
    case Conflict(_) -> false
    case Db(_) -> false
  }
}

/// The reason class of a refused authentication. `MissingToken` is "missing" when
/// no Authorization header came at all and "malformed" when one did but held no
/// usable bearer.
pub func reasonOfAuthError(e: in CloudAgents.Auth.AuthError, headerPresent: in Bool): CloudAgents.Audit.Reason {
  return match e {
    case MissingToken -> CloudAgents.Audit.reasonForNoBearer(headerPresent)
    case InvalidToken -> CloudAgents.Audit.RsInvalid
    case AuthNotConfigured -> CloudAgents.Audit.RsNotAllowed
    case NotWhitelisted -> CloudAgents.Audit.RsNotAllowed
    case Throttled -> CloudAgents.Audit.RsThrottled
    case SessionEnded -> CloudAgents.Audit.RsNotAllowed
  }
}

// ─── Authentication events (the middleware) ──────────────────────────────────
/// Record a successful authentication, at most once per (mechanism, actor, source)
/// per `successDedupeMillis`, so a busy client does not write a row per request.
/// The operator token is recorded as `operator_token_use` with no tenant (an
/// operator-only row); every other mechanism as `auth_success` in `tenantId`.
/// Returns "" when the event was suppressed as a recent repeat.
pub func recordAuthSuccess(
  mechanism: in CloudAgents.Audit.Mechanism, actor: in String, tenantId: in String, target: in String
): String {
  return recordAuthSuccessWith(
    mechanism, actor, tenantId, target, CloudAgents.Audit.failureEventsPerMinute(), CloudAgents.Audit.successEventsPerMinute()
  )
}

/// `recordAuthSuccess` with explicit budgets (the live suite drives them small).
/// The de-duplication key is reserved before the write and given back unless the
/// row was stored, so a failed or capped write never suppresses later rows. When
/// the key table is full the event goes to stdout only (`dedupe_full`).
pub func recordAuthSuccessWith(
  mechanism: in CloudAgents.Audit.Mechanism,
  actor: in String,
  tenantId: in String,
  target: in String,
  failureCap: in Int,
  successCap: in Int
): String {
  val isOperator = match mechanism {
    case MechOperatorToken -> true
    case _ -> false
  }
  val ev = CloudAgents.Audit.newEvent(
    if isOperator { "" } else { tenantId },
    actor,
    if isOperator { CloudAgents.Audit.ActOperatorTokenUse } else { CloudAgents.Audit.ActAuthSuccess },
    target,
    CloudAgents.Audit.OutSuccess,
    CloudAgents.Audit.RsNone,
    mechanism,
    CloudAgents.Auth.currentSource(),
    CloudAgents.Auth.currentUserAgent()
  )
  val key = CloudAgents.Audit.successDedupeKey(ev)
  val reserved = dedupeKeys.reserve(
    key, CloudAgents.KeyCache.nowMillis(), CloudAgents.Audit.successDedupeMillis(), CloudAgents.Audit.successDedupeMaxKeys()
  )
  if reserved == 0 {
    return ""
  }
  if reserved == 2 {
    println(CloudAgents.Audit.eventLine(ev, "dedupe_full"))
    return "dedupe_full"
  }
  val stored = recordEventCapped(ev, failureCap, successCap)
  if stored != "stored" {
    dedupeKeys.forget(key)
  }
  return stored
}

/// Record that a request was answered 429 because its source is over the failed
/// attempt budget (`auth_throttled`). Written at most once per source per minute
/// (the source key, never raw header text, is the de-duplication key); `""` when
/// suppressed. Never the credential.
pub func recordAuthThrottled(mechanism: in CloudAgents.Audit.Mechanism, target: in String): String {
  val key = CloudAgents.SourceThrottle.currentKey()
  val first = throttleLatch.reserve(
    "throttle:" + key, CloudAgents.KeyCache.nowMillis(), 60000.toLong(), CloudAgents.Audit.successDedupeMaxKeys()
  )
  if first == 0 {
    return ""
  }
  val ev = CloudAgents.Audit.newEvent(
    "",
    "",
    CloudAgents.Audit.ActAuthThrottled,
    target,
    CloudAgents.Audit.OutFailure,
    CloudAgents.Audit.RsThrottled,
    mechanism,
    CloudAgents.Auth.currentSource(),
    CloudAgents.Auth.currentUserAgent()
  )
  if first == 2 {
    // The latch is full of live sources: refuse new ones rather than clear it, and
    // still emit the line (the complete copy) without a row.
    println(CloudAgents.Audit.eventLine(ev, "dedupe_full"))
    return "dedupe_full"
  }
  return recordEvent(ev)
}

/// Record a failed authentication: the mechanism attempted, a reason class, the
/// actor if one is known (else anonymous). Never given the credential.
pub func recordAuthFailure(
  mechanism: in CloudAgents.Audit.Mechanism, reason: in CloudAgents.Audit.Reason, actor: in String, tenantId: in String, target: in String
): String {
  val ev = CloudAgents.Audit.newEvent(
    tenantId,
    actor,
    CloudAgents.Audit.ActAuthFailure,
    target,
    CloudAgents.Audit.OutFailure,
    reason,
    mechanism,
    CloudAgents.Auth.currentSource(),
    CloudAgents.Auth.currentUserAgent()
  )
  return recordEvent(ev)
}

// ─── Reading ─────────────────────────────────────────────────────────────────
/// The raw query parameters of a read, each `""` when absent.
pub record EventsQuery {
  pub action: String
  pub outcome: String
  pub actor: String
  pub before: String
  pub limit: String
  pub tenant: String
}

pub record DetectionsQuery {
  pub tenant: String
  pub lookbackHours: String
  pub windowHours: String
  pub minPriorSources: String
  pub burstThreshold: String
  pub burstMinutes: String
  pub horizonHours: String
}

func str(s: in String): String {
  return "\"" + CloudAgents.Streaming.jsonEscape(s) + "\""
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

func dbFailure(e: in CloudAgents.Db.DbError): Web.ApiError {
  println("ERROR: security events: " + CloudAgents.Db.dbErrorMessage(e))
  return Web.internalError("database unavailable")
}

/// Whether the current request was authenticated with the operator token (not
/// open mode, which also resolves to the operator identity).
pub func isOperatorRequest(): Bool {
  return CloudAgents.Auth.currentMechanism() == CloudAgents.Audit.mechanismName(CloudAgents.Audit.MechOperatorToken) and
    CloudAgents.Auth.currentUserId() == CloudAgents.Auth.operatorUserId()
}

/// Who may read, and which rows: the operator token sees every tenant (and may
/// narrow to one); an owner or admin of the ACTIVE organisation sees that
/// organisation's rows and no others; a member is refused (403); a caller with no
/// active membership of it gets 404, as the organisation routes do. A `tenant`
/// parameter naming another organisation is refused (403), never honoured.
pub func authorizeReader(tenantParam: in String): Result[CloudAgents.Audit.Visibility, Web.ApiError] {
  if isOperatorRequest() {
    return Ok(value = CloudAgents.Audit.VisOperator(tenantFilter = CloudAgents.Audit.sanitize(tenantParam, CloudAgents.Audit.maxTenantLen)))
  }
  val sc = CloudAgents.Auth.requestScope()
  if tenantParam.length.toInt() > 0 and tenantParam != sc.tenantId {
    return Err(error = Web.forbidden("only the operator can read another organisation's security events"))
  }
  val role = match CloudAgents.PgStore.Orgs.activeRoleOf(sc.userId, sc.tenantId) {
    case Ok(r) -> r
    case Err(e) -> return Err(error = dbFailure(e))
  }
  if role.length.toInt() == 0 {
    return Err(error = Web.notFound("organisation not found"))
  }
  if role != "owner" and role != "admin" {
    return Err(error = Web.forbidden("only an owner or admin can read security events"))
  }
  return Ok(value = CloudAgents.Audit.VisOrg(tenantId = sc.tenantId))
}

func isDigits(s: in String): Bool {
  if s.length.toInt() == 0 or s.length.toInt() > 18 {
    return false
  }
  var i = 0
  while i < s.length.toInt() {
    val c = s.codeUnitAt(i)
    if c < 48 or c > 57 {
      return false
    }
    i = i + 1
  }
  return true
}

func intParam(raw: in String, fallback: in Int): Int {
  val t = raw.trim()
  if t.length.toInt() == 0 {
    return fallback
  }
  return match tryParseInt(t) {
    case Ok(n) -> n
    case Err(_) -> fallback
  }
}

func eventJson(e: in CloudAgents.PgStore.SecurityEvents.StoredEvent): String {
  return "{\"id\":" + str(e.id) + ",\"occurredAt\":" + str(e.occurredAt) + ",\"tenantId\":" + str(e.tenantId) +
    ",\"actor\":" +
    str(e.actor) +
    ",\"action\":" +
    str(e.action) +
    ",\"target\":" +
    str(e.target) +
    ",\"outcome\":" +
    str(e.outcome) +
    ",\"reason\":" +
    str(e.reason) +
    ",\"mechanism\":" +
    str(e.mechanism) +
    ",\"sourceXffUnverified\":" +
    str(e.source) +
    ",\"userAgent\":" +
    str(e.userAgent) +
    "}"
}

/// `GET /api/security-events`: newest first, `before` (an event id) and `limit`
/// (default 50, at most 200) paginate; `action`, `outcome` and `actor` filter.
/// The response carries `next` (the id to pass as `before`) when a full page came
/// back.
pub func listEventsHandler(q: in EventsQuery): Result[String, Web.ApiError] {
  val vis = authorizeReader(q.tenant)?
  if q.action.length.toInt() > 0 {
    match CloudAgents.Audit.parseAction(q.action) {
      case Some(_) -> ()
      case None -> return Err(error = Web.badRequest("unknown action"))
    }
  }
  if q.outcome.length.toInt() > 0 {
    match CloudAgents.Audit.parseOutcome(q.outcome) {
      case Some(_) -> ()
      case None -> return Err(error = Web.badRequest("outcome must be success or failure"))
    }
  }
  if q.before.length.toInt() > 0 and not isDigits(q.before) {
    return Err(error = Web.badRequest("before must be an event id"))
  }
  val limit = CloudAgents.Audit.clampLimit(intParam(q.limit, CloudAgents.Audit.defaultPageLimit))
  val filter = CloudAgents.PgStore.SecurityEvents.EventFilter(
    action = q.action,
    outcome = q.outcome,
    actor = CloudAgents.Audit.sanitize(q.actor, CloudAgents.Audit.maxActorLen),
    before = q.before,
    limit = limit
  )
  val rows = match CloudAgents.PgStore.SecurityEvents.listEvents(vis, filter) {
    case Ok(v) -> v
    case Err(e) -> return Err(error = dbFailure(e))
  }
  var parts: slice[String] = []
  for r in rows {
    parts = parts.append(eventJson(r))
  }
  val next = if rows.length.toInt() >= limit { "," + "\"next\":" + str(rows[rows.length.toInt() - 1].id) } else { "" }
  return Ok(value = "{\"events\":[" + commaJoin(parts) + "]" + next + "}")
}

func firstSeenJson(r: in CloudAgents.PgStore.SecurityEvents.FirstSeenSource): String {
  return "{\"actor\":" + str(r.actor) + ",\"sourceXffUnverified\":" + str(r.source) + ",\"firstEventId\":" +
    str(r.firstId) +
    ",\"firstAt\":" +
    str(r.firstAt) +
    ",\"events\":" +
    str(r.events) +
    ",\"priorSources\":" +
    str(r.priorSources) +
    "}"
}

func burstJson(r: in CloudAgents.PgStore.SecurityEvents.FailedAuthBurst): String {
  return "{\"dimension\":" + str(r.dimension) + ",\"key\":" + str(r.key) + ",\"maxInWindow\":" + str(r.maxInWindow) +
    ",\"firstExceededAt\":" +
    str(r.firstExceededAt) +
    ",\"lastAt\":" +
    str(r.lastAt) +
    "}"
}

pub func detectionParamsOf(q: in DetectionsQuery): CloudAgents.Audit.DetectionParams {
  val d = CloudAgents.Audit.defaultDetectionParams()
  return CloudAgents.Audit.clampDetectionParams(
    CloudAgents.Audit.DetectionParams(
      lookbackHours = intParam(q.lookbackHours, d.lookbackHours),
      windowHours = intParam(q.windowHours, d.windowHours),
      minPriorSources = intParam(q.minPriorSources, d.minPriorSources),
      burstThreshold = intParam(q.burstThreshold, d.burstThreshold),
      burstMinutes = intParam(q.burstMinutes, d.burstMinutes),
      horizonHours = intParam(q.horizonHours, d.horizonHours)
    )
  )
}

/// `GET /api/security-events/detections`: the three detections, computed only
/// from rows the caller may read. Parameters (all optional, clamped): see
/// `CloudAgents.Audit.defaultDetectionParams`.
pub func detectionsHandler(q: in DetectionsQuery): Result[String, Web.ApiError] {
  val vis = authorizeReader(q.tenant)?
  val params = detectionParamsOf(q)
  val d = match CloudAgents.PgStore.SecurityEvents.detections(vis, params) {
    case Ok(v) -> v
    case Err(e) -> return Err(error = dbFailure(e))
  }
  var first: slice[String] = []
  for r in d.firstSeenSources {
    first = first.append(firstSeenJson(r))
  }
  var bursts: slice[String] = []
  for r in d.failedAuthBursts {
    bursts = bursts.append(burstJson(r))
  }
  var operatorNew: slice[String] = []
  for r in d.operatorNewSources {
    operatorNew = operatorNew.append(firstSeenJson(r))
  }
  return Ok(
    value = "{\"params\":{\"lookbackHours\":" + toString(params.lookbackHours) + ",\"windowHours\":" +
      toString(params.windowHours) +
      ",\"minPriorSources\":" +
      toString(params.minPriorSources) +
      ",\"burstThreshold\":" +
      toString(params.burstThreshold) +
      ",\"burstMinutes\":" +
      toString(params.burstMinutes) +
      ",\"horizonHours\":" +
      toString(params.horizonHours) +
      "},\"firstSeenSources\":[" +
      commaJoin(first) +
      "],\"failedAuthBursts\":[" +
      commaJoin(bursts) +
      "],\"operatorNewSources\":[" +
      commaJoin(operatorNew) +
      "]}"
  )
}

// ─── Retention ───────────────────────────────────────────────────────────────
/// Rows deleted per database call (the function caps a call at 10000) and the most
/// calls one request makes, so one poll removes at most 100000 rows.
val pruneBatch = 10000
val pruneMaxBatches = 10

/// `POST /api/maintenance/prune-security-events` (operator only): delete audit
/// events older than the retention window (`CLOUD_AGENTS_SECURITY_EVENTS_RETENTION_DAYS`,
/// opt-in: unset, blank, `0` or an invalid value deletes nothing; docs/security-events.md
/// section 10). Returns `{"retention_days":N,"pruned":P}`.
pub func pruneHandler(): Result[String, Web.ApiError] {
  if CloudAgents.Auth.currentUserId() != CloudAgents.Auth.operatorUserId() {
    return Err(Web.unauthorized("the security-event retention job may only be triggered by the operator identity"))
  }
  val raw = Std.Environment.getVarOrDefault("CLOUD_AGENTS_SECURITY_EVENTS_RETENTION_DAYS", "")
  val days = CloudAgents.Audit.retentionDaysFrom(raw)
  if days == 0 {
    println("NOTE: security-event retention is off (CLOUD_AGENTS_SECURITY_EVENTS_RETENTION_DAYS is unset, 0 or invalid); nothing deleted")
    return Ok(value = "{\"retention_days\":0,\"pruned\":0}")
  }
  var total = 0
  var batches = 0
  var more = true
  while more and batches < pruneMaxBatches {
    val n = match CloudAgents.PgStore.SecurityEvents.pruneOlderThan(days, pruneBatch) {
      case Ok(n) -> n
      case Err(e) -> return Err(Web.internalError("security-event retention failed: " + CloudAgents.Db.dbErrorMessage(e)))
    }
    total = total + n
    batches = batches + 1
    more = n >= pruneBatch
  }
  if total > 0 {
    println("AUDIT security_events_pruned older_than_days=\"" + toString(days) + "\" rows=\"" + toString(total) + "\"")
  }
  return Ok(value = "{\"retention_days\":" + toString(days) + ",\"pruned\":" + toString(total) + "}")
}
