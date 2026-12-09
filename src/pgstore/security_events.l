//! CloudAgents.PgStore.SecurityEvents — storage and reads for the security audit
//! trail (docs/security-events.md).
//!
//! `security_events` is a GLOBAL table (no row-level security: a failed
//! authentication has no tenant, and the operator reads across tenants), so this
//! package authorises every read itself, the way `CloudAgents.PgStore.Orgs`
//! does: every read takes a `Visibility`, and an organisation visibility renders
//! a hard `tenant_id = <that organisation>` predicate, in the main query AND in
//! every sub-query of a detection. No read here takes a tenant from a request
//! parameter; the handler derives it from the caller's validated scope.
//!
//! The service role holds INSERT and SELECT on the table and nothing else, so no
//! function here can update or delete a row (migration `0007_security_events`).
//!
//! Writes use their own unscoped unit, which commits at once: an event is never
//! rolled back with the request that caused it and never depends on the request's
//! tenant scope. Failure-outcome events are capped database-side in the INSERT
//! itself.
@runtime_checked
package CloudAgents.PgStore.SecurityEvents

import Std.Core
import Db
import CloudAgents.Audit
import CloudAgents.Db
import CloudAgents.PgStore
import CloudAgents.Throttle
import Std.Environment

/// One stored row, every field as text (`occurredAt` is UTC ISO-8601, `tenantId`
/// is `""` for an event with no tenant).
pub record StoredEvent {
  pub id: String
  pub occurredAt: String
  pub tenantId: String
  pub actor: String
  pub action: String
  pub target: String
  pub outcome: String
  pub reason: String
  pub mechanism: String
  pub source: String
  pub userAgent: String
}

/// Filters of a listing; `""` means "any". `before` is an event id: only older
/// events are returned (cursor pagination, newest first).
pub record EventFilter {
  pub action: String
  pub outcome: String
  pub actor: String
  pub before: String
  pub limit: Int
}

pub record FirstSeenSource {
  pub actor: String
  pub source: String
  pub firstId: String
  pub firstAt: String
  pub events: String
  pub priorSources: String
}

pub record FailedAuthBurst {
  pub dimension: String
  pub key: String
  pub maxInWindow: String
  pub firstExceededAt: String
  pub lastAt: String
}

pub record Detections {
  pub firstSeenSources: slice[FirstSeenSource]
  pub failedAuthBursts: slice[FailedAuthBurst]
  pub operatorNewSources: slice[FirstSeenSource]
}

func col(r: in DbRow, name: in String): String {
  return CloudAgents.PgStore.col(r, name)
}

func isoOf(column: in String): String {
  return "to_char(" + column + " AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.MS\"Z\"')"
}

// ─── Writing ─────────────────────────────────────────────────────────────────
/// The trusted-hop entry of a stored source text, as SQL over `src` (an expression
/// or column): the `@p12`-th entry from the right of the comma-separated chain,
/// lower-cased, when it is shaped like an address (2 to 45 hex digits, `.` and
/// `:`, at least one `.` or `:`, the same shape `CloudAgents.Throttle.looksLikeAddress`
/// accepts); NULL ("unknown") otherwise, for a chain shorter than `@p12`, and for
/// `@p12 = 0` (the header is not trusted at all). This is the key the failed
/// authentication throttle uses (`CloudAgents.Throttle.sourceKey`), so the per-source
/// row cap and the throttle agree on who a source is.
func trustedSourceSql(src: in String): String {
  val chain = "string_to_array(" + src + ", ',')"
  val entry = "(" + chain + ")[cardinality(" + chain + ") - @p12::int + 1]"
  return "NULLIF(substring(lower(btrim(" + entry + ")) from '^((?=[0-9a-f]*[.:])[0-9a-f.:]{2,45})$'), '')"
}

/// The insert. A failure event is inserted only while fewer than `@p9` failure
/// rows exist in the last minute AND, when its trusted-hop source is known, fewer
/// than `@p11` of them came from that same trusted-hop source (so one flooding
/// source cannot use up the whole failure budget and hide other sources' failures;
/// docs/security-events.md section 5). The cap keys on the `@p12`-th `X-Forwarded-For`
/// entry from the right (`CLOUD_AGENTS_TRUSTED_PROXY_HOPS`, what the proxy itself
/// appended), never on the whole client-supplied header, so a client cannot spend
/// another source's budget by forging its address, nor mint a fresh budget by varying
/// the header's untrusted prefix. An event with no identifiable source is charged to
/// the global budget only. The per-source count scans only the failure rows of the
/// last minute through the partial index `security_events_failures`, at most about
/// `@p9` rows. A success event is inserted only while fewer than `@p10`
/// non-failure rows exist: separate budgets, checked in the same statement
/// (multi-instance safe; under a race a budget can be overshot by the number of
/// concurrent writers, never unboundedly). `RETURNING` tells the caller whether a
/// row was written. Exposed so the offline suite pins the shape.
pub func insertSql(): String {
  return "INSERT INTO security_events (tenant_id, actor, action, target, outcome, reason, mechanism, " +
    "source_xff_unverified, user_agent) " +
    "SELECT NULLIF(@p0, ''), @p1, @p2, @p3, @p4, @p5, @p6, @p7, @p8 " +
    "FROM (SELECT " + trustedSourceSql("@p7::text") + " AS k) AS src " +
    "WHERE (@p4::text = 'failure' AND (SELECT count(*) FROM security_events WHERE outcome = 'failure' " +
    "AND occurred_at > now() - interval '1 minute') < @p9::int " +
    "AND (src.k IS NULL OR (SELECT count(*) FROM security_events WHERE outcome = 'failure' " +
    "AND occurred_at > now() - interval '1 minute' " +
    "AND " + trustedSourceSql("source_xff_unverified") + " = src.k) < @p11::int)) " +
    "OR (@p4::text <> 'failure' AND (SELECT count(*) FROM security_events WHERE outcome <> 'failure' " +
    "AND occurred_at > now() - interval '1 minute') < @p10::int) " +
    "RETURNING id::text AS id"
}

/// Write one event, on its own unit. `Ok(true)` when a row was written,
/// `Ok(false)` when its budget refused it. The caps are
/// `CloudAgents.Audit.failureEventsPerMinute()` / `successEventsPerMinute()` in production.
pub func insertEvent(
  e: in CloudAgents.Audit.SecurityEvent, failureCap: in Int, successCap: in Int
): Result[Bool, CloudAgents.Db.DbError] {
  return insertEventWithSourceCap(e, failureCap, successCap, CloudAgents.Audit.failureEventsPerSourcePerMinute())
}

/// `insertEvent` with an explicit per-source failure budget (the live suite drives it small),
/// the trusted hop count read from `CLOUD_AGENTS_TRUSTED_PROXY_HOPS` like the throttle does.
pub func insertEventWithSourceCap(
  e: in CloudAgents.Audit.SecurityEvent, failureCap: in Int, successCap: in Int, sourceCap: in Int
): Result[Bool, CloudAgents.Db.DbError] {
  val hops = CloudAgents.Throttle.hopsFrom(Std.Environment.getVarOrDefault("CLOUD_AGENTS_TRUSTED_PROXY_HOPS", ""))
  return insertEventWithSourceCapHops(e, failureCap, successCap, sourceCap, hops)
}

/// `insertEventWithSourceCap` with an explicit trusted hop count (`0` identifies no source).
pub func insertEventWithSourceCapHops(
  e: in CloudAgents.Audit.SecurityEvent, failureCap: in Int, successCap: in Int, sourceCap: in Int, hops: in Int
): Result[Bool, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [
    e.tenantId,
    e.actor,
    CloudAgents.Audit.actionName(e.action),
    e.target,
    CloudAgents.Audit.outcomeName(e.outcome),
    CloudAgents.Audit.reasonName(e.reason),
    CloudAgents.Audit.mechanismName(e.mechanism),
    e.source,
    e.userAgent,
    toString(failureCap),
    toString(successCap),
    toString(sourceCap),
    toString(hops)
  ]
  val rows = CloudAgents.PgStore.q(u, insertSql(), params)?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = rows.length.toInt() > 0)
}

/// Failed `freeze`/`unfreeze` rows `actor` wrote in the last minute: the per-actor
/// cap on refusal rows (docs/kill-switch.md), so one account looping on refused
/// calls cannot use up the table's global failure budget.
pub func recentRefusalsByActor(actor: in String): Result[Int, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT count(*)::text AS n FROM security_events WHERE actor = @p0 AND outcome = 'failure' " + "AND action IN ('freeze', 'unfreeze') AND occurred_at > now() - interval '1 minute'", [actor])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = parseCount(col(rows[0], "n")))
}

/// Failure rows written in the last minute (what the cap counts).
pub func recentFailureCount(): Result[Int, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT count(*)::text AS n FROM security_events WHERE outcome = 'failure' " + "AND occurred_at > now() - interval '1 minute'", [])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = parseCount(col(rows[0], "n")))
}

/// Non-failure rows written in the last minute (what the success cap counts).
pub func recentSuccessCount(): Result[Int, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT count(*)::text AS n FROM security_events WHERE outcome <> 'failure' " + "AND occurred_at > now() - interval '1 minute'", [])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = parseCount(col(rows[0], "n")))
}

func parseCount(s: in String): Int {
  var n = 0
  var i = 0
  while i < s.length.toInt() and i < 9 {
    val c = s.codeUnitAt(i)
    if c >= 48 and c <= 57 {
      n = n * 10 + (c - 48)
    }
    i = i + 1
  }
  return n
}

// ─── Visibility ──────────────────────────────────────────────────────────────
/// The tenant text bound to `@p0` for a visibility: the operator's optional
/// filter, or the organisation.
pub func visibilityTenant(v: in CloudAgents.Audit.Visibility): String {
  return match v {
    case VisOperator(t) -> t
    case VisOrg(t) -> t
  }
}

/// The predicate over `alias.tenant_id`, bound to `@p0`. An organisation
/// visibility is an equality with no escape hatch; an empty organisation id
/// matches nothing (`FALSE`), never everything.
pub func visibilityClause(v: in CloudAgents.Audit.Visibility, alias: in String): String {
  return match v {
    case VisOperator(_) -> "(@p0 = '' OR " + alias + ".tenant_id = @p0)"
    case VisOrg(t) -> if t.length.toInt() == 0 { "FALSE" } else { alias + ".tenant_id = @p0" }
  }
}

// ─── Listing ─────────────────────────────────────────────────────────────────
func eventCols(): String {
  return "e.id::text AS id, " + isoOf("e.occurred_at") + " AS occurred_at, COALESCE(e.tenant_id, '') AS tenant_id, " +
    "e.actor AS actor, e.action AS action, e.target AS target, e.outcome AS outcome, e.reason AS reason, " +
    "e.mechanism AS mechanism, e.source_xff_unverified AS source, e.user_agent AS user_agent"
}

pub func listSql(v: in CloudAgents.Audit.Visibility): String {
  return "SELECT " + eventCols() + " FROM security_events e WHERE " + visibilityClause(v, "e") +
    " AND (@p1 = '' OR e.action = @p1) AND (@p2 = '' OR e.outcome = @p2) AND (@p3 = '' OR e.actor = @p3) " +
    "AND (@p4 = '' OR e.id < @p4::bigint) ORDER BY e.id DESC LIMIT @p5::int"
}

func toStored(r: in DbRow): StoredEvent {
  return StoredEvent(
    id = col(r, "id"),
    occurredAt = col(r, "occurred_at"),
    tenantId = col(r, "tenant_id"),
    actor = col(r, "actor"),
    action = col(r, "action"),
    target = col(r, "target"),
    outcome = col(r, "outcome"),
    reason = col(r, "reason"),
    mechanism = col(r, "mechanism"),
    source = col(r, "source"),
    userAgent = col(r, "user_agent")
  )
}

/// The events `v` may see, newest first. `f.before` must be empty or digits
/// (the handler validates it; a non-numeric value here would fail in SQL).
pub func listEvents(v: in CloudAgents.Audit.Visibility, f: in EventFilter): Result[slice[StoredEvent], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [visibilityTenant(v), f.action, f.outcome, f.actor, f.before, toString(CloudAgents.Audit.clampLimit(f.limit))]
  val rows = CloudAgents.PgStore.q(u, listSql(v), params)?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[StoredEvent] = []
  for r in rows {
    acc = acc.append(toStored(r))
  }
  return Ok(value = acc)
}

// ─── Detections ──────────────────────────────────────────────────────────────
func windowAgo(param: in String): String {
  return "now() - (" + param + "::int * interval '1 hour')"
}

/// "An identity used an address it had never used before": events of the
/// successful kinds in `actionList` (a fixed SQL list) during the last `@p1`
/// hours, whose (actor, source) pair has no event in the `@p2` hours before that
/// window, for an actor that did have `@p3` or more other sources then. The
/// visibility predicate restricts the window, the baseline and the prior-source
/// count alike, so a viewer's results are computed only from rows they may see.
pub func firstSeenSql(v: in CloudAgents.Audit.Visibility, actionList: in String): String {
  val baselineFrom = "now() - ((@p1::int + @p2::int) * interval '1 hour')"
  val baseline = "p.outcome = 'success' AND p.action IN (" + actionList + ") AND p.source_xff_unverified <> '' " +
    "AND p.occurred_at < " +
    windowAgo("@p1") +
    " AND p.occurred_at >= " +
    baselineFrom +
    " AND " +
    visibilityClause(v, "p")
  return "SELECT t.actor AS actor, t.source AS source, t.first_id::text AS first_id, " + isoOf("t.first_at") +
    " AS first_at, t.events::text AS events, t.prior_sources::text AS prior_sources FROM (" +
    "SELECT e.actor AS actor, e.source_xff_unverified AS source, min(e.id) AS first_id, min(e.occurred_at) AS first_at, " +
    "count(*) AS events, (SELECT count(DISTINCT p.source_xff_unverified) FROM security_events p WHERE p.actor = e.actor AND " +
    baseline +
    ") AS prior_sources " +
    "FROM security_events e WHERE " +
    visibilityClause(v, "e") +
    " AND e.outcome = 'success' AND e.action IN (" +
    actionList +
    ") AND e.source_xff_unverified <> '' AND e.occurred_at >= " +
    windowAgo("@p1") +
    " AND NOT EXISTS (SELECT 1 FROM security_events p WHERE p.actor = e.actor AND p.source_xff_unverified = e.source_xff_unverified AND " +
    baseline +
    ") GROUP BY e.actor, e.source_xff_unverified) t WHERE t.prior_sources >= @p3::int ORDER BY t.first_id DESC"
}

func toFirstSeen(r: in DbRow): FirstSeenSource {
  return FirstSeenSource(
    actor = col(r, "actor"),
    source = col(r, "source"),
    firstId = col(r, "first_id"),
    firstAt = col(r, "first_at"),
    events = col(r, "events"),
    priorSources = col(r, "prior_sources")
  )
}

/// Failed authentications counted over a sliding `@p2`-minute frame, per source
/// and per known actor, over the last `@p3` hours; a key is reported when its
/// frame ever held more than `@p1` failures.
pub func burstSql(v: in CloudAgents.Audit.Visibility): String {
  val frame = "RANGE BETWEEN (@p2::int * interval '1 minute') PRECEDING AND CURRENT ROW"
  val base = " FROM security_events e WHERE " + visibilityClause(v, "e") +
    " AND e.outcome = 'failure' AND e.action = 'auth_failure' AND e.occurred_at >= " +
    windowAgo("@p3")
  val bySource = "SELECT 'source' AS dimension, e.source_xff_unverified AS k, e.occurred_at AS ts, " +
    "count(*) OVER (PARTITION BY e.source_xff_unverified ORDER BY e.occurred_at " +
    frame +
    ") AS n" +
    base +
    " AND e.source_xff_unverified <> ''"
  val byActor = "SELECT 'actor' AS dimension, e.actor AS k, e.occurred_at AS ts, " +
    "count(*) OVER (PARTITION BY e.actor ORDER BY e.occurred_at " +
    frame +
    ") AS n" +
    base +
    " AND e.actor <> '" +
    CloudAgents.Audit.anonymousActor() +
    "'"
  // A bucket of ALL visible failures, so rotating, absent or forged sources and
  // the shared anonymous actor cannot spread a flood below the per-key thresholds.
  val global = "SELECT 'global' AS dimension, 'all' AS k, e.occurred_at AS ts, " + "count(*) OVER (ORDER BY e.occurred_at " + frame + ") AS n" + base
  return "SELECT w.dimension AS dimension, w.k AS k, max(w.n)::text AS max_in_window, " +
    isoOf("min(w.ts) FILTER (WHERE w.n > @p1::int)") +
    " AS first_exceeded_at, " +
    isoOf("max(w.ts)") +
    " AS last_at FROM (" +
    bySource +
    " UNION ALL " +
    byActor +
    " UNION ALL " +
    global +
    ") w GROUP BY w.dimension, w.k HAVING max(w.n) > @p1::int ORDER BY max(w.n) DESC, w.k"
}

/// The visibility for the operator-token section: those rows have no tenant, so a
/// tenant narrowing by the operator must not hide them (a narrowed operator still
/// sees the operator-token detection); an organisation sees none of them either way.
pub func operatorSectionVisibility(v: in CloudAgents.Audit.Visibility): CloudAgents.Audit.Visibility {
  return match v {
    case VisOperator(_) -> CloudAgents.Audit.VisOperator(tenantFilter = "")
    case VisOrg(t) -> CloudAgents.Audit.VisOrg(tenantId = t)
  }
}

/// Run the three detections as `v`. Parameters are clamped to their ranges.
pub func detections(v: in CloudAgents.Audit.Visibility, raw: in CloudAgents.Audit.DetectionParams): Result[Detections, CloudAgents.Db.DbError] {
  val p = CloudAgents.Audit.clampDetectionParams(raw)
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val tenant = visibilityTenant(v)
  val firstParams: slice[String] = [tenant, toString(p.windowHours), toString(p.lookbackHours), toString(p.minPriorSources)]
  val firstRows = CloudAgents.PgStore.q(u, firstSeenSql(v, "'auth_success'"), firstParams)?
  val operatorParams: slice[String] = [visibilityTenant(operatorSectionVisibility(v)), toString(p.windowHours), toString(p.lookbackHours), "0"]
  val operatorRows = CloudAgents.PgStore.q(u, firstSeenSql(operatorSectionVisibility(v), "'operator_token_use'"), operatorParams)?
  val burstParams: slice[String] = [tenant, toString(p.burstThreshold), toString(p.burstMinutes), toString(p.horizonHours)]
  val burstRows = CloudAgents.PgStore.q(u, burstSql(v), burstParams)?
  CloudAgents.PgStore.commit(u)?
  var first: slice[FirstSeenSource] = []
  for r in firstRows {
    first = first.append(toFirstSeen(r))
  }
  var operatorNew: slice[FirstSeenSource] = []
  for r in operatorRows {
    operatorNew = operatorNew.append(toFirstSeen(r))
  }
  var bursts: slice[FailedAuthBurst] = []
  for r in burstRows {
    bursts = bursts.append(
      FailedAuthBurst(
        dimension = col(r, "dimension"),
        key = col(r, "k"),
        maxInWindow = col(r, "max_in_window"),
        firstExceededAt = col(r, "first_exceeded_at"),
        lastAt = col(r, "last_at")
      )
    )
  }
  return Ok(value = Detections(firstSeenSources = first, failedAuthBursts = bursts, operatorNewSources = operatorNew))
}

// ─── Retention ───────────────────────────────────────────────────────────────
/// Delete up to `limit` (at most 10000) of the OLDEST events older than
/// `retentionDays` (never younger than 30 days, whatever is passed) through the
/// owner's `prune_security_events` function, the only way the service role can
/// remove a row. Returns the rows deleted.
pub func pruneOlderThan(retentionDays: in Int, limit: in Int): Result[Int, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT public.prune_security_events(@p0::integer, @p1::integer)::text AS n", [toString(retentionDays), toString(limit)])?
  CloudAgents.PgStore.commit(u)?
  if rows.length.toInt() == 0 {
    return Ok(value = 0)
  }
  return Ok(value = parseCount(col(rows[0], "n")))
}
