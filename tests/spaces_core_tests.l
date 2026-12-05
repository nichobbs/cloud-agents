//! Offline tests for the pure feature-space core (CloudAgents.Spaces.Model).
@test_module
package CloudAgents.SpacesCoreTests

import Std.Core
import Std.Testing
import CloudAgents.Spaces.Model

func longTitle(n: in Int): String {
  var s = ""
  var i = 0
  while i < n {
    s = s + "a"
    i = i + 1
  }
  return s
}

test "Test canMoveSpace allows planning to active and active to done" {
  assertTrue(canMoveSpace("planning", "active"), "planning -> active")
  assertTrue(canMoveSpace("active", "done"), "active -> done")
  assertTrue(canMoveSpace("done", "active"), "done -> active")
  assertTrue(canMoveSpace("planning", "archived"), "planning -> archived")
  assertTrue(canMoveSpace("active", "archived"), "active -> archived")
  assertTrue(canMoveSpace("done", "archived"), "done -> archived")
}

test "Test canMoveSpace refuses done to planning and anything from archived" {
  assertTrue(not canMoveSpace("done", "planning"), "done -> planning")
  assertTrue(not canMoveSpace("active", "planning"), "active -> planning")
  assertTrue(not canMoveSpace("planning", "done"), "planning -> done")
  assertTrue(not canMoveSpace("archived", "active"), "archived -> active")
  assertTrue(not canMoveSpace("archived", "planning"), "archived -> planning")
  assertTrue(not canMoveSpace("archived", "archived"), "archived -> archived")
  assertTrue(not canMoveSpace("planning", "bogus"), "unknown target")
}

test "Test mayApprove is true only for owner" {
  assertTrue(mayApprove("owner"), "owner")
  assertTrue(not mayApprove("contributor"), "contributor")
  assertTrue(not mayApprove("viewer"), "viewer")
  assertTrue(not mayApprove(""), "empty")
}

test "Test mayContribute excludes viewer" {
  assertTrue(mayContribute("owner"), "owner")
  assertTrue(mayContribute("contributor"), "contributor")
  assertTrue(not mayContribute("viewer"), "viewer")
  assertTrue(not mayContribute("nobody"), "unknown")
}

test "Test validateProposal requires proposedBody for contract_change" {
  assertTrue(isSome(validateProposal("contract_change", "Add field", "")), "empty body refused")
  assertTrue(isNone(validateProposal("contract_change", "Add field", "{}")), "body accepted")
  assertTrue(isSome(validateProposal("plan_change", "Reorder", "")), "plan_change needs body too")
  assertTrue(isNone(validateProposal("question", "Which db?", "")), "question needs no body")
  assertTrue(isSome(validateProposal("bogus", "T", "x")), "unknown kind refused")
}

test "Test validateProposal rejects an empty or 201 character title" {
  assertTrue(isSome(validateProposal("question", "", "")), "empty title")
  assertTrue(isSome(validateProposal("question", "   ", "")), "blank title")
  assertTrue(isSome(validateProposal("question", longTitle(201), "")), "201 chars")
  assertTrue(isNone(validateProposal("question", longTitle(200), "")), "200 chars ok")
}

test "Test vocabularies reject unknown values" {
  assertTrue(validSpaceStatus("planning") and validSpaceStatus("active") and validSpaceStatus("done") and validSpaceStatus("archived"), "space statuses")
  assertTrue(not validSpaceStatus("open"), "space status")
  assertTrue(validProposalKind("plan_change") and validProposalKind("contract_change") and validProposalKind("question"), "kinds")
  assertTrue(not validProposalKind("note"), "kind")
  assertTrue(validProposalStatus("open") and validProposalStatus("decided") and validProposalStatus("withdrawn"), "proposal statuses")
  assertTrue(not validProposalStatus("closed"), "proposal status")
  assertTrue(validDecision("approved") and validDecision("rejected"), "decisions")
  assertTrue(not validDecision("maybe"), "decision")
  assertTrue(validMemberRole("owner") and validMemberRole("contributor") and validMemberRole("viewer"), "roles")
  assertTrue(not validMemberRole("admin"), "role")
}

func ranked(id: in String, createdAt: in String, blocking: in Bool): RankedNeedsYou {
  return RankedNeedsYou(
    item = NeedsYouItem(kind = "ledger_entry", id = id, title = id, sessionId = "", actionable = "true", createdAt = createdAt),
    blocking = blocking
  )
}

test "Test orderNeedsYou puts blocking first then oldest first" {
  val res = orderNeedsYou([ranked("p-old", "100", false), ranked("b-new", "900", true), ranked("p-new", "300", false), ranked("b-old", "50", true), ranked("p-9", "1000", false), ranked("p-10", "200", false)])
  assertEqualInt(res.length.toInt(), 6, "nothing dropped")
  assertEqual(res[0].id, "b-old", "oldest blocking")
  assertEqual(res[1].id, "b-new", "newer blocking")
  assertEqual(res[2].id, "p-old", "oldest non-blocking")
  assertEqual(res[3].id, "p-10", "numeric, not lexical, order (200 before 300)")
  assertEqual(res[4].id, "p-new", "300")
  assertEqual(res[5].id, "p-9", "1000 last")
}

test "Test orderNeedsYou breaks ties by id and handles empty" {
  val res = orderNeedsYou([ranked("b", "5", false), ranked("a", "5", false)])
  assertEqual(res[0].id, "a", "tie by id")
  assertEqualInt(orderNeedsYou([]).length.toInt(), 0, "empty")
}

// proposalContentHash / approvalAcknowledged (offline; no database)

func baseHash(): String {
  return proposalContentHash("decision", "title", "detail", "[\"a\",\"b\"]", "recommend", "body")
}

test "Test proposalContentHash is deterministic lowercase sha256 hex" {
  val h = baseHash()
  assertEqual(h, baseHash(), "same inputs, same hash")
  assertEqualInt(h.length.toInt(), 64, "64 hex chars")
  assertEqual(h, h.toLower(), "lowercase")
}

test "Test proposalContentHash changes when any one field changes" {
  val h = baseHash()
  assertTrue(h != proposalContentHash("plan_change", "title", "detail", "[\"a\",\"b\"]", "recommend", "body"), "kind")
  assertTrue(h != proposalContentHash("decision", "title2", "detail", "[\"a\",\"b\"]", "recommend", "body"), "title")
  assertTrue(h != proposalContentHash("decision", "title", "detail2", "[\"a\",\"b\"]", "recommend", "body"), "detail")
  assertTrue(h != proposalContentHash("decision", "title", "detail", "[\"a\"]", "recommend", "body"), "optionsJson")
  assertTrue(h != proposalContentHash("decision", "title", "detail", "[\"a\",\"b\"]", "recommend2", "body"), "recommendation")
  assertTrue(h != proposalContentHash("decision", "title", "detail", "[\"a\",\"b\"]", "recommend", "body2"), "proposedBody")
}

test "Test proposalContentHash length prefixes keep field boundaries apart" {
  assertTrue(proposalContentHash("k", "ab", "c", "", "", "") != proposalContentHash("k", "a", "bc", "", "", ""), "title/detail boundary")
  assertTrue(proposalContentHash("", "", "", "", "ab", "c") != proposalContentHash("", "", "", "", "a", "bc"), "recommendation/body boundary")
  assertTrue(proposalContentHash("ab", "c", "", "", "", "") != proposalContentHash("a", "bc", "", "", "", ""), "kind/title boundary")
  assertTrue(proposalContentHash("x", "", "", "", "", "") != proposalContentHash("", "x", "", "", "", ""), "moving a value between fields")
  assertTrue(proposalContentHash("1:a", "", "", "", "", "") != proposalContentHash("", "", "", "", "", "1:a"), "prefix-looking content")
}

test "Test proposalContentHash handles all-empty fields" {
  val e = proposalContentHash("", "", "", "", "", "")
  assertEqualInt(e.length.toInt(), 64, "still a full hash")
  assertEqual(e, proposalContentHash("", "", "", "", "", ""), "deterministic")
  assertTrue(e != baseHash(), "differs from non-empty")
  assertTrue(e != proposalContentHash("", "", "", "", "", "x"), "one non-empty field differs")
}

test "Test approvalAcknowledged requires the matching hash to approve" {
  val h = baseHash()
  assertTrue(approvalAcknowledged("approved", h, h), "matching hash")
  assertTrue(not approvalAcknowledged("approved", "stale", h), "stale hash")
  assertTrue(not approvalAcknowledged("approved", h, proposalContentHash("decision", "title", "edited", "", "", "")), "hash of other content")
  assertTrue(not approvalAcknowledged("approved", "", h), "missing reviewed hash")
  assertTrue(not approvalAcknowledged("approved", "", ""), "both empty never acknowledges")
  assertTrue(not approvalAcknowledged("approved", h, ""), "empty current hash never acknowledges")
  assertTrue(not approvalAcknowledged("approved", h.toUpper(), h), "case-sensitive")
}

test "Test approvalAcknowledged needs no hash for any non-approve decision" {
  val h = baseHash()
  assertTrue(approvalAcknowledged("rejected", "", h), "reject, no hash")
  assertTrue(approvalAcknowledged("rejected", "stale", h), "reject, stale hash")
  assertTrue(approvalAcknowledged("rejected", "", ""), "reject, nothing")
  assertTrue(approvalAcknowledged("other", "", h), "other decision")
  assertTrue(approvalAcknowledged("", "", h), "empty decision")
}
