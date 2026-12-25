//! CloudAgents.PgStore.TenantGithubApps — the per-tenant GitHub App
//! (docs/tenant-github-apps.md, migration 0016), behind the `CloudAgents.Repository`
//! facade. One row per tenant: the App id, its private key encrypted at rest, and the
//! tenant's `require_tokens` flag. Every call runs under the caller's tenant scope, so
//! row-level security confines it to that tenant.
//!
//! The key is decrypted only by `tenantGithubApp`, for the run-credential broker.
//! Nothing here logs the key or the id of a stored App.
@runtime_checked
package CloudAgents.PgStore.TenantGithubApps

import Std.Core
import Db
import CloudAgents.Crypto
import CloudAgents.Pg
import CloudAgents.PgStore
import CloudAgents.Repository.Types
import CloudAgents.Db

/// A stored App with its key decrypted: server-side use only.
pub record TenantGithubApp {
  pub appId: String
  pub keyPem: String
  pub requireTokens: Bool
  pub strictIsolation: Bool
}

/// What a status read shows: no key.
pub record TenantGithubAppStatus {
  pub appId: String
  pub requireTokens: Bool
  pub strictIsolation: Bool
  pub updatedAt: String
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

func exec(sc: in CloudAgents.Pg.TenantScope, sqlText: in String, params: in slice[String]): Result[Int, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val n = CloudAgents.PgStore.ex(u, sqlText, params)?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n)
}

/// Store (or replace) the tenant's App; the key is encrypted at rest.
pub func putTenantGithubApp(
  appId: in String, keyPem: in String, requireTokens: in Bool, strictIsolation: in Bool, sc: in CloudAgents.Pg.TenantScope
): Result[Unit, CloudAgents.Repository.Types.CredentialError] {
  val encrypted = match CloudAgents.Crypto.encrypt(keyPem) {
    case Ok(blob) -> blob
    case Err(e) -> return Err(error = cryptoErr(e))
  }
  val flag = if requireTokens { "true" } else { "false" }
  val isolation = if strictIsolation { "true" } else { "false" }
  match exec(
    sc,
    "INSERT INTO tenant_github_apps (app_id, key_encrypted, require_tokens, strict_isolation, updated_by, updated_at) " +
      "VALUES (@p0, @p1, @p2::boolean, @p4::boolean, @p3, now()) ON CONFLICT (tenant_id) DO UPDATE SET " +
      "app_id = EXCLUDED.app_id, key_encrypted = EXCLUDED.key_encrypted, require_tokens = EXCLUDED.require_tokens, " +
      "strict_isolation = EXCLUDED.strict_isolation, " +
      "updated_by = EXCLUDED.updated_by, updated_at = now()",
    [appId, encrypted, flag, sc.userId, isolation]
  ) {
    case Ok(_) -> return Ok(value = ())
    case Err(e) -> return Err(error = dbErr(e))
  }
}

/// Remove the tenant's App; rows affected (0 = none stored).
pub func deleteTenantGithubApp(sc: in CloudAgents.Pg.TenantScope): Result[Int, CloudAgents.Db.DbError] {
  return exec(sc, "DELETE FROM tenant_github_apps", [])
}

/// The stored App without its key, or None. Never decrypts.
pub func tenantGithubAppStatus(
  sc: in CloudAgents.Pg.TenantScope
): Result[Option[TenantGithubAppStatus], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(
    u, "SELECT app_id, require_tokens::text AS require_tokens, strict_isolation::text AS strict_isolation, " + CloudAgents.Pg.msOut("updated_at") + " AS updated_at FROM tenant_github_apps", []
  )?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(value = Some(value = TenantGithubAppStatus(
    appId = c(rows[0], "app_id"), requireTokens = c(rows[0], "require_tokens") == "true",
    strictIsolation = c(rows[0], "strict_isolation") == "true", updatedAt = c(rows[0], "updated_at")
  )))
}

/// The tenant's App with its key decrypted, for the run-credential broker only.
/// `Ok(None)` when none is stored; a stored but undecryptable key is an error (the
/// caller refuses the run, it never falls back).
pub func tenantGithubApp(
  sc: in CloudAgents.Pg.TenantScope
): Result[Option[TenantGithubApp], CloudAgents.Repository.Types.CredentialError] {
  val u = match CloudAgents.PgStore.open(sc) {
    case Ok(x) -> x
    case Err(e) -> return Err(error = dbErr(e))
  }
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = match CloudAgents.PgStore.q(u, "SELECT app_id, key_encrypted, require_tokens::text AS require_tokens, strict_isolation::text AS strict_isolation FROM tenant_github_apps", []) {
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
  return match CloudAgents.Crypto.decrypt(c(rows[0], "key_encrypted")) {
    case Ok(pem) -> Ok(value = Some(value = TenantGithubApp(
      appId = c(rows[0], "app_id"), keyPem = pem, requireTokens = c(rows[0], "require_tokens") == "true",
      strictIsolation = c(rows[0], "strict_isolation") == "true"
    )))
    case Err(e) -> Err(error = cryptoErr(e))
  }
}
