//! CloudAgents.EgressReport: the testamur/egress/v1 document and its coverage.
@test_module
package CloudAgents.EgressReportTests

import Std.Core
import Std.Collections
import Std.Testing
import CloudAgents.EgressReport

test "coverage is complete only when nothing could have been missed" {
  assertEqual(coverage("restricted", false, true, false, false), "complete", "all clear")
  assertEqual(coverage("restricted", true, true, false, false), "partial", "another path")
  assertEqual(coverage("restricted", false, false, false, false), "partial", "log not read past the end")
  assertEqual(coverage("restricted", false, true, true, false), "partial", "lost data")
  assertEqual(coverage("restricted", false, true, false, true), "partial", "truncated")
  assertEqual(coverage("full", false, true, false, false), "none", "no log")
  assertEqual(coverage("none", false, false, false, false), "complete", "no network")
}

test "the egress URL sits beside the ingest URL" {
  assertTrue(
    match egressUrl("https://t.example/api/ingest") { case Some(u) -> u == "https://t.example/api/egress"; case None -> false },
    "derived"
  )
  assertTrue(match egressUrl("https://t.example/api/other") { case Some(_) -> false; case None -> true }, "not ingest")
  assertTrue(match egressUrl("ftp://t/api/ingest") { case Some(_) -> false; case None -> true }, "not http")
}

func run(): ReportRun {
  return ReportRun(
    sessionId = "s-1", runSeq = 2, harness = "claude", repoUrl = "https://github.com/a/\"b\\\n", policy = "restricted",
    otherPaths = false, startedAt = "2026-12-26T10:00:00Z"
  )
}

test "the document escapes, orders nothing itself, and stops at 1000 destinations" {
  val contacts: List[Contact] = newList()
  var i = 0
  while i < 1001 {
    contacts.add(
      Contact(
        host = "h" + toString(i) + ".com", port = "443", decision = "allow", attempts = "1", bytes = "7",
        firstAt = "2026-12-26T10:00:00Z", lastAt = "2026-12-26T10:00:01Z"
      )
    )
    i = i + 1
  }
  val body = document(run(), contacts, "partial")
  assertTrue(body.contains("\"ref\":\"s-1~2\""), "ref")
  assertTrue(body.contains("\"workspace\":\"https://github.com/a/\\\"b\\\\\""), "workspace escaped, control dropped")
  assertTrue(body.contains("h999.com"), "the thousandth")
  assertTrue(not body.contains("h1000.com"), "no more")
}
