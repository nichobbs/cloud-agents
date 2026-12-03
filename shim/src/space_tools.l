//! src/space_tools.l — CloudAgents.Shim.SpaceTools: the feature-space
//! space_* MCP tools (cloud-agents docs/superpowers plan "Feature space MVP").
//!
//! Deliberately logic-free, like CloudAgents.Shim.LedgerTools: each tool
//! forwards its raw MCP `arguments` object to the host's
//! `POST /api/sessions/{id}/callbacks/space/{op}`, where
//! CloudAgents.SpaceCallbacks decodes and validates it, so the argument
//! contract lives in one place. The host answers every authenticated call with
//! 200 and an envelope `{ok, error, reply}`: `ok` "true" returns `reply` as the
//! tool's text, anything else becomes an `isError` result carrying `error`.
//!
//! Agents read the shared plan and contract, propose changes and ask questions.
//! They never decide: there is no approve/decide/withdraw tool, and the host
//! sets who raised a proposal from the session token, not from these arguments.
package CloudAgents.Shim.SpaceTools

import Std.Core
import Std.Collections
import Std.JsonValue
import Mcp
import CloudAgents.Shim.Transport

// ── Transport ─────────────────────────────────────────────────────────────────
/// The shim's one outbound call for every space tool, as an interface so the
/// tools can be tested against an in-memory fake.
pub interface SpaceTransport {
  func call(op: in String, argumentsJson: in String): Result[String, String]
}

pub record HttpSpaceTransport {
  pub baseUrl: String
  pub sessionId: String
  pub token: String
}

impl SpaceTransport for HttpSpaceTransport {
  func call(op: in String, argumentsJson: in String): Result[String, String] {
    CloudAgents.Shim.Transport.postJsonWithBearer(
      self.baseUrl + "/api/sessions/" + self.sessionId + "/callbacks/space/" + op,
      self.token,
      argumentsJson
    )
  }
}

/// Mirrors CloudAgents.LedgerHandlers.LedgerToolEnvelope field-for-field (the
/// host reuses that envelope for the space route).
@generate(Json)
pub record SpaceToolEnvelope {
  pub ok: String
  pub error: String
  pub reply: String
}

func decodeEnvelope(body: in String): Option[SpaceToolEnvelope] {
  return try {
    match SpaceToolEnvelope.fromJson(body) {
      case Ok(e) -> Some(value = e)
      case Err(_) -> None
    }
  } catch Bug as b {
    None
  }
}

/// Forward one tool call and map the host's envelope to a tool result.
pub func invokeSpace(transport: in SpaceTransport, op: in String, args: in Option[JsonValue]): McpToolResult {
  // A wildcard, not `case None` (see CloudAgents.Shim.LedgerTools.invokeLedger).
  val body = match args { case Some(v) -> writeValue(v); case _ -> "{}" }
  val raw = match transport.call(op, body) {
    case Ok(b) -> b
    case Err(e) -> return toolErrorResult(spaceTransportFailureMessage(op, e))
  }
  return match decodeEnvelope(raw) {
    case None -> toolErrorResult("malformed response from the cloud-agents host")
    case Some(env) -> if env.ok == "true" {
      toolTextResult(env.reply)
    } else {
      toolErrorResult(nonEmptySpaceError(op, env.error))
    }
  }
}

/// What the agent is told when the host call itself failed. A rejected
/// credential or a missing route fails the same way on every call, so the
/// agent is told to surface it rather than retry.
pub func spaceTransportFailureMessage(op: in String, transportError: in String): String {
  if transportError.contains("(401)") or transportError.contains("(403)") {
    var status = "HTTP 403"
    if transportError.contains("(401)") {
      status = "HTTP 401"
    }
    return "the feature space rejected this container's credentials (" + status +
      "), so every space call this run will fail. Tell the user the space tools are unavailable and put the proposals or questions you would have raised in your reply instead."
  }
  if transportError.contains("(404)") {
    return "the cloud-agents host has no feature space support for this session (HTTP 404), so space calls will not work this run. Tell the user, and put what you would have raised in your reply instead."
  }
  return "the feature space is unreachable (" + transportError + "); carry on and retry " + op + " later."
}

/// The host's error text, or a message naming the operation when it sent none.
pub func nonEmptySpaceError(op: in String, hostError: in String): String {
  if hostError.trim().length.toInt() > 0 {
    return hostError
  }
  return "the feature space refused " + op +
    " without saying why; check the arguments against the tool's schema and retry once."
}

/// One space_* tool: which host operation it forwards to.
pub record SpaceTool {
  pub transport: SpaceTransport
  pub op: String
}

impl McpToolHandler for SpaceTool {
  func call(args: in Option[JsonValue]): Result[McpToolResult, String] {
    try {
      Ok(value = invokeSpace(self.transport, self.op, args))
    } catch Bug as b {
      Ok(value = toolErrorResult("internal error in cloud-agents-shim: " + b.message))
    }
  }
}

// ── Schemas ───────────────────────────────────────────────────────────────────
func prop(name: in String, typ: in String, description: in String): JsonField {
  JsonField(
    name = name,
    value = JObject(
      fields = [
        JsonField(name = "type", value = JString(value = typ)),
        JsonField(name = "description", value = JString(value = description))
      ]
    )
  )
}

// JObject/JArray hold List[...]; a slice variable passed to them is not
// converted (only a literal written at the construction site is), so the
// dynamic ones below build real Lists (docs/lyric/gotchas.md).
func stringValues(values: in slice[String]): List[JsonValue] {
  val items: List[JsonValue] = newList()
  var i = 0
  while i < values.length {
    items.add(JString(value = values[i]))
    i = i + 1
  }
  return items
}

func fieldList(props: in slice[JsonField]): List[JsonField] {
  val fields: List[JsonField] = newList()
  var i = 0
  while i < props.length {
    fields.add(props[i])
    i = i + 1
  }
  return fields
}

func enumProp(name: in String, values: in slice[String], description: in String): JsonField {
  val items = stringValues(values)
  JsonField(
    name = name,
    value = JObject(
      fields = [
        JsonField(name = "type", value = JString(value = "string")),
        JsonField(name = "enum", value = JArray(items = items)),
        JsonField(name = "description", value = JString(value = description))
      ]
    )
  )
}

func listProp(name: in String, description: in String): JsonField {
  JsonField(
    name = name,
    value = JObject(
      fields = [
        JsonField(name = "type", value = JString(value = "array")),
        JsonField(
          name = "items",
          value = JObject(fields = [JsonField(name = "type", value = JString(value = "string"))])
        ),
        JsonField(name = "description", value = JString(value = description))
      ]
    )
  )
}

func schema(props: in slice[JsonField], required: in slice[String]): JsonValue {
  JObject(
    fields = [
      JsonField(name = "type", value = JString(value = "object")),
      JsonField(name = "properties", value = JObject(fields = fieldList(props))),
      JsonField(name = "required", value = JArray(items = stringValues(required)))
    ]
  )
}

pub func noArgsSpaceSchema(): JsonValue {
  // Typed empties: an untyped `[]` argument materialises as List<object>
  // and fails the JsonField cast at runtime.
  val noProps: slice[JsonField] = []
  val noRequired: slice[String] = []
  schema(noProps, noRequired)
}

pub func proposeSchema(): JsonValue {
  schema(
    [
      enumProp(
        "kind",
        ["plan_change", "contract_change", "question"],
        "plan_change: you want the approved plan changed. contract_change: you want the shared interface contract changed (an API, schema or boundary other sessions rely on). question: you need a decision or an answer from the people in the space."
      ),
      prop("title", "string", "One line, at most 200 characters."),
      prop("detail", "string", "Optional markdown: the situation, what you found, why it matters. At most 20000 characters."),
      listProp("optionsConsidered", "The options you weighed (at most 20, each at most 1000 characters)."),
      prop("recommendation", "string", "Which option you recommend and why. Always include one."),
      prop(
        "proposedBody",
        "string",
        "Required for plan_change and contract_change: the COMPLETE new text of the plan or contract if the proposal is approved (not a diff). At most 100000 characters. Leave empty for a question."
      )
    ],
    ["kind", "title"]
  )
}

pub func checkDecisionsSchema(): JsonValue {
  schema(
    [
      prop(
        "sinceVersion",
        "integer",
        "The contract version you last saw (the contractVersion from space_get_context or an earlier space_check_decisions). Returns contract versions after it and the proposals decided since. 0 or absent returns everything."
      )
    ],
    []
  )
}

// ── Tool table ────────────────────────────────────────────────────────────────
/// One tool's registration data. `op` is the host route segment.
pub record SpaceToolSpec {
  pub name: String
  pub op: String
  pub description: String
}

/// Every space tool, in registration order. The names are kept in sync by hand
/// with cloud-agents' CloudAgents.Profiles.validShimToolNames (and the other
/// copies CI checks); shim/src/main.l registers each through its own
/// toolIsEnabled gate.
pub func spaceToolSpecs(): slice[SpaceToolSpec] {
  [
    SpaceToolSpec(
      name = "space_get_context",
      op = "get-context",
      description = "Feature space: call at the start of every run, and after any context compaction, when this session is part of a feature space. Returns the approved plan, the current interface contract and its version, the open and recently decided proposals, and this session's area (the part of the plan you own). Stay within your area and respect the contract."
    ),
    SpaceToolSpec(
      name = "space_propose",
      op = "propose",
      description = "Feature space: call when you need the plan or the shared contract to change, or need a decision from the people in the space. You propose; you never decide. Include the options you weighed and a recommendation. Keep working on what the current plan and contract allow while it is open, and look for the outcome with space_check_decisions."
    ),
    SpaceToolSpec(
      name = "space_check_decisions",
      op = "check-decisions",
      description = "Feature space: call before you change or depend on a shared interface, before opening a PR, and periodically on long runs. Returns the contract versions newer than sinceVersion and the proposals decided since, so you pick up an approved or rejected change before building on a stale contract."
    )
  ]
}

/// The input schema for a space tool, by op.
pub func schemaForSpaceOp(op: in String): JsonValue {
  if op == "propose" {
    return proposeSchema()
  }
  if op == "check-decisions" {
    return checkDecisionsSchema()
  }
  return noArgsSpaceSchema()
}
