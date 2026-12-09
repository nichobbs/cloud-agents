@test_module
package CloudAgents.MainTests

import Std.Core
import Std.Testing
import Std.File
import CloudAgents
import CloudAgents.Auth
import CloudAgents.Callbacks
import CloudAgents.Handlers
import CloudAgents.Prompts
import CloudAgents.Repository
import Web
import extern System.Environment as Env

// #1410: a re-cased or re-slashed spelling of the maintenance prefix never reaches a handler
// under ordinary authentication. admitRequest refuses it with a 404 before any credential check
// (so even a request carrying a bearer is refused), without touching the database.
test "admitRequest answers 404 for a re-cased or re-slashed maintenance path (#1410)" {
  val paths: slice[String] = [
    "/API/maintenance/reap",
    "/API/MAINTENANCE/reap",
    "/Api/Maintenance/trigger-jobs",
    "/api/Maintenance",
    "//api/maintenance/reap",
    "/api//maintenance/reap",
    "//API//Maintenance//observe"
  ]
  var i = 0
  while i < paths.length {
    val verdict = CloudAgents.admitRequest("POST", paths[i], "Bearer any-token-value", "", "203.0.113.9", "ua-1410")
    val status = match verdict { case Some(e) -> CloudAgents.refusalResponse(e).status; case None -> 0 }
    assertEqualInt(status, 404, "404 for " + paths[i])
    i = i + 1
  }
}

test "unitResp maps Ok to 204 and Err to the error's own status (#351)" {
  assertEqualInt(unitResp(Ok(value = ())).status, 204, "Ok(Unit) -> 204 No Content")
  assertEqualInt(unitResp(Err(error = Web.badRequest("bad"))).status, 400, "Err(badRequest) -> 400")
  assertEqualInt(unitResp(Err(error = Web.notFound("missing"))).status, 404, "Err(notFound) -> 404")
}

test "jsonStringResp passes a pre-built JSON string through with a 200, maps Err to its status (#351)" {
  assertEqualInt(jsonStringResp(Ok(value = "{\"sessions\":[]}")).status, 200, "Ok(json) -> 200")
  assertEqualInt(jsonStringResp(Err(error = Web.internalError("db down"))).status, 500, "Err(internalError) -> 500")
}

test "badBody returns a 400 bad request (#351)" {
  assertEqualInt(badBody().status, 400, "badBody -> 400")
}

// ── The 15+ per-type *Resp helpers (#351) ────────────────────────────────────
//
// Each one is a hand-written Result[T, Web.ApiError] -> Web.Response mapping
// (Ok -> Web.json(200, v.toJson()), Err -> Web.errorResponse(e)); unlike
// unitResp/jsonStringResp above, none of these had ANY coverage before this
// suite, despite being exactly the "Result -> Response mappings" #351 calls
// out by name. Being hand-duplicated per type (Lyric has no generic
// Result[T,E]->Response helper), each is its own chance for a copy-paste slip
// (wrong status literal, swapped Ok/Err arm, forgotten .toJson()) — so each
// gets its own Ok/Err assertion rather than trusting the pattern once.
//
// Only .status is asserted, matching the two pre-existing tests above: a
// constructed Web.Request is required to read a Response's body via the
// handler pipeline, and Web.Response itself exposes no documented body
// accessor exercised elsewhere in this codebase, so this suite doesn't reach
// for one either.
test "session Resp helpers map Ok to 200 and Err to the error's own status (#351)" {
  assertEqualInt(
    createSessionResp(Ok(value = CreateSessionResponse(sessionId = "s1"))).status,
    200,
    "createSessionResp Ok -> 200"
  )
  assertEqualInt(createSessionResp(Err(error = Web.badRequest("bad"))).status, 400, "createSessionResp Err -> 400")

  assertEqualInt(
    sessionProfileResp(Ok(value = SessionProfileRef(profileId = "p1"))).status,
    200,
    "sessionProfileResp Ok -> 200"
  )
  assertEqualInt(sessionProfileResp(Err(error = Web.notFound("missing"))).status, 404, "sessionProfileResp Err -> 404")

  val noRuns: slice[Run] = []
  assertEqualInt(runListResp(Ok(value = RunList(runs = noRuns))).status, 200, "runListResp Ok -> 200")
  assertEqualInt(runListResp(Err(error = Web.internalError("db down"))).status, 500, "runListResp Err -> 500")

  val repo = SessionRepo(
    id = "r1",
    sessionId = "s1",
    repoUrl = "https://github.com/a/b",
    branch = "main",
    createdAt = "1"
  )
  assertEqualInt(sessionRepoResp(Ok(value = repo)).status, 200, "sessionRepoResp Ok -> 200")
  assertEqualInt(sessionRepoResp(Err(error = Web.badRequest("bad"))).status, 400, "sessionRepoResp Err -> 400")

  val noRepos: slice[SessionRepo] = []
  assertEqualInt(
    sessionRepoListResp(Ok(value = SessionRepoList(repos = noRepos))).status,
    200,
    "sessionRepoListResp Ok -> 200"
  )
  assertEqualInt(
    sessionRepoListResp(Err(error = Web.notFound("missing"))).status,
    404,
    "sessionRepoListResp Err -> 404"
  )
}

// Split one-block-per-helper (#351 follow-up): the combined version failed
// CI with a bare "Common Language Runtime detected an invalid program" — the
// same class of cross-package JIT crash docs/lyric/gotchas.md catalogues
// several instances of (Web.Request construction, a Nat argument crossing a
// package boundary, several record types built off a cross-package pub val
// in one function) — with the "not ok" report naming only the whole test
// block, not which of the 5 helpers actually triggered it. Isolating each
// helper into its own test pinpoints the exact culprit on the next run
// instead of guessing at a fix blind.
test "messageListResp maps Ok to 200 and Err to the error's own status (#351)" {
  val noMessages: slice[Message] = []
  assertEqualInt(
    messageListResp(Ok(value = MessageList(messages = noMessages))).status,
    200,
    "messageListResp Ok -> 200"
  )
  assertEqualInt(messageListResp(Err(error = Web.badRequest("bad"))).status, 400, "messageListResp Err -> 400")
}

// Ok-path coverage for commentResp specifically is narrower than its four
// siblings: constructing a bare `Comment(...)` record here — CloudAgents.
// Repository's own package, imported unqualified exactly like Todo/Message/
// MessageList/CommentList/TodoList right above and below this test, all of
// which construct fine — crashes with a bare "Common Language Runtime
// detected an invalid program" (confirmed in CI; isolating this into its
// own test, split out from the combined block that originally caught it,
// pinned the crash to exactly this one construction). Not investigated
// further to a root cause — same "confirmed empirically, no known trigger
// condition" character as this codebase's other cataloged cross-package
// JIT crashes (docs/lyric/gotchas.md). Verified this doesn't affect
// production: `Comment(...)` is only ever constructed inside its own home
// package (repository.l's rowToComment/addComment) — commentResp itself
// only ever receives an already-built value and calls .toJson() on it, so
// the actual /comments route is unaffected. Reaching addComment here
// instead (to sidestep the crash) needs a live test DB for what's meant to
// be a lightweight Result->Response status-code check — the Err path below
// still exercises that mapping without needing any Comment at all.
test "commentResp maps Err to the error's own status (#351)" {
  assertEqualInt(commentResp(Err(error = Web.notFound("missing"))).status, 404, "commentResp Err -> 404")
}

test "commentListResp maps Ok to 200 and Err to the error's own status (#351)" {
  val noComments: slice[Comment] = []
  assertEqualInt(
    commentListResp(Ok(value = CommentList(comments = noComments))).status,
    200,
    "commentListResp Ok -> 200"
  )
  assertEqualInt(commentListResp(Err(error = Web.internalError("db down"))).status, 500, "commentListResp Err -> 500")
}

test "todoResp maps Ok to 200 and Err to the error's own status (#351)" {
  val todo = Todo(id = "t1", sessionId = "s1", messageId = "", note = "follow up", done = "0", createdAt = "1", status = "pending")
  assertEqualInt(todoResp(Ok(value = todo)).status, 200, "todoResp Ok -> 200")
  assertEqualInt(todoResp(Err(error = Web.badRequest("bad"))).status, 400, "todoResp Err -> 400")
}

test "todoListResp maps Ok to 200 and Err to the error's own status (#351)" {
  val noTodos: slice[Todo] = []
  assertEqualInt(todoListResp(Ok(value = TodoList(todos = noTodos))).status, 200, "todoListResp Ok -> 200")
  assertEqualInt(todoListResp(Err(error = Web.notFound("missing"))).status, 404, "todoListResp Err -> 404")
}

test "prompt Resp helpers map Ok to 200 and Err to the error's own status (#351)" {
  val noPrompts: slice[Prompt] = []
  assertEqualInt(promptListResp(Ok(value = PromptList(prompts = noPrompts))).status, 200, "promptListResp Ok -> 200")
  assertEqualInt(promptListResp(Err(error = Web.internalError("db down"))).status, 500, "promptListResp Err -> 500")

  assertEqualInt(
    renderedPromptResp(Ok(value = RenderedPrompt(rendered = "hi"))).status,
    200,
    "renderedPromptResp Ok -> 200"
  )
  assertEqualInt(renderedPromptResp(Err(error = Web.badRequest("bad"))).status, 400, "renderedPromptResp Err -> 400")

  val noTags: slice[String] = []
  val prompt = Prompt(
    id = "p1",
    userId = "u1",
    name = "n",
    body = "b",
    useCount = "0",
    createdAt = "1",
    updatedAt = "1",
    tags = noTags
  )
  assertEqualInt(promptResp(Ok(value = prompt)).status, 200, "promptResp Ok -> 200")
  assertEqualInt(promptResp(Err(error = Web.notFound("missing"))).status, 404, "promptResp Err -> 404")
}

test "credential/profile Resp helpers map Ok to 200 and Err to the error's own status (#351)" {
  val noCreds: slice[CredentialName] = []
  assertEqualInt(
    credentialNameListResp(Ok(value = CredentialNameList(credentials = noCreds))).status,
    200,
    "credentialNameListResp Ok -> 200"
  )
  assertEqualInt(
    credentialNameListResp(Err(error = Web.internalError("db down"))).status,
    500,
    "credentialNameListResp Err -> 500"
  )

  val noProfiles: slice[Profile] = []
  assertEqualInt(
    profileListResp(Ok(value = ProfileList(profiles = noProfiles))).status,
    200,
    "profileListResp Ok -> 200"
  )
  assertEqualInt(profileListResp(Err(error = Web.badRequest("bad"))).status, 400, "profileListResp Err -> 400")

  val noProfileCreds: slice[String] = []
  val noProfileGrants: slice[String] = []
  val profile = Profile(
    id = "p1",
    userId = "u1",
    name = "n",
    harness = "claude",
    networkPolicy = "full",
    credentialMode = "all",
    credentials = noProfileCreds,
    skillIds = noProfileGrants,
    subagentIds = noProfileGrants,
    mcpServerIds = noProfileGrants,
    toolMode = "all",
    tools = noProfileGrants,
    setupScript = "",
    delegateAllow = "",
    createdAt = "1",
    updatedAt = "1"
  )
  assertEqualInt(profileResp(Ok(value = profile)).status, 200, "profileResp Ok -> 200")
  assertEqualInt(profileResp(Err(error = Web.notFound("missing"))).status, 404, "profileResp Err -> 404")
}

test "webhook Resp helpers map Ok to 200 and Err to the error's own status (#351)" {
  val webhook = Webhook(id = "w1", userId = "u1", url = "https://example.com/hook", createdAt = "1")
  assertEqualInt(webhookResp(Ok(value = webhook)).status, 200, "webhookResp Ok -> 200")
  assertEqualInt(webhookResp(Err(error = Web.badRequest("bad"))).status, 400, "webhookResp Err -> 400")

  val noWebhooks: slice[Webhook] = []
  assertEqualInt(
    webhookListResp(Ok(value = WebhookList(webhooks = noWebhooks))).status,
    200,
    "webhookListResp Ok -> 200"
  )
  assertEqualInt(webhookListResp(Err(error = Web.internalError("db down"))).status, 500, "webhookListResp Err -> 500")

  val noEvents: slice[WebhookEvent] = []
  assertEqualInt(
    webhookEventListResp(Ok(value = WebhookEventList(events = noEvents))).status,
    200,
    "webhookEventListResp Ok -> 200"
  )
  assertEqualInt(
    webhookEventListResp(Err(error = Web.notFound("missing"))).status,
    404,
    "webhookEventListResp Err -> 404"
  )
}

test "MCP-callback Resp helpers map Ok to 200 and Err to the error's own status (#351)" {
  assertEqualInt(
    createPermissionRequestResp(Ok(value = CreatePermissionRequestResponse(id = "pr1", status = "pending"))).status,
    200,
    "createPermissionRequestResp Ok -> 200"
  )
  assertEqualInt(
    createPermissionRequestResp(Err(error = Web.badRequest("bad"))).status,
    400,
    "createPermissionRequestResp Err -> 400"
  )

  assertEqualInt(
    permissionDecisionResp(Ok(value = PermissionDecision(status = "allowed", updatedInputJson = "", note = ""))).status,
    200,
    "permissionDecisionResp Ok -> 200"
  )
  assertEqualInt(
    permissionDecisionResp(Err(error = Web.notFound("missing"))).status,
    404,
    "permissionDecisionResp Err -> 404"
  )

  assertEqualInt(
    createUserQuestionResp(Ok(value = CreateUserQuestionResponse(id = "q1"))).status,
    200,
    "createUserQuestionResp Ok -> 200"
  )
  assertEqualInt(
    createUserQuestionResp(Err(error = Web.internalError("db down"))).status,
    500,
    "createUserQuestionResp Err -> 500"
  )

  assertEqualInt(
    userQuestionAnswerResp(Ok(value = UserQuestionAnswer(status = "answered", answer = "42"))).status,
    200,
    "userQuestionAnswerResp Ok -> 200"
  )
  assertEqualInt(
    userQuestionAnswerResp(Err(error = Web.badRequest("bad"))).status,
    400,
    "userQuestionAnswerResp Err -> 400"
  )
}

test "HealthStatus.toJson() encodes the status field (#346/#360)" {
  assertEqual(
    HealthStatus(status = "Healthy").toJson(),
    "{\"status\":\"Healthy\"}",
    "matches the old hand-rolled shape"
  )
}

// NOT covered here: HealthHandler.handle() / AuthMiddleware.wrap() end-to-end
// against a hand-constructed Web.Request. This was originally blocked by a
// real bug (nichobbs/cloud-agents#354, closed as tracking/doc hygiene, not a
// fix): constructing a Web.Request record (unqualified; with
// `import Std.Collections` for Map, ruled out as the cause by direct test)
// crashed at runtime with a bare "Common Language Runtime detected an
// invalid program" — reproduced twice, isolated to construction itself
// (HealthHandler.handle(req) failed even though it never read a field of
// req). That construction crash is now confirmed fixed as of Lyric.Web
// 0.7.0, this project's current pin (re-tested directly: a fully-populated
// Request now constructs and reads back correctly) — so this end-to-end
// test is now genuinely addable, it just hasn't been written yet. Until it
// is, Handler/Middleware runtime behavior is still exercised only implicitly
// via the real server (scripts/run-api.sh), not by an automated test.
test "isValidPort accepts valid TCP ports" {
  assertTrue(isValidPort("1"), "minimum port")
  assertTrue(isValidPort("8080"), "common port")
  assertTrue(isValidPort("65535"), "maximum port")
}

test "isValidPort rejects invalid values" {
  assertFalse(isValidPort(""), "empty string")
  assertFalse(isValidPort("0"), "port zero")
  assertFalse(isValidPort("65536"), "just above maximum")
  assertFalse(isValidPort("123456"), "six digits")
  assertFalse(isValidPort("80a"), "trailing non-digit")
  assertFalse(isValidPort("-1"), "negative")
  assertFalse(isValidPort(" 80"), "leading space")
}

test "buildInfoBanner prints the file's contents, and is empty when absent (#1342)" {
  val path = "tests/fixtures/build-info-sample.txt"
  val banner = buildInfoBanner(path)
  assertTrue(banner.startsWith("build-info:\n"), "banner header")
  assertTrue(banner.contains("lyric: 9.8.7"), "file contents included")
  assertEqual(buildInfoBanner("tests/fixtures/no-such-build-info.txt"), "", "absent file -> empty banner")
}

// ── The security-events prune route (#1393) ─────────────────────────────────
//
// `POST /api/maintenance/prune-security-events` is registered inline in `main()`
// (there is no router seam a test can build or dispatch through, and a
// `Web.Request` cannot be constructed here), so these cover the two halves
// separately: the registration is pinned against the source text of `main.l`,
// and the admission decision the route gets (`admitRequest`, which the auth
// middleware calls for every request) is driven for real. The handler's own
// behaviour over a live database is `tests/security_events_store_tests.l`.

val pruneRoutePath = "/api/maintenance/prune-security-events"

func occurrences(text: in String, needle: in String): Int {
  var n = 0
  var from = 0
  val len = needle.length.toInt()
  val total = text.length.toInt()
  while from + len <= total {
    if text.substring(from, len) == needle {
      n = n + 1
      from = from + len
    } else {
      from = from + 1
    }
  }
  return n
}

func mainSource(): String {
  return match Std.File.readText("src/main.l") {
    case Ok(t) -> t
    case Err(_) -> panic("src/main.l must be readable from the repository root")
  }
}

func refusalStatus(r: in Option[Web.ApiError]): Int {
  return match r {
    case None -> 0
    case Some(e) -> e.status
  }
}

test "the prune route is registered exactly once, as a POST, to the prune handler (#1393)" {
  val src = mainSource()
  assertEqualInt(
    occurrences(src, "Web.addPost(router, \"" + pruneRoutePath + "\", RoutePruneSecurityEvents())"),
    1,
    "one POST registration"
  )
  assertEqualInt(occurrences(src, "\"" + pruneRoutePath + "\""), 1, "the path appears once: no GET or DELETE twin (a GET must not change state)")
  assertTrue(
    src.contains("impl Web.Handler for RoutePruneSecurityEvents {\n  func handle(req: in Web.Request): Web.Response {\n    return jsonStringResp(CloudAgents.SecurityEvents.pruneHandler())"),
    "the route's handler is the operator-only prune handler"
  )
}

test "the prune route takes the maintenance authentication (#1393)" {
  assertTrue(CloudAgents.Auth.isMaintenanceRoute(pruneRoutePath), "a /api/maintenance route, so never an OAuth identity or open mode")
}

test "the prune route refuses every credential but the maintenance token (#1393)" {
  val maintToken = "MAINT-TOKEN-FIXTURE-0123456789-main-tests-aaaa"
  val opToken = "OP-FIXTURE-main-tests"
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", opToken)
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MAINTENANCE_TOKEN", maintToken)
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MAINTENANCE_ALLOW_OPERATOR_TOKEN", "")
  val src = "203.0.113.77"
  val anonymous = refusalStatus(admitRequest("POST", pruneRoutePath, "", "", src, "poller/1"))
  val wrong = refusalStatus(admitRequest("POST", pruneRoutePath, "Bearer WRONG-FIXTURE", "", src, "poller/1"))
  val operator = refusalStatus(admitRequest("POST", pruneRoutePath, "Bearer " + opToken, "", src, "poller/1"))
  val oauthShaped = refusalStatus(admitRequest("POST", pruneRoutePath, "Bearer gho_notarealtoken", "", src, "poller/1"))
  Env.SetEnvironmentVariable("CLOUD_AGENTS_API_TOKEN", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MAINTENANCE_TOKEN", "")
  assertEqualInt(anonymous, 401, "anonymous is refused")
  assertEqualInt(wrong, 401, "a wrong bearer is refused")
  assertEqualInt(operator, 401, "the operator token is refused while a maintenance token is configured")
  assertEqualInt(oauthShaped, 401, "a GitHub-shaped bearer is refused (no OAuth identity on maintenance routes)")
}
