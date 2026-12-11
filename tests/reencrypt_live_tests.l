//! Live-Postgres tests for `--reencrypt` (CloudAgents.PgStore.Reencrypt, docs/secret-rotation.md):
//! every table that holds ciphertext is rewritten under the current key, mixed key ids and legacy
//! rows included, the run is idempotent and resumable, the previous key keeps decrypting mid-rotation,
//! and a value under an unknown key is reported and left alone. Runs iff the Postgres DSNs are set.
//! The tests rotate ENCRYPTION_KEY in-process and restore the test key at the end.
@test_module
package CloudAgents.ReencryptLiveTests

import Std.Core
import Std.Environment
import Std.Testing
import Std.Uuid
import Db
import CloudAgents.Crypto
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.PgStore
import CloudAgents.PgStore.Credentials as Vault
import CloudAgents.PgStore.GraphIngest as Ingest
import CloudAgents.PgStore.Reencrypt as Reencrypt
import CloudAgents.PgStore.TenantModelCredentials as ModelKeys
import CloudAgents.PgStore.Tenancy
import CloudAgents.PgStore.WebSessions as Sessions
import CloudAgents.ReencryptPlan
import CloudAgents.Repository
import CloudAgents.Scope
import CloudAgents.Db
import extern System.Environment as Env

val keyA = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

val keyB = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE="

val keyC = "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI="

func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    return true
  }
  assertTrue(
    Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1",
    "CLOUD_AGENTS_REQUIRE_LIVE_PG=1 but LYRIC_CONFIG_DB_CONNECTION_URL or CLOUD_AGENTS_MIGRATE_DATABASE_URL is not set"
  )
  println("SKIP: --reencrypt tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
  return false
}

func migrate(): Unit {
  val conn = match CloudAgents.Pg.connectDsn(Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "")) {
    case Ok(c) -> c
    case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
  }
  defer {
    conn.close()
  }
  match CloudAgents.Pg.Migrate.migrate(conn) {
    case Ok(_) -> ()
    case Err(e) -> panic("migrate failed: " + CloudAgents.Pg.pgErrorMessage(e))
  }
}

func keysUnder(current: in String, previous: in String): Unit {
  Env.SetEnvironmentVariable("ENCRYPTION_KEY", current)
  Env.SetEnvironmentVariable("ENCRYPTION_KEY_PREVIOUS", previous)
}

func idOf(k: in String): String {
  return match keyIdOfB64(k) { case Ok(id) -> id; case Err(e) -> panic(cryptoErrorMessage(e)) }
}

func us(userId: in String): CloudAgents.Pg.UserScope {
  return CloudAgents.Scope.UserScope(userId = userId)
}

func ts(userId: in String): CloudAgents.Pg.TenantScope {
  return CloudAgents.Pg.personalScope(userId)
}

func fresh(tag: in String): String {
  return "t-rot-" + tag + "-" + Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

func ok(r: in Result[Unit, CloudAgents.Repository.CredentialError], what: in String): Unit {
  match r {
    case Ok(_) -> ()
    case Err(e) -> panic(what + ": " + credentialErrorMessage(e))
  }
}

func okDb(r: in Result[Unit, CloudAgents.Db.DbError], what: in String): Unit {
  match r {
    case Ok(_) -> ()
    case Err(e) -> panic(what + ": " + dbErrorMessage(e))
  }
}

/// Everything encrypted a user can own, written under the key currently in the environment.
func seed(userId: in String): String {
  okDb(CloudAgents.PgStore.Tenancy.provisionPersonalTenant(userId), "provision")
  ok(Vault.putCredential(us(userId), "CRED_ONE", "one-secret"), "put one")
  ok(Vault.putCredential(us(userId), "CRED_TWO", "two-secret"), "put two")
  ok(Vault.upsertGitHubOAuthRefresh(us(userId), "refresh-secret", "28800", "15552000"), "refresh")
  ok(Ingest.putTenantGraphIngestToken("ingest-secret", ts(userId)), "ingest token")
  val hash = "hash-" + userId
  okDb(Sessions.create(hash, "pub-" + userId, userId, "login", "session-gh-secret", 3600000.toLong(), "test", "test"), "session")
  return hash
}

func rawCred(userId: in String, name: in String): String {
  val u = match CloudAgents.PgStore.openUser(us(userId)) { case Ok(x) -> x; case Err(e) -> panic(dbErrorMessage(e)) }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = match CloudAgents.PgStore.q(u, "SELECT value_encrypted FROM credentials WHERE name = @p0", [name]) {
    case Ok(r) -> r
    case Err(e) -> panic(dbErrorMessage(e))
  }
  return CloudAgents.PgStore.col(rows[0], "value_encrypted")
}

func setRawCred(userId: in String, name: in String, blob: in String): Unit {
  val u = match CloudAgents.PgStore.openUser(us(userId)) { case Ok(x) -> x; case Err(e) -> panic(dbErrorMessage(e)) }
  defer {
    CloudAgents.PgStore.release(u)
  }
  match CloudAgents.PgStore.ex(u, "UPDATE credentials SET value_encrypted = @p0 WHERE name = @p1", [blob, name]) {
    case Ok(_) -> ()
    case Err(e) -> panic(dbErrorMessage(e))
  }
  okDb(CloudAgents.PgStore.commit(u), "commit")
}

func deleteCred(userId: in String, name: in String): Unit {
  match Vault.deleteCredential(us(userId), name) {
    case Ok(_) -> ()
    case Err(e) -> panic(dbErrorMessage(e))
  }
}

func rawOne(sqlText: in String, p: in String): String {
  val u = match CloudAgents.PgStore.openUnscoped() { case Ok(x) -> x; case Err(e) -> panic(dbErrorMessage(e)) }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = match CloudAgents.PgStore.q(u, sqlText, [p]) { case Ok(r) -> r; case Err(e) -> panic(dbErrorMessage(e)) }
  return CloudAgents.PgStore.col(rows[0], "v")
}

func rawSession(hash: in String): String {
  return rawOne("SELECT github_token_encrypted AS v FROM web_sessions WHERE token_hash = @p0", hash)
}

func rawRefresh(userId: in String): String {
  val u = match CloudAgents.PgStore.openUser(us(userId)) { case Ok(x) -> x; case Err(e) -> panic(dbErrorMessage(e)) }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = match CloudAgents.PgStore.q(u, "SELECT refresh_token AS v FROM github_oauth_refresh", []) {
    case Ok(r) -> r
    case Err(e) -> panic(dbErrorMessage(e))
  }
  return CloudAgents.PgStore.col(rows[0], "v")
}

func rawIngest(userId: in String): String {
  val u = match CloudAgents.PgStore.open(ts(userId)) { case Ok(x) -> x; case Err(e) -> panic(dbErrorMessage(e)) }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = match CloudAgents.PgStore.q(u, "SELECT value_encrypted AS v FROM tenant_graph_ingest_tokens", []) {
    case Ok(r) -> r
    case Err(e) -> panic(dbErrorMessage(e))
  }
  return CloudAgents.PgStore.col(rows[0], "v")
}

/// The key id of every encrypted value this user owns, in a fixed order: one, two, refresh, ingest, session.
func idsOf(userId: in String, hash: in String): String {
  return blobKeyId(rawCred(userId, "CRED_ONE")) + "," + blobKeyId(rawCred(userId, "CRED_TWO")) + "," +
    blobKeyId(rawRefresh(userId)) + "," + blobKeyId(rawIngest(userId)) + "," + blobKeyId(rawSession(hash))
}

func allUnder(id: in String): String {
  return id + "," + id + "," + id + "," + id + "," + id
}

func readable(userId: in String, hash: in String): Bool {
  val one = match Vault.decryptedCredentialValue(us(userId), "CRED_ONE") { case Ok(Some(v)) -> v; case _ -> "<bad>" }
  val two = match Vault.decryptedCredentialValue(us(userId), "CRED_TWO") { case Ok(Some(v)) -> v; case _ -> "<bad>" }
  val tok = match Ingest.tenantGraphIngestToken(ts(userId)) { case Ok(Some(v)) -> v; case _ -> "<bad>" }
  val gh = match Sessions.githubToken(hash) { case Ok(Some(v)) -> v; case _ -> "<bad>" }
  return one == "one-secret" and two == "two-secret" and tok == "ingest-secret" and gh == "session-gh-secret"
}

func report(dryRun: in Bool, limit: in Int): Reencrypt.Report {
  return match Reencrypt.run(dryRun, limit) { case Ok(r) -> r; case Err(e) -> panic("reencrypt: " + dbErrorMessage(e)) }
}


/// Remove everything `seed` stored, so the shared test database does not accumulate values under
/// the throwaway test keys (a later run, or `scripts/test-rotation.sh`, would count them as stuck).
func forget(userId: in String, hash: in String): Unit {
  match Vault.deleteCredential(us(userId), "CRED_ONE") { case _ -> () }
  match Vault.deleteCredential(us(userId), "CRED_TWO") { case _ -> () }
  match Vault.deleteCredential(us(userId), "CRED_NEW") { case _ -> () }
  match Vault.deleteGitHubOAuthRefresh(us(userId)) { case _ -> () }
  match Ingest.deleteTenantGraphIngestToken(ts(userId)) { case _ -> () }
  val u = match CloudAgents.PgStore.openUnscoped() { case Ok(x) -> x; case Err(e) -> panic(dbErrorMessage(e)) }
  defer {
    CloudAgents.PgStore.release(u)
  }
  match CloudAgents.PgStore.ex(u, "DELETE FROM web_sessions WHERE token_hash = @p0", [hash]) { case _ -> () }
  match CloudAgents.PgStore.commit(u) { case _ -> () }
}

test "every column that holds ciphertext is in the --reencrypt target list" {
  if not live() {
    return
  }
  migrate()
  val u = match CloudAgents.PgStore.openUnscoped() { case Ok(x) -> x; case Err(e) -> panic(dbErrorMessage(e)) }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = match CloudAgents.PgStore.q(
    u,
    "SELECT table_name || '.' || column_name AS v FROM information_schema.columns WHERE table_schema = 'public' AND (column_name LIKE '%encrypted%' OR column_name = 'refresh_token') ORDER BY 1",
    []
  ) {
    case Ok(r) -> r
    case Err(e) -> panic(dbErrorMessage(e))
  }
  var found = ""
  for r in rows {
    found = found + CloudAgents.PgStore.col(r, "v") + ";"
  }
  var listed = ""
  for t in Reencrypt.targets() {
    listed = listed + t.table + "." + t.valueCol + ";"
  }
  // Sorted the same way: compare as sets by checking each side contains every entry of the other.
  for r in rows {
    assertTrue(listed.contains(CloudAgents.PgStore.col(r, "v") + ";"), "a column holding ciphertext is not in the target list: " + CloudAgents.PgStore.col(r, "v"))
  }
  for t in Reencrypt.targets() {
    assertTrue(found.contains(t.table + "." + t.valueCol + ";"), "a target column does not exist: " + t.table + "." + t.valueCol)
  }
}

test "the previous key keeps decrypting every encrypted table mid-rotation, and new writes use the current key" {
  if not live() {
    return
  }
  migrate()
  keysUnder(keyA, "")
  val uid = fresh("mid")
  val hash = seed(uid)
  assertEqual(idsOf(uid, hash), allUnder(idOf(keyA)), "seeded under key A")
  keysUnder(keyB, keyA)
  assertTrue(readable(uid, hash), "key B current, key A previous: everything still reads")
  ok(Vault.putCredential(us(uid), "CRED_NEW", "new-secret"), "put under B")
  assertEqual(blobKeyId(rawCred(uid, "CRED_NEW")), idOf(keyB), "a new write uses the current key")
  assertEqual(blobKeyId(rawCred(uid, "CRED_ONE")), idOf(keyA), "an old row is untouched by reading")
  forget(uid, hash)
  keysUnder(keyA, "")
}

test "--reencrypt rewrites credentials, refresh tokens, tenant ingest tokens and web sessions, and is idempotent" {
  if not live() {
    return
  }
  migrate()
  keysUnder(keyA, "")
  val uid = fresh("all")
  val hash = seed(uid)
  // One value in the legacy format (no key id), as written before key ids existed.
  setRawCred(uid, "CRED_TWO", blobBody(rawCred(uid, "CRED_TWO")))
  assertEqual(blobKeyId(rawCred(uid, "CRED_TWO")), "", "CRED_TWO is legacy")
  keysUnder(keyB, keyA)
  val dry = report(true, 0)
  assertEqualInt(dry.rewritten, 0, "a dry run changes nothing")
  assertEqual(dry.refusal, "", "no refusal with a previous key")
  assertTrue(pendingCount(dry.before, idOf(keyB), idOf(keyA)) >= 5, "the dry run counts at least this user's five values")
  assertEqual(blobKeyId(rawCred(uid, "CRED_ONE")), idOf(keyA), "still under A after the dry run")
  val run1 = report(false, 0)
  assertTrue(run1.rewritten >= 5, "rewrote at least this user's five values")
  assertEqualInt(run1.failed, 0, "nothing failed")
  assertEqual(idsOf(uid, hash), allUnder(idOf(keyB)), "every table is now under key B")
  assertTrue(readable(uid, hash), "and every value still reads")
  assertEqualInt(pendingCount(run1.after, idOf(keyB), idOf(keyA)), 0, "nothing left to rewrite")
  val run2 = report(false, 0)
  assertEqualInt(run2.rewritten, 0, "the second run rewrites nothing: idempotent")
  assertEqual(idsOf(uid, hash), allUnder(idOf(keyB)), "unchanged")
  // The previous key can now go.
  keysUnder(keyB, "")
  assertTrue(readable(uid, hash), "with the previous key removed everything still reads")
  forget(uid, hash)
  keysUnder(keyA, "")
}

test "--reencrypt refuses, and changes nothing, when rows are under another key and no previous key is set" {
  if not live() {
    return
  }
  migrate()
  keysUnder(keyA, "")
  val uid = fresh("refuse")
  val hash = seed(uid)
  keysUnder(keyB, "")
  val r = report(false, 0)
  assertTrue(r.refusal.length > 0, "refused")
  assertEqualInt(r.exitCode, 2, "exit code 2")
  assertEqualInt(r.rewritten, 0, "nothing rewritten")
  assertTrue(r.refusal.contains(idOf(keyA)), "names the key id")
  assertFalse(r.refusal.contains("one-secret") or r.refusal.contains("session-gh-secret"), "never a value")
  assertEqual(idsOf(uid, hash), allUnder(idOf(keyA)), "rows untouched")
  keysUnder(keyB, keyA)
  val fix = report(false, 0)
  assertEqual(fix.refusal, "", "with the previous key set it runs")
  forget(uid, hash)
  keysUnder(keyA, "")
}

test "a capped run is resumed by running again" {
  if not live() {
    return
  }
  migrate()
  keysUnder(keyA, "")
  val uid = fresh("resume")
  val hash = seed(uid)
  keysUnder(keyB, keyA)
  val before = report(true, 0)
  val pending0 = pendingCount(before.before, idOf(keyB), idOf(keyA))
  val first = report(false, 1)
  assertEqualInt(first.rewritten, 1, "the cap stops the run after one rewrite (the run was interrupted)")
  assertEqualInt(pendingCount(first.after, idOf(keyB), idOf(keyA)), pending0 - 1, "exactly one fewer pending")
  assertEqualInt(first.exitCode, 1, "an unfinished run says so")
  val second = report(false, 0)
  assertEqualInt(second.rewritten, pending0 - 1, "the next run does the rest, and only the rest")
  assertEqual(idsOf(uid, hash), allUnder(idOf(keyB)), "everything is under B")
  assertTrue(readable(uid, hash), "and readable")
  forget(uid, hash)
  keysUnder(keyA, "")
}

test "a value under an unknown key is reported and left alone, and does not block the rest" {
  if not live() {
    return
  }
  migrate()
  keysUnder(keyA, "")
  val uid = fresh("stuck")
  val hash = seed(uid)
  // A blob under key C, which is neither of the configured keys.
  val underC = match encryptWithKeyB64(keyC, "c-secret") { case Ok(b) -> b; case Err(e) -> panic(cryptoErrorMessage(e)) }
  setRawCred(uid, "CRED_TWO", underC)
  keysUnder(keyB, keyA)
  val r = report(false, 0)
  assertEqual(r.refusal, "", "previous key set: the run goes ahead")
  assertTrue(stuckCount(r.after, idOf(keyB), idOf(keyA)) >= 1, "the unknown-key value is reported as stuck")
  assertEqualInt(r.exitCode, 1, "and the run does not claim success")
  assertEqual(rawCred(uid, "CRED_TWO"), underC, "the stuck value is byte-for-byte unchanged")
  assertEqual(blobKeyId(rawCred(uid, "CRED_ONE")), idOf(keyB), "the others were rewritten")
  assertEqual(blobKeyId(rawSession(hash)), idOf(keyB), "including other tables")
  deleteCred(uid, "CRED_TWO")
  val again = report(false, 0)
  assertEqualInt(again.rewritten, 0, "nothing more to do")
  forget(uid, hash)
  keysUnder(keyA, "")
}

test "a value the running service writes mid-rotation survives the run" {
  if not live() {
    return
  }
  migrate()
  keysUnder(keyA, "")
  val uid = fresh("cas")
  val hash = seed(uid)
  keysUnder(keyB, keyA)
  // The service stores a new value under the current key; --reencrypt must not put the old plaintext back.
  ok(Vault.putCredential(us(uid), "CRED_ONE", "changed-by-service"), "service write")
  val r = report(false, 0)
  assertEqualInt(r.failed, 0, "no failures")
  val v = match Vault.decryptedCredentialValue(us(uid), "CRED_ONE") { case Ok(Some(x)) -> x; case _ -> "<bad>" }
  assertEqual(v, "changed-by-service", "the newer value survives")
  assertEqual(blobKeyId(rawCred(uid, "CRED_ONE")), idOf(keyB), "under the current key")
  assertTrue(hash.length > 0, "seeded")
  forget(uid, hash)
  keysUnder(keyA, "")
}

test "a value under a configured key that fails authentication is reported unreadable and left alone" {
  if not live() {
    return
  }
  migrate()
  keysUnder(keyA, "")
  val uid = fresh("tamper")
  val hash = seed(uid)
  keysUnder(keyB, keyA)
  val good = rawCred(uid, "CRED_ONE")
  val lastChar = good.substring(good.length.toInt() - 1, 1)
  val tampered = good.substring(0, good.length.toInt() - 1) + (if lastChar == "A" then "B" else "A")
  setRawCred(uid, "CRED_ONE", tampered)
  val r = report(false, 0)
  assertTrue(tallyCount(r.after, "unreadable") >= 1, "reported as unreadable")
  assertEqualInt(r.exitCode, 1, "and the run does not claim success")
  assertEqual(rawCred(uid, "CRED_ONE"), tampered, "left byte-for-byte unchanged")
  assertEqual(blobKeyId(rawCred(uid, "CRED_TWO")), idOf(keyB), "the others are rewritten")
  forget(uid, hash)
  val clean = report(false, 0)
  assertEqual(clean.refusal, "", "no refusal")
  keysUnder(keyA, "")
}

// ─── Organisation model credentials (migration 0025, several rows a tenant, keyed by name) ──────────
func putModelKey(userId: in String, name: in String, plain: in String): Unit {
  val outcome = match ModelKeys.putModelCredential(ts(userId), name, plain) {
    case Ok(o) -> o
    case Err(e) -> panic("put model key: " + credentialErrorMessage(e))
  }
  assertTrue(outcome.stored, "model key stored: " + outcome.refusal)
}

func modelKeyBlob(userId: in String, name: in String): String {
  val u = match CloudAgents.PgStore.open(ts(userId)) { case Ok(x) -> x; case Err(e) -> panic(dbErrorMessage(e)) }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = match CloudAgents.PgStore.q(u, "SELECT value_encrypted AS v FROM tenant_model_credentials WHERE name = @p0", [name]) {
    case Ok(r) -> r
    case Err(e) -> panic(dbErrorMessage(e))
  }
  return CloudAgents.PgStore.col(rows[0], "v")
}

func modelKeyValue(userId: in String, name: in String): String {
  return match ModelKeys.modelCredentialValue(ts(userId), name) { case Ok(Some(v)) -> v; case _ -> "<bad>" }
}

func forgetModelKeys(userId: in String): Unit {
  match ModelKeys.deleteModelCredential(ts(userId), "ANTHROPIC_API_KEY") { case _ -> () }
  match ModelKeys.deleteModelCredential(ts(userId), "GEMINI_API_KEY") { case _ -> () }
}

test "the model credential target is keyed by name, so a tenant's several rows are each rewritten" {
  if not live() {
    return
  }
  migrate()
  var target = ""
  for t in Reencrypt.targets() {
    if t.table == "tenant_model_credentials" {
      target = t.kind + "/" + t.ownerCol + "/" + t.keyCol + "/" + t.valueCol
    }
  }
  assertEqual(target, "tenant/tenant_id/name/value_encrypted", "the target as the design states it")
  keysUnder(keyA, "")
  val uid = fresh("modelkeys")
  okDb(CloudAgents.PgStore.Tenancy.provisionPersonalTenant(uid), "provision")
  putModelKey(uid, "ANTHROPIC_API_KEY", "ant-org-secret")
  putModelKey(uid, "GEMINI_API_KEY", "gem-org-secret")
  assertEqual(blobKeyId(modelKeyBlob(uid, "ANTHROPIC_API_KEY")), idOf(keyA), "anthropic under A")
  assertEqual(blobKeyId(modelKeyBlob(uid, "GEMINI_API_KEY")), idOf(keyA), "gemini under A")
  keysUnder(keyB, keyA)
  assertEqual(modelKeyValue(uid, "ANTHROPIC_API_KEY"), "ant-org-secret", "the previous key still decrypts mid-rotation")
  val dry = report(true, 0)
  assertEqualInt(dry.rewritten, 0, "a dry run changes nothing")
  assertTrue(pendingCount(dry.before, idOf(keyB), idOf(keyA)) >= 2, "the dry run counts both rows")
  assertEqual(blobKeyId(modelKeyBlob(uid, "ANTHROPIC_API_KEY")), idOf(keyA), "still under A after the dry run")
  val run1 = report(false, 0)
  assertEqualInt(run1.failed, 0, "nothing failed")
  assertTrue(run1.rewritten >= 2, "rewrote at least this tenant's two rows")
  assertEqual(blobKeyId(modelKeyBlob(uid, "ANTHROPIC_API_KEY")), idOf(keyB), "anthropic is now under B")
  assertEqual(blobKeyId(modelKeyBlob(uid, "GEMINI_API_KEY")), idOf(keyB), "gemini is now under B: the second row of a tenant is not skipped")
  keysUnder(keyB, "")
  assertEqual(modelKeyValue(uid, "ANTHROPIC_API_KEY"), "ant-org-secret", "anthropic reads with the previous key gone")
  assertEqual(modelKeyValue(uid, "GEMINI_API_KEY"), "gem-org-secret", "gemini reads with the previous key gone")
  keysUnder(keyB, keyA)
  val run2 = report(false, 0)
  assertEqualInt(run2.rewritten, 0, "the second run rewrites nothing: idempotent")
  forgetModelKeys(uid)
  keysUnder(keyA, "")
}

test "a tampered organisation key is reported unreadable and left alone while its sibling is rewritten" {
  if not live() {
    return
  }
  migrate()
  keysUnder(keyA, "")
  val uid = fresh("modeltamper")
  okDb(CloudAgents.PgStore.Tenancy.provisionPersonalTenant(uid), "provision")
  putModelKey(uid, "ANTHROPIC_API_KEY", "ant-tamper-secret")
  putModelKey(uid, "GEMINI_API_KEY", "gem-tamper-secret")
  val good = modelKeyBlob(uid, "ANTHROPIC_API_KEY")
  val lastChar = good.substring(good.length.toInt() - 1, 1)
  val tampered = good.substring(0, good.length.toInt() - 1) + (if lastChar == "A" then "B" else "A")
  val u = match CloudAgents.PgStore.open(ts(uid)) { case Ok(x) -> x; case Err(e) -> panic(dbErrorMessage(e)) }
  match CloudAgents.PgStore.ex(u, "UPDATE tenant_model_credentials SET value_encrypted = @p0 WHERE name = 'ANTHROPIC_API_KEY'", [tampered]) {
    case Ok(_) -> ()
    case Err(e) -> panic(dbErrorMessage(e))
  }
  okDb(CloudAgents.PgStore.commit(u), "commit")
  CloudAgents.PgStore.release(u)
  keysUnder(keyB, keyA)
  val r = report(false, 0)
  assertTrue(tallyCount(r.after, "unreadable") >= 1, "reported as unreadable")
  assertEqualInt(r.exitCode, 1, "and the run does not claim success")
  assertEqual(modelKeyBlob(uid, "ANTHROPIC_API_KEY"), tampered, "left byte-for-byte unchanged")
  assertEqual(blobKeyId(modelKeyBlob(uid, "GEMINI_API_KEY")), idOf(keyB), "the sibling row was rewritten")
  forgetModelKeys(uid)
  val clean = report(false, 0)
  assertEqual(clean.refusal, "", "no refusal once the tampered row is gone")
  keysUnder(keyA, "")
}
