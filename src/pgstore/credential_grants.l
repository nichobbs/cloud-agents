//! CloudAgents.PgStore.CredentialGrants — storage for `run_credential_grants`, the
//! append-only record of which credentials each run received
//! (docs/runner-credentials.md D5, migration 0010).
//!
//! A GLOBAL table (no row-level security, like `security_events`): the worker thread
//! that creates a run's container writes it, and a read takes the tenant from the
//! caller's scope and the handler authorises it. There is no update and no delete: the
//! service role cannot, and nothing here tries.
@runtime_checked
package CloudAgents.PgStore.CredentialGrants

import Std.Core
import Db
import CloudAgents.Db
import CloudAgents.PgStore
import CloudAgents.RunnerCredentials
import CloudAgents.Streaming

/// One stored grant, as text (the JSON arrays are kept as the canonical text).
pub record StoredGrant {
  pub id: String
  pub occurredAt: String
  pub sessionId: String
  pub runSeq: Int
  pub tenantId: String
  pub userId: String
  pub harness: String
  pub mode: String
  pub credentialNames: String
  pub repoSource: String
  pub appRepos: String
  pub appPermissions: String
  pub appTokenExpiresAt: String
  pub installationId: String
  pub grantDigest: String
  pub appFallback: String
}

func col(r: in DbRow, name: in String): String {
  return CloudAgents.PgStore.col(r, name)
}

func parseInt(s: in String): Int {
  var n = 0
  var i = 0
  while i < s.length.toInt() and i < 9 {
    val c = s.codeUnitAt(i)
    if c >= 48 and c <= 57 {
      n = n * 10 + (c - 48)
    }
    i = i + 1
  }
  return n
}

func jsonArray(items: in slice[String]): String {
  var acc = ""
  var first = true
  for i in CloudAgents.RunnerCredentials.sortedNames(items) {
    val item = "\"" + CloudAgents.Streaming.jsonEscape(i) + "\""
    acc = if first { item } else { acc + "," + item }
    first = false
  }
  return "[" + acc + "]"
}

/// Record a run's grant. One INSERT on its own committed connection: it is durable
/// before this returns, so the caller can deliver credentials only after Ok.
pub func record(g: in CloudAgents.RunnerCredentials.GrantRecord): Result[Unit, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [
    g.sessionId,
    toString(g.runSeq),
    g.tenantId,
    g.userId,
    g.harness,
    g.mode,
    jsonArray(g.credentialNames),
    g.repoSource,
    jsonArray(g.appRepos),
    g.appPermissions,
    g.appTokenExpiresAt,
    g.installationId,
    CloudAgents.RunnerCredentials.grantDigest(g),
    g.appFallback
  ]
  CloudAgents.PgStore.ex(
    u,
    "INSERT INTO run_credential_grants (session_id, run_seq, tenant_id, user_id, harness, mode, credential_names, repo_source, app_repos, app_permissions, app_token_expires_at, installation_id, grant_digest, app_fallback) " +
      "VALUES (@p0, @p1::integer, @p2, @p3, @p4, @p5, @p6, @p7, @p8, @p9, @p10, @p11, @p12, @p13)",
    params
  )?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = ())
}

/// The grants of one session in one tenant, oldest first. The order is by the numeric column,
/// qualified: a bare `ORDER BY id` resolves to the `id::text AS id` output column and sorts
/// "10" before "9". Authorisation is the handler's: this returns every owner's rows of that tenant and session.
pub func listForSession(sessionId: in String, tenantId: in String): Result[slice[StoredGrant], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [sessionId, tenantId]
  val rows = CloudAgents.PgStore.q(
    u,
    "SELECT id::text AS id, occurred_at::text AS occurred_at, session_id, run_seq::text AS run_seq, tenant_id, user_id, harness, mode, credential_names, repo_source, app_repos, app_permissions, app_token_expires_at, installation_id, grant_digest, app_fallback " +
      "FROM run_credential_grants WHERE session_id = @p0 AND tenant_id = @p1 ORDER BY run_credential_grants.id",
    params
  )?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[StoredGrant] = []
  for r in rows {
    acc = acc.append(
      StoredGrant(
        id = col(r, "id"),
        occurredAt = col(r, "occurred_at"),
        sessionId = col(r, "session_id"),
        runSeq = parseInt(col(r, "run_seq")),
        tenantId = col(r, "tenant_id"),
        userId = col(r, "user_id"),
        harness = col(r, "harness"),
        mode = col(r, "mode"),
        credentialNames = col(r, "credential_names"),
        repoSource = col(r, "repo_source"),
        appRepos = col(r, "app_repos"),
        appPermissions = col(r, "app_permissions"),
        appTokenExpiresAt = col(r, "app_token_expires_at"),
        installationId = col(r, "installation_id"),
        grantDigest = col(r, "grant_digest"),
        appFallback = col(r, "app_fallback")
      )
    )
  }
  return Ok(value = acc)
}
