//! CloudAgents.PlatformMint: the client of the platform's runner-token route
//! (testamur `docs/specs/runner-tokens.md`, `POST /api/runner-tokens`).
//!
//! A run's repository token can come from the platform instead of from an App key cloud-agents holds:
//! this package asks the platform for one token restricted to the session's repositories and one of
//! three fixed permission profiles, and maps what comes back to an outcome the broker can act on.
//! Nothing here reads a database or logs a key or a token.
//!
//! **The outcome is decided by the body's `error` code, never by the bare status.** A `404` is
//! "try the next source" only with `{"error":"not_covered"}`, and a `503` only with
//! `{"error":"unavailable"}`; the same statuses from a proxy or a misconfigured URL are a refusal, so a
//! wrong address is a visible stop and not a quiet downgrade to a broader credential. Only a transport
//! failure (the platform could not be reached at all, or timed out) counts as unavailable without a body.
//!
//! The port is a seam: tests drive the mapping with a fake, and `RealPlatformPort` is a bounded
//! synchronous POST (5 s including the body, a 64 KiB response cap, redirects off) that reports the
//! status and body of ANY reply, because the error code is in the body of a non-2xx.
@runtime_checked
package CloudAgents.PlatformMint

import Std.Core
import Std.Json
import CloudAgents.GitHubApp
import CloudAgents.IngressRegistry
import CloudAgents.RunnerCredentials
import extern System.Environment as Env
import extern System.String as DotNetString

/// The deployment's platform base URL, `CLOUD_AGENTS_PLATFORM_URL`; "" when unset or unusable (the
/// platform step is then skipped, never an error). Normalised like the ingress URL: http or https, a host,
/// no user-info, query or fragment. Plain http is used only for loopback: the request carries the `mint` key
/// and the reply a repository token.
pub func configuredUrl(): String {
  val raw = Env.GetEnvironmentVariable("CLOUD_AGENTS_PLATFORM_URL")
  if DotNetString.IsNullOrEmpty(raw) {
    return ""
  }
  return usableUrl(raw)
}

func usableUrl(raw: in String): String {
  val url = CloudAgents.IngressRegistry.normalizeUrl(raw)
  if url.startsWith("https://") {
    return url
  }
  for host in ["http://127.0.0.1", "http://localhost"] {
    if url == host or url.startsWith(host + ":") or url.startsWith(host + "/") {
      return url
    }
  }
  return ""
}

/// Whether `CLOUD_AGENTS_PLATFORM_URL` is set to something unusable, so the startup banner can say so.
pub func urlSettingInvalid(): Bool {
  val raw = Env.GetEnvironmentVariable("CLOUD_AGENTS_PLATFORM_URL")
  if DotNetString.IsNullOrEmpty(raw) {
    return false
  }
  return usableUrl(raw).length.toInt() == 0
}

/// Whether `key` may be stored and sent: an opaque bearer, 1 to 4096 printable ASCII characters, no
/// whitespace (it ends up in an HTTP header).
pub func isValidKey(key: in String): Bool {
  return CloudAgents.IngressRegistry.isValidKey(key)
}

/// The route's path, appended to the normalised base URL.
pub val routePath = "/api/runner-tokens"

/// Where to ask and with what: the platform's base URL and the tenant's stored `mint` key.
pub record PlatformSource {
  pub baseUrl: String
  pub key: String
}

/// The status of a reply that was cut off for exceeding the size cap: something answered, so it is a
/// refusal and never "the platform could not be reached".
pub val oversizedStatus: Int = -1

/// One platform reply, whatever its status. Status 0: the request never completed (not reachable, a
/// timeout). `body` is the response text, "" when there is none.
pub record PlatformReply {
  pub status: Int
  pub body: String
}

/// The one call this client makes. The key is the bearer; implementations never put it in an error.
pub interface PlatformPort {
  func post(url: in String, key: in String, body: in String): PlatformReply
}

/// How a request for a token ended.
pub union PlatformOutcome {
  /// A token restricted to `repos` (owner/name), with the profile's `permissions` (JSON).
  case PlatformMinted(token: String, expiresAt: String, installationId: String, permissions: String, repos: slice[String])
  /// The platform has no runner App on a repository, or the installation is not this tenant's: the
  /// broker moves on to the next source.
  case PlatformNotCovered
  /// The platform could not be asked (unreachable, timed out) or said it is unavailable: the broker
  /// moves on to the next source unless the tenant or the deployment forbids a fallback.
  case PlatformUnavailable(reason: String)
  /// Anything else: a revoked or wrong-scope key, a rate limit, a refused mint, a reply that does not
  /// check out, an address that answers like something else. The run is refused, with this fixed message.
  case PlatformRefused(message: String)
}

/// The profile name for a permission object, or "" when the platform has no profile for it (the broker
/// then skips the platform for that mint). Exact comparison against the three sets the platform serves.
pub func profileOf(permissions: in String, runJson: in String, readJson: in String, pushJson: in String): String {
  if permissions == runJson {
    return "run"
  }
  if permissions == readJson {
    return "read"
  }
  if permissions == pushJson {
    return "push"
  }
  return ""
}

/// The request body: `{"repos":["owner/name",...],"profile":"run"}`. `refs` were validated by
/// `RunnerCredentials.planRepos`, so they carry only GitHub's name characters.
pub func requestJson(refs: in slice[String], profile: in String): String {
  var acc = ""
  var i = 0
  while i < refs.length {
    acc = acc + (if i > 0 { "," } else { "" }) + "\"" + refs[i] + "\""
    i = i + 1
  }
  return "{\"repos\":[" + acc + "],\"profile\":\"" + profile + "\"}"
}

func stringProp(root: in Std.Json.JsonElement, name: in String): String {
  return match Std.Json.tryGetProperty(root, name) {
    case Some(el) -> if Std.Json.valueKind(el) == 3 { Std.Json.getString(el) } else { "" }
    case None -> ""
  }
}

/// The `error` code of a reply body, "" when the body is not a JSON object with a string `error`.
pub func errorCodeOf(body: in String): String {
  val doc = match Std.Json.tryParseJson(body) {
    case Ok(d) -> d
    case Err(_) -> return ""
  }
  defer {
    Std.Json.disposeJson(doc)
  }
  val root = Std.Json.rootElement(doc)
  if Std.Json.valueKind(root) != 1 {
    return ""
  }
  return stringProp(root, "error")
}

func refused(why: in String): PlatformOutcome {
  return PlatformRefused(message = "the platform did not give this run a repository token (" + why + ")")
}

/// The repositories a reply names, as lower-cased `owner/name`; None when the field is missing or is
/// not an array of strings.
func reposOf(root: in Std.Json.JsonElement): Option[slice[String]] {
  val arr = match Std.Json.tryGetProperty(root, "repos") {
    case Some(a) -> a
    case None -> return None
  }
  if Std.Json.valueKind(arr) != 2 {
    return None
  }
  var names: slice[String] = []
  var cur = Std.Json.enumerateArray(arr)
  while Std.Json.arrayMoveNext(cur) {
    val el = Std.Json.arrayCurrent(cur)
    if Std.Json.valueKind(el) != 3 {
      return None
    }
    names = names.append(Std.Json.getString(el).toLower())
  }
  return Some(value = names)
}

/// Whether `x`, lower-cased, is one of `names` lower-cased.
func namesRepo(names: in slice[String], x: in String): Bool {
  var i = 0
  while i < names.length {
    if names[i].toLower() == x.toLower() {
      return true
    }
    i = i + 1
  }
  return false
}

/// Whether every name of `of` is in `names`.
func allNamed(names: in slice[String], of: in slice[String]): Bool {
  var i = 0
  while i < of.length {
    if not namesRepo(names, of[i]) {
      return false
    }
    i = i + 1
  }
  return true
}

/// Whether the reply names exactly the repositories asked for, compared as sets: case and repeats do not
/// matter, so a reply that repeats one name to stand in for another is refused (#1514).
func sameRepos(got: in slice[String], asked: in slice[String]): Bool {
  return allNamed(got, asked) and allNamed(asked, got)
}

func isDigits(s: in String): Bool {
  if s.length.toInt() == 0 {
    return false
  }
  var i = 0
  while i < s.length.toInt() {
    val c = s.codeUnitAt(i)
    if c < 48 or c > 57 {
      return false
    }
    i = i + 1
  }
  return true
}

/// A 2xx reply body, checked against what was asked: a token, an expiry that is in the future and within
/// the hour GitHub grants, an installation id of digits, and exactly the requested repositories. Anything
/// else is a refusal; the caller revokes a token it holds but will not use (`tokenOf` finds it).
func checkMinted(body: in String, askedRefs: in slice[String], permissions: in String, nowSeconds: in Long): PlatformOutcome {
  val doc = match Std.Json.tryParseJson(body) {
    case Ok(d) -> d
    case Err(_) -> return refused("the reply was not JSON")
  }
  defer {
    Std.Json.disposeJson(doc)
  }
  val root = Std.Json.rootElement(doc)
  if Std.Json.valueKind(root) != 1 {
    return refused("the reply was not a JSON object")
  }
  val token = stringProp(root, "token")
  val expiresAt = stringProp(root, "expiresAt")
  val installationId = stringProp(root, "installationId")
  if token.length.toInt() == 0 or expiresAt.length.toInt() == 0 {
    return refused("the reply carried no token or expiry")
  }
  if not isDigits(installationId) {
    return refused("the reply carried no installation id")
  }
  if not CloudAgents.RunnerCredentials.tokenExpiryAcceptable(expiresAt, nowSeconds) {
    return refused("the reply carried an expiry that is not within the hour")
  }
  val got = match reposOf(root) {
    case Some(r) -> r
    case None -> return refused("the reply did not name its repositories")
  }
  if not sameRepos(got, askedRefs) {
    return refused("the reply named other repositories than were asked for")
  }
  return PlatformMinted(
    token = token, expiresAt = expiresAt, installationId = installationId, permissions = permissions, repos = askedRefs
  )
}

/// Map one reply to an outcome (the module doc). 2xx: the reply is checked. Non-2xx: the body's `error`
/// code decides, and only `not_covered` (404) and `unavailable` (503) let the broker move on.
pub func mapReply(
  reply: in PlatformReply, askedRefs: in slice[String], permissions: in String, nowSeconds: in Long
): PlatformOutcome {
  if reply.status == 0 {
    return PlatformUnavailable(reason = "the platform could not be reached")
  }
  if reply.status == oversizedStatus {
    return refused("the reply was larger than the platform ever sends")
  }
  if reply.status == 200 {
    return checkMinted(reply.body, askedRefs, permissions, nowSeconds)
  }
  val code = errorCodeOf(reply.body)
  if reply.status == 404 and code == "not_covered" {
    return PlatformNotCovered
  }
  if reply.status == 503 and code == "unavailable" {
    return PlatformUnavailable(reason = "the platform reported itself unavailable")
  }
  if reply.status == 401 or reply.status == 403 {
    return refused("the platform rejected the stored key (" + toString(reply.status) + "); it may be revoked or not a mint key")
  }
  if reply.status == 429 {
    return refused("the platform rate limited this tenant (429)")
  }
  if reply.status == 502 and code == "mint_failed" {
    return refused("the platform could not mint the token (502)")
  }
  return refused("unexpected platform answer " + toString(reply.status))
}

/// Ask the platform for one token for `askedRefs` (owner/name) with the permission object `permissions`
/// (which `profile` names). The key goes only in the bearer header.
pub func mint(
  port: in PlatformPort,
  github: in CloudAgents.GitHubApp.GitHubPort,
  src: in PlatformSource,
  askedRefs: in slice[String],
  profile: in String,
  permissions: in String,
  nowSeconds: in Long
): PlatformOutcome {
  val reply = port.post(src.baseUrl + routePath, src.key, requestJson(askedRefs, profile))
  val outcome = mapReply(reply, askedRefs, permissions, nowSeconds)
  match outcome {
    case PlatformRefused(_) -> {
      // A 2xx whose token we will not use: it exists at GitHub, so revoke it rather than leave it live.
      val stray = strayTokenOf(reply)
      if stray.length.toInt() > 0 {
        val _ = CloudAgents.GitHubApp.revokeToken(github, stray)
      }
    }
    case _ -> ()
  }
  return outcome
}

/// The token of a 2xx reply body that `checkMinted` refused, "" when there is none: the caller revokes it
/// at GitHub (`DELETE /installation/token`, authenticated by the token itself) rather than leave a live
/// token unused.
pub func strayTokenOf(reply: in PlatformReply): String {
  if reply.status != 200 {
    return ""
  }
  val doc = match Std.Json.tryParseJson(reply.body) {
    case Ok(d) -> d
    case Err(_) -> return ""
  }
  defer {
    Std.Json.disposeJson(doc)
  }
  val root = Std.Json.rootElement(doc)
  if Std.Json.valueKind(root) != 1 {
    return ""
  }
  return stringProp(root, "token")
}

// ─── The real port ───────────────────────────────────────────────────────────
// System.Net.Http through externs: the status and body of ANY reply are needed (the error code is in the
// body of a non-2xx), which HttpWebRequest hides behind an exception. The cancellation source bounds the
// whole call, body included (the response is buffered under it); the buffer cap bounds the size.
extern type NetClient = "System.Net.Http.HttpClient"
extern type NetHandler = "System.Net.Http.HttpMessageHandler"
extern type NetMessage = "System.Net.Http.HttpRequestMessage"
extern type NetReply = "System.Net.Http.HttpResponseMessage"
extern type NetMethod = "System.Net.Http.HttpMethod"
extern type NetContent = "System.Net.Http.HttpContent"
extern type NetStringContent = "System.Net.Http.StringContent"
extern type NetHeaders = "System.Net.Http.Headers.HttpRequestHeaders"
extern type NetStream = "System.IO.Stream"
extern type NetReader = "System.IO.StreamReader"
extern type NetEncoding = "System.Text.Encoding"
extern type NetCts = "System.Threading.CancellationTokenSource"
extern type NetToken = "System.Threading.CancellationToken"

@externTarget("System.Net.Http.HttpClientHandler..ctor")
func newHandler(): NetHandler = ()

@externInstance
@externTarget("System.Net.Http.HttpClientHandler.set_AllowAutoRedirect")
func setNoRedirect(h: in NetHandler, allow: in Bool): Unit = ()

@externTarget("System.Net.Http.HttpClient..ctor")
func newClient(h: in NetHandler): NetClient = ()

@externInstance
@externTarget("System.Net.Http.HttpClient.set_MaxResponseContentBufferSize")
func setMaxBuffer(c: in NetClient, bytes: in Long): Unit = ()

@externInstance
@externTarget("System.Net.Http.HttpClient.Send")
func sendWith(c: in NetClient, m: in NetMessage, t: in NetToken): NetReply = ()

@externTarget("System.Net.Http.HttpMethod.get_Post")
func methodPost(): NetMethod = ()

@externTarget("System.Net.Http.HttpRequestMessage..ctor")
func newMessage(method: in NetMethod, url: in String): NetMessage = ()

@externInstance
@externTarget("System.Net.Http.HttpRequestMessage.get_Headers")
func headersOf(m: in NetMessage): NetHeaders = ()

@externInstance
@externTarget("System.Net.Http.Headers.HttpHeaders.TryAddWithoutValidation")
func addHeader(h: in NetHeaders, name: in String, value: in String): Bool = false

@externInstance
@externTarget("System.Net.Http.HttpRequestMessage.set_Content")
func setContent(m: in NetMessage, c: in NetContent): Unit = ()

@externTarget("System.Net.Http.StringContent..ctor")
func newStringContent(text: in String, enc: in NetEncoding, mediaType: in String): NetContent = ()

@externTarget("System.Text.Encoding.get_UTF8")
func utf8Encoding(): NetEncoding = ()

@externInstance
@externTarget("System.Net.Http.HttpResponseMessage.get_StatusCode")
func statusOf(r: in NetReply): Int = 0

@externInstance
@externTarget("System.Net.Http.HttpResponseMessage.get_Content")
func contentOf(r: in NetReply): NetContent = ()

@externInstance
@externTarget("System.Net.Http.HttpContent.ReadAsStream")
func streamOf(c: in NetContent): NetStream = ()

@externTarget("System.IO.StreamReader..ctor")
func newReader(s: in NetStream): NetReader = ()

@externInstance
@externTarget("System.IO.StreamReader.ReadToEnd")
func readAll(r: in NetReader): String = ""

@externTarget("System.Threading.CancellationTokenSource..ctor")
func newCts(millis: in Int): NetCts = ()

@externInstance
@externTarget("System.Threading.CancellationTokenSource.get_Token")
func tokenOfCts(c: in NetCts): NetToken = ()

@externInstance
@externTarget("System.IDisposable.Dispose")
func disposeReply(r: in NetReply): Unit = ()

@externInstance
@externTarget("System.IDisposable.Dispose")
func disposeClient(c: in NetClient): Unit = ()

@externInstance
@externTarget("System.IDisposable.Dispose")
func disposeMessage(m: in NetMessage): Unit = ()

@externInstance
@externTarget("System.IDisposable.Dispose")
func disposeCts(c: in NetCts): Unit = ()

val maxResponseBytes = 65536
val callTimeoutMillis = 5000
val userAgent = "cloud-agents-platform-mint"

/// The real port: one POST to the configured platform, bounded as the module doc says. A transport
/// failure or a timeout is status 0 and an oversized response `oversizedStatus`. The key is sent only in the Authorization
/// header and appears in no error.
pub record RealPlatformPort {
}

impl PlatformPort for RealPlatformPort {
  func post(url: in String, key: in String, body: in String): PlatformReply {
    return try {
      val handler = newHandler()
      setNoRedirect(handler, false)
      val client = newClient(handler)
      defer {
        // Disposes the handler too.
        disposeClient(client)
      }
      setMaxBuffer(client, maxResponseBytes.toLong())
      val message = newMessage(methodPost(), url)
      defer {
        disposeMessage(message)
      }
      val _h1 = addHeader(headersOf(message), "Authorization", "Bearer " + key)
      val _h2 = addHeader(headersOf(message), "User-Agent", userAgent)
      setContent(message, newStringContent(body, utf8Encoding(), "application/json"))
      val cts = newCts(callTimeoutMillis)
      defer {
        disposeCts(cts)
      }
      val reply = sendWith(client, message, tokenOfCts(cts))
      defer {
        disposeReply(reply)
      }
      val status = statusOf(reply)
      val text = readAll(newReader(streamOf(contentOf(reply))))
      PlatformReply(status = status, body = text)
    } catch Bug as b {
      // HttpClient reports the buffer cap only through its message.
      PlatformReply(status = if b.message.contains("maximum buffer size") { oversizedStatus } else { 0 }, body = "")
    }
  }
}
