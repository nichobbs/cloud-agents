//! CloudAgents.EgressLines: the collector payload and the host rules (testamur egress-events §7).
@test_module
package CloudAgents.EgressLinesTests

import Std.Core
import Std.Collections
import Std.Testing
import CloudAgents.EgressLines

func host(raw: in String): String {
  return match normaliseHost(raw) { case Some(h) -> h; case None -> "(refused)" }
}

test "hosts are normalised the way the platform normalises them" {
  assertEqual(host("API.GitHub.com."), "api.github.com", "case and trailing dot")
  assertEqual(host("[2001:DB8::1]"), "2001:db8::1", "ipv6")
  assertEqual(host("010.0.0.1"), "8.0.0.1", "numeric ipv4")
  assertEqual(host("::ffff:10.0.0.1"), "10.0.0.1", "mapped")
  val bad: slice[String] = ["", "a b", "a/b", "user@host", "host:443", "a:b:c", "a..b", "ex%41mple.com", "~x", "exämple"]
  var i = 0
  while i < bad.length {
    assertEqual(host(bad[i]), "(refused)", bad[i])
    i = i + 1
  }
}

test "a run reference gives the session and run number" {
  match parseRunRef("r1.abc-1.3.1900000000") {
    case Some(r) -> {
      val (sid, seq) = r
      assertEqual(sid, "abc-1", "session")
      assertTrue(seq == 3, "seq")
    }
    case None -> assertTrue(false, "expected a ref")
  }
  assertTrue(match parseRunRef("r1.a.-1.1900000000") { case Some(_) -> true; case None -> false }, "a push")
  val bad: slice[String] = ["-", "", "r2.a.1.1", "r1..1.1", "r1.a.x.1", "r1.a.-2.1", "r1.a.1"]
  var i = 0
  while i < bad.length {
    assertTrue(match parseRunRef(bad[i]) { case Some(_) -> false; case None -> true }, bad[i])
    i = i + 1
  }
}

func line(run: in String, host: in String): String {
  return "{\"run\":\"" + run + "\",\"decision\":\"allow\",\"host\":\"" + host +
    "\",\"port\":443,\"bytes\":7,\"ts\":\"2026-12-26T10:00:00Z\"}"
}

test "a batch decodes; unnamed runs are dropped and a bad host becomes the placeholder" {
  val body = "{\"batch\":\"ab-1\",\"readThrough\":\"\",\"gap\":true,\"lines\":[" + line("r1.s1.1.1900000000", "a.com") +
    "," + line("-", "b.com") + "," + line("r1.s1.1.1900000000", "bad host") + "]}"
  match decodeBatch(body) {
    case Err(m) -> assertTrue(false, m)
    case Ok(b) -> {
      assertTrue(b.gap, "gap")
      assertTrue(b.lines.count == 2, "unnamed dropped")
      assertEqual(b.lines[0].host, "a.com", "host")
      assertEqual(b.lines[1].host, invalidHost, "placeholder")
      assertEqual(b.lines[1].decision, "invalid", "marked invalid")
    }
  }
}

test "a malformed envelope is refused" {
  val bad: slice[String] = [
    "x", "[]", "{}", "{\"batch\":\"A B\",\"lines\":[]}", "{\"batch\":\"a\"}", "{\"batch\":\"a\",\"lines\":{}}",
    "{\"batch\":\"a\",\"readThrough\":\"yesterday\",\"lines\":[]}"
  ]
  var i = 0
  while i < bad.length {
    assertTrue(match decodeBatch(bad[i]) { case Ok(_) -> false; case Err(_) -> true }, bad[i])
    i = i + 1
  }
  assertTrue(not isTimestamp("2026-02-29T00:00:00Z"), "not a leap year")
}

test "appliedThrough is the exact form the API wrote, else nothing" {
  val head = "{\"batch\":\"3f0c2b1e-aaaa-bbbb-cccc-1234567890ab\",\"readThrough\":\"\",\"gap\":false,\"lines\":[],"
  val good = match decodeBatch(head + "\"appliedThrough\":\"2026-12-26T10:00:00.000001Z\"}") { case Ok(x) -> x; case Err(m) -> panic(m) }
  assertEqual(good.appliedThrough, "2026-12-26T10:00:00.000001Z", "kept")
  val bad = match decodeBatch(head + "\"appliedThrough\":\"infinity\"}") { case Ok(x) -> x; case Err(m) -> panic(m) }
  assertEqual(bad.appliedThrough, "", "dropped")
}
