//! CloudAgents.RunPosture — the `run` object of a provenance ingest (testamur
//! docs/specs/governed-run-attestation.md, decisions E1-E5; testamur#375).
//!
//! Pure. Everything here is REPORTED evidence that testamur signs, so a fact the
//! runner does not hold is `"unknown"`, never a guess, and nothing here may
//! overstate how much a run was supervised.
//!
//! The testamur side rejects the WHOLE ingest on a malformed `run`, so every
//! string is bounded and every value comes from a closed set here.
@runtime_checked
package CloudAgents.RunPosture

import Std.Core
import Std.Collections
import CloudAgents.OrgModelSelection
import CloudAgents.RunnerCredentials
import Testamur.CheckpointFormat.Model
import Testamur.CheckpointFormat.Canon

/// testamur's bounds on a `run` value.
val maxStringLength = 256
val maxListLength = 100

/// The oversight mode a run can honestly claim, decided from what its container is
/// about to receive (E2). Codex, Gemini and Antigravity are started with their
/// approval-bypass flags. Claude is `prompted` only when the permission-prompt
/// tool is wired up (a callback token, not an observer), `delegate-task`, which
/// starts children with bypass flags, is limited to nothing, and nothing else of
/// the run's runs code unprompted (a profile setup script, profile or trusted
/// repository MCP servers). Anything else is `unknown`.
pub func oversightMode(harness: in String, envs: in slice[String]): String {
  if hasEnv(envs, "CLOUD_AGENTS_OBSERVER=1") {
    return "unknown"
  }
  if harness == "codex" or harness == "gemini" or harness == "antigravity" {
    return "bypassed"
  }
  if harness != "claude" and harness != "" {
    return "unknown"
  }
  var hasToken = false
  for e in envs {
    if e.startsWith("CLOUD_AGENTS_CALLBACK_TOKEN=") and e.length > "CLOUD_AGENTS_CALLBACK_TOKEN=".length {
      hasToken = true
    }
  }
  for e in envs {
    if e.startsWith("CLOUD_AGENTS_SETUP_SCRIPT_B64=") or e.startsWith("CLOUD_AGENTS_MCP_SERVERS_B64=") or
      e == "CLOUD_AGENTS_TRUST_REPO_MCP=1" {
      return "unknown"
    }
  }
  if hasToken and hasEnv(envs, "CLOUD_AGENTS_DELEGATE_ALLOW=none:") {
    return "prompted"
  }
  return "unknown"
}

func hasEnv(envs: in slice[String], entry: in String): Bool {
  for e in envs {
    if e == entry {
      return true
    }
  }
  return false
}

/// The network policy the container really gets (E1): `none` whenever it is started
/// with no egress network, else the effective policy. A `restricted` run attached to
/// one of Docker's own networks is not restricted, so it is recorded as `full`.
pub func recordedNetwork(effectivePolicy: in String, networkMode: in String): String {
  if networkMode == "none" or effectivePolicy == "none" {
    return "none"
  }
  if networkMode == "default" or networkMode == "bridge" or networkMode == "host" or networkMode.startsWith("container:") {
    return "full"
  }
  if effectivePolicy == "restricted" or effectivePolicy == "full" {
    return effectivePolicy
  }
  return "none"
}

/// One grant row of the run, as stored (JSON arrays as text).
pub record RunGrantRow {
  pub credentialNames: String
  pub repoSource: String
  pub appRepos: String
  pub modelSource: String
}

/// What was read back for one run. `known = false` for the posture or counts means
/// they could not be read.
pub record RunFacts {
  pub runRef: String
  pub harness: String
  pub networkPolicy: String
  pub oversightMode: String
  pub grants: List[RunGrantRow]
  pub decisionsKnown: Bool
  pub approved: Int
  pub denied: Int
  /// The decisions that were permission prompts (`approved` and `denied` also count
  /// secret requests, whose tool call is prompted too and must not be counted twice).
  pub promptDecisions: Int
}

/// The number of `tool_use` steps among the captured objects.
pub func toolUseCount(objects: in List[ProvenanceObject]): Int {
  var n = 0
  var i = 0
  while i < objects.count {
    match objects[i] {
      case StepObject(step) -> {
        match step.body {
          case ToolUseBody(_, _, _, _) -> { n = n + 1 }
          case _ -> ()
        }
      }
      case _ -> ()
    }
    i = i + 1
  }
  return n
}

// A stored JSON array of strings, or None when it is not one.
func stringArray(text: in String): Option[List[String]] {
  val items = match parse(text) {
    case Ok(JArray(xs)) -> xs
    case _ -> return None
  }
  val names: List[String] = newList()
  var i = 0
  while i < items.count {
    match items[i] {
      case JString(s) -> names.add(s)
      case _ -> return None
    }
    i = i + 1
  }
  return Some(value = names)
}

func contains(names: in List[String], name: in String): Bool {
  var i = 0
  while i < names.count {
    if names[i] == name {
      return true
    }
    i = i + 1
  }
  return false
}

// The union of `column` over the rows, or None if any row does not parse or the
// result is out of testamur's bounds. For an org-proxy row the model key names are
// the proxy token's scope, not names delivered to the container, so they are left out.
func unionOf(grants: in List[RunGrantRow], repos: in Bool): Option[List[String]] {
  val acc: List[String] = newList()
  var i = 0
  while i < grants.count {
    val g = grants[i]
    val names = match stringArray(if repos { g.appRepos } else { g.credentialNames }) {
      case Some(n) -> n
      case None -> return None
    }
    var j = 0
    while j < names.count {
      val name = names[j]
      var scopeOnly = false
      if not repos and g.modelSource == "org_proxy" {
        for model in CloudAgents.OrgModelSelection.modelEnvNames() {
          if model == name {
            scopeOnly = true
          }
        }
      }
      if not scopeOnly and not contains(acc, name) {
        if name.length == 0 or name.length > maxStringLength or acc.count >= maxListLength {
          return None
        }
        acc.add(name)
      }
      j = j + 1
    }
    i = i + 1
  }
  return Some(value = acc)
}

// Whether a row hands the container a GitHub credential other than the App token:
// any GitHub-looking name (a vault PAT under `GH_TOKEN`, a requested secret).
func otherGitHubCredential(g: in RunGrantRow): Bool {
  val names = match stringArray(g.credentialNames) {
    case Some(n) -> n
    case None -> return true
  }
  val appToken = g.repoSource == "app_token" or g.repoSource == "app_token_renewal" or g.repoSource == "platform_token"
  var i = 0
  while i < names.count {
    val name = names[i]
    if CloudAgents.RunnerCredentials.isGitHubCredentialName(name) and
      not (appToken and name == CloudAgents.RunnerCredentials.repoCredentialName) {
      return true
    }
    i = i + 1
  }
  return false
}

// The App token's repositories (E4): unknown once the run held any other GitHub
// credential, whose reach the runner does not know; empty when it held none.
func repositories(grants: in List[RunGrantRow]): Option[List[String]] {
  var i = 0
  while i < grants.count {
    val source = grants[i].repoSource
    if source != "app_token" and source != "app_token_renewal" and source != "platform_token" and source != "none" and
      source != "request_secret" {
      return None
    }
    if otherGitHubCredential(grants[i]) {
      return None
    }
    i = i + 1
  }
  return unionOf(grants, true)
}

func ent(key: in String, value: in JsonValue): JsonEntry {
  return JsonEntry(key = key, value = value)
}

func text(s: in String): JsonValue {
  return JString(value = s)
}

func unknown(): JsonValue {
  return text("unknown")
}

func count(n: in Int): JsonValue {
  return JInt(value = n.toLong())
}

func object(entries: in List[JsonEntry]): JsonValue {
  return JObject(entries = entries)
}

func one(key: in String, value: in JsonValue): JsonValue {
  val e: List[JsonEntry] = newList()
  e.add(ent(key, value))
  return object(e)
}

func names(value: in Option[List[String]]): JsonValue {
  match value {
    case None -> return unknown()
    case Some(list) -> {
      val items: List[JsonValue] = newList()
      var i = 0
      while i < list.count {
        items.add(text(list[i]))
        i = i + 1
      }
      return JArray(items = items)
    }
  }
}

func bounded(s: in String, fallback: in String): String {
  if s.length == 0 or s.length > maxStringLength {
    return fallback
  }
  return s
}

/// The `run` object for one captured run with `toolUses` tool calls. With no grant
/// row the credentials and repositories are unknown.
pub func runObject(facts: in RunFacts, toolUses: in Int): JsonValue {
  val mode = if facts.oversightMode == "prompted" or facts.oversightMode == "bypassed" { facts.oversightMode } else { "unknown" }
  val network = if facts.networkPolicy == "none" or facts.networkPolicy == "restricted" or facts.networkPolicy == "full" {
    facts.networkPolicy
  } else {
    "unknown"
  }

  val scopeEntries: List[JsonEntry] = newList()
  scopeEntries.add(ent("network", text(network)))
  scopeEntries.add(ent("repos", if facts.grants.count == 0 { unknown() } else { names(repositories(facts.grants)) }))
  scopeEntries.add(ent("credentialNames", if facts.grants.count == 0 { unknown() } else { names(unionOf(facts.grants, false)) }))

  val oversight: List[JsonEntry] = newList()
  oversight.add(ent("mode", text(mode)))
  oversight.add(ent("approved", if facts.decisionsKnown { count(facts.approved) } else { unknown() }))
  oversight.add(ent("denied", if facts.decisionsKnown { count(facts.denied) } else { unknown() }))
  var auto = unknown()
  if mode == "prompted" and facts.decisionsKnown {
    val rest = toolUses - facts.promptDecisions
    auto = count(if rest < 0 { 0 } else { rest })
  }
  oversight.add(ent("autoAllowed", auto))

  val egress: List[JsonEntry] = newList()
  egress.add(ent("via", unknown()))
  egress.add(ent("coverage", unknown()))
  egress.add(ent("denied", unknown()))
  egress.add(ent("unclassified", unknown()))

  val top: List[JsonEntry] = newList()
  top.add(ent("ref", text(bounded(facts.runRef, "unreferenced"))))
  top.add(ent("harness", text(bounded(facts.harness, "claude"))))
  top.add(ent("harnessVersion", unknown()))
  top.add(ent("imageDigest", unknown()))
  top.add(ent("scope", object(scopeEntries)))
  top.add(ent("oversight", object(oversight)))
  top.add(ent("control", one("cancellable", JBool(value = true))))
  top.add(ent("egress", object(egress)))
  top.add(ent("deps", one("viaProxy", unknown())))
  return object(top)
}
