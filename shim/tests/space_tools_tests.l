//! Tests for CloudAgents.Shim.SpaceTools: the space_* tools forward their raw
//! arguments to the host's space callback route and map its {ok, error, reply}
//! envelope to an MCP tool result. Agents only propose and read: the table has
//! no approve/decide/withdraw tool.
@test_module
package CloudAgents.Shim.SpaceToolsTests

import Std.Core
import Std.Testing
import Std.JsonValue
import Mcp
import CloudAgents.Shim.SpaceTools

record FakeSpaceTransport {
  pub var ok: Bool
  pub var body: String
  pub var error: String
  pub var lastOp: String
  pub var lastArguments: String
  pub var calls: Int
}

impl SpaceTransport for FakeSpaceTransport {
  func call(op: in String, argumentsJson: in String): Result[String, String] {
    self.lastOp = op
    self.lastArguments = argumentsJson
    self.calls = self.calls + 1
    if self.ok {
      Ok(value = self.body)
    } else {
      Err(error = self.error)
    }
  }
}

func fakeReplying(body: in String): FakeSpaceTransport {
  return FakeSpaceTransport(ok = true, body = body, error = "", lastOp = "", lastArguments = "", calls = 0)
}

func failingWith(error: in String): FakeSpaceTransport {
  return FakeSpaceTransport(ok = false, body = "", error = error, lastOp = "", lastArguments = "", calls = 0)
}

func onlyText(r: in McpToolResult): String {
  match r.content[0] {
    case TextContent(t) -> t
    case _ -> ""
  }
}

test "space tool specs are registered with the expected names" {
  val specs = spaceToolSpecs()
  assertEqualInt(specs.length, 3, "three tools")
  val names: slice[String] = ["space_get_context", "space_propose", "space_check_decisions"]
  val ops: slice[String] = ["get-context", "propose", "check-decisions"]
  var i = 0
  while i < specs.length {
    assertEqual(specs[i].name, names[i], "tool " + toString(i))
    assertEqual(specs[i].op, ops[i], "op " + toString(i))
    assertTrue(specs[i].description.startsWith("Feature space:"), "description says when to call it: " + specs[i].description)
    assertTrue(not specs[i].name.contains("approve") and not specs[i].name.contains("decide_"), "agents never decide")
    i = i + 1
  }
}

test "an ok envelope returns the host's reply as the tool text" {
  val fake = fakeReplying("{\"ok\":\"true\",\"error\":\"\",\"reply\":\"{\\\"area\\\":\\\"api\\\"}\"}")
  val args = JObject(fields = [JsonField(name = "title", value = JString(value = "Which queue?"))])
  val r = invokeSpace(fake, "propose", Some(value = args))
  assertTrue(not r.isError, "success")
  assertEqual(onlyText(r), "{\"area\":\"api\"}", "reply passed through verbatim")
  assertEqual(fake.lastOp, "propose", "op forwarded")
  assertTrue(fake.lastArguments.contains("Which queue?"), "arguments forwarded: " + fake.lastArguments)
}

test "an error envelope becomes an isError result carrying the host's message" {
  val fake = fakeReplying("{\"ok\":\"false\",\"error\":\"session is not in a space\",\"reply\":\"\"}")
  val r = invokeSpace(fake, "get-context", None)
  assertTrue(r.isError, "error")
  assertEqual(onlyText(r), "session is not in a space", "host message verbatim")
  assertEqual(fake.lastArguments, "{}", "absent arguments forward as {}")
}

test "an error envelope without a message still says what failed" {
  val r = invokeSpace(fakeReplying("{\"ok\":\"false\",\"error\":\"\",\"reply\":\"\"}"), "propose", None)
  assertTrue(r.isError, "error")
  assertTrue(onlyText(r).contains("propose"), onlyText(r))
}

test "a malformed host response is an error, not a crash" {
  val r = invokeSpace(fakeReplying("<html>502</html>"), "get-context", None)
  assertTrue(r.isError, "error")
  assertTrue(onlyText(r).contains("malformed"), onlyText(r))
}

test "a rejected credential tells the agent to surface it, not carry on" {
  val r = invokeSpace(failingWith("POST http://h/x failed: (401) Unauthorized."), "propose", None)
  assertTrue(r.isError, "error")
  assertTrue(onlyText(r).contains("HTTP 401"), onlyText(r))
  assertTrue(onlyText(r).contains("Tell the user"), onlyText(r))
  assertTrue(not onlyText(r).contains("carry on"), onlyText(r))
}

test "an unreachable host tells the agent to carry on" {
  val r = invokeSpace(failingWith("connection refused"), "check-decisions", None)
  assertTrue(r.isError, "error")
  assertTrue(onlyText(r).contains("unreachable"), onlyText(r))
  assertTrue(onlyText(r).contains("carry on"), onlyText(r))
}

test "a tool called through its handler with no arguments forwards {}" {
  val fake = fakeReplying("{\"ok\":\"true\",\"error\":\"\",\"reply\":\"{}\"}")
  val tool = SpaceTool(transport = fake, op = "get-context")
  match tool.call(None) {
    case Ok(r) -> assertTrue(not r.isError, onlyText(r))
    case Err(e) -> assertTrue(false, e)
  }
  assertEqual(fake.lastArguments, "{}", "no arguments forward as {}")
}

record ThrowingSpaceTransport {
  pub message: String
}

impl SpaceTransport for ThrowingSpaceTransport {
  func call(op: in String, argumentsJson: in String): Result[String, String] {
    panic(self.message)
  }
}

test "a crash inside a tool becomes an error result" {
  val tool = SpaceTool(transport = ThrowingSpaceTransport(message = "boom"), op = "propose")
  match tool.call(Some(value = JObject(fields = []))) {
    case Ok(r) -> {
      assertTrue(r.isError, "error result, not a crash")
      assertTrue(onlyText(r).contains("boom"), onlyText(r))
    }
    case Err(e) -> assertTrue(false, "handler returned Err: " + e)
  }
}

test "every op maps to its own schema" {
  assertTrue(
    writeValue(schemaForSpaceOp("propose")).contains("\"required\":[\"kind\",\"title\"]"),
    writeValue(schemaForSpaceOp("propose"))
  )
  val proposeSchema = writeValue(schemaForSpaceOp("propose"))
  assertTrue(
    proposeSchema.contains("optionsConsidered") and proposeSchema.contains("recommendation") and proposeSchema.contains("proposedBody") and
      proposeSchema.contains("detail"),
    proposeSchema
  )
  assertTrue(not proposeSchema.contains("raisedBy"), "the agent cannot name who raised it")
  assertTrue(writeValue(schemaForSpaceOp("check-decisions")).contains("sinceVersion"), "check-decisions")
  assertTrue(writeValue(schemaForSpaceOp("get-context")).contains("\"required\":[]"), "get-context takes none")
}
