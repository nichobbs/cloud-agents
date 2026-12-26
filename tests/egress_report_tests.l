//! CloudAgents.EgressReport: the testamur/egress/v1 document and its coverage.
@test_module
package CloudAgents.EgressReportTests

import Std.Core
import Std.Collections
import Std.Testing
import CloudAgents.EgressReport

test "coverage is complete only when nothing could have been missed" {
  assertEqual(coverage("restricted", false, true, false, false, 1), "complete", "all clear")
  assertEqual(coverage("restricted", true, true, false, false, 1), "partial", "another path")
  assertEqual(coverage("restricted", false, false, false, false, 1), "partial", "log not read past the end")
  assertEqual(coverage("restricted", false, true, true, false, 1), "partial", "lost data")
  assertEqual(coverage("restricted", false, true, false, true, 1), "partial", "truncated")
  assertEqual(coverage("full", false, true, false, false, 1), "none", "no log")
  assertEqual(coverage("none", false, false, false, false, 0), "complete", "no network")
  assertEqual(coverage("restricted", false, true, false, false, 0), "partial", "nothing seen")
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

test "credentials in a repository URL are not sent" {
  assertEqual(withoutSecrets("https://x-access-token:ghp_s@github.com/a/b"), "https://github.com/a/b", "userinfo")
  assertEqual(withoutSecrets("https://u:p@ss@github.com/a/b?token=s#f"), "https://github.com/a/b", "query and fragment")
  assertEqual(withoutSecrets("https://u:p#s@github.com/a/b"), "", "ambiguous")
  assertEqual(withoutSecrets("git@github.com:a/b.git"), "github.com:a/b.git", "scp form")
  assertEqual(withoutSecrets("https://github.com/a/b"), "https://github.com/a/b", "plain")
}
