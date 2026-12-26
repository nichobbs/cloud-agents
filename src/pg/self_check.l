//! CloudAgents.Pg.SelfCheck — the startup check that the service's Postgres
//! role cannot defeat row-level security (docs/phase11-postgres-tenancy.md
//! §5.1, §8).
//!
//! `FORCE ROW LEVEL SECURITY` binds a table's owner but not a superuser or a
//! `BYPASSRLS` role, so a service connected as any of those would pass every
//! isolation test vacuously. The service therefore refuses to start unless:
//! - its role is not a superuser, has no `BYPASSRLS`, and owns no table in
//!   `public` (and not the schema itself);
//! - the provisioned roles exist (`deploy/postgres/provision.sql`);
//! - it is not a member (directly or indirectly) of `cloudagents_owner`,
//!   `cloudagents_claimer`, `cloudagents_migrator`, or any superuser or
//!   `BYPASSRLS` role, which would let it switch to that role;
//! - the claim-function owner `cloudagents_claimer` cannot log in, and the
//!   unused former export role `cloudagents_migrator` cannot either;
//! - the schema is at the version this build expects (`--migrate` has run).
//! Each failure names what is wrong and where to fix it.
@runtime_checked
package CloudAgents.Pg.SelfCheck

import Std.Core
import Db
import CloudAgents.Pg
import CloudAgents.Pg.Schema

func one(conn: in DbConnection, stmtText: in String): Result[Option[DbRow], String] {
  return match conn.query(Db.sql(stmtText), []) {
    case Ok(rows) -> if rows.length > 0 then Ok(value = Some(value = rows[0])) else Ok(value = None)
    case Err(e) -> Err(error = "self-check query failed: " + e.message)
  }
}

func flag(row: in DbRow, name: in String): Bool {
  return Db.dbGetString(row, name) == "t" or Db.dbGetString(row, name) == "true" or Db.dbGetString(row, name) == "True"
}

func provisionHint(): String {
  return " (see deploy/postgres/provision.sql and docs/phase11-postgres-tenancy.md §8)"
}

/// The privileged roles the connected role is a member of, directly or
/// indirectly, comma-separated ("" when none): cloudagents_owner,
/// cloudagents_claimer, cloudagents_migrator, and any superuser or BYPASSRLS
/// role.
pub func privilegedMemberships(conn: in DbConnection): Result[String, String] {
  return match one(conn, "SELECT coalesce(string_agg(r.rolname, ', ' ORDER BY r.rolname), '') AS v FROM pg_roles r " + "WHERE r.rolname <> current_user AND pg_has_role(current_user, r.oid, 'MEMBER') " + "AND (r.rolsuper OR r.rolbypassrls OR r.rolname IN " + "('cloudagents_owner', 'cloudagents_claimer', 'cloudagents_migrator'))")? {
    case Some(r) -> Ok(value = Db.dbGetString(r, "v"))
    case None -> Ok(value = "")
  }
}

/// Check the connected role and database. `Ok(())` means safe to serve.
pub func check(conn: in DbConnection): Result[Unit, String] {
  val me = match one(conn, "SELECT current_user::text AS name, rolsuper::text AS su, rolbypassrls::text AS bypass " + "FROM pg_roles WHERE rolname = current_user")? {
    case Some(r) -> r
    case None -> return Err(error = "cannot read the service role from pg_roles")
  }
  val name = Db.dbGetString(me, "name")
  if flag(me, "su") {
    return Err(error = "service role '" + name + "' is a superuser, which bypasses row-level security" + provisionHint())
  }
  if flag(me, "bypass") {
    return Err(error = "service role '" + name + "' has BYPASSRLS" + provisionHint())
  }
  val owned = match one(conn, "SELECT count(*)::text AS n FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace " + "WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p') AND c.relowner = " + "(SELECT oid FROM pg_roles WHERE rolname = current_user)")? {
    case Some(r) -> Db.dbGetString(r, "n")
    case None -> "0"
  }
  if owned != "0" {
    return Err(
      error = "service role '" + name + "' owns " + owned +
        " table(s); tables must be owned by cloudagents_owner (run --migrate as that role)" +
        provisionHint()
    )
  }
  val schemaOwner = match one(conn, "SELECT pg_get_userbyid(nspowner)::text AS o FROM pg_namespace WHERE nspname = 'public'")? {
    case Some(r) -> Db.dbGetString(r, "o")
    case None -> ""
  }
  if schemaOwner == name {
    return Err(error = "service role '" + name + "' owns schema public" + provisionHint())
  }
  for role in ["cloudagents_owner", "cloudagents_claimer", "cloudagents_migrator"] {
    val found = match conn.query(Db.sql("SELECT rolcanlogin::text AS login FROM pg_roles WHERE rolname = @p0"), [role]) {
      case Ok(rows) -> rows
      case Err(e) -> return Err(error = "self-check query failed: " + e.message)
    }
    if found.length == 0 {
      return Err(error = "required role '" + role + "' does not exist" + provisionHint())
    }
    if role == "cloudagents_migrator" and flag(found[0], "login") {
      return Err(
        error = "cloudagents_migrator can log in; it is unused and must stay NOLOGIN " +
          "(ALTER ROLE cloudagents_migrator NOLOGIN)" +
          provisionHint()
      )
    }
    if role == "cloudagents_claimer" and flag(found[0], "login") {
      return Err(
        error = "cloudagents_claimer can log in; it must only be reachable through the claim functions " +
          "(ALTER ROLE cloudagents_claimer NOLOGIN)" +
          provisionHint()
      )
    }
  }
  // Membership, direct or indirect, in a privileged role would let the
  // service SET ROLE to it (or inherit it), bypassing the checks above.
  val privileged = privilegedMemberships(conn)?
  if privileged != "" {
    return Err(
      error = "service role '" + name + "' is a member of privileged role(s): " + privileged +
        "; revoke that membership" +
        provisionHint()
    )
  }
  // The audit trail is append-only by privilege: the service role must hold no
  // way to change or remove an event (migration 0007, docs/security-events.md).
  // The audit trail and the kill-switch history are append-only by privilege: the
  // service role must hold no way to change or remove a row of either (migrations
  // 0007, 0008 and 0010, docs/security-events.md, docs/kill-switch.md).
  val appendOnly: slice[String] = ["security_events", "freeze_history", "run_credential_grants", "handoff_push_outcomes", "run_postures"]
  for table in appendOnly {
    val auditWrite = match one(conn, "SELECT COALESCE(has_table_privilege(current_user, to_regclass('public." + table + "'), 'UPDATE') OR " + "has_table_privilege(current_user, to_regclass('public." + table + "'), 'DELETE') OR " + "has_table_privilege(current_user, to_regclass('public." + table + "'), 'TRUNCATE') OR " + "has_any_column_privilege(current_user, to_regclass('public." + table + "'), 'UPDATE'), false)::text AS bad")? {
      case Some(r) -> flag(r, "bad")
      case None -> false
    }
    if auditWrite {
      return Err(
        error = "service role '" + name + "' can UPDATE, DELETE or TRUNCATE public." + table + "; it must be " +
          "append-only (REVOKE UPDATE, DELETE, TRUNCATE ON public." + table + " FROM " +
          name +
          ")" +
          provisionHint()
      )
    }
  }
  // The hand-off push queue is a state table, not append-only (migration 0024): the service role may
  // change its state columns and nothing else, and never delete a row or truncate the table. A grant of
  // UPDATE on the table as a whole, or on any column that says what is pushed and for whom, would let a
  // compromised service role redirect a queued push, so each is checked (docs/runner-credentials.md
  // "The push is queued").
  val queueBad = match one(conn, "SELECT COALESCE(has_table_privilege(current_user, to_regclass('public.handoff_push_queue'), 'UPDATE') OR " + "has_table_privilege(current_user, to_regclass('public.handoff_push_queue'), 'DELETE') OR " + "has_table_privilege(current_user, to_regclass('public.handoff_push_queue'), 'TRUNCATE') OR " + "has_column_privilege(current_user, to_regclass('public.handoff_push_queue'), 'tenant_id', 'UPDATE') OR " + "has_column_privilege(current_user, to_regclass('public.handoff_push_queue'), 'session_id', 'UPDATE') OR " + "has_column_privilege(current_user, to_regclass('public.handoff_push_queue'), 'run_seq', 'UPDATE') OR " + "has_column_privilege(current_user, to_regclass('public.handoff_push_queue'), 'user_id', 'UPDATE') OR " + "has_column_privilege(current_user, to_regclass('public.handoff_push_queue'), 'repo_url', 'UPDATE') OR " + "has_column_privilege(current_user, to_regclass('public.handoff_push_queue'), 'branch', 'UPDATE') OR " + "has_column_privilege(current_user, to_regclass('public.handoff_push_queue'), 'harness', 'UPDATE') OR " + "has_column_privilege(current_user, to_regclass('public.handoff_push_queue'), 'profile_id', 'UPDATE'), false)::text AS bad")? {
    case Some(r) -> flag(r, "bad")
    case None -> false
  }
  if queueBad {
    return Err(
      error = "service role '" + name + "' can DELETE, TRUNCATE or UPDATE the identity columns of public.handoff_push_queue; " +
        "it may update only its state columns (REVOKE UPDATE, DELETE, TRUNCATE ON public.handoff_push_queue FROM " +
        name +
        ", then GRANT UPDATE on state columns only)" +
        provisionHint()
    )
  }
  // The per-run model proxy tokens (migration 0027) are used and revoked, never rewritten or removed: the
  // service role may update only the use and revocation columns, and never delete or truncate. A grant of
  // UPDATE on the table as a whole, or on any column that says whose token it is, what it may reach or
  // when it expires, would let a compromised service role widen a token (docs/org-model-credentials.md 2.11.4).
  var tokenIdentity = ""
  for column in ["token_hash", "session_id", "run_seq", "tenant_id", "user_id", "harness", "provider", "scope", "created_at", "expires_at"] {
    tokenIdentity = tokenIdentity + " OR has_column_privilege(current_user, to_regclass('public.run_model_tokens'), '" + column + "', 'UPDATE')"
  }
  val tokenBad = match one(conn, "SELECT COALESCE(has_table_privilege(current_user, to_regclass('public.run_model_tokens'), 'UPDATE') OR " + "has_table_privilege(current_user, to_regclass('public.run_model_tokens'), 'DELETE') OR " + "has_table_privilege(current_user, to_regclass('public.run_model_tokens'), 'TRUNCATE')" + tokenIdentity + ", false)::text AS bad")? {
    case Some(r) -> flag(r, "bad")
    case None -> false
  }
  if tokenBad {
    return Err(
      error = "service role '" + name + "' can DELETE, TRUNCATE or UPDATE the identity columns of public.run_model_tokens; " +
        "it may update only first_used_at, last_used_at, request_count, revoked_at and revoked_reason " +
        "(REVOKE UPDATE, DELETE, TRUNCATE ON public.run_model_tokens FROM " +
        name +
        ", then GRANT UPDATE on those columns only)" +
        provisionHint()
    )
  }
  // Hand-off tokens (migration 0021, narrowed by 0029): the service role may update only `last_used_at` and
  // `revoked_at`, and never delete or truncate. A grant of UPDATE on the table as a whole, or on any other
  // column, would let a compromised service role flip a token's opt-in to the organisation's model key
  // (`use_org_model_credentials`, fixed at mint), move it to another organisation or extend its life
  // (docs/org-model-credentials.md 2.4).
  var handoffIdentity = ""
  for column in ["id", "tenant_id", "created_by", "token_hash", "label", "created_at", "expires_at", "use_org_model_credentials"] {
    handoffIdentity = handoffIdentity + " OR has_column_privilege(current_user, to_regclass('public.handoff_tokens'), '" + column + "', 'UPDATE')"
  }
  val handoffBad = match one(conn, "SELECT COALESCE(has_table_privilege(current_user, to_regclass('public.handoff_tokens'), 'UPDATE') OR " + "has_table_privilege(current_user, to_regclass('public.handoff_tokens'), 'DELETE') OR " + "has_table_privilege(current_user, to_regclass('public.handoff_tokens'), 'TRUNCATE')" + handoffIdentity + ", false)::text AS bad")? {
    case Some(r) -> flag(r, "bad")
    case None -> false
  }
  if handoffBad {
    return Err(
      error = "service role '" + name + "' can DELETE, TRUNCATE or UPDATE the identity columns of public.handoff_tokens; " +
        "it may update only last_used_at and revoked_at " +
        "(REVOKE UPDATE, DELETE, TRUNCATE ON public.handoff_tokens FROM " +
        name +
        ", then GRANT UPDATE (last_used_at, revoked_at) ON public.handoff_tokens)" +
        provisionHint()
    )
  }
  val want = CloudAgents.Pg.Schema.latestVersion()
  val have = match one(conn, "SELECT coalesce(max(version), '') AS v FROM public.schema_migrations") {
    case Ok(Some(r)) -> Db.dbGetString(r, "v")
    case Ok(None) -> ""
    case Err(e) -> return Err(
      error = "cannot read public.schema_migrations (" + e + "); run CloudAgents.dll --migrate with " +
        CloudAgents.Pg.migrateDsnVar() +
        " set, and check the service role's grants" +
        provisionHint()
    )
  }
  if have != want {
    return Err(
      error = "database schema is at '" + have + "' but this build expects '" + want +
        "'; run CloudAgents.dll --migrate with " +
        CloudAgents.Pg.migrateDsnVar() +
        " set"
    )
  }
  return Ok(value = ())
}
