//! CloudAgents.PgStore.PlatformMintKeys: the Postgres store for a tenant's platform mint key
//! (docs/runner-credentials.md "Platform-minted tokens"), behind the `CloudAgents.Repository` facade.
//!
//! One row a tenant, encrypted at rest under the vault key and never returned by an endpoint. The key is an
//! opaque bearer the platform minted for the `mint` scope; cloud-agents does not interpret it. Only the API
//! decrypts it (`RunnerBroker.loadPlatformAccess`: run start, token renewal and the hand-off push), to ask the
//! platform for a repository token. It is never given to a runner.
@runtime_checked
package CloudAgents.PgStore.PlatformMintKeys

import Std.Core
import Db
import CloudAgents.Crypto
import CloudAgents.Pg
import CloudAgents.PgStore
import CloudAgents.Repository.Types
import CloudAgents.Db

func c(r: in DbRow, name: in String): String {
  return CloudAgents.PgStore.col(r, name)
}

func exec(
  sc: in CloudAgents.Pg.TenantScope, sql: in String, params: in slice[String]
): Result[Int, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val n = CloudAgents.PgStore.ex(u, sql, params)?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n)
}

func cryptoErr(e: in CloudAgents.Crypto.CryptoError): CloudAgents.Repository.Types.CredentialError {
  return CloudAgents.Repository.Types.Crypto(error = e)
}

func dbErr(e: in CloudAgents.Db.DbError): CloudAgents.Repository.Types.CredentialError {
  return CloudAgents.Repository.Types.Db(error = e)
}

/// Store (or replace) the tenant's platform mint key, encrypted at rest.
pub func putTenantPlatformMintKey(
  key: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Unit, CloudAgents.Repository.Types.CredentialError] {
  val encrypted = match CloudAgents.Crypto.encrypt(key) {
    case Ok(blob) -> blob
    case Err(e) -> return Err(error = cryptoErr(e))
  }
  match exec(sc, "INSERT INTO tenant_platform_mint_keys (value_encrypted, updated_by, updated_at) VALUES (@p0, @p1, now()) " + "ON CONFLICT (tenant_id) DO UPDATE SET value_encrypted = EXCLUDED.value_encrypted, " + "updated_by = EXCLUDED.updated_by, updated_at = now()", [encrypted, sc.userId]) {
    case Ok(_) -> return Ok(value = ())
    case Err(e) -> return Err(error = dbErr(e))
  }
}

/// Remove the tenant's platform mint key; rows affected (0 = none stored).
pub func deleteTenantPlatformMintKey(sc: in CloudAgents.Pg.TenantScope): Result[Int, CloudAgents.Db.DbError] {
  return exec(sc, "DELETE FROM tenant_platform_mint_keys", [])
}

/// Whether a key is stored, and when it was last set (epoch ms text). Never decrypts.
pub func tenantPlatformMintKeyStatus(sc: in CloudAgents.Pg.TenantScope): Result[Option[String], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT " + CloudAgents.Pg.msOut("updated_at") + " AS updated_at FROM tenant_platform_mint_keys", [])?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(value = Some(value = c(rows[0], "updated_at")))
}

/// The tenant's decrypted key, for the run start path only. `Ok(None)` when none is stored; a stored but
/// undecryptable value is an error (the caller refuses the run rather than start it unprotected).
pub func tenantPlatformMintKey(
  sc: in CloudAgents.Pg.TenantScope
): Result[Option[String], CloudAgents.Repository.Types.CredentialError] {
  val u = match CloudAgents.PgStore.open(sc) { case Ok(x) -> x; case Err(e) -> return Err(error = dbErr(e)) }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = match CloudAgents.PgStore.q(u, "SELECT value_encrypted FROM tenant_platform_mint_keys", []) {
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
