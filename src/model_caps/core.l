//! CloudAgents.ModelCaps: the pure rules of the spend and abuse caps on runs that use an organisation's
//! model key through the model proxy (docs/org-model-credentials.md section 2.7, 2.11.8 and the build
//! plan's PR 4).
//!
//! cloud-agents cannot meter tokens, so the caps count RUNS and, new with the proxy, REQUESTS PER RUN:
//!
//!  - runs per hand-off token per 24 hours (default 200, ceiling 5000);
//!  - organisation-keyed runs per organisation per 24 hours (default 500, ceiling 20000);
//!  - model requests per run (default 1000, ceiling 100000).
//!
//! The two run caps are SOFT: the count and the run are separate statements, so a burst can overshoot
//! by the number in flight. The per-run request cap is exact (`CloudAgents.PgStore.ModelCaps.
//! takeRequestSlot` is one atomic statement). They are a runaway-loop brake, not a budget: the only
//! real money cap is the provider-side limit on the organisation's key.
//!
//! Nothing here reads the environment, a clock or a database. The settings parsers take the raw
//! variable text (strict, like `CloudAgents.Handoff.maxSessionsPerDayFrom`: unset, blank, malformed,
//! zero, negative, signed or over the ceiling all give the default, never a cap larger than the
//! ceiling). `capReached` and `capExceeded` are the ONE piece of arithmetic the start path and the
//! proxy share, so they cannot disagree about a boundary.
@runtime_checked
package CloudAgents.ModelCaps

import Std.Core

// ─── The window ──────────────────────────────────────────────────────────────
/// The rolling window both run caps count over, in hours. Judged on the database clock.
pub func windowHours(): Int {
  return 24
}

// ─── Defaults and ceilings ───────────────────────────────────────────────────
pub func defaultRunsPerTokenPerDay(): Int {
  return 200
}

pub func runsPerTokenPerDayCeiling(): Int {
  return 5000
}

pub func defaultRunsPerOrgPerDay(): Int {
  return 500
}

pub func runsPerOrgPerDayCeiling(): Int {
  return 20000
}

pub func defaultRequestsPerRun(): Int {
  return 1000
}

pub func requestsPerRunCeiling(): Int {
  return 100000
}

// ─── Settings ────────────────────────────────────────────────────────────────
/// The environment variable names, in one place so the docs, the tests and the readers agree.
pub val runsPerTokenVar: String = "CLOUDAGENTS_HANDOFF_MAX_RUNS_PER_TOKEN_PER_DAY"
pub val runsPerOrgVar: String = "CLOUDAGENTS_ORG_MODEL_MAX_RUNS_PER_ORG_PER_DAY"
pub val requestsPerRunVar: String = "CLOUDAGENTS_MODEL_PROXY_MAX_REQUESTS_PER_RUN"

/// A whole number of plain decimal digits from 1 to `ceiling`, otherwise `fallback`. Seven digits is
/// more than any ceiling needs and keeps the accumulation far from overflow.
pub func parseCap(setting: in String, fallback: in Int, ceiling: in Int): Int {
  val raw = setting.trim()
  if raw.length == 0 or raw.length > 7 {
    return fallback
  }
  var n = 0
  var i = 0
  while i < raw.length {
    val c = raw.codeUnitAt(i)
    if c < 48 or c > 57 {
      return fallback
    }
    n = n * 10 + (c - 48)
    i = i + 1
  }
  if n < 1 or n > ceiling {
    return fallback
  }
  return n
}

/// `CLOUDAGENTS_HANDOFF_MAX_RUNS_PER_TOKEN_PER_DAY`: 1 to 5000, else 200.
pub func runsPerTokenPerDayFrom(setting: in String): Int {
  return parseCap(setting, defaultRunsPerTokenPerDay(), runsPerTokenPerDayCeiling())
}

/// `CLOUDAGENTS_ORG_MODEL_MAX_RUNS_PER_ORG_PER_DAY`: 1 to 20000, else 500.
pub func runsPerOrgPerDayFrom(setting: in String): Int {
  return parseCap(setting, defaultRunsPerOrgPerDay(), runsPerOrgPerDayCeiling())
}

/// `CLOUDAGENTS_MODEL_PROXY_MAX_REQUESTS_PER_RUN`: 1 to 100000, else 1000.
pub func requestsPerRunFrom(setting: in String): Int {
  return parseCap(setting, defaultRequestsPerRun(), requestsPerRunCeiling())
}

// ─── The arithmetic ──────────────────────────────────────────────────────────
/// The state of a count against its cap.
pub val stateBelow: String = "below"
pub val stateAt: String = "at"
pub val stateOver: String = "over"

/// Where `count` stands against `cap`: `below` (count < cap), `at` (equal) or `over` (greater). A cap
/// that is not positive is `over` for every count, so a bad cap refuses rather than admits.
pub func capState(count: in Int, cap: in Int): String {
  if cap < 1 {
    return stateOver
  }
  if count < cap {
    return stateBelow
  }
  if count == cap {
    return stateAt
  }
  return stateOver
}

/// Whether the count of runs ALREADY started has used the whole cap, so that one more may not start.
/// This is the START PATH's question: the count excludes the run about to begin. 199 of 200 is
/// allowed, 200 is refused.
pub func capReached(count: in Int, cap: in Int): Bool {
  return capState(count, cap) != stateBelow
}

/// Whether the count is past the cap when it ALREADY INCLUDES the run being judged. This is the
/// PROXY's first-request question: `run_credential_grants` already holds the run's own row, so the
/// run is the cap-th one when count == cap (allowed) and over only when count > cap. It is
/// `capReached` with the run's own row taken out, so the two cannot disagree.
pub func capExceeded(count: in Int, cap: in Int): Bool {
  return capReached(count - 1, cap)
}

/// Whether a run that has made `requestCount` model requests may make another under `cap`.
pub func requestCapReached(requestCount: in Int, cap: in Int): Bool {
  return capReached(requestCount, cap)
}

// ─── The verdict of the two run caps ─────────────────────────────────────────
/// Which run cap, if any, refuses a run. `none` is the empty string.
pub val capNone: String = ""
pub val capToken: String = "token"
pub val capOrg: String = "org"

/// The verdict for one run. `countIncludesRun` is false at the start path (the counts are of runs
/// already started) and true at the proxy's first request (the counts include this run's own base
/// grant row). The per-token cap is judged first, so a runaway token is named before the
/// organisation. A user that is not a hand-off token has no per-token cap: pass `tokenCap` of 0 and
/// `tokenCount` of 0 and `applyTokenCap` false.
pub func runCapVerdict(
  applyTokenCap: in Bool,
  tokenCount: in Int,
  tokenCap: in Int,
  orgCount: in Int,
  orgCap: in Int,
  countIncludesRun: in Bool
): String {
  if applyTokenCap and overCap(tokenCount, tokenCap, countIncludesRun) {
    return capToken
  }
  if overCap(orgCount, orgCap, countIncludesRun) {
    return capOrg
  }
  return capNone
}

func overCap(count: in Int, cap: in Int, countIncludesRun: in Bool): Bool {
  if countIncludesRun {
    return capExceeded(count, cap)
  }
  return capReached(count, cap)
}

/// The message a refusal carries, naming the cap (no token, key or hash). The same words serve the 429
/// at admission and the run path.
pub func refusalMessage(which: in String, count: in Int, cap: in Int): String {
  if which == capToken {
    return "this hand-off token has started " + toString(count) + " runs on its organisation's model key in the last " +
      toString(windowHours()) + " hours (the limit is " + toString(cap) + "); wait, or ask an owner or admin to raise it"
  }
  return "this organisation has started " + toString(count) + " runs on its model key in the last " + toString(windowHours()) +
    " hours (the limit is " + toString(cap) + "); wait, or ask the operator to raise it"
}
