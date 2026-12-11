//! CloudAgents.OrgModelCredentials: the pure rules of an organisation's stored model API keys
//! (docs/org-model-credentials.md section 2.2, "Name allowlist" and "Size").
//!
//! An organisation owner or admin stores a model key for the organisation, and the model proxy
//! (a later build) injects it per request, so the agent never holds it. This package holds what is
//! decided without a database, the crypto layer or HTTP:
//!
//!  - which names may be stored (`storableNames`): in the first release exactly `ANTHROPIC_API_KEY`
//!    (harness `claude`) and `GEMINI_API_KEY` (harness `antigravity`), one canonical name per
//!    provider. The list grows with the proxy's routes, one provider at a time, in that one
//!    function;
//!  - why any other name is refused (`validateName`), most specifically the two subscription
//!    logins, which are one person's login and never an organisation's shared key;
//!  - what a value may look like (`validateValue`): trimmed, 1 to 4096 characters, no control
//!    characters (the proxy puts it into a request header);
//!  - how many names one organisation may store (`maxNamesPerOrg`, `mayStoreName`);
//!  - which actor labels may be recorded as the writer of a key (`validateActor`): a user id,
//!    never the operator.
//!
//! Every refusal is a short fixed code, never an echo of the submitted name or value.
//!
//! Selection and the opt-in rule (`optIn`) arrive with the start-path wiring in a later build; this
//! package is not read by any run yet.
@runtime_checked
package CloudAgents.OrgModelCredentials

import Std.Core
import CloudAgents.RunnerCredentials

/// The names an organisation may store, in the order the proxy lists its providers.
pub func storableNames(): slice[String] {
  return ["ANTHROPIC_API_KEY", "GEMINI_API_KEY"]
}

/// The most names one organisation may store (a ceiling for later providers).
pub func maxNamesPerOrg(): Int {
  return 8
}

/// The longest value, in characters, after trimming.
pub func maxValueLength(): Int {
  return 4096
}

/// The subscription logins: one person's login, a refresh token the CLI rewrites, never shared.
pub func subscriptionLoginNames(): slice[String] {
  return ["CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CREDENTIALS_JSON"]
}

func contains(names: in slice[String], name: in String): Bool {
  for n in names {
    if n == name {
      return true
    }
  }
  return false
}

/// Whether `name` is exactly one of `storableNames`. Case and spacing matter: `anthropic_api_key`
/// and ` ANTHROPIC_API_KEY` are not storable names.
pub func isStorableName(name: in String): Bool {
  return contains(storableNames(), name)
}

/// The harness whose runs use the key stored under `name`, or "" for a name that is not storable.
pub func harnessForName(name: in String): String {
  if name == "ANTHROPIC_API_KEY" {
    return "claude"
  }
  if name == "GEMINI_API_KEY" {
    return "antigravity"
  }
  return ""
}

/// Check a name for storage. `Ok(name)` when it is on the allowlist; otherwise `Err(code)`:
/// `empty`, `subscription_login`, `reserved`, `github` or `not_storable`. The most specific
/// reason wins, and the allowlist is the final word: a name that none of the earlier rules
/// caught is still refused unless it is listed.
pub func validateName(name: in String): Result[String, String] {
  if name.length.toInt() == 0 {
    return Err(error = "empty")
  }
  if contains(subscriptionLoginNames(), name) {
    return Err(error = "subscription_login")
  }
  if CloudAgents.RunnerCredentials.isReservedCredentialName(name) {
    return Err(error = "reserved")
  }
  if CloudAgents.RunnerCredentials.isGitHubCredentialName(name) {
    return Err(error = "github")
  }
  if not isStorableName(name) {
    return Err(error = "not_storable")
  }
  return Ok(value = name)
}

/// Whether a character is a control character (below space, or DEL).
func isControl(c: in Int): Bool {
  return c < 32 or c == 127
}

/// Check a value for storage. `Ok(trimmed)` is the text to encrypt; otherwise `Err(code)`:
/// `empty` (nothing left after trimming), `too_long` or `control_characters`.
pub func validateValue(value: in String): Result[String, String] {
  val trimmed = value.trim()
  val n = trimmed.length.toInt()
  if n == 0 {
    return Err(error = "empty")
  }
  if n > maxValueLength() {
    return Err(error = "too_long")
  }
  var i = 0
  while i < n {
    if isControl(trimmed.codeUnitAt(i)) {
      return Err(error = "control_characters")
    }
    i = i + 1
  }
  return Ok(value = trimmed)
}

/// Whether the organisation may write `name` given the names it already stores: a replace of a
/// stored name always may (rotation), a new name only while the organisation is under the ceiling.
pub func mayStoreName(existing: in slice[String], name: in String): Bool {
  if contains(existing, name) {
    return true
  }
  return existing.length.toInt() < maxNamesPerOrg()
}

/// Check the label recorded as the writer of a key: a user id, so never empty and never the
/// operator (`operator`, or an operator label such as `operator:previous`). `Ok(actor)` or
/// `Err(code)`: `empty` or `operator`.
pub func validateActor(actor: in String): Result[String, String] {
  if actor.length.toInt() == 0 {
    return Err(error = "empty")
  }
  if actor == "operator" or actor.startsWith("operator:") {
    return Err(error = "operator")
  }
  return Ok(value = actor)
}
