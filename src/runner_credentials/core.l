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

@externInstance
@externTarget("System.String.ToUpperInvariant")
func upperInvariant(s: in String): String = ()

// ─── Settings ────────────────────────────────────────────────────────────────
/// Whether a switch is on: exactly `1`, nothing else (`true`, `yes`, ` 1` keep it off).
pub func isSwitchOn(value: in String): Bool {
  return value == "1"
}

/// Whether a switch's value looks like a mistake: set to something that is neither empty,
/// `0` (an explicit off) nor exactly `1`. A typo (`true`, `yes`, ` 1`) leaves the switch OFF,
/// which for `CLOUD_AGENTS_REQUIRE_APP_TOKENS` means failing open, so startup warns about it.
pub func switchValueSuspicious(value: in String): Bool {
  return value.length.toInt() > 0 and value != "0" and value != "1"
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
  // A leading '.' is allowed (GitHub's own `.github` repositories), '.' and '..' are not.
  if n == 0 or n > 100 or s == "." or s == ".." {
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

/// Whether two `owner/name` references name the same repository (GitHub compares them without regard to case).
pub func sameRepoRef(a: in String, b: in String): Bool {
  return lowerInvariant(a) == lowerInvariant(b)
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
  return mintRequestJsonWith(names, permissionsJson())
}

/// `mintRequestJson` with an explicit permission object (`permissions` is JSON, one of the fixed
/// sets in this package or in `CloudAgents.HandoffPush`, never text from a request). A hand-off
/// run's token is read-only and the end-of-run push token is write-only for that one step
/// (docs/runner-credentials.md "Hand-off runs").
pub func mintRequestJsonWith(names: in slice[String], permissions: in String): String {
  var acc = ""
  var first = true
  for n in names {
    val item = "\"" + n + "\""
    acc = if first { item } else { acc + "," + item }
    first = false
  }
  return "{\"repositories\":[" + acc + "],\"permissions\":" + permissions + "}"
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
    // OPENAI_API_KEY, and CODEX_API_KEY which entrypoint-codex.sh reads in preference to it.
    // CODEX_AUTH_JSON (a ChatGPT login) is used only by delegation workers, not the harness.
    return ["OPENAI_API_KEY", "CODEX_API_KEY"]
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

/// Names that are GitHub tokens, whatever the pattern below says.
pub func githubCredentialNames(): slice[String] {
  return [
    "GITHUB_TOKEN", "GH_TOKEN", "GITHUB_PERSONAL_ACCESS_TOKEN", "GITHUB_PAT", "GH_PAT", "GH_ENTERPRISE_TOKEN",
    "GITHUB_ENTERPRISE_TOKEN", "COPILOT_GITHUB_TOKEN", "GITHUB_ACCESS_TOKEN"
  ]
}

/// Whether a credential name is a GitHub token under any common name: case-insensitive
/// (`-` and `.` read as `_`), the explicit list above, or a name that mentions GitHub
/// (`GITHUB` anywhere, a `GH_` prefix or a `_GH` suffix) together with a word that makes it
/// a credential (TOKEN, PAT, KEY, SECRET, CREDENTIAL, PASSWORD, AUTH). A secret that holds a
/// GitHub token under a name that says nothing about GitHub cannot be recognised: only a
/// `selected` profile keeps such a secret out of a run.
pub func isGitHubCredentialName(name: in String): Bool {
  val n = upperInvariant(name).replace("-", "_").replace(".", "_")
  for known in githubCredentialNames() {
    if n == known {
      return true
    }
  }
  val mentionsGitHub = n.contains("GITHUB") or n.startsWith("GH_") or n.endsWith("_GH")
  if not mentionsGitHub {
    return false
  }
  for word in ["TOKEN", "PAT", "KEY", "SECRET", "CREDENTIAL", "PASSWORD", "AUTH"] {
    if n.contains(word) {
      return true
    }
  }
  return false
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
///
/// `source` is where the run's MODEL access comes from: "" for the vault (every existing caller), or `org_proxy`
/// (`modelSourceOrgProxy`) for a run that reaches its organisation's key only through the model proxy
/// (docs/org-model-credentials.md 2.4). The `org_proxy` rule comes FIRST and holds in every mode, `legacy` and
/// `all` included: only a name an organisation may store (`CloudAgents.OrgModelCredentials.storableNames`) that is
/// also one of the harness's own model credentials, and never a GitHub name, whatever the mode would allow.
pub func credentialAllowed(
  mode: in String,
  harness: in String,
  name: in String,
  appTokenInUse: in Bool,
  requireApp: in Bool,
  profileGrants: in slice[String],
  source: in String
): Bool {
  if source == modelSourceOrgProxy {
    if isGitHubCredentialName(name) or isReservedCredentialName(name) {
      return false
    }
    return contains(orgProxyStorableNames(), name) and contains(modelCredentialNames(harness), name)
  }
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

/// The names an organisation may store for the model proxy: a copy of `CloudAgents.OrgModelCredentials.storableNames`,
/// which cannot be imported here (it imports this package). A test pins the two lists equal.
pub func orgProxyStorableNames(): slice[String] {
  return ["ANTHROPIC_API_KEY", "GEMINI_API_KEY"]
}

/// The credentials a run is handed, from what the vault returned: `names` and `values`
/// are parallel. An observer gets only its harness's model credentials; every other run
/// is filtered by `credentialAllowed`. Order is preserved. Never logs a value.
/// Names a credential may never take, because the runner (or the shell, the dynamic loader, git,
/// Node or Python) reads them as control input: a credential named like one would be injected into
/// every run's environment and run code or redirect traffic. Enforced when a credential is stored
/// (`handlers/credentials.l`) AND when a run's environment is built (`selectCredentials`), so a row
/// that predates the list is still not injected. GITHUB_TOKEN is deliberately not reserved.
pub func isReservedCredentialName(name: in String): Bool {
  val n = name
  return n == "PROMPT" or n == "REPO_URL" or n == "BRANCH" or n == "HARNESS" or n == "MODEL" or
    n == "NATIVE_SESSION_ID" or n == "SESSION_ID" or n == "EXTRA_REPOS" or
    n == "PATH" or n == "HOME" or n == "USER" or n == "SHELL" or n == "PWD" or n == "IFS" or
    n == "BASH_ENV" or n == "ENV" or n == "CDPATH" or n == "PS4" or n == "PROMPT_COMMAND" or n == "BASH_FUNC" or
    n == "NODE_OPTIONS" or n == "NODE_EXTRA_CA_CERTS" or n == "NODE_PATH" or n == "NODE_TLS_REJECT_UNAUTHORIZED" or
    n == "PYTHONSTARTUP" or n == "PYTHONPATH" or n == "PYTHONHOME" or n == "PYTHONINSPECT" or
    n == "RUBYOPT" or n == "RUBYLIB" or n == "PERL5OPT" or n == "PERL5LIB" or
    n == "LD_PRELOAD" or n == "LD_LIBRARY_PATH" or n == "LD_AUDIT" or n == "LD_DEBUG" or n == "LD_BIND_NOW" or
    n == "GIT_SSH" or n == "GIT_SSH_COMMAND" or n == "GIT_ASKPASS" or n == "SSH_ASKPASS" or n == "GIT_EXEC_PATH" or
    n == "GIT_PROXY_COMMAND" or n == "GIT_TEMPLATE_DIR" or n == "GIT_DIR" or n == "GIT_WORK_TREE" or
    n == "HTTP_PROXY" or n == "HTTPS_PROXY" or n == "ALL_PROXY" or n == "NO_PROXY" or
    n == "SSL_CERT_FILE" or n == "SSL_CERT_DIR" or n == "CURL_CA_BUNDLE" or n == "REQUESTS_CA_BUNDLE" or
    n.startsWith("GIT_CONFIG") or n.startsWith("LD_") or n.startsWith("BASH_FUNC_") or n.startsWith("CLOUD_AGENTS_")
}

pub record CredSelection {
  pub names: slice[String]
  pub values: slice[String]
}

/// Choose the credentials a run is handed (see the notes on `isReservedCredentialName` above for the reserved names).
///
/// `source` is "" for the ordinary vault delivery (a name and a value per credential, as always) or `org_proxy` for
/// a run that uses its organisation's key through the model proxy (docs/org-model-credentials.md 2.4). With
/// `org_proxy` the function returns NAMES ONLY: `names` are the names the organisation has stored, no value is read
/// (`values` is ignored, and the result's `values` is empty), and the kept names are the run's SCOPE, the key names
/// its proxy token may use. Nothing it keeps is put in a container's environment.
pub func selectCredentials(
  observer: in Bool,
  mode: in String,
  harness: in String,
  names: in slice[String],
  values: in slice[String],
  appTokenInUse: in Bool,
  requireApp: in Bool,
  profileGrants: in slice[String],
  source: in String
): CredSelection
  requires: source == modelSourceOrgProxy or names.length == values.length
{
  var keptNames: slice[String] = []
  var keptValues: slice[String] = []
  val namesOnly = source == modelSourceOrgProxy
  var i = 0
  while i < names.length {
    val allowed = if isReservedCredentialName(names[i]) {
      false
    } else if observer and not namesOnly {
      contains(modelCredentialNames(harness), names[i])
    } else {
      credentialAllowed(mode, harness, names[i], appTokenInUse, requireApp, profileGrants, source)
    }
    if allowed {
      keptNames = keptNames.append(names[i])
      if not namesOnly {
        keptValues = keptValues.append(values[i])
      }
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

// ─── Token expiry ────────────────────────────────────────────────────────────
func daysFromCivil(year: in Int, month: in Int, day: in Int): Long {
  val y = if month <= 2 { year - 1 } else { year }
  val era = y / 400
  val yoe = y - era * 400
  val mp = if month > 2 { month - 3 } else { month + 9 }
  val doy = (153 * mp + 2) / 5 + day - 1
  val doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
  return era.toLong() * 146097.toLong() + doe.toLong() - 719468.toLong()
}

func digitsAt(s: in String, pos: in Int, count: in Int): Int {
  var n = 0
  var i = 0
  while i < count {
    val c = s.codeUnitAt(pos + i)
    if c < 48 or c > 57 {
      return -1
    }
    n = n * 10 + (c - 48)
    i = i + 1
  }
  return n
}

/// Epoch seconds of an RFC 3339 UTC timestamp `YYYY-MM-DDTHH:MM:SSZ` (what GitHub returns),
/// or -1 for anything else.
pub func parseRfc3339Utc(text: in String): Long {
  if text.length.toInt() != 20 or text.substring(4, 1) != "-" or text.substring(7, 1) != "-" or text.substring(10, 1) != "T" or
    text.substring(13, 1) != ":" or text.substring(16, 1) != ":" or text.substring(19, 1) != "Z" {
    return -1.toLong()
  }
  val y = digitsAt(text, 0, 4)
  val mo = digitsAt(text, 5, 2)
  val d = digitsAt(text, 8, 2)
  val h = digitsAt(text, 11, 2)
  val mi = digitsAt(text, 14, 2)
  val sec = digitsAt(text, 17, 2)
  if y < 1970 or mo < 1 or mo > 12 or d < 1 or d > 31 or h < 0 or h > 23 or mi < 0 or mi > 59 or sec < 0 or sec > 60 {
    return -1.toLong()
  }
  return daysFromCivil(y, mo, d) * 86400.toLong() + h.toLong() * 3600.toLong() + mi.toLong() * 60.toLong() + sec.toLong()
}

/// The longest an installation token may be valid for from now: GitHub fixes one hour; five
/// minutes of slack for clock differences.
pub val maxTokenLifetimeSeconds: Int = 3900

/// Is `expiresAt` a real expiry for a token minted now: parseable, in the future, and at most
/// `maxTokenLifetimeSeconds` away? Anything else means the response is not a token we can
/// reason about, and the mint is treated as failed.
pub func tokenExpiryAcceptable(expiresAt: in String, nowSeconds: in Long): Bool {
  val t = parseRfc3339Utc(expiresAt)
  if t < 0.toLong() {
    return false
  }
  return t > nowSeconds and t <= nowSeconds + maxTokenLifetimeSeconds.toLong()
}

// ─── Renewal ─────────────────────────────────────────────────────────────────
// A run's App installation token lives about an hour (docs/runner-credentials.md "Renewal").
// The runner's git credential helper asks `POST /api/sessions/{id}/callbacks/github-token`
// for a new one shortly before the old one expires. These are the pure rules of that call.

/// The grant row source of a renewal (one append-only row per token served).
pub val renewalGrantSource = "app_token_renewal"

/// The grant row source of a run whose token cloud-agents minted with an App key it holds.
pub val appTokenSource = "app_token"

/// The grant row source of a run whose token the platform minted (testamur `docs/specs/runner-tokens.md`).
pub val platformTokenSource = "platform_token"

/// Whether a run's base grant says it holds a per-run installation token, whoever minted it.
pub func isAppTokenSource(source: in String): Bool {
  return source == appTokenSource or source == platformTokenSource
}

/// The grant row source of the end-of-run push and draft pull request of a hand-off session
/// (docs/runner-credentials.md "Hand-off runs"): one append-only row per push token minted.
pub val pushGrantSource = "handoff_push"

/// Whether a grant row of source `source` is a run's BASE grant (what the run's container was
/// handed). A `request_secret` row, a renewal row and a push row are records of later, separate
/// credentials of the same run and are never the base: the renewal and secret-request policies
/// and the push decision all read the base, so a later row must not stand in for it.
pub func isBaseGrantSource(source: in String): Bool {
  return source != "request_secret" and source != renewalGrantSource and source != pushGrantSource
}

/// A renewal is served only when the current token has at most this long left. The runner
/// asks 5 minutes before expiry, so there is ample room; a client that asks sooner (a loop,
/// or an agent that found the callback token) is told to wait instead of minting tokens.
pub val renewalWindowSeconds: Int = 900

/// The most renewals one run may ever get. Tokens last an hour and are renewed at about
/// 55 minutes, so 24 covers a run of about a day; a longer run stops renewing and its token
/// then expires (the helper falls back to the stale env token and git reports the 401).
pub val maxRenewalsPerRun: Int = 24

/// The answer to "may this run have a fresh token now?". `status` is the HTTP status a
/// refusal is answered with (0 when allowed); `code` is a stable word the runner can switch
/// on; `retryAfterSeconds` is set only for `too_early`.
pub record RenewalDecision {
  pub allowed: Bool
  pub status: Int
  pub code: String
  pub message: String
  pub retryAfterSeconds: Int
}

func renewalRefused(status: in Int, code: in String, message: in String, retryAfter: in Int): RenewalDecision {
  return RenewalDecision(allowed = false, status = status, code = code, message = message, retryAfterSeconds = retryAfter)
}

/// Decide a renewal from what the run's base grant row says. `baseRepoSource`, `mode`,
/// `harness` and `grantedNames` are that row's (`grantedNames` is what the run was handed,
/// `GITHUB_TOKEN` included when its repository credential was an App token);
/// `currentExpiresAt` is the expiry of the newest token served to the run (the base grant's
/// or the last renewal's); `renewalsSoFar` the renewal rows the run already has.
/// The credential policy is `selectCredentials`, the one every run's credentials pass
/// through: the run must be one that is handed `GITHUB_TOKEN` at all (an observer, or a
/// `selected` profile that does not grant it, is not).
pub func renewalDecision(
  baseRepoSource: in String,
  mode: in String,
  harness: in String,
  grantedNames: in slice[String],
  currentExpiresAt: in String,
  renewalsSoFar: in Int,
  nowSeconds: in Long
): RenewalDecision {
  if not isAppTokenSource(baseRepoSource) {
    return renewalRefused(
      409,
      "not_renewable",
      "this run does not use a GitHub App token (it uses the vault GITHUB_TOKEN, or none), so there is nothing to renew: keep using the GITHUB_TOKEN in the environment",
      0
    )
  }
  val offered: slice[String] = [repoCredentialName]
  val blank: slice[String] = [""]
  val kept = selectCredentials(false, mode, harness, offered, blank, false, false, grantedNames, "")
  if kept.names.length == 0 or not contains(grantedNames, repoCredentialName) {
    return renewalRefused(403, "not_permitted", "this run's credential policy does not grant it a GitHub token", 0)
  }
  if renewalsSoFar >= maxRenewalsPerRun {
    return renewalRefused(
      403,
      "limit_reached",
      "this run has used its " + toString(maxRenewalsPerRun) + " GitHub token renewals; start a new message for a fresh token",
      0
    )
  }
  val expiry = parseRfc3339Utc(currentExpiresAt)
  if expiry >= 0.toLong() {
    val remaining = expiry - nowSeconds
    if remaining > renewalWindowSeconds.toLong() {
      val wait = (remaining - renewalWindowSeconds.toLong()).toInt()
      return renewalRefused(
        429,
        "too_early",
        "the run's current GitHub token is still valid for " + toString(remaining.toInt()) + " seconds; renew within " + toString(renewalWindowSeconds) + " seconds of its expiry",
        wait
      )
    }
  }
  return RenewalDecision(allowed = true, status = 0, code = "ok", message = "", retryAfterSeconds = 0)
}

/// The plan of a renewal: exactly the repositories of the run's base grant (`owner/name`
/// refs), never a wider or different set. Not coverable when a ref is not one GitHub accepts.
pub func planFromRefs(refs: in slice[String]): RepoPlan {
  if refs.length == 0 {
    return notCoverable("the run's grant names no repository")
  }
  var extra = ""
  var i = 1
  while i < refs.length {
    extra = if extra.length == 0 { "https://github.com/" + refs[i] } else { extra + " https://github.com/" + refs[i] }
    i = i + 1
  }
  return planRepos("https://github.com/" + refs[0], extra)
}

/// The body served to the runner: the token, its expiry as RFC 3339 and as epoch seconds
/// (the runner's shell compares the latter). The only place a renewed token is serialised.
pub func renewalResponseJson(token: in String, expiresAt: in String): String {
  return "{\"token\":" + q(token) + ",\"expiresAt\":" + q(expiresAt) + ",\"expiresAtEpoch\":" + toString(parseRfc3339Utc(expiresAt)) + "}"
}

// ─── request_secret ──────────────────────────────────────────────────────────
/// Why a credential the agent asks for through `request_secret` must not be offered or
/// delivered, or "" when it may be (a human still approves it). Two rules:
///  - a GitHub token, under any name, is never delivered this way while App tokens are
///    required or an App token is in use for the run: the repository credential is the App
///    token and nothing else may carry the user's own;
///  - a run under a `selected` profile gets only that profile's grants (`deliveredNames`, what
///    the run was handed), because the user chose that narrow list on purpose. A run with no
///    profile, or an `all` or legacy one, may ask for any non-GitHub credential: the human
///    approval is the control, and `request_secret` is how a default run is granted more.
pub func secretRequestRefusal(
  name: in String, mode: in String, deliveredNames: in slice[String], requireApp: in Bool, appTokenInUse: in Bool
): String {
  if isGitHubCredentialName(name) and (requireApp or appTokenInUse) {
    return "a GitHub credential cannot be delivered through request_secret while GitHub App tokens are required or in use"
  }
  if mode == "profile" and not contains(deliveredNames, name) {
    return "this session's profile does not grant that credential"
  }
  return ""
}

/// The names in a stored JSON array of strings (`["A","B"]`), as `canonicalGrantJson` writes
/// them (credential names carry no quotes or escapes).
pub func namesFromJsonArray(text: in String): slice[String] {
  var names: slice[String] = []
  var start = -1
  var i = 0
  while i < text.length.toInt() {
    if text.substring(i, 1) == "\"" {
      if start < 0 {
        start = i + 1
      } else {
        names = names.append(text.substring(start, i - start))
        start = -1
      }
    }
    i = i + 1
  }
  return names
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
  /// `app_token`, `vault` or `none`; `request_secret` on the row that records a credential
  /// the agent asked for during the run (docs/runner-credentials.md D5).
  pub repoSource: String
  /// `owner/repo` of an App token's repositories.
  pub appRepos: slice[String]
  pub appPermissions: String
  pub appTokenExpiresAt: String
  pub installationId: String
  /// Why a configured or required App did not give this run its token and the vault token
  /// was used instead: `not_configured`, `no_installation` or `repos_not_covered`; "" otherwise.
  pub appFallback: String
  /// Where the run's MODEL access came from: "" for the ordinary credential delivery (every existing row), or
  /// `org_proxy` when the container received only a per-run model proxy token, so `credentialNames` is the
  /// SCOPE of organisation keys that token may use and NOT names delivered to the container
  /// (docs/org-model-credentials.md 2.5). The token's value is in no row.
  pub modelSource: String
}

/// The `modelSource` of a run whose model key reaches it through the model proxy.
pub val modelSourceOrgProxy: String = "org_proxy"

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
    ",\"appFallback\":" +
    q(g.appFallback) +
    // Only when set, so every row written before `model_source` existed digests to the same value.
    (if g.modelSource.length.toInt() > 0 { ",\"modelSource\":" + q(g.modelSource) } else { "" }) +
    "}"
}

/// SHA-256 (hex) of the canonical form.
pub func grantDigest(g: in GrantRecord): String {
  return CloudAgents.Crypto.sha256Hex(canonicalGrantJson(g))
}
