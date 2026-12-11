//! The pure request policy of the model proxy (CloudAgents.ModelProxy, docs/org-model-credentials.md
//! sections 2.11.5 and 2.11.6): request-target hygiene, the route table per provider, the header
//! policy, reading the token, and the refusal table and error bodies. Offline.
@test_module
package CloudAgents.ModelProxyTests

import Std.Core
import Std.Json
import Std.Testing
import CloudAgents.ModelProxy

func route(provider: in String, method: in String, target: in String): String {
  return match checkRoute(provider, method, target) {
    case Ok(_) -> "ok"
    case Err(code) -> code
  }
}

func target(t: in String): String {
  return match checkTarget(t) {
    case Ok(_) -> "ok"
    case Err(code) -> code
  }
}

func tok(provider: in String, value: in String): String {
  return match tokenFromHeader(provider, value) {
    case Ok(t) -> t
    case Err(code) -> code
  }
}

func headers(provider: in String, names: in slice[String]): String {
  return match checkHeaders(provider, names) {
    case Ok(_) -> "ok"
    case Err(code) -> code
  }
}

func repeat(piece: in String, times: in Int): String {
  var s = ""
  var i = 0
  while i < times {
    s = s + piece
    i = i + 1
  }
  return s
}

val goodToken = "mrt_0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

test "request target hygiene: origin form only, no encoding, traversal or control characters" {
  assertEqual(target("/v1/messages"), "ok", "plain")
  assertEqual(target("/v1/messages?beta=true"), "ok", "with a query")
  assertEqual(target(""), "not_origin_form", "empty")
  assertEqual(target("v1/messages"), "not_origin_form", "no leading slash")
  assertEqual(target("http://example.com/v1/messages"), "not_origin_form", "absolute form")
  assertEqual(target("https://example.com/"), "not_origin_form", "absolute https")
  assertEqual(target("//evil.example/v1/messages"), "not_origin_form", "network-path reference")
  assertEqual(target("/v1/%6dessages"), "bad_character", "percent encoding")
  assertEqual(target("/v1/../v1/messages"), "bad_character", "traversal")
  assertEqual(target("/v1//messages"), "bad_character", "repeated slash")
  assertEqual(target("/v1\\messages"), "bad_character", "backslash")
  assertEqual(target("/v1/messages;x=1"), "bad_character", "semicolon")
  assertEqual(target("/v1/messages#frag"), "bad_character", "fragment")
  assertEqual(target("/v1/mess ages"), "bad_character", "space")
  assertEqual(target("/v1/messages\n"), "bad_character", "newline")
  assertEqual(target("/v1/messagés"), "bad_character", "non-ASCII")
  assertEqual(target("/" + repeat("a", 512)), "too_long", "513 bytes")
  assertEqual(target("/" + repeat("a", 511)), "ok", "512 bytes")
}

test "Anthropic routes: the three listed calls and nothing else" {
  assertEqual(route("anthropic", "POST", "/v1/messages"), "ok", "messages")
  assertEqual(route("anthropic", "POST", "/v1/messages?beta=true"), "ok", "the beta query")
  assertEqual(route("anthropic", "POST", "/v1/messages/count_tokens"), "ok", "count_tokens")
  assertEqual(route("anthropic", "POST", "/v1/messages/count_tokens?beta=true"), "ok", "count_tokens beta")
  assertEqual(route("anthropic", "GET", "/v1/models"), "ok", "models")
  assertEqual(route("anthropic", "GET", "/v1/models?limit=100&before_id=abc&after_id=def"), "ok", "paging query")
  assertEqual(route("anthropic", "GET", "/v1/models?limit=1"), "ok", "limit")
  assertEqual(route("anthropic", "GET", "/v1/messages"), "method_not_allowed", "wrong method for messages")
  assertEqual(route("anthropic", "POST", "/v1/models"), "method_not_allowed", "wrong method for models")
  assertEqual(route("anthropic", "POST", "/v1/messages/batches"), "path_not_allowed", "batches")
  assertEqual(route("anthropic", "GET", "/v1/messages/batches"), "path_not_allowed", "batches list")
  assertEqual(route("anthropic", "GET", "/v1/files"), "path_not_allowed", "files")
  assertEqual(route("anthropic", "POST", "/v1/files"), "path_not_allowed", "file upload")
  assertEqual(route("anthropic", "GET", "/v1/organizations/members"), "path_not_allowed", "admin")
  assertEqual(route("anthropic", "GET", "/v1/models/claude-x"), "path_not_allowed", "a single model is not on the list")
  assertEqual(route("anthropic", "POST", "/v1/messages/"), "path_not_allowed", "trailing slash")
  assertEqual(route("anthropic", "POST", "/V1/messages"), "path_not_allowed", "path is case sensitive")
  assertEqual(route("anthropic", "POST", "/v1beta/models/x:generateContent"), "path_not_allowed", "the other provider's path")
  assertEqual(route("anthropic", "POST", "/upload/v1/messages"), "path_not_allowed", "upload")
}

test "Google routes: the four model actions on a plain model name, and the listing" {
  assertEqual(route("google", "POST", "/v1beta/models/gemini-2.5-pro:generateContent"), "ok", "generateContent")
  assertEqual(route("google", "POST", "/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse"), "ok", "streaming with alt=sse")
  assertEqual(route("google", "POST", "/v1beta/models/gemini-2.5-pro:countTokens"), "ok", "countTokens")
  assertEqual(route("google", "POST", "/v1beta/models/text-embedding.004:embedContent"), "ok", "embedContent and dots")
  assertEqual(route("google", "GET", "/v1beta/models"), "ok", "listing")
  assertEqual(route("google", "POST", "/v1beta/models/gemini-2.5-pro:batchEmbedContents"), "path_not_allowed", "another action")
  assertEqual(route("google", "POST", "/v1beta/models/gemini-2.5-pro:generateAnswer"), "path_not_allowed", "another action")
  assertEqual(route("google", "POST", "/v1beta/models/gemini-2.5-pro"), "path_not_allowed", "no action")
  assertEqual(route("google", "POST", "/v1beta/models/:generateContent"), "path_not_allowed", "no model")
  assertEqual(route("google", "POST", "/v1beta/models/a/b:generateContent"), "path_not_allowed", "a slash in the model name cannot be a name")
  assertEqual(route("google", "POST", "/v1beta/models/gemini pro:generateContent"), "bad_target", "a space")
  assertEqual(route("google", "POST", "/v1beta/models/gem$ini:generateContent"), "path_not_allowed", "a model name outside the pattern")
  assertEqual(route("google", "GET", "/v1beta/models/gemini-2.5-pro:generateContent"), "method_not_allowed", "GET on an action")
  assertEqual(route("google", "POST", "/v1beta/models"), "method_not_allowed", "POST on the listing")
  assertEqual(route("google", "GET", "/v1beta/files"), "path_not_allowed", "files")
  assertEqual(route("google", "POST", "/upload/v1beta/files"), "path_not_allowed", "upload")
  assertEqual(route("google", "GET", "/v1beta/cachedContents"), "path_not_allowed", "cachedContents")
  assertEqual(route("google", "GET", "/v1beta/tunedModels"), "path_not_allowed", "tuned models")
  assertEqual(route("google", "POST", "/v1/messages"), "path_not_allowed", "the other provider's path")
}

test "queries: only the provider's keys, plain values, no repeats, no credential smuggling" {
  assertEqual(route("anthropic", "POST", "/v1/messages?alt=sse"), "query_not_allowed", "the other provider's key")
  assertEqual(route("google", "POST", "/v1beta/models/m:generateContent?beta=true"), "query_not_allowed", "the other provider's key")
  assertEqual(route("google", "POST", "/v1beta/models/m:generateContent?key=abc"), "credential_in_query", "key")
  assertEqual(route("google", "POST", "/v1beta/models/m:generateContent?alt=sse&key=abc"), "credential_in_query", "key after a good one")
  assertEqual(route("anthropic", "POST", "/v1/messages?api_key=abc"), "credential_in_query", "api_key")
  assertEqual(route("anthropic", "POST", "/v1/messages?access_token=abc"), "credential_in_query", "access_token")
  assertEqual(route("anthropic", "POST", "/v1/messages?KEY=abc"), "credential_in_query", "case is folded for the credential names")
  assertEqual(route("anthropic", "POST", "/v1/messages?beta=true&beta=false"), "query_not_allowed", "a repeated key")
  assertEqual(route("anthropic", "POST", "/v1/messages?foo=bar"), "query_not_allowed", "an unknown key")
  assertEqual(route("anthropic", "POST", "/v1/messages?beta=tr ue"), "bad_target", "a space in a value")
  assertEqual(route("anthropic", "POST", "/v1/messages?beta=a%20b"), "bad_target", "encoding in a value")
  assertEqual(route("anthropic", "POST", "/v1/messages?beta=a.b,c"), "query_not_allowed", "a comma is not a name character")
  assertEqual(route("anthropic", "POST", "/v1/messages?beta=" + repeat("a", 201)), "query_not_allowed", "a long value")
  assertEqual(route("anthropic", "POST", "/v1/messages?"), "ok", "an empty query")
  assertEqual(route("anthropic", "POST", "/v1/messages?beta"), "ok", "a key with no value")
  assertEqual(route("anthropic", "POST", "/v1/messages?beta=true?x=1"), "query_not_allowed", "a second question mark")
}

test "methods other than the listed ones are 405 and an unknown provider has no routes" {
  for m in ["OPTIONS", "TRACE", "PUT", "DELETE", "PATCH", "HEAD", "CONNECT", "get", "post", ""] {
    assertEqual(route("anthropic", m, "/v1/messages"), "method_not_allowed", "anthropic " + m)
    assertEqual(route("google", m, "/v1beta/models"), "method_not_allowed", "google " + m)
  }
  assertEqual(route("openai", "POST", "/v1/messages"), "unknown_provider", "openai")
  assertEqual(route("", "POST", "/v1/messages"), "unknown_provider", "none")
  assertEqual(route("anthropic", "POST", "http://example.com/v1/messages"), "bad_target", "absolute form")
  assertEqual(route("anthropic", "POST", "/v1/../v1/messages"), "bad_target", "traversal")
}

test "headers: exactly one of the provider's own credential header, no other credential" {
  assertEqual(headers("anthropic", ["Authorization", "content-type", "anthropic-version", "x-stainless-os", "user-agent"]), "ok", "anthropic passes the SDK headers")
  assertEqual(headers("google", ["x-goog-api-key", "content-type", "x-goog-api-client", "accept"]), "ok", "google passes its client headers")
  assertEqual(headers("anthropic", ["content-type"]), "missing_credential", "no credential")
  assertEqual(headers("google", ["authorization"]), "foreign_credential", "Authorization on the Google port")
  assertEqual(headers("anthropic", ["authorization", "x-api-key"]), "foreign_credential", "x-api-key")
  assertEqual(headers("anthropic", ["authorization", "x-goog-api-key"]), "foreign_credential", "x-goog-api-key on the Anthropic port")
  assertEqual(headers("google", ["x-goog-api-key", "x-api-key"]), "foreign_credential", "x-api-key on the Google port")
  assertEqual(headers("anthropic", ["authorization", "api-key"]), "foreign_credential", "api-key")
  assertEqual(headers("anthropic", ["authorization", "proxy-authorization"]), "foreign_credential", "proxy-authorization")
  assertEqual(headers("anthropic", ["authorization", "cookie"]), "foreign_credential", "cookie")
  assertEqual(headers("anthropic", ["authorization", "Authorization"]), "duplicate_credential", "two values of the credential header")
  assertEqual(headers("google", ["X-Goog-Api-Key", "x-goog-api-key"]), "duplicate_credential", "case-insensitive duplicate")
}

test "headers: billing redirection, forwarding, override and upgrade headers are refused by name" {
  for h in ["x-goog-user-project", "X-Goog-User-Project", "forwarded", "x-forwarded-for", "x-forwarded-host", "x-forwarded-proto", "x-real-ip", "x-http-method-override", "x-amz-security-token", "x-amz-date", "te", "expect", "upgrade"] {
    assertEqual(headers("anthropic", ["authorization", h]), "forbidden_header", "refused: " + h)
  }
  assertEqual(headers("anthropic", ["authorization", "content-length", "transfer-encoding"]), "ambiguous_framing", "both framings")
  assertEqual(headers("anthropic", ["authorization", "Transfer-Encoding", "Content-Length"]), "ambiguous_framing", "either order, any case")
  assertEqual(headers("anthropic", ["authorization", "transfer-encoding"]), "ok", "chunked alone is normal")
  assertEqual(headers("anthropic", ["authorization", "content-length"]), "ok", "content-length alone")
  assertEqual(headers("anthropic", ["authorization", "x-claude-code-session-id", "x-app", "anthropic-beta", "connection"]), "ok", "the CLI's own headers pass")
  assertEqual(headers("openai", ["authorization"]), "unknown_provider", "unknown provider")
}

test "the token is read from the provider's own header and must have the token shape" {
  assertEqual(tok("anthropic", "Bearer " + goodToken), goodToken, "anthropic Bearer")
  assertEqual(tok("anthropic", "bearer " + goodToken), goodToken, "scheme is case-insensitive")
  assertEqual(tok("anthropic", "  Bearer   " + goodToken + "  "), goodToken, "surrounding spaces")
  assertEqual(tok("google", goodToken), goodToken, "google bare value")
  assertEqual(tok("anthropic", goodToken), "bad_credential", "anthropic needs Bearer")
  assertEqual(tok("anthropic", "Basic " + goodToken), "bad_credential", "another scheme")
  assertEqual(tok("google", "Bearer " + goodToken), "bad_credential", "google takes no scheme")
  assertEqual(tok("anthropic", "Bearer sk-ant-api03-abc"), "bad_credential", "a real provider key is not a token")
  assertEqual(tok("anthropic", "Bearer "), "bad_credential", "empty")
  assertEqual(tok("google", ""), "bad_credential", "empty google")
  assertEqual(tok("anthropic", "Bear"), "bad_credential", "short")
  assertEqual(credentialHeader("anthropic"), "authorization", "anthropic header")
  assertEqual(credentialHeader("google"), "x-goog-api-key", "google header")
}

test "refusals: status, retry signals and a message that echoes nothing" {
  assertEqualInt(refusal("method_not_allowed").status, 405, "405")
  assertEqualInt(refusal("unauthenticated").status, 401, "401")
  assertEqualInt(refusal("bad_credential").status, 401, "bad credential is 401")
  assertEqualInt(refusal("revoked").status, 403, "revoked")
  assertEqualInt(refusal("frozen").status, 403, "frozen")
  assertEqualInt(refusal("throttled").status, 429, "caps")
  assertEqualInt(refusal("no_model_credential").status, 503, "no key")
  assertEqualInt(refusal("model_credential_unreadable").status, 503, "unreadable key")
  assertEqualInt(refusal("path_not_allowed").status, 403, "route")
  assertEqualInt(refusal("something_new").status, 403, "an unknown code fails closed")
  for code in ["revoked", "expired", "not_running", "wrong_run", "frozen", "throttled", "unauthenticated", "path_not_allowed", "something_new"] {
    assertFalse(refusal(code).shouldRetry, "no retry: " + code)
  }
  assertTrue(refusal("throttled").retryAfterSeconds > 0, "caps carry an integer retry-after")
  assertTrue(refusal("revoked").retryAfterSeconds > 0, "revocation carries one too")
  assertTrue(refusal("frozen").retryAfterSeconds > 0, "so does a freeze")
  assertTrue(refusal("no_model_credential").shouldRetry, "a missing key may be fixed soon")
  assertEqualInt(refusal("path_not_allowed").retryAfterSeconds, 0, "a policy refusal has none")
}

test "error bodies are valid JSON in each provider's own shape and carry only the fixed message" {
  val a = errorBody("anthropic", "throttled")
  assertTrue(a.contains("\"type\":\"error\""), "anthropic envelope: " + a)
  assertTrue(a.contains("\"type\":\"rate_limit_error\""), "anthropic type: " + a)
  val g = errorBody("google", "throttled")
  assertTrue(g.contains("\"code\":429"), "google code: " + g)
  assertTrue(g.contains("\"status\":\"RESOURCE_EXHAUSTED\""), "google status: " + g)
  assertTrue(errorBody("anthropic", "revoked").contains("permission_error"), "403 is a permission error")
  assertTrue(errorBody("google", "unauthenticated").contains("UNAUTHENTICATED"), "401 for google")
  assertTrue(errorBody("anthropic", "unauthenticated").contains("authentication_error"), "401 for anthropic")
  assertTrue(errorBody("google", "no_model_credential").contains("UNAVAILABLE"), "503 for google")
  for provider in ["anthropic", "google"] {
    for code in ["method_not_allowed", "unauthenticated", "revoked", "frozen", "throttled", "no_model_credential", "path_not_allowed", "made_up"] {
      val body = errorBody(provider, code)
      match Std.Json.tryParseJson(body) {
        case Ok(d) -> Std.Json.disposeJson(d)
        case Err(_) -> assertTrue(false, "not JSON: " + body)
      }
      assertFalse(body.contains("mrt_"), "no token")
      assertFalse(body.contains(code) and code == "made_up", "the code is not echoed into the message")
    }
  }
}
