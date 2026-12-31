//! The records and caps `CloudAgents.Ledger.Store` (which re-exports this package) and
//! `CloudAgents.PgStore.Ledger` share. A leaf, so the two do not import each other (B0020).
@runtime_checked
package CloudAgents.Ledger.Store.Types

import Std.Core
import Std.Uuid
import CloudAgents.Db
import CloudAgents.Scope
import CloudAgents.Repository
import CloudAgents.Ledger.Model
import CloudAgents.Ledger.Schema
import CloudAgents.Ledger.Summary
import CloudAgents.Ledger.ObserverPolicy

// ── Items ─────────────────────────────────────────────────────────────────────
/// Row caps on the list/delta queries. `snapshot` falls back to a full
/// snapshot when a delta reaches one, so a capped delta never silently
/// skips rows past the client's advancing cursor.
pub val itemRowCap: Int = 1000

pub val entryRowCap: Int = 5000

pub val feedbackRowCap: Int = 2000

/// An automatic entry to write alongside a transition ("" summary = none).
pub record AutoEntry {
  pub kind: String
  pub severity: String
  pub source: String
  pub summary: String
  pub detail: String
}

/// Claim every undelivered feedback row for delivery via `via`, then return
/// exactly the claimed rows (oldest first).
/// A claimed feedback row with the summary of the entry it answers ("" for
/// session- or item-level feedback, or an entry that no longer exists).
pub record ClaimedFeedback {
  pub feedback: Feedback
  pub entrySummary: String
}

// ── GitHub sync state (Phase 3) ───────────────────────────────────────────────
pub record SyncRow {
  pub itemId: String
  pub syncedLabel: String
  pub commentId: String
  pub commentHash: String
  pub lastError: String
  pub syncedAt: String
  pub attemptedAt: String
}

/// An observed session's observer bookkeeping (see ledgerObserverSchemaSql).
pub record ObserverState {
  pub sessionId: String
  pub observerSessionId: String
  pub cursorSeq: String
  pub windowEnd: String
  pub pending: String
  pub passDay: String
  pub passesToday: String
  pub lastPassAt: String
  pub configHash: String
  pub lastError: String
}

pub func emptyObserverState(sessionId: in String): ObserverState {
  return ObserverState(
    sessionId = sessionId,
    observerSessionId = "",
    cursorSeq = "",
    windowEnd = "",
    pending = "0",
    passDay = "",
    passesToday = "0",
    lastPassAt = "",
    configHash = "",
    lastError = ""
  )
}

/// What a container needs to know when it is an observer: the session it
/// observes and the repo access its profile grants.
pub record ObserverRunInfo {
  pub observedSessionId: String
  pub repoAccess: String
}

/// The facts about a session the observer machinery needs, read without an
/// owner scope (callers are an authenticated container callback, a run hook
/// on the session's own request, or the operator's maintenance run).
pub record SessionRunFacts {
  pub sessionId: String
  pub userId: String
  pub repoUrl: String
  pub branch: String
  pub harness: String
  pub status: String
  pub profileId: String
  pub isArchived: String
  pub observesSessionId: String
  pub containerId: String
}

// ── Repo policy cache ─────────────────────────────────────────────────────────
pub record PolicyCache {
  pub status: String
  pub json: String
  pub error: String
}

// ── Cross-session inbox ───────────────────────────────────────────────────────
/// One attention-queue entry with the session context the inbox shows.
@generate(Json)
pub record InboxEntry {
  pub ledgerEntry: LedgerEntry
  pub repoUrl: String
  pub branch: String
}
