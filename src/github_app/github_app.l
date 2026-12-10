//! CloudAgents.GitHubApp — the platform's GitHub App identity (docs/runner-credentials.md):
//! RS256 App JWTs and per-run installation tokens restricted to a session's repositories.
//!
//! The private key is read from the environment, held only in the process, and used for
//! one thing: signing a nine-minute JWT. The JWT and the installation token are never
//! logged, returned in an error, stored or put in a message: every error text here is
//! built from a status code and fixed words.
//!
//! GitHub is reached through the `GitHubPort` seam, so every branch (no installation,
//! repositories not covered, suspended, rate limited, transport failure) runs against a
//! fake in the tests; `RealGitHubPort` is the only code that touches the network.
@runtime_checked
package CloudAgents.GitHubApp

import Std.Core
import CloudAgents.Auth
import CloudAgents.GitHubApi
import CloudAgents.RunnerCredentials
import extern System.Environment as Env
import extern System.String as DotNetString

// ─── BCL bindings ────────────────────────────────────────────────────────────
extern type Rsa = "System.Security.Cryptography.RSA"

extern type HashName = "System.Security.Cryptography.HashAlgorithmName"

extern type SigPadding = "System.Security.Cryptography.RSASignaturePadding"

extern type HostEncoding = "System.Text.Encoding"

@externTarget("System.Security.Cryptography.RSA.Create")
func rsaCreate(): Rsa = ()

@externTarget("System.Security.Cryptography.RSA.Create")
func rsaCreateSized(bits: in Int): Rsa = ()

// RSA.ImportFromPem takes a ReadOnlySpan<char>, which an extern binding cannot name
// (a `String` binding fails with "Method not found"), so the PEM is turned into the
// XML form `FromXmlString(String)` takes (`pemToXml` below).
@externInstance
@externTarget("System.Security.Cryptography.RSA.FromXmlString")
func rsaFromXml(key: in Rsa, xml: in String): Unit = ()

@externTarget("System.Convert.ToHexString")
func toHexUpper(b: in slice[Byte]): String = ""

@externTarget("System.Convert.FromHexString")
func fromHex(s: in String): slice[Byte] = []

@externInstance
@externTarget("System.Security.Cryptography.RSA.ExportRSAPrivateKeyPem")
func rsaExportPem(key: in Rsa): String = ""

@externInstance
@externTarget("System.Security.Cryptography.RSA.SignData")
func rsaSignData(key: in Rsa, data: in slice[Byte], hash: in HashName, padding: in SigPadding): slice[Byte] = []

@externInstance
@externTarget("System.Security.Cryptography.RSA.VerifyData")
func rsaVerifyData(key: in Rsa, data: in slice[Byte], sig: in slice[Byte], hash: in HashName, padding: in SigPadding): Bool = false

@externTarget("System.Security.Cryptography.HashAlgorithmName.get_SHA256")
func hashSha256(): HashName = ()

@externTarget("System.Security.Cryptography.RSASignaturePadding.get_Pkcs1")
func paddingPkcs1(): SigPadding = ()

@externInstance
@externTarget("System.IDisposable.Dispose")
func rsaDispose(key: in Rsa): Unit = ()

@externTarget("System.Convert.ToBase64String")
func toBase64(b: in slice[Byte]): String = ""

@externTarget("System.Convert.FromBase64String")
func fromBase64(s: in String): slice[Byte] = []

@externTarget("System.Text.Encoding.get_UTF8")
func utf8(): HostEncoding = ()

@externInstance
@externTarget("System.Text.Encoding.GetBytes")
func encGetBytes(enc: in HostEncoding, s: in String): slice[Byte] = []

@externInstance
@externTarget("System.Text.Encoding.GetString")
func encGetString(enc: in HostEncoding, b: in slice[Byte]): String = ""

// ─── Base64url ───────────────────────────────────────────────────────────────
/// base64url without padding (RFC 7515).
pub func base64Url(bytes: in slice[Byte]): String {
  return toBase64(bytes).replace("+", "-").replace("/", "_").replace("=", "")
}

pub func base64UrlOfText(s: in String): String {
  return base64Url(encGetBytes(utf8(), s))
}

func fromBase64Url(s: in String): slice[Byte] {
  var t = s.replace("-", "+").replace("_", "/")
  val rem = t.length.toInt() % 4
  if rem == 2 {
    t = t + "=="
  } else if rem == 3 {
    t = t + "="
  }
  return fromBase64(t)
}

// ─── Configuration ───────────────────────────────────────────────────────────
/// The App's identity: its id and its private key (PEM). Held in memory only.
pub record AppConfig {
  pub appId: String
  pub keyPem: String
}

func envOr(name: in String): String {
  val v = Env.GetEnvironmentVariable(name)
  if DotNetString.IsNullOrEmpty(v) {
    return ""
  }
  return v
}

/// The key as PEM text from `CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY` (PEM, newlines or the
/// two-character `\n` an env file may carry) or `CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY_B64`.
pub func pemFromSettings(pemSetting: in String, b64Setting: in String): Result[String, String] {
  if pemSetting.length.toInt() > 0 {
    return Ok(value = pemSetting.replace("\\n", "\n"))
  }
  if b64Setting.length.toInt() > 0 {
    return try {
      Ok(value = encGetString(utf8(), fromBase64(b64Setting.trim())))
    } catch Bug as b {
      Err(error = "CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY_B64 is not valid base64")
    }
  }
  return Ok(value = "")
}

/// Whether the settings configure the App: Ok(None) when neither the id nor a key is set
/// (App tokens are off), Err when the configuration is half done or malformed (reported
/// at startup and counted as not configured), Ok(Some) when both are present and well
/// formed. The key's validity is checked by `loadKey`, not here.
pub func configFrom(appId: in String, pemSetting: in String, b64Setting: in String): Result[Option[AppConfig], String] {
  val pem = pemFromSettings(pemSetting, b64Setting)?
  val id = appId.trim()
  if id.length.toInt() == 0 and pem.length.toInt() == 0 {
    return Ok(value = None)
  }
  if id.length.toInt() == 0 {
    return Err(error = "CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY is set but CLOUD_AGENTS_GITHUB_APP_ID is not")
  }
  if pem.length.toInt() == 0 {
    return Err(error = "CLOUD_AGENTS_GITHUB_APP_ID is set but no CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY(_B64) is")
  }
  if not CloudAgents.RunnerCredentials.isValidAppId(id) {
    return Err(error = "CLOUD_AGENTS_GITHUB_APP_ID is not a valid App id")
  }
  return Ok(value = Some(value = AppConfig(appId = id, keyPem = pem)))
}

/// `configFrom` over the process environment.
pub func configFromEnv(): Result[Option[AppConfig], String] {
  return configFrom(
    envOr("CLOUD_AGENTS_GITHUB_APP_ID"),
    envOr("CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY"),
    envOr("CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY_B64")
  )
}

// ─── The App JWT ─────────────────────────────────────────────────────────────
// ─── PEM and DER: an RSA private key as the XML RSA.FromXmlString reads ──────
func hexVal(c: in Int): Int {
  if c >= 48 and c <= 57 {
    return c - 48
  }
  if c >= 65 and c <= 70 {
    return c - 55
  }
  if c >= 97 and c <= 102 {
    return c - 87
  }
  return -1
}

/// The byte at hex-character position `pos` (two characters), or -1 past the end.
func hexByte(hex: in String, pos: in Int): Int {
  if pos < 0 or pos + 2 > hex.length.toInt() {
    return -1
  }
  val hi = hexVal(hex.codeUnitAt(pos))
  val lo = hexVal(hex.codeUnitAt(pos + 1))
  if hi < 0 or lo < 0 {
    return -1
  }
  return hi * 16 + lo
}

/// One DER element: its tag, and where its content starts and how long it is, in
/// hex-character units (two per byte); `next` is where the element after it begins.
record Tlv {
  tag: Int
  start: Int
  len: Int
  next: Int
}

func badTlv(): Tlv {
  return Tlv(tag = -1, start = 0, len = 0, next = 0)
}

func readTlv(hex: in String, pos: in Int): Tlv {
  val tag = hexByte(hex, pos)
  val first = hexByte(hex, pos + 2)
  if tag < 0 or first < 0 {
    return badTlv()
  }
  var len = 0
  var headerBytes = 2
  if first < 128 {
    len = first
  } else {
    val n = first - 128
    if n < 1 or n > 3 {
      return badTlv()
    }
    var k = 0
    while k < n {
      val b = hexByte(hex, pos + 4 + k * 2)
      if b < 0 {
        return badTlv()
      }
      len = len * 256 + b
      k = k + 1
    }
    headerBytes = 2 + n
  }
  val start = pos + headerBytes * 2
  val finish = start + len * 2
  if finish > hex.length.toInt() {
    return badTlv()
  }
  return Tlv(tag = tag, start = start, len = len * 2, next = finish)
}

/// The content of an INTEGER at `hex[start .. start+len)` without its sign byte,
/// left-padded with zero bytes to at least `width` bytes.
func integerHex(hex: in String, t: in Tlv, width: in Int): String {
  var v = hex.substring(t.start, t.len)
  while v.length.toInt() > 2 and v.startsWith("00") {
    v = v.substring(2, v.length.toInt() - 2)
  }
  while v.length.toInt() < width * 2 {
    v = "00" + v
  }
  return v
}

func b64OfHex(h: in String): String {
  return toBase64(fromHex(h))
}

/// The Base64 body of a PEM: every line that is not a `-----` marker, joined.
func pemBody(pem: in String): String {
  val text = pem.replace("\r", "") + "\n"
  var body = ""
  var start = 0
  var i = 0
  while i < text.length.toInt() {
    if text.substring(i, 1) == "\n" {
      val line = text.substring(start, i - start).trim()
      if line.length.toInt() > 0 and not line.startsWith("-----") {
        body = body + line
      }
      start = i + 1
    }
    i = i + 1
  }
  return body
}

func hexOfBase64(body: in String): Option[String] {
  return try {
    Some(value = toHexUpper(fromBase64(body)))
  } catch Bug as b {
    None
  }
}

/// The DER of an RSA private key (PKCS#1 `RSA PRIVATE KEY`, or PKCS#8 `PRIVATE KEY`
/// wrapping one) as the `<RSAKeyValue>` XML `RSA.FromXmlString` reads. Err for anything
/// else; the error never carries key bytes.
pub func pemToXml(pem: in String): Result[String, String] {
  val bad = "the GitHub App private key could not be loaded (expected an RSA key in PEM form)"
  val body = pemBody(pem)
  if body.length.toInt() == 0 {
    return Err(error = bad)
  }
  val hex = match hexOfBase64(body) {
    case Some(h) -> h
    case None -> return Err(error = bad)
  }
  val outer = readTlv(hex, 0)
  if outer.tag != 48 {
    return Err(error = bad)
  }
  val version = readTlv(hex, outer.start)
  if version.tag != 2 {
    return Err(error = bad)
  }
  val second = readTlv(hex, version.next)
  var cursor = version.next
  if second.tag == 48 {
    // PKCS#8: AlgorithmIdentifier, then an OCTET STRING holding the PKCS#1 key.
    val octet = readTlv(hex, second.next)
    if octet.tag != 4 {
      return Err(error = bad)
    }
    val inner = readTlv(hex, octet.start)
    if inner.tag != 48 {
      return Err(error = bad)
    }
    val innerVersion = readTlv(hex, inner.start)
    if innerVersion.tag != 2 {
      return Err(error = bad)
    }
    cursor = innerVersion.next
  } else if second.tag != 2 {
    return Err(error = bad)
  }
  var ints: slice[Tlv] = []
  var c = cursor
  while ints.length.toInt() < 8 {
    val t = readTlv(hex, c)
    if t.tag != 2 {
      return Err(error = bad)
    }
    ints = ints.append(t)
    c = t.next
  }
  val modulus = integerHex(hex, ints[0], 0)
  val m = modulus.length.toInt() / 2
  if m < 128 {
    return Err(error = bad)
  }
  val half = (m + 1) / 2
  return Ok(
    value = "<RSAKeyValue><Modulus>" + b64OfHex(modulus) + "</Modulus><Exponent>" + b64OfHex(integerHex(hex, ints[1], 0)) +
      "</Exponent><P>" +
      b64OfHex(integerHex(hex, ints[3], half)) +
      "</P><Q>" +
      b64OfHex(integerHex(hex, ints[4], half)) +
      "</Q><DP>" +
      b64OfHex(integerHex(hex, ints[5], half)) +
      "</DP><DQ>" +
      b64OfHex(integerHex(hex, ints[6], half)) +
      "</DQ><InverseQ>" +
      b64OfHex(integerHex(hex, ints[7], half)) +
      "</InverseQ><D>" +
      b64OfHex(integerHex(hex, ints[2], m)) +
      "</D></RSAKeyValue>"
  )
}

func loadKey(pem: in String): Result[Rsa, String] {
  val xml = pemToXml(pem)?
  return try {
    val key = rsaCreate()
    rsaFromXml(key, xml)
    Ok(value = key)
  } catch Bug as b {
    Err(error = "the GitHub App private key could not be loaded (expected an RSA key in PEM form)")
  }
}

/// A signed App JWT for `appId` at `nowSeconds`: `header.claims.signature`, RS256. The
/// error never carries key material.
pub func signJwt(appId: in String, keyPem: in String, nowSeconds: in Long): Result[String, String] {
  if not CloudAgents.RunnerCredentials.isValidAppId(appId) {
    return Err(error = "not a valid GitHub App id")
  }
  val key = loadKey(keyPem)?
  return try {
    val signingInput = base64UrlOfText(CloudAgents.RunnerCredentials.jwtHeaderJson()) + "." +
      base64UrlOfText(CloudAgents.RunnerCredentials.jwtClaimsJson(appId, nowSeconds))
    val sig = rsaSignData(key, encGetBytes(utf8(), signingInput), hashSha256(), paddingPkcs1())
    rsaDispose(key)
    Ok(value = signingInput + "." + base64Url(sig))
  } catch Bug as b {
    Err(error = "signing the GitHub App JWT failed")
  }
}

func lastDot(s: in String): Int {
  var i = s.length.toInt() - 1
  while i >= 0 {
    if s.substring(i, 1) == "." {
      return i
    }
    i = i - 1
  }
  return -1
}

/// Whether `jwt` is a well-formed RS256 JWT whose signature verifies under the key in
/// `keyPem` (the public half is derived from it). Used by the startup self-check and the
/// tests.
pub func verifyJwt(jwt: in String, keyPem: in String): Bool {
  val dot2 = lastDot(jwt)
  if dot2 <= 0 {
    return false
  }
  val key = match loadKey(keyPem) {
    case Ok(k) -> k
    case Err(_) -> return false
  }
  return try {
    val signingInput = jwt.substring(0, dot2)
    val sig = fromBase64Url(jwt.substring(dot2 + 1, jwt.length.toInt() - dot2 - 1))
    val ok = rsaVerifyData(key, encGetBytes(utf8(), signingInput), sig, hashSha256(), paddingPkcs1())
    rsaDispose(key)
    ok
  } catch Bug as b {
    false
  }
}

/// A fresh RSA key of 2048 bits as PEM, for tests and the startup probe.
pub func generateKeyPem(): String {
  val key = rsaCreateSized(2048)
  val pem = rsaExportPem(key)
  rsaDispose(key)
  return pem
}

/// Sign a probe and verify it: does this key work? Err names the problem without key material.
pub func selfCheck(cfg: in AppConfig): Result[Unit, String] {
  val jwt = signJwt(cfg.appId, cfg.keyPem, 1700000000.toLong())?
  if not verifyJwt(jwt, cfg.keyPem) {
    return Err(error = "the GitHub App private key signs but does not verify")
  }
  return Ok(value = ())
}

// ─── GitHub, through a seam ──────────────────────────────────────────────────
/// The two calls the App flow makes. `jwt` is sent as the bearer. Err carries an error
/// text whose status (if any) `CloudAgents.GitHubApi.httpStatusOf` reads; it never
/// contains the bearer.
pub interface GitHubPort {
  func get(path: in String, jwt: in String): Result[String, String]
  func post(path: in String, jwt: in String, body: in String): Result[String, String]
  /// `DELETE path` authenticated by `bearer` (an installation token revoking itself).
  func delete(path: in String, bearer: in String): Result[String, String]
}

val apiBase = "https://api.github.com"

val appUserAgent = "cloud-agents-github-app"

val appTimeoutMillis = 15000

/// The real port: HTTPS to api.github.com only, no redirects, 2xx only, bounded.
pub record RealGitHubPort {
}

impl GitHubPort for RealGitHubPort {
  func get(path: in String, jwt: in String): Result[String, String] {
    return CloudAgents.GitHubApi.httpGetGitHubApi(apiBase + path, jwt, appUserAgent)
  }

  func post(path: in String, jwt: in String, body: in String): Result[String, String] {
    return CloudAgents.GitHubApi.httpPostJsonWithBearerTimeout(apiBase + path, body, jwt, appUserAgent, appTimeoutMillis)
  }

  func delete(path: in String, bearer: in String): Result[String, String] {
    return CloudAgents.GitHubApi.httpJsonWithBearer("DELETE", apiBase + path, "", bearer, appUserAgent, appTimeoutMillis)
  }
}

// ─── Minting ─────────────────────────────────────────────────────────────────
/// How a token request ended. `MintFailed.kind`: `no_installation` (the App is not
/// installed for the owner), `not_covered` (the installation does not cover a repository),
/// or `failed` (anything else: the run must not fall back on it).
pub union MintOutcome {
  case Minted(token: String, expiresAt: String, installationId: String)
  case MintFailed(kind: String, message: String)
}

func failed(kind: in String, message: in String): MintOutcome {
  return MintFailed(kind = kind, message = message)
}

/// A refusal text from a status only (never the response body or the error's own text).
func statusMessage(what: in String, status: in Int): String {
  if status == 401 {
    return what + ": GitHub rejected the App credentials (401); check the App id and the private key"
  }
  if status == 403 {
    return what + ": GitHub refused (403): the installation may be suspended or the App is rate limited"
  }
  if status == 429 {
    return what + ": GitHub rate limited the App (429)"
  }
  if status >= 500 {
    return what + ": GitHub answered " + toString(status)
  }
  if status == 0 {
    return what + ": GitHub could not be reached"
  }
  return what + ": unexpected GitHub status " + toString(status)
}

/// Revoke an installation token (`DELETE /installation/token`, authenticated by the token
/// itself). Best effort: the caller logs a failure; the token also dies at its expiry.
pub func revokeToken(port: in GitHubPort, token: in String): Result[Unit, String] {
  if token.length.toInt() == 0 {
    return Err(error = "no token to revoke")
  }
  match port.delete("/installation/token", token) {
    case Ok(_) -> return Ok(value = ())
    case Err(e) -> return Err(error = statusMessage("revoking the installation token", CloudAgents.GitHubApi.httpStatusOf(e)))
  }
}

/// Mint a token for the repositories of `plan` (which must be coverable) at `nowSeconds`:
/// find the installation of EVERY repository (a repository the App is not installed on, or
/// that belongs to another installation, is `not_covered`, decided before any token exists),
/// then ask for a token restricted to exactly those repositories and the minimum permissions.
/// A 422 on the mint is a failure, never coverage: GitHub also answers 422 for permissions
/// the App does not hold, and a misconfigured App must not silently degrade every run to the
/// user's own token. Anything GitHub returns is checked: the token must be present, be a
/// *selected-repositories* token and carry an expiry that is in the future and within the
/// hour GitHub grants.
pub func mintForRepos(
  port: in GitHubPort, cfg: in AppConfig, plan: in CloudAgents.RunnerCredentials.RepoPlan, nowSeconds: in Long
): MintOutcome {
  return mintForReposWith(port, cfg, plan, CloudAgents.RunnerCredentials.permissionsJson(), nowSeconds)
}

/// `mintForRepos` with an explicit permission object (JSON), for the hand-off paths that need a
/// narrower or different set than a normal run's (docs/runner-credentials.md "Hand-off runs").
pub func mintForReposWith(
  port: in GitHubPort,
  cfg: in AppConfig,
  plan: in CloudAgents.RunnerCredentials.RepoPlan,
  permissions: in String,
  nowSeconds: in Long
): MintOutcome {
  if not plan.coverable or plan.names.length.toInt() == 0 {
    return failed("not_covered", plan.reason)
  }
  val jwt = match signJwt(cfg.appId, cfg.keyPem, nowSeconds) {
    case Ok(j) -> j
    case Err(e) -> return failed("failed", e)
  }
  var installationId = ""
  var index = 0
  while index < plan.names.length.toInt() {
    val repoName = plan.names[index]
    val body = match port.get("/repos/" + plan.owner + "/" + repoName + "/installation", jwt) {
      case Ok(b) -> b
      case Err(e) -> {
        val status = CloudAgents.GitHubApi.httpStatusOf(e)
        if status == 404 {
          if index == 0 {
            return failed("no_installation", "the GitHub App is not installed on " + plan.owner + "/" + repoName)
          }
          return failed("not_covered", "the GitHub App is not installed on " + plan.owner + "/" + repoName)
        }
        return failed("failed", statusMessage("looking up the App installation", status))
      }
    }
    val id = CloudAgents.Auth.parseJsonNumber(body, "id")
    if id.length.toInt() == 0 {
      return failed("failed", "looking up the App installation: the response carried no installation id")
    }
    if installationId.length.toInt() == 0 {
      installationId = id
    } else if installationId != id {
      return failed("not_covered", "the session's repositories belong to more than one GitHub App installation")
    }
    index = index + 1
  }
  val mintPath = "/app/installations/" + installationId + "/access_tokens"
  val reply = match port.post(mintPath, jwt, CloudAgents.RunnerCredentials.mintRequestJsonWith(plan.names, permissions)) {
    case Ok(body) -> body
    case Err(e) -> {
      val status = CloudAgents.GitHubApi.httpStatusOf(e)
      if status == 422 {
        return failed(
          "failed",
          "minting the installation token: GitHub refused the request (422); the App may not hold the permissions requested (contents, pull requests, checks, metadata) or a repository is no longer accessible to it"
        )
      }
      if status == 404 {
        return failed("no_installation", "the GitHub App installation no longer exists")
      }
      return failed("failed", statusMessage("minting the installation token", status))
    }
  }
  val token = CloudAgents.Auth.parseJsonString(reply, "token")
  val expiresAt = CloudAgents.Auth.parseJsonString(reply, "expires_at")
  if token.length.toInt() == 0 or expiresAt.length.toInt() == 0 {
    return failed("failed", "minting the installation token: the response carried no token or expiry")
  }
  // A token that is not restricted to selected repositories would reach every repository
  // of the installation: never deliver it.
  if CloudAgents.Auth.parseJsonString(reply, "repository_selection") != "selected" {
    val _ = revokeToken(port, token)
    return failed("failed", "minting the installation token: GitHub did not restrict it to the requested repositories")
  }
  if not CloudAgents.RunnerCredentials.tokenExpiryAcceptable(expiresAt, nowSeconds) {
    // The token exists at GitHub: revoke it rather than leave it live and unused.
    val _ = revokeToken(port, token)
    return failed("failed", "minting the installation token: the response carried an expiry that is not within the hour GitHub grants")
  }
  return Minted(token = token, expiresAt = expiresAt, installationId = installationId)
}

// ─── Checking a stored App against GitHub (docs/tenant-github-apps.md "Live check") ──────────
/// The outcome of asking GitHub who an App id and key really are (`GET /app`, authenticated by
/// a JWT the key signs). Only a definite answer from GitHub rejects the App; an unreachable
/// GitHub leaves it stored but unverified.
pub union AppCheck {
  case AppVerified
  /// GitHub refused the JWT (401): the id and key do not belong together.
  case AppRejected(message: String)
  /// The key is good but belongs to a different App than the id entered.
  case AppMismatch
  /// GitHub could not be asked (transport failure, 5xx, rate limit): nothing is learned.
  case AppUnverified(message: String)
}

/// Whether `cfg` is the App GitHub says it is. The id typed may be the numeric App id or the
/// client id, so either field of the answer may match. Never contains the key or the JWT.
pub func checkAppLive(port: in GitHubPort, cfg: in AppConfig, nowSeconds: in Long): AppCheck {
  val jwt = match signJwt(cfg.appId, cfg.keyPem, nowSeconds) {
    case Ok(j) -> j
    case Err(e) -> return AppRejected(message = e)
  }
  return match port.get("/app", jwt) {
    case Ok(body) -> {
      val numeric = CloudAgents.Auth.parseJsonNumber(body, "id")
      val client = CloudAgents.Auth.parseJsonString(body, "client_id")
      if (numeric.length.toInt() > 0 and numeric == cfg.appId) or (client.length.toInt() > 0 and client == cfg.appId) {
        AppVerified
      } else {
        AppMismatch
      }
    }
    case Err(e) -> {
      val status = CloudAgents.GitHubApi.httpStatusOf(e)
      if status == 401 {
        AppRejected(message = "GitHub rejected the App id and key (401): check that they belong together")
      } else {
        AppUnverified(message = statusMessage("checking the App with GitHub", status))
      }
    }
  }
}
