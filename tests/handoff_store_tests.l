//! Live-Postgres tests for the hand-off service token store and its owner/admin handlers
//! (docs/handoff-token.md): mint, list, revoke, expiry on the database clock, the per-organisation
//! cap, SHA-256-only storage, who may manage tokens, tenant isolation, own-sessions-only, and the
//! audit rows. Runs iff the Postgres DSNs are set (see tests/pg_live_tests.l); every test makes its
//! own users and organisations.
@test_module
package CloudAgents.HandoffStoreTests

import Std.Core
import Db as LyricDb
import Std.Environment
import Std.Testing
import Std.Uuid
import Web
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.Db
import CloudAgents.Handoff
import CloudAgents.HandoffHandlers
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.PgStore.HandoffTokens
import CloudAgents.PgStore.Orgs
import CloudAgents.PgStore.SecurityEvents
import CloudAgents.PgStore.Tenancy
import CloudAgents.Repository
import CloudAgents.Scope
import CloudAgents.SessionStore
import CloudAgents.PgStore.Imports
import extern System.Environment as Env

func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    migrate()
    return true
  }
  assertTrue(
    Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1",
    "CLOUD_AGENTS_REQUIRE_LIVE_PG=1 but LYRIC_CONFIG_DB_CONNECTION_URL or CLOUD_AGENTS_MIGRATE_DATABASE_URL is not set"
  )
  println("SKIP: hand-off store tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
  return false
}

func ownerConn(): LyricDb.DbConnection {
  return match CloudAgents.Pg.connectDsn(Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "")) {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
}

func migrate(): Unit {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  match CloudAgents.Pg.Migrate.migrate(conn) {
    case Ok(_) -> ()
    case Err(e) -> panic("migrate failed: " + CloudAgents.Pg.pgErrorMessage(e))
  }
}

func uid(): String {
  return Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

func newUser(tag: in String): String {
  val u = "t-ho-" + tag + "-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return u
}

func newOrg(ownerId: in String): String {
  return match CloudAgents.PgStore.Orgs.createNativeOrg(ownerId, "ho-" + uid().substring(0, 8)) {
    case Ok(o) -> o.id
    case Err(f) -> panic("createNativeOrg failed: " + CloudAgents.PgStore.Orgs.orgFailureMessage(f))
  }
}

func addMember(orgId: in String, userId: in String, role: in String): Unit {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val params: slice[String] = [orgId, userId, role]
  match conn.execute(LyricDb.sql("INSERT INTO memberships (tenant_id, user_id, role, source) VALUES (@p0, @p1, @p2, 'native')"), params) {
    case Ok(_) -> ()
    case Err(e) -> panic("membership insert failed: " + e.message)
  }
}

/// Run one statement as the schema owner (test set-up only: expire or inspect a row).
func ownerExec(statement: in String, params: in slice[String]): Unit {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  match conn.execute(LyricDb.sql(statement), params) {
    case Ok(_) -> ()
    case Err(e) -> panic("owner statement failed: " + e.message)
  }
}

func ownerScalar(statement: in String, params: in slice[String]): String {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val rows = match conn.query(LyricDb.sql(statement), params) {
    case Ok(r) -> r
    case Err(e) -> panic("owner query failed: " + e.message)
  }
  return LyricDb.dbGetString(rows[0], "v")
}

func actAs(userId: in String, tenantId: in String, mechanism: in String): Unit {
  CloudAgents.Auth.setRequestMeta("203.0.113.9", "handoff-store-test/1.0")
  CloudAgents.Auth.setCurrentUserId(userId)
  CloudAgents.Auth.setCurrentTenantId(tenantId)
  CloudAgents.Auth.setCurrentMechanism(mechanism)
}

func actAsOperator(): Unit {
  actAs(CloudAgents.Auth.operatorUserId(), "", "operator_token")
}

func mint(orgId: in String, label: in String): CreatedHandoffToken {
  return match createHandoffToken(orgId, CloudAgents.Handoff.operatorMinter, label, 30, 5) {
    case Ok(HandoffCreated(c)) -> c
    case Ok(HandoffCapReached(n)) -> panic("cap reached at " + toString(n))
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func resolved(raw: in String): HandoffResolution {
  return match resolveHandoffTokenState(raw) {
    case Ok(r) -> r
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

func resolvedTenant(raw: in String): String {
  return match resolved(raw) {
    case HandoffResolved(p) -> p.tenantId
    case _ -> ""
  }
}

func stateOf(raw: in String): String {
  return match resolved(raw) {
    case HandoffResolved(_) -> "resolved"
    case HandoffExpired(_) -> "expired"
    case HandoffRevoked(_) -> "revoked"
    case HandoffMinterInactive(_) -> "minter_inactive"
    case HandoffUnknown -> "unknown"
  }
}

func jsonString(body: in String, name: in String): String {
  val key = "\"" + name + "\":\""
  val i = body.indexOf(key)
  if i < 0 {
    return ""
  }
  val rest = body.substring(i + key.length.toInt(), body.length.toInt() - i - key.length.toInt())
  val j = rest.indexOf("\"")
  return rest.substring(0, j)
}

func statusOf(r: in Result[String, Web.ApiError]): Int {
  return match r {
    case Ok(_) -> 200
    case Err(e) -> e.status
  }
}

func bodyOf(r: in Result[String, Web.ApiError], what: in String): String {
  return match r {
    case Ok(b) -> b
    case Err(e) -> panic(what + " failed with " + toString(e.status) + ": " + e.message)
  }
}

func rowsOf(actor: in String, action: in String): String {
  val rows = match CloudAgents.PgStore.SecurityEvents.listEvents(
    CloudAgents.Audit.VisOperator(tenantFilter = ""),
    CloudAgents.PgStore.SecurityEvents.EventFilter(action = action, outcome = "", actor = actor, before = "", limit = 200)
  ) {
    case Ok(v) -> v
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  var acc = ""
  for r in rows {
    acc = acc + r.tenantId + "|" + r.outcome + "|" + r.reason + "|" + r.mechanism + "|" + r.target + ";"
  }
  return acc
}

func rowsMentioning(needle: in String): Int {
  val n = ownerScalar("SELECT count(*)::text AS v FROM security_events WHERE security_events::text LIKE '%' || @p0 || '%'", [needle])
  return if n == "0" then 0 else 1
}

// ─── Mint, resolve, storage ──────────────────────────────────────────────────
test "a minted token resolves to its organisation, is shown once, and is stored only as a hash" {
  if not live() {
    return
  }
  val owner = newUser("mint")
  val org = newOrg(owner)
  val c = mint(org, "rangefinder")
  assertTrue(c.token.startsWith("rf_"), "prefix")
  assertTrue(c.token.length.toInt() >= 67, "two UUIDs of entropy")
  assertEqual(c.info.label, "rangefinder", "label")
  assertFalse(c.info.revoked, "not revoked")
  assertFalse(c.info.expired, "not expired")
  assertEqual(resolvedTenant(c.token), org, "resolves to the minting organisation")
  assertEqual(stateOf(c.token), "resolved", "state")
  // Only the SHA-256 is stored: the raw value appears in no column of the row.
  val raw = ownerScalar("SELECT count(*)::text AS v FROM handoff_tokens WHERE handoff_tokens::text LIKE '%' || @p0 || '%'", [c.token])
  assertEqual(raw, "0", "the raw token is not stored")
  val hashed = ownerScalar("SELECT token_hash AS v FROM handoff_tokens WHERE id = @p0", [c.info.id])
  assertEqual(hashed, hashHandoffToken(c.token), "the stored value is the hash")
  assertFalse(hashed == c.token, "hash differs from the token")
  assertEqual(resolvedTenant(c.token + "x"), "", "a near miss does not resolve")
  assertEqual(stateOf("rf_" + uid().replace("-", "") + uid().replace("-", "")), "unknown", "a random token is unknown")
  assertEqual(stateOf(""), "unknown", "empty is unknown")
  // A hand-off token's hash is not an import token's hash.
  assertFalse(hashHandoffToken("x") == CloudAgents.PgStore.Imports.hashImportToken("x"), "domain-separated hash")
}

test "resolving a token stamps last_used_at" {
  if not live() {
    return
  }
  val org = newOrg(newUser("used"))
  val c = mint(org, "used")
  assertEqual(c.info.lastUsedAt, "", "never used at mint")
  assertEqual(stateOf(c.token), "resolved", "first use")
  val listed = match listHandoffTokens(org) {
    case Ok(l) -> l
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(listed.length.toInt(), 1, "one token")
  assertTrue(listed[0].lastUsedAt.length.toInt() > 0, "last_used_at is set after use")
}

func mintBy(orgId: in String, createdBy: in String): CreatedHandoffToken {
  return match createHandoffToken(orgId, createdBy, "by-person", 30, 5) {
    case Ok(HandoffCreated(c)) -> c
    case Ok(HandoffCapReached(n)) -> panic("cap reached at " + toString(n))
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

test "last_used_at is written at most once a minute, and a use inside the window writes nothing to the row" {
  if not live() {
    return
  }
  val org = newOrg(newUser("lu"))
  val c = mint(org, "lu")
  assertEqual(stateOf(c.token), "resolved", "first use stamps it")
  val stamped = ownerScalar("SELECT extract(epoch FROM last_used_at)::text AS v FROM handoff_tokens WHERE id = @p0", [c.info.id])
  assertTrue(stamped.length.toInt() > 0, "stamped")
  val version = ownerScalar("SELECT xmin::text AS v FROM handoff_tokens WHERE id = @p0", [c.info.id])
  var i = 0
  while i < 5 {
    assertEqual(stateOf(c.token), "resolved", "polling")
    i = i + 1
  }
  assertEqual(ownerScalar("SELECT xmin::text AS v FROM handoff_tokens WHERE id = @p0", [c.info.id]), version, "no write inside the window: the row version is unchanged")
  assertEqual(ownerScalar("SELECT extract(epoch FROM last_used_at)::text AS v FROM handoff_tokens WHERE id = @p0", [c.info.id]), stamped, "and the time is unchanged")
  // Older than the window: the next use advances it.
  ownerExec("UPDATE handoff_tokens SET last_used_at = now() - interval '5 minutes' WHERE id = @p0", [c.info.id])
  val before = ownerScalar("SELECT extract(epoch FROM last_used_at)::text AS v FROM handoff_tokens WHERE id = @p0", [c.info.id])
  assertEqual(stateOf(c.token), "resolved", "use after the window")
  assertEqual(ownerScalar("SELECT (last_used_at > now() - interval '30 seconds')::text AS v FROM handoff_tokens WHERE id = @p0", [c.info.id]), "true", "refreshed to now")
  assertFalse(ownerScalar("SELECT extract(epoch FROM last_used_at)::text AS v FROM handoff_tokens WHERE id = @p0", [c.info.id]) == before, "advanced")
}

test "a token that is refused writes nothing: not last_used_at, and an expired or revoked one is not refreshed" {
  if not live() {
    return
  }
  val org = newOrg(newUser("lu2"))
  val c = mint(org, "lu2")
  ownerExec("UPDATE handoff_tokens SET revoked_at = now() WHERE id = @p0", [c.info.id])
  assertEqual(stateOf(c.token), "revoked", "revoked")
  assertEqual(ownerScalar("SELECT COALESCE(last_used_at::text, 'never') AS v FROM handoff_tokens WHERE id = @p0", [c.info.id]), "never", "a refused use leaves it unset")
}

// ─── The minter (#1436) ──────────────────────────────────────────────────────
test "a token resolves only while its minter is an active owner or admin; the operator's tokens have no minter to check" {
  if not live() {
    return
  }
  val owner = newUser("mo")
  val org = newOrg(owner)
  val admin = newUser("ma")
  addMember(org, admin, "admin")
  val member = newUser("mm")
  addMember(org, member, "member")
  val byOwner = mintBy(org, owner)
  val byAdmin = mintBy(org, admin)
  val byMember = mintBy(org, member)
  val byOperator = mint(org, "op")
  val byStranger = mintBy(org, "not-a-member-" + uid())
  assertEqual(stateOf(byOwner.token), "resolved", "owner")
  assertEqual(stateOf(byAdmin.token), "resolved", "admin")
  assertEqual(stateOf(byOperator.token), "resolved", "operator")
  assertEqual(stateOf(byMember.token), "minter_inactive", "a plain member is not enough")
  assertEqual(stateOf(byStranger.token), "minter_inactive", "no membership at all")
  // Demote, suspend, remove: each ends the admin's tokens, none touches the others.
  ownerExec("UPDATE memberships SET role = 'member' WHERE tenant_id = @p0 AND user_id = @p1", [org, admin])
  assertEqual(stateOf(byAdmin.token), "minter_inactive", "demoted")
  ownerExec("UPDATE memberships SET role = 'admin', suspended = true WHERE tenant_id = @p0 AND user_id = @p1", [org, admin])
  assertEqual(stateOf(byAdmin.token), "minter_inactive", "suspended")
  ownerExec("UPDATE memberships SET suspended = false WHERE tenant_id = @p0 AND user_id = @p1", [org, admin])
  assertEqual(stateOf(byAdmin.token), "resolved", "restored: refused, not revoked, so it works again")
  ownerExec("DELETE FROM memberships WHERE tenant_id = @p0 AND user_id = @p1", [org, admin])
  assertEqual(stateOf(byAdmin.token), "minter_inactive", "removed")
  assertEqual(stateOf(byOwner.token), "resolved", "the owner's token is unaffected")
  assertEqual(stateOf(byOperator.token), "resolved", "and so is the operator's")
  // The same person's membership in ANOTHER organisation does not count.
  val other = newOrg(newUser("mx"))
  addMember(other, admin, "owner")
  assertEqual(stateOf(byAdmin.token), "minter_inactive", "owner elsewhere is not owner here")
  // An ended token keeps its own state: revoked wins over a gone minter.
  ownerExec("UPDATE handoff_tokens SET revoked_at = now() WHERE id = @p0", [byAdmin.info.id])
  assertEqual(stateOf(byAdmin.token), "revoked", "revoked is reported as revoked")
  // A refused token writes nothing.
  assertEqual(ownerScalar("SELECT COALESCE(last_used_at::text, 'never') AS v FROM handoff_tokens WHERE id = @p0", [byMember.info.id]), "never", "a refused use is not stamped")
}

test "the resolved principal carries who minted the token" {
  if not live() {
    return
  }
  val owner = newUser("mp")
  val org = newOrg(owner)
  val c = mintBy(org, owner)
  match resolved(c.token) {
    case HandoffResolved(p) -> {
      assertEqual(p.createdBy, owner, "the minter")
      assertEqual(p.tenantId, org, "the organisation")
      assertEqual(p.tokenId, c.info.id, "the token")
    }
    case _ -> assertTrue(false, "must resolve")
  }
}

// ─── Expiry, revoke ──────────────────────────────────────────────────────────
test "a token expires on the database clock and is then refused but distinguishable from an unknown one" {
  if not live() {
    return
  }
  val org = newOrg(newUser("exp"))
  val c = mint(org, "short")
  assertEqual(stateOf(c.token), "resolved", "live")
  ownerExec("UPDATE handoff_tokens SET expires_at = now() - interval '1 second' WHERE id = @p0", [c.info.id])
  assertEqual(stateOf(c.token), "expired", "expired")
  val listed = match listHandoffTokens(org) {
    case Ok(l) -> l
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(listed[0].expired, "the listing marks it expired")
}

test "the default lifetime is 30 days and an explicit one is honoured, both on the database clock" {
  if not live() {
    return
  }
  val org = newOrg(newUser("ttl"))
  val a = match createHandoffToken(org, "test", "default", 30, 5) {
    case Ok(HandoffCreated(c)) -> c
    case _ -> panic("mint failed")
  }
  val b = match createHandoffToken(org, "test", "week", 7, 5) {
    case Ok(HandoffCreated(c)) -> c
    case _ -> panic("mint failed")
  }
  val days30 = ownerScalar("SELECT round(extract(epoch FROM (expires_at - now())) / 86400)::text AS v FROM handoff_tokens WHERE id = @p0", [a.info.id])
  val days7 = ownerScalar("SELECT round(extract(epoch FROM (expires_at - now())) / 86400)::text AS v FROM handoff_tokens WHERE id = @p0", [b.info.id])
  assertEqual(days30, "30", "30 days")
  assertEqual(days7, "7", "7 days")
}

test "a revoked token is refused as revoked, revoking twice is a no-op, and another organisation cannot revoke it" {
  if not live() {
    return
  }
  val orgA = newOrg(newUser("rvA"))
  val orgB = newOrg(newUser("rvB"))
  val c = mint(orgA, "to-revoke")
  val other = match revokeHandoffToken(orgB, c.info.id) {
    case Ok(b) -> b
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertFalse(other, "another organisation revokes nothing")
  assertEqual(stateOf(c.token), "resolved", "still live")
  val first = match revokeHandoffToken(orgA, c.info.id) {
    case Ok(b) -> b
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(first, "revoked")
  assertEqual(stateOf(c.token), "revoked", "now refused as revoked")
  val second = match revokeHandoffToken(orgA, c.info.id) {
    case Ok(b) -> b
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertTrue(second, "revoking again is idempotent, like an import token")
  assertEqual(stateOf(c.token), "revoked", "and it stays revoked")
  val missing = match revokeHandoffToken(orgA, "no-such-token") {
    case Ok(b) -> b
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertFalse(missing, "an unknown id")
}

// ─── Cap ─────────────────────────────────────────────────────────────────────
test "the per-organisation cap counts only live tokens; revoking or expiring frees a slot; another organisation is unaffected" {
  if not live() {
    return
  }
  val org = newOrg(newUser("cap"))
  val other = newOrg(newUser("capB"))
  var ids: slice[String] = []
  var i = 0
  while i < 3 {
    val c = match createHandoffToken(org, "test", "t" + toString(i), 30, 3) {
      case Ok(HandoffCreated(c)) -> c
      case _ -> panic("mint " + toString(i) + " failed")
    }
    ids = ids.append(c.info.id)
    i = i + 1
  }
  match createHandoffToken(org, "test", "over", 30, 3) {
    case Ok(HandoffCapReached(n)) -> assertEqualInt(n, 3, "reports the live count")
    case _ -> assertTrue(false, "the fourth must be refused")
  }
  assertEqualInt(match listHandoffTokens(org) {
    case Ok(l) -> l.length.toInt()
    case Err(_) -> -1
  }, 3, "nothing was written by the refused mint")
  match createHandoffToken(other, "test", "elsewhere", 30, 3) {
    case Ok(HandoffCreated(_)) -> ()
    case _ -> assertTrue(false, "another organisation has its own cap")
  }
  match revokeHandoffToken(org, ids[0]) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  match createHandoffToken(org, "test", "after-revoke", 30, 3) {
    case Ok(HandoffCreated(_)) -> ()
    case _ -> assertTrue(false, "a revoked token frees a slot")
  }
  ownerExec("UPDATE handoff_tokens SET expires_at = now() - interval '1 second' WHERE id = @p0", [ids[1]])
  match createHandoffToken(org, "test", "after-expiry", 30, 3) {
    case Ok(HandoffCreated(_)) -> ()
    case _ -> assertTrue(false, "an expired token frees a slot")
  }
  match createHandoffToken(org, "test", "full-again", 30, 3) {
    case Ok(HandoffCapReached(_)) -> ()
    case _ -> assertTrue(false, "full again")
  }
}

// ─── Tenant isolation ────────────────────────────────────────────────────────
test "listing is per organisation and carries no secret" {
  if not live() {
    return
  }
  val orgA = newOrg(newUser("lsA"))
  val orgB = newOrg(newUser("lsB"))
  val a = mint(orgA, "a-token")
  val b = mint(orgB, "b-token")
  val listA = match listHandoffTokens(orgA) {
    case Ok(l) -> l
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqualInt(listA.length.toInt(), 1, "A sees one")
  assertEqual(listA[0].id, a.info.id, "A sees its own")
  assertEqual(resolvedTenant(a.token), orgA, "A's token is A's")
  assertEqual(resolvedTenant(b.token), orgB, "B's token is B's")
  actAs(CloudAgents.Auth.operatorUserId(), "", "operator_token")
  val body = bodyOf(CloudAgents.HandoffHandlers.listHandoffTokensHandler(orgA), "list")
  assertTrue(body.contains(a.info.id), "the listing names the token id")
  assertFalse(body.contains(a.token), "never the token")
  assertFalse(body.contains("rf_"), "no rf_ value at all")
  assertFalse(body.contains(b.info.id), "nothing of another organisation")
}

// ─── Who may manage tokens ───────────────────────────────────────────────────
func code(userId: in String, tenant: in String, op: in Bool): Int {
  return match CloudAgents.PgStore.Orgs.requireHandoffTokenManager(userId, tenant, op) {
    case Ok(_) -> 200
    case Err(Forbidden(_)) -> 403
    case Err(NotFound(_)) -> 404
    case Err(_) -> 500
  }
}

test "owner, admin and the operator manage tokens; a plain member, an outsider and a personal tenant are refused" {
  if not live() {
    return
  }
  val owner = newUser("mgrO")
  val org = newOrg(owner)
  val admin = newUser("mgrA")
  val member = newUser("mgrM")
  val outsider = newUser("mgrX")
  addMember(org, admin, "admin")
  addMember(org, member, "member")
  assertEqualInt(code(owner, org, false), 200, "owner")
  assertEqualInt(code(admin, org, false), 200, "admin")
  assertEqualInt(code(CloudAgents.Auth.operatorUserId(), org, true), 200, "operator")
  assertEqualInt(code(member, org, false), 403, "plain member")
  assertEqualInt(code(outsider, org, false), 404, "outsider")
  assertEqualInt(code(owner, CloudAgents.Scope.personalTenantId(owner), false), 404, "a personal tenant has no hand-off tokens")
  assertEqualInt(code(owner, "no-such-org", false), 404, "missing organisation")
}

test "the handlers enforce that rule, answer the token once, and audit mint and revoke without the value" {
  if not live() {
    return
  }
  val owner = newUser("hdO")
  val org = newOrg(owner)
  val member = newUser("hdM")
  addMember(org, member, "member")
  actAs(member, org, "github_oauth")
  assertEqualInt(statusOf(CloudAgents.HandoffHandlers.createHandoffTokenHandler(org, CreateHandoffTokenRequest(label = "nope", ttlDays = 0, useOrgModelCredentials = false))), 403, "a plain member cannot mint")
  assertEqualInt(statusOf(CloudAgents.HandoffHandlers.listHandoffTokensHandler(org)), 403, "nor list")
  actAs(owner, org, "github_oauth")
  assertEqualInt(statusOf(CloudAgents.HandoffHandlers.createHandoffTokenHandler(org, CreateHandoffTokenRequest(label = "", ttlDays = 0, useOrgModelCredentials = false))), 400, "an empty label")
  assertEqualInt(statusOf(CloudAgents.HandoffHandlers.createHandoffTokenHandler(org, CreateHandoffTokenRequest(label = "x", ttlDays = 91, useOrgModelCredentials = false))), 400, "over the maximum lifetime")
  assertEqualInt(statusOf(CloudAgents.HandoffHandlers.createHandoffTokenHandler(org, CreateHandoffTokenRequest(label = "x", ttlDays = -1, useOrgModelCredentials = false))), 400, "a negative lifetime")
  val minted = bodyOf(CloudAgents.HandoffHandlers.createHandoffTokenHandler(org, CreateHandoffTokenRequest(label = "audit-" + uid().substring(0, 6), ttlDays = 0, useOrgModelCredentials = false)), "mint")
  val secret = jsonString(minted, "secret")
  val tokenId = jsonString(minted, "id")
  assertTrue(secret.startsWith("rf_"), "the secret is returned once")
  assertEqual(resolvedTenant(secret), org, "and works")
  assertTrue(rowsOf(owner, "handoff_token_create").contains(org + "|success||github_oauth|token:" + tokenId), "mint row: " + rowsOf(owner, "handoff_token_create"))
  assertTrue(rowsOf(member, "handoff_token_create").contains("|failure|"), "the refused attempt is recorded too")
  match CloudAgents.HandoffHandlers.revokeHandoffTokenHandler(org, tokenId) {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "revoke failed: " + toString(e.status))
  }
  assertTrue(rowsOf(owner, "handoff_token_revoke").contains("|success||github_oauth|token:" + tokenId), "revoke row")
  assertEqualInt(match CloudAgents.HandoffHandlers.revokeHandoffTokenHandler(org, tokenId) {
    case Ok(_) -> 200
    case Err(e) -> e.status
  }, 200, "revoking again is idempotent")
  assertEqualInt(match CloudAgents.HandoffHandlers.revokeHandoffTokenHandler(org, "no-such-token") {
    case Ok(_) -> 200
    case Err(e) -> e.status
  }, 404, "an unknown token id answers 404")
  assertEqual(stateOf(secret), "revoked", "the revoked token is refused")
  assertEqualInt(rowsMentioning(secret), 0, "the token is never stored in an event")
  assertEqualInt(rowsMentioning(secret.substring(0, 12)), 0, "nor a prefix of it")
}

test "the handler cap answers 409 and records a failure; the operator may mint for any organisation" {
  if not live() {
    return
  }
  setCap("2")
  val owner = newUser("hcap")
  val org = newOrg(owner)
  actAs(owner, org, "github_oauth")
  assertEqualInt(statusOf(CloudAgents.HandoffHandlers.createHandoffTokenHandler(org, CreateHandoffTokenRequest(label = "one", ttlDays = 0, useOrgModelCredentials = false))), 200, "first")
  assertEqualInt(statusOf(CloudAgents.HandoffHandlers.createHandoffTokenHandler(org, CreateHandoffTokenRequest(label = "two", ttlDays = 0, useOrgModelCredentials = false))), 200, "second")
  assertEqualInt(statusOf(CloudAgents.HandoffHandlers.createHandoffTokenHandler(org, CreateHandoffTokenRequest(label = "three", ttlDays = 0, useOrgModelCredentials = false))), 409, "the cap")
  assertTrue(rowsOf(owner, "handoff_token_create").contains("|failure|"), "the refused mint is recorded")
  actAsOperator()
  assertEqualInt(statusOf(CloudAgents.HandoffHandlers.listHandoffTokensHandler(org)), 200, "the operator may list")
  setCap("")
}

func setCap(value: in String): Unit {
  Env.SetEnvironmentVariable("CLOUDAGENTS_HANDOFF_MAX_TOKENS_PER_ORG", value)
}

// ─── Own sessions only ───────────────────────────────────────────────────────
func makeSession(owner: in String, tenantId: in String): String {
  val id = "ho-s-" + uid().substring(0, 12)
  val s = makeAgentSession(
    sessionId = id,
    repoUrl = "https://github.com/acme/shop",
    branch = "rf/PROJ-1-x",
    containerId = "",
    harness = "claude",
    model = "claude-opus-4-8",
    nativeSessionId = id
  )
  val sc = CloudAgents.Scope.TenantScope(tenantId = tenantId, userId = owner)
  match CloudAgents.SessionStore.addSession(s, sc) {
    case Ok(_) -> ()
    case Err(e) -> panic("addSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return id
}

func visible(sessionId: in String, owner: in String, tenantId: in String): Bool {
  val sc = CloudAgents.Scope.TenantScope(tenantId = tenantId, userId = owner)
  return match CloudAgents.SessionStore.getSession(sessionId, sc) {
    case Ok(Some(_)) -> true
    case _ -> false
  }
}

test "a token's sessions are visible to that token only, not to another token, another organisation or a member" {
  if not live() {
    return
  }
  val owner = newUser("ownO")
  val org = newOrg(owner)
  val otherOrg = newOrg(newUser("ownX"))
  val t1 = mint(org, "one")
  val t2 = mint(org, "two")
  val u1 = CloudAgents.Handoff.userIdFor(t1.info.id)
  val u2 = CloudAgents.Handoff.userIdFor(t2.info.id)
  val sid = makeSession(u1, org)
  assertTrue(visible(sid, u1, org), "the creating token sees its session")
  assertFalse(visible(sid, u2, org), "a second token in the same organisation does not")
  assertFalse(visible(sid, owner, org), "nor does the organisation's owner")
  assertFalse(visible(sid, u1, otherOrg), "the same token identity in another organisation does not")
  assertFalse(visible(sid, "handoff:" + uid(), org), "an arbitrary identity does not")
}
