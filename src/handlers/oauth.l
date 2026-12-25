//! GitHub OAuth (ADR-005, docs/phase3-multi-tenancy.md): the web-application
//! flow's server side, plus per-request bearer-token authentication.
//!
//! Flow: the frontend sends the user to github.com/login/oauth/authorize
//! (client id from GET /api/auth/github/config), GitHub redirects back with a
//! one-time code, and POST /api/auth/github/exchange swaps it — using the
//! client secret, which never leaves this server — for the user's OAuth
//! token. The frontend then presents that token as its Authorization bearer
//! on every API call; authenticateRequest() below validates it against
//! api.github.com/user (cached in the store, hashed), applies the
//! CLOUD_AGENTS_WHITELIST, and resolves the per-tenant user id (gh-<id>)
//! that scopes every query.
//!
//! The static CLOUD_AGENTS_API_TOKEN scheme keeps working unchanged as the
//! single-operator fallback; a bearer that matches it authenticates as the
//! operator identity exactly as before. Once OAuth is configured, a request
//! with no bearer is always refused.
//!
//! Pure pieces (URL/body builders, response parsing, decision logic) are
//! separated from the two network calls so they stay unit-testable; the
//! network itself lives in CloudAgents.GitHubApi (sync, also import-safe for
//! tests, though tests never invoke the calls).
package CloudAgents.OAuth

import Std.Core
import Web
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.Crypto
import CloudAgents.GitHubApi
import CloudAgents.LibrarySeed
import CloudAgents.Repository
import CloudAgents.PgStore.Orgs
import CloudAgents.OrgSync
import CloudAgents.Scope
import CloudAgents.SecurityEvents
import CloudAgents.SourceThrottle
import CloudAgents.SessionStore
import CloudAgents.Db
import extern System.Environment as Env
import extern System.String as DotNetString

@generate(Json)
pub record ExchangeRequest {
  pub code: String
}

/// What a successful exchange returns to the frontend: the GitHub OAuth token
/// (the client's bearer credential from here on), the login for display, and
/// the resolved per-tenant user id.
@generate(Json)
pub record TokenGrant {
  pub token: String
  pub login: String
  pub userId: String
}

/// User-Agent for calls to GitHub — api.github.com rejects requests without one.
pub func userAgent(): String {
  return "cloud-agents"
}

/// Distinct failed validations tolerated per negative-cache window (1 min)
/// before the flood backstop stops validating unrecognised bearers (#425).
val maxRecentValidationFailures = 30

func envOr(name: in String): String {
  var v = Env.GetEnvironmentVariable(name)
  if DotNetString.IsNullOrEmpty(v) {
    return ""
  }
  return v
}

/// A config-block value wins when set; otherwise fall back to the legacy env
/// var. Extracted as a pure function (rather than inlined at each call site)
/// so the precedence itself is unit-testable: `config` blocks are populated
/// once from the environment before `main` runs, so a `@test_module` can't
/// exercise the "config value present" branch by setting the env var at
/// runtime — but it CAN call this directly with a hand-supplied config value.
pub func configOrEnv(configValue: in String, envVarName: in String): String {
  if configValue.length > 0 {
    return configValue
  }
  return envOr(envVarName)
}

/// Idiomatic Lyric config-block override for the three OAuth app-registration
/// values (D046, docs/25-config-blocks.md). Each field is auto-populated at
/// startup from its derived env var — for this package/block that's
/// `LYRIC_CONFIG_CLOUDAGENTS_OAUTH_GITHUB_CLIENTID`,
/// `LYRIC_CONFIG_CLOUDAGENTS_OAUTH_GITHUB_CLIENTSECRET`, and
/// `LYRIC_CONFIG_CLOUDAGENTS_OAUTH_GITHUB_WHITELIST` — falling back to the
/// plain `CLOUD_AGENTS_GITHUB_CLIENT_ID`/`_SECRET`/`CLOUD_AGENTS_WHITELIST`
/// names below when unset, so an existing deployment that only sets the
/// plain names keeps working completely unchanged (#642: this is what
/// broke the first time this was tried — the config-block names were the
/// ONLY path, with no fallback, silently dropping every deployment still on
/// the plain names). `@sensitive` on clientSecret is currently declarative
/// only (no runtime redaction in v1) but documents intent for `lyric doc`
/// and future tooling.
///
/// WHITELIST: an empty whitelist admits NO GitHub user (the operator token is
/// unaffected); open sign-up needs the explicit CLOUD_AGENTS_OPEN_SIGNUP=1
/// (`openSignupConfigured`). If you migrate clientId and clientSecret to the
/// `LYRIC_CONFIG_*` names, migrate the whitelist too (or keep
/// `CLOUD_AGENTS_WHITELIST` set), or sign-in stays closed.
config Github {
  clientId: String = ""
  @sensitive
  clientSecret: String = ""
  whitelist: String = ""
}

pub func oauthClientId(): String {
  return configOrEnv(Github.clientId, "CLOUD_AGENTS_GITHUB_CLIENT_ID")
}

func oauthClientSecret(): String {
  return configOrEnv(Github.clientSecret, "CLOUD_AGENTS_GITHUB_CLIENT_SECRET")
}

func whitelistCsv(): String {
  return configOrEnv(Github.whitelist, "CLOUD_AGENTS_WHITELIST")
}

/// Whether the operator explicitly opted in to open sign-up
/// (CLOUD_AGENTS_OPEN_SIGNUP=1, exactly). Only consulted when the whitelist is
/// empty: with no list and no opt-in, no GitHub user is admitted (the operator
/// token still works), so a missing variable can never silently open sign-in.
pub func openSignupConfigured(): Bool {
  return CloudAgents.Auth.isOpenSignupValue(envOr("CLOUD_AGENTS_OPEN_SIGNUP"))
}

/// THE sign-in admission decision, used by every site that admits a GitHub identity
/// (sign-in exchange, token refresh, a cached bearer, a freshly validated bearer): the
/// whitelist and the explicit open-sign-up opt-in, read from the environment.
pub func authorizeIdentity(githubId: in String): AuthOutcome {
  return CloudAgents.Auth.authorizeGitHub(githubId, whitelistCsv(), openSignupConfigured())
}

/// The startup log line stating how GitHub sign-in is gated, or "" when OAuth is
/// not configured (the gate is then irrelevant). Pure: the configuration is passed in.
pub func signupBannerFor(oauthOn: in Bool, csv: in String, openSignup: in Bool): String {
  if not oauthOn {
    return ""
  }
  val mode = CloudAgents.Auth.signupMode(csv, openSignup)
  if mode == "whitelist" {
    return "NOTE: GitHub sign-in is restricted to the " + toString(CloudAgents.Auth.whitelistSize(csv)) +
      " user id(s) in CLOUD_AGENTS_WHITELIST"
  }
  if mode == "open" {
    return "WARNING: CLOUD_AGENTS_OPEN_SIGNUP=1 and the whitelist is empty — ANY GitHub user can sign in and use this deployment"
  }
  return "NOTE: GitHub sign-in is CLOSED: CLOUD_AGENTS_WHITELIST is empty and CLOUD_AGENTS_OPEN_SIGNUP is not 1, so only the operator token is admitted (set a whitelist, or CLOUD_AGENTS_OPEN_SIGNUP=1 to allow any GitHub user)"
}

/// `signupBannerFor` for the running configuration.
pub func signupBanner(): String {
  return signupBannerFor(oauthConfigured(), whitelistCsv(), openSignupConfigured())
}

/// OAuth is usable only when both halves of the app registration are set.
pub func oauthConfigured(): Bool {
  return oauthClientId().length > 0 and oauthClientSecret().length > 0
}

/// `{"configured":"true|false","clientId":"..."}` for the login button. The
/// client id is public by design (it appears in the authorize URL); the
/// secret never leaves this process. Hand-built JSON, same as listSessions.
pub func configJson(): String {
  val configured = if oauthConfigured() { "true" } else { "false" }
  return "{\"configured\":\"" + configured + "\",\"clientId\":\"" +
    CloudAgents.SessionStore.jsonEscapeField(oauthClientId()) +
    "\"}"
}

// ─── Exchange: one-time code → OAuth token ───────────────────────────────────
pub func exchangeUrl(): String {
  return "https://github.com/login/oauth/access_token"
}

pub func githubUserUrl(): String {
  return "https://api.github.com/user"
}

/// Form body for the code exchange. Values are not URL-encoded: GitHub codes,
/// client ids, and app secrets are URL-safe by construction, and
/// isSafeOAuthCode rejects anything that could smuggle a delimiter.
pub func exchangeFormBody(clientId: in String, clientSecret: in String, code: in String): String {
  return "client_id=" + clientId + "&client_secret=" + clientSecret + "&code=" + code
}

/// Form body for a refresh_token grant (RFC 6749 §6). Same URL-encoding
/// reasoning as exchangeFormBody: client id/secret are URL-safe by
/// construction, and GitHub's own refresh tokens are URL-safe too.
pub func refreshFormBody(clientId: in String, clientSecret: in String, refreshToken: in String): String {
  return "client_id=" + clientId + "&client_secret=" + clientSecret + "&grant_type=refresh_token&refresh_token=" +
    refreshToken
}

/// A GitHub one-time authorization code: short, URL-safe charset. Rejecting
/// anything else keeps the form body unambiguous.
pub func isSafeOAuthCode(code: in String): Bool {
  if code.length == 0 or code.length > 128 {
    return false
  }
  var i = 0
  while i < code.length {
    val c = code.substring(i, 1)
    val isUpper = c >= "A" and c <= "Z"
    val isLower = c >= "a" and c <= "z"
    val isDigit = c >= "0" and c <= "9"
    if not (isUpper or isLower or isDigit or c == "_" or c == "-") {
      return false
    }
    i = i + 1
  }
  return true
}

/// The access_token from an exchange response ("" when GitHub returned an
/// error payload instead — expired code, mismatched secret, replay).
pub func accessTokenFromExchangeJson(json: in String): String {
  return CloudAgents.Auth.parseJsonString(json, "access_token")
}

/// GitHub's error detail from a failed exchange, best field first.
pub func exchangeErrorFromJson(json: in String): String {
  val detail = CloudAgents.Auth.parseJsonString(json, "error_description")
  if detail.length > 0 {
    return detail
  }
  return CloudAgents.Auth.parseJsonString(json, "error")
}

/// A validated GitHub identity: the raw numeric id (digit string) and login.
pub record GitHubIdentity {
  pub githubId: String
  pub login: String
}

/// Whether a github_api.l error string reflects GitHub actually refusing the
/// credential (HTTP 401/403 in the WebException text) rather than a
/// transport failure. Textual matching is inherently approximate, but the
/// runner images and deploy containers run under the invariant culture, so
/// .NET's "(401) Unauthorized"-style message text is stable there; a missed
/// match merely skips the negative-cache write (fail-safe) (#435).
pub func isConfirmedAuthRejection(errorText: in String): Bool {
  val status = CloudAgents.GitHubApi.httpStatusOf(errorText)
  return status == 401 or status == 403
}

/// Whether the tenant already has a GITHUB_TOKEN in the credential vault
/// (name check only — no decryption). Fails closed to "present" on a DB
/// error so a transient read failure can't cause an overwrite (#441).
func hasGitHubTokenCredential(userId: in String): Bool {
  match CloudAgents.Repository.listCredentialNames(CloudAgents.Scope.userScope(userId)) {
    case Ok(names) -> {
      var i = 0
      while i < names.length {
        if names[i].name == "GITHUB_TOKEN" {
          return true
        }
        i = i + 1
      }
      return false
    }
    case Err(_) -> return true
  }
}

/// Validate a token against api.github.com/user and parse the identity.
func fetchIdentity(token: in String): Result[GitHubIdentity, String] {
  val json = CloudAgents.GitHubApi.httpGetWithBearer(githubUserUrl(), token, userAgent())?
  val githubId = CloudAgents.Auth.githubUserIdFromJson(json)
  if githubId.length == 0 {
    return Err(error = "GitHub /user response carried no user id")
  }
  return Ok(value = GitHubIdentity(githubId = githubId, login = CloudAgents.Auth.githubLoginFromJson(json)))
}

/// Resolves a GitHub token to its identity (a call to api.github.com). A seam so the
/// sign-in and validation paths can be exercised without the network.
pub interface IdentityFetcher {
  func fetch(token: in String): Result[GitHubIdentity, String]
}

/// The real fetcher: `GET /user` on GitHub.
pub record RealIdentityFetcher {
}

impl IdentityFetcher for RealIdentityFetcher {
  func fetch(token: in String): Result[GitHubIdentity, String] {
    return fetchIdentity(token)
  }
}

/// Keep the user's GitHub login current (invitations are matched against it,
/// docs/phase11-postgres-tenancy.md §6.3). Best-effort: a store failure must
/// not fail a sign-in.
func recordLogin(userId: in String, identity: in GitHubIdentity): Unit {
  match CloudAgents.PgStore.Orgs.recordGitHubLogin(userId, identity.githubId, identity.login) {
    case Ok(_) -> ()
    case Err(e) -> println(
      "NOTE: could not record the GitHub login of " + userId + ": " + CloudAgents.Db.dbErrorMessage(e)
    )
  }
}

/// POST /api/auth/github/exchange: swap the one-time code for the user's
/// OAuth token, validate the token's identity, apply the whitelist, and prime
/// the validation cache so the client's first real API call is fast.
pub func exchangeCode(req: in ExchangeRequest): Result[TokenGrant, Web.ApiError] {
  if not oauthConfigured() {
    return Err(
      Web.badRequest(
        "GitHub OAuth is not configured on this server (set CLOUD_AGENTS_GITHUB_CLIENT_ID and CLOUD_AGENTS_GITHUB_CLIENT_SECRET)"
      )
    )
  }
  if not isSafeOAuthCode(req.code) {
    return Err(Web.badRequest("code is missing or not a valid GitHub authorization code"))
  }
  // Exchange flood protection (#434), mirroring the bearer path's backstop
  // but on its OWN counter (rejected-code rows carry the 'oauth-code'
  // marker), so a garbage-bearer flood can never lock out sign-ins and a
  // garbage-code flood only throttles the exchange endpoint itself. A code
  // GitHub already rejected is refused outright while its negative row
  // lives; past the threshold of distinct rejected codes, stop spending
  // outbound exchanges until the window drains.
  val codeHash = CloudAgents.Crypto.sha256Base64("oauth-code:" + req.code)
  match CloudAgents.Repository.cachedGitHubToken(codeHash) {
    case Ok(Some(_)) -> return Err(Web.badRequest("this authorization code was recently rejected — restart the sign-in flow"))
    case Ok(None) -> ()
    case Err(_) -> ()
  }
  val recentRejections = match CloudAgents.Repository.activeRejectedOAuthCodes() { case Ok(n) -> n; case Err(_) -> 0 }
  if recentRejections >= maxRecentValidationFailures {
    return Err(Web.badRequest("too many recent failed sign-in attempts on this server — try again in a minute"))
  }
  // The exchange endpoint is reachable unauthenticated by design, so raw
  // transport errors (which can carry internal host/proxy detail) are logged
  // server-side and callers get a generic message — same rule as
  // checkHealth's DB probe (#55, review #422).
  val body = match CloudAgents.GitHubApi.httpPostForm(exchangeUrl(), exchangeFormBody(oauthClientId(), oauthClientSecret(), req.code), userAgent()) {
    case Ok(b) -> b
    case Err(e) -> {
      println("WARNING: GitHub token exchange failed: " + e)
      return Err(Web.internalError("token exchange with GitHub failed"))
    }
  }
  val token = accessTokenFromExchangeJson(body)
  if token.length == 0 {
    // GitHub answered and said no — an unambiguous rejection, safe to count
    // toward the exchange backstop (#434). Best-effort write.
    match CloudAgents.Repository.cacheOAuthCodeRejected(codeHash) {
      case Ok(_) -> ()
      case Err(_) -> ()
    }
    CloudAgents.SecurityEvents.recordAuthFailure(
      CloudAgents.Audit.MechGitHubOAuth, CloudAgents.Audit.RsInvalid, "", "", "sign-in"
    )
    val detail = exchangeErrorFromJson(body)
    val reason = if detail.length > 0 { detail } else { "no access token in GitHub's response" }
    return Err(Web.badRequest("GitHub rejected the authorization code: " + reason))
  }
  return completeSignIn(RealIdentityFetcher(), body, token)
}

/// The second half of the sign-in exchange, from a token GitHub has issued: validate
/// its identity, apply the sign-in admission decision, and set the user up. Split from
/// `exchangeCode` so it can be run with a fake `IdentityFetcher`.
pub func completeSignIn(fetcher: in IdentityFetcher, body: in String, token: in String): Result[TokenGrant, Web.ApiError] {
  val identity = match fetcher.fetch(token) {
    case Ok(idn) -> idn
    case Err(e) -> {
      println("WARNING: validating a freshly exchanged GitHub token failed: " + e)
      return Err(Web.internalError("validating the new token with GitHub failed"))
    }
  }
  match authorizeIdentity(identity.githubId) {
    case Allowed(userId) -> {
      val vault = CloudAgents.Scope.userScope(userId)
      recordLogin(userId, identity)
      // The sign-in itself is a security event (not de-duplicated: sign-ins are rare).
      CloudAgents.SecurityEvents.recordWithMechanism(
        CloudAgents.Scope.personalTenantId(userId), userId, CloudAgents.Audit.ActAuthSuccess, "sign-in",
        CloudAgents.Audit.OutSuccess, CloudAgents.Audit.RsNone, CloudAgents.Audit.MechGitHubOAuth
      )
      // Reconcile GitHub organisation memberships with the fresh token
      // (docs/phase11-postgres-tenancy.md §6.2); best-effort.
      CloudAgents.OrgSync.syncAtSignIn(userId, token)
      // Prime the bearer-validation cache (best-effort — a cache write
      // failure must not fail a successful login).
      match CloudAgents.Repository.cacheGitHubToken(CloudAgents.Crypto.sha256Base64(token), userId, identity.login) {
        case Ok(_) -> ()
        case Err(_) -> ()
      }
      // Vault the token as the tenant's GITHUB_TOKEN credential (encrypted
      // at rest via putCredential), so runner containers' GITHUB_TOKEN and
      // server-side GitHub features work right after sign-in with no
      // separate Integrations step. GITHUB_TOKEN is deliberately NOT a
      // reserved credential name (see credentials.l). ONLY when the tenant
      // has no GITHUB_TOKEN yet (#441): an existing credential may be a
      // deliberately-scoped fine-grained PAT the user configured by hand —
      // sign-in must never silently replace it. (Consequence: a stale
      // auto-vaulted token is refreshed by deleting the credential and
      // signing in again — documented in docs/credentials.md.) BEST-EFFORT:
      // a vault miss (e.g. ENCRYPTION_KEY unconfigured) must never fail a
      // successful login — log a NOTE and continue.
      if not hasGitHubTokenCredential(userId) {
        match CloudAgents.Repository.putCredential(vault, "GITHUB_TOKEN", token) {
          case Ok(_) -> ()
          case Err(e) -> println(
            "NOTE: could not store GITHUB_TOKEN in the credential vault: " +
              CloudAgents.Repository.credentialErrorMessage(e)
          )
        }
      }
      // Give a brand-new sign-in the curated default subagent/skill sets
      // (best-effort, no-op once the user already has any — see
      // CloudAgents.LibrarySeed).
      CloudAgents.LibrarySeed.seedDefaultLibraryIfEmpty(userId)
      // Some OAuth Apps (GitHub's "expiring user access tokens" feature,
      // common on corporate/enterprise-governed apps) return a refresh_token
      // + expires_in + refresh_token_expires_in alongside access_token. Most
      // don't — the common case leaves no row here, and ensureFreshGitHubToken
      // falls straight back to the vaulted (non-expiring) token. BEST-EFFORT,
      // same rule as the GITHUB_TOKEN vaulting above: never fail a successful
      // login over this.
      val refreshToken = CloudAgents.Auth.parseJsonString(body, "refresh_token")
      val accessExpiresIn = CloudAgents.Auth.parseJsonNumber(body, "expires_in")
      val refreshExpiresIn = CloudAgents.Auth.parseJsonNumber(body, "refresh_token_expires_in")
      if refreshToken.length > 0 and accessExpiresIn.length > 0 and refreshExpiresIn.length > 0 {
        match CloudAgents.Repository.upsertGitHubOAuthRefresh(vault, refreshToken, accessExpiresIn, refreshExpiresIn) {
          case Ok(_) -> ()
          case Err(e) -> println(
            "NOTE: could not persist GitHub OAuth refresh metadata: " +
              CloudAgents.Repository.credentialErrorMessage(e)
          )
        }
      } else {
        // No expiring-token fields this time (e.g. the app registration was
        // switched to non-expiring tokens) — drop any stale row so a past
        // refresh-token expiry can't wrongly gate a now-non-expiring token.
        match CloudAgents.Repository.deleteGitHubOAuthRefresh(vault) {
          case Ok(_) -> ()
          case Err(_) -> ()
        }
      }
      return Ok(TokenGrant(token = token, login = identity.login, userId = userId))
    }
    // Web.unauthorized is the closest proven response helper (this codebase
    // has no Web.forbidden call site to pattern-match against).
    case Denied(e) -> {
      // A valid GitHub identity that the whitelist refuses: the actor is known.
      CloudAgents.SecurityEvents.recordAuthFailure(
        CloudAgents.Audit.MechGitHubOAuth,
        CloudAgents.Audit.RsNotAllowed,
        CloudAgents.Auth.userIdForGitHubId(identity.githubId),
        "",
        "sign-in"
      )
      return Err(Web.unauthorized(CloudAgents.Auth.authErrorMessage(e)))
    }
  }
}

// ─── Access-token refresh ─────────────────────────────────────────────────────
/// The message shown to a tenant whose refresh token has also expired — the
/// only case ensureFreshGitHubToken cannot recover from automatically.
pub func reconnectGitHubMessage(): String {
  return "Your GitHub connection has expired — please sign in with GitHub again."
}

/// The machine-readable code in the `detail` of a reconnect refusal. The frontend matches this, not the message, to
/// tell a dead vaulted GitHub token (stay signed in) from an ended session (frontend/src/lib/api.ts).
pub func reconnectGitHubCode(): String {
  return "github_reconnect_required"
}

/// The 401 for a vaulted GitHub token that can no longer be used.
pub func reconnectGitHubError(): Web.ApiError {
  val base = Web.unauthorized(reconnectGitHubMessage())
  return Web.ApiError(status = base.status, message = base.message, detail = [reconnectGitHubCode()])
}

func isTokenRefreshedByConcurrentRequest(userId: in String, sentRefreshToken: in String): Option[String] {
  val vault = CloudAgents.Scope.userScope(userId)
  match CloudAgents.Repository.githubOAuthRefreshStatus(vault) {
    case Ok(Some(s)) -> {
      if not s.accessTokenExpired or s.refreshToken != sentRefreshToken {
        match CloudAgents.Repository.decryptedCredentialValue(vault, "GITHUB_TOKEN") {
          case Ok(Some(t)) -> return Some(value = t)
          case Ok(None) -> return None
          case Err(_) -> return None
        }
      }
    }
    case Ok(None) -> return None
    case Err(_) -> return None
  }
  return None
}

/// Exchange a still-valid refresh token for a new access token (RFC 6749
/// §6), vault the new access token, and persist whatever refresh metadata
/// GitHub returns this time (GitHub rotates the refresh token on every use,
/// so the old one must never be reused). Same transport-error-hiding rule as
/// exchangeCode (#422): upstream detail is logged, never surfaced raw.
func doRefresh(userId: in String, refreshToken: in String): Result[String, Web.ApiError] {
  val vault = CloudAgents.Scope.userScope(userId)
  // Pre-flight concurrency check: if another request already refreshed the token, return it directly.
  match isTokenRefreshedByConcurrentRequest(userId, refreshToken) {
    case Some(t) -> return Ok(value = t)
    case None -> ()
  }

  val body = match CloudAgents.GitHubApi.httpPostForm(exchangeUrl(), refreshFormBody(oauthClientId(), oauthClientSecret(), refreshToken), userAgent()) {
    case Ok(b) -> b
    case Err(e) -> {
      println("WARNING: GitHub token refresh failed: " + e)
      return Err(Web.internalError("refreshing the GitHub token failed"))
    }
  }
  val newToken = accessTokenFromExchangeJson(body)
  if newToken.length == 0 {
    // Re-check status before treating this as a genuine refresh token failure.
    // If a concurrent request refreshed the token while our request was in-flight,
    // GitHub's token rotation will reject our stale refresh token, but the vault
    // already holds the fresh access token.
    match isTokenRefreshedByConcurrentRequest(userId, refreshToken) {
      case Some(t) -> return Ok(value = t)
      case None -> ()
    }

    // GitHub rejected the refresh token itself (revoked, already-rotated,
    // genuinely expired) — no amount of retrying recovers from this. Drop
    // the dead metadata so the next request fails the same clear way instead
    // of retrying a doomed refresh every time.
    println("WARNING: GitHub rejected a token refresh: " + exchangeErrorFromJson(body))
    match CloudAgents.Repository.deleteGitHubOAuthRefresh(vault) {
      case Ok(_) -> ()
      case Err(_) -> ()
    }
    return Err(reconnectGitHubError())
  }
  match CloudAgents.Repository.putCredential(vault, "GITHUB_TOKEN", newToken) {
    case Ok(_) -> ()
    case Err(e) -> println(
      "NOTE: could not store the refreshed GITHUB_TOKEN in the credential vault: " +
        CloudAgents.Repository.credentialErrorMessage(e)
    )
  }
  var login = ""
  match CloudAgents.Repository.lookupGitHubLoginForUser(userId) {
    case Ok(l) -> {
      login = l
    }
    case Err(_) -> ()
  }
  match CloudAgents.Repository.cacheGitHubToken(CloudAgents.Crypto.sha256Base64(newToken), userId, login) {
    case Ok(_) -> ()
    case Err(_) -> ()
  }
  val newRefreshToken = CloudAgents.Auth.parseJsonString(body, "refresh_token")
  val accessExpiresIn = CloudAgents.Auth.parseJsonNumber(body, "expires_in")
  val refreshExpiresIn = CloudAgents.Auth.parseJsonNumber(body, "refresh_token_expires_in")
  if newRefreshToken.length > 0 and accessExpiresIn.length > 0 and refreshExpiresIn.length > 0 {
    match CloudAgents.Repository.upsertGitHubOAuthRefresh(vault, newRefreshToken, accessExpiresIn, refreshExpiresIn) {
      case Ok(_) -> ()
      case Err(e) -> println(
        "NOTE: could not persist refreshed GitHub OAuth metadata: " +
          CloudAgents.Repository.credentialErrorMessage(e)
      )
    }
  }
  return Ok(value = newToken)
}

/// The single entry point every GitHub-calling handler should use instead of
/// reading GITHUB_TOKEN straight out of the vault: transparently refreshes an
/// expired access token when this tenant has expiring-token metadata (most
/// don't, and fall straight through to the vaulted token unchanged), and
/// turns a dead refresh token into an actionable "sign in again" message
/// instead of a generic upstream failure.
pub func ensureFreshGitHubToken(userId: in String): Result[String, Web.ApiError] {
  val vault = CloudAgents.Scope.userScope(userId)
  match CloudAgents.Repository.githubOAuthRefreshStatus(vault) {
    case Ok(Some(status)) -> {
      if status.refreshTokenExpired {
        return Err(reconnectGitHubError())
      }
      if status.accessTokenExpired {
        return doRefresh(userId, status.refreshToken)
      }
    }
    case Ok(None) -> ()
    case Err(e) -> println(
      "WARNING: reading GitHub OAuth refresh status failed: " +
        CloudAgents.Repository.credentialErrorMessage(e)
    )
  }
  match CloudAgents.Repository.decryptedCredentialValue(vault, "GITHUB_TOKEN") {
    case Ok(Some(t)) -> return Ok(value = t)
    case Ok(None) -> return Err(Web.notFound("no GITHUB_TOKEN in the credential vault"))
    case Err(e) -> {
      println(
        "WARNING: reading GITHUB_TOKEN from the credential vault failed: " +
          CloudAgents.Repository.credentialErrorMessage(e)
      )
      return Err(Web.internalError("could not read the credential vault"))
    }
  }
}

/// For a browser session whose GitHub token GitHub just rejected: when this user has
/// expiring-token metadata whose refresh token is still valid, exchange it for a new
/// access token (which `doRefresh` also vaults) and return it; otherwise Err, and the
/// session ends (docs/browser-sessions.md). Never returns a token for a user with no
/// refresh metadata, so a hand-configured vault PAT can never keep a session alive.
pub func refreshForSession(userId: in String): Result[String, Web.ApiError] {
  if not oauthConfigured() {
    return Err(Web.badRequest("GitHub OAuth is not configured on this server"))
  }
  val vault = CloudAgents.Scope.userScope(userId)
  match CloudAgents.Repository.githubOAuthRefreshStatus(vault) {
    case Ok(Some(status)) -> {
      if status.refreshTokenExpired {
        return Err(reconnectGitHubError())
      }
      return doRefresh(userId, status.refreshToken)
    }
    case Ok(None) -> return Err(reconnectGitHubError())
    case Err(_) -> return Err(reconnectGitHubError())
  }
}

/// POST /api/auth/github/refresh: proactively refresh or return the active GitHub
/// OAuth token for the authenticated user.
pub func refreshOAuthToken(authHeaderValue: in String): Result[TokenGrant, Web.ApiError] {
  if not oauthConfigured() {
    return Err(Web.badRequest("GitHub OAuth is not configured on this server"))
  }
  var userId = ""
  var cachedLogin = ""
  match CloudAgents.Auth.extractBearerToken(authHeaderValue) {
    case Some(token) -> {
      val tokenHash = CloudAgents.Crypto.sha256Base64(token)
      // 1. Fresh cache hit
      match CloudAgents.Repository.cachedGitHubToken(tokenHash) {
        case Ok(Some(entry)) -> {
          if entry.userId.length > 0 {
            userId = entry.userId
            cachedLogin = entry.login
          }
        }
        case Ok(None) -> ()
        case Err(_) -> ()
      }
      // (No lookup of EXPIRED cache rows: a token that is no longer validated, whether
      // expired, revoked at GitHub or leaked and since replaced, must not be exchanged
      // for the user's current token. An expired token is re-validated live below, and
      // GitHub refuses it; the client signs in again.)
      // 2. Live re-validation fallback for uncached token (using rate-limited authenticateGitHubBearer)
      if userId.length == 0 {
        match authenticateGitHubBearer(token) {
          case Allowed(uid) -> {
            userId = uid
            match CloudAgents.Repository.lookupGitHubLoginForUser(uid) {
              case Ok(l) -> {
                cachedLogin = l
              }
              case Err(_) -> ()
            }
          }
          case Denied(_) -> ()
        }
      }
    }
    case None -> ()
  }
  if userId.length == 0 {
    return Err(Web.unauthorized("Authentication required to refresh token"))
  }
  // Enforce whitelist check on every refresh request
  match authorizeIdentity(CloudAgents.Auth.githubIdFromUserId(userId)) {
    case Allowed(_) -> ()
    case Denied(e) -> return Err(Web.unauthorized(CloudAgents.Auth.authErrorMessage(e)))
  }
  val freshToken = match ensureFreshGitHubToken(userId) { case Ok(t) -> t; case Err(e) -> return Err(e) }
  match CloudAgents.Repository.cacheGitHubToken(CloudAgents.Crypto.sha256Base64(freshToken), userId, cachedLogin) {
    case Ok(_) -> ()
    case Err(_) -> ()
  }
  return Ok(value = TokenGrant(token = freshToken, login = cachedLogin, userId = userId))
}

// ─── Logout: server-side cache invalidation ──────────────────────────────────
/// POST /api/auth/github/logout: delete the presented bearer's
/// validation-cache row. Deleting the cache row forces the next presentation
/// of this token through live validation; the token itself stays valid at
/// GitHub until revoked there. Idempotent: a missing or malformed
/// Authorization header means there is nothing to invalidate, so it returns
/// Ok (as does deleting a row that was never cached).
pub func logout(authHeaderValue: in String): Result[Unit, Web.ApiError] {
  match CloudAgents.Auth.extractBearerToken(authHeaderValue) {
    case None -> return Ok(())
    case Some(token) -> {
      match CloudAgents.Repository.invalidateGitHubToken(CloudAgents.Crypto.sha256Base64(token)) {
        case Ok(_) -> return Ok(())
        case Err(e) -> {
          println("WARNING: logout could not invalidate the token-validation cache row: " + CloudAgents.Db.dbErrorMessage(e))
          return Err(Web.internalError("logout failed"))
        }
      }
    }
  }
}

// ─── Per-request bearer authentication ───────────────────────────────────────
/// Authenticate a GitHub OAuth bearer: token cache first (keyed by the
/// token's SHA-256, never the token itself), then a live /user validation
/// with whitelist enforcement, caching the outcome either way.
///
/// Cache-hit semantics:
///  - an empty cached userId is a short-lived NEGATIVE entry (#425) — the
///    same bad bearer is refused without another outbound round trip;
///  - a positive hit still re-applies the whitelist (a pure env check, no
///    network), so removing a user from CLOUD_AGENTS_WHITELIST takes effect
///    on their next request, not after the cache TTL (#424). Revocation of
///    the token *at GitHub* is still only noticed at revalidation — that
///    latency (≤10 min) is inherent to caching and documented in
///    docs/credentials.md.
pub func authenticateGitHubBearer(token: in String): AuthOutcome {
  return authenticateGitHubBearerWith(RealIdentityFetcher(), token)
}

/// `authenticateGitHubBearer` with the identity lookup injected.
pub func authenticateGitHubBearerWith(fetcher: in IdentityFetcher, token: in String): AuthOutcome {
  val tokenHash = CloudAgents.Crypto.sha256Base64(token)
  match CloudAgents.Repository.cachedGitHubToken(tokenHash) {
    case Ok(Some(entry)) -> {
      if entry.userId.length == 0 {
        return CloudAgents.Auth.deniedOutcome(CloudAgents.Auth.invalidTokenError())
      }
      return match authorizeIdentity(CloudAgents.Auth.githubIdFromUserId(entry.userId)) {
        case Allowed(userId) -> CloudAgents.Auth.allowedOutcome(userId)
        case Denied(e) -> CloudAgents.Auth.deniedOutcome(e)
      }
    }
    case Ok(None) -> ()
    // A cache-read failure falls through to live validation — the cache is
    // an optimisation, not an authority.
    case Err(_) -> ()
  }
  // Per-source throttle (docs/auth-throttle.md). Atomically: a source that has used its
  // budget of failed attempts is refused here (no outbound validation, no negative-cache
  // row, so it can neither cost round trips nor feed the global backstop below); any
  // other attempt is COUNTED NOW, before it can reach GitHub, so at most `budget`
  // validations per window start from one source however many run in parallel. A
  // validation that succeeds gives the charge back. (A bearer the cache above already
  // knows never gets here.)
  if CloudAgents.SourceThrottle.reserveValidation() > 0 {
    return CloudAgents.Auth.deniedOutcome(CloudAgents.Auth.Throttled)
  }
  // Flood backstop (#425): the negative cache only blunts REPEATS of the
  // same bad bearer — a flood of distinct garbage tokens would still cost
  // one outbound round trip each (blocking a request thread for up to the
  // HTTP timeout). Every distinct bad bearer leaves a 1-minute negative row,
  // so the count of active negative rows is a sliding-window rate of recent
  // failures; past a threshold no plausible number of legitimate new sign-ins
  // produces, stop validating unrecognised bearers outright until the window
  // drains. Fails open on a DB error: the cache is an optimisation, not the
  // authority.
  //
  // The counter is deliberately GLOBAL, not per-caller (#433): the only
  // per-caller signal available here is X-Forwarded-For, which an attacker
  // sets freely on direct-exposure deployments — partitioning by it would
  // let them escape their own bucket and reopen the unbounded-outbound hole
  // this exists to close. The blast radius of a tripped backstop is narrow
  // by construction: already-validated users ride on the positive cache, and
  // NEW sign-ins are unaffected because exchangeCode validates directly and
  // primes the positive cache — so the only callers refused during a flood
  // are bearers that never went through this server's exchange (e.g. the
  // same token pasted onto a second device), and re-running the sign-in flow
  // there self-heals. See docs/credentials.md.
  val recentFailures = match CloudAgents.Repository.activeNegativeGitHubTokens() { case Ok(n) -> n; case Err(_) -> 0 }
  if recentFailures >= maxRecentValidationFailures {
    return CloudAgents.Auth.deniedOutcome(CloudAgents.Auth.invalidTokenError())
  }

  val identity = match fetcher.fetch(token) {
    case Ok(idn) -> idn
    case Err(e) -> {
      // Negatively cache only CONFIRMED rejections — GitHub answered with an
      // auth-failure status — never transport failures (DNS, outage,
      // timeout), which would otherwise lock a valid token out for the
      // negative TTL and pollute the flood counter during a GitHub blip
      // (#435). The request itself still fails closed either way.
      if isConfirmedAuthRejection(e) {
        match CloudAgents.Repository.cacheGitHubTokenDenied(tokenHash) {
          case Ok(_) -> ()
          case Err(_) -> ()
        }
      }
      return CloudAgents.Auth.deniedOutcome(CloudAgents.Auth.invalidTokenError())
    }
  }
  // A valid token was not a failed attempt: give the reserved charge back.
  CloudAgents.SourceThrottle.refundValidation()
  // The token is genuinely valid at this point — cache the IDENTITY
  // regardless of the whitelist verdict, and let the per-hit whitelist check
  // above enforce access. That makes whitelist changes symmetric and instant
  // in both directions (#424/#429): a removal locks the user out on their
  // next request, and an addition lets a previously-refused user straight in
  // — no negative row to wait out. (Negative rows are only for tokens GitHub
  // itself rejected, where there is no identity to re-check.) This also
  // means an unlisted-but-valid token stops costing outbound round trips,
  // exactly like a listed one.
  match CloudAgents.Repository.cacheGitHubToken(tokenHash, CloudAgents.Auth.userIdForGitHubId(identity.githubId), identity.login) {
    case Ok(_) -> ()
    case Err(_) -> ()
  }
  match authorizeIdentity(identity.githubId) {
    case Allowed(userId) -> {
      recordLogin(userId, identity)
      return CloudAgents.Auth.allowedOutcome(userId)
    }
    case Denied(e) -> return CloudAgents.Auth.deniedOutcome(e)
  }
}

/// Whether the operator opted in to running with no authentication at all
/// (CLOUD_AGENTS_ALLOW_UNAUTHENTICATED=1). Only consulted when neither a
/// static token nor GitHub OAuth is configured.
pub func allowUnauthenticatedConfigured(): Bool {
  return CloudAgents.Auth.isAllowUnauthenticatedValue(envOr("CLOUD_AGENTS_ALLOW_UNAUTHENTICATED"))
}

/// The full per-request auth decision, replacing bare Auth.enforce in the
/// middleware. Reads the OAuth and open-access configuration from the
/// environment; the decision itself is `authenticateRequestWith`.
pub func authenticateRequest(path: in String, authHeaderValue: in String, apiToken: in String): AuthOutcome {
  return authenticateRequestWith(path, authHeaderValue, apiToken, oauthConfigured(), allowUnauthenticatedConfigured())
}

/// The per-request auth decision with its configuration passed in:
///  1. a bearer matching the static CLOUD_AGENTS_API_TOKEN authenticates as
///     the operator identity;
///  2. when OAuth is configured, any other bearer is treated as a GitHub
///     OAuth token and validated (works for secret routes too — a validated
///     GitHub identity is real authentication), and a request with no bearer
///     is refused (MissingToken) on every route — OAuth being configured
///     means this deployment authenticates its callers, so the static-token
///     fallback's open mode must never apply;
///  3. without OAuth, everything else falls back to Auth.enforce: a
///     configured static token is required, and with no token configured
///     the request is refused unless `allowUnauthenticated` (secret routes
///     refuse regardless).
pub func authenticateRequestWith(
  path: in String,
  authHeaderValue: in String,
  apiToken: in String,
  oauthOn: in Bool,
  allowUnauthenticated: in Bool,
): AuthOutcome {
  return authenticateRequestRotating(path, authHeaderValue, apiToken, "", oauthOn, allowUnauthenticated)
}

/// `authenticateRequest` with the operator token's previous value (rotation overlap,
/// docs/secret-rotation.md) accepted wherever the current one is.
pub func authenticateRequestPrevious(
  path: in String, authHeaderValue: in String, apiToken: in String, apiPrevious: in String
): AuthOutcome {
  return authenticateRequestRotating(
    path, authHeaderValue, apiToken, apiPrevious, oauthConfigured(), allowUnauthenticatedConfigured()
  )
}

/// `authenticateRequestWith` plus the previous operator value. The previous value is the
/// same credential as the current one, so it authenticates as the same operator identity
/// and is never wider.
pub func authenticateRequestRotating(
  path: in String,
  authHeaderValue: in String,
  apiToken: in String,
  apiPrevious: in String,
  oauthOn: in Bool,
  allowUnauthenticated: in Bool,
): AuthOutcome {
  val prev = CloudAgents.Auth.effectiveOperatorPrevious(apiToken, apiPrevious)
  match CloudAgents.Auth.extractBearerToken(authHeaderValue) {
    case None -> {
      if oauthOn {
        return CloudAgents.Auth.deniedOutcome(CloudAgents.Auth.missingTokenError())
      }
      return CloudAgents.Auth.enforceRotating(path, authHeaderValue, apiToken, prev, allowUnauthenticated)
    }
    case Some(token) -> {
      if CloudAgents.Auth.matchGeneration(token, apiToken, prev) != CloudAgents.Auth.generationNone() {
        return CloudAgents.Auth.allowedOutcome(CloudAgents.Auth.operatorUserId())
      }
      if oauthOn {
        return authenticateGitHubBearer(token)
      }
      return CloudAgents.Auth.enforceRotating(path, authHeaderValue, apiToken, prev, allowUnauthenticated)
    }
  }
}
