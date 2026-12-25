@test_module
package CloudAgents.RunnerEnvTests

import Std.Core
import Std.Testing
import CloudAgents.RunnerEnv
import CloudAgents.RunnerCredentials

test "baseRunnerEnvs emits the seven base vars in order" {
  val envs = baseRunnerEnvs(
    "do the thing",
    "https://github.com/o/r",
    "main",
    "claude",
    "claude-opus-4-8",
    "native-123",
    "sess-456"
  )
  assertEqualInt(envs.length.toInt(), 7, "seven base env vars")
  assertEqual(envs[0], "PROMPT=do the thing", "PROMPT first")
  assertEqual(envs[1], "REPO_URL=https://github.com/o/r", "REPO_URL second")
  assertEqual(envs[2], "BRANCH=main", "BRANCH third")
  assertEqual(envs[3], "HARNESS=claude", "HARNESS fourth")
  assertEqual(envs[4], "MODEL=claude-opus-4-8", "MODEL fifth")
  assertEqual(envs[5], "NATIVE_SESSION_ID=native-123", "NATIVE_SESSION_ID sixth")
  assertEqual(envs[6], "SESSION_ID=sess-456", "SESSION_ID seventh")
}

test "withIpv4DnsOrder appends NODE_OPTIONS forcing IPv4-first DNS resolution" {
  val base = baseRunnerEnvs("p", "u", "b", "h", "m", "n", "s")
  val withDnsOrder = withIpv4DnsOrder(base)
  assertEqualInt(withDnsOrder.length.toInt(), 8, "appends exactly one entry")
  assertEqual(withDnsOrder[7], "NODE_OPTIONS=--dns-result-order=ipv4first", "forces ipv4first")
  assertEqual(withDnsOrder[0], "PROMPT=p", "base vars are untouched")
}

test "withExtraRepos only appends EXTRA_REPOS when non-empty" {
  val base = baseRunnerEnvs("p", "u", "b", "h", "m", "n", "s")
  val unchanged = withExtraRepos(base, "")
  assertEqualInt(unchanged.length.toInt(), 7, "empty extraRepos adds nothing")

  val withRepos = withExtraRepos(base, "https://github.com/o/extra|main")
  assertEqualInt(withRepos.length.toInt(), 8, "non-empty extraRepos appends one entry")
  assertEqual(withRepos[7], "EXTRA_REPOS=https://github.com/o/extra|main", "EXTRA_REPOS carries the raw value")
}

test "withSetupScript only appends CLOUD_AGENTS_SETUP_SCRIPT_B64 when there is a script" {
  val base: slice[String] = ["PROMPT=p"]
  val none = withSetupScript(base, "")
  assertEqualInt(none.length.toInt(), 1, "no script, no entry")
  val some = withSetupScript(base, "ZWNobyBoaQ==")
  assertEqualInt(some.length.toInt(), 2, "a script adds one entry")
  assertEqual(some[1], "CLOUD_AGENTS_SETUP_SCRIPT_B64=ZWNobyBoaQ==", "entry carries the encoded script verbatim")
}

test "withDelegateAllow only appends CLOUD_AGENTS_DELEGATE_ALLOW when there is a list" {
  val base: slice[String] = ["PROMPT=p"]
  assertEqualInt(withDelegateAllow(base, "").length.toInt(), 1, "no list, no entry")
  val some = withDelegateAllow(base, "opencode:*-free,claude")
  assertEqual(some[1], "CLOUD_AGENTS_DELEGATE_ALLOW=opencode:*-free,claude", "entry carries the list verbatim")
}

test "withCredentialEnvs appends one NAME=VALUE per credential, preserving order" {
  val base = baseRunnerEnvs("p", "u", "b", "h", "m", "n", "s")
  val noNames: slice[String] = []
  val noValues: slice[String] = []
  val unchanged = withCredentialEnvs(base, noNames, noValues)
  assertEqualInt(unchanged.length.toInt(), 7, "no credentials adds nothing")

  val names = ["GITHUB_TOKEN", "AWS_KEY"]
  val values = ["ghp_secret", "aws_secret"]
  val withCreds = withCredentialEnvs(base, names, values)
  assertEqualInt(withCreds.length.toInt(), 9, "two credentials append two entries")
  assertEqual(withCreds[7], "GITHUB_TOKEN=ghp_secret", "first credential formatted and in order")
  assertEqual(withCreds[8], "AWS_KEY=aws_secret", "second credential formatted and in order")
  // The base seven vars must survive untouched — a regression here (e.g. an
  // off-by-one, or the credential loop clobbering `envs` instead of
  // appending) would silently corrupt PROMPT/REPO_URL/etc for every run that
  // injects any credential at all.
  assertEqual(withCreds[0], "PROMPT=p", "base vars are untouched by credential injection")
}

test "credential and EXTRA_REPOS env building compose the way createRunnerContainer chains them" {
  // Mirrors the actual call order in CloudAgents.Docker.createRunnerContainer:
  // base vars -> EXTRA_REPOS -> credentials. This is the exact shape #221
  // flagged as untested: the credential-injection call composed with the rest
  // of the env-building pipeline inside the async, cross-package-calling
  // function.
  var envs = baseRunnerEnvs("prompt", "repo", "main", "claude", "model", "", "sess-1")
  envs = withExtraRepos(envs, "https://github.com/o/extra|")
  val names = ["GITHUB_TOKEN"]
  val values = ["ghp_secret"]
  envs = withCredentialEnvs(envs, names, values)

  assertEqualInt(envs.length.toInt(), 9, "7 base + 1 EXTRA_REPOS + 1 credential")
  assertEqual(
    envs[7],
    "EXTRA_REPOS=https://github.com/o/extra|",
    "EXTRA_REPOS lands before credentials, matching createRunnerContainer's own ordering"
  )
  assertEqual(envs[8], "GITHUB_TOKEN=ghp_secret", "credential lands last")
}

// ─── What a run is handed (docs/runner-credentials.md): the ticket's done-when ──
// Assembles the credential-bearing environment exactly as
// CloudAgents.Docker.createRunnerContainer does: base vars, the repository token, then the
// credentials CloudAgents.RunnerCredentials.selectCredentials lets through.
val vaultNames: slice[String] = [
  "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GEMINI_API_KEY", "GITHUB_TOKEN", "GH_TOKEN", "AWS_SECRET_ACCESS_KEY", "NPM_TOKEN", "DOCKER_PASSWORD"
]

val vaultValues: slice[String] = [
  "anthropic-value", "openai-value", "gemini-value", "github-vault-value", "gh-token-value", "aws-secret-value", "npm-value", "docker-value"
]

func handedEnv(
  observer: in Bool, mode: in String, harness: in String, appToken: in String, requireApp: in Bool, grants: in slice[String]
): slice[String] {
  val base = baseRunnerEnvs("p", "https://github.com/o/r", "main", harness, "m", "", "s")
  val withToken = withRepoToken(base, appToken)
  val chosen = CloudAgents.RunnerCredentials.selectCredentials(
    observer, mode, harness, vaultNames, vaultValues, appToken.length > 0, requireApp, grants, ""
  )
  return withCredentialEnvs(withToken, chosen.names, chosen.values)
}

func allOf(envs: in slice[String]): String {
  var acc = ""
  for e in envs {
    acc = acc + e + "\n"
  }
  return acc
}

test "a no-profile run is handed its model credentials and the App token, and nothing else from the vault" {
  val none: slice[String] = []
  val envs = handedEnv(false, "default", "claude", "ghs_APPTOKEN", false, none)
  val text = allOf(envs)
  assertTrue(hasEnvName(envs, "ANTHROPIC_API_KEY"), "its model key")
  assertTrue(text.contains("GITHUB_TOKEN=ghs_APPTOKEN"), "the App token is the repository credential")
  for forbidden in ["OPENAI_API_KEY", "GEMINI_API_KEY", "GH_TOKEN", "AWS_SECRET_ACCESS_KEY", "NPM_TOKEN", "DOCKER_PASSWORD"] {
    assertFalse(hasEnvName(envs, forbidden), "not handed: " + forbidden)
  }
  for value in ["openai-value", "gemini-value", "github-vault-value", "gh-token-value", "aws-secret-value", "npm-value", "docker-value"] {
    assertFalse(text.contains(value), "the value never reaches the environment: " + value)
  }
}

test "a no-profile run with no App token still clones: the vault GITHUB_TOKEN, and nothing else extra" {
  val none: slice[String] = []
  val envs = handedEnv(false, "default", "claude", "", false, none)
  assertTrue(allOf(envs).contains("GITHUB_TOKEN=github-vault-value"), "today's behaviour is kept for existing deployments")
  assertFalse(hasEnvName(envs, "AWS_SECRET_ACCESS_KEY"), "but not the rest of the vault")
  assertFalse(hasEnvName(envs, "GH_TOKEN"), "nor another GitHub name")
}

test "when App tokens are required no vault GitHub token reaches the run under any mode" {
  val grants: slice[String] = ["GITHUB_TOKEN", "GH_TOKEN", "NPM_TOKEN"]
  for mode in ["default", "profile", "all", "legacy"] {
    val envs = handedEnv(false, mode, "claude", "", true, grants)
    assertFalse(allOf(envs).contains("github-vault-value"), mode + ": the vault GitHub token")
    assertFalse(allOf(envs).contains("gh-token-value"), mode + ": GH_TOKEN")
  }
}

test "a profile run is handed exactly its grants, an observer only model credentials, legacy everything" {
  val grants: slice[String] = ["NPM_TOKEN", "OPENAI_API_KEY"]
  val profile = handedEnv(false, "profile", "claude", "", false, grants)
  assertTrue(hasEnvName(profile, "NPM_TOKEN"), "a granted credential")
  assertTrue(hasEnvName(profile, "OPENAI_API_KEY"), "another granted credential")
  assertFalse(hasEnvName(profile, "ANTHROPIC_API_KEY"), "a model key it was not granted is not handed over")
  assertFalse(hasEnvName(profile, "GITHUB_TOKEN"), "no repository credential unless granted")
  val none: slice[String] = []
  val observer = handedEnv(true, "default", "claude", "", false, none)
  assertTrue(hasEnvName(observer, "ANTHROPIC_API_KEY"), "an observer gets its model key")
  assertFalse(hasEnvName(observer, "GITHUB_TOKEN"), "and no repository token")
  assertFalse(hasEnvName(observer, "NPM_TOKEN"), "and nothing else")
  val legacy = handedEnv(false, "legacy", "claude", "", false, none)
  for n in vaultNames {
    assertTrue(hasEnvName(legacy, n), "legacy hands over " + n)
  }
}

test "the App token is not shadowed by a later GITHUB_TOKEN entry" {
  val none: slice[String] = []
  for mode in ["default", "all", "legacy"] {
    val envs = handedEnv(false, mode, "claude", "ghs_APPTOKEN", false, none)
    var count = 0
    for e in envs {
      if e.startsWith("GITHUB_TOKEN=") {
        count = count + 1
      }
    }
    assertEqual(toString(count), "1", mode + ": exactly one GITHUB_TOKEN, and it is the App token")
    assertTrue(allOf(envs).contains("GITHUB_TOKEN=ghs_APPTOKEN"), mode + ": the App token")
  }
}

test "presentEnvNames lists the delivered names without reading a value" {
  val envs: slice[String] = ["A=1", "B=secret", "CC=3"]
  val wanted: slice[String] = ["B", "X", "A"]
  val found = presentEnvNames(envs, wanted)
  assertEqual(toString(found.length.toInt()), "2", "two present")
  assertEqual(found[0], "B", "in the order asked")
  assertEqual(found[1], "A", "in the order asked")
  assertFalse(hasEnvName(envs, "C"), "a prefix of a name is not the name")
}

// ─── Repository MCP trust (docs/runner-isolation.md) ─────────────────────────
test "a repository's .mcp.json is trusted only when the deployment and the profile say so" {
  assertFalse(repoMcpTrusted("", false), "default: no profile opt-in, off")
  assertFalse(repoMcpTrusted("profile", false), "profile mode, no opt-in")
  assertTrue(repoMcpTrusted("", true), "default: the profile opts in")
  assertTrue(repoMcpTrusted("profile", true), "profile mode: the profile opts in")
  assertTrue(repoMcpTrusted("always", false), "always: every session, the old behaviour")
  assertTrue(repoMcpTrusted("always", true), "always, with an opt-in")
  assertFalse(repoMcpTrusted("never", true), "never: a profile cannot opt in")
  assertFalse(repoMcpTrusted("never", false), "never")
}

test "an unrecognised deployment value fails closed" {
  for v in ["ALWAYS", "Always", "1", "true", "yes", "on", " always", "always ", "off", "none"] {
    assertFalse(repoMcpTrusted(v, true), "treated as never even with a profile opt-in: '" + v + "'")
    assertFalse(repoMcpTrustSettingValid(v), "reported as invalid: '" + v + "'")
  }
  for v in ["", "profile", "always", "never"] {
    assertTrue(repoMcpTrustSettingValid(v), "valid: '" + v + "'")
  }
}

test "the runner is told about trust only when it is on, as exactly 1" {
  val base: slice[String] = ["A=b"]
  assertEqual(toString(withRepoMcpTrust(base, false).length.toInt()), "1", "untrusted adds nothing: absent means untrusted")
  val on = withRepoMcpTrust(base, true)
  assertEqual(toString(on.length.toInt()), "2", "trusted adds one entry")
  assertEqual(on[1], "CLOUD_AGENTS_TRUST_REPO_MCP=1", "exactly the variable the entrypoint reads")
}

test "the startup line states the repository MCP trust setting, and warns on a bad value" {
  assertTrue(repoMcpTrustBanner("").contains("off unless a profile opts in"), "default")
  assertTrue(repoMcpTrustBanner("profile").contains("off unless a profile opts in"), "profile")
  assertTrue(repoMcpTrustBanner("always").contains("ALWAYS"), "always is loud")
  assertTrue(repoMcpTrustBanner("never").contains("NEVER"), "never")
  assertTrue(repoMcpTrustBanner("yes").startsWith("WARNING"), "a typo is a warning")
}

test "an App token run is told when its token expires; a run without one is not" {
  val base = baseRunnerEnvs("p", "https://github.com/o/r", "main", "claude", "m", "", "s")
  val withExpiry = withRepoTokenExpiry(base, 1700003600.toLong())
  assertEqual(withExpiry[withExpiry.length.toInt() - 1], "CLOUD_AGENTS_GITHUB_TOKEN_EXPIRES_AT_EPOCH=1700003600", "the epoch, last")
  assertEqual(toString(withRepoTokenExpiry(base, 0.toLong()).length.toInt()), toString(base.length.toInt()), "no expiry, no variable")
  assertEqual(toString(withRepoTokenExpiry(base, (-1).toLong()).length.toInt()), toString(base.length.toInt()), "an unparseable expiry sets none")
}

test "waitTimeoutSec is the whole seconds left, clamped to what waitContainer accepts" {
  val now: Long = 1000000.toLong()
  assertEqualInt(waitTimeoutSec(now + 5500.toLong(), now), 5, "whole seconds left")
  assertEqualInt(waitTimeoutSec(now - 60000.toLong(), now), 1, "a passed deadline still waits one second")
  assertEqualInt(waitTimeoutSec(now + 999.toLong(), now), 1, "under a second rounds up to the floor")
  assertEqualInt(waitTimeoutSec(now + 4000000000.toLong(), now), 2147483, "capped")
}
