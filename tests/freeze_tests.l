@test_module
package CloudAgents.FreezeTests

import Std.Core
import Std.Testing
import CloudAgents.Freeze

func keyOf(kind: in String, tenantId: in String, userId: in String): FreezeKey {
  return FreezeKey(kind = kind, tenantId = tenantId, userId = userId)
}

func freezeOf(kind: in String, tenantId: in String, userId: in String): ActiveFreeze {
  return ActiveFreeze(kind = kind, tenantId = tenantId, userId = userId, reason = "r", frozenBy = "op", frozenAt = "t", byOperator = true, placedByRole = "operator")
}

// ─── Scope validation ────────────────────────────────────────────────────────
test "validateKey accepts each scope with exactly its ids" {
  match validateKey("global", "", "") {
    case Ok(k) -> assertEqual(k.kind, "global", "global")
    case Err(e) -> assertTrue(false, "global must validate: " + e)
  }
  match validateKey("tenant", "org-1", "") {
    case Ok(k) -> assertEqual(k.tenantId, "org-1", "tenant id kept")
    case Err(e) -> assertTrue(false, "tenant must validate: " + e)
  }
  match validateKey("user", "", "u1") {
    case Ok(k) -> assertEqual(k.userId, "u1", "user id kept")
    case Err(e) -> assertTrue(false, "user across tenants must validate: " + e)
  }
  match validateKey("user", "org-1", "u1") {
    case Ok(k) -> assertEqual(targetLabel(k), "user:u1@org-1", "user in a tenant")
    case Err(e) -> assertTrue(false, "user in tenant must validate: " + e)
  }
}

test "validateKey refuses an unknown scope, missing ids, stray ids and hostile ids" {
  assertTrue(keyRefused(validateKey("", "", "")), "empty scope")
  assertTrue(keyRefused(validateKey("everything", "", "")), "unknown scope")
  assertTrue(keyRefused(validateKey("GLOBAL", "", "")), "case sensitive")
  assertTrue(keyRefused(validateKey("global", "org-1", "")), "global names no tenant")
  assertTrue(keyRefused(validateKey("global", "", "u1")), "global names no user")
  assertTrue(keyRefused(validateKey("tenant", "", "")), "tenant needs an id")
  assertTrue(keyRefused(validateKey("tenant", "org-1", "u1")), "tenant names no user")
  assertTrue(keyRefused(validateKey("user", "org-1", "")), "user needs an id")
  assertTrue(keyRefused(validateKey("tenant", "org\n1", "")), "newline in an id")
  assertTrue(keyRefused(validateKey("tenant", "org\"1", "")), "quote in an id")
  assertTrue(keyRefused(validateKey("user", "", "a=b")), "equals sign in an id")
}

func keyRefused(r: in Result[FreezeKey, String]): Bool {
  return match r {
    case Ok(_) -> false
    case Err(_) -> true
  }
}

test "cleanReason sanitises and caps" {
  assertEqual(cleanReason("incident \"7\"\r\nnext=1"), "incident _7___next_1", "hostile characters become underscores")
  var long = ""
  var i = 0
  while i < 900 {
    long = long + "x"
    i = i + 1
  }
  assertEqualInt(cleanReason(long).length.toInt(), maxReasonLen, "capped")
}

// ─── The decision ────────────────────────────────────────────────────────────
test "appliesTo: a global freeze applies to everyone" {
  assertTrue(appliesTo(freezeOf("global", "", ""), "t1", "u1"), "global applies")
}

test "appliesTo: a tenant freeze applies to that tenant only" {
  val f = freezeOf("tenant", "org-1", "")
  assertTrue(appliesTo(f, "org-1", "anyone"), "same tenant")
  assertFalse(appliesTo(f, "org-2", "anyone"), "another tenant")
  assertFalse(appliesTo(f, "", "anyone"), "no tenant")
}

test "appliesTo: a user freeze in a tenant applies in that tenant only, across tenants when none is named" {
  val inTenant = freezeOf("user", "org-1", "u1")
  assertTrue(appliesTo(inTenant, "org-1", "u1"), "that user in that tenant")
  assertFalse(appliesTo(inTenant, "org-2", "u1"), "that user elsewhere")
  assertFalse(appliesTo(inTenant, "org-1", "u2"), "another user in that tenant")
  val everywhere = freezeOf("user", "", "u1")
  assertTrue(appliesTo(everywhere, "org-1", "u1"), "everywhere: one tenant")
  assertTrue(appliesTo(everywhere, "personal:u1", "u1"), "everywhere: personal tenant")
  assertFalse(appliesTo(everywhere, "org-1", "u2"), "everywhere: another user")
  assertFalse(appliesTo(freezeOf("bogus", "", ""), "t", "u"), "an unknown kind applies to nothing")
}

test "firstMatch finds the widest applicable freeze, or none" {
  val actives: slice[ActiveFreeze] = [freezeOf("user", "", "u1"), freezeOf("tenant", "org-1", ""), freezeOf("global", "", "")]
  match firstMatch(actives, "org-1", "u1") {
    case Some(f) -> assertEqual(f.kind, "global", "global wins")
    case None -> assertTrue(false, "a freeze applies")
  }
  val noGlobal: slice[ActiveFreeze] = [freezeOf("user", "", "u1"), freezeOf("tenant", "org-1", "")]
  match firstMatch(noGlobal, "org-1", "u1") {
    case Some(f) -> assertEqual(f.kind, "tenant", "tenant before user")
    case None -> assertTrue(false, "a freeze applies")
  }
  match firstMatch(noGlobal, "org-9", "u9") {
    case Some(_) -> assertTrue(false, "nothing applies to an unrelated tenant and user")
    case None -> assertTrue(true, "no match")
  }
  val none: slice[ActiveFreeze] = []
  match firstMatch(none, "t", "u") {
    case Some(_) -> assertTrue(false, "no freezes, no match")
    case None -> assertTrue(true, "empty list")
  }
}

test "refusal messages name the scope only and the unreadable state is a refusal too" {
  val f = ActiveFreeze(kind = "tenant", tenantId = "org-1", userId = "", reason = "secret incident detail", frozenBy = "alice", frozenAt = "t", byOperator = false, placedByRole = "owner")
  val m = refusalMessage(f)
  assertTrue(m.startsWith("frozen:"), "starts with frozen:")
  assertFalse(m.contains("secret incident detail"), "no reason text")
  assertFalse(m.contains("alice"), "no actor")
  assertTrue(unknownStateMessage().startsWith("frozen:"), "unreadable state refuses")
}

// ─── Authorisation ───────────────────────────────────────────────────────────
// authorize(isOperator, callerRole, callerTenant, key, targetRole, placedByRole, lifting, callerFrozen)
func may(
  callerRole: in String, key: in FreezeKey, targetRole: in String, placedBy: in String, lifting: in Bool, frozen: in Bool
): Bool {
  return authorize(false, callerRole, "org-1", key, targetRole, placedBy, lifting, frozen).allowed
}

test "the operator may use every scope and lift any freeze" {
  assertTrue(authorize(true, "", "", keyOf("global", "", ""), "", "operator", true, true).allowed, "global, even frozen")
  assertTrue(authorize(true, "", "", keyOf("tenant", "org-1", ""), "", "", false, false).allowed, "any tenant")
  assertTrue(authorize(true, "", "", keyOf("user", "", "u1"), "", "operator", true, false).allowed, "a user everywhere")
}

test "an owner may freeze their own tenant and its members; an admin may freeze members but not the tenant" {
  assertTrue(may("owner", keyOf("tenant", "org-1", ""), "", "", false, false), "owner, own tenant")
  assertFalse(may("admin", keyOf("tenant", "org-1", ""), "", "", false, false), "an admin may not freeze the whole organisation")
  assertFalse(may("admin", keyOf("tenant", "org-1", ""), "", "admin", true, false), "nor lift a tenant-wide freeze")
  assertTrue(may("admin", keyOf("user", "org-1", "u2"), "member", "", false, false), "admin, a member")
  assertTrue(may("owner", keyOf("user", "org-1", "u3"), "owner", "", false, false), "owner, another owner")
  assertTrue(may("admin", keyOf("user", "org-1", "u2"), "admin", "", false, false), "admin, another admin")
}

test "a plain member or a stranger may use nothing, and a stranger learns nothing" {
  val m = authorize(false, "member", "org-1", keyOf("tenant", "org-1", ""), "", "", false, false)
  assertFalse(m.allowed, "member refused")
  assertEqual(m.kind, "forbidden", "member gets forbidden")
  val s = authorize(false, "", "org-1", keyOf("tenant", "org-1", ""), "", "", false, false)
  assertFalse(s.allowed, "stranger refused")
  assertEqual(s.kind, "not_found", "stranger gets not_found")
}

test "an owner or admin cannot reach another tenant, the whole deployment, or a user everywhere" {
  assertFalse(may("owner", keyOf("tenant", "org-2", ""), "", "", false, false), "another tenant")
  assertFalse(may("owner", keyOf("global", "", ""), "", "", false, false), "global")
  assertFalse(may("owner", keyOf("user", "", "u1"), "owner", "", false, false), "a user in every tenant")
  assertFalse(may("owner", keyOf("user", "org-2", "u1"), "owner", "", false, false), "a user in another tenant")
}

test "a user freeze needs an active member, and only an owner may freeze an owner" {
  assertFalse(may("owner", keyOf("user", "org-1", "ghost"), "", "", false, false), "not a member")
  assertFalse(may("admin", keyOf("user", "org-1", "boss"), "owner", "", false, false), "admin cannot freeze an owner")
}

test "a freeze is lifted only by the role that placed it or a higher one" {
  assertFalse(may("owner", keyOf("user", "org-1", "u2"), "member", "operator", true, false), "an owner cannot lift an operator freeze")
  assertFalse(may("admin", keyOf("user", "org-1", "u2"), "member", "owner", true, false), "an admin cannot lift an owner's freeze")
  assertTrue(may("owner", keyOf("user", "org-1", "u2"), "member", "owner", true, false), "an owner lifts an owner's")
  assertTrue(may("owner", keyOf("user", "org-1", "u2"), "member", "admin", true, false), "an owner lifts an admin's")
  assertTrue(may("admin", keyOf("user", "org-1", "u2"), "member", "admin", true, false), "an admin lifts an admin's")
  assertTrue(may("admin", keyOf("user", "org-1", "u2"), "member", "", true, false), "a freeze with no placer recorded is liftable")
  assertTrue(may("owner", keyOf("tenant", "org-1", ""), "", "operator", false, false), "freezing again over an operator freeze is fine")
}

test "a caller who is frozen may not unfreeze anything, but the operator may" {
  assertFalse(may("owner", keyOf("tenant", "org-1", ""), "", "owner", true, true), "a frozen owner cannot lift their own tenant freeze")
  assertFalse(may("admin", keyOf("user", "org-1", "me"), "admin", "owner", true, true), "a frozen admin cannot lift the freeze on themselves")
  assertFalse(may("owner", keyOf("user", "org-1", "u2"), "member", "owner", true, true), "nor anyone else's")
  assertTrue(may("owner", keyOf("user", "org-1", "u2"), "member", "", false, true), "a frozen caller may still freeze others")
  assertTrue(authorize(true, "", "", keyOf("tenant", "org-1", ""), "", "owner", true, true).allowed, "the operator is never blocked")
}

test "roles rank operator over owner over admin, and placerRole names the operator" {
  assertTrue(roleRank("operator") > roleRank("owner"), "operator above owner")
  assertTrue(roleRank("owner") > roleRank("admin"), "owner above admin")
  assertTrue(roleRank("admin") > roleRank(""), "admin above none")
  assertEqual(placerRole(true, ""), "operator", "operator token")
  assertEqual(placerRole(false, "admin"), "admin", "an admin")
  assertTrue(mayLift("owner", "owner"), "equal rank lifts")
  assertFalse(mayLift("admin", "owner"), "lower rank does not")
}

// ─── The stop summary ────────────────────────────────────────────────────────
test "the stop summary counts each outcome and the total" {
  var s = emptySummary()
  s = addStopped(s)
  s = addStopped(s)
  s = addFailed(s)
  s = addNoContainer(s)
  s = addSkipped(s)
  s = addUnknown(s)
  assertEqualInt(s.listed, 6, "listed")
  assertEqualInt(s.skipped, 1, "skipped")
  assertEqualInt(s.unknown, 1, "unknown")
  assertEqualInt(s.stopped, 2, "stopped")
  assertEqualInt(s.failed, 1, "failed")
  assertEqualInt(s.noContainer, 1, "no container")
}

test "a batch is truncated when the store returned more than the cap" {
  assertFalse(batchTruncated(5000, 5000), "exactly the cap is complete")
  assertTrue(batchTruncated(5001, 5000), "one more means something was left")
  assertFalse(batchTruncated(0, 5000), "nothing")
  assertTrue(batchTruncated(3, 2), "a small cap")
}

test "a session with no container is unknown only after the start grace" {
  assertFalse(isUnknownNoContainer("", 10), "recently started: mid-start")
  assertFalse(isUnknownNoContainer("", startGraceSeconds), "at the grace: still mid-start")
  assertTrue(isUnknownNoContainer("", startGraceSeconds + 1), "past the grace with no container")
  assertFalse(isUnknownNoContainer("ctr-1", 100000), "a known container is never unknown")
}
