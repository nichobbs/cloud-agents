//! Profile tests: validation, and the profile store (grants, tools, network
//! policy, credential injection) on Postgres since the phase 11 cut-over.
@test_module
package CloudAgents.ProfileTests

import Std.Core
import CloudAgents.Harnesses
import Std.Environment
import Std.Testing
import Std.Uuid
import CloudAgents
import CloudAgents.Auth
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.PgStore.Tenancy
import CloudAgents.Profiles
import CloudAgents.Repository
import CloudAgents.Scope
import CloudAgents.Db
import extern System.Environment as Env

val testKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

// Own tiny UTF-8-decode FFI surface, mirroring CloudAgents.LibrarySeed's/
// CloudAgents.McpServerSeed's bytesToUtf8 (see their doc comments) rather
// than importing another package's — needed below to read the raw bytes a
// Web.Response actually carries, since @generate(Json)'s .toJson() only
// gives us a String to compare against, not a way to inspect the Response.
extern type Encoding = "System.Text.Encoding"

@externTarget("System.Text.Encoding.get_UTF8")
func utf8Encoding(): Encoding = ()

@externInstance
@externTarget("System.Text.Encoding.GetString")
func bytesToUtf8(enc: in Encoding, bytes: in slice[Byte]): String = ""

test "handler validation rejects bad enums" {
  assertTrue(isValidNetworkPolicy("full"), "full is valid")
  assertTrue(isValidNetworkPolicy("none"), "none is valid")
  assertTrue(isValidNetworkPolicy("restricted"), "restricted is valid")
  assertTrue(not isValidNetworkPolicy("open"), "unknown policy rejected")
  assertTrue(isValidCredentialMode("all") and isValidCredentialMode("selected"), "credential modes")
  assertTrue(not isValidCredentialMode("some"), "unknown mode rejected")
  assertTrue(isValidProfileHarness("") and isValidProfileHarness("claude"), "empty and claude harness ok")
  assertTrue(isValidProfileHarness("gemini"), "gemini harness ok")
  assertTrue(isValidProfileHarness("antigravity"), "antigravity harness ok")
  assertTrue(not isValidProfileHarness("bogus"), "unknown harness rejected")
  val ids = CloudAgents.Harnesses.harnessIds()
  var i = 0
  while i < ids.length {
    assertTrue(isValidProfileHarness(ids[i]), ids[i] + " can be pinned")
    i = i + 1
  }
  assertTrue(isValidToolMode("all") and isValidToolMode("selected"), "tool modes")
  assertTrue(not isValidToolMode("some"), "unknown tool mode rejected")
  assertTrue(isValidToolName("remember") and isValidToolName("request_permission"), "known tool names accepted")
  assertTrue(not isValidToolName("delete_everything"), "unknown tool name rejected")
  // notify (phase 7 §5) is a real, always-registerable shim tool — an
  // earlier revision of this list omitted it (#625), which meant a
  // 'selected'-mode profile could never explicitly grant it even though
  // the shim always ran it ungated regardless of any profile's tool_mode.
  assertTrue(isValidToolName("notify"), "notify is a valid tool name (#625)")
}

// ── Live Postgres ─────────────────────────────────────────────────────────────
//
// The store is Postgres (docs/phase11-postgres-tenancy.md). These tests run iff
// LYRIC_CONFIG_DB_CONNECTION_URL (cloudagents_app) and
// CLOUD_AGENTS_MIGRATE_DATABASE_URL (cloudagents_owner) are set, and fail rather
// than skip when CLOUD_AGENTS_REQUIRE_LIVE_PG=1 (CI). Each test acts as a fresh
// user with its own personal tenant, so tests, suites and repeated runs against
// the same database never see each other's rows.
func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    Env.SetEnvironmentVariable("ENCRYPTION_KEY", testKey)
    return true
  }
  assertTrue(
    Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1",
    "CLOUD_AGENTS_REQUIRE_LIVE_PG=1 but LYRIC_CONFIG_DB_CONNECTION_URL or CLOUD_AGENTS_MIGRATE_DATABASE_URL is not set"
  )
  println("SKIP: profile tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
  return false
}

func migrate(): Unit {
  val conn = match CloudAgents.Pg.connectDsn(Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "")) {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  defer {
    conn.close()
  }
  match CloudAgents.Pg.Migrate.migrate(conn) {
    case Ok(_) -> ()
    case Err(e) -> panic("migrate failed: " + CloudAgents.Pg.pgErrorMessage(e))
  }
}

/// A new user with a provisioned personal tenant. Does not change the request
/// identity.
func newUser(tag: in String): String {
  val uid = "t-" + tag + "-" + Std.Uuid.uuidToString(Std.Uuid.newUuid())
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(uid) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning " + uid + " failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return uid
}

/// Migrate, then make a new user the request identity (what handlers read via
/// CloudAgents.Auth.requestScope()).
func freshUser(tag: in String): String {
  migrate()
  val uid = newUser(tag)
  CloudAgents.Auth.setCurrentUserId(uid)
  return uid
}

func mustProfile(r: in Result[Profile, CloudAgents.Db.DbError]): Profile {
  return match r { case Ok(p) -> p; case Err(e) -> panic("profile op failed: " + CloudAgents.Db.dbErrorMessage(e)) }
}

func mustProfiles(r: in Result[slice[Profile], CloudAgents.Db.DbError]): slice[Profile] {
  return match r { case Ok(ps) -> ps; case Err(e) -> panic("profile list failed: " + CloudAgents.Db.dbErrorMessage(e)) }
}

func mustRows(r: in Result[Int, CloudAgents.Db.DbError]): Int {
  return match r { case Ok(n) -> n; case Err(e) -> panic("profile write failed: " + CloudAgents.Db.dbErrorMessage(e)) }
}

func mustPutCredential(userId: in String, name: in String, value: in String): Unit {
  match putCredential(CloudAgents.Scope.userScope(userId), name, value) {
    case Ok(_) -> ()
    case Err(e) -> panic("putCredential failed: " + credentialErrorMessage(e))
  }
}

func mustProfileCreds(r: in Result[slice[CredentialValue], CredentialError]): slice[CredentialValue] {
  return match r { case Ok(cs) -> cs; case Err(e) -> panic("profile creds failed: " + credentialErrorMessage(e)) }
}

func hasCred(creds: in slice[CredentialValue], name: in String): Bool {
  var i = 0
  while i < creds.length {
    if creds[i].name == name {
      return true
    }
    i = i + 1
  }
  return false
}

test "Profile handlers validate enums, grants, and reject duplicates" {
  if not live() {
    return
  }
  val me = freshUser("prof-profile-handlers")
  // Bad network policy -> 400.
  match addProfileHandler(SaveProfileRequest(name = "p", harness = "", networkPolicy = "open", credentialMode = "all", credentials = [], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "all", tools = [], setupScript = "", delegateAllow = "")) {
    case Ok(_) -> assertTrue(false, "bad policy should be rejected")
    case Err(err) -> assertEqualInt(err.status, 400, "bad policy -> 400")
  }
  // Invalid grant name (#237) -> 400.
  match addProfileHandler(SaveProfileRequest(name = "p2", harness = "", networkPolicy = "none", credentialMode = "selected", credentials = ["bad name"], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "all", tools = [], setupScript = "", delegateAllow = "")) {
    case Ok(_) -> assertTrue(false, "bad grant name should be rejected")
    case Err(err) -> assertEqualInt(err.status, 400, "bad grant -> 400")
  }
  // Bad tool mode -> 400.
  match addProfileHandler(SaveProfileRequest(name = "p3", harness = "", networkPolicy = "none", credentialMode = "all", credentials = [], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "some", tools = [], setupScript = "", delegateAllow = "")) {
    case Ok(_) -> assertTrue(false, "bad tool mode should be rejected")
    case Err(err) -> assertEqualInt(err.status, 400, "bad tool mode -> 400")
  }
  // Unknown tool name (docs/phase7-autonomy.md §7) -> 400.
  match addProfileHandler(SaveProfileRequest(name = "p4", harness = "", networkPolicy = "none", credentialMode = "all", credentials = [], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "selected", tools = ["not_a_real_tool"], setupScript = "", delegateAllow = "")) {
    case Ok(_) -> assertTrue(false, "unknown tool name should be rejected")
    case Err(err) -> assertEqualInt(err.status, 400, "unknown tool name -> 400")
  }
  // toolMode 'selected' with zero tools chosen -> 400, not a silent collapse
  // to 'all' (#616): the opposite of credentialMode's fail-closed behavior
  // for the analogous zero-grants case would otherwise surprise an operator
  // deselecting every tool expecting a locked-down profile.
  match addProfileHandler(SaveProfileRequest(name = "p5", harness = "", networkPolicy = "none", credentialMode = "all", credentials = [], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "selected", tools = [], setupScript = "", delegateAllow = "")) {
    case Ok(_) -> assertTrue(false, "'selected' toolMode with zero tools should be rejected")
    case Err(err) -> assertEqualInt(err.status, 400, "selected + zero tools -> 400")
  }
  // Happy path.
  match addProfileHandler(SaveProfileRequest(name = "prod", harness = "", networkPolicy = "none", credentialMode = "all", credentials = [], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "all", tools = [], setupScript = "", delegateAllow = "")) {
    case Ok(p) -> assertEqual(p.name, "prod", "profile created")
    case Err(_) -> assertTrue(false, "valid profile should create")
  }
  // Duplicate name (#236) -> 400, not a 500 from the UNIQUE constraint.
  match addProfileHandler(SaveProfileRequest(name = "prod", harness = "", networkPolicy = "full", credentialMode = "all", credentials = [], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "all", tools = [], setupScript = "", delegateAllow = "")) {
    case Ok(_) -> assertTrue(false, "duplicate name should be rejected")
    case Err(err) -> assertEqualInt(err.status, 400, "duplicate name -> 400")
  }
  // Unknown ids are 404s.
  match updateProfileHandler("nope", SaveProfileRequest(name = "x", harness = "", networkPolicy = "full", credentialMode = "all", credentials = [], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "all", tools = [], setupScript = "", delegateAllow = "")) {
    case Ok(_) -> assertTrue(false, "unknown update should 404")
    case Err(err) -> assertEqualInt(err.status, 404, "unknown update -> 404")
  }
  match deleteProfileHandler("nope") {
    case Ok(_) -> assertTrue(false, "unknown delete should 404")
    case Err(err) -> assertEqualInt(err.status, 404, "unknown delete -> 404")
  }
}

test "an absent/empty toolMode (a not-yet-updated frontend) defaults to 'all', not a 400 (#614)" {
  if not live() {
    return
  }
  val me = freshUser("prof-profile-toolmode-default")
  // Exactly the shape a pre-phase-7 frontend still sends: toolMode/tools
  // never populated. Must succeed, not 400 — every existing profile
  // create/update from the current UI would otherwise break the moment
  // this ships.
  val created = match addProfileHandler(SaveProfileRequest(name = "legacy-client", harness = "", networkPolicy = "none", credentialMode = "all", credentials = [], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "", tools = [], setupScript = "", delegateAllow = "")) {
    case Ok(p) -> p
    case Err(err) -> panic("an absent toolMode must not be rejected: " + toString(err.status))
  }
  assertEqual(created.toolMode, "all", "empty toolMode is normalized and stored as 'all'")

  val updated = match updateProfileHandler(created.id, SaveProfileRequest(name = "legacy-client", harness = "", networkPolicy = "full", credentialMode = "all", credentials = [], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "", tools = [], setupScript = "", delegateAllow = "")) {
    case Ok(p) -> p
    case Err(err) -> panic("an absent toolMode on update must not be rejected: " + toString(err.status))
  }
  assertEqual(updated.toolMode, "all", "empty toolMode still normalizes to 'all' on update")
}

test "SaveProfileRequest.fromJson decodes a body that omits toolMode/tools entirely, exactly what the live unmodified frontend sends (#614)" {
  // The scenario the #614 fix's other test never actually covered: it
  // constructs SaveProfileRequest directly in Lyric, never via .fromJson —
  // so it never exercised whether the real decode boundary in src/main.l
  // (SaveProfileRequest.fromJson(patchMissingToolFields(req.body))) even
  // succeeds when the JSON body omits both keys, as the deployed frontend
  // does (this PR is backend-only). @generate(Json)'s derived fromJson has
  // no per-field default: confirmed separately that it fails outright with
  // "missing field '<name>'" on an absent field, for String, slice[T], AND
  // Option[T] alike — so without patchMissingToolFields this request would
  // 400 at decode time regardless of validateSaveProfile's own tolerance.
  val rawBody = "{\"name\":\"legacy-client\",\"harness\":\"\",\"networkPolicy\":\"none\",\"credentialMode\":\"all\",\"credentials\":[],\"skillIds\":[],\"subagentIds\":[],\"mcpServerIds\":[]}"
  val patched = patchMissingToolFields(rawBody)
  val decoded = match SaveProfileRequest.fromJson(patched) {
    case Ok(d) -> d
    case Err(e) -> panic("a body omitting toolMode/tools must still decode: " + toString(e))
  }
  assertEqual(decoded.name, "legacy-client", "every field the body DID send round-trips")
  assertEqual(decoded.toolMode, "", "the omitted toolMode decodes to its JSON zero-value")
  assertEqualInt(decoded.tools.length.toInt(), 0, "the omitted tools decodes to an empty list")

  // A body that already sends both fields must decode byte-identically to
  // patching nothing (no double-injected keys, no corrupted trailing JSON).
  // Includes setupScript, the later patched field, so the body is complete.
  val alreadyPresent = "{\"name\":\"x\",\"harness\":\"\",\"networkPolicy\":\"none\",\"credentialMode\":\"all\",\"credentials\":[],\"skillIds\":[],\"subagentIds\":[],\"mcpServerIds\":[],\"toolMode\":\"selected\",\"tools\":[\"remember\"],\"setupScript\":\"\",\"delegateAllow\":\"\"}"
  assertEqual(
    patchMissingToolFields(alreadyPresent),
    alreadyPresent,
    "a body that already has both fields is passed through unchanged"
  )
  val decodedAlreadyPresent = match SaveProfileRequest.fromJson(patchMissingToolFields(alreadyPresent)) {
    case Ok(d) -> d
    case Err(e) -> panic("an already-complete body must still decode: " + toString(e))
  }
  assertEqual(decodedAlreadyPresent.toolMode, "selected", "an explicitly-sent toolMode is preserved, not overwritten")
  assertEqualInt(decodedAlreadyPresent.tools.length.toInt(), 1, "an explicitly-sent tools list is preserved")
}

test "a body without setupScript still decodes, and an explicit one is kept" {
  val legacy = "{\"name\":\"n\",\"harness\":\"\",\"networkPolicy\":\"none\",\"credentialMode\":\"all\",\"credentials\":[],\"skillIds\":[],\"subagentIds\":[],\"mcpServerIds\":[],\"toolMode\":\"all\",\"tools\":[]}"
  val decoded = match SaveProfileRequest.fromJson(patchMissingToolFields(legacy)) {
    case Ok(d) -> d
    case Err(e) -> panic("a body omitting setupScript must still decode: " + toString(e))
  }
  assertEqual(decoded.setupScript, "", "an omitted setupScript decodes to no script")

  val withScript = "{\"name\":\"n\",\"harness\":\"\",\"networkPolicy\":\"none\",\"credentialMode\":\"all\",\"credentials\":[],\"skillIds\":[],\"subagentIds\":[],\"mcpServerIds\":[],\"toolMode\":\"all\",\"tools\":[],\"setupScript\":\"npm i -g pnpm\",\"delegateAllow\":\"\"}"
  assertEqual(patchMissingToolFields(withScript), withScript, "a complete body is passed through unchanged")
  val decodedWith = match SaveProfileRequest.fromJson(withScript) {
    case Ok(d) -> d
    case Err(e) -> panic("a body with setupScript must decode: " + toString(e))
  }
  assertEqual(decodedWith.setupScript, "npm i -g pnpm", "an explicit setupScript is kept")
}

test "a profile's setup script is validated, stored, returned and replaced" {
  if not live() {
    return
  }
  val me = freshUser("prof-profile-setup-script")
  val sc = CloudAgents.Pg.personalScope(me)
  var tooLong = "#"
  while tooLong.length <= 24576 {
    tooLong = tooLong + tooLong
  }
  match addProfileHandler(SaveProfileRequest(name = "big", harness = "", networkPolicy = "none", credentialMode = "all", credentials = [], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "all", tools = [], setupScript = tooLong, delegateAllow = "")) {
    case Ok(_) -> assertTrue(false, "a setup script over 24576 characters must be rejected")
    case Err(err) -> assertEqualInt(err.status, 400, "oversized setup script -> 400")
  }

  val script = "set -e\nnpm i -g pnpm\nuv tool install ruff\n"
  val created = match addProfileHandler(SaveProfileRequest(name = "with-setup", harness = "", networkPolicy = "full", credentialMode = "all", credentials = [], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "all", tools = [], setupScript = script, delegateAllow = "")) {
    case Ok(p) -> p
    case Err(err) -> panic("saving a profile with a setup script failed: " + toString(err.status))
  }
  assertEqual(created.setupScript, script, "the handler returns the stored script")
  match getProfile(created.id, sc) {
    case Ok(Some(p)) -> assertEqual(p.setupScript, script, "the script round-trips through the store")
    case Ok(None) -> assertTrue(false, "created profile should exist")
    case Err(e) -> assertTrue(false, "getProfile failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match setupScriptForProfile(sc, created.id) {
    case Ok(s) -> assertEqual(s, script, "setupScriptForProfile returns the script for the container")
    case Err(e) -> assertTrue(false, "setupScriptForProfile failed: " + CloudAgents.Db.dbErrorMessage(e))
  }

  // The positional updateProfile (no setup script argument) leaves it alone.
  mustRows(updateProfile(created.id, sc, "with-setup", "", "none", "all", [], [], [], [], "all", []))
  match setupScriptForProfile(sc, created.id) {
    case Ok(s) -> assertEqual(s, script, "updateProfile keeps the existing script")
    case Err(e) -> assertTrue(false, "setupScriptForProfile failed: " + CloudAgents.Db.dbErrorMessage(e))
  }

  // An update whose body omitted setupScript (an older frontend) keeps it.
  val legacyBody = "{\"name\":\"with-setup\",\"harness\":\"\",\"networkPolicy\":\"full\",\"credentialMode\":\"all\",\"credentials\":[],\"skillIds\":[],\"subagentIds\":[],\"mcpServerIds\":[],\"toolMode\":\"all\",\"tools\":[]}"
  assertTrue(not bodyHasField(legacyBody, "setupScript"), "a legacy body has no setupScript")
  val legacyReq = match SaveProfileRequest.fromJson(patchMissingToolFields(legacyBody)) {
    case Ok(d) -> d
    case Err(e) -> panic("legacy body must decode: " + toString(e))
  }
  match updateProfileHandlerWith(created.id, legacyReq, bodyHasField(legacyBody, "setupScript"), bodyHasField(legacyBody, "delegateAllow")) {
    case Ok(p) -> assertEqual(p.setupScript, script, "an update without setupScript keeps the stored script")
    case Err(err) -> panic("legacy update failed: " + toString(err.status))
  }
  assertTrue(bodyHasField("{\"setupScript\":\"\"}", "setupScript"), "an explicit empty setupScript counts as present")

  // The handler's update replaces it; "" clears it.
  match updateProfileHandler(created.id, SaveProfileRequest(name = "with-setup", harness = "", networkPolicy = "full", credentialMode = "all", credentials = [], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "all", tools = [], setupScript = "", delegateAllow = "")) {
    case Ok(p) -> assertEqual(p.setupScript, "", "an empty setupScript clears the script")
    case Err(err) -> panic("clearing the setup script failed: " + toString(err.status))
  }

  match setupScriptForProfile(sc, "") {
    case Ok(s) -> assertEqual(s, "", "no profile, no script")
    case Err(e) -> assertTrue(false, "setupScriptForProfile failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match setupScriptForProfile(sc, "no-such-profile") {
    case Ok(s) -> assertEqual(s, "", "a dangling profile id, no script")
    case Err(e) -> assertTrue(false, "setupScriptForProfile failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

test "delegateAllow validation matches what delegate-task understands" {
  assertTrue(isValidDelegateAllow(""), "empty means no limit")
  assertTrue(isValidDelegateAllow("none") and isValidDelegateAllow(" none: "), "delegation off")
  assertTrue(not isValidDelegateAllow("none, claude"), "off is not mixed with entries")
  assertTrue(not isValidDelegateAllow("none:*"), "off takes no glob")
  assertEqual(normalizedDelegateAllow(" none "), "none:", "none is stored as none:")
  assertEqual(normalizedDelegateAllow("none:"), "none:", "none: is kept")
  assertEqual(normalizedDelegateAllow(" claude "), "claude", "lists are trimmed only")
  assertTrue(isValidDelegateAllow("claude"), "a bare worker harness")
  assertTrue(isValidDelegateAllow("opencode:*-free, codex:gpt-5*,gemini:gemini-3-flash"), "globs with spaces after commas")
  assertTrue(isValidDelegateAllow("opencode:opencode/big-pickle"), "an opencode provider/model")
  assertTrue(isValidDelegateAllow("claude,"), "a trailing comma is ignored")
  assertTrue(not isValidDelegateAllow("antigravity"), "antigravity is not a worker harness")
  assertTrue(not isValidDelegateAllow("cluade"), "a typo is rejected")
  assertTrue(not isValidDelegateAllow("codex:"), "an empty glob is rejected")
  assertTrue(not isValidDelegateAllow("codex:gpt 5"), "a space inside a glob is rejected")
  assertTrue(not isValidDelegateAllow("codex:$(id)"), "shell metacharacters are rejected")
  var long = "claude"
  while long.length <= 2000 {
    long = long + ",claude"
  }
  assertTrue(not isValidDelegateAllow(long), "over 2000 characters is rejected")
}

test "a profile's delegation allowlist is stored, kept when omitted, and fails closed when dangling" {
  if not live() {
    return
  }
  val me = freshUser("prof-profile-delegate-allow")
  val sc = CloudAgents.Pg.personalScope(me)
  match addProfileHandler(SaveProfileRequest(name = "bad-allow", harness = "", networkPolicy = "none", credentialMode = "all", credentials = [], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "all", tools = [], setupScript = "", delegateAllow = "cluade")) {
    case Ok(_) -> assertTrue(false, "an unknown harness must be rejected")
    case Err(err) -> assertEqualInt(err.status, 400, "bad delegateAllow -> 400")
  }
  val created = match addProfileHandler(SaveProfileRequest(name = "limited", harness = "", networkPolicy = "full", credentialMode = "all", credentials = [], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "all", tools = [], setupScript = "npm i -g pnpm", delegateAllow = " opencode:*-free,codex:gpt-5* ")) {
    case Ok(p) -> p
    case Err(err) -> panic("saving a profile with an allowlist failed: " + toString(err.status))
  }
  assertEqual(created.delegateAllow, "opencode:*-free,codex:gpt-5*", "stored trimmed")
  match delegateAllowForProfile(sc, created.id) {
    case Ok(a) -> assertEqual(a, "opencode:*-free,codex:gpt-5*", "passed to the container")
    case Err(e) -> assertTrue(false, "delegateAllowForProfile failed: " + CloudAgents.Db.dbErrorMessage(e))
  }

  // An older frontend's body omits both runner settings: both are kept.
  val legacyBody = "{\"name\":\"limited\",\"harness\":\"\",\"networkPolicy\":\"full\",\"credentialMode\":\"all\",\"credentials\":[],\"skillIds\":[],\"subagentIds\":[],\"mcpServerIds\":[],\"toolMode\":\"all\",\"tools\":[]}"
  val legacyReq = match SaveProfileRequest.fromJson(patchMissingToolFields(legacyBody)) {
    case Ok(d) -> d
    case Err(e) -> panic("legacy body must decode: " + toString(e))
  }
  match updateProfileHandlerWith(created.id, legacyReq, bodyHasField(legacyBody, "setupScript"), bodyHasField(legacyBody, "delegateAllow")) {
    case Ok(p) -> {
      assertEqual(p.delegateAllow, "opencode:*-free,codex:gpt-5*", "allowlist kept when omitted")
      assertEqual(p.setupScript, "npm i -g pnpm", "setup script kept when omitted")
    }
    case Err(err) -> panic("legacy update failed: " + toString(err.status))
  }

  // Sending only one of them changes only that one.
  match updateProfileHandlerWith(created.id, SaveProfileRequest(name = "limited", harness = "", networkPolicy = "full", credentialMode = "all", credentials = [], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "all", tools = [], setupScript = "", delegateAllow = "claude"), false, true) {
    case Ok(p) -> {
      assertEqual(p.delegateAllow, "claude", "allowlist replaced")
      assertEqual(p.setupScript, "npm i -g pnpm", "setup script untouched")
    }
    case Err(err) -> panic("allowlist-only update failed: " + toString(err.status))
  }

  match delegateAllowForProfile(sc, "") {
    case Ok(a) -> assertEqual(a, "", "no profile, no limit")
    case Err(e) -> assertTrue(false, "delegateAllowForProfile failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match delegateAllowForProfile(sc, "no-such-profile") {
    case Ok(a) -> assertEqual(a, "none:", "a dangling profile allows nothing")
    case Err(e) -> assertTrue(false, "delegateAllowForProfile failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

test "duplicate tool names in 'selected' mode are rejected (#615)" {
  if not live() {
    return
  }
  val me = freshUser("prof-profile-toolmode-dup")
  match addProfileHandler(SaveProfileRequest(name = "dup-tools", harness = "", networkPolicy = "none", credentialMode = "all", credentials = [], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "selected", tools = ["remember", "recall", "remember"], setupScript = "", delegateAllow = "")) {
    case Ok(_) -> assertTrue(false, "a repeated tool name must be rejected")
    case Err(err) -> assertEqualInt(err.status, 400, "duplicate tool name -> 400")
  }
}

test "Profile CRUD round-trips with its credential grants" {
  if not live() {
    return
  }
  val me = freshUser("prof-profile-crud")
  val userId = me

  val created = mustProfile(
    addProfile(
      CloudAgents.Pg.personalScope(userId),
      "locked-down",
      "claude",
      "none",
      "selected",
      ["GITHUB_TOKEN"],
      [],
      [],
      [],
      "selected",
      ["remember", "recall"]
    )
  )
  assertTrue(created.id.length > 0, "created profile has an id")
  assertEqual(created.networkPolicy, "none", "network policy stored")
  assertEqualInt(created.credentials.length.toInt(), 1, "one credential granted")
  assertEqual(created.toolMode, "selected", "tool mode stored")
  assertEqualInt(created.tools.length.toInt(), 2, "two tools granted")

  val listed = mustProfiles(listProfiles(CloudAgents.Pg.personalScope(userId)))
  assertEqualInt(listed.length.toInt(), 1, "one profile listed")
  assertEqual(listed[0].name, "locked-down", "listed profile name matches")
  assertEqualInt(listed[0].credentials.length.toInt(), 1, "grants come back with the profile")
  assertEqualInt(listed[0].tools.length.toInt(), 2, "tool grants come back with the profile")

  // Update: switch to full network + all credentials + all tools (grants
  // and tool grants should both clear).
  val updated = mustRows(
    updateProfile(
      created.id,
      CloudAgents.Pg.personalScope(userId),
      "opened-up",
      "",
      "full",
      "all",
      [],
      [],
      [],
      [],
      "all",
      []
    )
  )
  assertEqualInt(updated, 1, "update touches one row")
  match getProfile(created.id, CloudAgents.Pg.personalScope(userId)) {
    case Ok(Some(p)) -> {
      assertEqual(p.networkPolicy, "full", "network policy updated")
      assertEqual(p.credentialMode, "all", "credential mode updated")
      assertEqualInt(p.credentials.length.toInt(), 0, "grants cleared on switch to all")
      assertEqual(p.toolMode, "all", "tool mode updated")
      assertEqualInt(p.tools.length.toInt(), 0, "tool grants cleared on switch to all")
    }
    case Ok(None) -> assertTrue(false, "updated profile should exist")
    case Err(e) -> assertTrue(false, "getProfile failed: " + CloudAgents.Db.dbErrorMessage(e))
  }

  val deleted = mustRows(deleteProfile(created.id, CloudAgents.Pg.personalScope(userId)))
  assertEqualInt(deleted, 1, "delete touches one row")
  assertEqualInt(
    mustProfiles(listProfiles(CloudAgents.Pg.personalScope(userId))).length.toInt(),
    0,
    "empty after delete"
  )
}

// Regression coverage for #734: PR #729 fixed profileResp/profileListResp
// (and ~35 other *Resp helpers in src/main.l) double-serializing their JSON
// bodies by switching from `Web.json(200, v.toJson())` (which JSON-encodes
// its second argument AGAIN, wrapping an already-serialized object in an
// extra pair of quotes with every inner `"` backslash-escaped) to
// `jsonResp(200, v.toJson())` (`Web.text` + an explicit `Content-Type:
// application/json` header, which sends the string byte-for-byte). Neither
// tests/main_tests.l's own Resp-helper suite (asserts only `.status` — see
// its doc comment on Web.Response exposing no documented body accessor) nor
// scripts/e2e-http.sh's substring `assert` (a double-encoded
// `"{\"status\":\"ok\"}"` still contains the substring `status`) would catch
// a reintroduction of the bug. This test reads the Response's own
// `bodyBytes`/`contentType` fields directly to close that gap for the
// profiles handlers.
// The Content-Type header is deliberately not asserted here: jsonResp sets it
// via Web.withResponseHeader, so it lives in Response.headers (whose runtime
// Map does not answer .get(), and Lyric.Web exposes no reader for it), while
// the record's contentType field keeps Web.text's text/plain default.
test "Profile Resp helpers emit the raw profile JSON, not a double-encoded JSON string (#734)" {
  if not live() {
    return
  }
  val me = freshUser("prof-profile-jsonresp")
  val p = match addProfileHandler(SaveProfileRequest(name = "json-check", harness = "", networkPolicy = "none", credentialMode = "all", credentials = [], skillIds = [], subagentIds = [], mcpServerIds = [], toolMode = "all", tools = [], setupScript = "", delegateAllow = "")) {
    case Ok(v) -> v
    case Err(_) -> panic("setup: profile create failed")
  }

  val single = profileResp(Ok(value = p))
  assertEqualInt(single.status, 200, "profileResp Ok -> 200")
  val singleBody = bytesToUtf8(utf8Encoding(), single.bodyBytes)
  assertEqual(
    singleBody,
    p.toJson(),
    "profileResp's body is byte-identical to Profile.toJson() — a double-serialized body would instead be that string JSON-encoded again (wrapped in quotes, inner quotes backslash-escaped)"
  )
  assertTrue(not singleBody.startsWith("\""), "a JSON object body must start with '{', not an escaping quote")

  val list = profileListResp(Ok(value = ProfileList(profiles = [p])))
  assertEqualInt(list.status, 200, "profileListResp Ok -> 200")
  val listBody = bytesToUtf8(utf8Encoding(), list.bodyBytes)
  assertEqual(
    listBody,
    ProfileList(profiles = [p]).toJson(),
    "profileListResp's body is byte-identical to ProfileList.toJson(), not double-encoded"
  )
  assertTrue(not listBody.startsWith("\""), "a JSON object body must start with '{', not an escaping quote")
}

test "a duplicate profile name from the store is recognised as a name collision, a duplicate grant is not (#245, #558)" {
  // The handlers' name pre-check is not atomic with the insert, so a racing
  // create reaches the constraint; isDuplicateNameError turns that into the
  // pre-check's 400. It must key on the profiles name constraint only.
  if not live() {
    return
  }
  val me = freshUser("prof-dup-name")
  val sc = CloudAgents.Pg.personalScope(me)
  mustProfile(addProfile(sc, "dup", "", "full", "all", [], [], [], [], "all", []))
  match addProfile(sc, "dup", "", "full", "all", [], [], [], [], "all", []) {
    case Ok(_) -> assertTrue(false, "a second profile with the same name must fail at the constraint")
    case Err(e) -> assertTrue(
      isDuplicateNameError(e),
      "the name constraint is recognised: " + CloudAgents.Db.dbErrorMessage(e)
    )
  }
  match addProfile(sc, "dup-grants", "", "full", "selected", ["GH_TOKEN", "GH_TOKEN"], [], [], [], "all", []) {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(not isDuplicateNameError(e), "a duplicate grant is not a name collision")
  }
}

test "Profile ownership scoping hides other users' profiles" {
  if not live() {
    return
  }
  val me = freshUser("prof-profile-scope")
  val other = newUser("prof-scope-other")
  val mine = mustProfile(
    addProfile(CloudAgents.Pg.personalScope(me), "mine", "", "full", "all", [], [], [], [], "all", [])
  )
  val theirs = mustProfile(
    addProfile(CloudAgents.Pg.personalScope(other), "theirs", "", "full", "all", [], [], [], [], "all", [])
  )

  val myList = mustProfiles(listProfiles(CloudAgents.Pg.personalScope(me)))
  assertEqualInt(myList.length.toInt(), 1, "only my profile listed")
  assertEqual(myList[0].id, mine.id, "listed profile is mine")

  match getProfile(theirs.id, CloudAgents.Pg.personalScope(me)) {
    case Ok(Some(_)) -> assertTrue(false, "cannot read another user's profile")
    case Ok(None) -> ()
    case Err(e) -> assertTrue(false, "getProfile failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(
    mustRows(
      updateProfile(theirs.id, CloudAgents.Pg.personalScope(me), "x", "", "full", "all", [], [], [], [], "all", [])
    ),
    0,
    "cannot update another user's profile"
  )
  assertEqualInt(
    mustRows(deleteProfile(theirs.id, CloudAgents.Pg.personalScope(me))),
    0,
    "cannot delete another user's profile"
  )
}

test "Selected-mode profile injects only its granted credentials" {
  if not live() {
    return
  }
  val me = freshUser("prof-profile-inject")
  val userId = me
  mustPutCredential(userId, "GITHUB_TOKEN", "ghp_secret")
  mustPutCredential(userId, "AWS_KEY", "aws_secret")
  mustPutCredential(userId, "OPENAI_KEY", "oai_secret")

  // 'selected' profile grants only GITHUB_TOKEN.
  val locked = mustProfile(
    addProfile(
      CloudAgents.Pg.personalScope(userId),
      "gh-only",
      "",
      "none",
      "selected",
      ["GITHUB_TOKEN"],
      [],
      [],
      [],
      "all",
      []
    )
  )
  val injected = mustProfileCreds(decryptedCredentialsForProfile(CloudAgents.Pg.personalScope(userId), locked.id))
  assertEqualInt(injected.length.toInt(), 1, "only the granted credential is injected")
  assertTrue(hasCred(injected, "GITHUB_TOKEN"), "granted credential present")
  assertTrue(not hasCred(injected, "AWS_KEY"), "ungranted credential withheld")

  // 'all' profile injects every credential.
  val allProfile = mustProfile(
    addProfile(
      CloudAgents.Pg.personalScope(userId),
      "all-creds",
      "",
      "full",
      "all",
      [],
      [],
      [],
      [],
      "all",
      []
    )
  )
  val allInjected = mustProfileCreds(
    decryptedCredentialsForProfile(CloudAgents.Pg.personalScope(userId), allProfile.id)
  )
  assertEqualInt(allInjected.length.toInt(), 3, "all mode injects every credential")

  // No profile (empty id) falls open to all credentials (legacy behaviour).
  val legacy = mustProfileCreds(decryptedCredentialsForProfile(CloudAgents.Pg.personalScope(userId), ""))
  assertEqualInt(legacy.length.toInt(), 3, "empty profile id -> all credentials")

  // Fail closed (#231): a NON-EMPTY profile id that can't be resolved (deleted
  // profile) injects nothing rather than escalating to every credential.
  val orphaned = mustProfileCreds(
    decryptedCredentialsForProfile(CloudAgents.Pg.personalScope(userId), "does-not-exist")
  )
  assertEqualInt(orphaned.length.toInt(), 0, "unknown profile id -> no credentials (fail closed)")
}

test "The least-privilege fetches: named credentials only, and what a profile says about credentials" {
  if not live() {
    return
  }
  val userId = freshUser("prof-least-privilege")
  mustPutCredential(userId, "ANTHROPIC_API_KEY", "a_secret")
  mustPutCredential(userId, "AWS_KEY", "aws_secret")
  mustPutCredential(userId, "GITHUB_TOKEN", "ghp_secret")

  val wanted: slice[String] = ["ANTHROPIC_API_KEY", "OPENAI_API_KEY"]
  val named = mustProfileCreds(CloudAgents.Repository.decryptedCredentialsByName(CloudAgents.Scope.userScope(userId), wanted))
  assertEqualInt(named.length.toInt(), 1, "only the named credential the vault has")
  assertTrue(hasCred(named, "ANTHROPIC_API_KEY"), "the named one")
  assertTrue(not hasCred(named, "AWS_KEY"), "the rest stays in the vault")
  val noNames: slice[String] = []
  assertEqualInt(
    mustProfileCreds(CloudAgents.Repository.decryptedCredentialsByName(CloudAgents.Scope.userScope(userId), noNames)).length.toInt(),
    0,
    "no names, nothing"
  )

  val locked = mustProfile(
    addProfile(
      CloudAgents.Pg.personalScope(userId), "info-selected", "", "none", "selected", ["GITHUB_TOKEN", "AWS_KEY"], [], [], [], "all", []
    )
  )
  val info = match CloudAgents.Repository.profileCredentialInfo(CloudAgents.Pg.personalScope(userId), locked.id) {
    case Ok(i) -> i
    case Err(e) -> panic(CloudAgents.Repository.credentialErrorMessage(e))
  }
  assertTrue(info.found, "resolves")
  assertEqual(info.mode, "selected", "mode")
  assertEqualInt(info.grants.length.toInt(), 2, "its grants")
  val allProfile = mustProfile(
    addProfile(CloudAgents.Pg.personalScope(userId), "info-all", "", "none", "all", [], [], [], [], "all", [])
  )
  val allInfo = match CloudAgents.Repository.profileCredentialInfo(CloudAgents.Pg.personalScope(userId), allProfile.id) {
    case Ok(i) -> i
    case Err(e) -> panic(CloudAgents.Repository.credentialErrorMessage(e))
  }
  assertEqual(allInfo.mode, "all", "an all profile")
  assertEqualInt(allInfo.grants.length.toInt(), 0, "no grants listed for all mode")
  val missing = match CloudAgents.Repository.profileCredentialInfo(CloudAgents.Pg.personalScope(userId), "does-not-exist") {
    case Ok(i) -> i
    case Err(e) -> panic(CloudAgents.Repository.credentialErrorMessage(e))
  }
  assertFalse(missing.found, "an unresolved profile is reported, so the caller injects nothing")
  val none = match CloudAgents.Repository.profileCredentialInfo(CloudAgents.Pg.personalScope(userId), "") {
    case Ok(i) -> i
    case Err(e) -> panic(CloudAgents.Repository.credentialErrorMessage(e))
  }
  assertFalse(none.found, "no profile")
}

test "Selected-mode profile enables only its granted tools, and fails OPEN for unresolved profiles" {
  if not live() {
    return
  }
  val me = freshUser("prof-profile-tools")
  val userId = me

  // 'selected' profile grants only remember + recall. Read back alphabetical
  // (selectProfileToolsSql orders by tool_name ASC, mirroring
  // selectProfileCredentialsSql), not insertion order.
  val locked = mustProfile(
    addProfile(
      CloudAgents.Pg.personalScope(userId),
      "notes-only",
      "",
      "full",
      "all",
      [],
      [],
      [],
      [],
      "selected",
      ["remember", "recall"]
    )
  )
  match enabledToolsForProfile(CloudAgents.Pg.personalScope(userId), locked.id) {
    case Ok(v) -> assertEqual(v, "recall,remember", "selected mode joins the granted tool names, alphabetical")
    case Err(e) -> assertTrue(false, "enabledToolsForProfile failed: " + CloudAgents.Db.dbErrorMessage(e))
  }

  // 'all' mode -> no restriction (empty string sentinel).
  val allProfile = mustProfile(
    addProfile(
      CloudAgents.Pg.personalScope(userId),
      "every-tool",
      "",
      "full",
      "all",
      [],
      [],
      [],
      [],
      "all",
      []
    )
  )
  match enabledToolsForProfile(CloudAgents.Pg.personalScope(userId), allProfile.id) {
    case Ok(v) -> assertEqual(v, "", "'all' mode -> no restriction")
    case Err(e) -> assertTrue(false, "enabledToolsForProfile failed: " + CloudAgents.Db.dbErrorMessage(e))
  }

  // No profile (empty id) -> no restriction (unlike credentials, this isn't a
  // security boundary in v1).
  match enabledToolsForProfile(CloudAgents.Pg.personalScope(userId), "") {
    case Ok(v) -> assertEqual(v, "", "empty profile id -> no restriction")
    case Err(e) -> assertTrue(false, "enabledToolsForProfile failed: " + CloudAgents.Db.dbErrorMessage(e))
  }

  // Fail OPEN (deliberately unlike decryptedCredentialsForProfile above): a
  // NON-EMPTY profile id that can't be resolved (deleted profile) still
  // resolves to "no restriction" rather than disabling every tool.
  match enabledToolsForProfile(CloudAgents.Pg.personalScope(userId), "does-not-exist") {
    case Ok(v) -> assertEqual(v, "", "unknown profile id -> no restriction (fail open)")
    case Err(e) -> assertTrue(false, "enabledToolsForProfile failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

test "Network policy resolves and fails closed for unknown profiles" {
  if not live() {
    return
  }
  val me = freshUser("prof-profile-network")
  val userId = me
  val isolated = mustProfile(
    addProfile(
      CloudAgents.Pg.personalScope(userId),
      "isolated",
      "",
      "none",
      "all",
      [],
      [],
      [],
      [],
      "all",
      []
    )
  )

  match profileNetworkPolicy(CloudAgents.Pg.personalScope(userId), isolated.id) {
    case Ok(p) -> assertEqual(p, "none", "profile network policy read back")
    case Err(e) -> assertTrue(false, "policy read failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  // Empty profile -> the deployment default, restricted (default-deny egress; full is an
  // explicit profile opt-in); unknown non-empty -> none (closed).
  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "")
  match profileNetworkPolicy(CloudAgents.Pg.personalScope(userId), "") {
    case Ok(p) -> assertEqual(p, "restricted", "no profile -> restricted network")
    case Err(e) -> assertTrue(false, "policy read failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match profileNetworkPolicy(CloudAgents.Pg.personalScope(userId), "does-not-exist") {
    case Ok(p) -> assertEqual(p, "none", "unknown profile -> isolated (fail closed)")
    case Err(e) -> assertTrue(false, "policy read failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

test "A profile's repository MCP trust is off by default, per profile, owner-only, and reported with the deployment setting" {
  if not live() {
    return
  }
  val userId = freshUser("prof-repo-mcp")
  val sc = CloudAgents.Pg.personalScope(userId)
  val p = mustProfile(addProfile(sc, "mcp-default", "", "none", "selected", [], [], [], [], "all", []))
  val other = mustProfile(addProfile(sc, "mcp-other", "", "none", "selected", [], [], [], [], "all", []))
  match CloudAgents.Repository.profileRepoMcpTrust(sc, p.id) {
    case Ok(b) -> assertFalse(b, "a new profile does not trust the repository's MCP servers")
    case Err(e) -> assertTrue(false, "read failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.Repository.profileRepoMcpTrust(sc, "") {
    case Ok(b) -> assertFalse(b, "no profile: off")
    case Err(e) -> assertTrue(false, "read failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.Repository.profileRepoMcpTrust(sc, "does-not-exist") {
    case Ok(b) -> assertFalse(b, "an unresolved profile: off")
    case Err(e) -> assertTrue(false, "read failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.Repository.setProfileRepoMcpTrust(sc, p.id, true) {
    case Ok(n) -> assertEqualInt(n, 1, "one profile updated")
    case Err(e) -> assertTrue(false, "set failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.Repository.profileRepoMcpTrust(sc, p.id) {
    case Ok(b) -> assertTrue(b, "now on")
    case Err(e) -> assertTrue(false, "read failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match CloudAgents.Repository.profileRepoMcpTrust(sc, other.id) {
    case Ok(b) -> assertFalse(b, "another profile is untouched")
    case Err(e) -> assertTrue(false, "read failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  val stranger = freshUser("prof-repo-mcp-stranger")
  match CloudAgents.Repository.setProfileRepoMcpTrust(CloudAgents.Pg.personalScope(stranger), p.id, false) {
    case Ok(n) -> assertEqualInt(n, 0, "another user cannot change it")
    case Err(e) -> assertTrue(false, "set failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  // Saving the profile itself does not reset the opt-in.
  CloudAgents.Auth.setCurrentUserId(userId)
  match getRepoMcpTrustHandler(p.id) {
    case Ok(j) -> {
      assertTrue(j.contains("\"trust\":true"), "the handler reports it: " + j)
      assertTrue(j.contains("\"deployment\":\"profile\""), "and the default deployment setting: " + j)
      assertTrue(j.contains("\"effective\":true"), "so it is effective: " + j)
    }
    case Err(e) -> assertTrue(false, "handler failed: " + e.message)
  }
  match setRepoMcpTrustHandler("does-not-exist", RepoMcpTrustRequest(trust = true)) {
    case Ok(_) -> assertTrue(false, "an unknown profile is a 404")
    case Err(e) -> assertEqualInt(e.status, 404, "404")
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_REPO_MCP_TRUST", "never")
  match getRepoMcpTrustHandler(p.id) {
    case Ok(j) -> assertTrue(j.contains("\"effective\":false") and j.contains("\"deployment\":\"never\""), "never closes the opt-in: " + j)
    case Err(e) -> assertTrue(false, "handler failed: " + e.message)
  }
  Env.SetEnvironmentVariable("CLOUD_AGENTS_REPO_MCP_TRUST", "")
}
