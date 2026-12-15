//! CloudAgents.OrgModelSelection: the pure rules that decide whether a run uses its organisation's stored model
//! key through the model proxy, and what its environment then holds (docs/org-model-credentials.md sections 2.4,
//! 2.10 and 2.11.3, build plan PR 6).
//!
//! A run is an ORG PROXY run when two explicit human acts hold: the organisation stored a key for the harness's
//! provider (`CloudAgents.OrgModelCredentials`), and the hand-off token that owns the session was minted with the
//! opt-in flag (`use_org_model_credentials`, immutable after mint). Such a run is never given the key. It gets a
//! per-run proxy token and the proxy's base URL for its harness, and nothing else that could reach a model.
//!
//! This package holds what is decided without a database, the clock, the environment or HTTP:
//!
//!  - the opt-in rule (`optIn`): the owner is a hand-off token, the token row exists, carries the flag and is
//!    live (not revoked or expired, minter still an owner or admin);
//!  - the harnesses the proxy routes (`harnessSupported`) and the one switch that keeps the genuine Antigravity
//!    route fail-closed until its live check has passed (`antigravityRouteOn`);
//!  - the one decision both admission (the early 409) and the start path ask (`decide`): which refusal code, or
//!    the provider, the base URL and the SCOPE of key names the run's proxy token may use. The keyScope is chosen
//!    through `RunnerCredentials.selectCredentials` with source `org_proxy`, which returns names only;
//!  - the run's environment (`withModelProxy`): the harness's proxy variables REPLACE every model-credential
//!    variable (a key is never present beside them) and the proxy's host joins `NO_PROXY`.
//!
//! Nothing here reads or logs a token, a key or a hash. The refusal codes are short fixed words, and the messages
//! name no value.
@runtime_checked
package CloudAgents.OrgModelSelection

import Std.Core
import CloudAgents.Handoff
import CloudAgents.OrgModelCredentials
import CloudAgents.RunModelTokens
import CloudAgents.RunnerCredentials

// ─── The opt-in rule ─────────────────────────────────────────────────────────
/// What the hand-off token row says, as the store reads it: `found` (a row of that id in the tenant exists), the
/// immutable `flag`, and `state` (`live`, `revoked`, `expired` or `minter_inactive`, the same words
/// `HandoffTokens.stateById` answers).
pub record TokenOptInRow {
  pub found: Bool
  pub flag: Bool
  pub state: String
}

/// The row of a token that does not exist.
pub func noTokenRow(): TokenOptInRow {
  return TokenOptInRow(found = false, flag = false, state = "unknown")
}

/// Whether a run owned by `ownerUserId` is an org-proxy run: the owner is a hand-off token's synthetic user, the token
/// row exists (in the run's own tenant: the store reads it by tenant), carries the opt-in flag, and is live. Anything
/// else is NOT eligible and the run proceeds exactly as it always has (the vault path). This is the single place a
/// later organisation-owned automation identity adds its own opt-in.
pub func optIn(ownerUserId: in String, row: in TokenOptInRow): Bool {
  if not CloudAgents.Handoff.isHandoffUserId(ownerUserId) {
    return false
  }
  if not row.found or not row.flag {
    return false
  }
  return row.state == "live"
}

// ─── Harnesses and the Antigravity gate ──────────────────────────────────────
/// The harnesses the proxy routes in this build: `claude` to the Anthropic route, `gemini` and `antigravity` to the
/// Google route (docs/org-model-credentials.md 2.11.3). Any other harness is refused when the flag is set.
pub func harnessSupported(harness: in String): Bool {
  return harness == "claude" or harness == "gemini" or harness == "antigravity"
}

/// The environment variable of the ONE switch that lets an opted-in `antigravity` run through the proxy. It is OFF
/// unless the variable is exactly `1`. The genuine Antigravity route stays fail-closed until a live check has shown
/// the real `agy` image working through the proxy (docs/org-model-credentials.md 2.11.3 "What a live check in a
/// runner must prove", docs/runner-credentials.md "Turning the Antigravity route on"); an opted-in run of that
/// harness is refused, never given a direct key, while it is off.
pub val antigravitySwitchVar: String = "CLOUD_AGENTS_ORG_PROXY_ANTIGRAVITY"

/// Whether the Antigravity route is on: exactly `1`, nothing else (`true`, `yes`, ` 1` keep it off).
pub func antigravityRouteOn(setting: in String): Bool {
  return CloudAgents.RunnerCredentials.isSwitchOn(setting)
}

/// The variables that carry a proxy's base URL for each provider (the same ones the compose files set on the API).
pub val anthropicUrlVar: String = "CLOUD_AGENTS_MODEL_PROXY_ANTHROPIC_URL"
pub val googleUrlVar: String = "CLOUD_AGENTS_MODEL_PROXY_GOOGLE_URL"

/// Why `url` is not usable as a base URL handed to a harness, or "" when it is: `http://` or `https://`, no whitespace
/// or control character, no userinfo, no query or fragment, at most 200 characters, a host of letters, digits, `.`, `-`
/// and `_` (or a bracketed IPv6 literal), and a port, when there is one, that is a number from 1 to 65535. The words
/// are short and fixed so a startup line can say them (`CloudAgents.OrgProxyStart.modelProxyBanners`). An empty value is
/// "not set". This is a syntax check; it does not prove that anything answers there (#1474).
pub func proxyUrlProblem(url: in String): String {
  val n = url.length.toInt()
  if n == 0 {
    return "not set"
  }
  if n > 200 {
    return "longer than 200 characters"
  }
  if not (url.startsWith("http://") or url.startsWith("https://")) {
    return "not an http:// or https:// URL"
  }
  var i = 0
  while i < n {
    val c = url.codeUnitAt(i)
    if c <= 32 or c == 127 or c == 64 or c == 63 or c == 35 {
      return "holds a space, control character, @, ? or #"
    }
    i = i + 1
  }
  val host = hostOfBaseUrl(url)
  if host.length.toInt() == 0 {
    return "has no host"
  }
  val schemeAt = url.indexOf("://")
  var rest = url.substring(schemeAt + 3, n - schemeAt - 3)
  val slash = rest.indexOf("/")
  if slash >= 0 {
    rest = rest.substring(0, slash)
  }
  // A bracketed IPv6 literal (`hostOfBaseUrl` returns it without the brackets) is not held to the host-name characters.
  if not rest.startsWith("[") {
    if not hostCharsOk(host) {
      return "has a host with characters a host name does not have"
    }
    val colon = rest.indexOf(":")
    if colon >= 0 and not portOk(rest.substring(colon + 1, rest.length.toInt() - colon - 1)) {
      return "has a port that is not a number from 1 to 65535"
    }
  } else {
    // After the closing `]` there is nothing, or `:<port>` with a good port (#1490).
    val close = rest.indexOf("]")
    if close < 0 {
      return "has an IPv6 host with no closing bracket"
    }
    val after = rest.substring(close + 1, rest.length.toInt() - close - 1)
    if after.length.toInt() > 0 {
      if not after.startsWith(":") or not portOk(after.substring(1, after.length.toInt() - 1)) {
        return "has a port that is not a number from 1 to 65535"
      }
    }
  }
  return ""
}

func hostCharsOk(host: in String): Bool {
  var i = 0
  val n = host.length.toInt()
  while i < n {
    val c = host.codeUnitAt(i)
    val ok = (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 46 or c == 45 or c == 95
    if not ok {
      return false
    }
    i = i + 1
  }
  return true
}

func portOk(port: in String): Bool {
  val n = port.length.toInt()
  if n == 0 or n > 5 {
    return false
  }
  var value = 0
  var i = 0
  while i < n {
    val c = port.codeUnitAt(i)
    if c < 48 or c > 57 {
      return false
    }
    value = value * 10 + (c - 48)
    i = i + 1
  }
  return value >= 1 and value <= 65535
}

/// Whether `url` is usable as a base URL handed to a harness (`proxyUrlProblem` is empty). An empty or malformed value
/// reads as "the proxy is not configured".
pub func proxyUrlUsable(url: in String): Bool {
  return proxyUrlProblem(url).length.toInt() == 0
}

// ─── The decision ────────────────────────────────────────────────────────────
pub val codeNoModelCredential: String = "no_model_credential"
pub val codeProxyNotConfigured: String = "model_proxy_not_configured"
pub val codeHarnessUnsupported: String = "model_harness_unsupported"
pub val codeHarnessGated: String = "model_harness_gated"
pub val codeThrottled: String = "throttled"

/// Every refusal code this package can answer, for a test that pins the closed set.
pub func allCodes(): slice[String] {
  return [codeNoModelCredential, codeProxyNotConfigured, codeHarnessUnsupported, codeHarnessGated]
}

/// The outcome of `decide`. `code` is "" when the run may use the proxy; then `provider`, `baseUrl` and `keyScope`
/// are set. Otherwise `code` names the refusal, `message` says it in words (no value, token or hash) and `status`
/// is the HTTP status a refusal at admission carries (409).
pub record Decision {
  pub code: String
  pub message: String
  pub status: Int
  pub provider: String
  pub baseUrl: String
  /// The organisation key names the run's proxy token may use, sorted. NAMES only: never a value.
  pub keyScope: slice[String]
}

func refuse(code: in String, message: in String): Decision {
  return Decision(code = code, message = message, status = 409, provider = "", baseUrl = "", keyScope = [])
}

/// The base URL for `provider` from the two configured URLs.
pub func baseUrlFor(provider: in String, anthropicUrl: in String, googleUrl: in String): String {
  if provider == CloudAgents.RunModelTokens.providerAnthropic {
    return anthropicUrl
  }
  if provider == CloudAgents.RunModelTokens.providerGoogle {
    return googleUrl
  }
  return ""
}

/// The keyScope of key names a run of `harness` may use through the proxy, from the names the organisation has stored:
/// `selectCredentials` with source `org_proxy`, in every mode, so a name that is not the harness's own model
/// credential, a GitHub name and a reserved name are dropped. Names only: no value is read or returned.
pub func scopeOf(harness: in String, storedNames: in slice[String]): slice[String] {
  val none: slice[String] = []
  val kept = CloudAgents.RunnerCredentials.selectCredentials(
    false, "default", harness, storedNames, none, false, false, none, CloudAgents.RunnerCredentials.modelSourceOrgProxy
  )
  return CloudAgents.RunnerCredentials.sortedNames(kept.names)
}

/// Decide an opted-in run. In order, the first failure answers: the harness has no proxy route
/// (`model_harness_unsupported`), the Antigravity route is off (`model_harness_gated`), the proxy's base URL for
/// the harness's provider is empty or unusable (`model_proxy_not_configured`), the organisation stored no key for
/// the harness (`no_model_credential`, also for a key stored for another harness only). Never a direct key: every
/// refusal ends the run or the send, none falls back to anything.
pub func decide(
  harness: in String, storedNames: in slice[String], anthropicUrl: in String, googleUrl: in String, antigravityOn: in Bool
): Decision {
  if not harnessSupported(harness) {
    return refuse(
      codeHarnessUnsupported,
      "this hand-off token may use its organisation's model key, but the " + harness + " harness cannot use it; the supported harnesses are claude, gemini and antigravity"
    )
  }
  if harness == "antigravity" and not antigravityOn {
    return refuse(
      codeHarnessGated,
      "this hand-off token may use its organisation's model key, but that route is not enabled for the antigravity harness on this deployment yet; use the claude harness, or ask the operator"
    )
  }
  val provider = CloudAgents.RunModelTokens.providerForHarness(harness)
  val base = baseUrlFor(provider, anthropicUrl, googleUrl)
  if not proxyUrlUsable(base) {
    return refuse(
      codeProxyNotConfigured,
      "this hand-off token may use its organisation's model key, but the model proxy is not configured on this deployment; ask the operator"
    )
  }
  val keyScope = scopeOf(harness, storedNames)
  if keyScope.length.toInt() == 0 {
    return refuse(
      codeNoModelCredential,
      "this hand-off token may use its organisation's model key, but the organisation has stored no " +
        CloudAgents.RunModelTokens.keyNameForProvider(provider) + " for the " + harness +
        " harness; ask an organisation owner or admin to store one"
    )
  }
  return Decision(code = "", message = "", status = 200, provider = provider, baseUrl = base, keyScope = keyScope)
}

// ─── The run's environment ───────────────────────────────────────────────────
/// Every environment variable that carries a model credential or points a harness at a model endpoint. An org-proxy
/// run's environment holds none of these except the proxy's own variables (`withModelProxy` removes the rest), so a
/// key supplied by any earlier step (a vault read, a legacy delivery, a profile) cannot sit beside the proxy token.
pub func modelEnvNames(): slice[String] {
  return [
    "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "CLAUDE_CODE_OAUTH_TOKEN",
    "CLAUDE_CREDENTIALS_JSON", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "GEMINI_API_KEY", "GOOGLE_API_KEY",
    "ANTIGRAVITY_API_KEY", "GOOGLE_GEMINI_BASE_URL"
  ]
}

/// The proxy variables a harness is given: `claude` the base URL, the token as the bearer credential and the switch
/// that turns off the CLI's direct side traffic (never `ANTHROPIC_API_KEY`); `gemini` and `antigravity` the Google
/// base URL and the token as `GEMINI_API_KEY` (never `GOOGLE_API_KEY` or `ANTIGRAVITY_API_KEY`).
pub func proxyEnvs(harness: in String, baseUrl: in String, token: in String): slice[String] {
  if harness == "claude" {
    return [
      "ANTHROPIC_BASE_URL=" + baseUrl, "ANTHROPIC_AUTH_TOKEN=" + token, "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1"
    ]
  }
  return ["GOOGLE_GEMINI_BASE_URL=" + baseUrl, "GEMINI_API_KEY=" + token]
}

func envName(entry: in String): String {
  val eq = entry.indexOf("=")
  if eq < 0 {
    return entry
  }
  return entry.substring(0, eq)
}

func listed(names: in slice[String], name: in String): Bool {
  for n in names {
    if n == name {
      return true
    }
  }
  return false
}

/// The host of a base URL (`http://model-proxy:8081` is `model-proxy`), "" when there is none.
pub func hostOfBaseUrl(url: in String): String {
  var rest = url
  val schemeAt = rest.indexOf("://")
  if schemeAt >= 0 {
    rest = rest.substring(schemeAt + 3, rest.length.toInt() - schemeAt - 3)
  }
  val slash = rest.indexOf("/")
  if slash >= 0 {
    rest = rest.substring(0, slash)
  }
  if rest.startsWith("[") {
    val close = rest.indexOf("]")
    if close > 0 {
      return rest.substring(1, close - 1)
    }
    return ""
  }
  val colon = rest.indexOf(":")
  if colon >= 0 {
    rest = rest.substring(0, colon)
  }
  return rest
}

func hasHost(list: in String, host: in String): Bool {
  var start = 0
  var i = 0
  val n = list.length.toInt()
  while i <= n {
    if i == n or list.substring(i, 1) == "," {
      if list.substring(start, i - start).trim() == host {
        return true
      }
      start = i + 1
    }
    i = i + 1
  }
  return false
}

/// `NO_PROXY` and `no_proxy` entries extended with `host` (the model proxy is reached directly over the internal
/// network, never through the egress proxy, which would refuse a private destination). Other entries are untouched;
/// a list that already names the host is unchanged; with no such entry (a policy that sets no egress proxy) the
/// list is unchanged, because nothing is proxied.
pub func withNoProxyHost(envs: in slice[String], host: in String): slice[String] {
  if host.length.toInt() == 0 {
    return envs
  }
  var acc: slice[String] = []
  for e in envs {
    val name = envName(e)
    if name == "NO_PROXY" or name == "no_proxy" {
      val value = e.substring(name.length.toInt() + 1, e.length.toInt() - name.length.toInt() - 1)
      if hasHost(value, host) {
        acc = acc.append(e)
      } else if value.length.toInt() == 0 {
        acc = acc.append(name + "=" + host)
      } else {
        acc = acc.append(name + "=" + value + "," + host)
      }
    } else {
      acc = acc.append(e)
    }
  }
  return acc
}

/// The run's environment for an org-proxy run: `envs` with every model-credential and model-endpoint variable
/// REMOVED (`modelEnvNames`), then the harness's proxy variables appended (they replace, never duplicate), and the
/// proxy's host added to `NO_PROXY`. Apply it AFTER the credential variables and the network policy's proxy
/// variables are in `envs`, so nothing a vault or a policy supplied earlier survives or wins.
pub func withModelProxy(envs: in slice[String], harness: in String, baseUrl: in String, token: in String): slice[String] {
  val strip = modelEnvNames()
  var kept: slice[String] = []
  for e in envs {
    if not listed(strip, envName(e)) {
      kept = kept.append(e)
    }
  }
  val noProxy = withNoProxyHost(kept, hostOfBaseUrl(baseUrl))
  var acc = noProxy
  for p in proxyEnvs(harness, baseUrl, token) {
    acc = acc.append(p)
  }
  return acc
}

/// The names a grant row records for an org-proxy run: the names of the credentials really delivered (the
/// repository credential, the callback token) and the proxy token's SCOPE. The keyScope names were NOT delivered to the
/// container (it received only the proxy token); the row's `modelSource` says so (docs/org-model-credentials.md 2.5).
pub func grantNames(delivered: in slice[String], keyScope: in slice[String]): slice[String] {
  var acc: slice[String] = []
  for n in delivered {
    if not listed(modelEnvNames(), n) {
      acc = acc.append(n)
    }
  }
  for s in keyScope {
    if not listed(acc, s) {
      acc = acc.append(s)
    }
  }
  return CloudAgents.RunnerCredentials.sortedNames(acc)
}

/// How `createRunnerContainer` fetches the vault credentials of a run (#1473, #1492). `fetchProfileWithoutModel`: an
/// org-proxy run in profile or all mode (the profile's credentials, never the vault's model keys). `fetchProfile`: the
/// profile's credentials as usual (an observer, or any profile or all mode run that is not an org-proxy run).
/// `fetchByNameWithoutModel`: an org-proxy run in `default` mode (at most the repository credential). `fetchByName`:
/// the ordinary default-mode run (its harness's model credentials and the repository credential).
pub val fetchProfileWithoutModel: String = "profile_without_model"
pub val fetchProfile: String = "profile"
pub val fetchByNameWithoutModel: String = "by_name_without_model"
pub val fetchByName: String = "by_name"

/// Which vault fetch a run makes. An observer is never an org-proxy run (the start path plans none for it), so
/// `orgProxyApplies` is false for it already; this still keeps an observer on the plain profile fetch if it were
/// ever true, so the choice does not depend on the order of the checks.
pub func vaultFetchChoice(orgProxyApplies: in Bool, credMode: in String, isObserver: in Bool): String {
  if isObserver {
    return fetchProfile
  }
  if orgProxyApplies {
    if credMode != "default" {
      return fetchProfileWithoutModel
    }
    return fetchByNameWithoutModel
  }
  if credMode != "default" {
    return fetchProfile
  }
  return fetchByName
}

/// The vault credential names an org-proxy run asks the store for in `default` mode: at most the repository credential
/// (when the vault is its repository credential). Never a model key: the run's model access is the proxy token alone.
pub func vaultNamesWithoutModel(vaultRepoCredential: in Bool): slice[String] {
  var acc: slice[String] = []
  if vaultRepoCredential {
    acc = acc.append(CloudAgents.RunnerCredentials.repoCredentialName)
  }
  return acc
}
