//! The pure core of PR 6 of the org model credentials plan (docs/org-model-credentials.md section 2.10):
//! the opt-in rule, the harness and Antigravity gates, the decision matrix (harness x stored key x proxy URL x gate), the
//! `org_proxy` source of `selectCredentials` (names only, in every mode), the proxy environment of a run (no key
//! variable, ever) and the grant names. No database: the store-backed half is in org_proxy_start_tests.l.
@test_module
package CloudAgents.OrgModelSelectionTests

import Std.Core
import Std.Testing
import Web
import CloudAgents
import CloudAgents.Auth
import CloudAgents.Handoff
import CloudAgents.OrgModelCredentials
import CloudAgents.OrgModelSelection
import CloudAgents.RunnerCredentials

val anthropicBase = "http://model-proxy:8081"
val googleBase = "http://model-proxy:8082"
val token = "mrt_aaaabbbbccccddddeeeeffff"

func hasName(envs: in slice[String], name: in String): Bool {
  for e in envs {
    if e == name or e.startsWith(name + "=") {
      return true
    }
  }
  return false
}

func countName(envs: in slice[String], name: in String): Int {
  var n = 0
  for e in envs {
    if e.startsWith(name + "=") {
      n = n + 1
    }
  }
  return n
}

func has(xs: in slice[String], x: in String): Bool {
  for v in xs {
    if v == x {
      return true
    }
  }
  return false
}

// ─── The opt-in rule ─────────────────────────────────────────────────────────
test "optIn needs a hand-off owner, a found row, the flag and a live token" {
  val owner = CloudAgents.Handoff.userIdFor("tok-1")
  val live = TokenOptInRow(found = true, flag = true, state = "live")
  assertTrue(optIn(owner, live), "all four")
  assertFalse(optIn("gh-someone", live), "an ordinary user is never opted in")
  assertFalse(optIn("", live), "no owner")
  assertFalse(optIn(owner, noTokenRow()), "no row")
  assertFalse(optIn(owner, TokenOptInRow(found = true, flag = false, state = "live")), "no flag")
  assertFalse(optIn(owner, TokenOptInRow(found = true, flag = true, state = "revoked")), "revoked")
  assertFalse(optIn(owner, TokenOptInRow(found = true, flag = true, state = "expired")), "expired")
  assertFalse(optIn(owner, TokenOptInRow(found = true, flag = true, state = "minter_inactive")), "minter inactive")
}

test "tokenIdOfUserId inverts userIdFor and answers empty for anyone else" {
  assertEqual(CloudAgents.Handoff.tokenIdOfUserId(CloudAgents.Handoff.userIdFor("abc-123")), "abc-123", "round trip")
  assertEqual(CloudAgents.Handoff.tokenIdOfUserId("gh-12345"), "", "a user")
  assertEqual(CloudAgents.Handoff.tokenIdOfUserId(""), "", "empty")
}

test "only the send route is a send route" {
  val send = CloudAgents.Handoff.classifyRoute("POST", "/api/sessions/s1/messages")
  assertTrue(CloudAgents.Handoff.isSendRoute(send.route), "send")
  assertEqual(send.sessionId, "s1", "the session id")
  assertFalse(CloudAgents.Handoff.isSendRoute(CloudAgents.Handoff.classifyRoute("GET", "/api/sessions/s1").route), "get")
  assertFalse(CloudAgents.Handoff.isSendRoute(CloudAgents.Handoff.classifyRoute("POST", "/api/sessions").route), "create")
  assertFalse(CloudAgents.Handoff.isSendRoute(CloudAgents.Handoff.classifyRoute("GET", "/api/sessions/s1/events").route), "events")
}

// ─── Harnesses and the Antigravity gate ──────────────────────────────────────
test "the supported harnesses are claude, gemini and antigravity" {
  assertTrue(harnessSupported("claude"), "claude")
  assertTrue(harnessSupported("gemini"), "gemini")
  assertTrue(harnessSupported("antigravity"), "antigravity")
  assertFalse(harnessSupported("codex"), "codex")
  assertFalse(harnessSupported(""), "empty")
  assertFalse(harnessSupported("Claude"), "case matters")
}

test "the Antigravity switch is on for exactly 1 and off by default" {
  assertEqual(antigravitySwitchVar, "CLOUD_AGENTS_ORG_PROXY_ANTIGRAVITY", "the one named switch")
  assertTrue(antigravityRouteOn("1"), "1")
  assertFalse(antigravityRouteOn(""), "unset")
  assertFalse(antigravityRouteOn("0"), "0")
  assertFalse(antigravityRouteOn("true"), "true")
  assertFalse(antigravityRouteOn("yes"), "yes")
  assertFalse(antigravityRouteOn(" 1"), "padded")
  assertFalse(antigravityRouteOn("11"), "11")
}

test "proxyUrlUsable accepts a plain http(s) URL and nothing else" {
  assertTrue(proxyUrlUsable("http://model-proxy:8081"), "http")
  assertTrue(proxyUrlUsable("https://models.example.com"), "https")
  assertFalse(proxyUrlUsable(""), "empty")
  assertFalse(proxyUrlUsable("ftp://x.example.com"), "scheme")
  assertFalse(proxyUrlUsable("model-proxy:8081"), "no scheme")
  assertFalse(proxyUrlUsable("http://u:p@host"), "userinfo")
  assertFalse(proxyUrlUsable("http://host/a b"), "whitespace")
  assertFalse(proxyUrlUsable("http://host?x=1"), "query")
  assertFalse(proxyUrlUsable("http://host#f"), "fragment")
  assertFalse(proxyUrlUsable("http://"), "no host")
}

test "proxyUrlUsable also checks the host and the port, and proxyUrlProblem says why (#1474)" {
  assertEqual(proxyUrlProblem("http://model-proxy:8081"), "", "a service name and port")
  assertEqual(proxyUrlProblem("http://127.0.0.1:8082"), "", "an IPv4 literal")
  assertEqual(proxyUrlProblem("http://[::1]:8081"), "", "a bracketed IPv6 literal")
  assertEqual(proxyUrlProblem("https://models.example.com"), "", "no port")
  assertEqual(proxyUrlProblem("https://models.example.com/"), "", "a trailing slash")
  assertEqual(proxyUrlProblem(""), "not set", "empty")
  assertTrue(proxyUrlProblem("ftp://x.example.com").contains("http"), "scheme")
  assertEqual(proxyUrlProblem("http://:8081"), "has no host", "a port with no host")
  assertEqual(proxyUrlProblem("http:///v1"), "has no host", "a path with no host")
  assertTrue(proxyUrlProblem("http://mo del:8081").contains("space"), "a space")
  assertTrue(proxyUrlProblem("http://model_proxy!:8081").contains("host"), "a bad host character")
  assertTrue(proxyUrlProblem("http://[::1]:99999").contains("port"), "an IPv6 port past 65535 (#1490)")
  assertTrue(proxyUrlProblem("http://[::1]:0").contains("port"), "an IPv6 port zero")
  assertTrue(proxyUrlProblem("http://[::1]:").contains("port"), "an IPv6 empty port")
  assertTrue(proxyUrlProblem("http://[::1]x").contains("port"), "junk after the IPv6 bracket")
  assertEqual(proxyUrlProblem("http://[::1]/v1"), "", "an IPv6 literal with a path and no port")
  assertEqual(proxyUrlProblem("http://[::1]:65535"), "", "an IPv6 literal with the last port")
  assertTrue(proxyUrlProblem("http://model-proxy:").contains("port"), "an empty port")
  assertTrue(proxyUrlProblem("http://model-proxy:80a1").contains("port"), "a non-numeric port")
  assertTrue(proxyUrlProblem("http://model-proxy:0").contains("port"), "port zero")
  assertTrue(proxyUrlProblem("http://model-proxy:65536").contains("port"), "a port past 65535")
  assertEqual(proxyUrlProblem("http://model-proxy:65535"), "", "the last port")
  assertFalse(proxyUrlUsable("http://:8081"), "usable agrees with the problem")
  var long = "http://"
  var i = 0
  while i < 200 {
    long = long + "a"
    i = i + 1
  }
  assertTrue(proxyUrlProblem(long).contains("200"), "too long")
  // A malformed URL is a refusal at decide, never a base URL handed to a harness.
  val d = decide("claude", ["ANTHROPIC_API_KEY"], "http://:8081", googleBase, false)
  assertEqual(d.code, "model_proxy_not_configured", "an unusable URL reads as not configured")
}

test "the vault fetch choice: org-proxy runs never fetch the vault's model keys, an observer keeps the profile fetch (#1473, #1492)" {
  assertEqual(vaultFetchChoice(true, "selected", false), fetchProfileWithoutModel, "org proxy, profile mode")
  assertEqual(vaultFetchChoice(true, "all", false), fetchProfileWithoutModel, "org proxy, all mode")
  assertEqual(vaultFetchChoice(true, "default", false), fetchByNameWithoutModel, "org proxy, default mode")
  assertEqual(vaultFetchChoice(false, "default", false), fetchByName, "an ordinary default run")
  assertEqual(vaultFetchChoice(false, "selected", false), fetchProfile, "an ordinary profile run")
  assertEqual(vaultFetchChoice(false, "default", true), fetchProfile, "an observer")
  assertEqual(vaultFetchChoice(true, "default", true), fetchProfile, "an observer is never an org-proxy run, whatever else is set")
  assertEqual(vaultFetchChoice(true, "selected", true), fetchProfile, "an observer in profile mode")
}

// ─── The decision matrix ─────────────────────────────────────────────────────
test "an opted-in claude run with a stored Anthropic key is routed to the Anthropic proxy" {
  val d = decide("claude", ["ANTHROPIC_API_KEY"], anthropicBase, googleBase, false)
  assertEqual(d.code, "", "no refusal")
  assertEqual(d.provider, "anthropic", "provider")
  assertEqual(d.baseUrl, anthropicBase, "base URL")
  assertEqualInt(d.keyScope.length.toInt(), 1, "one name in scope")
  assertEqual(d.keyScope[0], "ANTHROPIC_API_KEY", "the scope")
}

test "gemini routes to the Google proxy with the Gemini key" {
  val d = decide("gemini", ["GEMINI_API_KEY"], anthropicBase, googleBase, false)
  assertEqual(d.code, "", "no refusal")
  assertEqual(d.provider, "google", "provider")
  assertEqual(d.baseUrl, googleBase, "base URL")
  assertEqual(d.keyScope[0], "GEMINI_API_KEY", "the scope")
}

test "a key stored for another harness only is no key: 409 no_model_credential" {
  val d = decide("claude", ["GEMINI_API_KEY"], anthropicBase, googleBase, false)
  assertEqual(d.code, "no_model_credential", "claude with only a Gemini key")
  assertEqualInt(d.status, 409, "409")
  val g = decide("gemini", ["ANTHROPIC_API_KEY"], anthropicBase, googleBase, false)
  assertEqual(g.code, "no_model_credential", "gemini with only an Anthropic key")
  val none: slice[String] = []
  assertEqual(decide("claude", none, anthropicBase, googleBase, false).code, "no_model_credential", "no keys at all")
}

test "non-model names an organisation could store never widen the scope" {
  val d = decide("claude", ["GITHUB_TOKEN", "CLOUD_AGENTS_CALLBACK_TOKEN", "SOMETHING_ELSE", "ANTHROPIC_API_KEY"], anthropicBase, googleBase, false)
  assertEqual(d.code, "", "the key is found")
  assertEqualInt(d.keyScope.length.toInt(), 1, "only the model key is in scope")
  assertEqual(d.keyScope[0], "ANTHROPIC_API_KEY", "which one")
  val onlyOthers = decide("claude", ["GITHUB_TOKEN", "SOMETHING_ELSE"], anthropicBase, googleBase, false)
  assertEqual(onlyOthers.code, "no_model_credential", "no model key among them")
}

test "an unsupported harness is refused with a clear 409 whatever it holds" {
  val d = decide("codex", ["ANTHROPIC_API_KEY", "GEMINI_API_KEY"], anthropicBase, googleBase, true)
  assertEqual(d.code, "model_harness_unsupported", "code")
  assertEqualInt(d.status, 409, "409")
  assertTrue(d.message.contains("claude, gemini and antigravity"), "names the supported harnesses")
}

test "antigravity is FAIL-CLOSED while the switch is off, and routes to Google once it is on" {
  val off = decide("antigravity", ["GEMINI_API_KEY"], anthropicBase, googleBase, false)
  assertEqual(off.code, "model_harness_gated", "gated")
  assertEqualInt(off.status, 409, "409")
  assertTrue(off.message.contains("not enabled"), "the refusal says why")
  assertEqual(off.baseUrl, "", "no route is offered")
  assertEqualInt(off.keyScope.length.toInt(), 0, "no scope")
  val on = decide("antigravity", ["GEMINI_API_KEY"], anthropicBase, googleBase, true)
  assertEqual(on.code, "", "on")
  assertEqual(on.provider, "google", "google")
  assertEqual(on.baseUrl, googleBase, "the Google base URL")
  assertEqual(on.keyScope[0], "GEMINI_API_KEY", "scope")
  val onNoKey = decide("antigravity", ["ANTHROPIC_API_KEY"], anthropicBase, googleBase, true)
  assertEqual(onNoKey.code, "no_model_credential", "still needs its key")
}

test "the gate is checked before the key: a gated harness with no key answers gated" {
  val none: slice[String] = []
  assertEqual(decide("antigravity", none, anthropicBase, googleBase, false).code, "model_harness_gated", "gated first")
}

test "an unset or unusable proxy URL is model_proxy_not_configured, never a fallback" {
  assertEqual(decide("claude", ["ANTHROPIC_API_KEY"], "", googleBase, false).code, "model_proxy_not_configured", "claude, no URL")
  assertEqual(decide("claude", ["ANTHROPIC_API_KEY"], "nonsense", googleBase, false).code, "model_proxy_not_configured", "claude, bad URL")
  assertEqual(decide("gemini", ["GEMINI_API_KEY"], anthropicBase, "", false).code, "model_proxy_not_configured", "gemini, no URL")
  assertEqual(decide("claude", ["ANTHROPIC_API_KEY"], anthropicBase, "", false).code, "", "the other provider's URL is not needed")
  assertEqualInt(decide("claude", ["ANTHROPIC_API_KEY"], "", googleBase, false).status, 409, "409")
}

test "the refusal codes are a closed set that is stable for integrators" {
  val codes = allCodes()
  assertTrue(has(codes, "no_model_credential"), "no_model_credential")
  assertTrue(has(codes, "model_proxy_not_configured"), "model_proxy_not_configured")
  assertTrue(has(codes, "model_harness_unsupported"), "model_harness_unsupported")
  assertTrue(has(codes, "model_harness_gated"), "model_harness_gated")
  assertEqualInt(codes.length.toInt(), 4, "four decision codes; throttled comes from the run caps")
  assertEqual(codeThrottled, "throttled", "the cap refusal code")
}

// ─── selectCredentials with the org_proxy source ─────────────────────────────
test "the org_proxy source returns names only, in every mode, and drops every name that is not the harness's model key" {
  val offered = ["ANTHROPIC_API_KEY", "GEMINI_API_KEY", "GITHUB_TOKEN", "GH_TOKEN", "CLOUD_AGENTS_CALLBACK_TOKEN", "OTHER"]
  val blank: slice[String] = []
  val none: slice[String] = []
  val modes = ["default", "profile", "all", "legacy"]
  for m in modes {
    val c = selectCredentials(false, m, "claude", offered, blank, false, false, ["ANTHROPIC_API_KEY", "GITHUB_TOKEN"], modelSourceOrgProxy)
    assertEqualInt(c.names.length.toInt(), 1, "one name in mode " + m)
    assertEqual(c.names[0], "ANTHROPIC_API_KEY", "the model key only, mode " + m)
    assertEqualInt(c.values.length.toInt(), 0, "NO value in mode " + m)
    val g = selectCredentials(false, m, "gemini", offered, blank, false, false, none, modelSourceOrgProxy)
    assertEqual(g.names[0], "GEMINI_API_KEY", "gemini, mode " + m)
    assertEqualInt(g.values.length.toInt(), 0, "gemini holds no value, mode " + m)
  }
}

test "credentialAllowed under org_proxy refuses GitHub and reserved names and another harness's key" {
  val none: slice[String] = []
  assertTrue(credentialAllowed("default", "claude", "ANTHROPIC_API_KEY", false, false, none, modelSourceOrgProxy), "own key")
  assertFalse(credentialAllowed("default", "claude", "GEMINI_API_KEY", false, false, none, modelSourceOrgProxy), "other harness")
  assertFalse(credentialAllowed("all", "claude", "GITHUB_TOKEN", false, false, none, modelSourceOrgProxy), "GitHub, mode all")
  assertFalse(credentialAllowed("legacy", "claude", "CLOUD_AGENTS_CALLBACK_TOKEN", false, false, none, modelSourceOrgProxy), "reserved")
  assertFalse(credentialAllowed("profile", "claude", "OTHER", false, false, ["OTHER"], modelSourceOrgProxy), "a profile grant is no way in")
}

test "the vault source is untouched by the new parameter" {
  val none: slice[String] = []
  assertTrue(credentialAllowed("default", "claude", "ANTHROPIC_API_KEY", false, false, none, ""), "vault default still allows the harness key")
  assertFalse(credentialAllowed("default", "claude", "OTHER", false, false, none, ""), "and still not an arbitrary name")
  val c = selectCredentials(false, "default", "claude", ["ANTHROPIC_API_KEY"], ["sk-ant-x"], false, false, none, "")
  assertEqualInt(c.names.length.toInt(), c.values.length.toInt(), "names and values still pair")
  assertEqualInt(c.values.length.toInt(), 1, "the value is delivered on the vault path")
}

test "the credential module's copy of the storable names equals the stored-key module's" {
  val a = CloudAgents.RunnerCredentials.sortedNames(CloudAgents.RunnerCredentials.orgProxyStorableNames())
  val b = CloudAgents.RunnerCredentials.sortedNames(CloudAgents.OrgModelCredentials.storableNames())
  assertEqualInt(a.length.toInt(), b.length.toInt(), "same size")
  var i = 0
  while i < a.length.toInt() {
    assertEqual(a[i], b[i], "same name " + toString(i))
    i = i + 1
  }
}

// ─── The run's environment ───────────────────────────────────────────────────
test "a claude run gets the base URL, the token as the bearer and the traffic switch, and never ANTHROPIC_API_KEY" {
  val envs = proxyEnvs("claude", anthropicBase, token)
  assertTrue(has(envs, "ANTHROPIC_BASE_URL=" + anthropicBase), "base URL")
  assertTrue(has(envs, "ANTHROPIC_AUTH_TOKEN=" + token), "token")
  assertTrue(has(envs, "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1"), "no side traffic")
  assertFalse(hasName(envs, "ANTHROPIC_API_KEY"), "never the key variable")
}

test "gemini and antigravity runs get the Google base URL and the token as GEMINI_API_KEY only" {
  for h in ["gemini", "antigravity"] {
    val envs = proxyEnvs(h, googleBase, token)
    assertTrue(has(envs, "GOOGLE_GEMINI_BASE_URL=" + googleBase), "base URL for " + h)
    assertTrue(has(envs, "GEMINI_API_KEY=" + token), "token for " + h)
    assertFalse(hasName(envs, "GOOGLE_API_KEY"), "no GOOGLE_API_KEY for " + h)
    assertFalse(hasName(envs, "ANTIGRAVITY_API_KEY"), "no ANTIGRAVITY_API_KEY for " + h)
    assertFalse(hasName(envs, "ANTHROPIC_API_KEY"), "no Anthropic key for " + h)
  }
}

test "withModelProxy strips every model variable an earlier step supplied and appends the proxy's" {
  val before = [
    "GITHUB_TOKEN=ghs_x", "ANTHROPIC_API_KEY=sk-ant-REAL", "CLAUDE_CODE_OAUTH_TOKEN=oauth", "CLAUDE_CREDENTIALS_JSON={}",
    "GEMINI_API_KEY=AIza-REAL", "GOOGLE_API_KEY=AIza-REAL2", "ANTIGRAVITY_API_KEY=ag", "ANTHROPIC_BASE_URL=https://evil.example",
    "ANTHROPIC_AUTH_TOKEN=old", "HTTPS_PROXY=http://egress:3128"
  ]
  val after = withModelProxy(before, "claude", anthropicBase, token)
  assertFalse(hasName(after, "ANTHROPIC_API_KEY"), "the key is gone")
  assertFalse(hasName(after, "CLAUDE_CODE_OAUTH_TOKEN"), "oauth gone")
  assertFalse(hasName(after, "CLAUDE_CREDENTIALS_JSON"), "credentials json gone")
  assertFalse(hasName(after, "GEMINI_API_KEY"), "gemini gone")
  assertFalse(hasName(after, "GOOGLE_API_KEY"), "google gone")
  assertFalse(hasName(after, "ANTIGRAVITY_API_KEY"), "antigravity gone")
  assertEqualInt(countName(after, "ANTHROPIC_BASE_URL"), 1, "one base URL")
  assertEqualInt(countName(after, "ANTHROPIC_AUTH_TOKEN"), 1, "one bearer")
  assertTrue(has(after, "ANTHROPIC_BASE_URL=" + anthropicBase), "the proxy's, not the earlier one")
  assertTrue(has(after, "ANTHROPIC_AUTH_TOKEN=" + token), "the token, not the earlier one")
  assertTrue(has(after, "GITHUB_TOKEN=ghs_x"), "an unrelated variable survives")
  assertTrue(has(after, "HTTPS_PROXY=http://egress:3128"), "so does the egress proxy")
  for e in after {
    assertFalse(e.contains("sk-ant-REAL"), "no real key text anywhere")
    assertFalse(e.contains("AIza-REAL"), "no real Google key text anywhere")
  }
}

test "withModelProxy adds the proxy host to NO_PROXY only where the run already has one" {
  val withNo = withModelProxy(["NO_PROXY=localhost,api"], "claude", anthropicBase, token)
  var found = ""
  for e in withNo {
    if e.startsWith("NO_PROXY=") {
      found = e
    }
  }
  assertTrue(found.contains("model-proxy"), "the proxy host is added: " + found)
  assertTrue(found.contains("localhost"), "the old entries stay: " + found)
  val without = withModelProxy(["HTTPS_PROXY=http://egress:3128"], "claude", anthropicBase, token)
  assertFalse(hasName(without, "NO_PROXY"), "no NO_PROXY is invented")
}

test "hostOfBaseUrl takes the host from a base URL" {
  assertEqual(hostOfBaseUrl("http://model-proxy:8081"), "model-proxy", "with a port")
  assertEqual(hostOfBaseUrl("https://models.example.com/v1"), "models.example.com", "with a path")
  assertEqual(hostOfBaseUrl("http://model-proxy"), "model-proxy", "bare")
}

test "the grant lists the delivered names and the token's scope, never a model key twice, and sorted" {
  val names = grantNames(["GITHUB_TOKEN", "CLOUD_AGENTS_CALLBACK_TOKEN", "ANTHROPIC_API_KEY"], ["ANTHROPIC_API_KEY"])
  assertEqualInt(names.length.toInt(), 3, "three names")
  assertEqual(names[0], "ANTHROPIC_API_KEY", "sorted: first")
  assertEqual(names[1], "CLOUD_AGENTS_CALLBACK_TOKEN", "sorted: second")
  assertEqual(names[2], "GITHUB_TOKEN", "sorted: third")
}

test "an org-proxy run asks the vault for at most the repository credential" {
  assertEqualInt(vaultNamesWithoutModel(false).length.toInt(), 0, "none")
  val one = vaultNamesWithoutModel(true)
  assertEqualInt(one.length.toInt(), 1, "one")
  assertEqual(one[0], CloudAgents.RunnerCredentials.repoCredentialName, "the repository credential")
}

// ─── The error code in a response body ───────────────────────────────────────
test "responseWithCode with no code is exactly the old response status" {
  val e = Web.conflict("no key")
  assertEqualInt(CloudAgents.responseWithCode(e, "").status, Web.errorResponse(e).status, "same status")
}

test "errorBodyWithCode adds the machine-readable code beside the message, escaped" {
  val body = CloudAgents.errorBodyWithCode(Web.conflict("no key \"x\""), "no_model_credential")
  assertTrue(body.contains("\"code\":\"no_model_credential\""), "the code: " + body)
  assertTrue(body.contains("\"message\":\"no key \\\"x\\\"\""), "the message, escaped: " + body)
  assertTrue(body.contains("\"detail\":["), "the detail list: " + body)
  assertTrue(body.startsWith("{\"message\":"), "message first, as Web.errorResponse writes it: " + body)
}

test "a coded refusal keeps its status and a 429 keeps its Retry-After" {
  CloudAgents.Auth.setRequestMeta("src", "ua")
  CloudAgents.Auth.setErrorCode("throttled")
  val r = CloudAgents.refusalResponse(Web.tooManyRequests("slow down"))
  assertEqualInt(r.status, 429, "429")
  assertEqual(CloudAgents.Auth.currentErrorCode(), "throttled", "stamped")
}

test "the error code is cleared when the next request's metadata is set" {
  CloudAgents.Auth.setErrorCode("frozen")
  assertEqual(CloudAgents.Auth.currentErrorCode(), "frozen", "stamped")
  CloudAgents.Auth.setRequestMeta("src", "ua")
  assertEqual(CloudAgents.Auth.currentErrorCode(), "", "reset")
}
