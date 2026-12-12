//! CloudAgents.Handoff — the pure rules of the hand-off service token, the `rf_` credential a
//! separate product (Rangefinder) holds to start and read cloud-agents sessions without a
//! browser session or the operator token (docs/handoff-token.md, docs/rangefinder-handoff.md
//! decision 2).
//!
//! Nothing here touches the database, the environment or the request thread, so every rule is
//! unit-testable offline: the token's prefix, lifetime and per-organisation cap, the closed list
//! of routes it may call, the branch a session it creates must use, and the identity its
//! sessions are owned by.
//!
//! The token acts as NO user. The sessions it creates are owned by a synthetic identity
//! derived from the token id (`userIdFor`), which is also how "only the sessions it created"
//! is enforced: every session read and write in this service is already scoped to the owner.
@runtime_checked
package CloudAgents.Handoff

import Std.Core
import CloudAgents.Text

// ─── The token ───────────────────────────────────────────────────────────────
/// Hand-off tokens are shown once, prefixed so they are recognisable (and redactable) wherever
/// they turn up, like import tokens (`cai_`).
pub val tokenPrefix: String = "rf_"

/// Longest accepted label.
pub val maxLabelLen: Int = 100

/// The lifetime a new token gets when the request names none, in days.
pub func defaultTtlDays(): Int {
  return 30
}

/// The longest a hand-off token may live, in days. A request for more is refused, never
/// silently shortened or lengthened.
pub func maxTtlDays(): Int {
  return 90
}

/// The lifetime for a requested `ttlDays`: `0` (or absent) is the default, `1` to the maximum
/// is taken as asked, anything else is an error message fit to show the caller.
pub func ttlDaysFor(requested: in Int): Result[Int, String] {
  if requested == 0 {
    return Ok(value = defaultTtlDays())
  }
  if requested < 0 or requested > maxTtlDays() {
    return Err(
      error = "ttlDays must be 1 to " + toString(maxTtlDays()) + " (0 or absent means " + toString(defaultTtlDays()) + ")"
    )
  }
  return Ok(value = requested)
}

/// The most live (not revoked, not expired) tokens one organisation may hold when the
/// deployment sets no limit.
pub func defaultMaxLiveTokens(): Int {
  return 5
}

/// The largest per-organisation cap the deployment may configure.
pub func maxLiveTokensCeiling(): Int {
  return 50
}

/// The per-organisation cap from `CLOUDAGENTS_HANDOFF_MAX_TOKENS_PER_ORG`: a whole number from
/// 1 to the ceiling. Unset, blank, malformed, zero, negative or too large all give the default,
/// never a larger cap than the ceiling.
pub func maxLiveTokensFrom(setting: in String): Int {
  val raw = setting.trim()
  if raw.length == 0 or raw.length > 3 {
    return defaultMaxLiveTokens()
  }
  var n = 0
  var i = 0
  while i < raw.length {
    val c = raw.codeUnitAt(i)
    if c < 48 or c > 57 {
      return defaultMaxLiveTokens()
    }
    n = n * 10 + (c - 48)
    i = i + 1
  }
  if n < 1 or n > maxLiveTokensCeiling() {
    return defaultMaxLiveTokens()
  }
  return n
}

/// The most sessions one token may create in a rolling 24 hours when the deployment sets no limit.
pub func defaultMaxSessionsPerDay(): Int {
  return 100
}

/// The largest per-token daily session cap the deployment may configure.
pub func maxSessionsPerDayCeiling(): Int {
  return 1000
}

/// The per-token cap from `CLOUDAGENTS_HANDOFF_MAX_SESSIONS_PER_TOKEN_PER_DAY`: a whole number from
/// 1 to the ceiling. Unset, blank, malformed, zero, negative or too large all give the default,
/// never a larger cap than the ceiling.
pub func maxSessionsPerDayFrom(setting: in String): Int {
  val raw = setting.trim()
  if raw.length == 0 or raw.length > 4 {
    return defaultMaxSessionsPerDay()
  }
  var n = 0
  var i = 0
  while i < raw.length {
    val c = raw.codeUnitAt(i)
    if c < 48 or c > 57 {
      return defaultMaxSessionsPerDay()
    }
    n = n * 10 + (c - 48)
    i = i + 1
  }
  if n < 1 or n > maxSessionsPerDayCeiling() {
    return defaultMaxSessionsPerDay()
  }
  return n
}

/// Whether a token that has created `created` sessions in the last 24 hours may create another.
pub func sessionCapReached(created: in Int, cap: in Int): Bool {
  return created >= cap
}

/// The `created_by` label of a token the operator minted (`CloudAgents.SecurityEvents.actorLabel`).
/// It names no person, so the minter checks (still an owner or admin, user-scope freeze) do not
/// apply to it: the operator is not a member of any organisation.
pub val operatorMinter: String = "operator"

/// The user a token's minter is for the per-request checks: "" when no person minted it (the
/// operator), otherwise the `created_by` label, which is the minter's user id.
pub func minterUserId(createdBy: in String): String {
  if createdBy == operatorMinter {
    return ""
  }
  return createdBy
}

/// The message for a label that is not 1 to `maxLabelLen` printable characters, or "" when it is fine.
pub func labelProblem(label: in String): String {
  val l = label.trim()
  if l.length == 0 or l.length > maxLabelLen {
    return "label must be 1 to " + toString(maxLabelLen) + " characters"
  }
  if CloudAgents.Text.containsControlChar(l) {
    return "label must not contain control characters"
  }
  return ""
}

// ─── The identity a token's sessions belong to ───────────────────────────────
/// The synthetic owner of every session the token `tokenId` creates. It is not a user: it has
/// no vault, no personal tenant and no membership, and it exists only as the owner column of
/// the sessions that token started.
pub func userIdFor(tokenId: in String): String {
  return "handoff:" + tokenId
}

/// Whether `userId` is a hand-off token's synthetic owner.
pub func isHandoffUserId(userId: in String): Bool {
  return userId.startsWith("handoff:") and userId.length > 8
}

/// The hand-off token id inside a synthetic owner `handoff:<id>`, or "" for any other user id.
pub func tokenIdOfUserId(userId: in String): String {
  if not isHandoffUserId(userId) {
    return ""
  }
  return userId.substring(8, userId.length.toInt() - 8)
}

// ─── The branch ──────────────────────────────────────────────────────────────
func isDigit(c: in Int): Bool {
  return c >= 48 and c <= 57
}

func isLetter(c: in Int): Bool {
  return (c >= 65 and c <= 90) or (c >= 97 and c <= 122)
}

func isLowerAlnum(c: in Int): Bool {
  return isDigit(c) or (c >= 97 and c <= 122)
}

func allMatch(s: in String, kind: in Int): Bool {
  // kind 1: digits; 2: letters or digits; 3: lower-case letters, digits or '-'
  var i = 0
  while i < s.length {
    val c = s.codeUnitAt(i)
    if kind == 1 and not isDigit(c) {
      return false
    }
    if kind == 2 and not (isLetter(c) or isDigit(c)) {
      return false
    }
    if kind == 3 and not (isLowerAlnum(c) or c == 45) {
      return false
    }
    i = i + 1
  }
  return true
}

/// Why `branch` is not a hand-off branch, or "" when it is. The shape is
/// `rf/<ticket-key>-<slug>`: the ticket key is a project key (a letter, then letters and digits,
/// at most 16 characters), a hyphen and a ticket number (digits, at most 9), and the slug is
/// lower-case letters and digits in hyphen-separated words (1 to 60 characters, no leading,
/// trailing or doubled hyphen). So `rf/PROJ-123-add-login` is a hand-off branch and `main`,
/// `rf/x`, `rf/PROJ-123` and `rf/PROJ-123-Add_Login` are not.
pub func branchProblem(branch: in String): String {
  val shape = "branch must look like rf/<ticket-key>-<slug>, for example rf/PROJ-123-add-login"
  if not branch.startsWith("rf/") {
    return shape
  }
  val rest = branch.substring(3, branch.length.toInt() - 3)
  val d1 = rest.indexOf("-")
  if d1 < 1 or d1 > 16 {
    return shape
  }
  val key = rest.substring(0, d1)
  if not isLetter(key.codeUnitAt(0)) or not allMatch(key, 2) {
    return shape
  }
  val afterKey = rest.substring(d1 + 1, rest.length.toInt() - d1 - 1)
  val d2 = afterKey.indexOf("-")
  if d2 < 1 or d2 > 9 {
    return shape
  }
  if not allMatch(afterKey.substring(0, d2), 1) {
    return shape
  }
  val slug = afterKey.substring(d2 + 1, afterKey.length.toInt() - d2 - 1)
  if slug.length < 1 or slug.length > 60 {
    return shape
  }
  if not allMatch(slug, 3) or slug.startsWith("-") or slug.endsWith("-") or slug.contains("--") {
    return shape
  }
  return ""
}

// ─── The routes ──────────────────────────────────────────────────────────────
/// The routes a hand-off token may call, and nothing else.
pub enum HandoffRoute {
  case HtNone
  case HtCreateSession
  case HtSendMessage
  case HtGetSession
  case HtEvents
  case HtCredentialGrants
  case HtLedger
  case HtLedgerEntry
  case HtHandoffSummary
}

/// A request classified against the allowlist; `sessionId` is the `{id}` path segment ("" for
/// `HtNone` and `HtCreateSession`).
pub record HandoffRouteMatch {
  pub route: HandoffRoute
  pub sessionId: String
}

pub func routeName(r: in HandoffRoute): String {
  return match r {
    case HtNone -> "none"
    case HtCreateSession -> "create_session"
    case HtSendMessage -> "send_message"
    case HtGetSession -> "get_session"
    case HtEvents -> "events"
    case HtCredentialGrants -> "credential_grants"
    case HtLedger -> "ledger"
    case HtLedgerEntry -> "ledger_entry"
    case HtHandoffSummary -> "handoff_summary"
  }
}

/// A path segment that can be a session or ledger-entry id: 1 to 64 letters, digits, hyphens
/// or underscores. Anything else (an empty segment, `..`, a dot, an escape, a slash) is not an
/// id, so it can never reach a handler through this allowlist.
pub func isIdSegment(s: in String): Bool {
  if s.length < 1 or s.length > 64 {
    return false
  }
  var i = 0
  while i < s.length {
    val c = s.codeUnitAt(i)
    if not (isLetter(c) or isDigit(c) or c == 45 or c == 95) {
      return false
    }
    i = i + 1
  }
  return true
}

func noMatch(): HandoffRouteMatch {
  return HandoffRouteMatch(route = HtNone, sessionId = "")
}

/// Classify `method` and `path` (the path alone, no query string) against the allowlist:
///
///   POST /api/sessions
///   POST /api/sessions/{id}/messages
///   GET  /api/sessions/{id}
///   GET  /api/sessions/{id}/events
///   GET  /api/sessions/{id}/credential-grants
///   GET  /api/sessions/{id}/handoff-summary
///   GET  /api/sessions/{id}/ledger
///   GET  /api/sessions/{id}/ledger/entries/{eid}
///
/// Matching is exact and case-sensitive: a trailing slash, an extra segment, another method or
/// another spelling is `HtNone`.
pub func classifyRoute(method: in String, path: in String): HandoffRouteMatch {
  if method == "POST" and path == "/api/sessions" {
    return HandoffRouteMatch(route = HtCreateSession, sessionId = "")
  }
  val prefix = "/api/sessions/"
  if not path.startsWith(prefix) {
    return noMatch()
  }
  val rest = path.substring(prefix.length.toInt(), path.length.toInt() - prefix.length.toInt())
  val slash = rest.indexOf("/")
  if slash < 0 {
    if method == "GET" and isIdSegment(rest) {
      return HandoffRouteMatch(route = HtGetSession, sessionId = rest)
    }
    return noMatch()
  }
  val sid = rest.substring(0, slash)
  if not isIdSegment(sid) {
    return noMatch()
  }
  val action = rest.substring(slash + 1, rest.length.toInt() - slash - 1)
  if method == "POST" and action == "messages" {
    return HandoffRouteMatch(route = HtSendMessage, sessionId = sid)
  }
  if method == "GET" {
    if action == "events" {
      return HandoffRouteMatch(route = HtEvents, sessionId = sid)
    }
    if action == "credential-grants" {
      return HandoffRouteMatch(route = HtCredentialGrants, sessionId = sid)
    }
    if action == "handoff-summary" {
      return HandoffRouteMatch(route = HtHandoffSummary, sessionId = sid)
    }
    if action == "ledger" {
      return HandoffRouteMatch(route = HtLedger, sessionId = sid)
    }
    val entries = "ledger/entries/"
    if action.startsWith(entries) {
      val eid = action.substring(entries.length.toInt(), action.length.toInt() - entries.length.toInt())
      if isIdSegment(eid) {
        return HandoffRouteMatch(route = HtLedgerEntry, sessionId = sid)
      }
    }
  }
  return noMatch()
}

/// Whether `r` is one of the allowed routes (anything but `HtNone`).
pub func isAllowedRoute(r: in HandoffRoute): Bool {
  return match r {
    case HtNone -> false
    case _ -> true
  }
}

/// Whether the route creates a session (the one the per-token daily cap counts).
pub func isCreateRoute(r: in HandoffRoute): Bool {
  return match r {
    case HtCreateSession -> true
    case _ -> false
  }
}

/// Whether the route sends a message to a session (the one that starts a run).
pub func isSendRoute(r: in HandoffRoute): Bool {
  return match r {
    case HtSendMessage -> true
    case _ -> false
  }
}

/// Whether the route starts work (a new session or a new run), so a frozen scope refuses it.
pub func startsWork(r: in HandoffRoute): Bool {
  return match r {
    case HtCreateSession -> true
    case HtSendMessage -> true
    case _ -> false
  }
}
