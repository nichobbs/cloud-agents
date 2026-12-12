@test_module
package CloudAgents.RunnerCredentialsTests

import Std.Core
import Std.Testing
import CloudAgents.Ledger.ObserverPolicy
import CloudAgents.RunnerCredentials

func hasName(names: in slice[String], name: in String): Bool {
  for n in names {
    if n == name {
      return true
    }
  }
  return false
}

func refOf(url: in String): String {
  return match parseGitHubRepo(url) {
    case Some(r) -> r.owner + "/" + r.name
    case None -> "-"
  }
}

// ─── Repositories ────────────────────────────────────────────────────────────
test "only github.com repositories parse, in the shapes a session can store" {
  assertEqual(refOf("https://github.com/acme/web"), "acme/web", "plain")
  assertEqual(refOf("https://github.com/acme/web.git"), "acme/web", ".git")
  assertEqual(refOf("https://github.com/acme/web/"), "acme/web", "trailing slash")
  assertEqual(refOf("https://github.com/Acme-Org/my_repo.v2"), "Acme-Org/my_repo.v2", "owner, dots and underscores")
}

test "a leading dot is allowed in a repository name, so .github repositories work" {
  assertEqual(refOf("https://github.com/acme/.github"), "acme/.github", ".github")
  assertEqual(refOf("https://github.com/acme/.github.git"), "acme/.github", ".github.git")
  assertEqual(refOf("https://github.com/acme/.hidden"), "acme/.hidden", "another dotted name")
  val p = planRepos("https://github.com/acme/.github", "https://github.com/acme/web|main")
  assertTrue(p.coverable, "a session with a .github repository is coverable")
  assertEqual(p.names[0], ".github", "the name reaches the token request")
  assertTrue(mintRequestJson(p.names).contains("\".github\""), "and is in the request")
  assertEqual(refOf("https://github.com/acme/."), "-", "a single dot")
  assertEqual(refOf("https://github.com/acme/.."), "-", "dot dot")
}

test "anything that is not a plain github.com repository is refused" {
  for u in [
    "", "https://gitlab.com/acme/web", "http://github.com/acme/web", "https://github.com.evil.example/acme/web",
    "https://github.com@evil.example/acme/web", "https://github.com/acme", "https://github.com/acme/", "https://github.com//web",
    "https://github.com/acme/web/tree/main", "https://github.com/acme/..", "https://github.com/acme/.",
    "https://github.com/-acme/web", "https://github.com/acme-/web", "https://github.com/ac me/web", "https://github.com/acme/we\"b",
    "https://github.com/acme/web?x=1", "https://github.com/acme/web#frag", "https://github.com/ac_me/web",
    "https://GitHub.com/acme/web", "ssh://git@github.com/acme/web"
  ] {
    assertEqual(refOf(u), "-", "refused: " + u)
  }
}

test "a session's repositories become one restricted request, de-duplicated, in one owner" {
  val p = planRepos("https://github.com/acme/web", "https://github.com/acme/api|main https://github.com/ACME/Web.git|")
  assertTrue(p.coverable, "coverable")
  assertEqual(p.owner, "acme", "the owner")
  assertEqual(toString(p.names.length.toInt()), "2", "web and api; the repeated one is dropped (names are case-insensitive)")
  assertEqual(p.names[0], "web", "first")
  assertEqual(p.names[1], "api", "second")
  assertEqual(p.refs[0], "acme/web", "refs for the record")
  assertEqual(p.refs[1], "acme/api", "refs for the record")
}

test "a session that one installation cannot cover is not coverable, and says why" {
  val other = planRepos("https://github.com/acme/web", "https://github.com/someone-else/api|main")
  assertFalse(other.coverable, "two owners")
  assertTrue(other.reason.contains("more than one GitHub owner"), "the reason: " + other.reason)
  val gitlab = planRepos("https://github.com/acme/web", "https://gitlab.com/acme/x|main")
  assertFalse(gitlab.coverable, "a non-GitHub repository")
  assertTrue(gitlab.reason.contains("gitlab.com/acme/x"), "names the offender: " + gitlab.reason)
  assertFalse(planRepos("https://example.com/acme/web", "").coverable, "the main repository counts")
  assertTrue(planRepos("https://github.com/acme/web", "").coverable, "a single repository")
}

// ─── The token request ───────────────────────────────────────────────────────
test "the token request restricts repositories and permissions, exactly" {
  val names: slice[String] = ["web", "api"]
  assertEqual(
    mintRequestJson(names),
    "{\"repositories\":[\"web\",\"api\"],\"permissions\":{\"checks\":\"read\",\"contents\":\"write\",\"metadata\":\"read\",\"pull_requests\":\"write\"}}",
    "the whole body"
  )
}

test "the permission set is the minimum: no workflows, actions, administration, secrets or issues" {
  val j = permissionsJson()
  for forbidden in ["workflows", "actions", "administration", "secrets", "issues", "packages", "deployments", "statuses"] {
    assertFalse(j.contains(forbidden), "not requested: " + forbidden)
  }
  assertTrue(j.contains("\"contents\":\"write\""), "clone and push")
  assertTrue(j.contains("\"pull_requests\":\"write\""), "open the PR")
  assertTrue(j.contains("\"checks\":\"read\""), "read CI")
  assertEqual(toString(permissionPairs().length.toInt()), "4", "four permissions")
}

// ─── The JWT claims ──────────────────────────────────────────────────────────
test "the JWT claims skew the issue time back, expire well under ten minutes and name the App" {
  val now = 1700000000.toLong()
  val c = jwtClaimsJson("123456", now)
  assertEqual(c, "{\"iat\":1699999940,\"exp\":1700000540,\"iss\":\"123456\"}", "iat = now - 60, exp = now + 540")
  assertTrue(jwtLifetimeSeconds + jwtSkewSeconds <= 600, "GitHub's ceiling is ten minutes from iat")
  assertEqual(jwtHeaderJson(), "{\"alg\":\"RS256\",\"typ\":\"JWT\"}", "header")
}

test "an App id is letters, digits, dot, underscore and hyphen only" {
  assertTrue(isValidAppId("123456"), "numeric")
  assertTrue(isValidAppId("Iv1.8a61f9b3a7aba766"), "client id")
  for bad in ["", "12 34", "12\"34", "12,34", "a/b", "{\"x\":1}", "12\n34"] {
    assertFalse(isValidAppId(bad), "refused: " + bad)
  }
}

// ─── Modes ───────────────────────────────────────────────────────────────────
test "switches are on only for exactly 1" {
  assertTrue(isSwitchOn("1"), "1")
  for v in ["", "0", "true", "yes", " 1", "1 ", "01", "on"] {
    assertFalse(isSwitchOn(v), "off: '" + v + "'")
  }
}

test "the mode follows the profile and the compatibility switch" {
  assertEqual(resolveMode(false, "", ""), "default", "no profile")
  assertEqual(resolveMode(false, "p1", "selected"), "profile", "a selected profile")
  assertEqual(resolveMode(false, "p1", "all"), "all", "an all profile")
  assertEqual(resolveMode(true, "", ""), "legacy", "no profile under the switch")
  assertEqual(resolveMode(true, "p1", "all"), "legacy", "an all profile under the switch")
  assertEqual(resolveMode(true, "p1", "selected"), "profile", "the switch never widens a selected profile")
}

// ─── What each mode delivers ─────────────────────────────────────────────────
val vaultNames: slice[String] = [
  "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_AUTH_JSON", "GEMINI_OAUTH_CREDS_JSON", "DEEPSEEK_API_KEY",
  "OPENROUTER_API_KEY", "GOOGLE_GENERATIVE_AI_API_KEY", "GOOGLE_API_KEY", "GEMINI_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN",
  "CLAUDE_CREDENTIALS_JSON",
  "GITHUB_TOKEN", "GH_TOKEN", "AWS_SECRET_ACCESS_KEY", "NPM_TOKEN", "DOCKER_PASSWORD", "STRIPE_KEY", "GITHUB_PERSONAL_ACCESS_TOKEN"
]

func delivered(mode: in String, harness: in String, appToken: in Bool, requireApp: in Bool, grants: in slice[String]): slice[String] {
  var acc: slice[String] = []
  for n in vaultNames {
    if credentialAllowed(mode, harness, n, appToken, requireApp, grants, "") {
      acc = acc.append(n)
    }
  }
  return acc
}

test "a default run gets its harness's model credentials and nothing else from the vault" {
  val none: slice[String] = []
  val claude = delivered("default", "claude", true, false, none)
  assertTrue(hasName(claude, "ANTHROPIC_API_KEY"), "its model key")
  assertTrue(hasName(claude, "CLAUDE_CODE_OAUTH_TOKEN"), "its login")
  assertFalse(hasName(claude, "OPENAI_API_KEY"), "not another harness's key")
  assertFalse(hasName(claude, "AWS_SECRET_ACCESS_KEY"), "not a cloud secret")
  assertFalse(hasName(claude, "NPM_TOKEN"), "not a registry token")
  assertFalse(hasName(claude, "STRIPE_KEY"), "not an unknown secret")
  assertFalse(hasName(claude, "GITHUB_TOKEN"), "the user's GitHub token is replaced by the App token")
  assertFalse(hasName(claude, "GH_TOKEN"), "and so is the same token under another name")
  assertEqual(toString(claude.length.toInt()), "3", "exactly three credentials of the claude harness exist here")
  val codex = delivered("default", "codex", true, false, none)
  assertEqual(toString(codex.length.toInt()), "2", "codex gets its two key forms")
  assertTrue(hasName(codex, "OPENAI_API_KEY"), "its key")
  assertEqual(toString(delivered("default", "unknown-harness", true, false, none).length.toInt()), "0", "an unknown harness gets nothing")
}

test "without an App token a default run still gets GITHUB_TOKEN from the vault, and no other GitHub name" {
  val none: slice[String] = []
  val d = delivered("default", "claude", false, false, none)
  assertTrue(hasName(d, "GITHUB_TOKEN"), "as today, so existing deployments keep cloning")
  assertFalse(hasName(d, "GH_TOKEN"), "but GH_TOKEN is not part of the default")
  assertFalse(hasName(d, "GITHUB_PERSONAL_ACCESS_TOKEN"), "nor this one")
}

test "when App tokens are required no GitHub token of the user's reaches any mode" {
  val grants: slice[String] = ["GITHUB_TOKEN", "GH_TOKEN", "ANTHROPIC_API_KEY"]
  for mode in ["default", "profile", "all", "legacy"] {
    val d = delivered(mode, "claude", false, true, grants)
    assertFalse(hasName(d, "GITHUB_TOKEN"), mode + ": GITHUB_TOKEN")
    assertFalse(hasName(d, "GH_TOKEN"), mode + ": GH_TOKEN")
    assertFalse(hasName(d, "GITHUB_PERSONAL_ACCESS_TOKEN"), mode + ": GITHUB_PERSONAL_ACCESS_TOKEN")
  }
  assertTrue(hasName(delivered("all", "claude", false, true, grants), "AWS_SECRET_ACCESS_KEY"), "all mode still delivers the rest: an explicit opt-in")
}

test "a profile delivers exactly its grants, and an App token replaces a granted GITHUB_TOKEN" {
  val grants: slice[String] = ["ANTHROPIC_API_KEY", "GITHUB_TOKEN", "NPM_TOKEN"]
  val withVault = delivered("profile", "claude", false, false, grants)
  assertEqual(toString(withVault.length.toInt()), "3", "the three grants")
  assertTrue(hasName(withVault, "NPM_TOKEN"), "an explicit grant outside the model set")
  val withApp = delivered("profile", "claude", true, false, grants)
  assertEqual(toString(withApp.length.toInt()), "2", "the vault GITHUB_TOKEN is dropped")
  assertFalse(hasName(withApp, "GITHUB_TOKEN"), "replaced by the App token")
  val empty: slice[String] = []
  assertEqual(toString(delivered("profile", "claude", false, false, empty).length.toInt()), "0", "no grants, nothing")
}

test "all and legacy deliver everything except the user's GitHub token when an App token is in use" {
  val none: slice[String] = []
  assertEqual(toString(delivered("all", "claude", false, false, none).length.toInt()), toString(vaultNames.length.toInt()), "all: everything")
  assertEqual(toString(delivered("legacy", "claude", false, false, none).length.toInt()), toString(vaultNames.length.toInt()), "legacy: everything")
  val withApp = delivered("all", "claude", true, false, none)
  assertFalse(hasName(withApp, "GITHUB_TOKEN"), "GITHUB_TOKEN replaced")
  assertFalse(hasName(withApp, "GITHUB_PERSONAL_ACCESS_TOKEN"), "other GitHub names too")
  assertTrue(hasName(withApp, "STRIPE_KEY"), "the rest stays")
}

test "the default asks the store for model credentials plus GITHUB_TOKEN only when the vault is the repository credential" {
  val withVault = defaultCredentialNames("claude", true)
  assertTrue(hasName(withVault, "GITHUB_TOKEN"), "vault repo credential")
  assertTrue(hasName(withVault, "ANTHROPIC_API_KEY"), "model credentials")
  val noVault = defaultCredentialNames("claude", false)
  assertFalse(hasName(noVault, "GITHUB_TOKEN"), "not when an App token is used")
  assertEqual(toString(noVault.length.toInt()), "3", "model credentials only")
}

test "the observer's credentials are never wider than the harness's own model credentials" {
  for h in ["claude", "codex", "opencode", "gemini", "antigravity", "other"] {
    val mine = modelCredentialNames(h)
    val theirs = CloudAgents.Ledger.ObserverPolicy.observerCredentialNames(h)
    for n in theirs {
      assertTrue(hasName(mine, n), h + ": the observer's " + n + " is a model credential of the harness")
    }
  }
}

test "each harness's own login and key forms are model credentials; cross-harness delegation logins are not" {
  assertTrue(hasName(modelCredentialNames("codex"), "CODEX_API_KEY"), "codex reads CODEX_API_KEY first")
  assertTrue(hasName(modelCredentialNames("codex"), "OPENAI_API_KEY"), "and falls back to OPENAI_API_KEY")
  assertTrue(hasName(modelCredentialNames("gemini"), "GEMINI_API_KEY"), "gemini")
  assertTrue(hasName(modelCredentialNames("gemini"), "GOOGLE_API_KEY"), "and its alias")
  for h in ["claude", "codex", "opencode", "gemini", "antigravity"] {
    for delegationOnly in ["CODEX_AUTH_JSON", "GEMINI_OAUTH_CREDS_JSON", "DEEPSEEK_API_KEY", "OPENROUTER_API_KEY", "GOOGLE_GENERATIVE_AI_API_KEY"] {
      assertFalse(hasName(modelCredentialNames(h), delegationOnly), h + ": " + delegationOnly + " is for delegation and needs a selected profile")
    }
  }
}

test "a profile that grants no GITHUB_TOKEN gets no repository credential; every other mode does" {
  val grantsNone: slice[String] = ["ANTHROPIC_API_KEY"]
  val grantsRepo: slice[String] = ["GITHUB_TOKEN"]
  assertFalse(needsRepoCredential("profile", grantsNone), "profile without it")
  assertTrue(needsRepoCredential("profile", grantsRepo), "profile with it")
  for m in ["default", "all", "legacy"] {
    assertTrue(needsRepoCredential(m, grantsNone), m)
  }
}

// ─── Fallback ────────────────────────────────────────────────────────────────
test "only a missing App or a missing installation may fall back, and never when App tokens are required" {
  for k in ["not_configured", "no_installation", "not_covered"] {
    assertTrue(mayFallBack(k, false), k + " falls back")
    assertFalse(mayFallBack(k, true), k + " is refused when required")
  }
  assertFalse(mayFallBack("failed", false), "a failure never silently widens the run")
  assertFalse(mayFallBack("failed", true), "nor when required")
  assertFalse(mayFallBack("minted", false), "an unknown kind is not a fallback")
}

// ─── The grant record ────────────────────────────────────────────────────────
func sample(): GrantRecord {
  val names: slice[String] = ["OPENAI_API_KEY", "ANTHROPIC_API_KEY"]
  val repos: slice[String] = ["acme/web"]
  return GrantRecord(
    sessionId = "s1", runSeq = 3, tenantId = "personal:gh-1", userId = "gh-1", harness = "claude", mode = "default",
    credentialNames = names, repoSource = "app_token", appRepos = repos, appPermissions = permissionsJson(),
    appTokenExpiresAt = "2026-12-03T10:00:00Z", installationId = "42", appFallback = "", modelSource = ""
  )
}

test "the canonical grant form is fixed, sorted and carries names only" {
  val j = canonicalGrantJson(sample())
  assertTrue(j.startsWith("{\"sessionId\":\"s1\",\"runSeq\":3,"), "fixed key order: " + j)
  assertTrue(j.contains("\"credentialNames\":[\"ANTHROPIC_API_KEY\",\"OPENAI_API_KEY\"]"), "names sorted")
  assertTrue(j.contains("\"repoSource\":\"app_token\""), "source")
  assertTrue(j.contains("\"appRepos\":[\"acme/web\"]"), "repos")
  assertFalse(j.contains("ghs_"), "no token")
}

test "the digest is stable under name order and moves with every field" {
  val base = grantDigest(sample())
  assertEqual(toString(base.length.toInt()), "64", "sha-256 hex")
  assertEqual(base, grantDigest(sample()), "stable")
  val reordered: slice[String] = ["ANTHROPIC_API_KEY", "OPENAI_API_KEY"]
  val s = sample()
  val same = GrantRecord(
    sessionId = s.sessionId, runSeq = s.runSeq, tenantId = s.tenantId, userId = s.userId, harness = s.harness, mode = s.mode,
    credentialNames = reordered, repoSource = s.repoSource, appRepos = s.appRepos, appPermissions = s.appPermissions,
    appTokenExpiresAt = s.appTokenExpiresAt, installationId = s.installationId, appFallback = s.appFallback, modelSource = ""
  )
  assertEqual(grantDigest(same), base, "name order does not matter")
  val extra: slice[String] = ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "NPM_TOKEN"]
  val widened = GrantRecord(
    sessionId = s.sessionId, runSeq = s.runSeq, tenantId = s.tenantId, userId = s.userId, harness = s.harness, mode = s.mode,
    credentialNames = extra, repoSource = s.repoSource, appRepos = s.appRepos, appPermissions = s.appPermissions,
    appTokenExpiresAt = s.appTokenExpiresAt, installationId = s.installationId, appFallback = s.appFallback, modelSource = ""
  )
  assertFalse(grantDigest(widened) == base, "an extra credential changes the digest")
  val moved = GrantRecord(
    sessionId = s.sessionId, runSeq = 4, tenantId = s.tenantId, userId = s.userId, harness = s.harness, mode = s.mode,
    credentialNames = s.credentialNames, repoSource = s.repoSource, appRepos = s.appRepos, appPermissions = s.appPermissions,
    appTokenExpiresAt = s.appTokenExpiresAt, installationId = s.installationId, appFallback = s.appFallback, modelSource = ""
  )
  assertFalse(grantDigest(moved) == base, "another run changes the digest")
}

test "sortedNames orders bytewise and keeps duplicates out of the way of nothing" {
  val names: slice[String] = ["b", "C", "a", "B"]
  val s = sortedNames(names)
  assertEqual(s[0], "B", "uppercase first")
  assertEqual(s[1], "C", "then C")
  assertEqual(s[2], "a", "then lowercase")
  assertEqual(s[3], "b", "last")
}

// ─── Review round ────────────────────────────────────────────────────────────
test "every GitHub token name is recognised, individually, in any case" {
  // Literal names, not the module's own list: a name dropped from the list must fail here.
  for n in [
    "GITHUB_TOKEN", "GH_TOKEN", "GITHUB_PERSONAL_ACCESS_TOKEN", "GITHUB_PAT", "GH_PAT", "GH_ENTERPRISE_TOKEN",
    "GITHUB_ENTERPRISE_TOKEN", "COPILOT_GITHUB_TOKEN", "GITHUB_ACCESS_TOKEN", "github_token", "gh_token", "Github_Token",
    "github-token", "github.token", "GH_DEPLOY_KEY", "MY_GITHUB_SECRET", "githubKey", "TOKEN_GH", "GITHUB_APP_PRIVATE_KEY",
    "GITHUB_PASSWORD", "GITHUB_AUTH"
  ] {
    assertTrue(isGitHubCredentialName(n), "recognised: " + n)
  }
}

test "names that are not GitHub tokens are not swept up" {
  for n in [
    "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "NPM_TOKEN", "AWS_SECRET_ACCESS_KEY", "GITHUB_CLIENT_ID", "GH_HOST", "GHOST_TOKEN",
    "WEIGHT_KEY", "DOCKER_PASSWORD", "STRIPE_KEY", "", "GITHUB", "GH_"
  ] {
    assertFalse(isGitHubCredentialName(n), "not a GitHub token: '" + n + "'")
  }
}

test "the mode is the default whenever there is no profile, whatever mode string is passed" {
  assertEqual(resolveMode(false, "", ""), "default", "empty mode, no profile")
  assertEqual(resolveMode(false, "", "all"), "default", "a stray mode string without a profile id")
  assertEqual(resolveMode(false, "", "selected"), "default", "even selected")
  assertEqual(resolveMode(true, "", "selected"), "legacy", "legacy applies to no profile")
  assertEqual(resolveMode(false, "p1", ""), "all", "a profile with an unrecognised mode is treated as all, as the vault read does")
  assertEqual(resolveMode(false, "p1", "bogus"), "all", "likewise")
}

test "a suspicious switch value is one that is set but is not 0, 1 or empty" {
  assertFalse(switchValueSuspicious(""), "unset")
  assertFalse(switchValueSuspicious("1"), "on")
  assertFalse(switchValueSuspicious("0"), "an explicit off")
  for v in ["true", "yes", " 1", "1 ", "01", "on", "TRUE", "2"] {
    assertTrue(switchValueSuspicious(v), "warned: '" + v + "'")
  }
}

test "RFC 3339 UTC timestamps parse to epoch seconds, and nothing else does" {
  assertEqual(toString(parseRfc3339Utc("2023-11-14T22:13:20Z")), "1700000000", "a known instant")
  assertEqual(toString(parseRfc3339Utc("1970-01-01T00:00:00Z")), "0", "the epoch")
  assertEqual(toString(parseRfc3339Utc("2024-02-29T12:00:00Z")), "1709208000", "a leap day")
  for bad in ["", "2023-11-14 22:13:20Z", "2023-11-14T22:13:20", "2023-11-14T22:13:20+00:00", "2023-13-14T22:13:20Z", "2023-11-14T25:13:20Z", "garbage", "2023-11-14T22:13:2xZ"] {
    assertEqual(toString(parseRfc3339Utc(bad)), "-1", "refused: '" + bad + "'")
  }
}

test "a token expiry must be in the future and within the hour GitHub grants" {
  val now = 1700000000.toLong()
  assertTrue(tokenExpiryAcceptable("2023-11-14T23:13:20Z", now), "an hour ahead")
  assertTrue(tokenExpiryAcceptable("2023-11-14T22:13:21Z", now), "a second ahead")
  assertTrue(tokenExpiryAcceptable("2023-11-14T23:18:20Z", now), "an hour and five minutes: the edge")
  assertFalse(tokenExpiryAcceptable("2023-11-14T23:18:21Z", now), "a second past the edge")
  assertFalse(tokenExpiryAcceptable("2023-11-14T22:13:20Z", now), "now is already expired")
  assertFalse(tokenExpiryAcceptable("2023-11-14T20:00:00Z", now), "in the past")
  assertFalse(tokenExpiryAcceptable("2030-01-01T00:00:00Z", now), "years ahead")
  assertFalse(tokenExpiryAcceptable("soon", now), "unparseable")
}

test "request_secret never delivers a GitHub token while App tokens are required or in use" {
  val none: slice[String] = []
  for n in ["GITHUB_TOKEN", "gh_token", "COPILOT_GITHUB_TOKEN", "GH_PAT"] {
    assertTrue(secretRequestRefusal(n, "default", none, true, false).length.toInt() > 0, "required: " + n)
    assertTrue(secretRequestRefusal(n, "all", none, false, true).length.toInt() > 0, "App token in use: " + n)
    assertTrue(secretRequestRefusal(n, "legacy", none, true, true).length.toInt() > 0, "both: " + n)
  }
  assertEqual(secretRequestRefusal("GITHUB_TOKEN", "default", none, false, false), "", "no App, not required: allowed with an approval, as before")
  assertEqual(secretRequestRefusal("NPM_TOKEN", "default", none, true, true), "", "a non-GitHub credential is not affected by the GitHub rule")
}

test "request_secret under a selected profile is limited to that profile's grants" {
  val granted: slice[String] = ["ANTHROPIC_API_KEY", "CLOUD_AGENTS_CALLBACK_TOKEN"]
  assertEqual(secretRequestRefusal("ANTHROPIC_API_KEY", "profile", granted, false, false), "", "a granted name")
  assertTrue(secretRequestRefusal("NPM_TOKEN", "profile", granted, false, false).length.toInt() > 0, "an ungranted name is refused")
  assertEqual(secretRequestRefusal("NPM_TOKEN", "default", granted, false, false), "", "a default run may ask for more, with an approval")
  assertEqual(secretRequestRefusal("NPM_TOKEN", "all", granted, false, false), "", "an all run too")
  assertEqual(secretRequestRefusal("NPM_TOKEN", "legacy", granted, false, false), "", "and a legacy one")
}

test "stored name arrays read back as the names written" {
  val names = namesFromJsonArray("[\"ANTHROPIC_API_KEY\",\"GITHUB_TOKEN\"]")
  assertEqual(toString(names.length.toInt()), "2", "two names")
  assertEqual(names[0], "ANTHROPIC_API_KEY", "first")
  assertEqual(names[1], "GITHUB_TOKEN", "second")
  assertEqual(toString(namesFromJsonArray("[]").length.toInt()), "0", "empty")
  assertEqual(toString(namesFromJsonArray("").length.toInt()), "0", "nothing")
}

test "the canonical grant form carries the fallback reason and the digest moves with it" {
  val s = sample()
  val fellBack = GrantRecord(
    sessionId = s.sessionId, runSeq = s.runSeq, tenantId = s.tenantId, userId = s.userId, harness = s.harness, mode = s.mode,
    credentialNames = s.credentialNames, repoSource = "vault", appRepos = s.appRepos, appPermissions = s.appPermissions,
    appTokenExpiresAt = s.appTokenExpiresAt, installationId = s.installationId, appFallback = "no_installation", modelSource = ""
  )
  assertTrue(canonicalGrantJson(fellBack).contains("\"appFallback\":\"no_installation\""), "the reason is in the record")
  assertFalse(grantDigest(fellBack) == grantDigest(s), "and in the digest")
}

test "names the shell, loader, git, Node and Python read as control input are reserved" {
  val reserved: slice[String] = [
    "BASH_ENV", "ENV", "LD_PRELOAD", "LD_LIBRARY_PATH", "LD_AUDIT", "LD_ANYTHING", "GIT_SSH_COMMAND", "GIT_CONFIG_COUNT",
    "GIT_CONFIG_KEY_0", "GIT_CONFIG_GLOBAL", "GIT_EXEC_PATH", "GIT_ASKPASS", "NODE_OPTIONS", "NODE_EXTRA_CA_CERTS",
    "PYTHONSTARTUP", "PYTHONPATH", "PATH", "SHELL", "HOME", "PROMPT_COMMAND", "BASH_FUNC_x", "HTTPS_PROXY", "SSL_CERT_FILE",
    "CLOUD_AGENTS_ANYTHING", "PROMPT", "SESSION_ID"
  ]
  var i = 0
  while i < reserved.length {
    assertTrue(isReservedCredentialName(reserved[i]), reserved[i] + " must be reserved")
    i = i + 1
  }
  val fine: slice[String] = ["GITHUB_TOKEN", "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "MY_TOKEN", "GIT_TOKEN", "GITLAB_TOKEN", "LDAP_PASSWORD"]
  var j = 0
  while j < fine.length {
    assertTrue(not isReservedCredentialName(fine[j]), fine[j] + " must not be reserved")
    j = j + 1
  }
}

test "selectCredentials never injects a reserved name, even one the vault still holds" {
  val sel = selectCredentials(
    false, "legacy", "claude",
    ["ANTHROPIC_API_KEY", "BASH_ENV", "LD_PRELOAD", "GITHUB_TOKEN"],
    ["a", "b", "c", "d"],
    false, false, [], ""
  )
  assertEqualInt(sel.names.length.toInt(), 2, "the two reserved names are dropped")
  assertEqual(sel.names[0], "ANTHROPIC_API_KEY", "first kept")
  assertEqual(sel.names[1], "GITHUB_TOKEN", "second kept")
  assertEqual(sel.values[1], "d", "values stay parallel")
}

// ─── Renewal (docs/runner-credentials.md "Renewal") ──────────────────────────
val renewNow: Long = 1700000000.toLong()

func decide(source: in String, mode: in String, granted: in slice[String], expiresAt: in String, renewals: in Int, now: in Long): RenewalDecision {
  return renewalDecision(source, mode, "claude", granted, expiresAt, renewals, now)
}

test "renewal is allowed for an App-token run whose token is inside the window" {
  val granted: slice[String] = ["ANTHROPIC_API_KEY", "GITHUB_TOKEN"]
  // Expires in 600 s: inside the 900 s window.
  val d = decide("app_token", "default", granted, "2023-11-14T22:23:20Z", 0, renewNow)
  assertTrue(d.allowed, "allowed: " + d.message)
  assertEqual(d.code, "ok", "ok")
  // Already expired: allowed too (the token is gone, renewal is the remedy).
  assertTrue(decide("app_token", "default", granted, "2023-11-14T22:00:00Z", 0, renewNow).allowed, "expired token renews")
  // An unreadable expiry does not block (the count bound still applies).
  assertTrue(decide("app_token", "default", granted, "", 0, renewNow).allowed, "unknown expiry renews")
}

test "renewal too early is 429 with the wait until the window opens" {
  val granted: slice[String] = ["GITHUB_TOKEN"]
  val d = decide("app_token", "default", granted, "2023-11-14T23:13:20Z", 0, renewNow)
  assertFalse(d.allowed, "3600 s left: too early")
  assertEqualInt(d.status, 429, "429")
  assertEqual(d.code, "too_early", "code")
  assertEqualInt(d.retryAfterSeconds, 3600 - renewalWindowSeconds, "retry after the window opens")
  // Exactly at the window edge it is allowed.
  assertTrue(decide("app_token", "default", granted, "2023-11-14T22:28:20Z", 0, renewNow).allowed, "900 s left: allowed")
  assertFalse(decide("app_token", "default", granted, "2023-11-14T22:28:21Z", 0, renewNow).allowed, "901 s left: not yet")
}

test "renewal is bounded per run" {
  val granted: slice[String] = ["GITHUB_TOKEN"]
  assertTrue(decide("app_token", "default", granted, "", maxRenewalsPerRun - 1, renewNow).allowed, "the last one is allowed")
  val d = decide("app_token", "default", granted, "", maxRenewalsPerRun, renewNow)
  assertFalse(d.allowed, "past the cap")
  assertEqualInt(d.status, 403, "403")
  assertEqual(d.code, "limit_reached", "code")
  assertEqualInt(maxRenewalsPerRun, 24, "the documented bound")
  assertEqualInt(renewalWindowSeconds, 900, "the documented window")
}

test "a vault-token or no-token run is not renewable (409), whatever else is true" {
  val granted: slice[String] = ["GITHUB_TOKEN"]
  for source in ["vault", "none", "request_secret"] {
    val d = decide(source, "default", granted, "", 0, renewNow)
    assertFalse(d.allowed, source)
    assertEqualInt(d.status, 409, source + " is 409")
    assertEqual(d.code, "not_renewable", source + " code")
    assertTrue(d.message.contains("vault GITHUB_TOKEN"), "the body tells the helper to keep its token: " + d.message)
  }
}

test "renewal follows the credential policy: a profile that does not grant GITHUB_TOKEN is refused" {
  val withIt: slice[String] = ["GITHUB_TOKEN", "OPENAI_API_KEY"]
  val without: slice[String] = ["OPENAI_API_KEY"]
  assertTrue(decide("app_token", "profile", withIt, "", 0, renewNow).allowed, "a profile that grants it renews")
  val d = decide("app_token", "profile", without, "", 0, renewNow)
  assertFalse(d.allowed, "a profile that does not grant it never renews")
  assertEqualInt(d.status, 403, "403")
  assertEqual(d.code, "not_permitted", "code")
}

test "a renewal's repositories are exactly the base grant's, and an unusable ref is not coverable" {
  val refs: slice[String] = ["acme/web", "acme/api"]
  val p = planFromRefs(refs)
  assertTrue(p.coverable, "coverable")
  assertEqual(p.owner, "acme", "owner")
  assertEqual(p.refs[0], "acme/web", "first")
  assertEqual(p.refs[1], "acme/api", "second")
  val mixed: slice[String] = ["acme/web", "other/api"]
  assertFalse(planFromRefs(mixed).coverable, "two owners")
  val bad: slice[String] = ["not a repo"]
  assertFalse(planFromRefs(bad).coverable, "garbage")
  val none: slice[String] = []
  assertFalse(planFromRefs(none).coverable, "empty")
}

test "the renewal response has the token, the RFC 3339 expiry and the epoch, and nothing else" {
  assertEqual(
    renewalResponseJson("ghs_x", "2023-11-14T23:13:20Z"),
    "{\"token\":\"ghs_x\",\"expiresAt\":\"2023-11-14T23:13:20Z\",\"expiresAtEpoch\":1700003600}",
    "the whole body"
  )
}

test "a tenant's requireTokens withholds the vault GITHUB_TOKEN while other credentials stay" {
  val names: slice[String] = ["ANTHROPIC_API_KEY", "GITHUB_TOKEN"]
  val values: slice[String] = ["a", "g"]
  // The caller ORs the deployment switch with the tenant flag; no App token is in use here.
  val withFlag = selectCredentials(false, "legacy", "claude", names, values, false, true, [], "")
  assertEqualInt(withFlag.names.length.toInt(), 1, "only the model key remains")
  assertEqual(withFlag.names[0], "ANTHROPIC_API_KEY", "the vault GITHUB_TOKEN is withheld")
  val without = selectCredentials(false, "legacy", "claude", names, values, false, false, [], "")
  assertEqualInt(without.names.length.toInt(), 2, "without the flag both pass")
}
