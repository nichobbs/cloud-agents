//! CloudAgents.ModelAuth: the model proxy's authorisation service (docs/org-model-credentials.md sections
//! 2.11.1, 2.11.5 and 2.11.8). The API image run as `dotnet CloudAgents.dll --model-auth`.
//!
//! A stock Caddy (`model-proxy`, `deploy/model-proxy/Caddyfile`) fronts the model providers. For every request
//! it makes a body-less `GET /authorize` here (`forward_auth`), carrying the runner's own headers plus
//! `X-Forwarded-Method`, `X-Forwarded-Uri`, the provider (`X-Model-Provider`, set by the Caddy site block) and the
//! front secret. This service answers with either `200` and the organisation's key in one response header
//! (Caddy renames it onto the upstream request and drops the runner's credential) or a refusal in the provider's
//! error shape, which Caddy returns to the runner unchanged. It is the ONLY place, besides the store, that
//! calls `modelCredentialValue`: the organisation's key is decrypted here, per request, with no cache, held in
//! the one `ModelAuthOutcome` it is returned in, and never logged, stored, put in an error body or sent anywhere but
//! the response header Caddy reads.
//!
//! One request, in order; the first failure answers and stops (every read fails closed):
//!  1. the front secret (constant time; unset or short authorises nothing);
//!  2. the route table and the header policy (`CloudAgents.ModelProxy`, pure);
//!  3. the token, read from the provider's header, looked up by hash (unknown: 401, charged to the source);
//!  4. the token's life: not revoked, not expired, bound to this provider, its session RUNNING on the run the
//!     token was minted for (`RunModelTokens.decide`), the kill switch not engaged, and the hand-off token that
//!     owns the session still standing (not revoked, not expired, the minter still an owner or admin);
//!  5. the key: the token's scope allows the provider's key name, the organisation has one stored, it decrypts;
//!  6. the caps (`CloudAgents.PgStore.ModelCaps`, exactly as its header documents): while the token has no first use
//!     recorded, `checkRunCaps(.., true)` on every request (revoking with `run_cap` on a verdict or an error), then
//!     `takeRequestSlot` on every request; anything but `taken` is a refusal, and so is an `Err`. Only AFTER the
//!     slot is taken is the first use claimed (`claimFirstUse`, one winner), so a request refused at the slot step
//!     claims nothing and a caller that dies before the re-check leaves the token unclaimed, to be re-checked by
//!     the next request (#1467, #1470);
//!  7. answer 200 with the key; the first accepted request of a token (the one that wins the claim) also writes the
//!     one `model_proxy_first_use` row, the audit proof that the organisation's key was used by that run.
//!
//! Step 5 comes BEFORE step 6 on purpose (the design lists them the other way round): a request that cannot be
//! given a key never claims the token's first use or takes a request slot, so `model_proxy_first_use` is the
//! first ACCEPTED request exactly, and a run stuck on a missing key does not burn its request cap.
//!
//! Refusals are audited as `model_proxy_refused` (failure rows, capped like every failure row), with the session
//! and run only when the token resolved, and never a value, a token or a hash. A genuine token whose run is over
//! (revoked, expired, wrong run) is not a failed guess and is not charged to the source; an unknown or malformed
//! token is, through `CloudAgents.SourceThrottle`.
//!
//! Nothing sends a run to this service until the start path is wired (docs/org-model-credentials.md section 4,
//! PR 6): no run holds a token, so with no token minted every request is refused as an unknown token.
package CloudAgents.ModelAuth

import Std.Core
import Std.Environment
import Std.Parse
import Web
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.Crypto
import CloudAgents.Db
import CloudAgents.Handoff
import CloudAgents.ModelProxy
import CloudAgents.Pg
import CloudAgents.PgStore.Freezes
import CloudAgents.PgStore.HandoffTokens
import CloudAgents.PgStore.ModelCaps
import CloudAgents.PgStore.RunModelTokens
import CloudAgents.PgStore.Sessions
import CloudAgents.PgStore.TenantModelCredentials
import CloudAgents.RunModelTokens
import CloudAgents.Scope
import CloudAgents.SecurityEvents
import CloudAgents.SourceThrottle

/// The name of the environment variable that holds the front secret shared with `model-proxy`.
pub val frontSecretVar: String = "CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET"

/// What the `forward_auth` subrequest carried, already read out of the HTTP request.
pub record AuthInput {
  /// `X-Front-Secret`, "" when absent.
  pub frontSecret: String
  /// `X-Model-Provider`: `anthropic` or `google`, set by the Caddy site block.
  pub provider: String
  /// `X-Forwarded-Method`: the runner's method.
  pub method: String
  /// `X-Forwarded-Uri`: the runner's request target.
  pub uri: String
  /// The value of the provider's credential header ("" when absent).
  pub credential: String
  /// The names (lowercase) among `CloudAgents.ModelProxy.probeHeaderNames` that the request carried.
  pub presentHeaders: slice[String]
}

/// The answer. `allowed` means: respond 200 with `upstreamKey` in the `X-Model-Upstream-Key` header and nothing
/// else; otherwise respond `status` with `body`, the retry signals and no key (`upstreamKey` is "").
/// The key is in this record and nowhere else: never print it, never put it in a body.
pub record ModelAuthOutcome {
  pub allowed: Bool
  pub status: Int
  pub code: String
  pub body: String
  pub shouldRetry: Bool
  pub retryAfterSeconds: Int
  pub upstreamKey: String
}

func errText(e: in CloudAgents.Db.DbError): String {
  return CloudAgents.Db.dbErrorMessage(e)
}

func clean(text: in String): String {
  return CloudAgents.Audit.sanitize(text, 120)
}

func tokenSeen(info: in CloudAgents.PgStore.RunModelTokens.TokenInfo): String {
  return "session=\"" + clean(info.sessionId) + "\" run=\"" + toString(info.runSeq) + "\""
}

/// The audit reason class for a refusal code.
pub func reasonFor(code: in String): CloudAgents.Audit.Reason {
  if code == "unauthenticated" {
    return CloudAgents.Audit.RsInvalid
  }
  if code == "bad_credential" {
    return CloudAgents.Audit.RsMalformed
  }
  if code == "missing_credential" {
    return CloudAgents.Audit.RsMissing
  }
  if code == "revoked" {
    return CloudAgents.Audit.RsRevoked
  }
  if code == "expired" {
    return CloudAgents.Audit.RsExpired
  }
  if code == "frozen" {
    return CloudAgents.Audit.RsFrozen
  }
  if code == "throttled" or code == "source_throttled" {
    return CloudAgents.Audit.RsThrottled
  }
  if code == "no_model_credential" {
    return CloudAgents.Audit.RsNoModelCredential
  }
  if code == "model_credential_unreadable" {
    return CloudAgents.Audit.RsModelCredentialUnreadable
  }
  if code == "minter_inactive" {
    return CloudAgents.Audit.RsMinterInactive
  }
  return CloudAgents.Audit.RsNotAllowed
}

/// The target of a refusal row: `session:<id> run:<n> provider:<p> reason:<reason>`, the session and run only when
/// the token resolved. Identifiers only.
pub func refusalTarget(provider: in String, sessionId: in String, runSeq: in Int, reason: in String): String {
  var t = ""
  if sessionId.length.toInt() > 0 {
    t = "session:" + sessionId + " run:" + toString(runSeq) + " "
  }
  return t + "provider:" + provider + " reason:" + reason
}

func outcomeOf(code: in String, provider: in String, retryAfterOverride: in Int): ModelAuthOutcome {
  val r = CloudAgents.ModelProxy.refusal(code)
  val retry = if retryAfterOverride > 0 { retryAfterOverride } else { r.retryAfterSeconds }
  return ModelAuthOutcome(
    allowed = false,
    status = r.status,
    code = code,
    body = CloudAgents.ModelProxy.errorBody(provider, code),
    shouldRetry = r.shouldRetry,
    retryAfterSeconds = retry,
    upstreamKey = ""
  )
}

func retryAfterStamped(): Int {
  return match tryParseInt(CloudAgents.Auth.currentRetryAfterText()) {
    case Ok(n) -> n
    case Err(_) -> 0
  }
}

/// Refuse with `code`. `info` is the resolved token, if any. Charges an unknown or malformed token to the request's
/// source (and answers 429 once the source has used its budget), records the failure row (not for `unavailable`,
/// where the database may be the thing that is down) and the one decision line.
func refuse(
  code: in String, provider: in String, info: in Option[CloudAgents.PgStore.RunModelTokens.TokenInfo]
): ModelAuthOutcome {
  var effective = code
  var wait = 0
  if CloudAgents.ModelProxy.isGuessCode(code) {
    wait = CloudAgents.SourceThrottle.onAuthFailure()
    if wait > 0 {
      effective = "source_throttled"
    }
  }
  var tenant = ""
  var actor = ""
  var session = ""
  var run = 0
  var seen = ""
  match info {
    case Some(i) -> {
      tenant = i.tenantId
      actor = i.userId
      session = i.sessionId
      run = i.runSeq
      seen = " " + tokenSeen(i)
    }
    case None -> ()
  }
  val reason = reasonFor(effective)
  println(
    "AUDIT model_proxy decision=\"refuse\" code=\"" + clean(effective) + "\" provider=\"" + clean(provider) + "\"" + seen
  )
  if effective == "source_throttled" {
    // One row per source per minute, like every other throttled answer.
    CloudAgents.SecurityEvents.recordAuthThrottled(CloudAgents.Audit.MechModelProxyToken, "model_proxy provider:" + provider)
  } else if effective != "unavailable" {
    CloudAgents.SecurityEvents.recordWithMechanism(
      tenant,
      actor,
      CloudAgents.Audit.ActModelProxyRefused,
      refusalTarget(provider, session, run, CloudAgents.Audit.reasonName(reason)),
      CloudAgents.Audit.OutFailure,
      reason,
      CloudAgents.Audit.MechModelProxyToken
    )
  }
  return outcomeOf(effective, provider, wait)
}

/// The refusal that stands for a refused route or header before any token is read.
func refuseEarly(code: in String, provider: in String): ModelAuthOutcome {
  return refuse(code, provider, None)
}

func unavailable(what: in String, provider: in String, info: in Option[CloudAgents.PgStore.RunModelTokens.TokenInfo]): ModelAuthOutcome {
  println("ERROR: model-auth: " + what)
  return refuse("unavailable", provider, info)
}

func allowOutcome(key: in String): ModelAuthOutcome {
  return ModelAuthOutcome(
    allowed = true, status = 200, code = "", body = "", shouldRetry = false, retryAfterSeconds = 0, upstreamKey = key
  )
}

/// Map a `takeRequestSlot` outcome that is not `taken` to a refusal code.
pub func slotRefusalCode(outcome: in String): String {
  if outcome == CloudAgents.PgStore.ModelCaps.slotCap {
    return "throttled"
  }
  if outcome == CloudAgents.PgStore.ModelCaps.slotRevoked {
    return "revoked"
  }
  if outcome == CloudAgents.PgStore.ModelCaps.slotExpired {
    return "expired"
  }
  return "unauthenticated"
}

/// The refusal code for a hand-off token's state (`HandoffTokens.stateById`), or "" when it is live.
pub func handoffStateCode(state: in String): String {
  if state == "live" {
    return ""
  }
  if state == "expired" {
    return "expired"
  }
  if state == "minter_inactive" {
    return "minter_inactive"
  }
  // revoked, or a token that no longer exists: the run's authority is gone.
  return "revoked"
}

/// The hand-off token id of a synthetic owner `handoff:<id>`.
pub func handoffTokenIdOf(userId: in String): String {
  return userId.substring(8, userId.length.toInt() - 8)
}

/// Decide one request with `configuredSecret` as the front secret. Never throws.
pub func decideWith(input: in AuthInput, configuredSecret: in String): ModelAuthOutcome {
  val provider = input.provider
  if not CloudAgents.ModelProxy.frontSecretOk(configuredSecret, input.frontSecret) {
    // Not an agent: a deployment mistake or a probe of the control network. No row (an agent cannot reach this),
    // one log line, nothing about the request.
    println("AUDIT model_proxy decision=\"refuse\" code=\"front_secret\"")
    return outcomeOf("front_secret", provider, 0)
  }
  match CloudAgents.ModelProxy.checkRoute(provider, input.method, input.uri) {
    case Ok(_) -> ()
    case Err(code) -> return refuseEarly(code, provider)
  }
  var names: slice[String] = input.presentHeaders
  match CloudAgents.ModelProxy.checkHeaders(provider, names) {
    case Ok(_) -> ()
    case Err(code) -> return refuseEarly(code, provider)
  }
  val token = match CloudAgents.ModelProxy.tokenFromHeader(provider, input.credential) {
    case Ok(t) -> t
    case Err(code) -> return refuseEarly(code, provider)
  }
  // 3. The token.
  val info = match CloudAgents.PgStore.RunModelTokens.lookup(token) {
    case Ok(Some(i)) -> i
    case Ok(None) -> return refuseEarly("unauthenticated", provider)
    case Err(e) -> return unavailable("token lookup failed: " + errText(e), provider, None)
  }
  val seen: Option[CloudAgents.PgStore.RunModelTokens.TokenInfo] = Some(value = info)
  // 4. The token's life.
  if info.provider != provider {
    return refuse("not_allowed", provider, seen)
  }
  val sc = CloudAgents.Scope.TenantScope(tenantId = info.tenantId, userId = info.userId)
  val currentRun = match CloudAgents.PgStore.Sessions.currentRunSeq(info.sessionId, sc) {
    case Ok(r) -> r
    case Err(e) -> return unavailable("session state unreadable: " + errText(e), provider, seen)
  }
  val running = match currentRun {
    case Some(_) -> true
    case None -> false
  }
  val currentSeq = match currentRun {
    case Some(n) -> n
    case None -> -1
  }
  val verdict = CloudAgents.RunModelTokens.decide(info.state, info.runSeq, running, currentSeq)
  if verdict != "ok" {
    return refuse(verdict, provider, seen)
  }
  val gate = CloudAgents.PgStore.Freezes.gate(info.tenantId, info.userId)
  if not gate.allowed {
    return refuse(if gate.frozen { "frozen" } else { "unavailable" }, provider, seen)
  }
  if not CloudAgents.Handoff.isHandoffUserId(info.userId) {
    // Only a hand-off token's runs are minted a model token; anything else is not an owner this service serves.
    return refuse("not_allowed", provider, seen)
  }
  val handoffState = match CloudAgents.PgStore.HandoffTokens.stateById(info.tenantId, handoffTokenIdOf(info.userId)) {
    case Ok(s) -> s
    case Err(e) -> return unavailable("hand-off token state unreadable: " + errText(e), provider, seen)
  }
  val handoffCode = handoffStateCode(handoffState)
  if handoffCode.length.toInt() > 0 {
    return refuse(handoffCode, provider, seen)
  }
  // 5. The key. Decrypted for this request only; no cache.
  val keyName = CloudAgents.RunModelTokens.keyNameForProvider(provider)
  if not CloudAgents.ModelProxy.scopeAllows(info.keyNames, keyName) {
    return refuse("not_allowed", provider, seen)
  }
  val upstreamKey = match CloudAgents.PgStore.TenantModelCredentials.modelCredentialValue(sc, keyName) {
    case Ok(Some(k)) -> k
    case Ok(None) -> return refuse("no_model_credential", provider, seen)
    case Err(_) -> {
      // The error is never printed: it is about a ciphertext.
      println("ERROR: model-auth: a stored organisation key could not be read")
      return refuse("model_credential_unreadable", provider, seen)
    }
  }
  if upstreamKey.length.toInt() == 0 or not Web.isSafeHeaderValue(upstreamKey) {
    return refuse("model_credential_unreadable", provider, seen)
  }
  // 6. The caps, as docs of CloudAgents.PgStore.ModelCaps describe. The token is "used" once a request has been
  // ACCEPTED, so the order is: re-check the daily run caps for as long as the token is unused (every request until
  // one is accepted), take the request slot, and only then claim the first use and write its audit row. A claim that
  // is consumed before the slot step (the old order) could be lost to a slot failure, leaving no first-use row
  // (#1470); a claim consumed before the re-check could be lost to a crash, leaving the run uncapped (#1467).
  val unused = not info.firstUsed
  if unused {
    val capsRefusal = match CloudAgents.PgStore.ModelCaps.checkRunCaps(info.tenantId, info.userId, true) {
      case Ok(c) -> c.verdict
      case Err(e) -> {
        println("ERROR: model-auth: run caps could not be counted, refusing: " + errText(e))
        "error"
      }
    }
    if capsRefusal.length.toInt() > 0 {
      match CloudAgents.PgStore.RunModelTokens.revokeToken(token, CloudAgents.RunModelTokens.reasonRunCap) {
        case Ok(_) -> ()
        case Err(e) -> println("ERROR: model-auth: the over-cap token could not be revoked: " + errText(e))
      }
      return refuse("throttled", provider, seen)
    }
  }
  val slot = match CloudAgents.PgStore.ModelCaps.takeRequestSlot(token, CloudAgents.PgStore.ModelCaps.requestsPerRunCap()) {
    case Ok(s) -> s
    case Err(e) -> return unavailable("request slot could not be taken: " + errText(e), provider, seen)
  }
  if slot.outcome != CloudAgents.PgStore.ModelCaps.slotTaken {
    return refuse(slotRefusalCode(slot.outcome), provider, seen)
  }
  // The request is accepted. The claim is the proof of the first accepted request: exactly one concurrent caller wins it
  // and writes the audit row. A claim that fails is logged and the request goes ahead (its slot is counted, and the
  // caps were re-checked above); the token stays unclaimed, so the next accepted request claims it and writes the row.
  var wonFirstUse = false
  if unused {
    match CloudAgents.PgStore.ModelCaps.claimFirstUse(token) {
      case Ok(b) -> {
        wonFirstUse = b
      }
      case Err(e) -> println("ERROR: model-auth: first use could not be recorded, the next request will retry: " + errText(e))
    }
  }
  // 7. Allowed.
  println(
    "AUDIT model_proxy decision=\"allow\" provider=\"" + clean(provider) + "\" " + tokenSeen(info) + " name=\"" + clean(keyName) +
      "\" count=\"" + toString(slot.requestCount) + "\""
  )
  if wonFirstUse {
    CloudAgents.SecurityEvents.recordWithMechanism(
      info.tenantId,
      info.userId,
      CloudAgents.Audit.ActModelProxyFirstUse,
      "session:" + info.sessionId + " run:" + toString(info.runSeq) + " provider:" + provider + " org:" + info.tenantId + " name:" + keyName,
      CloudAgents.Audit.OutSuccess,
      CloudAgents.Audit.RsNone,
      CloudAgents.Audit.MechModelProxyToken
    )
  }
  return allowOutcome(upstreamKey)
}

/// Decide one request with the front secret from the environment.
pub func authorizeRequest(input: in AuthInput): ModelAuthOutcome {
  return decideWith(input, Std.Environment.getVarOrDefault(frontSecretVar, ""))
}

/// The `/healthz` answer: "" when healthy, otherwise why not. The database must answer and `ENCRYPTION_KEY` must be
/// usable; an unset front secret is NOT unhealthy (every `/authorize` is then refused, which is the documented
/// way the feature is off).
pub func healthProblem(): String {
  if not CloudAgents.Crypto.isConfigured() {
    return "ENCRYPTION_KEY is not configured"
  }
  return match CloudAgents.PgStore.RunModelTokens.lookupByHash("0000000000000000000000000000000000000000000000000000000000000000") {
    case Ok(_) -> ""
    case Err(_) -> "the database is not reachable"
  }
}

/// The startup banner: whether the service will authorise anything, never a value.
pub func startupBanner(secret: in String): String {
  if secret.length.toInt() == 0 {
    return "NOTE: model-auth: " + frontSecretVar + " is not set, every /authorize is refused (the model proxy is off)"
  }
  if secret.length.toInt() < CloudAgents.ModelProxy.frontSecretMinLength() {
    return "WARNING: model-auth: " + frontSecretVar + " is shorter than " + toString(CloudAgents.ModelProxy.frontSecretMinLength()) +
      " characters, every /authorize is refused"
  }
  return "NOTE: model-auth: authorising requests from a model proxy that presents the front secret"
}
