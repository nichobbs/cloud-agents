//! HTTP handlers for container profiles: a per-container policy object naming
//! which harness runs, what network access the runner container gets, and which
//! of the user's credentials are injected (least privilege). Storage lives in
//! CloudAgents.Repository; ownership is scoped by CloudAgents.Auth.currentUserId()
//! (single operator identity in the static-token phase, per-user once GitHub
//! OAuth lands).
package CloudAgents.Profiles

import Std.Core
import Std.Json
import Web
import CloudAgents.Auth
import CloudAgents.Audit
import CloudAgents.SecurityEvents
import CloudAgents.Harnesses
import CloudAgents.Repository
import CloudAgents.Detect
import CloudAgents.Db
import CloudAgents.RunnerEnv

val maxProfileNameLen = 200
// A setup script reaches the container as one base64 environment variable,
// and Linux caps a single one at 128 KiB (MAX_ARG_STRLEN). The length here is
// in UTF-16 code units, each at most 3 UTF-8 bytes (a surrogate pair is 2
// units for 4 bytes), so 24576 units is at most 73728 bytes, 98304 once
// base64-encoded: under the cap whatever the script contains.
val maxSetupScriptLen = 24576
val maxDelegateAllowLen = 2000
// The harnesses delegate-task can run workers on (docker/delegate-task.sh's
// HARNESSES). Not CloudAgents.Harnesses: antigravity is a session harness
// but not a worker.
val delegateWorkerHarnesses: slice[String] = ["opencode", "claude", "codex", "gemini"]

// The stable MCP tool names the in-container shim can register (see
// shim/src/main.l — an entirely separate Lyric project with its own
// lyric.toml/build, so there is no dependency edge to share this list
// through code; it is kept in sync by hand). This is exactly the set
// profile_tools.tool_name may be drawn from in 'selected' mode
// (docs/phase7-autonomy.md §7).
//
// 27 tools (#621: this count has no automated safeguard against drifting
// from the shim's own registrations — a future change adding/renaming/
// removing a shim tool without updating this list would silently accept a
// dead name or reject a live one). If this count changes, also update
// shim/src/main.l's addTool block comment and shim/tests/config_tests.l's
// allShimToolNames. schedule_job/list_jobs/update_job/cancel_job are the
// phase-8 scheduled-jobs tools (docs/phase8-scheduling.md); the eight
// ledger_* tools are the session ledger's (docs/session-ledger.md), which
// retired add_followup_task and add_todo/update_todo/list_todos. The three
// space_* tools are the feature space's (src/handlers/space_callbacks.l): agents read
// the plan and contract and propose changes; they never decide.
val validShimToolNames: slice[String] = ["request_permission", "ask_user", "report_progress", "request_secret", "report_artifact", "remember", "recall", "forget", "add_task", "list_tasks", "complete_task", "notify", "schedule_job", "list_jobs", "update_job", "cancel_job", "ledger_get_state", "ledger_register_items", "ledger_set_item_status", "ledger_record_decision", "ledger_record_deviation", "ledger_ask", "ledger_note", "ledger_check_feedback", "space_get_context", "space_propose", "space_check_decisions"]

@generate(Json)
pub record SaveProfileRequest {
  pub name: String
  pub harness: String
  pub networkPolicy: String
  pub credentialMode: String
  pub credentials: slice[String]
  pub skillIds: slice[String]
  pub subagentIds: slice[String]
  pub mcpServerIds: slice[String]
  pub toolMode: String
  pub tools: slice[String]
  pub setupScript: String
  pub delegateAllow: String
}

/// The index of the last occurrence of a single-character `target` in `s`,
/// or -1. Small local helper (CloudAgents.Text has no reverse search) —
/// only ever called on a string already confirmed to parse as valid JSON,
/// where the last '}' is always that document's own outermost closing
/// brace (see patchMissingToolFields' doc comment).
func lastIndexOfChar(s: in String, target: in String): Int {
  var i = s.length - 1
  while i >= 0 {
    if s.substring(i, 1) == target {
      return i
    }
    i = i - 1
  }
  return -1
}

/// `@generate(Json)`'s derived `fromJson` requires every field present in
/// the body — there is no per-field "optional, defaults to X when absent"
/// support (confirmed: a body missing `toolMode` or `tools` fails decode
/// with "missing field '<name>'" before SaveProfileRequest.fromJson ever
/// returns, so validateSaveProfile's own "" == default tolerance
/// (isValidToolMode, normalizedToolMode) never even runs). Since `toolMode`/
/// `tools` are NEW fields on an existing request shape (#614), a
/// not-yet-updated frontend's save-profile request omits them entirely —
/// every such request would 400 at the decode boundary the moment this
/// ships, regardless of the validation layer's own tolerance.
///
/// Patches the two fields' JSON-default values ("" / []) into the raw body
/// BEFORE decoding, but only for whichever of the two keys is actually
/// absent (a body that already sends them is passed through byte-identical).
/// `setupScript` (docs/tool-installs.md) was added the same way later and is
/// patched the same way, defaulting to "" (no script).
/// Uses Std.Json's real parser to detect absence (not a blind string
/// search, which could false-positive on a nested object/array that
/// happens to contain the substring `"toolMode"` as a value) and splices
/// the additions in right before the body's own closing '}' — safe because
/// a string that already parsed successfully as one JSON object always has
/// its own outermost closing brace as the last '}' character in the text
/// (no valid JSON document has any unescaped '}' after the true end of its
/// root object, whitespace aside).
pub func patchMissingToolFields(body: in String): String {
  val doc = match Std.Json.tryParseJson(body) { case Ok(d) -> d; case Err(_) -> return body }
  defer {
    Std.Json.disposeJson(doc)
  }
  val root = Std.Json.rootElement(doc)
  var toAdd = ""
  match Std.Json.tryGetProperty(root, "toolMode") {
    case None -> {
      toAdd = toAdd + ",\"toolMode\":\"\""
    }
    case Some(_) -> ()
  }
  match Std.Json.tryGetProperty(root, "tools") {
    case None -> {
      toAdd = toAdd + ",\"tools\":[]"
    }
    case Some(_) -> ()
  }
  match Std.Json.tryGetProperty(root, "setupScript") {
    case None -> {
      toAdd = toAdd + ",\"setupScript\":\"\""
    }
    case Some(_) -> ()
  }
  match Std.Json.tryGetProperty(root, "delegateAllow") {
    case None -> {
      toAdd = toAdd + ",\"delegateAllow\":\"\""
    }
    case Some(_) -> ()
  }
  if toAdd.length == 0 {
    return body
  }
  val closeIdx = lastIndexOfChar(body, "}")
  if closeIdx < 0 {
    return body
  }
  return body.substring(0, closeIdx) + toAdd + body.substring(closeIdx, body.length - closeIdx)
}

func dbError(e: in CloudAgents.Db.DbError): Web.ApiError {
  return Web.internalError(CloudAgents.Db.dbErrorMessage(e))
}

/// Whether a DbError is the profiles table's `UNIQUE(user_id, name)`
/// constraint firing at INSERT/UPDATE time. The name-uniqueness pre-check in
/// addProfileHandler/updateProfileHandler (#236) is not atomic with the
/// mutation that follows it — a concurrent create/rename using the same name
/// can slip between the two — so the constraint itself is the actual guarantee
/// (#245); this lets the mutation's own failure be turned into the same clean
/// 400 the pre-check produces in the non-racy case, instead of a raw
/// UNIQUE-constraint 500.
///
/// Postgres reports it as SQLSTATE 23505 naming the violated constraint, and
/// the profiles table's name constraint is the only one named
/// `profiles_tenant_id_user_id_name_key` (src/pg/schema.l). Matching the
/// constraint name, not just "duplicate key", keeps a duplicate credential
/// grant (`profile_credentials`' own unique constraint, written in the same
/// transaction) from being misreported as a profile-name collision (#558).
pub func isDuplicateNameError(e: in CloudAgents.Db.DbError): Bool {
  val msg = CloudAgents.Db.dbErrorMessage(e)
  return msg.contains("23505") and msg.contains("profiles_tenant_id_user_id_name_key")
}

/// Network policy vocabulary — see CloudAgents.Db profiles DDL.
pub func isValidNetworkPolicy(p: in String): Bool {
  return p == "full" or p == "none" or p == "restricted"
}

/// Credential-injection mode: all of the user's credentials, or only the named
/// grants.
pub func isValidCredentialMode(m: in String): Bool {
  return m == "all" or m == "selected"
}

/// Tool-enablement mode: every shim tool registered, or only the named tools
/// (docs/phase7-autonomy.md §7). Mirrors isValidCredentialMode, plus accepts
/// "" (see normalizedToolMode) — unlike credentialMode, toolMode is a NEW
/// field on an existing request shape: a not-yet-updated frontend never
/// sends it, so an absent/empty value must be accepted as the default
/// rather than rejected with a 400, or every profile save breaks the moment
/// this ships (#614). isValidProfileHarness already established this exact
/// "" == default precedent for the same reason.
pub func isValidToolMode(m: in String): Bool {
  return m == "" or m == "all" or m == "selected"
}

/// Normalizes an absent/empty toolMode to "all" before it's persisted or
/// used to decide which tools list to store — see isValidToolMode's doc
/// comment (#614). Anything else (already validated to "all"/"selected" by
/// this point) passes through unchanged.
func normalizedToolMode(m: in String): String {
  if m.length == 0 {
    return "all"
  }
  return m
}

/// Whether `name` is one of the stable MCP tool names the shim can
/// register — see validShimToolNames' doc comment above.
pub func isValidToolName(name: in String): Bool {
  var i = 0
  while i < validShimToolNames.length {
    if validShimToolNames[i] == name {
      return true
    }
    i = i + 1
  }
  return false
}

/// The stored form of the delegation allowlist: trimmed, with "none" spelled
/// "none:" (delegation off), the value delegate-task matches nothing against and
/// CloudAgents.RunPosture reads as "delegation limited to nothing".
pub func normalizedDelegateAllow(list: in String): String {
  val t = list.trim()
  return if t == "none" or t == "none:" then "none:" else t
}

/// A delegation allowlist: "" (no limit), "none" or "none:" alone (delegation
/// off), or comma-separated entries, each a
/// worker harness alone or HARNESS:GLOB where GLOB is letters, digits and
/// . _ - / * ?. Mirrors what docker/delegate-task.sh's `allowed` matches, so
/// a typo is rejected here instead of silently allowing nothing.
pub func isValidDelegateAllow(list: in String): Bool {
  if normalizedDelegateAllow(list) == "none:" {
    return true
  }
  if list.length > maxDelegateAllowLen {
    return false
  }
  var entry = ""
  var i = 0
  while i <= list.length {
    val atEnd = i == list.length
    val c = if atEnd then "," else list.substring(i, 1)
    if c == "," {
      val e = entry.trim()
      if e.length > 0 and not isValidDelegateEntry(e) {
        return false
      }
      entry = ""
    } else {
      entry = entry + c
    }
    i = i + 1
  }
  return true
}

func isValidDelegateEntry(e: in String): Bool {
  var colon = -1
  var i = 0
  while i < e.length {
    if e.substring(i, 1) == ":" and colon < 0 {
      colon = i
    }
    i = i + 1
  }
  val harness = if colon < 0 then e else e.substring(0, colon)
  var known = false
  var j = 0
  while j < delegateWorkerHarnesses.length {
    if delegateWorkerHarnesses[j] == harness {
      known = true
    }
    j = j + 1
  }
  if not known {
    return false
  }
  if colon < 0 {
    return true
  }
  val glob = e.substring(colon + 1, e.length - colon - 1)
  if glob.length == 0 {
    return false
  }
  var k = 0
  while k < glob.length {
    val c = glob.substring(k, 1)
    val ok = (c >= "a" and c <= "z") or (c >= "A" and c <= "Z") or (c >= "0" and c <= "9") or
      c == "." or c == "_" or c == "-" or c == "/" or c == "*" or c == "?"
    if not ok {
      return false
    }
    k = k + 1
  }
  return true
}

/// Harness the profile pins, or "" to let the session choose. Mirrors the
/// harnesses CloudAgents.Docker knows how to image.
pub func isValidProfileHarness(h: in String): Bool {
  return h == "" or CloudAgents.Harnesses.isSupportedHarness(h)
}

/// A credential grant name must be a valid environment-variable name (the same
/// charset AND max length the credential store enforces on the name it injects,
/// CloudAgents.Credentials.isValidCredentialName — a leading letter or
/// underscore, then letters/digits/underscores, ≤128 chars). Guards against
/// junk grants that could never match a storable credential (#237/#262).
pub func isValidGrantName(name: in String): Bool {
  if name.length == 0 or name.length > 128 {
    return false
  }
  var i = 0
  while i < name.length {
    val c = name.substring(i, 1)
    val isUpper = c >= "A" and c <= "Z"
    val isLower = c >= "a" and c <= "z"
    val isDigit = c >= "0" and c <= "9"
    val isUnderscore = c == "_"
    if i == 0 {
      if not (isUpper or isLower or isUnderscore) {
        return false
      }
    } else {
      if not (isUpper or isLower or isDigit or isUnderscore) {
        return false
      }
    }
    i = i + 1
  }
  return true
}

func validateSaveProfile(req: in SaveProfileRequest): Option[Web.ApiError] {
  if req.name.trim().length == 0 {
    return Some(value = Web.badRequest("name is required"))
  }
  if req.name.length > maxProfileNameLen {
    return Some(value = Web.badRequest("name is too long (max 200 characters)"))
  }
  if not isValidNetworkPolicy(req.networkPolicy) {
    return Some(value = Web.badRequest("networkPolicy must be one of: full, none, restricted"))
  }
  if not isValidCredentialMode(req.credentialMode) {
    return Some(value = Web.badRequest("credentialMode must be one of: all, selected"))
  }
  if not isValidProfileHarness(req.harness) {
    return Some(value = Web.badRequest("harness must be empty or one of: " + CloudAgents.Harnesses.harnessIdsText()))
  }
  if not isValidToolMode(req.toolMode) {
    return Some(value = Web.badRequest("toolMode must be one of: all, selected"))
  }
  if req.setupScript.length > maxSetupScriptLen {
    return Some(value = Web.badRequest("setupScript is too long (max 24576 characters)"))
  }
  if not isValidDelegateAllow(req.delegateAllow) {
    return Some(value = Web.badRequest("delegateAllow must be none, or comma-separated entries of opencode, claude, codex or gemini, optionally followed by :MODEL-GLOB (letters, digits, . _ - / * ?), at most 2000 characters"))
  }
  // In 'selected' mode, every granted name must be a valid env-var name, and
  // no name may repeat: profileCredentialStatements inserts one row per
  // credential into profile_credentials, whose own UNIQUE(profile_id,
  // credential_name) would otherwise catch a client-submitted duplicate at
  // the DB layer — and isDuplicateNameError can't safely be broadened to
  // treat that as a clean 400 without risking a real profile-name collision
  // going unreported the same way (#558), so it's better rejected here,
  // before the request ever reaches the database.
  if req.credentialMode == "selected" {
    var i = 0
    while i < req.credentials.length {
      if not isValidGrantName(req.credentials[i]) {
        return Some(value = Web.badRequest("credential grant names must be valid environment variable names"))
      }
      var j = 0
      while j < i {
        if req.credentials[j] == req.credentials[i] {
          return Some(value = Web.badRequest("credential grant names must not repeat"))
        }
        j = j + 1
      }
      i = i + 1
    }
  }
  // In 'selected' mode, every enabled tool must be one of the shim's known
  // tool names, and no name may repeat — mirrors the credential-grant
  // duplicate check above exactly (#615): profile_tools' own
  // UNIQUE(profile_id, tool_name) would otherwise just silently dedupe a
  // client-submitted duplicate via ON CONFLICT DO NOTHING, which is a
  // harmless but inconsistent outcome compared to how a duplicate
  // credential grant is rejected before it ever reaches the database.
  //
  // A 'selected' mode with an EMPTY tools list is rejected outright (#616):
  // CloudAgents.ToolPolicy.enabledToolsEnvValue's empty-list comma-join
  // produces "", and an empty/unset CLOUD_AGENTS_ENABLED_TOOLS means "no
  // restriction" to the shim — so 'selected' + zero tools would otherwise
  // silently collapse to the SAME outcome as 'all' mode, the opposite of
  // how credentialMode behaves ('selected' + zero credentials correctly
  // fails closed to zero credentials injected). Forcing an explicit "all"
  // choice here removes the ambiguity instead of surprising an operator who
  // deselected every tool expecting a locked-down profile.
  if req.toolMode == "selected" {
    if req.tools.length == 0 {
      return Some(
        value = Web.badRequest(
          "toolMode 'selected' requires at least one tool; use toolMode 'all' to enable every tool"
        )
      )
    }
    var ti = 0
    while ti < req.tools.length {
      if not isValidToolName(req.tools[ti]) {
        return Some(value = Web.badRequest("unknown tool name: " + req.tools[ti]))
      }
      var tj = 0
      while tj < ti {
        if req.tools[tj] == req.tools[ti] {
          return Some(value = Web.badRequest("tool names must not repeat"))
        }
        tj = tj + 1
      }
      ti = ti + 1
    }
  }
  return None
}

/// The credential grants to persist: only meaningful in 'selected' mode, so an
/// 'all'-mode profile always stores an empty set (avoids a stale list lingering
/// if the mode is later flipped without re-sending the names).
func grantsFor(req: in SaveProfileRequest): slice[String] {
  if req.credentialMode == "selected" {
    return req.credentials
  }
  val empty: slice[String] = []
  return empty
}

/// The tool grants to persist: only meaningful in 'selected' mode, so an
/// 'all'-mode profile always stores an empty set (avoids a stale list
/// lingering if the mode is later flipped without re-sending the names).
/// Mirrors grantsFor exactly (docs/phase7-autonomy.md §7). Compares against
/// the NORMALIZED toolMode (#614) so an absent/empty toolMode — which
/// normalizes to "all" — correctly stores no tools, exactly like an
/// explicit "all" does.
func toolsFor(req: in SaveProfileRequest): slice[String] {
  if normalizedToolMode(req.toolMode) == "selected" {
    return req.tools
  }
  val empty: slice[String] = []
  return empty
}

/// List the caller's profiles, alphabetical by name.
pub func listProfilesHandler(): Result[ProfileList, Web.ApiError] {
  match listProfiles(CloudAgents.Auth.requestScope()) {
    case Ok(ps) -> return Ok(ProfileList(profiles = ps))
    case Err(e) -> return Err(dbError(e))
  }
}

/// Create a new profile.
pub func addProfileHandler(req: in SaveProfileRequest): Result[Profile, Web.ApiError] {
  match validateSaveProfile(req) {
    case Some(err) -> return Err(err)
    case None -> ()
  }
  val sc = CloudAgents.Auth.requestScope()
  val name = req.name.trim()
  // Turn a duplicate name into a 400 rather than a UNIQUE-constraint 500 (#236).
  match profileIdByName(sc, name) {
    case Ok(Some(_)) -> return Err(Web.badRequest("a profile with this name already exists"))
    case Ok(None) -> ()
    case Err(e) -> return Err(dbError(e))
  }
  match addProfileWithRunnerSettings(
    sc,
    name,
    req.harness,
    req.networkPolicy,
    req.credentialMode,
    grantsFor(req),
    req.skillIds,
    req.subagentIds,
    req.mcpServerIds,
    normalizedToolMode(req.toolMode),
    toolsFor(req),
    req.setupScript,
    normalizedDelegateAllow(req.delegateAllow),
  ) {
    case Ok(p) -> return Ok(p)
    case Err(e) -> {
      // A concurrent create with the same name can slip past the pre-check
      // above and only fail here, at the UNIQUE constraint (#245) — report it
      // the same way the pre-check would have, not as a raw 500.
      if isDuplicateNameError(e) {
        return Err(Web.badRequest("a profile with this name already exists"))
      }
      return Err(dbError(e))
    }
  }
}

/// Update an existing profile.
pub func updateProfileHandler(pid: in String, req: in SaveProfileRequest): Result[Profile, Web.ApiError] {
  return updateProfileHandlerWith(pid, req, true, true)
}

/// Whether a raw save-profile body carries `field` at all. An update from a
/// frontend that predates a runner setting omits it, and
/// patchMissingToolFields then fills in "", which must not be read as "clear
/// it".
pub func bodyHasField(body: in String, field: in String): Bool {
  val doc = match Std.Json.tryParseJson(body) { case Ok(d) -> d; case Err(_) -> return false }
  defer {
    Std.Json.disposeJson(doc)
  }
  match Std.Json.tryGetProperty(Std.Json.rootElement(doc), field) {
    case Some(_) -> return true
    case None -> return false
  }
}

/// updateProfileHandler, replacing each runner setting (setup script,
/// delegation allowlist) only when its flag says the body named it; a setting
/// the body omitted keeps its stored value.
pub func updateProfileHandlerWith(
  pid: in String, req: in SaveProfileRequest, hasSetupScript: in Bool, hasDelegateAllow: in Bool
): Result[Profile, Web.ApiError] {
  if pid.length == 0 {
    return Err(Web.badRequest("profile id is required"))
  }
  match validateSaveProfile(req) {
    case Some(err) -> return Err(err)
    case None -> ()
  }
  val sc = CloudAgents.Auth.requestScope()
  val name = req.name.trim()
  // A rename that collides with another profile's name is a 400, not a 500.
  match profileIdByName(sc, name) {
    case Ok(Some(otherId)) -> if otherId != pid { return Err(Web.badRequest("a profile with this name already exists")) }
    case Ok(None) -> ()
    case Err(e) -> return Err(dbError(e))
  }
  var setupScript = req.setupScript
  var delegateAllow = normalizedDelegateAllow(req.delegateAllow)
  if not hasSetupScript or not hasDelegateAllow {
    match getProfile(pid, sc) {
      case Ok(Some(existing)) -> {
        if not hasSetupScript {
          setupScript = existing.setupScript
        }
        if not hasDelegateAllow {
          delegateAllow = existing.delegateAllow
        }
      }
      case Ok(None) -> return Err(Web.notFound("profile not found"))
      case Err(e) -> return Err(dbError(e))
    }
  }
  val written = updateProfileWithRunnerSettings(
    pid,
    sc,
    name,
    req.harness,
    req.networkPolicy,
    req.credentialMode,
    grantsFor(req),
    req.skillIds,
    req.subagentIds,
    req.mcpServerIds,
    normalizedToolMode(req.toolMode),
    toolsFor(req),
    setupScript,
    delegateAllow,
  )
  val affected = match written {
    case Ok(n) -> n
    case Err(e) -> {
      // A concurrent rename onto the same name can slip past the pre-check
      // above and only fail here, at the UNIQUE constraint (#245) — report it
      // the same way the pre-check would have, not as a raw 500.
      if isDuplicateNameError(e) {
        return Err(Web.badRequest("a profile with this name already exists"))
      }
      return Err(dbError(e))
    }
  }
  if affected == 0 {
    return Err(Web.notFound("profile not found"))
  }
  match getProfile(pid, sc) {
    case Ok(Some(p)) -> return Ok(p)
    case Ok(None) -> return Err(Web.notFound("profile not found"))
    case Err(e) -> return Err(dbError(e))
  }
}

/// Delete a profile (and its credential grants).
pub func deleteProfileHandler(pid: in String): Result[Unit, Web.ApiError] {
  if pid.length == 0 {
    return Err(Web.badRequest("profile id is required"))
  }
  val affected = match deleteProfile(pid, CloudAgents.Auth.requestScope()) {
    case Ok(n) -> n
    case Err(e) -> return Err(dbError(e))
  }
  if affected == 0 {
    return Err(Web.notFound("profile not found"))
  }
  return Ok(())
}

// ─── Behaviour rule cancel (docs/sequence-detection.md) ──────────────────────
/// `rules` is "R1,R3"; "" turns cancel off.
@generate(Json)
pub record DetectCancelRequest {
  pub rules: String
}

func detectCancelJson(rules: in String): String {
  return "{\"rules\":\"" + rules + "\"}"
}

pub func getDetectCancel(pid: in String): Result[String, Web.ApiError] {
  match CloudAgents.Repository.detectCancelRules(CloudAgents.Auth.requestScope(), pid) {
    case Ok(Some(stored)) -> return Ok(value = detectCancelJson(stored))
    case Ok(None) -> return Err(Web.notFound("profile not found"))
    case Err(e) -> return Err(dbError(e))
  }
}

pub func setDetectCancel(pid: in String, req: in DetectCancelRequest): Result[String, Web.ApiError] {
  val rules = match CloudAgents.Detect.parseRuleList(req.rules) {
    case Some(xs) -> xs
    case None -> return Err(Web.badRequest("rules must be a comma separated list of R1, R2, R3, R4 or R5"))
  }
  var joined = ""
  var i = 0
  while i < rules.length.toInt() {
    joined = if i == 0 { rules[i] } else { joined + "," + rules[i] }
    i = i + 1
  }
  match CloudAgents.Repository.setDetectCancelRules(CloudAgents.Auth.requestScope(), pid, joined) {
    case Ok(n) -> {
      if n == 0 {
        return Err(Web.notFound("profile not found"))
      }
      return Ok(value = detectCancelJson(joined))
    }
    case Err(e) -> return Err(dbError(e))
  }
}

// ─── Repository MCP trust (docs/runner-isolation.md) ─────────────────────────
@generate(Json)
pub record RepoMcpTrustRequest {
  pub trust: Bool
}

func repoMcpTrustJson(stored: in Bool): String {
  val setting = CloudAgents.RunnerEnv.repoMcpTrustSettingNow()
  val shown = if setting == "" { "profile" } else { setting }
  return "{\"trust\":" + (if stored { "true" } else { "false" }) + ",\"deployment\":\"" + shown + "\",\"effective\":" +
    (if CloudAgents.RunnerEnv.repoMcpTrusted(setting, stored) { "true" } else { "false" }) +
    "}"
}

/// GET /api/profiles/{pid}/repo-mcp-trust: whether the profile trusts a cloned repository's own
/// `.mcp.json`, the deployment's setting, and what the two make of it.
pub func getRepoMcpTrustHandler(pid: in String): Result[String, Web.ApiError] {
  if pid.length == 0 {
    return Err(Web.badRequest("profile id is required"))
  }
  val sc = CloudAgents.Auth.requestScope()
  match getProfile(pid, sc) {
    case Ok(Some(_)) -> ()
    case Ok(None) -> return Err(Web.notFound("profile not found"))
    case Err(e) -> return Err(dbError(e))
  }
  return match profileRepoMcpTrust(sc, pid) {
    case Ok(b) -> Ok(value = repoMcpTrustJson(b))
    case Err(e) -> Err(error = dbError(e))
  }
}

/// POST /api/profiles/{pid}/repo-mcp-trust {"trust": bool}.
pub func setRepoMcpTrustHandler(pid: in String, req: in RepoMcpTrustRequest): Result[String, Web.ApiError] {
  if pid.length == 0 {
    return Err(Web.badRequest("profile id is required"))
  }
  val sc = CloudAgents.Auth.requestScope()
  val n = match setProfileRepoMcpTrust(sc, pid, req.trust) {
    case Ok(n) -> n
    case Err(e) -> return Err(dbError(e))
  }
  if n == 0 {
    return Err(Web.notFound("profile not found"))
  }
  // Names the profile and the new value only: turning trust on lets a repository's own .mcp.json run commands.
  CloudAgents.SecurityEvents.recordRequestOk(
    CloudAgents.Audit.ActRepoMcpTrustChange,
    "profile:" + pid + ";trust:" + (if req.trust { "on" } else { "off" })
  )
  return Ok(value = repoMcpTrustJson(req.trust))
}
