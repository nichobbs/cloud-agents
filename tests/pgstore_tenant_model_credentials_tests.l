//! Live-Postgres tests for CloudAgents.PgStore.TenantModelCredentials (docs/org-model-credentials.md
//! section 2.2, migration 0025): the table and its privileges, row-level isolation between tenants,
//! the value stored as vault-format ciphertext and never listed, an atomic replace that keeps the
//! first writer, the name allowlist and the other store-side refusals, and a stored blob that cannot
//! be decrypted reporting an error rather than throwing. Runs iff the Postgres DSNs are set (see
//! tests/pg_live_tests.l); every test makes its own tenants, so it is re-runnable.
@test_module
package CloudAgents.PgStoreTenantModelCredentialsTests

import Std.Core
import Std.Environment
import Std.Testing
import Std.Uuid
import Db as LyricDb
import CloudAgents.Crypto
import CloudAgents.Db
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.Pg.Schema
import CloudAgents.PgStore
import CloudAgents.PgStore.Tenancy
import CloudAgents.PgStore.TenantModelCredentials as Store
import CloudAgents.Repository
import CloudAgents.Scope
import extern System.Environment as Env

val testKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    Env.SetEnvironmentVariable("ENCRYPTION_KEY", testKey)
    Env.SetEnvironmentVariable("ENCRYPTION_KEY_PREVIOUS", "")
    migrate()
    return true
  }
  assertTrue(
    Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1",
    "CLOUD_AGENTS_REQUIRE_LIVE_PG=1 but LYRIC_CONFIG_DB_CONNECTION_URL or CLOUD_AGENTS_MIGRATE_DATABASE_URL is not set"
  )
  println("SKIP: tenant model credential tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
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

func ownerScalar(statement: in String): String {
  val conn = ownerConn()
  defer {
    conn.close()
  }
  val rows = match conn.query(LyricDb.sql(statement), []) {
    case Ok(r) -> r
    case Err(e) -> panic("owner query failed: " + e.message)
  }
  return LyricDb.dbGetString(rows[0], "v")
}

func uid(): String {
  return Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

/// A user with a personal tenant, and the scope the user acts in there.
func newScope(tag: in String): CloudAgents.Pg.TenantScope {
  val u = "t-mc-" + tag + "-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(u) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return CloudAgents.Pg.personalScope(u)
}

func scopeFor(tenantId: in String, userId: in String): CloudAgents.Pg.TenantScope {
  return CloudAgents.Scope.TenantScope(tenantId = tenantId, userId = userId)
}

/// Put, expecting the store to accept it.
func put(sc: in CloudAgents.Pg.TenantScope, name: in String, value: in String): Unit {
  val outcome = match Store.putModelCredential(sc, name, value) {
    case Ok(o) -> o
    case Err(e) -> panic("put failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
  assertTrue(outcome.stored, "stored: refusal was '" + outcome.refusal + "'")
}

/// Put, expecting a refusal; the code it gave.
func refusal(sc: in CloudAgents.Pg.TenantScope, name: in String, value: in String): String {
  val outcome = match Store.putModelCredential(sc, name, value) {
    case Ok(o) -> o
    case Err(e) -> panic("put failed: " + CloudAgents.Repository.credentialErrorMessage(e))
  }
  assertFalse(outcome.stored, "a refused write is not stored")
  return outcome.refusal
}

func listing(sc: in CloudAgents.Pg.TenantScope): String {
  val xs = match Store.listNames(sc) {
    case Ok(v) -> v
    case Err(e) -> panic("listNames failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  var acc = ""
  for x in xs {
    acc = acc + x.name + ","
  }
  return acc
}

func value(sc: in CloudAgents.Pg.TenantScope, name: in String): String {
  return match Store.modelCredentialValue(sc, name) {
    case Ok(Some(v)) -> v
    case Ok(None) -> "<none>"
    case Err(e) -> "<error:" + CloudAgents.Repository.credentialErrorMessage(e) + ">"
  }
}

/// One column of one row as the service sees it in `sc`, straight from the table.
func raw(sc: in CloudAgents.Pg.TenantScope, column: in String, name: in String): String {
  val u = match CloudAgents.PgStore.open(sc) { case Ok(x) -> x; case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = match CloudAgents.PgStore.q(u, "SELECT " + column + " AS v FROM tenant_model_credentials WHERE name = @p0", [name]) {
    case Ok(r) -> r
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  if rows.length == 0 {
    return "<no row>"
  }
  return CloudAgents.PgStore.col(rows[0], "v")
}

/// A statement run in `sc` (committed); rows affected, or -1 when the database refused it.
func rawExec(sc: in CloudAgents.Pg.TenantScope, statement: in String, params: in slice[String]): Int {
  val u = match CloudAgents.PgStore.open(sc) { case Ok(x) -> x; case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val n = match CloudAgents.PgStore.ex(u, statement, params) {
    case Ok(n) -> n
    case Err(_) -> return -1
  }
  match CloudAgents.PgStore.commit(u) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  return n
}


func countAll(sc: in CloudAgents.Pg.TenantScope): String {
  val u = match CloudAgents.PgStore.open(sc) { case Ok(x) -> x; case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = match CloudAgents.PgStore.q(u, "SELECT count(*)::text AS n FROM tenant_model_credentials", []) {
    case Ok(r) -> r
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  return CloudAgents.PgStore.col(rows[0], "n")
}

func forget(sc: in CloudAgents.Pg.TenantScope): Unit {
  match rawExec(sc, "DELETE FROM tenant_model_credentials", []) { case _ -> () }
}

// ─── The table ───────────────────────────────────────────────────────────────
test "migration 0025 creates the table with forced row-level security, a composite key and the usual grant" {
  if not live() {
    return
  }
  assertEqual(CloudAgents.Pg.Schema.latestVersion(), "0031_tenant_platform_mint_keys", "0031 is the latest migration")
  assertEqual(ownerScalar("SELECT count(*)::text AS v FROM public.schema_migrations WHERE version = '0025_tenant_model_credentials'"), "1", "recorded once")
  assertEqual(
    ownerScalar("SELECT (relrowsecurity AND relforcerowsecurity)::text AS v FROM pg_class WHERE oid = 'public.tenant_model_credentials'::regclass"),
    "true", "row-level security is enabled and forced"
  )
  assertEqual(
    ownerScalar("SELECT count(*)::text AS v FROM pg_policies WHERE schemaname = 'public' AND tablename = 'tenant_model_credentials' AND policyname = 'tenant_isolation'"),
    "1", "one tenant isolation policy"
  )
  assertEqual(
    ownerScalar(
      "SELECT string_agg(a.attname, ',' ORDER BY k.ord) AS v FROM pg_index i " +
        "JOIN LATERAL unnest(i.indkey) WITH ORDINALITY AS k(attnum, ord) ON true " +
        "JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum " +
        "WHERE i.indrelid = 'public.tenant_model_credentials'::regclass AND i.indisprimary"
    ),
    "tenant_id,name", "one value per name per organisation"
  )
  assertEqual(
    ownerScalar(
      "SELECT string_agg(column_name || ':' || is_nullable, ',' ORDER BY column_name) AS v FROM information_schema.columns " +
        "WHERE table_schema = 'public' AND table_name = 'tenant_model_credentials'"
    ),
    "created_at:NO,created_by:NO,name:NO,tenant_id:NO,updated_at:NO,updated_by:NO,value_encrypted:NO", "exactly the designed columns, all NOT NULL"
  )
  assertEqual(
    ownerScalar(
      "SELECT (has_table_privilege('cloudagents_app', 'public.tenant_model_credentials', 'SELECT') AND " +
        "has_table_privilege('cloudagents_app', 'public.tenant_model_credentials', 'INSERT') AND " +
        "has_table_privilege('cloudagents_app', 'public.tenant_model_credentials', 'UPDATE') AND " +
        "has_table_privilege('cloudagents_app', 'public.tenant_model_credentials', 'DELETE'))::text AS v"
    ),
    "true", "the service role has the usual DML grant"
  )
  assertEqual(
    ownerScalar("SELECT has_table_privilege('cloudagents_app', 'public.tenant_model_credentials', 'TRUNCATE')::text AS v"),
    "false", "and cannot truncate"
  )
  assertEqual(
    ownerScalar("SELECT (rolsuper OR rolbypassrls)::text AS v FROM pg_roles WHERE rolname = 'cloudagents_app'"),
    "false", "the service role is bound by row-level security, so the isolation tests are not vacuous"
  )
}

// ─── Round trip and encryption ───────────────────────────────────────────────
test "a stored key round-trips, is trimmed, and is vault-format ciphertext at rest" {
  if not live() {
    return
  }
  val sc = newScope("rt")
  put(sc, "ANTHROPIC_API_KEY", "  sk-ant-api03-roundtrip-secret \n")
  assertEqual(value(sc, "ANTHROPIC_API_KEY"), "sk-ant-api03-roundtrip-secret", "decrypts to the trimmed value")
  val blob = raw(sc, "value_encrypted", "ANTHROPIC_API_KEY")
  assertTrue(blob.startsWith("k1:"), "the vault's k1 format")
  assertEqual(CloudAgents.Crypto.blobKeyId(blob), CloudAgents.Crypto.currentKeyId(), "under the current key id")
  assertFalse(blob.contains("roundtrip-secret"), "the plaintext is not in the column")
  assertFalse(blob.contains("sk-ant"), "nor a prefix of it")
  put(sc, "GEMINI_API_KEY", "AIza-gemini-secret")
  assertEqual(value(sc, "GEMINI_API_KEY"), "AIza-gemini-secret", "a second name")
  assertEqual(value(sc, "ANTHROPIC_API_KEY"), "sk-ant-api03-roundtrip-secret", "the first is unchanged")
  assertEqual(value(scopeFor(sc.tenantId, sc.userId), "OPENAI_API_KEY"), "<none>", "an unstored name is none, not an error")
  forget(sc)
}

test "the listing returns names, the last writer and a time, and never a value" {
  if not live() {
    return
  }
  val sc = newScope("list")
  assertEqual(listing(sc), "", "nothing stored")
  put(sc, "GEMINI_API_KEY", "gem-list-secret")
  put(sc, "ANTHROPIC_API_KEY", "ant-list-secret")
  assertEqual(listing(sc), "ANTHROPIC_API_KEY,GEMINI_API_KEY,", "byte-ordered names")
  val xs = match Store.listNames(sc) { case Ok(v) -> v; case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
  assertEqual(xs[0].updatedBy, sc.userId, "the last writer")
  assertTrue(xs[0].updatedAt.length.toInt() >= 12, "an epoch-milliseconds time: " + xs[0].updatedAt)
  assertFalse(xs[0].name.contains("secret") or xs[0].updatedBy.contains("secret") or xs[0].updatedAt.contains("secret"), "no value in a field")
  forget(sc)
}

// ─── Replace and delete ──────────────────────────────────────────────────────
test "a replace is one atomic row: new value, new ciphertext, the first writer kept, the last writer recorded" {
  if not live() {
    return
  }
  val first = newScope("rep")
  val second = scopeFor(first.tenantId, "t-mc-second-" + uid())
  put(first, "ANTHROPIC_API_KEY", "old-secret-value")
  val oldBlob = raw(first, "value_encrypted", "ANTHROPIC_API_KEY")
  val created = raw(first, "created_at", "ANTHROPIC_API_KEY")
  put(second, "ANTHROPIC_API_KEY", "new-secret-value")
  assertEqual(countAll(first), "1", "still one row for the name")
  assertEqual(value(first, "ANTHROPIC_API_KEY"), "new-secret-value", "the new value")
  assertTrue(raw(first, "value_encrypted", "ANTHROPIC_API_KEY") != oldBlob, "a new ciphertext")
  assertEqual(raw(first, "created_by", "ANTHROPIC_API_KEY"), first.userId, "created_by is the first writer")
  assertEqual(raw(first, "updated_by", "ANTHROPIC_API_KEY"), second.userId, "updated_by is the latest writer")
  assertEqual(raw(first, "created_at", "ANTHROPIC_API_KEY"), created, "created_at is kept")
  assertTrue(
    raw(first, "(updated_at >= created_at)::text", "ANTHROPIC_API_KEY") == "true", "updated_at is not before created_at"
  )
  forget(first)
}

test "a revoke deletes the row, reports what it removed, and leaves the other name" {
  if not live() {
    return
  }
  val sc = newScope("del")
  put(sc, "ANTHROPIC_API_KEY", "ant-del-secret")
  put(sc, "GEMINI_API_KEY", "gem-del-secret")
  val n = match Store.deleteModelCredential(sc, "ANTHROPIC_API_KEY") { case Ok(x) -> x; case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
  assertEqualInt(n, 1, "one row removed")
  assertEqual(value(sc, "ANTHROPIC_API_KEY"), "<none>", "gone")
  assertEqual(value(sc, "GEMINI_API_KEY"), "gem-del-secret", "the other is untouched")
  val again = match Store.deleteModelCredential(sc, "ANTHROPIC_API_KEY") { case Ok(x) -> x; case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
  assertEqualInt(again, 0, "deleting an absent name removes nothing")
  forget(sc)
}

// ─── Isolation ───────────────────────────────────────────────────────────────
test "another tenant sees nothing, can change nothing and cannot write into this tenant" {
  if not live() {
    return
  }
  val a = newScope("isoa")
  val b = newScope("isob")
  put(a, "ANTHROPIC_API_KEY", "tenant-a-secret")
  assertEqual(listing(b), "", "B lists nothing")
  assertEqual(value(b, "ANTHROPIC_API_KEY"), "<none>", "B reads nothing")
  assertEqual(countAll(b), "0", "a raw count in B's scope is zero: the policy, not the code, hides the row")
  assertEqual(raw(b, "value_encrypted", "ANTHROPIC_API_KEY"), "<no row>", "B's raw select finds no row")
  val removed = match Store.deleteModelCredential(b, "ANTHROPIC_API_KEY") { case Ok(x) -> x; case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
  assertEqualInt(removed, 0, "B cannot delete A's key")
  assertEqualInt(rawExec(b, "UPDATE tenant_model_credentials SET value_encrypted = 'x'", []), 0, "B cannot update A's row")
  assertEqualInt(
    rawExec(
      b,
      "INSERT INTO tenant_model_credentials (tenant_id, name, value_encrypted, created_by, updated_by) VALUES (@p0, 'GEMINI_API_KEY', 'x', 'b', 'b')",
      [a.tenantId]
    ),
    -1, "B cannot insert a row for A's tenant (the policy's WITH CHECK)"
  )
  put(b, "ANTHROPIC_API_KEY", "tenant-b-secret")
  assertEqual(value(a, "ANTHROPIC_API_KEY"), "tenant-a-secret", "the same name in two tenants stays separate: A")
  assertEqual(value(b, "ANTHROPIC_API_KEY"), "tenant-b-secret", "the same name in two tenants stays separate: B")
  assertEqual(listing(a), "ANTHROPIC_API_KEY,", "A still lists its one name")
  forget(a)
  forget(b)
}

test "without a tenant in scope the table shows no row" {
  if not live() {
    return
  }
  val a = newScope("noscope")
  put(a, "ANTHROPIC_API_KEY", "scoped-secret")
  val u = match CloudAgents.PgStore.openUnscoped() { case Ok(x) -> x; case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = match CloudAgents.PgStore.q(u, "SELECT count(*)::text AS n FROM tenant_model_credentials", []) {
    case Ok(r) -> r
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  assertEqual(CloudAgents.PgStore.col(rows[0], "n"), "0", "an unscoped unit sees nothing")
  forget(a)
}

// ─── The allowlist and the other refusals ────────────────────────────────────
test "only the two first-release names are stored; every other name is refused and writes nothing" {
  if not live() {
    return
  }
  val sc = newScope("names")
  assertEqual(refusal(sc, "CLAUDE_CODE_OAUTH_TOKEN", "a-login"), "name_subscription_login", "subscription login")
  assertEqual(refusal(sc, "CLAUDE_CREDENTIALS_JSON", "{}"), "name_subscription_login", "credentials blob")
  assertEqual(refusal(sc, "GITHUB_TOKEN", "ghp_x"), "name_github", "a GitHub name")
  assertEqual(refusal(sc, "PATH", "/bin"), "name_reserved", "a reserved name")
  assertEqual(refusal(sc, "OPENAI_API_KEY", "sk-x"), "name_not_storable", "an unrouted provider")
  assertEqual(refusal(sc, "GOOGLE_API_KEY", "g-x"), "name_not_storable", "a Gemini alias")
  assertEqual(refusal(sc, "anthropic_api_key", "sk-x"), "name_not_storable", "lower case")
  assertEqual(refusal(sc, "", "sk-x"), "name_empty", "empty")
  assertEqual(countAll(sc), "0", "nothing was written by any refused call")
  forget(sc)
}

test "a bad value, or a write by the operator or nobody, is refused and writes nothing" {
  if not live() {
    return
  }
  val sc = newScope("vals")
  assertEqual(refusal(sc, "ANTHROPIC_API_KEY", ""), "value_empty", "empty value")
  assertEqual(refusal(sc, "ANTHROPIC_API_KEY", "  \n "), "value_empty", "blank value")
  assertEqual(refusal(sc, "ANTHROPIC_API_KEY", "sk-ant\nX-Injected: 1"), "value_control_characters", "a header-injection value")
  var long = ""
  var i = 0
  while i < 4097 {
    long = long + "a"
    i = i + 1
  }
  assertEqual(refusal(sc, "ANTHROPIC_API_KEY", long), "value_too_long", "4097 characters")
  assertEqual(refusal(scopeFor(sc.tenantId, "operator"), "ANTHROPIC_API_KEY", "sk-x"), "actor_operator", "the operator")
  assertEqual(refusal(scopeFor(sc.tenantId, "operator:previous"), "ANTHROPIC_API_KEY", "sk-x"), "actor_operator", "the operator on the previous token")
  assertEqual(refusal(scopeFor(sc.tenantId, ""), "ANTHROPIC_API_KEY", "sk-x"), "actor_empty", "no actor")
  assertEqual(countAll(sc), "0", "nothing was written by any refused call")
  var ok4096 = ""
  i = 0
  while i < 4096 {
    ok4096 = ok4096 + "a"
    i = i + 1
  }
  put(sc, "ANTHROPIC_API_KEY", ok4096)
  assertEqual(toString(value(sc, "ANTHROPIC_API_KEY").length.toInt()), "4096", "4096 characters is stored whole")
  forget(sc)
}

test "the ceiling of eight names stops a ninth, and still lets a stored name be replaced" {
  if not live() {
    return
  }
  val sc = newScope("cap")
  var i = 0
  while i < 7 {
    assertEqualInt(
      rawExec(
        sc,
        "INSERT INTO tenant_model_credentials (name, value_encrypted, created_by, updated_by) VALUES (@p0, 'filler', 'f', 'f')",
        ["FILLER_" + toString(i)]
      ),
      1, "a filler row"
    )
    i = i + 1
  }
  put(sc, "ANTHROPIC_API_KEY", "eighth-secret")
  assertEqual(refusal(sc, "GEMINI_API_KEY", "ninth-secret"), "too_many_names", "a ninth name is refused")
  put(sc, "ANTHROPIC_API_KEY", "replaced-at-the-ceiling")
  assertEqual(value(sc, "ANTHROPIC_API_KEY"), "replaced-at-the-ceiling", "a replace at the ceiling works")
  assertEqual(countAll(sc), "8", "eight rows")
  forget(sc)
}

// ─── Unreadable blobs ────────────────────────────────────────────────────────
test "a blob that cannot be decrypted is an error, not a throw, an empty value or a fallback" {
  if not live() {
    return
  }
  val sc = newScope("bad")
  put(sc, "ANTHROPIC_API_KEY", "readable-secret")
  put(sc, "GEMINI_API_KEY", "gemini-readable-secret")
  val good = raw(sc, "value_encrypted", "ANTHROPIC_API_KEY")
  val lastChar = good.substring(good.length.toInt() - 1, 1)
  val tampered = good.substring(0, good.length.toInt() - 1) + (if lastChar == "A" then "B" else "A")
  assertEqualInt(rawExec(sc, "UPDATE tenant_model_credentials SET value_encrypted = @p0 WHERE name = 'ANTHROPIC_API_KEY'", [tampered]), 1, "tampered")
  assertTrue(value(sc, "ANTHROPIC_API_KEY").startsWith("<error:"), "a tampered blob is an error: " + value(sc, "ANTHROPIC_API_KEY"))
  assertEqualInt(rawExec(sc, "UPDATE tenant_model_credentials SET value_encrypted = 'not a blob at all' WHERE name = 'GEMINI_API_KEY'", []), 1, "garbage")
  assertTrue(value(sc, "GEMINI_API_KEY").startsWith("<error:"), "garbage is an error: " + value(sc, "GEMINI_API_KEY"))
  assertFalse(value(sc, "GEMINI_API_KEY").contains("not a blob at all"), "the error does not echo the stored text")
  put(sc, "ANTHROPIC_API_KEY", "readable-again")
  assertEqual(value(sc, "ANTHROPIC_API_KEY"), "readable-again", "a fresh write replaces an unreadable one")
  forget(sc)
}
