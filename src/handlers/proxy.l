//! Server-side provider proxies (ADR-006's end state): GitHub listings and
//! model discovery performed with credential-vault keys, so the browser needs
//! no locally-held provider keys for these UI features.
//!
//! Every handler scopes its vault lookups by CloudAgents.Auth.currentUserId()
//! (stamped by the middleware) and returns a complete JSON body as a String —
//! a pure passthrough of the provider's own response (the frontend already
//! parses GitHub's/each provider's raw shapes), mapped to a Response by
//! main.l's jsonStringResp. Missing vault keys are a 404, which the frontend
//! treats as "fall back to direct browser calls"; upstream failures are
//! logged server-side and surface as a generic 500 (never raw transport text
//! — the #422 precedent in oauth.l).
//!
//! Network calls go through CloudAgents.GitHubApi.httpGetWithHeaders, whose
//! UTF-8 reader is safe for passthrough bodies (repo descriptions, model
//! display names) — NOT httpGetWithBearer, whose byte-per-char reader mangles
//! non-ASCII by design.
package CloudAgents.Proxy

import Std.Core
import Web
import CloudAgents.Auth
import CloudAgents.GitHubApi
import CloudAgents.Harnesses
import CloudAgents.OAuth
import CloudAgents.Repository
import CloudAgents.Scope
import CloudAgents.SessionStore
import extern System.Environment as Env
import extern System.String as DotNetString

/// User-Agent for proxied calls — api.github.com rejects requests without one.
val proxyUserAgent = "cloud-agents"

val maxOwnerRepoLen = 100

val maxProxyBranchLen = 255

// ─── Pure validators (unit-tested in tests/proxy_tests.l) ────────────────────
func isAsciiLetter(c: in String): Bool {
  return (c >= "A" and c <= "Z") or (c >= "a" and c <= "z")
}

func isAsciiDigit(c: in String): Bool {
  return c >= "0" and c <= "9"
}

// Same digit-mapping shape as main.l's / repository.l's digitValue.
func digitValue(c: in String): Int {
  if c == "0" {
    return 0
  }
  if c == "1" {
    return 1
  }
  if c == "2" {
    return 2
  }
  if c == "3" {
    return 3
  }
  if c == "4" {
    return 4
  }
  if c == "5" {
    return 5
  }
  if c == "6" {
    return 6
  }
  if c == "7" {
    return 7
  }
  if c == "8" {
    return 8
  }
  if c == "9" {
    return 9
  }
  return -1
}

/// A proxy page number: digits only, 1..10 (the direct browser path also
/// stops at 5 pages of 100; 10 leaves headroom without letting a caller
/// drive unbounded outbound requests).
pub func isValidProxyPage(page: in String): Bool {
  if page.length == 0 or page.length > 2 {
    return false
  }
  var n = 0
  var i = 0
  while i < page.length {
    val d = digitValue(page.substring(i, 1))
    if d < 0 {
      return false
    }
    n = n * 10 + d
    i = i + 1
  }
  return n >= 1 and n <= 10
}

/// A GitHub owner or repository name as this proxy will place it in a URL
/// path: 1..100 chars of [A-Za-z0-9_.-], no leading '-' or '.'. (GitHub's own
/// rules are stricter still; anything this rejects could not name a real
/// repo, and the charset keeps the assembled URL unambiguous.)
pub func isValidOwnerOrRepo(s: in String): Bool {
  if s.length == 0 or s.length > maxOwnerRepoLen {
    return false
  }
  if s.startsWith("-") or s.startsWith(".") {
    return false
  }
  var i = 0
  while i < s.length {
    val c = s.substring(i, 1)
    if not (isAsciiLetter(c) or isAsciiDigit(c) or c == "_" or c == "." or c == "-") {
      return false
    }
    i = i + 1
  }
  return true
}

/// A branch name as this proxy will place it in a GitHub URL (query value or
/// path segment): the owner/repo charset plus '/', no leading '-' or '.', and
/// no "..". Charset-only, so '#', '?', '%', spaces, quotes and backslashes
/// are all rejected — mirroring the spirit of sessions.l's isSafeBranchName
/// but strict enough for URL assembly without encoding.
pub func isValidProxyBranch(branch: in String): Bool {
  if branch.length == 0 or branch.length > maxProxyBranchLen {
    return false
  }
  if branch.startsWith("-") or branch.startsWith(".") {
    return false
  }
  if branch.contains("..") {
    return false
  }
  var i = 0
  while i < branch.length {
    val c = branch.substring(i, 1)
    if not (isAsciiLetter(c) or isAsciiDigit(c) or c == "_" or c == "." or c == "/" or c == "-") {
      return false
    }
    i = i + 1
  }
  return true
}

/// The harnesses the models proxy knows provider mappings for.
pub func isKnownProxyHarness(harness: in String): Bool {
  return CloudAgents.Harnesses.isSupportedHarness(harness)
}

// ─── Vault lookups ────────────────────────────────────────────────────────────
/// The caller's GITHUB_TOKEN from the vault, or the 404 the frontend treats
/// as "use the direct path". A vault/crypto failure is a 500 with the detail
/// logged server-side only (#422).
/// Delegates to CloudAgents.OAuth.ensureFreshGitHubToken, which transparently
/// refreshes an expired access token (for tenants whose GitHub OAuth App
/// issues expiring tokens) before returning it — same absent-vault-is-404
/// behaviour as a direct vault read for tenants with no expiring-token
/// metadata (the common case).
func vaultGitHubToken(): Result[String, Web.ApiError] {
  return CloudAgents.OAuth.ensureFreshGitHubToken(CloudAgents.Auth.currentUserId())
}

/// A named vault credential for the models proxy, where absence (and any
/// read/decrypt failure, logged) just means "skip this provider".
func vaultKeyOrNone(name: in String): Option[String] {
  match CloudAgents.Repository.decryptedCredentialValue(CloudAgents.Auth.requestUserScope(), name) {
    case Ok(Some(v)) -> return Some(value = v)
    case Ok(None) -> return None
    case Err(e) -> {
      println(
        "WARNING: reading " + name + " from the credential vault failed: " +
          CloudAgents.Repository.credentialErrorMessage(e)
      )
      return None
    }
  }
}

// ─── The GitHub proxy's whole outbound surface ────────────────────────────────
// The proxy is NOT an open proxy: it can reach exactly these four GitHub REST reads,
// every one a GET on the fixed host `api.github.com`, and nothing else.
//
//   GET /user/repos?per_page=100&sort=pushed&direction=desc&page=<1..10>
//   GET /repos/<owner>/<repo>
//   GET /repos/<owner>/<repo>/pulls?state=open&per_page=20&head=<owner>:<branch>
//   GET /repos/<owner>/<repo>/commits/<branch>/check-runs?per_page=50
//
// Each URL is assembled here from validated parts by a pure builder, and
// `isAllowedGitHubUrl` re-checks the finished string against that allowlist before
// anything is sent (a second layer: a builder bug cannot widen the surface). The
// request carries only a fixed `Authorization` (the caller's vault token),
// `Accept` and `User-Agent`: no header, path, query or body comes from the caller
// beyond the validated owner, repo, branch and page. Redirects are not followed (the
// bearer is never replayed to another host), the response must be 2xx, is read to at
// most 1 MiB and the whole request times out after 15 seconds.
val githubApiBase = "https://api.github.com/"

/// Whether `c` (one character) may appear in an allowlisted GitHub URL.
func isUrlChar(c: in String): Bool {
  return isAsciiLetter(c) or isAsciiDigit(c) or c == "/" or c == "_" or c == "." or c == "-" or c == "?" or c == "&" or c == "=" or c == ":"
}

/// Whether `url` is EXACTLY one of the four shapes above on api.github.com: the exact
/// base; only the characters those URLs use (no `@`, backslash, `%`, `#`, spaces or
/// control characters); no `..` and no `//` after the scheme; and then a structural
/// match, with owner, repo, branch and page each passing their own validator (the pull
/// request's `head` must name the same owner as the path). Anything else, including
/// every other path under `repos/`, is refused.
pub func isAllowedGitHubUrl(url: in String): Bool {
  if not url.startsWith(githubApiBase) {
    return false
  }
  val rest = url.substring(githubApiBase.length, url.length - githubApiBase.length)
  if rest.length == 0 or rest.length > 700 {
    return false
  }
  if rest.contains("..") or rest.contains("//") {
    return false
  }
  var i = 0
  while i < rest.length {
    if not isUrlChar(rest.substring(i, 1)) {
      return false
    }
    i = i + 1
  }
  val reposPrefix = "user/repos?per_page=100&sort=pushed&direction=desc&page="
  if rest.startsWith(reposPrefix) {
    return isValidProxyPage(rest.substring(reposPrefix.length, rest.length - reposPrefix.length))
  }
  if not rest.startsWith("repos/") {
    return false
  }
  val afterRepos = rest.substring(6, rest.length - 6)
  val ownerEnd = afterRepos.indexOf("/")
  if ownerEnd <= 0 {
    return false
  }
  val owner = afterRepos.substring(0, ownerEnd)
  if not isValidOwnerOrRepo(owner) {
    return false
  }
  val afterOwner = afterRepos.substring(ownerEnd + 1, afterRepos.length - ownerEnd - 1)
  val repoEnd = afterOwner.indexOf("/")
  if repoEnd < 0 {
    // repos/<owner>/<repo>
    return isValidOwnerOrRepo(afterOwner)
  }
  val repo = afterOwner.substring(0, repoEnd)
  if not isValidOwnerOrRepo(repo) {
    return false
  }
  val tail = afterOwner.substring(repoEnd + 1, afterOwner.length - repoEnd - 1)
  val pullsPrefix = "pulls?state=open&per_page=20&head=" + owner + ":"
  if tail.startsWith(pullsPrefix) {
    return isValidProxyBranch(tail.substring(pullsPrefix.length, tail.length - pullsPrefix.length))
  }
  val checksSuffix = "/check-runs?per_page=50"
  if tail.startsWith("commits/") and tail.endsWith(checksSuffix) {
    val branchLen = tail.length - 8 - checksSuffix.length
    if branchLen <= 0 {
      return false
    }
    return isValidProxyBranch(tail.substring(8, branchLen))
  }
  return false
}

/// The URL of one page of the token's repositories, or why the page is refused.
pub func reposPageUrl(page: in String): Result[String, String] {
  if not isValidProxyPage(page) {
    return Err(error = "page must be a whole number from 1 to 10")
  }
  val url = githubApiBase + "user/repos?per_page=100&sort=pushed&direction=desc&page=" + page
  if not isAllowedGitHubUrl(url) {
    return Err(error = "refused")
  }
  return Ok(value = url)
}

/// The URL of one repository.
pub func repoUrl(owner: in String, repo: in String): Result[String, String] {
  if not isValidOwnerOrRepo(owner) or not isValidOwnerOrRepo(repo) {
    return Err(error = "owner and repo must be valid GitHub names")
  }
  val url = githubApiBase + "repos/" + owner + "/" + repo
  if not isAllowedGitHubUrl(url) {
    return Err(error = "refused")
  }
  return Ok(value = url)
}

/// The URL of the open pull requests whose head is `owner:branch`.
pub func pullsUrl(owner: in String, repo: in String, branch: in String): Result[String, String] {
  if not isValidOwnerOrRepo(owner) or not isValidOwnerOrRepo(repo) {
    return Err(error = "owner and repo must be valid GitHub names")
  }
  if not isValidProxyBranch(branch) {
    return Err(error = "branch is not a valid git branch name")
  }
  val url = githubApiBase + "repos/" + owner + "/" + repo + "/pulls?state=open&per_page=20&head=" + owner + ":" + branch
  if not isAllowedGitHubUrl(url) {
    return Err(error = "refused")
  }
  return Ok(value = url)
}

/// The URL of the check runs for the tip of `branch` (GitHub accepts a branch as the ref).
pub func checksUrl(owner: in String, repo: in String, branch: in String): Result[String, String] {
  if not isValidOwnerOrRepo(owner) or not isValidOwnerOrRepo(repo) {
    return Err(error = "owner and repo must be valid GitHub names")
  }
  if not isValidProxyBranch(branch) {
    return Err(error = "branch is not a valid git branch name")
  }
  val url = githubApiBase + "repos/" + owner + "/" + repo + "/commits/" + branch + "/check-runs?per_page=50"
  if not isAllowedGitHubUrl(url) {
    return Err(error = "refused")
  }
  return Ok(value = url)
}

func badRequestOf(message: in String): Web.ApiError {
  return Web.badRequest(message)
}

// ─── GitHub proxy endpoints ───────────────────────────────────────────────────
/// GET `url` from GitHub with the vault bearer, passing the body through.
/// Upstream detail is logged, never surfaced (#422).
func githubGet(url: in String, token: in String): Result[String, Web.ApiError] {
  // Defence in depth: only an allowlisted GitHub URL is ever requested.
  if not isAllowedGitHubUrl(url) {
    println("WARNING: GitHub proxy refused a URL outside its allowlist")
    return Err(Web.badRequest("refused"))
  }
  match CloudAgents.GitHubApi.httpGetGitHubApi(url, token, proxyUserAgent) {
    case Ok(body) -> return Ok(value = body)
    case Err(e) -> {
      println("WARNING: GitHub proxy request failed: " + e)
      // A confirmed 401/403 means GitHub itself rejected the vaulted token
      // (revoked, or expired with no usable refresh token) — surface that
      // plainly instead of the generic message, so it's obvious the fix is
      // reconnecting GitHub rather than a server bug.
      if CloudAgents.OAuth.isConfirmedAuthRejection(e) {
        return Err(Web.unauthorized(CloudAgents.OAuth.reconnectGitHubMessage()))
      }
      return Err(Web.internalError("GitHub request failed"))
    }
  }
}

/// GET /api/github/repos/{page}: one page (100 repos, most recently pushed
/// first) of the vault token's accessible repositories — GitHub's raw JSON.
pub func githubReposHandler(page: in String): Result[String, Web.ApiError] {
  val url = match reposPageUrl(page) {
    case Ok(u) -> u
    case Err(m) -> return Err(badRequestOf(m))
  }
  val token = vaultGitHubToken()?
  return githubGet(url, token)
}

/// GET /api/github/repos/{owner}/{repo}: a single repository, raw JSON.
pub func githubRepoHandler(owner: in String, repo: in String): Result[String, Web.ApiError] {
  val url = match repoUrl(owner, repo) {
    case Ok(u) -> u
    case Err(m) -> return Err(badRequestOf(m))
  }
  val token = vaultGitHubToken()?
  return githubGet(url, token)
}

/// GET /api/github/pulls/{owner}/{repo}/{branch} or `.../{repo}?branch=`: open PRs
/// whose head is owner:branch, raw JSON. The query form carries branches with a '/'
/// (the router's path segment cannot). The validated branch charset contains no '&',
/// '=', '#' or '%', so it embeds without encoding.
pub func githubPullsHandler(owner: in String, repo: in String, branch: in String): Result[String, Web.ApiError] {
  val url = match pullsUrl(owner, repo, branch) {
    case Ok(u) -> u
    case Err(m) -> return Err(badRequestOf(m))
  }
  val token = vaultGitHubToken()?
  return githubGet(url, token)
}

/// GET /api/github/checks/{owner}/{repo}/{branch} or `.../{repo}?ref=`: check runs
/// for the tip of a branch, raw JSON, one upstream call. The branch lands in the URL
/// *path*; isValidProxyBranch's charset already rejects '#', '?', '%', spaces and
/// backslashes, so it embeds without encoding.
pub func githubChecksHandler(owner: in String, repo: in String, branch: in String): Result[String, Web.ApiError] {
  val url = match checksUrl(owner, repo, branch) {
    case Ok(u) -> u
    case Err(m) -> return Err(badRequestOf(m))
  }
  val token = vaultGitHubToken()?
  return githubGet(url, token)
}

// ─── Model-discovery proxy ────────────────────────────────────────────────────
/// The providers whose model listings apply to a harness — must stay in sync
/// with the frontend's lib/harnesses.ts provider mapping.
pub func providersForHarness(harness: in String): slice[String] {
  if harness == "claude" {
    return ["anthropic"]
  }
  if harness == "codex" {
    return ["openai"]
  }
  if harness == "gemini" or harness == "antigravity" {
    return ["google"]
  }
  if harness == "opencode" {
    return ["anthropic", "openai", "google", "opencode"]
  }
  return ["anthropic", "openai", "google"]
}

/// The vault key for a provider (GOOGLE_API_KEY and ANTIGRAVITY_API_KEY are
/// accepted as fallback aliases for google's canonical GEMINI_API_KEY).
pub func keyForProvider(provider: in String): Option[String] {
  if provider == "anthropic" {
    return vaultKeyOrNone("ANTHROPIC_API_KEY")
  }
  if provider == "openai" {
    return vaultKeyOrNone("OPENAI_API_KEY")
  }
  if provider == "google" {
    match vaultKeyOrNone("GEMINI_API_KEY") {
      case Some(v) -> return Some(value = v)
      case None -> {
        match vaultKeyOrNone("GOOGLE_API_KEY") {
          case Some(v) -> return Some(value = v)
          case None -> return vaultKeyOrNone("ANTIGRAVITY_API_KEY")
        }
      }
    }
  }
  if provider == "opencode" {
    match vaultKeyOrNone("OPENCODE_ZEN_API_KEY") {
      case Some(v) -> return Some(value = v)
      case None -> return vaultKeyOrNone("OPENCODE_API_KEY")
    }
  }
  return None
}

/// A provider's listing body for a user: the still-fresh server-cached copy if
/// present, otherwise a live upstream fetch which is then cached (#446). Cache
/// read/write failures are non-fatal (logged) and simply fall back to a live
/// fetch, so a broken cache never breaks discovery.
func cachedOrFetchedModelsBody(userId: in String, provider: in String, key: in String): Result[String, String] {
  match CloudAgents.Repository.cachedModelListing(CloudAgents.Scope.userScope(userId), provider) {
    case Ok(Some(body)) -> return Ok(value = body)
    case Ok(None) -> ()
    case Err(_) -> println("WARNING: model-listing cache read failed for " + provider)
  }
  match providerModelsBody(provider, key) {
    case Ok(body) -> {
      match CloudAgents.Repository.cacheModelListing(CloudAgents.Scope.userScope(userId), provider, body) {
        case Ok(_) -> ()
        case Err(_) -> println("WARNING: model-listing cache write failed for " + provider)
      }
      return Ok(value = body)
    }
    case Err(e) -> return Err(error = e)
  }
}

/// One provider's models listing, raw. Keys travel in headers, never URLs
/// (URLs end up in proxy logs).
func providerModelsBody(provider: in String, key: in String): Result[String, String] {
  if provider == "anthropic" {
    val names: slice[String] = ["x-api-key", "anthropic-version"]
    val values: slice[String] = [key, "2023-06-01"]
    return CloudAgents.GitHubApi.httpGetWithHeaders(
      "https://api.anthropic.com/v1/models?limit=100",
      names,
      values,
      proxyUserAgent
    )
  }
  if provider == "openai" {
    val names: slice[String] = ["Authorization"]
    val values: slice[String] = ["Bearer " + key]
    return CloudAgents.GitHubApi.httpGetWithHeaders("https://api.openai.com/v1/models", names, values, proxyUserAgent)
  }
  if provider == "opencode" {
    val names: slice[String] = ["Authorization"]
    val values: slice[String] = ["Bearer " + key]
    return CloudAgents.GitHubApi.httpGetWithHeaders("https://opencode.ai/zen/v1/models", names, values, proxyUserAgent)
  }
  val names: slice[String] = ["x-goog-api-key"]
  val values: slice[String] = [key]
  return CloudAgents.GitHubApi.httpGetWithHeaders(
    "https://generativelanguage.googleapis.com/v1beta/models?pageSize=200",
    names,
    values,
    proxyUserAgent
  )
}

/// GET /api/models/{harness}: call each mapped provider's models API with its
/// vault key and return {"providers":[{"provider":"...","body":"<raw JSON,
/// escaped>"}...]}. The frontend JSON-parses each body with its existing
/// filter functions, so this stays parsing-free. Providers without a vault
/// key — or whose upstream call fails (logged) — are skipped, not fatal; only
/// zero usable providers is the 404 the frontend falls back on.
pub func modelsHandler(harness: in String): Result[String, Web.ApiError] {
  if not isKnownProxyHarness(harness) {
    return Err(Web.badRequest("harness must be one of: " + CloudAgents.Harnesses.harnessIdsText()))
  }
  // Providers are queried SEQUENTIALLY by design (#446): making this
  // concurrent would require async funcs, and an async func anywhere in this
  // package makes the whole package uninvokable from @test_module suites
  // (docs/lyric/gotchas.md) — the validators and no-credential paths below
  // are only testable because the package stays sync. A per-(user,provider)
  // server-side cache (cachedOrFetchedModelsBody, 1h TTL) now amortises the
  // fetch cost to at most once per window, so the sequential worst case (3
  // providers x the 15s HTTP timeout on a dark network) is only paid on a cold
  // cache; the frontend also caches for an hour, so the latency trade is taken
  // knowingly.
  val userId = CloudAgents.Auth.currentUserId()
  var entries = ""
  var count = 0
  for p in providersForHarness(harness) {
    match keyForProvider(p) {
      case None -> ()
      case Some(key) -> {
        match cachedOrFetchedModelsBody(userId, p, key) {
          case Ok(body) -> {
            if count > 0 {
              entries = entries + ","
            }
            entries = entries + "{\"provider\":\"" + p + "\",\"body\":\"" + CloudAgents.SessionStore.jsonEscapeField(body) + "\"}"
            count = count + 1
          }
          case Err(e) -> {
            println("WARNING: " + p + " models request failed: " + e)
          }
        }
      }
    }
  }
  if count == 0 {
    return Err(Web.notFound("no provider API keys in the credential vault"))
  }
  return Ok(value = "{\"providers\":[" + entries + "]}")
}

// ─── Harness availability (#523) ─────────────────────────────────────────────
//
// Every deployment path now builds all five runner images unconditionally
// (deploy/docker-compose.yml's install-docker.sh always has, and
// docker-compose.coolify.yml's codex-base/opencode-base/gemini-base/antigravity-base
// are no longer gated behind Compose `profiles:` either — see that file's own
// comments for why they used to be and why that's no longer necessary).
// CLOUD_AGENTS_ENABLED_HARNESSES stays unset by default on both, so
// isHarnessEnabled's fail-open behavior below reports every harness
// available with no per-deployment configuration needed. The env var still
// exists as a real, deliberate narrowing knob: an operator who wants to
// disable a harness on their own deployment can still set it. Picking a
// harness whose image genuinely isn't built fails at container-creation
// time with a raw Docker "no such image" error (CloudAgents.Harnesses
// imageForHarness) — this endpoint exists so the frontend picker can show
// only what will actually work instead of only failing on submit.
func envOr(name: in String): String {
  var v = Env.GetEnvironmentVariable(name)
  if DotNetString.IsNullOrEmpty(v) {
    return ""
  }
  return v
}

/// True if `needle` appears as a trimmed, comma-separated entry of `csv`.
/// Same split-trim-compare algorithm as CloudAgents.Auth.parseWhitelist,
/// inlined here rather than shared cross-package since that helper's
/// supporting StringArray accessors aren't `pub`.
func csvContains(csv: in String, needle: in String): Bool {
  var current = ""
  var i = 0
  while i < csv.length {
    val c = csv.substring(i, 1)
    if c == "," {
      if current.trim() == needle {
        return true
      }
      current = ""
    } else {
      current = current + c
    }
    i = i + 1
  }
  return current.trim() == needle
}

/// CLOUD_AGENTS_ENABLED_HARNESSES, unset/blank on any deployment that
/// doesn't gate its runner images (e.g. the standalone-VM RUNBOOK path,
/// whose install-docker.sh builds all four unconditionally).
func enabledHarnessesCsv(): String {
  return envOr("CLOUD_AGENTS_ENABLED_HARNESSES")
}

/// Whether `harness` is enabled on this deployment. Unset/blank config means
/// "no restriction known" and reports every harness enabled — fail OPEN, so
/// an operator who hasn't set the var (every deployment before this existed)
/// sees no change in behavior; a request only gets a "not available" signal
/// when CLOUD_AGENTS_ENABLED_HARNESSES is actually configured and excludes it.
pub func isHarnessEnabled(harness: in String): Bool {
  val csv = enabledHarnessesCsv()
  if csv.trim().length == 0 {
    return true
  }
  return csvContains(csv, harness)
}

/// GET /api/harnesses: `{"enabled":["claude","codex",...]}` — which of the
/// known harnesses (CloudAgents.Harnesses) have a runner image on this deployment, per
/// CLOUD_AGENTS_ENABLED_HARNESSES. Always succeeds (no vault/network access),
/// unlike the other proxy handlers above.
pub func harnessesHandler(): String {
  val all = CloudAgents.Harnesses.harnessIds()
  var entries = ""
  var count = 0
  for h in all {
    if isHarnessEnabled(h) {
      if count > 0 {
        entries = entries + ","
      }
      entries = entries + "\"" + h + "\""
      count = count + 1
    }
  }
  return "{\"enabled\":[" + entries + "]}"
}

@generate(Json)
pub record ValidateKeyRequest {
  pub provider: String
  pub key: String
}

/// POST /api/models/validate: call the live models API of a given provider
/// with an explicit key, returning the raw response body. Since this executes
/// server-side, it is exempt from the client browser's CORS restrictions.
///
/// Deliberately deviates from this file's header convention of surfacing
/// upstream failures as a generic 500: `key` here is user-supplied per-request
/// (the user is actively validating it), not a server-vaulted credential, so
/// an upstream failure is more often "your key is bad" than "our server/vault
/// is broken" — hence the 400 on `providerModelsBody`'s `Err` branch below.
pub func validateKeyHandler(provider: in String, key: in String): Result[String, Web.ApiError] {
  if provider != "anthropic" and provider != "openai" and provider != "google" and provider != "opencode" {
    return Err(Web.badRequest("Unknown provider: " + provider))
  }
  match providerModelsBody(provider, key) {
    case Ok(body) -> return Ok(value = body)
    case Err(e) -> {
      println("WARNING: " + provider + " models API request failed during validation: " + e)
      return Err(Web.badRequest(provider + " models API request failed"))
    }
  }
}
