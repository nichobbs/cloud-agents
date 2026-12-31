//! CloudAgents.Audit — the pure core of the security audit trail
//! (docs/security-events.md): the closed sets of actions, outcomes, reasons and
//! authentication mechanisms, the sanitiser every recorded string passes
//! through, the shaping of an event, its one-line structured log rendering, and
//! the parameters of the first detections.
//!
//! Nothing here touches the database, the environment or the request thread, so
//! the whole package is unit-testable. `CloudAgents.PgStore.SecurityEvents`
//! stores events and `CloudAgents.SecurityEvents` records and serves them.
//!
//! Invariants this package exists to hold:
//! - No secret enters an event. Callers pass identifiers (a credential NAME, an
//!   organisation id, a token id), never a value, a presented bearer or a body.
//! - No recorded string can forge a log line or break out of its quotes: every
//!   value passes `sanitize`, which keeps printable ASCII only and also drops
//!   the three characters the log line's `key="value"` form relies on.
@runtime_checked
package CloudAgents.Audit

import Std.Core

// ─── Actions: a closed set ───────────────────────────────────────────────────
/// Everything an event can record. Closed on purpose: an unknown action cannot be
/// written, and `allActions` / `parseAction` are the only way to turn text into
/// one. `ActFreeze` and `ActUnfreeze` are written by the kill switch
/// (docs/kill-switch.md): every freeze, unfreeze and refused attempt, with the
/// scope as the target.
pub enum Action {
  case ActAuthSuccess
  case ActAuthFailure
  case ActAuthThrottled
  case ActOperatorTokenUse
  case ActImportTokenCreate
  case ActImportTokenRevoke
  case ActHandoffTokenCreate
  case ActHandoffTokenRevoke
  case ActCredentialCreate
  case ActCredentialUpdate
  case ActCredentialDelete
  case ActSecretDelivery
  case ActSecretDecision
  case ActOrgCreate
  case ActOrgGitHubConnect
  case ActOrgMemberRoleChange
  case ActOrgMemberRemove
  case ActOrgMembershipSync
  case ActOrgInvitationCreate
  case ActOrgInvitationRevoke
  case ActOrgInvitationAccept
  case ActGraphIngestTokenSet
  case ActGraphIngestTokenClear
  case ActIngressKeySet
  case ActIngressKeyClear
  case ActPlatformMintKeySet
  case ActPlatformMintKeyClear
  case ActGithubAppSet
  case ActGithubAppClear
  // An organisation's stored model key set or revoked (docs/org-model-credentials.md section 2.8).
  case ActOrgModelCredentialSet
  case ActOrgModelCredentialRevoke
  // The model proxy's authorisation service (docs/org-model-credentials.md sections 2.8 and 2.11.5): the
  // first accepted request of a run's proxy token (one row per run, the proof the organisation's key was
  // used), and a refused request (failure rows only).
  case ActModelProxyFirstUse
  case ActModelProxyRefused
  case ActFreeze
  case ActUnfreeze
  case ActWebSessionCreate
  case ActWebSessionLogout
  case ActWebSessionRevoke
  case ActRunnerCredentials
  case ActRepoMcpTrustChange
  case ActSecretDetected
}

pub func actionName(a: in Action): String {
  return match a {
    case ActAuthSuccess -> "auth_success"
    case ActAuthFailure -> "auth_failure"
    case ActAuthThrottled -> "auth_throttled"
    case ActOperatorTokenUse -> "operator_token_use"
    case ActImportTokenCreate -> "import_token_create"
    case ActImportTokenRevoke -> "import_token_revoke"
    case ActHandoffTokenCreate -> "handoff_token_create"
    case ActHandoffTokenRevoke -> "handoff_token_revoke"
    case ActCredentialCreate -> "credential_create"
    case ActCredentialUpdate -> "credential_update"
    case ActCredentialDelete -> "credential_delete"
    case ActSecretDelivery -> "secret_delivery"
    case ActSecretDecision -> "secret_decision"
    case ActOrgCreate -> "org_create"
    case ActOrgGitHubConnect -> "org_github_connect"
    case ActOrgMemberRoleChange -> "org_member_role_change"
    case ActOrgMemberRemove -> "org_member_remove"
    case ActOrgMembershipSync -> "org_membership_sync"
    case ActOrgInvitationCreate -> "org_invitation_create"
    case ActOrgInvitationRevoke -> "org_invitation_revoke"
    case ActOrgInvitationAccept -> "org_invitation_accept"
    case ActGraphIngestTokenSet -> "graph_ingest_token_set"
    case ActGraphIngestTokenClear -> "graph_ingest_token_clear"
    case ActIngressKeySet -> "ingress_key_set"
    case ActIngressKeyClear -> "ingress_key_clear"
    case ActPlatformMintKeySet -> "platform_mint_key_set"
    case ActPlatformMintKeyClear -> "platform_mint_key_clear"
    case ActGithubAppSet -> "github_app_set"
    case ActGithubAppClear -> "github_app_clear"
    case ActOrgModelCredentialSet -> "org_model_credential_set"
    case ActOrgModelCredentialRevoke -> "org_model_credential_revoke"
    case ActModelProxyFirstUse -> "model_proxy_first_use"
    case ActModelProxyRefused -> "model_proxy_refused"
    case ActFreeze -> "freeze"
    case ActUnfreeze -> "unfreeze"
    case ActWebSessionCreate -> "web_session_create"
    case ActWebSessionLogout -> "web_session_logout"
    case ActWebSessionRevoke -> "web_session_revoke"
    case ActRunnerCredentials -> "runner_credentials"
    case ActRepoMcpTrustChange -> "repo_mcp_trust_change"
    case ActSecretDetected -> "secret_detected"
  }
}

pub func allActions(): slice[Action] {
  return [
    ActAuthSuccess,
    ActAuthFailure,
    ActAuthThrottled,
    ActOperatorTokenUse,
    ActImportTokenCreate,
    ActImportTokenRevoke,
    ActHandoffTokenCreate,
    ActHandoffTokenRevoke,
    ActCredentialCreate,
    ActCredentialUpdate,
    ActCredentialDelete,
    ActSecretDelivery,
    ActSecretDecision,
    ActOrgCreate,
    ActOrgGitHubConnect,
    ActOrgMemberRoleChange,
    ActOrgMemberRemove,
    ActOrgMembershipSync,
    ActOrgInvitationCreate,
    ActOrgInvitationRevoke,
    ActOrgInvitationAccept,
    ActGraphIngestTokenSet,
    ActGraphIngestTokenClear,
    ActIngressKeySet,
    ActIngressKeyClear,
    ActPlatformMintKeySet,
    ActPlatformMintKeyClear,
    ActGithubAppSet,
    ActGithubAppClear,
    ActOrgModelCredentialSet,
    ActOrgModelCredentialRevoke,
    ActModelProxyFirstUse,
    ActModelProxyRefused,
    ActFreeze,
    ActUnfreeze,
    ActWebSessionCreate,
    ActWebSessionLogout,
    ActWebSessionRevoke,
    ActRunnerCredentials,
    ActRepoMcpTrustChange,
    ActSecretDetected
  ]
}

/// The action named `name`, or None for anything outside the closed set.
pub func parseAction(name: in String): Option[Action] {
  for a in allActions() {
    if actionName(a) == name {
      return Some(value = a)
    }
  }
  return None
}

/// Whether no code path writes the action yet. Nothing is reserved now that the
/// kill switch records `freeze` and `unfreeze`.
pub func isReservedAction(a: in Action): Bool {
  return match a {
    case _ -> false
  }
}

// ─── Outcome, reason, mechanism ──────────────────────────────────────────────
pub enum Outcome {
  case OutSuccess
  case OutFailure
}

pub func outcomeName(o: in Outcome): String {
  return match o {
    case OutSuccess -> "success"
    case OutFailure -> "failure"
  }
}

pub func parseOutcome(name: in String): Option[Outcome] {
  if name == "success" {
    return Some(value = OutSuccess)
  }
  if name == "failure" {
    return Some(value = OutFailure)
  }
  return None
}

/// Why a failure happened, as a class. `RsNone` accompanies a success.
pub enum Reason {
  case RsNone
  case RsMissing
  case RsMalformed
  case RsInvalid
  case RsNotAllowed
  // Refused because the source is over its failed-attempt budget.
  case RsThrottled
  // Refused because the kill switch is active for the scope (docs/kill-switch.md).
  case RsFrozen
  // A hand-off token refused because the person who minted it is no longer an active owner or
  // admin of its organisation (docs/handoff-token.md "When the minter leaves").
  case RsMinterInactive
  // The model proxy (docs/org-model-credentials.md 2.8): a run's proxy token that has expired or been
  // revoked, a run whose organisation has no stored key for the provider, and one whose stored key cannot
  // be decrypted.
  case RsExpired
  case RsRevoked
  case RsNoModelCredential
  case RsModelCredentialUnreadable
}

pub func reasonName(r: in Reason): String {
  return match r {
    case RsNone -> ""
    case RsMissing -> "missing"
    case RsMalformed -> "malformed"
    case RsInvalid -> "invalid"
    case RsNotAllowed -> "not_allowed"
    case RsThrottled -> "throttled"
    case RsFrozen -> "frozen"
    case RsMinterInactive -> "minter_inactive"
    case RsExpired -> "expired"
    case RsRevoked -> "revoked"
    case RsNoModelCredential -> "no_model_credential"
    case RsModelCredentialUnreadable -> "model_credential_unreadable"
  }
}

/// The credential kinds the service authenticates with. `MechNone` is "no
/// credential was presented, or the action is not tied to one".
pub enum Mechanism {
  case MechNone
  case MechOperatorToken
  case MechGitHubOAuth
  case MechImportToken
  // The hand-off service token, `rf_` (docs/handoff-token.md).
  case MechHandoffToken
  case MechMaintenanceToken
  case MechCallbackToken
  case MechOpenMode
  // The browser session cookie (docs/browser-sessions.md).
  case MechWebSession
  // A run's per-run model proxy token, `mrt_` (docs/org-model-credentials.md 2.11.4), presented to the model proxy.
  case MechModelProxyToken
}

pub func mechanismName(m: in Mechanism): String {
  return match m {
    case MechNone -> ""
    case MechOperatorToken -> "operator_token"
    case MechGitHubOAuth -> "github_oauth"
    case MechImportToken -> "import_token"
    case MechHandoffToken -> "handoff_token"
    case MechMaintenanceToken -> "maintenance_token"
    case MechCallbackToken -> "callback_token"
    case MechOpenMode -> "open_mode"
    case MechWebSession -> "web_session"
    case MechModelProxyToken -> "model_proxy_token"
  }
}

/// The mechanism named `name` (as `mechanismName` renders it); `MechNone` for
/// anything else, including the empty string.
pub func parseMechanism(name: in String): Mechanism {
  if name == "operator_token" {
    return MechOperatorToken
  }
  if name == "github_oauth" {
    return MechGitHubOAuth
  }
  if name == "import_token" {
    return MechImportToken
  }
  if name == "handoff_token" {
    return MechHandoffToken
  }
  if name == "maintenance_token" {
    return MechMaintenanceToken
  }
  if name == "callback_token" {
    return MechCallbackToken
  }
  if name == "open_mode" {
    return MechOpenMode
  }
  if name == "web_session" {
    return MechWebSession
  }
  if name == "model_proxy_token" {
    return MechModelProxyToken
  }
  return MechNone
}

// ─── Sanitising ──────────────────────────────────────────────────────────────
pub val maxActorLen = 128

pub val maxTenantLen = 128

pub val maxTargetLen = 200

pub val maxSourceLen = 120

pub val maxUserAgentLen = 200

/// The recorded form of `s`: only printable ASCII (32 to 126) survives, every
/// other code unit (control characters including CR and LF, DEL, any non-ASCII)
/// becomes `_`, and so do the three characters the log line's `key="value"` form
/// depends on: `"`, `\` and `=`. The result is cut to `maxLen` characters
/// BEFORE trimming, so a hostile megabyte header costs `maxLen` iterations, and
/// is then trimmed of surrounding spaces. Reading by code unit (never `s[i]`)
/// avoids the runtime trap on a UTF-16 surrogate half.
pub func sanitize(s: in String, maxLen: in Int): String {
  var buf = ""
  var i = 0
  val n = s.length.toInt()
  while i < n and i < maxLen {
    val c = s.codeUnitAt(i)
    if c >= 32 and c < 127 and c != 34 and c != 92 and c != 61 {
      buf = buf + s.substring(i, 1)
    } else {
      buf = buf + "_"
    }
    i = i + 1
  }
  return buf.trim()
}

/// The recorded form of an `X-Forwarded-For` header value, as given: the
/// sanitised text, possibly a comma-separated chain. `""` when absent. UNVERIFIED:
/// `Lyric.Web`'s request has no peer address, and any client can send this header
/// unless a trusted proxy in front overwrites it (the Caddyfiles in `deploy/` do
/// for the public listener). It is stored in a column and rendered under a name
/// that says so, and is never used for an access decision. A header longer than
/// `maxSourceLen` keeps its LAST `maxSourceLen` characters, not its first: the
/// right-hand entries are the ones a trusted proxy appended, and the per-source
/// failure cap keys on one of them (`CloudAgents.PgStore.SecurityEvents.insertSql`),
/// so a client must not be able to push them out by padding the front.
pub func sourceFromForwarded(header: in String): String {
  val n = header.length.toInt()
  if n > maxSourceLen {
    return sanitize(header.substring(n - maxSourceLen, maxSourceLen), maxSourceLen)
  }
  return sanitize(header, maxSourceLen)
}

// ─── The event ───────────────────────────────────────────────────────────────
/// One recorded event. Every string field is already sanitised and capped (build
/// it with `newEvent`); `tenantId` is `""` for an event with no tenant (failed
/// authentication before an identity is known, operator and maintenance use).
pub record SecurityEvent {
  pub tenantId: String
  pub actor: String
  pub action: Action
  pub target: String
  pub outcome: Outcome
  pub reason: Reason
  pub mechanism: Mechanism
  pub source: String
  pub userAgent: String
}

/// The actor recorded when no identity is known.
pub func anonymousActor(): String {
  return "anonymous"
}

/// Shape an event: sanitise and cap every free-form field. An empty actor
/// becomes `anonymous`. `source` and `userAgent` are the raw header values.
pub func newEvent(
  tenantId: in String,
  actor: in String,
  action: in Action,
  target: in String,
  outcome: in Outcome,
  reason: in Reason,
  mechanism: in Mechanism,
  source: in String,
  userAgent: in String
): SecurityEvent {
  val a = sanitize(actor, maxActorLen)
  return SecurityEvent(
    tenantId = sanitize(tenantId, maxTenantLen),
    actor = if a.length.toInt() == 0 { anonymousActor() } else { a },
    action = action,
    target = sanitize(target, maxTargetLen),
    outcome = outcome,
    reason = reason,
    mechanism = mechanism,
    source = sourceFromForwarded(source),
    userAgent = sanitize(userAgent, maxUserAgentLen)
  )
}

func q(v: in String): String {
  return "\"" + v + "\""
}

/// The one-line structured copy of an event, for log shipping. Every value is
/// quoted and already free of `"`, `\`, `=` and control characters, so a value
/// cannot end its quotes, add a field or start a new line. `stored` says what the
/// database write did: `stored`, `rate_capped` (the failure cap was reached, so
/// only this line exists) or `store_failed`.
pub func eventLine(e: in SecurityEvent, stored: in String): String {
  return "AUDIT security_event action=" + q(actionName(e.action)) + " outcome=" + q(outcomeName(e.outcome)) +
    " reason=" +
    q(reasonName(e.reason)) +
    " mechanism=" +
    q(mechanismName(e.mechanism)) +
    " actor=" +
    q(e.actor) +
    " tenant=" +
    q(e.tenantId) +
    " target=" +
    q(e.target) +
    " source_xff_unverified=" +
    q(e.source) +
    " user_agent=" +
    q(e.userAgent) +
    " store=" +
    q(sanitize(stored, 24))
}

/// The line written once per minute when a cap trips. `budget` is `failure` or
/// `success`.
pub func capSummaryLine(budget: in String, cap: in Int): String {
  return "AUDIT security_event_cap budget=\"" + sanitize(budget, 16) + "\" events_per_minute=\"" + toString(cap) +
    "\" note=\"further events of this kind this minute are logged to stdout only\""
}

// ─── Failure-event cap ───────────────────────────────────────────────────────
/// Failure rows (all failure-outcome events together) written per rolling minute
/// before further ones are logged to stdout only. Failure events can be caused by
/// an unauthenticated caller, so they get their own budget.
pub func failureEventsPerMinute(): Int {
  return 600
}

/// Failure rows ONE source may write per rolling minute (within the global
/// `failureEventsPerMinute`), so a single flooding source cannot exhaust the whole
/// budget and hide other sources' failed authentications. A "source" here is the
/// trusted-hop `X-Forwarded-For` entry (`CLOUD_AGENTS_TRUSTED_PROXY_HOPS`), the same
/// key the failed-authentication throttle uses; events whose source cannot be
/// identified that way are charged to the global budget only.
pub func failureEventsPerSourcePerMinute(): Int {
  return 60
}

/// Success rows written per rolling minute before further ones are logged to
/// stdout only: a SEPARATE budget from failures, so neither flood can starve the
/// other. Successful authentication is also de-duplicated (below), so this is a
/// backstop, not the normal limiter.
pub func successEventsPerMinute(): Int {
  return 600
}

/// The budget an event is charged to: `failure` or `success`.
pub func budgetName(e: in SecurityEvent): String {
  return match e.outcome {
    case OutFailure -> "failure"
    case OutSuccess -> "success"
  }
}

/// Whether a failure event may be stored given how many failure rows the last
/// minute already holds.
pub func capAdmits(recentFailures: in Int, cap: in Int): Bool {
  return recentFailures < cap
}

// ─── Success de-duplication ──────────────────────────────────────────────────
/// A successful authentication happens on every request, so it is recorded at
/// most once per (mechanism, actor, tenant) per this long, per process. The
/// source is deliberately NOT in the key: it is client-controlled text, so keying
/// on it would let one valid identity write a row per spoofed header. The row
/// still carries the source of the first request in the window.
pub func successDedupeMillis(): Long {
  return 600000.toLong()
}

/// The most distinct de-duplication keys held; beyond it new keys are refused
/// (their events go to stdout only) rather than evicting live ones.
pub func successDedupeMaxKeys(): Int {
  return 4096
}

pub func successDedupeKey(e: in SecurityEvent): String {
  return mechanismName(e.mechanism) + "\n" + e.actor + "\n" + e.tenantId
}

// ─── Classifying a request's authentication ──────────────────────────────────
/// The mechanism a request ATTEMPTED, judged from the shape of what it presented.
/// A maintenance-prefix route is the maintenance token's; a `cai_` bearer is an
/// import token (a `rf_` hand-off bearer never reaches this: `admitRequestFull` handles it
/// first and always as `MechHandoffToken`); any other bearer is the GitHub OAuth token when OAuth is on and
/// the operator token otherwise; no bearer is `MechNone`. Never inspects the
/// bearer beyond its prefix, and the prefix is not recorded.
pub func attemptedMechanism(
  maintenanceRoute: in Bool, bearer: in String, importPrefix: in String, oauthOn: in Bool
): Mechanism {
  if maintenanceRoute {
    return MechMaintenanceToken
  }
  if bearer.length.toInt() == 0 {
    return MechNone
  }
  if bearer.startsWith(importPrefix) {
    return MechImportToken
  }
  if oauthOn {
    return MechGitHubOAuth
  }
  return MechOperatorToken
}

/// The mechanism that authenticated a request allowed as `userId`: the operator
/// identity is the operator token when the bearer matched it and open mode
/// otherwise; any other identity came through GitHub OAuth.
pub func successMechanism(userId: in String, operatorId: in String, bearerIsOperatorToken: in Bool): Mechanism {
  if userId != operatorId {
    return MechGitHubOAuth
  }
  if bearerIsOperatorToken {
    return MechOperatorToken
  }
  return MechOpenMode
}

/// The reason class for a request with no usable bearer.
pub func reasonForNoBearer(authHeaderPresent: in Bool): Reason {
  if authHeaderPresent {
    return RsMalformed
  }
  return RsMissing
}

// ─── Reading and detections ──────────────────────────────────────────────────
/// Whose rows a read may see. The ONLY way a read names tenants: the operator
/// (optionally narrowed to one tenant, `""` meaning all) or exactly one
/// organisation, taken from the caller's validated scope and never from a request
/// parameter.
pub union Visibility {
  case VisOperator(tenantFilter: String)
  case VisOrg(tenantId: String)
}

pub val defaultPageLimit = 50

pub val maxPageLimit = 200

/// `raw` as a page size: the default when empty or not a positive number, capped
/// at `maxPageLimit`.
pub func clampLimit(requested: in Int): Int {
  if requested <= 0 {
    return defaultPageLimit
  }
  if requested > maxPageLimit {
    return maxPageLimit
  }
  return requested
}

/// The knobs of the three detections; every one has a documented default and a
/// hard range (`clampDetectionParams`).
pub record DetectionParams {
  pub lookbackHours: Int
  pub windowHours: Int
  pub minPriorSources: Int
  pub burstThreshold: Int
  pub burstMinutes: Int
  pub horizonHours: Int
}

/// Defaults: a 24 hour window judged against the 30 days before it; an identity
/// needs one earlier source for a new one to stand out; a burst is more than 10
/// failures within 5 minutes, searched over the last 24 hours.
pub func defaultDetectionParams(): DetectionParams {
  return DetectionParams(
    lookbackHours = 720,
    windowHours = 24,
    minPriorSources = 1,
    burstThreshold = 10,
    burstMinutes = 5,
    horizonHours = 24
  )
}

func clampInt(v: in Int, lo: in Int, hi: in Int): Int {
  if v < lo {
    return lo
  }
  if v > hi {
    return hi
  }
  return v
}

pub func clampDetectionParams(p: in DetectionParams): DetectionParams {
  return DetectionParams(
    lookbackHours = clampInt(p.lookbackHours, 1, 720),
    windowHours = clampInt(p.windowHours, 1, 720),
    minPriorSources = clampInt(p.minPriorSources, 0, 100),
    burstThreshold = clampInt(p.burstThreshold, 1, 10000),
    burstMinutes = clampInt(p.burstMinutes, 1, 1440),
    horizonHours = clampInt(p.horizonHours, 1, 720)
  )
}

// ─── Retention ───────────────────────────────────────────────────────────────
/// Rows younger than this are never pruned: the database function enforces the
/// same floor (migration 0017), so a smaller configured window cannot go below it.
pub func minRetentionDays(): Int {
  return 30
}

/// The retention window in days for the configured text, `0` meaning "do not
/// delete anything". Pruning is OPT-IN for an append-only audit trail: unset or
/// blank is `0` (keep everything), as is an explicit `0`. Only a whole number of
/// at least `minRetentionDays()` turns pruning on; anything else (text, a sign,
/// a decimal, a number below the floor or too large to be sensible) is INVALID
/// and deletes nothing, so a typo can never shorten the window or purge the trail.
pub func retentionDaysFrom(raw: in String): Int {
  val t = raw.trim()
  if t.length.toInt() == 0 {
    return 0
  }
  if t.length.toInt() > 5 {
    return 0
  }
  var n = 0
  var i = 0
  while i < t.length.toInt() {
    val c = t.codeUnitAt(i)
    if c < 48 or c > 57 {
      return 0
    }
    n = n * 10 + (c - 48)
    i = i + 1
  }
  if n < minRetentionDays() {
    return 0
  }
  return n
}
