//! The pure rules of an organisation's stored model keys (CloudAgents.OrgModelCredentials,
//! docs/org-model-credentials.md section 2.2): the name allowlist, the value shape, the ceiling on
//! names and the writer label. Offline: no database.
@test_module
package CloudAgents.OrgModelCredentialsTests

import Std.Core
import Std.Testing
import CloudAgents.OrgModelCredentials
import CloudAgents.RunnerCredentials

func nameCode(name: in String): String {
  return match validateName(name) {
    case Ok(n) -> "ok:" + n
    case Err(code) -> code
  }
}

func valueCode(value: in String): String {
  return match validateValue(value) {
    case Ok(v) -> "ok:" + v
    case Err(code) -> code
  }
}

func actorCode(actor: in String): String {
  return match validateActor(actor) {
    case Ok(a) -> "ok:" + a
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

test "the first release stores exactly the Anthropic and Gemini keys" {
  val names = storableNames()
  assertEqualInt(names.length.toInt(), 2, "two names")
  assertEqual(names[0], "ANTHROPIC_API_KEY", "claude")
  assertEqual(names[1], "GEMINI_API_KEY", "antigravity")
  assertEqual(harnessForName("ANTHROPIC_API_KEY"), "claude", "the claude harness uses the Anthropic key")
  assertEqual(harnessForName("GEMINI_API_KEY"), "antigravity", "the antigravity harness uses the Gemini key")
  assertEqual(harnessForName("OPENAI_API_KEY"), "", "no harness for an unrouted name")
}

test "every storable name is one its harness reads from the vault today" {
  for n in storableNames() {
    var found = false
    val harness = if harnessForName(n) == "antigravity" { "gemini" } else { harnessForName(n) }
    for known in CloudAgents.RunnerCredentials.modelCredentialNames(harness) {
      if known == n {
        found = true
      }
    }
    assertTrue(found, "a storable name is in its harness's model credential list: " + n)
  }
}

test "a storable name passes" {
  assertEqual(nameCode("ANTHROPIC_API_KEY"), "ok:ANTHROPIC_API_KEY", "anthropic")
  assertEqual(nameCode("GEMINI_API_KEY"), "ok:GEMINI_API_KEY", "gemini")
}

test "subscription logins are refused with their own code" {
  assertEqual(nameCode("CLAUDE_CODE_OAUTH_TOKEN"), "subscription_login", "the OAuth token")
  assertEqual(nameCode("CLAUDE_CREDENTIALS_JSON"), "subscription_login", "the credentials blob")
}

test "reserved environment names are refused" {
  assertEqual(nameCode("PATH"), "reserved", "PATH")
  assertEqual(nameCode("LD_PRELOAD"), "reserved", "LD_PRELOAD")
  assertEqual(nameCode("HTTPS_PROXY"), "reserved", "HTTPS_PROXY")
  assertEqual(nameCode("CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET"), "reserved", "an operator setting")
}

test "GitHub credential names are refused" {
  assertEqual(nameCode("GITHUB_TOKEN"), "github", "GITHUB_TOKEN")
  assertEqual(nameCode("GH_TOKEN"), "github", "GH_TOKEN")
  assertEqual(nameCode("MY_GITHUB_PAT"), "github", "a GitHub-shaped name")
}

test "names with no proxy route are refused, aliases and other providers included" {
  assertEqual(nameCode("OPENAI_API_KEY"), "not_storable", "OpenAI")
  assertEqual(nameCode("CODEX_API_KEY"), "not_storable", "Codex")
  assertEqual(nameCode("GOOGLE_API_KEY"), "not_storable", "a Gemini alias")
  assertEqual(nameCode("ANTIGRAVITY_API_KEY"), "not_storable", "a Gemini alias")
  assertEqual(nameCode("OPENCODE_API_KEY"), "not_storable", "OpenCode")
  assertEqual(nameCode("SOMETHING_ELSE"), "not_storable", "anything else")
}

test "an empty name and near misses of a storable name are refused" {
  assertEqual(nameCode(""), "empty", "empty")
  assertEqual(nameCode("anthropic_api_key"), "not_storable", "lower case")
  assertEqual(nameCode(" ANTHROPIC_API_KEY"), "not_storable", "leading space")
  assertEqual(nameCode("ANTHROPIC_API_KEY "), "not_storable", "trailing space")
  assertEqual(nameCode("ANTHROPIC_API_KEY\n"), "not_storable", "trailing newline")
  assertEqual(nameCode("ANTHROPIC-API-KEY"), "not_storable", "hyphens")
  assertTrue(not isStorableName("gemini_api_key"), "isStorableName is exact")
}

test "a refusal never echoes the submitted name" {
  val secretish = "sk-ant-api03-not-a-real-key-but-pasted-as-a-name"
  assertEqual(nameCode(secretish), "not_storable", "a pasted key as a name")
}

test "a value is trimmed and must be 1 to 4096 characters" {
  assertEqual(valueCode("sk-ant-abc"), "ok:sk-ant-abc", "plain")
  assertEqual(valueCode("  sk-ant-abc \n"), "ok:sk-ant-abc", "trimmed")
  assertEqual(valueCode(""), "empty", "empty")
  assertEqual(valueCode("   \n\t "), "empty", "blank")
  assertEqual(valueCode(repeat("a", 4096)), "ok:" + repeat("a", 4096), "4096 is the longest allowed")
  assertEqual(valueCode(repeat("a", 4097)), "too_long", "4097 is too long")
  assertEqual(valueCode("  " + repeat("a", 4096) + "  "), "ok:" + repeat("a", 4096), "the limit counts the trimmed text")
}

test "a value with a control character inside is refused" {
  assertEqual(valueCode("sk-ant\nabc"), "control_characters", "newline")
  assertEqual(valueCode("sk-ant\r\nX-Injected: 1"), "control_characters", "CRLF header injection")
  assertEqual(valueCode("sk-ant\tabc"), "control_characters", "tab")
  assertEqual(valueCode("sk-ant" + "\u{0000}" + "abc"), "control_characters", "NUL")
}

test "the ceiling on names lets a replace through and stops a ninth name" {
  var eight: slice[String] = []
  var seven: slice[String] = []
  var i = 0
  while i < maxNamesPerOrg() {
    eight = eight.append("NAME_" + toString(i))
    if i < maxNamesPerOrg() - 1 {
      seven = seven.append("NAME_" + toString(i))
    }
    i = i + 1
  }
  assertEqualInt(maxNamesPerOrg(), 8, "eight names")
  assertTrue(mayStoreName([], "ANTHROPIC_API_KEY"), "the first name")
  assertTrue(mayStoreName(["ANTHROPIC_API_KEY"], "GEMINI_API_KEY"), "a second name")
  assertTrue(mayStoreName(eight, "NAME_3"), "a replace at the ceiling")
  assertTrue(not mayStoreName(eight, "ANTHROPIC_API_KEY"), "a new name at the ceiling")
  assertTrue(mayStoreName(seven, "ANTHROPIC_API_KEY"), "a new name under the ceiling")
}

test "the writer is a user id, never empty and never the operator" {
  assertEqual(actorCode("u-123"), "ok:u-123", "a user")
  assertEqual(actorCode("github:42"), "ok:github:42", "another user shape")
  assertEqual(actorCode(""), "empty", "empty")
  assertEqual(actorCode("operator"), "operator", "the operator")
  assertEqual(actorCode("operator:previous"), "operator", "the operator on the previous token")
  assertEqual(actorCode("operatorish"), "ok:operatorish", "a user whose id merely starts with the word")
}
