//! Offline tests for the pure rules of the end-of-run push of a hand-off session
//! (docs/runner-credentials.md "Hand-off runs"): the permission sets (the agent's token is
//! read-only, the push token is write for one step), who may be pushed for, the one branch that
//! may be pushed, the push container's log, its environment and the draft pull request. Also the
//! shared credential pieces the push path changed: the mint request body, the grant source
//! classification and the read-only mint through a fake GitHub.
@test_module
package CloudAgents.HandoffPushTests

import Std.Core
import Std.Testing
import CloudAgents.GitHubApp
import CloudAgents.HandoffPush
import CloudAgents.RunnerBroker
import CloudAgents.RunnerCredentials

val handoffOwner = "handoff:0123abcd"
val goodBranch = "rf/PROJ-123-add-login"
val secretToken = "ghs_PUSHSECRET0123456789"

func hasEmDash(s: in String): Bool {
  var i = 0
  while i < s.length {
    if s.codeUnitAt(i) == 8212 {
      return true
    }
    i = i + 1
  }
  return false
}

func names(): slice[String] {
  return ["ANTHROPIC_API_KEY", "GITHUB_TOKEN"]
}

func repos(): slice[String] {
  return ["acme/web"]
}

func decide(owner: in String, branch: in String, source: in String, mode: in String, granted: in slice[String], covered: in slice[String]): PushDecision {
  return pushDecision(owner, branch, source, mode, "claude", granted, covered, "acme/web")
}

// ─── Permissions ─────────────────────────────────────────────────────────────
test "the agent's token in a hand-off run cannot write anything, and the push token cannot do more than push and open a pull request" {
  val ro = readOnlyPermissionsJson()
  assertFalse(ro.contains("write"), "a hand-off run's token has no write permission: " + ro)
  assertTrue(ro.contains("\"contents\":\"read\""), "it reads the repository")
  val push = pushPermissionsJson()
  assertEqual(push, "{\"contents\":\"write\",\"metadata\":\"read\",\"pull_requests\":\"write\"}", "the push token: contents and pull requests write, metadata read")
  assertFalse(push.contains("checks"), "no checks, no workflows, no admin")
  assertFalse(push.contains("workflows"), "it cannot touch workflow files")
}

test "only a hand-off owner's run gets the read-only set; everyone else keeps the ordinary one" {
  assertEqual(runPermissionsJson(handoffOwner), readOnlyPermissionsJson(), "hand-off owner")
  assertEqual(runPermissionsJson("user-1"), permissionsJson(), "an ordinary user")
  assertEqual(runPermissionsJson("handoff:"), permissionsJson(), "a bare prefix is not an owner")
  assertEqual(runPermissionsJson(""), permissionsJson(), "nobody")
  assertTrue(permissionsJson().contains("\"contents\":\"write\""), "the ordinary set is unchanged: still writes contents")
}

test "a renewal never widens: ordinary stays ordinary, read-only stays read-only, anything unknown narrows" {
  assertEqual(renewalPermissionsJson(permissionsJson()), permissionsJson(), "an ordinary run renews as before")
  assertEqual(renewalPermissionsJson(readOnlyPermissionsJson()), readOnlyPermissionsJson(), "a read-only run renews read-only")
  assertEqual(renewalPermissionsJson(pushPermissionsJson()), readOnlyPermissionsJson(), "a push set is not a run set")
  assertEqual(renewalPermissionsJson(""), readOnlyPermissionsJson(), "an unrecorded set narrows")
  assertEqual(renewalPermissionsJson("{\"contents\":\"admin\"}"), readOnlyPermissionsJson(), "an unknown set narrows")
}

test "the mint request carries exactly the permissions it is given, and the old one is unchanged" {
  val one: slice[String] = ["web"]
  assertEqual(mintRequestJson(one), "{\"repositories\":[\"web\"],\"permissions\":" + permissionsJson() + "}", "default body unchanged")
  assertEqual(
    mintRequestJsonWith(one, pushPermissionsJson()),
    "{\"repositories\":[\"web\"],\"permissions\":{\"contents\":\"write\",\"metadata\":\"read\",\"pull_requests\":\"write\"}}",
    "push body"
  )
  assertTrue(mintRequestJsonWith(one, readOnlyPermissionsJson()).contains("\"contents\":\"read\""), "read-only body")
}

// ─── The branch ──────────────────────────────────────────────────────────────
test "only a hand-off branch is ever pushed: never the default branch, a ref path or a made-up name" {
  assertEqual(branchProblem(goodBranch), "", "a hand-off branch")
  assertEqual(pushRefspec(goodBranch), "refs/heads/rf/PROJ-123-add-login:refs/heads/rf/PROJ-123-add-login", "one explicit refspec")
  assertFalse(pushRefspec(goodBranch).startsWith("+"), "never forced")
  for b in ["main", "master", "develop", "HEAD", "refs/heads/main", "rf/", "rf/x", "rf/PROJ-123", "rf/PROJ-123-Add_Login", "rf/../main", "rf/PROJ-1-a b", "rf/PROJ-1-a:b", "", "-f", "*", "rf/PROJ-1-a;rm"] {
    assertTrue(branchProblem(b).length > 0, "'" + b + "' is not pushable")
    assertEqual(pushRefspec(b), "", "'" + b + "' has no refspec")
  }
}

// ─── The decision ────────────────────────────────────────────────────────────
test "a run of a hand-off session on an App token with GITHUB_TOKEN granted may be pushed" {
  val d = decide(handoffOwner, goodBranch, "app_token", "default", names(), repos())
  assertTrue(d.allowed, "allowed: " + d.message)
  assertEqual(d.code, "ok", "code")
}

test "a session that is not a hand-off session is never pushed for" {
  for owner in ["user-1", "", "handoff:", "Handoff:abc", "import:abc"] {
    val d = decide(owner, goodBranch, "app_token", "default", names(), repos())
    assertFalse(d.allowed, "'" + owner + "' is refused")
    assertEqual(d.code, "not_handoff", "code for '" + owner + "'")
  }
}

test "a run that did not use an App token is never pushed for, so the vault token is never used to push" {
  for source in ["vault", "none", "request_secret", "app_token_renewal", "handoff_push", ""] {
    val d = decide(handoffOwner, goodBranch, source, "default", names(), repos())
    assertFalse(d.allowed, "source '" + source + "' is refused")
    assertEqual(d.code, "no_app_token", "code for '" + source + "'")
    assertTrue(d.message.contains("never used to push"), "says why: " + d.message)
  }
}

test "the credential policy applies: a selected profile that does not grant GITHUB_TOKEN is not pushed for" {
  val without: slice[String] = ["ANTHROPIC_API_KEY"]
  val d = decide(handoffOwner, goodBranch, "app_token", "profile", without, repos())
  assertFalse(d.allowed, "refused")
  assertEqual(d.code, "not_permitted", "code")
  val withIt: slice[String] = ["ANTHROPIC_API_KEY", "GITHUB_TOKEN"]
  assertTrue(decide(handoffOwner, goodBranch, "app_token", "profile", withIt, repos()).allowed, "a profile that grants it is allowed")
  assertTrue(decide(handoffOwner, goodBranch, "app_token", "all", withIt, repos()).allowed, "all mode is allowed")
  // Delivered names that omit GITHUB_TOKEN (an App token run always lists it) fail closed.
  assertFalse(decide(handoffOwner, goodBranch, "app_token", "default", without, repos()).allowed, "a run not recorded as holding GITHUB_TOKEN is refused")
}

test "a bad branch or a repository the run's own token did not cover is refused" {
  val b = decide(handoffOwner, "main", "app_token", "default", names(), repos())
  assertFalse(b.allowed, "main refused")
  assertEqual(b.code, "bad_branch", "code")
  val other: slice[String] = ["acme/other"]
  val r = decide(handoffOwner, goodBranch, "app_token", "default", names(), other)
  assertFalse(r.allowed, "an uncovered repository refused")
  assertEqual(r.code, "repo_not_granted", "code")
  val cased: slice[String] = ["Acme/Web"]
  assertTrue(decide(handoffOwner, goodBranch, "app_token", "default", names(), cased).allowed, "GitHub names compare without regard to case")
}

// ─── The grant row ───────────────────────────────────────────────────────────
test "the push grant names only GITHUB_TOKEN, one repository, the push permissions and its own source" {
  val g = pushGrant("s-1", 3, "tenant-1", handoffOwner, "claude", "default", "acme/web", "2023-11-14T23:13:20Z", "4242")
  assertEqual(g.repoSource, "handoff_push", "its own source")
  assertEqual(g.repoSource, pushGrantSource, "the shared constant")
  assertEqualInt(g.credentialNames.length.toInt(), 1, "one name")
  assertEqual(g.credentialNames[0], "GITHUB_TOKEN", "the name")
  assertEqualInt(g.appRepos.length.toInt(), 1, "one repository")
  assertEqual(g.appRepos[0], "acme/web", "the repository")
  assertEqual(g.appPermissions, pushPermissionsJson(), "the push permissions")
  assertEqual(g.appTokenExpiresAt, "2023-11-14T23:13:20Z", "its expiry")
  assertEqual(g.appFallback, "", "no fallback exists for it")
  assertTrue(grantDigest(g).length.toInt() > 15, "it digests like any grant")
}

test "a push row, like a renewal and a secret request, is never a run's base grant" {
  assertTrue(isBaseGrantSource("app_token"), "app_token")
  assertTrue(isBaseGrantSource("vault"), "vault")
  assertTrue(isBaseGrantSource("none"), "none")
  assertFalse(isBaseGrantSource("request_secret"), "request_secret")
  assertFalse(isBaseGrantSource("app_token_renewal"), "renewal")
  assertFalse(isBaseGrantSource("handoff_push"), "push")
}

// ─── The container ───────────────────────────────────────────────────────────
test "the push container's environment is the push mode and four inputs, nothing else" {
  val envs = pushEnvs(secretToken, "acme/web", goodBranch, "main")
  assertEqualInt(envs.length.toInt(), 5, "five entries")
  assertEqual(envs[0], "CLOUD_AGENTS_INSPECT_MODE=push", "the mode")
  assertEqual(envs[1], "CLOUD_AGENTS_PUSH_TOKEN=" + secretToken, "the token, here only")
  assertEqual(envs[2], "CLOUD_AGENTS_PUSH_REPO=acme/web", "the repository")
  assertEqual(envs[3], "CLOUD_AGENTS_PUSH_BRANCH=" + goodBranch, "the branch")
  assertEqual(envs[4], "CLOUD_AGENTS_PUSH_BASE=main", "the base")
  assertEqualInt(pushEnvs(secretToken, "acme/web", goodBranch, "").length.toInt(), 4, "no base, no entry")
}

test "the push container's log is read strictly: a success needs a sha, errors are a closed set" {
  val sha = "0123456789abcdef0123456789abcdef01234567"
  val ok = parsePushLog("CLOUD_AGENTS_PUSH_OK " + sha + " 3\n", secretToken)
  assertTrue(ok.ok, "ok")
  assertEqual(ok.sha, sha, "sha")
  assertEqualInt(ok.commits, 3, "commits")
  assertEqualInt(parsePushLog("CLOUD_AGENTS_PUSH_OK " + sha + " unknown\n", secretToken).commits, -1, "an uncounted run is -1")
  assertTrue(parsePushLog("noise\nCLOUD_AGENTS_PUSH_OK " + sha + " 1", secretToken).ok, "a marker on a later line, without a trailing newline")
  assertFalse(parsePushLog("CLOUD_AGENTS_PUSH_OK nothex 1\n", secretToken).ok, "a bad sha is not a success")
  assertFalse(parsePushLog("CLOUD_AGENTS_PUSH_OK " + sha + "\n", secretToken).ok, "a line with no count is not a success")
  assertFalse(parsePushLog("", secretToken).ok, "an empty log is not a success")
  assertFalse(parsePushLog("pushed fine, honest CLOUD_AGENTS_PUSH_OK " + sha + " 1\n", secretToken).ok, "a marker in the middle of a line is not one")
  val rejected = parsePushLog("CLOUD_AGENTS_PUSH_ERR push_rejected\nCLOUD_AGENTS_PUSH_DETAIL ! [rejected] (non-fast-forward)\n", secretToken)
  assertFalse(rejected.ok, "an error")
  assertEqual(rejected.code, "push_rejected", "its code")
  assertEqual(rejected.detail, "! [rejected] (non-fast-forward)", "its detail")
  assertEqual(parsePushLog("CLOUD_AGENTS_PUSH_ERR something_new\n", secretToken).code, "unknown", "an unrecognised word is unknown")
  assertEqual(parsePushLog("CLOUD_AGENTS_PUSH_ERR no_commits\n", secretToken).code, "no_commits", "no_commits")
  val both = parsePushLog("CLOUD_AGENTS_PUSH_ERR push_failed\nCLOUD_AGENTS_PUSH_OK " + sha + " 1\n", secretToken)
  assertFalse(both.ok, "an error wins over a success line")
}

test "a token a message echoed is removed from the detail, and control characters are dropped" {
  val log = "CLOUD_AGENTS_PUSH_ERR push_failed\nCLOUD_AGENTS_PUSH_DETAIL remote said " + secretToken + " is bad\n"
  val r = parsePushLog(log, secretToken)
  assertFalse(r.detail.contains(secretToken), "token removed: " + r.detail)
  assertTrue(r.detail.contains("***"), "replaced: " + r.detail)
  assertEqual(sanitiseDetail("a\tb\rc", ""), "abc", "control characters dropped")
  var long = ""
  var i = 0
  while i < 500 {
    long = long + "x"
    i = i + 1
  }
  assertEqualInt(sanitiseDetail(long, "").length.toInt(), 200, "bounded")
}

// ─── The pull request ────────────────────────────────────────────────────────
test "the pull request is always a draft with a readable title, and claims nothing about the work" {
  assertEqual(prTitle(goodBranch), "PROJ-123: add login", "title from the branch")
  assertEqual(prTitle("rf/AB1-7-x"), "AB1-7: x", "short slug")
  assertEqual(prTitle("main"), "main", "not a hand-off branch: as given")
  val body = prBody("sess-1", goodBranch, 3, 2)
  assertTrue(body.contains("**draft**"), "says draft")
  assertTrue(body.contains("read-only"), "says the agent held a read-only token")
  assertTrue(body.contains("2 commit(s)"), "counts commits")
  assertTrue(prBody("sess-1", goodBranch, 3, -1).contains("commits not counted"), "an uncounted run says so")
  assertFalse(hasEmDash(body), "no em dash")
  val json = createPullJson("T \"quoted\"", "acme:" + goodBranch, "main", "line\nbreak")
  assertTrue(json.contains("\"draft\":true"), "draft: " + json)
  assertTrue(json.contains("\"head\":\"acme:rf/PROJ-123-add-login\""), "head")
  assertTrue(json.contains("\"base\":\"main\""), "base")
  assertTrue(json.contains("T \\\"quoted\\\""), "escaped title")
  assertTrue(json.contains("line\\nbreak"), "escaped body")
  assertFalse(json.contains("\"draft\":false"), "never ready")
}

test "the default branch name taken from GitHub must be a plain branch name" {
  for ok in ["main", "master", "release/1.2", "trunk-2", "v1.0"] {
    assertTrue(baseBranchOk(ok), ok)
  }
  for bad in ["", "-main", "/main", "main/", "ma..in", "main branch", "main;id", "a\"b", "a\nb"] {
    assertFalse(baseBranchOk(bad), "'" + bad + "'")
  }
}

// ─── The mint, through a fake GitHub ─────────────────────────────────────────
record CapturingGitHub {
}

val testKey: String = generateKeyPem()
val mintReply = "{\"token\":\"" + secretToken + "\",\"expires_at\":\"2023-11-14T23:13:20Z\",\"repository_selection\":\"selected\"}"

impl GitHubPort for CapturingGitHub {
  func get(path: in String, jwt: in String): Result[String, String] {
    return Ok(value = "{\"id\":4242}")
  }

  func post(path: in String, jwt: in String, body: in String): Result[String, String] {
    if not body.contains("\"repositories\":[\"web\"]") {
      return Err(error = "POST https://api.github.com/x failed: (422) the request named other repositories: " + body)
    }
    // The fake only answers when the permissions are the ones the test asks for, so a wrong set fails the mint.
    if body.contains("\"contents\":\"write\"") and body.contains("\"checks\"") {
      return Err(error = "POST https://api.github.com/x failed: (422) unexpected permission set: " + body)
    }
    return Ok(value = mintReply)
  }

  func delete(path: in String, bearer: in String): Result[String, String] {
    return Ok(value = "")
  }
}

func tryMint(permissions: in String): RepoCredential {
  val none: Option[TenantApp] = None
  val app: Option[AppConfig] = Some(value = AppConfig(appId = "123456", keyPem = testKey))
  return resolveRepoCredentialWith(CapturingGitHub(), none, app, true, true, "https://github.com/acme/web", "", permissions, 1700000000.toLong())
}

test "the broker mints with the permissions it is given and reports them, restricted to the one repository" {
  match tryMint(pushPermissionsJson()) {
    case AppToken(token, _, installationId, permissions, rs, _) -> {
      assertEqual(token, secretToken, "the token")
      assertEqual(installationId, "4242", "installation")
      assertEqual(permissions, pushPermissionsJson(), "the recorded permissions are the requested ones")
      assertEqualInt(rs.length.toInt(), 1, "one repository")
      assertEqual(rs[0], "acme/web", "the repository")
    }
    case _ -> assertTrue(false, "an App token was expected")
  }
  match tryMint(readOnlyPermissionsJson()) {
    case AppToken(_, _, _, permissions, _, _) -> assertEqual(permissions, readOnlyPermissionsJson(), "read-only reported as read-only")
    case _ -> assertTrue(false, "an App token was expected")
  }
}

test "with App tokens required and none available, the broker refuses and never falls back to the vault" {
  val none: Option[TenantApp] = None
  val noApp: Option[AppConfig] = None
  match resolveRepoCredentialWith(CapturingGitHub(), none, noApp, true, true, "https://github.com/acme/web", "", pushPermissionsJson(), 1700000000.toLong()) {
    case RepoRefused(m) -> assertFalse(m.contains(secretToken), "no token in the refusal")
    case _ -> assertTrue(false, "a refusal was expected")
  }
}

test "a hand-off run whose token the platform minted is pushed like an App-token run" {
  assertTrue(decide(handoffOwner, goodBranch, "platform_token", "default", names(), repos()).allowed, "platform run")
  assertFalse(decide(handoffOwner, goodBranch, "vault", "default", names(), repos()).allowed, "vault run")
}
