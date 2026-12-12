//! Offline pins for the organisation model key routes (docs/org-model-credentials.md sections 2.2,
//! 2.3 and 2.8): no API code decrypts the table (the model proxy's authorisation service, src/handlers/model_auth.l,
//! is the one reader), the three routes are registered exactly once with the right methods, the hand-off
//! allowlist and the CSRF rule treat them as they must, the audit actions exist and are named, and
//! the pure name and message rules never echo input. No database needed.
@test_module
package CloudAgents.OrgModelCredentialPinTests

import Std.Core
import Std.File
import Std.Testing
import CloudAgents.Audit
import CloudAgents.Handoff
import CloudAgents.OrgModelCredentialHandlers
import CloudAgents.OrgModelCredentials
import CloudAgents.WebSession

@externStatic
@externTarget("System.IO.Directory.GetFiles")
func dirFiles(path: in String, pattern: in String): slice[String] = []

@externStatic
@externTarget("System.IO.Directory.GetDirectories")
func dirDirs(path: in String): slice[String] = []

func filesUnder(dir: in String, depth: in Int): slice[String] {
  var found = dirFiles(dir, "*.l")
  if depth > 6 {
    return found
  }
  val subs = dirDirs(dir)
  var i = 0
  while i < subs.length.toInt() {
    val inner = filesUnder(subs[i], depth + 1)
    var k = 0
    while k < inner.length.toInt() {
      found = found.append(inner[k])
      k = k + 1
    }
    i = i + 1
  }
  return found
}

func textOf(path: in String): String {
  return match Std.File.readText(path) {
    case Ok(t) -> t
    case Err(_) -> panic("unreadable: " + path)
  }
}

func occurrences(text: in String, needle: in String): Int {
  var n = 0
  var from = 0
  val len = needle.length.toInt()
  val total = text.length.toInt()
  while from + len <= total {
    if text.substring(from, len) == needle {
      n = n + 1
      from = from + len
    } else {
      from = from + 1
    }
  }
  return n
}

// ─── Nothing in the API decrypts this table ──────────────────────────────────
test "only the store and the model proxy's authorisation service mention modelCredentialValue: no handler, route or run path decrypts an organisation key" {
  val files = filesUnder("src", 0)
  assertTrue(files.length.toInt() > 50, "the source tree is listed")
  var offenders = ""
  var i = 0
  while i < files.length.toInt() {
    val path = files[i]
    // The store is the definition; `handlers/model_auth.l` (CloudAgents.ModelAuth, the `--model-auth` mode) is the one
    // deliberate reader. tests/model_auth_pin_tests.l pins that it never logs or returns the value anywhere else.
    val allowed = path.endsWith("pgstore/tenant_model_credentials.l") or path.endsWith("handlers/model_auth.l")
    if not allowed {
      if textOf(path).contains("modelCredentialValue") {
        offenders = offenders + " " + path
      }
    }
    i = i + 1
  }
  assertEqual(offenders, "", "files calling modelCredentialValue (the store and src/handlers/model_auth.l are the only allowed ones)")
}

test "only the schema, the store and the re-encryption target mention the table or its ciphertext column" {
  val files = filesUnder("src", 0)
  var offenders = ""
  var i = 0
  while i < files.length.toInt() {
    val path = files[i]
    val allowed = path.endsWith("pg/schema.l") or path.endsWith("pgstore/tenant_model_credentials.l") or path.endsWith("pgstore/reencrypt.l")
    if not allowed {
      val text = textOf(path)
      if text.contains("tenant_model_credentials") {
        offenders = offenders + " " + path
      }
    }
    i = i + 1
  }
  assertEqual(offenders, "", "files naming the table")
}

test "the route handlers never touch the crypto layer or the stored ciphertext" {
  val text = textOf("src/handlers/org_model_credentials.l")
  assertFalse(text.contains("decrypt("), "no decrypt call")
  assertFalse(text.contains("CloudAgents.Crypto"), "no crypto import")
  assertFalse(text.contains("value_encrypted"), "no ciphertext column")
  assertFalse(text.contains("modelCredentialValue"), "no reader")
  assertTrue(text.contains("listNames"), "the listing is the names-only reader")
}

// ─── Routes ──────────────────────────────────────────────────────────────────
test "the three routes are registered once each, with the right method, to the model key handlers" {
  val src = textOf("src/main.l")
  assertEqualInt(occurrences(src, "Web.addGet(router, \"/api/orgs/{oid}/model-credentials\", RouteListOrgModelCredentials())"), 1, "list")
  assertEqualInt(occurrences(src, "Web.addPut(router, \"/api/orgs/{oid}/model-credentials/{name}\", RoutePutOrgModelCredential())"), 1, "set")
  assertEqualInt(occurrences(src, "Web.addDelete(router, \"/api/orgs/{oid}/model-credentials/{name}\", RouteRevokeOrgModelCredential())"), 1, "revoke")
  assertEqualInt(occurrences(src, "\"/api/orgs/{oid}/model-credentials"), 3, "no other registration under the path (a GET must not change state, and there is no POST twin)")
  assertTrue(src.contains("CloudAgents.OrgModelCredentialHandlers.listModelCredentialsHandler(pparam(req, \"oid\"))"), "the list handler")
  assertTrue(src.contains("CloudAgents.OrgModelCredentialHandlers.putModelCredentialHandler(pparam(req, \"oid\"), pparam(req, \"name\"), decoded)"), "the set handler")
  assertTrue(src.contains("CloudAgents.OrgModelCredentialHandlers.revokeModelCredentialHandler(pparam(req, \"oid\"), pparam(req, \"name\"))"), "the revoke handler")
}

test "a bad request body is answered by the generic 400 and never echoed" {
  val src = textOf("src/main.l")
  val at = src.indexOf("impl Web.Handler for RoutePutOrgModelCredential")
  assertTrue(at > 0, "the put route exists")
  val window = src.substring(at, 600)
  assertTrue(window.contains("case Err(_) -> return badBody()"), "a body that does not decode is the fixed 400, with no part of the body in it")
}

// ─── Hand-off tokens and browser sessions ────────────────────────────────────
test "the hand-off allowlist stays closed to the model key routes, in every method and spelling" {
  val bases: slice[String] = [
    "/api/orgs/o1/model-credentials",
    "/api/orgs/o1/model-credentials/ANTHROPIC_API_KEY",
    "/api/orgs/o1/model-credentials/",
    "/api/orgs/o1/model-credentials/ANTHROPIC_API_KEY/extra",
    "/api/orgs//model-credentials"
  ]
  val methods: slice[String] = ["GET", "PUT", "POST", "DELETE", "PATCH"]
  for p in bases {
    for m in methods {
      assertFalse(isAllowedRoute(classifyRoute(m, p).route), "an rf_ token must not reach " + m + " " + p)
    }
  }
}

test "PUT and DELETE are unsafe methods, so a cookie needs the CSRF token and a same-origin request for them" {
  assertFalse(isSafeMethod("PUT"), "PUT is unsafe")
  assertFalse(isSafeMethod("DELETE"), "DELETE is unsafe")
  assertTrue(isSafeMethod("GET"), "GET is safe, and the listing changes nothing")
}

// ─── Audit ───────────────────────────────────────────────────────────────────
test "the two audit actions are named, listed once and parse back" {
  assertEqual(actionName(ActOrgModelCredentialSet), "org_model_credential_set", "set")
  assertEqual(actionName(ActOrgModelCredentialRevoke), "org_model_credential_revoke", "revoke")
  var found = 0
  for a in allActions() {
    if a == ActOrgModelCredentialSet or a == ActOrgModelCredentialRevoke {
      found = found + 1
    }
  }
  assertEqualInt(found, 2, "both are in allActions")
  match parseAction("org_model_credential_set") {
    case Some(a) -> assertTrue(a == ActOrgModelCredentialSet, "parses to the set action")
    case None -> assertTrue(false, "org_model_credential_set must parse")
  }
  match parseAction("org_model_credential_revoke") {
    case Some(a) -> assertTrue(a == ActOrgModelCredentialRevoke, "parses to the revoke action")
    case None -> assertTrue(false, "org_model_credential_revoke must parse")
  }
  assertFalse(isReservedAction(ActOrgModelCredentialSet), "set is written")
  assertFalse(isReservedAction(ActOrgModelCredentialRevoke), "revoke is written")
}

test "the audit target names the key only when it is on the allowlist" {
  assertEqual(targetFor("org1", "ANTHROPIC_API_KEY"), "org:org1 name:ANTHROPIC_API_KEY", "a storable name is recorded")
  assertEqual(targetFor("org1", "GEMINI_API_KEY"), "org:org1 name:GEMINI_API_KEY", "the other storable name")
  assertEqual(targetFor("org1", "sk-ant-pasted-by-mistake"), "org:org1", "anything else is dropped")
  assertEqual(targetFor("org1", "anthropic_api_key"), "org:org1", "case matters")
  assertEqual(targetFor("org1", ""), "org:org1", "empty")
}

test "refusal messages are fixed text that never echoes a name or a value" {
  val codes: slice[String] = [
    "name_empty", "name_subscription_login", "name_reserved", "name_github", "name_not_storable",
    "value_empty", "value_too_long", "value_control_characters", "actor_operator", "anything-else"
  ]
  for c in codes {
    val m = refusalMessage(c)
    assertTrue(m.length.toInt() > 0, "a message for " + c)
    assertFalse(m.contains("sk-"), "no key material in " + c)
  }
  assertTrue(refusalMessage("name_subscription_login").contains("subscription login"), "says why a login is refused")
  assertTrue(refusalMessage("name_not_storable").contains("ANTHROPIC_API_KEY"), "lists what is allowed")
  assertTrue(refusalMessage("value_too_long").contains("4096"), "states the limit")
}
