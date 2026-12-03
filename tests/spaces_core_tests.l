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
