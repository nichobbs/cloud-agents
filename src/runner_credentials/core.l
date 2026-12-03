//! CloudAgents.RunnerCredentials — the pure core of runner credentials
//! (docs/runner-credentials.md): which repositories a session's GitHub token must
//! cover, the minimum permission set and the request that asks for it, the App JWT's
//! header and claims, the credential mode and which vault credentials it delivers,
//! the fallback decision, and the grant record a run leaves behind.
//!
//! Nothing here reads the environment, the database or the network, so all of it is
//! unit-testable. `CloudAgents.GitHubApp` signs and calls GitHub, `CloudAgents.RunnerBroker`
//! puts the pieces together, `CloudAgents.PgStore.CredentialGrants` stores the record.
@runtime_checked
package CloudAgents.RunnerCredentials

import Std.Core
import CloudAgents.Crypto
import CloudAgents.Streaming

@externInstance
@externTarget("System.String.ToLowerInvariant")
func lowerInvariant(s: in String): String = ()

// ─── Settings ────────────────────────────────────────────────────────────────
/// Whether a switch is on: exactly `1`, nothing else (`true`, `yes`, ` 1` keep it off).
pub func isSwitchOn(value: in String): Bool {
  return value == "1"
}

// ─── Repositories ────────────────────────────────────────────────────────────
pub record RepoRef {
  pub owner: String
  pub name: String
}

func isAlnum(c: in Int): Bool {
  return (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122)
}

func validOwner(s: in String): Bool {
  val n = s.length.toInt()
  if n == 0 or n > 39 or s.startsWith("-") or s.endsWith("-") {
    return false
  }
  var i = 0
  while i < n {
    val c = s.codeUnitAt(i)
    if not (isAlnum(c) or c == 45) {
      return false
    }
    i = i + 1
  }
  return true
}

func validRepoName(s: in String): Bool {
  val n = s.length.toInt()
  if n == 0 or n > 100 or s == "." or s == ".." or s.startsWith(".") {
    return false
  }
  var i = 0
  while i < n {
    val c = s.codeUnitAt(i)
    if not (isAlnum(c) or c == 45 or c == 95 or c == 46) {
      return false
    }
    i = i + 1
  }
  return true
}

/// `owner/name` of a `https://github.com/owner/name[.git][/]` URL, or None for any other
/// host, scheme, shape or character. Strict on purpose: only what can name a GitHub
/// repository is ever sent to GitHub as a repository restriction.
pub func parseGitHubRepo(url: in String): Option[RepoRef] {
  val prefix = "https://github.com/"
  if not url.startsWith(prefix) {
    return None
  }
  var rest = url.substring(prefix.length.toInt(), url.length.toInt() - prefix.length.toInt())
  if rest.endsWith("/") {
    rest = rest.substring(0, rest.length.toInt() - 1)
  }
  if rest.endsWith(".git") {
    rest = rest.substring(0, rest.length.toInt() - 4)
  }
  val slash = rest.indexOf("/")
  if slash <= 0 {
    return None
  }
  val owner = rest.substring(0, slash)
  val name = rest.substring(slash + 1, rest.length.toInt() - slash - 1)
  if name.contains("/") or not validOwner(owner) or not validRepoName(name) {
    return None
  }
  return Some(value = RepoRef(owner = owner, name = name))
}

/// The URL part of an `EXTRA_REPOS` entry (`url|branch`).
func urlOfEntry(entry: in String): String {
  val bar = entry.indexOf("|")
  if bar < 0 {
    return entry
  }
  return entry.substring(0, bar)
}

/// The space-separated entries of an `EXTRA_REPOS` value.
func entriesOf(extraRepos: in String): slice[String] {
  var acc: slice[String] = []
  var start = 0
  var i = 0
  val n = extraRepos.length.toInt()
  while i <= n {
    if i == n or extraRepos.substring(i, 1) == " " {
      if i > start {
        acc = acc.append(extraRepos.substring(start, i - start))
      }
      start = i + 1
    }
    i = i + 1
  }
  return acc
}

/// What the session's repositories need of a GitHub token.
pub record RepoPlan {
  /// One installation token can cover every repository.
  pub coverable: Bool
  /// The owner of all of them (when coverable).
  pub owner: String
  /// Repository names, de-duplicated, in the order given (when coverable).
  pub names: slice[String]
  /// `owner/name` for each, for the grant record.
  pub refs: slice[String]
  /// Why not, naming the first repository that cannot be covered (when not coverable).
  pub reason: String
}

func notCoverable(reason: in String): RepoPlan {
  val none: slice[String] = []
  return RepoPlan(coverable = false, owner = "", names = none, refs = none, reason = reason)
}

/// The repositories of a session (`repoUrl` plus the `EXTRA_REPOS` value) as one token
/// request. Every repository must be on github.com and in ONE owner's account (an
/// installation, and so a token, belongs to one owner); otherwise the session is not
/// coverable and the reason names the first offender.
pub func planRepos(repoUrl: in String, extraRepos: in String): RepoPlan {
  var urls: slice[String] = [repoUrl]
  for entry in entriesOf(extraRepos) {
    urls = urls.append(urlOfEntry(entry))
  }
  var owner = ""
  var names: slice[String] = []
  var refs: slice[String] = []
  for u in urls {
    val parsed = match parseGitHubRepo(u) {
      case Some(r) -> r
      case None -> return notCoverable("a repository of this session is not a github.com repository: " + clip(u))
    }
    if owner.length.toInt() == 0 {
      owner = parsed.owner
    } else if lowerInvariant(owner) != lowerInvariant(parsed.owner) {
      return notCoverable("the session's repositories belong to more than one GitHub owner (" + owner + " and " + parsed.owner + "): one token covers one owner")
    }
    var seen = false
    for existing in names {
      if lowerInvariant(existing) == lowerInvariant(parsed.name) {
        seen = true
      }
    }
    if not seen {
      names = names.append(parsed.name)
      refs = refs.append(parsed.owner + "/" + parsed.name)
    }
  }
  return RepoPlan(coverable = true, owner = owner, names = names, refs = refs, reason = "")
}

func clip(s: in String): String {
  if s.length.toInt() > 80 {
    return s.substring(0, 80) + "..."
  }
  return s
}

// ─── The token request ───────────────────────────────────────────────────────
/// The permissions a run's token is limited to, as `name=level` (docs/runner-credentials.md D2).
pub func permissionPairs(): slice[String] {
  return ["checks=read", "contents=write", "metadata=read", "pull_requests=write"]
}

/// The permission set as a JSON object, keys in the order above.
pub func permissionsJson(): String {
  var acc = ""
  var first = true
  for p in permissionPairs() {
    val eq = p.indexOf("=")
    val item = "\"" + p.substring(0, eq) + "\":\"" + p.substring(eq + 1, p.length.toInt() - eq - 1) + "\""
    acc = if first { item } else { acc + "," + item }
    first = false
  }
  return "{" + acc + "}"
}

/// The body of `POST /app/installations/{id}/access_tokens`: the repositories the
/// token is restricted to, and the permissions. Names were validated by `planRepos`.
pub func mintRequestJson(names: in slice[String]): String {
  var acc = ""
  var first = true
  for n in names {
    val item = "\"" + n + "\""
    acc = if first { item } else { acc + "," + item }
    first = false
  }
  return "{\"repositories\":[" + acc + "],\"permissions\":" + permissionsJson() + "}"
}

// ─── The App JWT ─────────────────────────────────────────────────────────────
/// The JWT header (RS256).
pub func jwtHeaderJson(): String {
  return "{\"alg\":\"RS256\",\"typ\":\"JWT\"}"
}

/// Seconds the issue time is moved into the past, for clock skew against GitHub.
pub val jwtSkewSeconds: Int = 60

/// Seconds a JWT lives after `nowSeconds`: GitHub allows at most 600.
pub val jwtLifetimeSeconds: Int = 540

/// An App id or client id GitHub accepts as `iss`: letters, digits, `.`, `_`, `-`.
pub func isValidAppId(id: in String): Bool {
  val n = id.length.toInt()
  if n == 0 or n > 40 {
    return false
  }
  var i = 0
  while i < n {
    val c = id.codeUnitAt(i)
    if not (isAlnum(c) or c == 46 or c == 95 or c == 45) {
      return false
    }
    i = i + 1
  }
  return true
}

/// The JWT claims: `iat` skewed into the past, `exp` well under ten minutes ahead,
/// `iss` the App id.
pub func jwtClaimsJson(appId: in String, nowSeconds: in Long): String {
  val iat = nowSeconds - jwtSkewSeconds.toLong()
  val exp = nowSeconds + jwtLifetimeSeconds.toLong()
  return "{\"iat\":" + toString(iat) + ",\"exp\":" + toString(exp) + ",\"iss\":\"" + appId + "\"}"
}

// ─── Modes and what each delivers ────────────────────────────────────────────
/// The credential mode of a run: `default` (no profile), `profile` (a `selected`
/// profile), `all` (an `all` profile) or `legacy` (the compatibility switch, for what
/// used to be everything).
pub func resolveMode(legacySwitch: in Bool, profileId: in String, profileCredentialMode: in String): String {
  if profileId.length.toInt() == 0 {
    return if legacySwitch { "legacy" } else { "default" }
  }
  if profileCredentialMode == "selected" {
    return "profile"
  }
  return if legacySwitch { "legacy" } else { "all" }
}

/// The model credentials a harness reads: the only vault credentials a `default` run gets.
/// An allowlist (a credential of a kind not listed is never delivered by default).
pub func modelCredentialNames(harness: in String): slice[String] {
  if harness == "claude" {
    return ["ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CREDENTIALS_JSON"]
  }
  if harness == "codex" {
    return ["OPENAI_API_KEY"]
  }
  if harness == "opencode" {
    return ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GOOGLE_API_KEY", "OPENCODE_API_KEY", "OPENCODE_ZEN_API_KEY"]
  }
  if harness == "gemini" {
    return ["GEMINI_API_KEY", "GOOGLE_API_KEY"]
  }
  if harness == "antigravity" {
    return ["ANTIGRAVITY_API_KEY", "GEMINI_API_KEY", "GOOGLE_API_KEY"]
  }
  return []
}

/// The name of the repository credential the entrypoints read.
pub val repoCredentialName = "GITHUB_TOKEN"

/// Whether a credential name is a GitHub token under any common name.
pub func isGitHubCredentialName(name: in String): Bool {
  return name == "GITHUB_TOKEN" or name == "GH_TOKEN" or name == "GITHUB_PERSONAL_ACCESS_TOKEN" or name == "GITHUB_PAT" or
    name == "GH_ENTERPRISE_TOKEN"
}

func contains(names: in slice[String], name: in String): Bool {
  for n in names {
    if n == name {
      return true
    }
  }
  return false
}

/// Does a run in `mode` get a repository credential at all? Every mode but `profile`
/// does; a `profile` run gets one only when the profile grants `GITHUB_TOKEN`.
pub func needsRepoCredential(mode: in String, profileGrants: in slice[String]): Bool {
  if mode == "profile" {
    return contains(profileGrants, repoCredentialName)
  }
  return true
}

/// May the vault credential `name` reach the container? `appTokenInUse`: an App token is
/// being delivered as `GITHUB_TOKEN` (so no GitHub token from the vault may be).
/// `requireApp`: the user's own GitHub token never reaches a runner. `profileGrants`: the
/// profile's named grants (used in `profile` mode).
pub func credentialAllowed(
  mode: in String,
  harness: in String,
  name: in String,
  appTokenInUse: in Bool,
  requireApp: in Bool,
  profileGrants: in slice[String]
): Bool {
  if isGitHubCredentialName(name) and (appTokenInUse or requireApp) {
    return false
  }
  if mode == "default" {
    // The repository credential from the vault only as today's fallback; other GitHub
    // names are never part of the default.
    return contains(modelCredentialNames(harness), name) or name == repoCredentialName
  }
  if mode == "profile" {
    return contains(profileGrants, name)
  }
  return true
}

/// The credentials a run is handed, from what the vault returned: `names` and `values`
/// are parallel. An observer gets only its harness's model credentials; every other run
/// is filtered by `credentialAllowed`. Order is preserved. Never logs a value.
pub record CredSelection {
  pub names: slice[String]
  pub values: slice[String]
}

pub func selectCredentials(
  observer: in Bool,
  mode: in String,
  harness: in String,
  names: in slice[String],
  values: in slice[String],
  appTokenInUse: in Bool,
  requireApp: in Bool,
  profileGrants: in slice[String]
): CredSelection
  requires: names.length == values.length
{
  var keptNames: slice[String] = []
  var keptValues: slice[String] = []
  var i = 0
  while i < names.length {
    val allowed = if observer {
      contains(modelCredentialNames(harness), names[i])
    } else {
      credentialAllowed(mode, harness, names[i], appTokenInUse, requireApp, profileGrants)
    }
    if allowed {
      keptNames = keptNames.append(names[i])
      keptValues = keptValues.append(values[i])
    }
    i = i + 1
  }
  return CredSelection(names = keptNames, values = keptValues)
}

/// The vault credential names a `default` run asks the store for: the harness's model
/// credentials, plus `GITHUB_TOKEN` when the vault is its repository credential.
pub func defaultCredentialNames(harness: in String, vaultRepoCredential: in Bool): slice[String] {
  var acc = modelCredentialNames(harness)
  if vaultRepoCredential {
    acc = acc.append(repoCredentialName)
  }
  return acc
}

// ─── The fallback decision ───────────────────────────────────────────────────
/// How a token request ended, classified: `minted`, `not_configured`, `no_installation`,
/// `not_covered` (the installation does not cover a repository), or `failed`.
pub func mayFallBack(kind: in String, requireApp: in Bool): Bool {
  if requireApp {
    return false
  }
  return kind == "not_configured" or kind == "no_installation" or kind == "not_covered"
}

// ─── The grant record ────────────────────────────────────────────────────────
pub record GrantRecord {
  pub sessionId: String
  pub runSeq: Int
  pub tenantId: String
  pub userId: String
  pub harness: String
  pub mode: String
  /// Names only, never values.
  pub credentialNames: slice[String]
  /// `app_token`, `vault` or `none`.
  pub repoSource: String
  /// `owner/repo` of an App token's repositories.
  pub appRepos: slice[String]
  pub appPermissions: String
  pub appTokenExpiresAt: String
  pub installationId: String
}

/// `names` sorted bytewise (insertion sort; the lists are short).
pub func sortedNames(names: in slice[String]): slice[String] {
  var acc: slice[String] = []
  for n in names {
    var placed: slice[String] = []
    var done = false
    for existing in acc {
      if not done and n < existing {
        placed = placed.append(n)
        done = true
      }
      placed = placed.append(existing)
    }
    if not done {
      placed = placed.append(n)
    }
    acc = placed
  }
  return acc
}

func jsonArray(items: in slice[String]): String {
  var acc = ""
  var first = true
  for i in items {
    val item = "\"" + CloudAgents.Streaming.jsonEscape(i) + "\""
    acc = if first { item } else { acc + "," + item }
    first = false
  }
  return "[" + acc + "]"
}

func q(s: in String): String {
  return "\"" + CloudAgents.Streaming.jsonEscape(s) + "\""
}

/// The record in one fixed form: keys in a fixed order, names sorted, no whitespace.
/// This is what is hashed (and what a later attestation binds to). No value, token, key
/// or JWT can appear: the record has no field for one.
pub func canonicalGrantJson(g: in GrantRecord): String {
  return "{\"sessionId\":" + q(g.sessionId) + ",\"runSeq\":" + toString(g.runSeq) + ",\"tenantId\":" + q(g.tenantId) +
    ",\"userId\":" +
    q(g.userId) +
    ",\"harness\":" +
    q(g.harness) +
    ",\"mode\":" +
    q(g.mode) +
    ",\"credentialNames\":" +
    jsonArray(sortedNames(g.credentialNames)) +
    ",\"repoSource\":" +
    q(g.repoSource) +
    ",\"appRepos\":" +
    jsonArray(sortedNames(g.appRepos)) +
    ",\"appPermissions\":" +
    q(g.appPermissions) +
    ",\"appTokenExpiresAt\":" +
    q(g.appTokenExpiresAt) +
    ",\"installationId\":" +
    q(g.installationId) +
    "}"
}

/// SHA-256 (hex) of the canonical form.
pub func grantDigest(g: in GrantRecord): String {
  return CloudAgents.Crypto.sha256Hex(canonicalGrantJson(g))
}
