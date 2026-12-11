//! CloudAgents.RunModelTokens: the pure rules of the per-run model proxy token, the `mrt_` credential a
//! run's container holds INSTEAD of an organisation's model API key (docs/org-model-credentials.md
//! section 2.11.4).
//!
//! The token names no key and carries no authority outside the proxy: the proxy looks up its SHA-256,
//! checks that the run it is bound to is still the session's current running run, and only then
//! injects the organisation's key into the upstream request. This package holds what is decided
//! without a database or a clock:
//!
//!  - the token's shape (`tokenPrefix`, `assemble`, `looksLikeToken`) and the hash that is stored
//!    (`hashToken`, never the token);
//!  - the lifetime (`lifetimeMinutes`: the 30-minute run wall clock plus a margin);
//!  - the providers, the key name each uses and which harness uses which (`providerForHarness`);
//!  - what a token's scope may be (`validateScope`): the organisation's storable key names for ONE
//!    provider, nothing else;
//!  - why a token is revoked (the closed list of reasons `isKnownReason`);
//!  - the lifecycle decision (`decide`): revoked, expired, not running, wrong run, in that order.
//!
//! Nothing here reads or writes a database; `CloudAgents.PgStore.RunModelTokens` stores the rows. No
//! run mints a token yet (docs/org-model-credentials.md section 4, PR 3): the start-path wiring is PR 6.
@runtime_checked
package CloudAgents.RunModelTokens

import Std.Core
import CloudAgents.Crypto
import CloudAgents.OrgModelCredentials
import CloudAgents.RunnerCredentials

/// Every token starts with this, so a leaked one is recognisable and redactable (like `rf_`, `cai_`).
pub val tokenPrefix: String = "mrt_"

/// The length of the random part: three UUIDs without dashes, 32 hex characters each (about 366
/// random bits, over the 256 the design asks for).
pub val randomPartLength: Int = 96

/// How long a token lives, in minutes: the 30-minute run wall clock plus a margin, so a token cannot
/// outlive a run that ran to its cap by more than that margin.
pub func lifetimeMinutes(): Int {
  return 35
}

/// The reasons a token is revoked. A closed list: the database only checks the shape, this is the
/// word list the callers use.
pub val reasonRunEnd: String = "run_end"
pub val reasonTakeover: String = "takeover"
pub val reasonCancel: String = "cancel"
pub val reasonFreeze: String = "freeze"
pub val reasonHandoffRevoked: String = "handoff_revoked"
pub val reasonStartFailed: String = "start_failed"
pub val reasonRunCap: String = "run_cap"
pub val reasonTenant: String = "tenant"

/// What a caller that passes a reason this list does not know is recorded as: a revocation is never
/// skipped because its label is wrong.
pub val reasonUnknown: String = "unknown"

/// `reason` if it is on the list, otherwise `reasonUnknown`.
pub func reasonOrUnknown(reason: in String): String {
  if isKnownReason(reason) {
    return reason
  }
  return reasonUnknown
}

pub func allReasons(): slice[String] {
  return [
    reasonRunEnd, reasonTakeover, reasonCancel, reasonFreeze, reasonHandoffRevoked, reasonStartFailed, reasonRunCap,
    reasonTenant, reasonUnknown
  ]
}

pub func isKnownReason(reason: in String): Bool {
  for r in allReasons() {
    if r == reason {
      return true
    }
  }
  return false
}

/// The SHA-256 (hex, 64 characters) that is stored for `token`. A different domain prefix from every
/// other token hash in the system, so a value cannot be replayed across token kinds.
pub func hashToken(token: in String): String {
  return CloudAgents.Crypto.sha256Hex("model_run:" + token)
}

/// A token from three random parts (each a UUID, with or without dashes). Pure so that its shape is
/// testable; the store feeds it fresh UUIDs.
pub func assemble(a: in String, b: in String, c: in String): String {
  return tokenPrefix + a.replace("-", "") + b.replace("-", "") + c.replace("-", "")
}

func isHexChar(c: in Int): Bool {
  return (c >= 48 and c <= 57) or (c >= 97 and c <= 102)
}

/// Whether `raw` has the shape of a token this system mints: the prefix and exactly
/// `randomPartLength` lowercase hex characters. A value that does not is refused without a lookup.
pub func looksLikeToken(raw: in String): Bool {
  if not raw.startsWith(tokenPrefix) {
    return false
  }
  val n = raw.length.toInt()
  if n != tokenPrefix.length.toInt() + randomPartLength {
    return false
  }
  var i = tokenPrefix.length.toInt()
  while i < n {
    if not isHexChar(raw.codeUnitAt(i)) {
      return false
    }
    i = i + 1
  }
  return true
}

// ─── Providers ───────────────────────────────────────────────────────────────
pub val providerAnthropic: String = "anthropic"
pub val providerGoogle: String = "google"

pub func providers(): slice[String] {
  return [providerAnthropic, providerGoogle]
}

pub func isProvider(provider: in String): Bool {
  return provider == providerAnthropic or provider == providerGoogle
}

/// The provider a harness talks to through the proxy, or "" for a harness the proxy does not route
/// (docs/org-model-credentials.md 2.11.3: `claude` to Anthropic, `gemini` and `antigravity` to Google).
pub func providerForHarness(harness: in String): String {
  if harness == "claude" {
    return providerAnthropic
  }
  if harness == "gemini" or harness == "antigravity" {
    return providerGoogle
  }
  return ""
}

/// The provider an organisation key name belongs to, or "" for a name that is not storable.
pub func providerForName(name: in String): String {
  if name == "ANTHROPIC_API_KEY" {
    return providerAnthropic
  }
  if name == "GEMINI_API_KEY" {
    return providerGoogle
  }
  return ""
}

/// The organisation key a provider's requests use, or "".
pub func keyNameForProvider(provider: in String): String {
  if provider == providerAnthropic {
    return "ANTHROPIC_API_KEY"
  }
  if provider == providerGoogle {
    return "GEMINI_API_KEY"
  }
  return ""
}

/// Check the key names a token may use. `Ok(names)` is the sorted, de-duplicated scope; `Err(code)`
/// is `provider` (not a known provider), `empty`, `not_storable` (a name an organisation cannot store,
/// which also rules out GitHub, reserved and subscription-login names) or `wrong_provider` (a name that
/// belongs to the other provider: one token reaches one provider).
pub func validateScope(provider: in String, names: in slice[String]): Result[slice[String], String] {
  if not isProvider(provider) {
    return Err(error = "provider")
  }
  if names.length.toInt() == 0 {
    return Err(error = "empty")
  }
  var acc: slice[String] = []
  for n in CloudAgents.RunnerCredentials.sortedNames(names) {
    if not CloudAgents.OrgModelCredentials.isStorableName(n) {
      return Err(error = "not_storable")
    }
    if providerForName(n) != provider {
      return Err(error = "wrong_provider")
    }
    var seen = false
    for a in acc {
      if a == n {
        seen = true
      }
    }
    if not seen {
      acc = acc.append(n)
    }
  }
  return Ok(value = acc)
}

/// The scope as the JSON array text stored in the row (names are plain identifiers, so no escaping).
pub func scopeJson(names: in slice[String]): String {
  var acc = ""
  var first = true
  for n in CloudAgents.RunnerCredentials.sortedNames(names) {
    val item = "\"" + n + "\""
    acc = if first { item } else { acc + "," + item }
    first = false
  }
  return "[" + acc + "]"
}

// ─── The lifecycle decision ──────────────────────────────────────────────────
/// What the stored row says: `live`, `revoked` or `expired` (decided by the database clock).
pub val stateLive: String = "live"
pub val stateRevoked: String = "revoked"
pub val stateExpired: String = "expired"

/// The answer to "may this token be used now?": `ok`, or the first rule that fails, in this order:
/// `revoked`, `expired`, `not_running` (the session is not RUNNING), `wrong_run` (it is running a
/// different run than the one the token was minted for). An unknown state fails closed as `revoked`.
/// The proxy re-derives this on every request, so a revoke that was missed (a crash between a run's end
/// and its cleanup) cannot leave a usable token.
pub func decide(state: in String, tokenRunSeq: in Int, sessionRunning: in Bool, currentRunSeq: in Int): String {
  if state == stateRevoked {
    return "revoked"
  }
  if state == stateExpired {
    return "expired"
  }
  if state != stateLive {
    return "revoked"
  }
  if not sessionRunning {
    return "not_running"
  }
  if currentRunSeq != tokenRunSeq {
    return "wrong_run"
  }
  return "ok"
}
