//! Outbound HTTPS for the GitHub OAuth flow, via direct BCL bindings
//! (System.Net.HttpWebRequest) — the same extern approach as
//! CloudAgents.Crypto and CloudAgents.Repository.nowMillis.
//!
//! Why not Std.Http: its documented surface (docs/lyric/stdlib.md) exposes
//! `client.get(url)` / `client.post(url, body)` with no way to set a request
//! header, and both GitHub calls here require one (`Authorization` on
//! /user, `Accept: application/json` on the code exchange). HttpWebRequest
//! sets headers through properties and is fully synchronous, which also
//! keeps this package free of `async func`s — so tests can import it
//! directly (docs/lyric/gotchas.md's @test_module restriction).
//!
//! Response bodies are read byte-by-byte and widened char-per-byte, so
//! non-ASCII UTF-8 sequences arrive mangled. That is acceptable here by
//! design: every field the OAuth flow extracts (access_token, id, login,
//! error) is ASCII, and extraction is by substring search, so mangled bytes
//! elsewhere in the body cannot corrupt it. Do not reuse this module for
//! responses where non-ASCII content matters — the proxy endpoints
//! (CloudAgents.Proxy), which pass provider JSON through to the browser
//! verbatim, use httpGetWithHeaders/readAllUtf8 below instead, which decode
//! the response as real UTF-8.
package CloudAgents.GitHubApi

import Std.Core
import CloudAgents.Text

extern type HttpWebRequest = "System.Net.HttpWebRequest"

extern type WebResponse = "System.Net.WebResponse"

extern type HttpWebResponse = "System.Net.HttpWebResponse"

extern type NetStream = "System.IO.Stream"

extern type WebHeaderCollection = "System.Net.WebHeaderCollection"

extern type Encoding = "System.Text.Encoding"

// WebRequest.Create is the BCL's static factory for HttpWebRequest (there is
// no constructor-binding form of @externTarget in this toolchain — all object
// creation goes through static factories, same as Aes.Create in crypto.l).
// The declared return type narrows the BCL's WebRequest to HttpWebRequest,
// the same way other extern bindings in this codebase narrow a base-typed return.
@externTarget("System.Net.WebRequest.Create")
func createRequest(url: in String): HttpWebRequest = ()

@externInstance
@externTarget("System.Net.HttpWebRequest.set_Method")
func setMethod(req: in HttpWebRequest, method: in String): Unit = ()

// UserAgent/Accept/ContentType are "restricted" headers on the Headers
// collection and must be set through their dedicated properties.
@externInstance
@externTarget("System.Net.HttpWebRequest.set_UserAgent")
func setUserAgent(req: in HttpWebRequest, ua: in String): Unit = ()

@externInstance
@externTarget("System.Net.HttpWebRequest.set_Accept")
func setAccept(req: in HttpWebRequest, accept: in String): Unit = ()

@externInstance
@externTarget("System.Net.HttpWebRequest.set_ContentType")
func setContentType(req: in HttpWebRequest, contentType: in String): Unit = ()

/// Milliseconds before GetResponse gives up.
@externInstance
@externTarget("System.Net.HttpWebRequest.set_Timeout")
func setTimeout(req: in HttpWebRequest, millis: in Int): Unit = ()

/// Milliseconds a body read/write may stall. Timeout above only bounds
/// GetResponse(); without this, body reads default to .NET's 5-minute
/// ReadWriteTimeout and a slow peer could pin a request thread far longer
/// than the 15s the connect timeout suggests (#427).
@externInstance
@externTarget("System.Net.HttpWebRequest.set_ReadWriteTimeout")
func setReadWriteTimeout(req: in HttpWebRequest, millis: in Int): Unit = ()

/// Whether GetResponse silently follows 3xx redirects (BCL default: true). We
/// disable it on the bearer-authed requests (httpPostJsonWithBearerTimeout,
/// httpJsonWithBearer) so a misconfigured/hijacked redirect can't replay the
/// Authorization bearer token to another host, mirroring testamur Transport's
/// "2xx-only + no redirect-follow" bearer-leak defense
/// (docs/capture-runtime-handoff.md §5.2). With it disabled GetResponse
/// returns a 3xx normally instead of throwing, so every caller that disables
/// it must read the status (getHttpResponse + checkSuccessStatus) to keep a
/// 3xx fail-closed.
@externInstance
@externTarget("System.Net.HttpWebRequest.set_AllowAutoRedirect")
func setAllowAutoRedirect(req: in HttpWebRequest, allow: in Bool): Unit = ()

@externInstance
@externTarget("System.Net.HttpWebRequest.get_Headers")
func getHeaders(req: in HttpWebRequest): WebHeaderCollection = ()

@externInstance
@externTarget("System.Net.WebHeaderCollection.Set")
func headerSet(headers: in WebHeaderCollection, name: in String, value: in String): Unit = ()

@externInstance
@externTarget("System.Net.HttpWebRequest.GetRequestStream")
func getRequestStream(req: in HttpWebRequest): NetStream = ()

@externInstance
@externTarget("System.Net.HttpWebRequest.GetResponse")
func getResponse(req: in HttpWebRequest): WebResponse = ()

@externInstance
@externTarget("System.Net.WebResponse.GetResponseStream")
func getResponseStream(resp: in WebResponse): NetStream = ()

// GetResponse narrowed to HttpWebResponse so the status is readable. It
// throws on 4xx/5xx but returns a 3xx normally when redirects are disabled,
// so a caller that disables them must check the status itself.
@externInstance
@externTarget("System.Net.HttpWebRequest.GetResponse")
func getHttpResponse(req: in HttpWebRequest): HttpWebResponse = ()

// The numeric HTTP status (HttpStatusCode marshals as its underlying Int).
@externInstance
@externTarget("System.Net.HttpWebResponse.get_StatusCode")
func getStatusCode(resp: in HttpWebResponse): Int = 0

@externInstance
@externTarget("System.Net.WebResponse.GetResponseStream")
func getHttpResponseStream(resp: in HttpWebResponse): NetStream = ()

@externInstance
@externTarget("System.IDisposable.Dispose")
func httpResponseDispose(resp: in HttpWebResponse): Unit = ()

@externInstance
@externTarget("System.IO.Stream.Write")
func streamWrite(s: in NetStream, bytes: in slice[Byte], offset: in Int, count: in Int): Unit = ()

/// Next byte of the stream (0-255), or -1 at end of stream.
@externInstance
@externTarget("System.IO.Stream.ReadByte")
func streamReadByte(s: in NetStream): Int = 0

@externInstance
@externTarget("System.IDisposable.Dispose")
func streamDispose(s: in NetStream): Unit = ()

@externInstance
@externTarget("System.IDisposable.Dispose")
func responseDispose(r: in WebResponse): Unit = ()

// pub (#514) so the regression test can decode via the exact same Encoding
// readAllUtf8 uses.
@externTarget("System.Text.Encoding.get_UTF8")
pub func utf8(): Encoding = ()

// pub (#514) so the regression test can drive the exact same round trip.
@externInstance
@externTarget("System.Text.Encoding.GetBytes")
pub func encGetBytes(enc: in Encoding, s: in String): slice[Byte] = []

// pub (#514) so the regression test can decode via the exact chain
// readAllUtf8 uses. Full-array form, mirroring crypto.l's encGetString —
// slice[Byte] as an argument (not an in-place-mutated buffer) is the
// direction already proven to marshal correctly.
@externInstance
@externTarget("System.Text.Encoding.GetString")
pub func encGetStringBytes(enc: in Encoding, bytes: in slice[Byte]): String = ""

// pub (#514) so tests/github_api_tests.l can cover it directly.
@externTarget("System.Char.ConvertFromUtf32")
pub func charFromCode(code: in Int): String = ()

// A real System.IO.Stream backed by an in-memory byte buffer rather than a
// socket. #649: previously the only way this module could produce a NetStream
// at all was getResponseStream(getResponse(...)) — a real HTTP round trip —
// so readAllUtf8/readAll (the actual production code paths) had zero direct
// test coverage; tests/github_api_tests.l could only exercise the FFI chain
// they're built from. There is no upcast from MemoryStream to Stream (lyric
// 0.7.17 rejects the old declared-return-type narrowing), so the stream comes
// from ByteArrayContent.ReadAsStream, whose declared type already is Stream.
extern type ByteArrayContent = "System.Net.Http.ByteArrayContent"

@externInstance
@externTarget("System.Net.Http.ByteArrayContent.ReadAsStream")
func contentStream(content: in ByteArrayContent): NetStream = ()

/// pub (#649) so tests/github_api_tests.l can drive readAllUtf8/readAll
/// directly against real, in-memory stream content.
pub func memoryStreamOf(bytes: in slice[Byte]): NetStream {
  return contentStream(ByteArrayContent.new(bytes))
}

// ─── UTF-8 body reading (proxy endpoints) ────────────────────────────────────
// The byte-per-char readAll below mangles non-ASCII, which is fine for the
// OAuth flow's ASCII fields but not for passthrough proxying (repo
// descriptions, model display names). These bindings use a real .NET
// StreamReader to read the stream and decode it as real UTF-8.
extern type StreamReader = "System.IO.StreamReader"

@externInstance
@externTarget("System.IO.StreamReader.Read")
pub func readerRead(reader: in StreamReader): Int = -1

val maxProxyResponseBytes = 1048576

/// Read a response stream to a string, decoding it as UTF-8 (unlike readAll,
/// which widens byte-per-char and mangles non-ASCII), capped at
/// maxProxyResponseBytes. pub (#649) so tests/github_api_tests.l can call it
/// directly against a real in-memory stream (memoryStreamOf) rather than only
/// exercising the FFI chain it's built from.
pub func readAllUtf8(s: in NetStream): String {
  val reader = StreamReader.new(s)
  var total = 0
  var raw = ""
  var chunk = ""
  var c = readerRead(reader)
  while c >= 0 and total < maxProxyResponseBytes {
    if c >= 55296 and c <= 56319 {
      // High surrogate: read the next character for low surrogate
      val nextC = readerRead(reader)
      if nextC >= 56320 and nextC <= 57343 {
        val codePoint = (c - 55296) * 1024 + (nextC - 56320) + 65536
        chunk = chunk + charFromCode(codePoint)
        total = total + 2
      } else {
        // Orphan high surrogate: output replacement character (0xFFFD)
        chunk = chunk + charFromCode(65533)
        total = total + 1
        // We also need to process nextC if it's non-negative
        c = nextC
        continue
      }
    } else if c >= 56320 and c <= 57343 {
      // Orphan low surrogate: output replacement character (0xFFFD)
      chunk = chunk + charFromCode(65533)
      total = total + 1
    } else {
      chunk = chunk + charFromCode(c)
      total = total + 1
    }

    if chunk.length >= 1024 {
      raw = raw + chunk
      chunk = ""
    }
    c = readerRead(reader)
  }
  raw = raw + chunk
  return raw
}

// Keep latin1() and encGetStringBytes so tests/github_api_tests.l can compile
// and run its FFI sequence checks.
@externTarget("System.Text.Encoding.get_Latin1")
pub func latin1(): Encoding = ()

val requestTimeoutMillis = 15000

// GitHub's exchange and /user responses are ~1-2 KB; anything past this cap
// is not a response this module should be parsing (#423).
val maxResponseBytes = 65536

/// Read a response stream to a string, one byte per char (see module doc for
/// the deliberate ASCII-only guarantee), capped at maxResponseBytes. A
/// two-level accumulator (flush a small chunk into the result every 1 KB)
/// keeps the concatenation cost linear-ish instead of O(n²) (#423). NB:
/// `out` is a reserved keyword in Lyric (P0051), hence `acc`.
func readAll(s: in NetStream): String {
  var acc = ""
  var chunk = ""
  var total = 0
  var b = streamReadByte(s)
  while b >= 0 and total < maxResponseBytes {
    chunk = chunk + charFromCode(b)
    total = total + 1
    if chunk.length >= 1024 {
      acc = acc + chunk
      chunk = ""
    }
    b = streamReadByte(s)
  }
  return acc + chunk
}

/// GET `url` setting each (headerNames[i], headerValues[i]) pair on the
/// request's header collection, reading the response as real UTF-8
/// (readAllUtf8) — the variant the proxy endpoints use for passthrough
/// bodies. Authorization, x-api-key, anthropic-version and x-goog-api-key
/// are all settable via Headers.Set; Accept/User-Agent are "restricted"
/// headers and stay property-set, exactly like the functions above. Extra
/// entries in the longer slice are ignored when the lengths differ.
pub func httpGetWithHeaders(
  url: in String,
  headerNames: in slice[String],
  headerValues: in slice[String],
  userAgent: in String,
): Result[String, String] {
  return try {
    val req = createRequest(url)
    setMethod(req, "GET")
    setTimeout(req, requestTimeoutMillis)
    setReadWriteTimeout(req, requestTimeoutMillis)
    setUserAgent(req, userAgent)
    setAccept(req, "application/json")
    val hdrs = getHeaders(req)
    var i = 0
    while i < headerNames.length and i < headerValues.length {
      headerSet(hdrs, headerNames[i], headerValues[i])
      i = i + 1
    }
    val resp = getResponse(req)
    // Same defer-based disposal as httpGetWithBearer (#421): runs on ALL
    // scope exits, stream before response.
    defer {
      responseDispose(resp)
    }
    val stream = getResponseStream(resp)
    defer {
      streamDispose(stream)
    }
    val body = readAllUtf8(stream)
    Ok(value = body)
  } catch Bug as b {
    Err(error = "GET " + url + " failed: " + b.message)
  }
}

/// GET `url` with an Authorization bearer header. GitHub's API additionally
/// requires a User-Agent on every request, so callers name themselves.
/// Any transport failure or non-2xx status (GetResponse throws on both)
/// surfaces as Err with the platform's message.
pub func httpGetWithBearer(url: in String, bearerToken: in String, userAgent: in String): Result[String, String] {
  return try {
    val req = createRequest(url)
    setMethod(req, "GET")
    setTimeout(req, requestTimeoutMillis)
    setReadWriteTimeout(req, requestTimeoutMillis)
    setUserAgent(req, userAgent)
    setAccept(req, "application/json")
    headerSet(getHeaders(req), "Authorization", "Bearer " + bearerToken)
    val resp = getResponse(req)
    // defer runs on ALL scope exits, including a Bug thrown mid-read, so the
    // response/stream can't leak on exception paths (#421). Reverse
    // declaration order disposes the stream before the response.
    defer {
      responseDispose(resp)
    }
    val stream = getResponseStream(resp)
    defer {
      streamDispose(stream)
    }
    val body = readAll(stream)
    Ok(value = body)
  } catch Bug as b {
    Err(error = "GET " + url + " failed: " + b.message)
  }
}

/// Whether the GitHub proxy's request follows redirects. It never does: the bearer
/// would be replayed to whatever host a 3xx names. Its own function so a test can pin
/// it (the request itself needs the network).
pub func githubApiGetFollowsRedirects(): Bool {
  return false
}


/// GET an api.github.com URL with `bearerToken`, for the server-side GitHub proxy
/// (CloudAgents.Proxy), with the guarantees that surface needs: the URL must begin
/// `https://api.github.com/` (checked here as well as by the proxy's own allowlist),
/// redirects are NOT followed (the bearer is never replayed to another host; a 3xx is
/// an error), only a 2xx answer is returned, the body is read as UTF-8 to at most
/// maxProxyResponseBytes, and the request times out after 15 seconds. The only
/// headers are Authorization, Accept and User-Agent.
pub func httpGetGitHubApi(url: in String, bearerToken: in String, userAgent: in String): Result[String, String] {
  if not url.startsWith("https://api.github.com/") {
    return Err(error = "GET failed: refused: not an api.github.com URL")
  }
  return try {
    val req = createRequest(url)
    setMethod(req, "GET")
    setTimeout(req, requestTimeoutMillis)
    setReadWriteTimeout(req, requestTimeoutMillis)
    setAllowAutoRedirect(req, githubApiGetFollowsRedirects())
    setUserAgent(req, userAgent)
    setAccept(req, "application/json")
    headerSet(getHeaders(req), "Authorization", "Bearer " + bearerToken)
    val resp = getHttpResponse(req)
    defer {
      httpResponseDispose(resp)
    }
    match checkSuccessStatus("GET", url, getStatusCode(resp)) {
      case Ok(_) -> ()
      case Err(e) -> return Err(error = e)
    }
    val stream = getHttpResponseStream(resp)
    defer {
      streamDispose(stream)
    }
    Ok(value = readAllUtf8(stream))
  } catch Bug as b {
    Err(error = "GET " + url + " failed: " + b.message)
  }
}

/// The HTTP status a failed request reported, or 0 when it reported none (a
/// transport failure). Every error from this module reads
/// `"<METHOD> <url> failed: <message>"`, and the platform names the status as
/// `(NNN)` in the message; only the text after `" failed: "` is read, so a
/// URL that happens to contain `(401)` cannot be mistaken for a status.
pub func httpStatusOf(errorText: in String): Int {
  val marker = " failed: "
  val at = CloudAgents.Text.indexOfFrom(errorText, marker, 0)
  if at < 0 {
    return 0
  }
  var i = at + marker.length.toInt()
  val n = errorText.length.toInt()
  while i + 5 <= n {
    if errorText.substring(i, 1) == "(" and errorText.substring(i + 4, 1) == ")" {
      val digits = errorText.substring(i + 1, 3)
      var value = 0
      var ok = true
      var k = 0
      while k < 3 {
        val c = digits.substring(k, 1)
        if c < "0" or c > "9" {
          ok = false
        } else {
          value = value * 10 + digitValue(c)
        }
        k = k + 1
      }
      if ok and value >= 100 {
        return value
      }
    }
    i = i + 1
  }
  return 0
}

func digitValue(c: in String): Int {
  val digits = "0123456789"
  return CloudAgents.Text.indexOfFrom(digits, c, 0)
}

/// POST a form-encoded body to `url`, asking for a JSON response (GitHub's
/// token-exchange endpoint returns form-encoding unless Accept says JSON).
pub func httpPostForm(url: in String, formBody: in String, userAgent: in String): Result[String, String] {
  return try {
    val req = createRequest(url)
    setMethod(req, "POST")
    setTimeout(req, requestTimeoutMillis)
    setReadWriteTimeout(req, requestTimeoutMillis)
    setUserAgent(req, userAgent)
    setAccept(req, "application/json")
    setContentType(req, "application/x-www-form-urlencoded")
    val bytes = encGetBytes(utf8(), formBody)
    val reqStream = getRequestStream(req)
    // The request stream must be closed BEFORE GetResponse (it finalises the
    // request body), hence the explicit dispose after the write. The defer is
    // the exception-path guard: if streamWrite throws mid-body, the stream
    // still gets released (Stream.Dispose is idempotent, so the double
    // dispose on the success path is harmless) (#421).
    defer {
      streamDispose(reqStream)
    }
    streamWrite(reqStream, bytes, 0, bytes.length.toInt())
    streamDispose(reqStream)
    val resp = getResponse(req)
    defer {
      responseDispose(resp)
    }
    val respStream = getResponseStream(resp)
    defer {
      streamDispose(respStream)
    }
    val body = readAll(respStream)
    Ok(value = body)
  } catch Bug as b {
    Err(error = "POST " + url + " failed: " + b.message)
  }
}

/// LLM chat-completion calls can legitimately take far longer than the 15s
/// the OAuth/proxy calls budget — used only by httpPostJsonWithBearer below,
/// the convenience wrapper for that specific case.
val llmRequestTimeoutMillis = 120000

/// Getter for the property setAllowAutoRedirect above sets — pub (#1025) so a
/// test can confirm the exact request buildBearerPostRequest below constructs
/// really does carry the redirect-follow-disabled bearer-leak defense, with no
/// network I/O at all (constructing an HttpWebRequest and reading a property
/// back off it never opens a connection; only GetRequestStream/GetResponse do).
@externInstance
@externTarget("System.Net.HttpWebRequest.get_AllowAutoRedirect")
pub func getAllowAutoRedirect(req: in HttpWebRequest): Bool = true

/// The 2xx-only gate for requests sent with auto-redirect disabled. GetResponse
/// throws on 4xx/5xx, but with redirects off a 3xx arrives as a normal
/// response whose body is not the resource asked for; accepting it would let a
/// redirecting ingest endpoint count as a delivery. Any status outside 200-299
/// becomes `Err("<method> <url> failed: (<status>) unexpected status")`, the
/// same "(<status>)" shape the platform's own 4xx/5xx messages use.
pub func checkSuccessStatus(method: in String, url: in String, status: in Int): Result[Unit, String] {
  if status < 200 or status > 299 {
    return Err(error = method + " " + url + " failed: (" + toString(status) + ") unexpected status")
  }
  return Ok(value = ())
}

/// Build (but do not send — no GetRequestStream/GetResponse call, so no
/// network I/O) the POST request httpPostJsonWithBearerTimeout below issues:
/// method, timeouts, the no-redirect-follow bearer-leak defense
/// (docs/capture-runtime-handoff.md §5.2), and the Authorization header.
/// Factored out (#1025) so the exact request-construction seam production
/// uses is itself the thing a test inspects, rather than a parallel copy that
/// could silently drift from it.
pub func buildBearerPostRequest(
  url: in String, bearerToken: in String, userAgent: in String, timeoutMillis: in Int
): HttpWebRequest {
  val req = createRequest(url)
  setMethod(req, "POST")
  setTimeout(req, timeoutMillis)
  setReadWriteTimeout(req, timeoutMillis)
  // No redirect-follow: a 3xx must not replay the bearer token to another host
  // (docs/capture-runtime-handoff.md §5.2). Safe for the existing callers too —
  // Highlights + OpenPr POST to fixed trusted hosts and don't rely on redirects.
  setAllowAutoRedirect(req, false)
  setUserAgent(req, userAgent)
  setAccept(req, "application/json")
  setContentType(req, "application/json")
  if bearerToken.length > 0 {
    headerSet(getHeaders(req), "Authorization", "Bearer " + bearerToken)
  }
  return req
}

/// POST a JSON body to `url` with an optional Authorization bearer header
/// (pass "" to send none) and an explicit `timeoutMillis` (applies to both
/// the connect and the body read), reading the response as real UTF-8
/// (readAllUtf8 — response bodies here are routinely non-ASCII, so the
/// byte-per-char readAll would mangle them). Callers with normal API-call
/// latency expectations (e.g. CloudAgents.OpenPr's GitHub calls) should pass
/// their own short timeout rather than reusing an LLM-tuned one (#927).
/// 2xx-only: redirects are not followed and a 3xx is an Err
/// (checkSuccessStatus), as is any 4xx/5xx or transport failure, so callers
/// such as CloudAgents.GraphIngestDrain can treat Ok as "delivered".
pub func httpPostJsonWithBearerTimeout(
  url: in String,
  jsonBody: in String,
  bearerToken: in String,
  userAgent: in String,
  timeoutMillis: in Int,
): Result[String, String] {
  return try {
    val req = buildBearerPostRequest(url, bearerToken, userAgent, timeoutMillis)
    val bytes = encGetBytes(utf8(), jsonBody)
    val reqStream = getRequestStream(req)
    // Same close-before-GetResponse + exception-path defer as httpPostForm
    // (#421); Stream.Dispose is idempotent so the success-path double
    // dispose is harmless.
    defer {
      streamDispose(reqStream)
    }
    streamWrite(reqStream, bytes, 0, bytes.length.toInt())
    streamDispose(reqStream)
    val resp = getHttpResponse(req)
    defer {
      httpResponseDispose(resp)
    }
    match checkSuccessStatus("POST", url, getStatusCode(resp)) {
      case Err(e) -> Err(error = e)
      case Ok(_) -> {
        val respStream = getHttpResponseStream(resp)
        defer {
          streamDispose(respStream)
        }
        Ok(value = readAllUtf8(respStream))
      }
    }
  } catch Bug as b {
    Err(error = "POST " + url + " failed: " + b.message)
  }
}

/// Any-method JSON request with a bearer token: GET/DELETE with `jsonBody`
/// "" send no body; POST/PATCH/PUT send it as UTF-8 JSON. Same bounded
/// timeout, no redirect-follow (a 3xx must not replay the token elsewhere)
/// and UTF-8 response read as httpPostJsonWithBearerTimeout. A non-2xx
/// status surfaces as Err: 4xx/5xx carry the platform message, which names
/// the status as "(404)" etc.; a 3xx (not followed) goes through
/// checkSuccessStatus.
pub func httpJsonWithBearer(
  method: in String,
  url: in String,
  jsonBody: in String,
  bearerToken: in String,
  userAgent: in String,
  timeoutMillis: in Int,
): Result[String, String] {
  return try {
    val req = createRequest(url)
    setMethod(req, method)
    setTimeout(req, timeoutMillis)
    setReadWriteTimeout(req, timeoutMillis)
    setAllowAutoRedirect(req, false)
    setUserAgent(req, userAgent)
    setAccept(req, "application/vnd.github+json")
    if bearerToken.length > 0 {
      headerSet(getHeaders(req), "Authorization", "Bearer " + bearerToken)
    }
    if jsonBody.length > 0 {
      setContentType(req, "application/json")
      val bytes = encGetBytes(utf8(), jsonBody)
      val reqStream = getRequestStream(req)
      defer {
        streamDispose(reqStream)
      }
      streamWrite(reqStream, bytes, 0, bytes.length.toInt())
      streamDispose(reqStream)
    }
    val resp = getHttpResponse(req)
    defer {
      httpResponseDispose(resp)
    }
    match checkSuccessStatus(method, url, getStatusCode(resp)) {
      case Err(e) -> Err(error = e)
      case Ok(_) -> {
        val respStream = getHttpResponseStream(resp)
        defer {
          streamDispose(respStream)
        }
        Ok(value = readAllUtf8(respStream))
      }
    }
  } catch Bug as b {
    Err(error = method + " " + url + " failed: " + b.message)
  }
}

/// httpPostJsonWithBearerTimeout with the longer LLM-tuned timeout. Used by
/// CloudAgents.Highlights' summarizer call.
pub func httpPostJsonWithBearer(
  url: in String, jsonBody: in String, bearerToken: in String, userAgent: in String
): Result[String, String] {
  return httpPostJsonWithBearerTimeout(url, jsonBody, bearerToken, userAgent, llmRequestTimeoutMillis)
}

/// User-Agent for calls to GitHub — api.github.com rejects requests without one.
pub func userAgent(): String {
  return "cloud-agents"
}
