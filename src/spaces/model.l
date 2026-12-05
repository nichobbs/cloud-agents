//! CloudAgents.Spaces.Model — the feature-space domain vocabulary and pure
//! rules (spaces, members, plan/contract versions, proposals).
//!
//! Pure and synchronous: no storage, HTTP or Docker. Vocabularies are plain
//! strings validated here at every trust boundary rather than Lyric unions,
//! for the same reasons as CloudAgents.Ledger.Model (docs/session-ledger.md
//! §3): they round-trip through text columns and JSON wire records.
package CloudAgents.Spaces.Model

import Std.Core
import Std.Parse
import CloudAgents.Crypto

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
  /// Lowercase hex SHA-256 of the content an owner reviews (`proposalContentHash`). Derived on
  /// read, never stored; an approval must quote it (`approvalAcknowledged`).
  pub contentHash: String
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

// ── Needs-you queue ───────────────────────────────────────────────────────────
/// One thing waiting on the viewer: a plan draft, an open proposal or a pending
/// ledger entry. `kind` is plan_draft | proposal | ledger_entry; `actionable`
/// is "true" or "false" (only an owner can act on the first two).
@generate(Json)
pub record NeedsYouItem {
  pub kind: String
  pub id: String
  pub title: String
  pub sessionId: String
  pub actionable: String
  pub createdAt: String
}

/// A queue item with the one fact that orders it ahead of the rest.
pub record RankedNeedsYou {
  pub item: NeedsYouItem
  pub blocking: Bool
}

func millisOf(s: in String): Long {
  return match tryParseLong(s) {
    case Ok(v) -> v
    case Err(_) -> 0.toLong()
  }
}

/// True when `a` is listed before `b`: blocking first, then the older
/// `createdAt` (epoch millis text), then the smaller id as a stable tiebreak.
pub func needsYouBefore(a: in RankedNeedsYou, b: in RankedNeedsYou): Bool {
  if a.blocking != b.blocking {
    return a.blocking
  }
  val ta = millisOf(a.item.createdAt)
  val tb = millisOf(b.item.createdAt)
  if ta != tb {
    return ta < tb
  }
  return a.item.id < b.item.id
}

/// The queue in display order (see `needsYouBefore`); the input is not changed.
pub func orderNeedsYou(items: in slice[RankedNeedsYou]): slice[NeedsYouItem] {
  var sorted: slice[RankedNeedsYou] = []
  for it in items {
    var res: slice[RankedNeedsYou] = []
    var placed = false
    for cur in sorted {
      if not placed and needsYouBefore(it, cur) {
        res = res.append(it)
        placed = true
      }
      res = res.append(cur)
    }
    if not placed {
      res = res.append(it)
    }
    sorted = res
  }
  var acc: slice[NeedsYouItem] = []
  for r in sorted {
    acc = acc.append(r.item)
  }
  return acc
}

func lengthPrefixed(f: in String): String {
  return toString(f.length) + ":" + f
}

/// The fingerprint of what an owner reads before deciding: kind, title, detail, options,
/// recommendation and proposed body, each length-prefixed so no two different proposals share
/// an input. Content is immutable once raised, so the hash names exactly what was reviewed.
pub func proposalContentHash(
  kind: in String, title: in String, detail: in String, optionsJson: in String, recommendation: in String,
  proposedBody: in String
): String {
  return CloudAgents.Crypto.sha256Hex(
    lengthPrefixed(kind) + lengthPrefixed(title) + lengthPrefixed(detail) + lengthPrefixed(optionsJson) + lengthPrefixed(recommendation) + lengthPrefixed(proposedBody)
  )
}

/// An approval is acknowledged only when the request quotes the proposal's current content
/// hash, which a client can only get by fetching the proposal. A rejection needs no acknowledgement.
pub func approvalAcknowledged(decision: in String, reviewedHash: in String, contentHash: in String): Bool {
  if decision != "approved" {
    return true
  }
  return contentHash.length > 0 and reviewedHash == contentHash
}
