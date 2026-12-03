//! CloudAgents.Spaces.Model — the feature-space domain vocabulary and pure
//! rules (spaces, members, plan/contract versions, proposals).
//!
//! Pure and synchronous: no storage, HTTP or Docker. Vocabularies are plain
//! strings validated here at every trust boundary rather than Lyric unions,
//! for the same reasons as CloudAgents.Ledger.Model (docs/session-ledger.md
//! §3): they round-trip through text columns and JSON wire records.
package CloudAgents.Spaces.Model

import Std.Core

// ── Vocabularies ──────────────────────────────────────────────────────────────
/// planning | active | done | archived
pub func validSpaceStatus(s: in String): Bool {
  return s == "planning" or s == "active" or s == "done" or s == "archived"
}

/// plan_change | contract_change | question
pub func validProposalKind(s: in String): Bool {
  return s == "plan_change" or s == "contract_change" or s == "question"
}

/// open | decided | withdrawn
pub func validProposalStatus(s: in String): Bool {
  return s == "open" or s == "decided" or s == "withdrawn"
}

/// approved | rejected
pub func validDecision(s: in String): Bool {
  return s == "approved" or s == "rejected"
}

/// owner | contributor | viewer
pub func validMemberRole(s: in String): Bool {
  return s == "owner" or s == "contributor" or s == "viewer"
}

// ── Records (all fields String; timestamps are epoch text) ────────────────────
@generate(Json)
pub record Space {
  pub id: String
  pub name: String
  pub ownerUserId: String
  pub sourceRef: String
  pub status: String
  pub createdAt: String
  pub updatedAt: String
}

@generate(Json)
pub record SpaceMember {
  pub spaceId: String
  pub userId: String
  pub role: String
}

@generate(Json)
pub record SpaceSession {
  pub spaceId: String
  pub sessionId: String
  pub area: String
}

@generate(Json)
pub record PlanVersion {
  pub spaceId: String
  pub version: String
  pub body: String
  pub status: String
  pub createdBy: String
  pub approvedBy: String
  pub createdAt: String
  pub approvedAt: String
}

@generate(Json)
pub record ContractVersion {
  pub spaceId: String
  pub version: String
  pub body: String
  pub proposalId: String
  pub createdAt: String
}

@generate(Json)
pub record Proposal {
  pub id: String
  pub spaceId: String
  pub kind: String
  pub status: String
  pub title: String
  pub detail: String
  pub optionsJson: String
  pub recommendation: String
  pub proposedBody: String
  pub raisedBySession: String
  pub raisedByUser: String
  pub decision: String
  pub decidedBy: String
  pub reason: String
  pub createdAt: String
  pub decidedAt: String
}

// ── Rules ─────────────────────────────────────────────────────────────────────
/// planning->active, active->done, done->active, and any non-archived state
/// ->archived. Nothing leaves archived.
pub func canMoveSpace(from: in String, to: in String): Bool {
  if from == "archived" or not validSpaceStatus(from) or not validSpaceStatus(to) {
    return false
  }
  if to == "archived" {
    return true
  }
  if from == "planning" {
    return to == "active"
  }
  if from == "active" {
    return to == "done"
  }
  if from == "done" {
    return to == "active"
  }
  return false
}

/// Only an owner may approve plans, contracts and proposals.
pub func mayApprove(role: in String): Bool {
  return role == "owner"
}

/// Owners and contributors may change a space; viewers may not.
pub func mayContribute(role: in String): Bool {
  return role == "owner" or role == "contributor"
}

/// An error message, or None when the proposal is acceptable. A title is
/// required (non-blank, at most 200 characters); plan_change and
/// contract_change carry a proposedBody, a question does not.
pub func validateProposal(kind: in String, title: in String, proposedBody: in String): Option[String] {
  if not validProposalKind(kind) {
    return Some("kind must be plan_change, contract_change or question")
  }
  if title.trim().length.toInt() == 0 {
    return Some("title is required")
  }
  if title.length.toInt() > 200 {
    return Some("title must be at most 200 characters")
  }
  if kind != "question" and proposedBody.trim().length.toInt() == 0 {
    return Some("proposedBody is required for " + kind)
  }
  return None
}
