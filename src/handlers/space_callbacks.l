//! CloudAgents.SpaceCallbacks — the agent side of feature spaces: the three
//! `space_*` shim tools forward to `POST /api/sessions/{id}/callbacks/space/{op}`
//! (`get-context`, `propose`, `check-decisions`).
//!
//! Security model (the points a reviewer should check):
//! - Authentication is the session's callback bearer token, exactly like the
//!   ledger callbacks (`CloudAgents.LedgerHandlers.authorizeContainer`): 404 for
//!   an unknown session, 401 for a missing or wrong token. AuthMiddleware exempts
//!   `/callbacks/` paths, so this check is the only gate.
//! - The agent acts as its SESSION, never as a user it names. The principal for
//!   every store call is the session's route scope (`sessionRouteScope`): the
//!   session's tenant and its OWNER. The owner attached or created the session,
//!   so is a member of its space; the store's SQL membership test then runs
//!   against that owner. If the owner has since been removed from the space, the
//!   space no longer resolves (`spaceOfSession` is membership-gated) and every
//!   op answers ok=false "session is not in a space", the same words as for a
//!   session that never was in one: nothing is written and nothing leaks.
//! - `space_propose` additionally needs the owner to be able to contribute
//!   (`mayContribute`), so an owner demoted to viewer can read but not raise.
//! - A proposal's `raisedBySession` is the token's session id, never anything in
//!   the request body; `raisedByUser` is left empty (an agent is not a user, and
//!   the decide path already falls back to the decider when it is empty). Extra
//!   fields in the body (raisedBy*, status, decision, ...) are ignored.
//! - Agents propose and agree options; they NEVER decide. There is no approve,
//!   decide or withdraw op: any other op is 404 (`isSpaceOp`).
//!
//! Every authenticated call answers 200 with a `LedgerToolEnvelope`
//! `{ok, error, reply}`: the shim's transport drops non-2xx bodies, so domain
//! errors are in-band. `reply` is JSON text. Proposal lists omit `proposedBody`
//! (the approved plan and contract carry the decided text) to keep replies small.
//!
//! Deliberately no async anywhere in this package so @test_module suites can
//! import and invoke the handler directly.
package CloudAgents.SpaceCallbacks

import Std.Core
import Std.Json
import Std.Parse
import Web
import CloudAgents.Auth
import CloudAgents.Db
import CloudAgents.Pg
import CloudAgents.SessionStore
import CloudAgents.Streaming
import CloudAgents.LedgerHandlers
import CloudAgents.Ledger.Schema
import CloudAgents.PgStore.Spaces
import CloudAgents.Spaces.Model

val maxDetailLen = 20000
val maxRecommendationLen = 5000
val maxProposedBodyLen = 100000
val maxOptions = 20
val maxOptionLen = 1000

/// How many proposals / contract versions a reply carries (the newest ones).
val listCap = 20

val notInSpace = "session is not in a space"

/// The space operations the shim can invoke, by URL segment. Deliberately only
/// these three: no approve, decide or withdraw.
pub func isSpaceOp(op: in String): Bool {
  return op == "get-context" or op == "propose" or op == "check-decisions"
}

func okEnvelope(json: in String): LedgerToolEnvelope {
  return LedgerToolEnvelope(ok = "true", error = "", reply = json)
}

func errEnvelope(message: in String): LedgerToolEnvelope {
  return LedgerToolEnvelope(ok = "false", error = message, reply = "")
}

func str(s: in String): String {
  return "\"" + CloudAgents.Streaming.jsonEscape(s) + "\""
}

func storeFailure(what: in String, e: in CloudAgents.Db.DbError): String {
  println("ERROR: space callback " + what + ": " + CloudAgents.Db.dbErrorMessage(e))
  return "the space store is unavailable; retry " + what + " later"
}

// ── Resolving the calling session ────────────────────────────────────────────
/// The calling session's place in its space.
record Resolved {
  sc: CloudAgents.Pg.TenantScope
  spaceId: String
  area: String
  role: String
}

/// The session's space, area and its owner's role, under the session's route
/// scope. Err carries the in-band message. A session whose owner is no longer a
/// member of its space is "not in a space" (membership is checked in SQL).
func resolve(sessionId: in String): Result[Resolved, String] {
  val sc = match CloudAgents.SessionStore.sessionRouteScope(sessionId) {
    case Ok(Some(v)) -> v
    case Ok(None) -> return Err(error = "session not found")
    case Err(e) -> return Err(error = storeFailure("the call", e))
  }
  val spaceId = match CloudAgents.PgStore.Spaces.spaceOfSession(sessionId, sc) {
    case Ok(Some(v)) -> v
    case Ok(None) -> return Err(error = notInSpace)
    case Err(e) -> return Err(error = storeFailure("the call", e))
  }
  val role = match CloudAgents.PgStore.Spaces.memberRole(spaceId, sc) {
    case Ok(Some(v)) -> v
    case Ok(None) -> return Err(error = notInSpace)
    case Err(e) -> return Err(error = storeFailure("the call", e))
  }
  val rows = match CloudAgents.PgStore.Spaces.listSpaceSessions(spaceId, sc) {
    case Ok(v) -> v
    case Err(e) -> return Err(error = storeFailure("the call", e))
  }
  var area = ""
  for r in rows {
    if r.sessionId == sessionId {
      area = r.area
    }
  }
  return Ok(value = Resolved(sc = sc, spaceId = spaceId, area = area, role = role))
}

// ── Reply building ───────────────────────────────────────────────────────────
func withoutBody(p: in CloudAgents.Spaces.Model.Proposal): CloudAgents.Spaces.Model.Proposal {
  return CloudAgents.Spaces.Model.Proposal(
    id = p.id,
    spaceId = p.spaceId,
    kind = p.kind,
    status = p.status,
    title = p.title,
    detail = p.detail,
    optionsJson = p.optionsJson,
    recommendation = p.recommendation,
    proposedBody = "",
    raisedBySession = p.raisedBySession,
    raisedByUser = p.raisedByUser,
    decision = p.decision,
    decidedBy = p.decidedBy,
    reason = p.reason,
    createdAt = p.createdAt,
    decidedAt = p.decidedAt
  )
}

func joinParts(parts: in slice[String]): String {
  var acc = ""
  var i = 0
  while i < parts.length.toInt() {
    if i > 0 {
      acc = acc + ","
    }
    acc = acc + parts[i]
    i = i + 1
  }
  return acc
}

/// The newest `listCap` of the proposals with `status`, oldest first, bodies omitted.
func proposalJsonList(ps: in slice[CloudAgents.Spaces.Model.Proposal], status: in String): slice[String] {
  var matching: slice[String] = []
  for p in ps {
    if p.status == status {
      matching = matching.append(withoutBody(p).toJson())
    }
  }
  return lastParts(matching)
}

func lastParts(parts: in slice[String]): slice[String] {
  val n = parts.length.toInt()
  var start = 0
  if n > listCap {
    start = n - listCap
  }
  var kept: slice[String] = []
  var i = start
  while i < n {
    kept = kept.append(parts[i])
    i = i + 1
  }
  return kept
}

func versionNumber(s: in String): Long {
  return match tryParseLong(s) {
    case Ok(v) -> v
    case Err(_) -> 0.toLong()
  }
}

func versionText(c: in Option[CloudAgents.Spaces.Model.ContractVersion]): String {
  return match c {
    case Some(v) -> v.version
    case _ -> "0"
  }
}

// ── get-context ──────────────────────────────────────────────────────────────
func getContext(sessionId: in String): Result[String, String] {
  val r = resolve(sessionId)?
  val plan = match CloudAgents.PgStore.Spaces.latestApprovedPlan(r.spaceId, r.sc) {
    case Ok(v) -> v
    case Err(e) -> return Err(error = storeFailure("space_get_context", e))
  }
  val contract = match CloudAgents.PgStore.Spaces.currentContract(r.spaceId, r.sc) {
    case Ok(v) -> v
    case Err(e) -> return Err(error = storeFailure("space_get_context", e))
  }
  val proposals = match CloudAgents.PgStore.Spaces.listProposals(r.spaceId, "", r.sc) {
    case Ok(v) -> v
    case Err(e) -> return Err(error = storeFailure("space_get_context", e))
  }
  val planJson = match plan {
    case Some(p) -> p.toJson()
    case _ -> "null"
  }
  val contractJson = match contract {
    case Some(c) -> c.toJson()
    case _ -> "null"
  }
  val openList = joinParts(proposalJsonList(proposals, "open"))
  val decidedList = joinParts(proposalJsonList(proposals, "decided"))
  return Ok(
    value = "{\"spaceId\":" + str(r.spaceId) + ",\"area\":" + str(r.area) + ",\"plan\":" + planJson +
      ",\"contractVersion\":" + str(versionText(contract)) + ",\"contract\":" + contractJson +
      ",\"openProposals\":[" + openList + "],\"recentDecisions\":[" + decidedList + "]}"
  )
}

// ── Argument decoding ────────────────────────────────────────────────────────
val kindObject = 1

val kindArray = 2

val kindString = 3

val kindNumber = 4

val kindNull = 7

func safeGetString(el: in JsonElement): String {
  return try {
    Std.Json.getString(el)
  } catch Bug as b {
    ""
  }
}

func parseRoot(json: in String): Result[JsonDoc, String] {
  var body = json.trim()
  if body.length.toInt() == 0 or body == "null" {
    body = "{}"
  }
  val doc = match Std.Json.tryParseJson(body) {
    case Ok(d) -> d
    case Err(_) -> return Err(error = "arguments are not valid JSON")
  }
  if Std.Json.valueKind(Std.Json.rootElement(doc)) != kindObject {
    Std.Json.disposeJson(doc)
    return Err(error = "arguments must be a JSON object")
  }
  return Ok(value = doc)
}

/// A string field: absent or null -> "", a string -> itself, anything else an error.
func strArg(root: in JsonElement, key: in String, maxLen: in Int): Result[String, String] {
  match Std.Json.tryGetProperty(root, key) {
    case None -> return Ok(value = "")
    case Some(el) -> {
      val k = Std.Json.valueKind(el)
      if k == kindNull {
        return Ok(value = "")
      }
      if k != kindString {
        return Err(error = "'" + key + "' must be a string")
      }
      val s = safeGetString(el)
      if s.length.toInt() > maxLen {
        return Err(error = key + " must be at most " + toString(maxLen) + " characters")
      }
      return Ok(value = s)
    }
  }
}

/// `optionsConsidered`: absent -> [], an array of strings (or one string).
func optionsArg(root: in JsonElement): Result[slice[String], String] {
  var acc: slice[String] = []
  match Std.Json.tryGetProperty(root, "optionsConsidered") {
    case None -> return Ok(value = acc)
    case Some(el) -> {
      val k = Std.Json.valueKind(el)
      if k == kindNull {
        return Ok(value = acc)
      }
      if k == kindString {
        val s = safeGetString(el)
        if s.length.toInt() > maxOptionLen {
          return Err(error = "an entry of optionsConsidered must be at most " + toString(maxOptionLen) + " characters")
        }
        if s.trim().length.toInt() > 0 {
          acc = acc.append(s)
        }
        return Ok(value = acc)
      }
      if k != kindArray {
        return Err(error = "'optionsConsidered' must be an array of strings")
      }
      var cur = Std.Json.enumerateArray(el)
      var n = 0
      while Std.Json.arrayMoveNext(cur) {
        val item = Std.Json.arrayCurrent(cur)
        if Std.Json.valueKind(item) != kindString {
          return Err(error = "'optionsConsidered' must be an array of strings")
        }
        n = n + 1
        if n > maxOptions {
          return Err(error = "optionsConsidered has too many entries (max " + toString(maxOptions) + ")")
        }
        val s = safeGetString(item)
        if s.length.toInt() > maxOptionLen {
          return Err(error = "an entry of optionsConsidered must be at most " + toString(maxOptionLen) + " characters")
        }
        acc = acc.append(s)
      }
      return Ok(value = acc)
    }
  }
}

/// A non-negative integer given as a JSON number or a numeric string. Absent
/// or null -> 0 (everything). Anything else (text, negative, fraction, array)
/// is an error naming the field.
func versionArg(root: in JsonElement, key: in String): Result[Long, String] {
  match Std.Json.tryGetProperty(root, key) {
    case None -> return Ok(value = 0.toLong())
    case Some(el) -> {
      val k = Std.Json.valueKind(el)
      if k == kindNull {
        return Ok(value = 0.toLong())
      }
      var text = ""
      if k == kindNumber {
        text = Std.Json.getRawText(el)
      } else if k == kindString {
        text = safeGetString(el).trim()
      } else {
        return Err(error = "'" + key + "' must be a non-negative integer")
      }
      match tryParseLong(text) {
        case Ok(v) -> {
          if v < 0.toLong() {
            return Err(error = "'" + key + "' must be a non-negative integer")
          }
          return Ok(value = v)
        }
        case Err(_) -> return Err(error = "'" + key + "' must be a non-negative integer")
      }
    }
  }
}

// ── propose ──────────────────────────────────────────────────────────────────
func propose(sessionId: in String, body: in String): Result[String, String] {
  val doc = parseRoot(body)?
  defer {
    Std.Json.disposeJson(doc)
  }
  val root = Std.Json.rootElement(doc)
  val kind = strArg(root, "kind", 100)?
  val title = strArg(root, "title", 100000)?
  val detail = strArg(root, "detail", maxDetailLen)?
  val recommendation = strArg(root, "recommendation", maxRecommendationLen)?
  val proposedBody = strArg(root, "proposedBody", maxProposedBodyLen)?
  val options = optionsArg(root)?
  match CloudAgents.Spaces.Model.validateProposal(kind, title, proposedBody) {
    case Some(msg) -> return Err(error = msg)
    case _ -> ()
  }
  val r = resolve(sessionId)?
  if not CloudAgents.Spaces.Model.mayContribute(r.role) {
    return Err(error = "this session's owner can only read this space, so the session cannot propose; ask a space owner to change their role")
  }
  val proposal = CloudAgents.Spaces.Model.Proposal(
    id = "",
    spaceId = r.spaceId,
    kind = kind,
    status = "open",
    title = title,
    detail = detail,
    optionsJson = CloudAgents.Ledger.Schema.encodeStringList(options),
    recommendation = recommendation,
    proposedBody = proposedBody,
    raisedBySession = sessionId,
    raisedByUser = "",
    decision = "",
    decidedBy = "",
    reason = "",
    createdAt = "",
    decidedAt = ""
  )
  match CloudAgents.PgStore.Spaces.raiseProposal(proposal, r.sc) {
    case Ok(p) -> return Ok(value = withoutBody(p).toJson())
    case Err(e) -> return Err(error = storeFailure("space_propose", e))
  }
}

// ── check-decisions ──────────────────────────────────────────────────────────
func contractCreatedAt(cs: in slice[CloudAgents.Spaces.Model.ContractVersion], version: in Long): Option[Long] {
  for c in cs {
    if versionNumber(c.version) == version {
      return Some(value = versionNumber(c.createdAt))
    }
  }
  return None
}

/// The contract version a proposal produced, or 0 when it produced none.
func producedVersion(cs: in slice[CloudAgents.Spaces.Model.ContractVersion], proposalId: in String): Long {
  for c in cs {
    if c.proposalId == proposalId {
      return versionNumber(c.version)
    }
  }
  return 0.toLong()
}

func checkDecisions(sessionId: in String, body: in String): Result[String, String] {
  val doc = parseRoot(body)?
  defer {
    Std.Json.disposeJson(doc)
  }
  val since = versionArg(Std.Json.rootElement(doc), "sinceVersion")?
  val r = resolve(sessionId)?
  val contracts = match CloudAgents.PgStore.Spaces.listContracts(r.spaceId, r.sc) {
    case Ok(v) -> v
    case Err(e) -> return Err(error = storeFailure("space_check_decisions", e))
  }
  val proposals = match CloudAgents.PgStore.Spaces.listProposals(r.spaceId, "decided", r.sc) {
    case Ok(v) -> v
    case Err(e) -> return Err(error = storeFailure("space_check_decisions", e))
  }
  var latest = 0.toLong()
  for c in contracts {
    if versionNumber(c.version) > latest {
      latest = versionNumber(c.version)
    }
  }
  // "After that point": contract versions newer than `since`, and decisions made
  // at or after the moment version `since` was created, leaving out those that
  // produced a version at or below `since` (already seen). `since` = 0 is the
  // start; a `since` beyond the newest version has nothing after it.
  var threshold = 0.toLong()
  var anything = true
  if since > 0.toLong() {
    match contractCreatedAt(contracts, since) {
      case Some(t) -> {
        threshold = t
      }
      case _ -> {
        anything = false
      }
    }
  }
  var newContracts: slice[String] = []
  var newDecisions: slice[String] = []
  if anything {
    for c in contracts {
      if versionNumber(c.version) > since {
        newContracts = newContracts.append(c.toJson())
      }
    }
    for p in proposals {
      val produced = producedVersion(contracts, p.id)
      val seen = produced > 0.toLong() and produced <= since
      if not seen and versionNumber(p.decidedAt) >= threshold {
        newDecisions = newDecisions.append(withoutBody(p).toJson())
      }
    }
  }
  val truncated = newContracts.length.toInt() > listCap or newDecisions.length.toInt() > listCap
  return Ok(
    value = "{\"sinceVersion\":" + str(toString(since)) + ",\"contractVersion\":" + str(toString(latest)) +
      ",\"contracts\":[" + joinParts(lastParts(newContracts)) + "],\"decisions\":[" + joinParts(lastParts(newDecisions)) +
      "],\"truncated\":" + str(if truncated { "true" } else { "false" }) + "}"
  )
}

// ── Entry point ──────────────────────────────────────────────────────────────
func dispatch(sessionId: in String, op: in String, body: in String): Result[String, String] {
  if op == "get-context" {
    return getContext(sessionId)
  }
  if op == "propose" {
    return propose(sessionId, body)
  }
  return checkDecisions(sessionId, body)
}

/// POST /api/sessions/{id}/callbacks/space/{op} — container-originated.
pub func spaceCallbackHandler(
  id: in String, op: in String, authHeaderValue: in String, body: in String
): Result[LedgerToolEnvelope, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("Session id is required"))
  }
  CloudAgents.LedgerHandlers.authorizeContainer(id, authHeaderValue)?
  if not isSpaceOp(op) {
    return Err(Web.notFound("unknown space operation"))
  }
  // The try is the extern-boundary guard: an unexpected panic below must
  // become an in-band error for the agent, never a torn-down request.
  val result = try {
    dispatch(id, op, body)
  } catch Bug as b {
    println("WARNING: space " + op + " failed: " + b.message)
    Err(error = "the space could not process this " + op + " call")
  }
  return match result {
    case Ok(json) -> Ok(okEnvelope(json))
    case Err(msg) -> Ok(errEnvelope(msg))
  }
}
