//! CloudAgents.HandoffPushQueue: the pure rules of the QUEUED end-of-run push of a hand-off
//! session (docs/runner-credentials.md "Hand-off runs", "The push is queued").
//!
//! The push used to run inside the end of the run, so a slow GitHub or a hung push container held
//! the run's result back for up to three minutes. It is now queued: the end of a successful run
//! writes one `handoff_push_queue` row (`CloudAgents.PgStore.HandoffPushQueue`) and returns, and
//! the operator-polled `POST /api/maintenance/drain-handoff-push` does the push. This package holds
//! what is decided without a database, Docker or GitHub:
//!
//!  - how many attempts a push gets and how long it waits between them (`maxAttempts`,
//!    `retryDelaySeconds`), bounded so every push ends in a terminal outcome;
//!  - what an attempt's outcome means for the queue (`disposition`): `done`, `retry` or `give_up`.
//!    Only a failure that a later attempt could cure is retried, and never a push that already
//!    succeeded, so a retry never mints a second token for a branch that reached GitHub;
//!  - how a push that stopped for good is worded (`exhaustedMessage`, `interruptedMessage`), as an
//!    outcome the hand-off summary already understands (`failed` or `refused`);
//!  - how long a claim holds a row (`leaseSeconds`), sized so only a crashed worker's row is taken
//!    again, and what happens to such a row: its result is UNKNOWN, so it is never attempted again
//!    (`interruptedCode`), because a second token for a push that may have succeeded is exactly what
//!    this queue must not mint.
//!
//! Deliberately `Int`-only: every value is a duration in seconds, and the one absolute time
//! (`next_attempt_at`) is computed in SQL on the database clock.
@runtime_checked
package CloudAgents.HandoffPushQueue

import Std.Core

/// Attempts one push gets, the first included. Each attempt is a token minted for the step with its
/// own `handoff_push` grant row, so this is also the most tokens one run's push can ever use.
pub val maxAttempts: Int = 4

/// The longest one attempt may take: the push container's 180 second cap, a token mint, and the two or
/// three GitHub calls around it, with margin.
pub val perAttemptSeconds: Int = 300

/// Extra seconds a claim holds beyond its rows' attempts.
pub val leaseMarginSeconds: Int = 60

/// Rows one drain call takes by default (`CLOUD_AGENTS_HANDOFF_PUSH_DRAIN_LIMIT` overrides it).
pub val defaultDrainLimit: Int = 3

/// The most rows one drain call takes whatever the setting says.
pub val maxDrainLimit: Int = 20

/// The longest a stored last-failure message is kept.
pub val maxMessageLen: Int = 300

/// The code of a push that was claimed, then lost its worker before saying how it ended.
pub val interruptedCode: String = "interrupted"

/// The code of a refusal because a newer run of the session has started.
pub val supersededCode: String = "superseded"

/// The code of a refusal because a newer run is still going: the older run's push waits (retryable) and is
/// decided again once that run has ended (#1449).
pub val supersededWaitingCode: String = "superseded_waiting"

/// What an older run's push does when a NEWER run of the session exists (#1449). `covered`: the newer run has
/// its own queue row (it succeeded), and that push covers the one branch both runs share, so this one is
/// refused as superseded. `wait`: the newer run has no row yet and is still going (`RUNNING`, or being
/// created or cloned) or is in a status this does not recognise, so its workspace is mid-change and its own end may still queue a push: retry later.
/// `push`: the newer run has ended with no push queued (it failed, was cancelled, or the queueing failed), so
/// nothing else will ever push the branch and the older run's push goes ahead with the shared workspace as it
/// stands (committed work only; the push script never sends anything else).
pub val supersededCovered: String = "covered"
pub val supersededWait: String = "wait"
pub val supersededPush: String = "push"

pub func supersededAction(newerRunHasRow: in Bool, sessionStatus: in String): String {
  if newerRunHasRow {
    return supersededCovered
  }
  // An allowlist of the statuses in which a run has ended (`sessions.status`'s check constraint lists
  // CREATED, CLONING, IDLE, RUNNING, WARM and DESTROYED): anything else, including a status added later,
  // waits, which is bounded by the attempt cap, rather than pushing a workspace a newer run may still change.
  if sessionStatus == "IDLE" or sessionStatus == "WARM" or sessionStatus == "DESTROYED" {
    return supersededPush
  }
  return supersededWait
}

/// The code of a refusal because the token could not be minted for a reason a later try could cure
/// (a GitHub outage, a rate limit); `CloudAgents.HandoffPushFlow` uses it for `RepoRefused` messages
/// that name a mint failure.
pub val appTokenFailedCode: String = "app_token_failed"

/// What the queue does with a row after an attempt.
pub val dispositionDone: String = "done"
pub val dispositionRetry: String = "retry"
pub val dispositionGiveUp: String = "give_up"

/// The code of a refusal because the tenant's own GitHub App could not be read (a database or
/// decryption failure): a later attempt may find it readable.
pub val appUnavailableCode: String = "app_unavailable"

/// The prefix of `RunnerBroker.resolveRepoCredentialWith`'s refusal when an App was found and minting
/// from it failed (as opposed to no App being available, or the repository not being coverable).
pub val mintFailurePrefix: String = "no GitHub App token for this run ("

/// The code of a refusal made by an unusable GitHub App token: `app_token_failed` when the broker's
/// message says a mint failed (retryable), else the stable `no_app_token` (permanent: no App, no
/// installation, a repository no App token can cover). Anything this does not recognise is
/// permanent, never retried.
pub func appTokenRefusalCode(message: in String): String {
  if message.startsWith(mintFailurePrefix) {
    return appTokenFailedCode
  }
  return "no_app_token"
}

/// The seconds to wait after attempt number `attemptsMade` failed before the next one: a minute, five
/// minutes, then a quarter of an hour. The sequence is fixed (no jitter): a push is a handful of rows
/// a day, not a thundering herd.
pub func retryDelaySeconds(attemptsMade: in Int): Int {
  if attemptsMade <= 1 {
    return 60
  }
  if attemptsMade == 2 {
    return 300
  }
  return 900
}

/// Whether a failed attempt could be cured by another: `status` and `code` are the flow's
/// `PushOutcome`. A failure that left the branch unpushed for a reason outside the push's control
/// (the grant row could not be written, GitHub did not answer, the push container did not run or
/// reported nothing, git's push failed on the network) is retryable. A refusal by policy (frozen,
/// not permitted, not a hand-off branch, no App), a rejected or denied push, a workspace that is not
/// there, and every outcome that is not a failure are not.
pub func isRetryable(status: in String, code: in String): Bool {
  if status == "refused" {
    return code == appTokenFailedCode or code == appUnavailableCode or code == supersededWaitingCode
  }
  if status != "failed" {
    return false
  }
  return code == "grant_not_recorded" or code == "repo_unreadable" or code == "push_container" or code == "push_failed" or
    code == "unknown"
}

/// What to do with the row after an attempt that made `attemptsMade` attempts in all (this one
/// included). `done`: the push reached an end (the branch is on GitHub, or there was nothing to push)
/// or was a no-op (`skipped`). `retry`: a later attempt could cure it and one is left. `give_up`:
/// anything else, which is recorded as the push's outcome.
pub func disposition(status: in String, code: in String, attemptsMade: in Int): String {
  if status == "skipped" or status == "nothing_to_push" or status == "pushed_no_pr" or status == "draft_opened" or
    status == "draft_exists" {
    return dispositionDone
  }
  if isRetryable(status, code) and attemptsMade < maxAttempts {
    return dispositionRetry
  }
  return dispositionGiveUp
}

/// Whether `disposition` says the push ended without a branch on GitHub (so the final outcome carries
/// the failure, not a pull request).
pub func endedUnpushed(status: in String): Bool {
  return status == "refused" or status == "failed"
}

/// The outcome message of a push that was given up after `attemptsMade` attempts: the last failure's
/// message, and how many tries it had when more than one. Bounded, and free of any credential because
/// the flow's messages are.
pub func exhaustedMessage(message: in String, attemptsMade: in Int, retryable: in Bool): String {
  var text = message
  if retryable and attemptsMade > 1 {
    text = text + " (gave up after " + toString(attemptsMade) + " attempts)"
  }
  if text.length.toInt() > maxMessageLen {
    return text.substring(0, maxMessageLen)
  }
  return text
}

/// The outcome message of a push whose worker was lost mid-attempt.
pub func interruptedMessage(attemptsMade: in Int): String {
  return "the push was interrupted before it reported how it ended (attempt " + toString(attemptsMade) +
    "), so it was not tried again: a second token is never minted for a push that may have succeeded. Check the repository, or start a new run"
}

/// The seconds a drain claim holds `rows` rows: every row may use a full attempt in turn, plus a
/// margin, so an overlapping drain does not take a row that is merely waiting its turn. Never less
/// than one attempt and the margin.
pub func leaseSeconds(rows: in Int): Int {
  val n = if rows < 1 { 1 } else { rows }
  return n * perAttemptSeconds + leaseMarginSeconds
}

/// `requested` rows for one drain, clamped to `1 ..= maxDrainLimit`; a non-positive value is the default.
pub func clampDrainLimit(requested: in Int): Int {
  if requested <= 0 {
    return defaultDrainLimit
  }
  if requested > maxDrainLimit {
    return maxDrainLimit
  }
  return requested
}

/// The queue states a row is in (`handoff_push_queue.state`).
pub val statePending: String = "pending"
pub val statePushing: String = "pushing"
pub val stateDone: String = "done"
pub val stateGivenUp: String = "given_up"

/// Whether a push in `state` is still going to be attempted or is being attempted: what the summary
/// calls `pending`.
pub func isOpenState(state: in String): Bool {
  return state == statePending or state == statePushing
}

/// Whether the queue may move a row from `from` to `to`. The database trigger enforces the same
/// table, so this is both the rule and its test.
pub func transitionAllowed(from: in String, to: in String): Bool {
  if from == statePending {
    return to == statePushing or to == statePending
  }
  if from == statePushing {
    return to == statePushing or to == statePending or to == stateDone or to == stateGivenUp
  }
  return false
}
