//! CloudAgents.PgStore.TenantModelCredentials: an organisation's stored model API keys
//! (docs/org-model-credentials.md section 2.2, migration 0025). One row per (tenant, name): the
//! key encrypted at rest (`k1:<key id>:<body>`, exactly as the vault's), who first wrote it and who
//! wrote it last. Every call runs under the caller's tenant scope, so row-level security confines it
//! to that tenant.
//!
//! The rules for what may be stored live in the pure `CloudAgents.OrgModelCredentials`, and `put`
//! applies them again here, so no caller can store a name that is not on the allowlist, a value of
//! the wrong shape, or a write attributed to the operator.
//!
//! A value is never read back by a listing: `listNames` returns name, `updatedAt` and `updatedBy`
//! and never decrypts. `modelCredentialValue` is the one reader of `value_encrypted` (apart from
//! `--reencrypt`), for the model proxy's authorisation service; no API handler calls it. Nothing here
//! logs a value, a prefix of one, or the ciphertext.
//!
//! Nothing calls this package from a route or a run yet (docs/org-model-credentials.md section 4,
//! PR 1): it is storage only.
@runtime_checked
package CloudAgents.PgStore.TenantModelCredentials

import Std.Core
import Db
import CloudAgents.Crypto
import CloudAgents.OrgModelCredentials
import CloudAgents.Pg
import CloudAgents.PgStore
import CloudAgents.Repository.Types
import CloudAgents.Db

/// What a listing shows for one stored key: never the value.
pub record ModelCredentialName {
  pub name: String
  pub updatedAt: String
  pub updatedBy: String
}

/// The result of a write that reached the store's own checks: stored, or refused with a code
/// (`name_<code>`, `value_<code>`, `actor_<code>` from the pure rules, or `too_many_names`).
pub record ModelCredentialPutOutcome {
  pub stored: Bool
  pub refusal: String
}

func c(r: in DbRow, name: in String): String {
  return CloudAgents.PgStore.col(r, name)
}

func cryptoErr(e: in CloudAgents.Crypto.CryptoError): CloudAgents.Repository.Types.CredentialError {
  return CloudAgents.Repository.Types.Crypto(error = e)
}

func dbErr(e: in CloudAgents.Db.DbError): CloudAgents.Repository.Types.CredentialError {
  return CloudAgents.Repository.Types.Db(error = e)
}

func refused(code: in String): Result[ModelCredentialPutOutcome, CloudAgents.Repository.Types.CredentialError] {
  return Ok(value = ModelCredentialPutOutcome(stored = false, refusal = code))
}

func namesIn(rows: in slice[DbRow]): slice[String] {
  var acc: slice[String] = []
  for r in rows {
    acc = acc.append(c(r, "name"))
  }
  return acc
}

/// Store (or replace) the organisation's key under `name`; the value is trimmed, then encrypted.
/// A replace keeps `created_by` and `created_at` and sets `updated_by` (the scope's user) and
/// `updated_at`. `Ok` with `stored = false` and a refusal code when the name, value or actor, or the
/// ceiling on names, says no (nothing is written then). The count and the write share one
/// transaction under a per-tenant advisory lock, so two concurrent first writes cannot pass the
/// ceiling together.
pub func putModelCredential(
  sc: in CloudAgents.Pg.TenantScope, name: in String, value: in String
): Result[ModelCredentialPutOutcome, CloudAgents.Repository.Types.CredentialError] {
  match CloudAgents.OrgModelCredentials.validateName(name) {
    case Ok(_) -> ()
    case Err(code) -> return refused("name_" + code)
  }
  val trimmed = match CloudAgents.OrgModelCredentials.validateValue(value) {
    case Ok(v) -> v
    case Err(code) -> return refused("value_" + code)
  }
  match CloudAgents.OrgModelCredentials.validateActor(sc.userId) {
    case Ok(_) -> ()
    case Err(code) -> return refused("actor_" + code)
  }
  val encrypted = match CloudAgents.Crypto.encrypt(trimmed) {
    case Ok(blob) -> blob
    case Err(e) -> return Err(error = cryptoErr(e))
  }
  val u = match CloudAgents.PgStore.open(sc) {
    case Ok(x) -> x
    case Err(e) -> return Err(error = dbErr(e))
  }
  defer {
    CloudAgents.PgStore.release(u)
  }
  match CloudAgents.PgStore.q(u, "SELECT pg_advisory_xact_lock(hashtext(@p0))", ["tenant_model_credentials:" + sc.tenantId]) {
    case Ok(_) -> ()
    case Err(e) -> return Err(error = dbErr(e))
  }
  val existing = match CloudAgents.PgStore.q(u, "SELECT name FROM tenant_model_credentials", []) {
    case Ok(r) -> namesIn(r)
    case Err(e) -> return Err(error = dbErr(e))
  }
  if not CloudAgents.OrgModelCredentials.mayStoreName(existing, name) {
    return refused("too_many_names")
  }
  match CloudAgents.PgStore.ex(
    u,
    "INSERT INTO tenant_model_credentials (name, value_encrypted, created_by, updated_by) VALUES (@p0, @p1, @p2, @p2) " +
      "ON CONFLICT (tenant_id, name) DO UPDATE SET value_encrypted = EXCLUDED.value_encrypted, " +
      "updated_by = EXCLUDED.updated_by, updated_at = now()",
    [name, encrypted, sc.userId]
  ) {
    case Ok(_) -> ()
    case Err(e) -> return Err(error = dbErr(e))
  }
  match CloudAgents.PgStore.commit(u) {
    case Ok(_) -> return Ok(value = ModelCredentialPutOutcome(stored = true, refusal = ""))
    case Err(e) -> return Err(error = dbErr(e))
  }
}

/// Remove the organisation's key under `name`; rows affected (0 = none stored).
pub func deleteModelCredential(sc: in CloudAgents.Pg.TenantScope, name: in String): Result[Int, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val n = CloudAgents.PgStore.ex(u, "DELETE FROM tenant_model_credentials WHERE name = @p0", [name])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n)
}

/// The names the organisation has stored, byte-ordered, with when and by whom each was last
/// written. Never decrypts and never returns a value.
pub func listNames(
  sc: in CloudAgents.Pg.TenantScope
): Result[slice[ModelCredentialName], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(
    u,
    "SELECT name, updated_by, " + CloudAgents.Pg.msOut("updated_at") +
      " AS updated_at FROM tenant_model_credentials ORDER BY name COLLATE \"C\"",
    []
  )?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[ModelCredentialName] = []
  for r in rows {
    acc = acc.append(ModelCredentialName(name = c(r, "name"), updatedAt = c(r, "updated_at"), updatedBy = c(r, "updated_by")))
  }
  return Ok(value = acc)
}

/// The decrypted key stored under `name`, for the model proxy's authorisation service only.
/// `Ok(None)` when none is stored (decided before any decryption); a stored value that cannot be
/// decrypted (a tampered blob, an unknown key id) is an error, never a skip and never a fallback.
pub func modelCredentialValue(
  sc: in CloudAgents.Pg.TenantScope, name: in String
): Result[Option[String], CloudAgents.Repository.Types.CredentialError] {
  val u = match CloudAgents.PgStore.open(sc) {
    case Ok(x) -> x
    case Err(e) -> return Err(error = dbErr(e))
  }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = match CloudAgents.PgStore.q(u, "SELECT value_encrypted FROM tenant_model_credentials WHERE name = @p0", [name]) {
    case Ok(r) -> r
    case Err(e) -> return Err(error = dbErr(e))
  }
  match CloudAgents.PgStore.commit(u) {
    case Ok(_) -> ()
    case Err(e) -> return Err(error = dbErr(e))
  }
  if rows.length == 0 {
    return Ok(value = None)
  }
  return match CloudAgents.Crypto.decrypt(c(rows[0], "value_encrypted")) {
    case Ok(p) -> Ok(value = Some(value = p))
    case Err(e) -> Err(error = cryptoErr(e))
  }
}
