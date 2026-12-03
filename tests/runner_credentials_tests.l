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

test "anything that is not a plain github.com repository is refused" {
  for u in [
    "", "https://gitlab.com/acme/web", "http://github.com/acme/web", "https://github.com.evil.example/acme/web",
    "https://github.com@evil.example/acme/web", "https://github.com/acme", "https://github.com/acme/", "https://github.com//web",
    "https://github.com/acme/web/tree/main", "https://github.com/acme/..", "https://github.com/acme/.hidden",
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
  "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GOOGLE_API_KEY", "GEMINI_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CREDENTIALS_JSON",
  "GITHUB_TOKEN", "GH_TOKEN", "AWS_SECRET_ACCESS_KEY", "NPM_TOKEN", "DOCKER_PASSWORD", "STRIPE_KEY", "GITHUB_PERSONAL_ACCESS_TOKEN"
]

func delivered(mode: in String, harness: in String, appToken: in Bool, requireApp: in Bool, grants: in slice[String]): slice[String] {
  var acc: slice[String] = []
  for n in vaultNames {
    if credentialAllowed(mode, harness, n, appToken, requireApp, grants) {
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
  assertEqual(toString(codex.length.toInt()), "1", "codex gets one")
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

test "the model credential allowlist is the observer's, so the two cannot drift" {
  for h in ["claude", "codex", "opencode", "gemini", "antigravity", "other"] {
    val mine = modelCredentialNames(h)
    val theirs = CloudAgents.Ledger.ObserverPolicy.observerCredentialNames(h)
    assertEqual(toString(mine.length.toInt()), toString(theirs.length.toInt()), h + ": same length")
    for n in mine {
      assertTrue(hasName(theirs, n), h + ": " + n)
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
    appTokenExpiresAt = "2026-12-03T10:00:00Z", installationId = "42"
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
    appTokenExpiresAt = s.appTokenExpiresAt, installationId = s.installationId
  )
  assertEqual(grantDigest(same), base, "name order does not matter")
  val extra: slice[String] = ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "NPM_TOKEN"]
  val widened = GrantRecord(
    sessionId = s.sessionId, runSeq = s.runSeq, tenantId = s.tenantId, userId = s.userId, harness = s.harness, mode = s.mode,
    credentialNames = extra, repoSource = s.repoSource, appRepos = s.appRepos, appPermissions = s.appPermissions,
    appTokenExpiresAt = s.appTokenExpiresAt, installationId = s.installationId
  )
  assertFalse(grantDigest(widened) == base, "an extra credential changes the digest")
  val moved = GrantRecord(
    sessionId = s.sessionId, runSeq = 4, tenantId = s.tenantId, userId = s.userId, harness = s.harness, mode = s.mode,
    credentialNames = s.credentialNames, repoSource = s.repoSource, appRepos = s.appRepos, appPermissions = s.appPermissions,
    appTokenExpiresAt = s.appTokenExpiresAt, installationId = s.installationId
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
