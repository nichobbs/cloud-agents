//! Offline pins for the model proxy's authorisation service (docs/org-model-credentials.md sections 2.11.1,
//! 2.11.2, 2.11.4 and 2.11.7): the only code that decrypts an organisation key is the store and
//! `src/handlers/model_auth.l`; that file never prints, records or puts the key in a body; the `--model-auth` mode
//! is wired exactly once and registers only `/authorize` and `/healthz`; and the Caddyfile and compose files agree
//! with the service about the secret, the header and the networks. No database needed.
@test_module
package CloudAgents.ModelAuthPinTests

import Std.Core
import Std.File
import Std.Testing

@externStatic
@externTarget("System.IO.Directory.GetFiles")
func dirFiles(path: in String, pattern: in String): slice[String] = []

@externStatic
@externTarget("System.IO.Directory.GetDirectories")
func dirDirs(path: in String): slice[String] = []

func textOf(path: in String): String {
  return match Std.File.readText(path) {
    case Ok(t) -> t
    case Err(_) -> panic("unreadable: " + path)
  }
}

func occurrences(text: in String, needle: in String): Int {
  var n = 0
  var from = 0
  val len = needle.length.toInt()
  val total = text.length.toInt()
  while from + len <= total {
    if text.substring(from, len) == needle {
      n = n + 1
      from = from + len
    } else {
      from = from + 1
    }
  }
  return n
}

func filesUnder(dir: in String, depth: in Int): slice[String] {
  var found = dirFiles(dir, "*.l")
  if depth > 6 {
    return found
  }
  val subs = dirDirs(dir)
  var i = 0
  while i < subs.length.toInt() {
    val inner = filesUnder(subs[i], depth + 1)
    var k = 0
    while k < inner.length.toInt() {
      found = found.append(inner[k])
      k = k + 1
    }
    i = i + 1
  }
  return found
}

/// The lines of `text` that contain `needle`.
func linesWith(text: in String, needle: in String): slice[String] {
  var acc: slice[String] = []
  val lines = text.split("\n")
  for l in lines {
    if l.contains(needle) {
      acc = acc.append(l)
    }
  }
  return acc
}

// ─── The one reader ──────────────────────────────────────────────────────────
test "modelCredentialValue is called in exactly one place outside the store: the decision function" {
  val files = filesUnder("src", 0)
  var callers = ""
  var i = 0
  while i < files.length.toInt() {
    val path = files[i]
    if not path.endsWith("pgstore/tenant_model_credentials.l") and textOf(path).contains("modelCredentialValue") {
      callers = callers + " " + path
    }
    i = i + 1
  }
  assertTrue(callers.contains("handlers/model_auth.l"), "the authorisation service reads the key")
  assertEqualInt(callers.split(" ").length.toInt(), 2, "and nothing else does (a leading empty piece plus one file):" + callers)
  assertEqualInt(occurrences(textOf("src/handlers/model_auth.l"), "modelCredentialValue("), 1, "one call, in decideWith")
}

test "the key variable never reaches a print, a record call, an error text or a body" {
  val text = textOf("src/handlers/model_auth.l")
  // The key is held in `upstreamKey` (the local) and `ModelAuthOutcome.upstreamKey`; `k` is the match binding.
  for l in linesWith(text, "println(") {
    assertFalse(l.contains("upstreamKey"), "a print mentions the key: " + l)
  }
  // Every multi-line println( argument block: look at the text between `println(` and the next `)` line.
  val chunks = text.split("println(")
  var idx = 1
  while idx < chunks.length.toInt() {
    val c = chunks[idx]
    val firstBreak = c.indexOf("\n")
    val blockEnd = c.indexOf("\n  )\n")
    // A print that opens a block (`println(` then a newline) runs to the closing `  )` line; any other is one line.
    val body = if firstBreak == 0 and blockEnd > 0 { c.substring(0, blockEnd) } else if firstBreak > 0 { c.substring(0, firstBreak) } else { c }
    assertFalse(body.contains("upstreamKey"), "a multi-line print mentions the key")
    assertFalse(body.contains("keyOf"), "a print mentions a key helper")
    idx = idx + 1
  }
  assertFalse(text.contains("errText(e) + upstreamKey"), "no error text carries the key")
  // The only places the key variable is used: its binding, the safety checks and the allow outcome.
  val uses = linesWith(text, "upstreamKey")
  for l in uses {
    val ok = l.contains("val upstreamKey") or l.contains("upstreamKey.length") or l.contains("isSafeHeaderValue(upstreamKey)") or
      l.contains("allowOutcome(upstreamKey)") or l.contains("pub upstreamKey: String") or l.contains("upstreamKey = ") or
      l.trim().startsWith("//")
    assertTrue(ok, "an unexpected use of the key: " + l)
  }
  assertFalse(text.contains("CloudAgents.Crypto.decrypt"), "the service does not decrypt by itself")
}

test "an unreadable stored key is refused with a fixed line, never the store's error" {
  val text = textOf("src/handlers/model_auth.l")
  val at = text.indexOf("case Err(_) -> {")
  assertTrue(at > 0, "the Err arm discards the error")
  assertTrue(text.contains("println(\"ERROR: model-auth: a stored organisation key could not be read\")"), "a fixed log line")
}

// ─── Wiring ──────────────────────────────────────────────────────────────────
test "the --model-auth mode is dispatched once, before the store checks, and registers two GET routes" {
  val src = textOf("src/main.l")
  assertEqualInt(occurrences(src, "hasFlag(cmdArgs, \"--model-auth\")"), 1, "one dispatch")
  assertEqualInt(occurrences(src, "Web.addGet(router, \"/authorize\", RouteModelAuthorize())"), 1, "the authorise route")
  assertEqualInt(occurrences(src, "Web.addGet(router, \"/healthz\", RouteModelAuthHealth())"), 1, "the health route")
  val at = src.indexOf("func runModelAuth")
  assertTrue(at > 0, "the mode exists")
  val window = src.substring(at, 2600)
  assertFalse(window.contains("addPost"), "no POST in model-auth")
  assertFalse(window.contains("addPut"), "no PUT in model-auth")
  assertFalse(window.contains("addDelete"), "no DELETE in model-auth")
  assertFalse(window.contains("AuthMiddleware"), "model-auth is not behind the API's auth middleware: it has its own")
}

test "the model-auth answer sets Cache-Control: no-store and returns the key in one header only" {
  val src = textOf("src/main.l")
  assertEqualInt(occurrences(src, "upstreamKeyHeader()"), 1, "one place puts the key in a header")
  val at = src.indexOf("pub func modelAuthResponse")
  assertTrue(at > 0, "the response builder exists")
  val window = src.substring(at, 1000)
  assertTrue(window.contains("no-store"), "never cached")
  assertTrue(window.contains("Web.json(o.status, o.body)"), "one Content-Type header on a refusal (the API's own JSON helper adds a second)")
  assertFalse(window.contains("jsonResp"), "a refusal is not built with jsonResp")
  assertTrue(window.contains("x-should-retry"), "the retry signal is set")
}

// ─── The proxy's files agree with the service ────────────────────────────────
test "the Caddyfile renames only the key header, forwards the front secret, strips the agent's credential and does not buffer" {
  val c = textOf("deploy/model-proxy/Caddyfile")
  assertTrue(c.contains("copy_headers X-Model-Upstream-Key>{args[1]}"), "renames the key header")
  assertTrue(c.contains("CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET"), "reads the front secret from the environment")
  assertTrue(c.contains("flush_interval -1"), "unbuffered streaming")
  assertTrue(c.contains("header_up -Authorization"), "the run's own token never goes upstream")
  assertTrue(c.contains("header_up Host {upstream_hostport}"), "the upstream host is pinned")
  assertTrue(c.contains("request>headers delete"), "the access log holds no header")
  assertFalse(c.contains("insecure_skip_verify"), "TLS to the provider is verified")
  assertFalse(c.contains("tls_insecure"), "TLS to the provider is verified")
  assertEqualInt(occurrences(c, "import provider_proxy anthropic "), 1, "the Anthropic listener")
  assertEqualInt(occurrences(c, "import provider_proxy google "), 1, "the Google listener")
}

test "the Caddyfile header allowlist saves and restores the same headers, after forward_auth and before the upstream (#1471)" {
  val c = textOf("deploy/model-proxy/Caddyfile")
  assertEqualInt(occurrences(c, "request_header -*"), 1, "every header is deleted exactly once")
  val auth = c.indexOf("forward_auth model-auth:8090")
  val saved = c.indexOf("import capture_common")
  val wiped = c.indexOf("request_header -*")
  val put = c.indexOf("import restore_common")
  val upstream = c.indexOf("reverse_proxy {args[2]}")
  assertTrue(auth >= 0 and auth < saved, "the headers are saved after forward_auth (model-auth sees the runner's own)")
  assertTrue(saved < wiped and wiped < put, "saved, then deleted, then restored")
  assertTrue(put < upstream, "restored before the upstream request")
  var captured: slice[String] = []
  var restored: slice[String] = []
  for raw in c.split("\n") {
    val line = raw.trim()
    if line.startsWith("import capture_header ") {
      captured = captured.append(line.replace("import capture_header ", ""))
    } else if line.startsWith("import restore_header ") {
      restored = restored.append(line.replace("import restore_header ", ""))
    }
  }
  assertTrue(captured.length.toInt() >= 8, "the allowlist names its headers")
  assertEqualInt(captured.length.toInt(), restored.length.toInt(), "as many restored as saved")
  for entry in captured {
    var found = false
    for r in restored {
      if r == entry {
        found = true
      }
    }
    assertTrue(found, "'" + entry + "' is saved and restored")
  }
  // The credential headers are never on the list: the runner's token is dropped, and only the injected key header comes back.
  for entry in captured {
    val lower = entry.toLowerCase()
    assertFalse(lower.startsWith("authorization "), "Authorization is not allowed")
    assertFalse(lower.startsWith("cookie "), "Cookie is not allowed")
    assertFalse(lower.startsWith("proxy-authorization "), "Proxy-Authorization is not allowed")
    assertFalse(lower.startsWith("x-goog-user-project "), "the billing project header is not allowed")
  }
}

test "both compose files wire the same two services onto the right networks" {
  for path in ["deploy/docker-compose.yml", "deploy/docker-compose.coolify.yml"] {
    val t = textOf(path)
    assertTrue(t.contains("  model-proxy:"), path + " has model-proxy")
    assertTrue(t.contains("  model-auth:"), path + " has model-auth")
    assertTrue(t.contains("model_control:"), path + " has the control network")
    assertTrue(t.contains("CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET"), path + " passes the front secret")
    assertTrue(t.contains("--model-auth"), path + " runs the API image in model-auth mode")
  }
}
