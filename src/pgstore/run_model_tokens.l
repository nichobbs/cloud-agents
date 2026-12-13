//! CloudAgents.PgStore.RunModelTokens: the per-run model proxy tokens (docs/org-model-credentials.md
//! section 2.11.4, migration 0027).
//!
//! `run_model_tokens` is a global table, like `run_credential_grants` and `handoff_tokens`: the proxy's
//! authorisation service resolves a token by its hash before it knows any tenant, so these units are
//! unscoped and each function states its tenant, session or run in its own WHERE clause. The caller
//! has authorised the call (the start path for `mint`, the proxy for `lookup`, the run lifecycle for
//! the revocations).
//!
//! Only the SHA-256 of a token is stored (`CloudAgents.RunModelTokens.hashToken`), never the token: the
//! plaintext exists once, in the result of `mint`, and nowhere else. Expiry is judged by the database
//! clock. The service role may insert, read, and update only the use and revocation columns, and never
//! delete a row: a revoked or expired token stays visible. A trigger makes a revocation final, so
//! revoking twice leaves the first time and reason standing.
//!
//! Nothing here logs a token, a hash or a scope's contents beyond the key NAMES.
//!
//! The revocation entry points are the ones the design lists (docs/org-model-credentials.md 2.11.4):
//! `revokeForSession` (run end, takeover, cancel), `revokeInScope` (the freeze sweep),
//! `revokeForUser` (revoking a hand-off token: its sessions' user is `handoff:<id>`), `revokeForTenant`,
//! `revokeForRun` and `revokeToken` (a start that fails after the row exists), and `revokeEndedRunsOfSession`
//! (the retry-safe run-end and takeover revoke: every live token whose run is no longer the session's running run).
@runtime_checked
package CloudAgents.PgStore.RunModelTokens

import Std.Core
import Std.Parse
import Std.Uuid
import Db
import CloudAgents.Db
import CloudAgents.Freeze
import CloudAgents.Pg
import CloudAgents.PgStore
import CloudAgents.RunModelTokens

/// What `mint` answers: the plaintext token exactly once (`refusal` is "" then), or a refusal code and
/// no row (`scope_<code>`, `provider_mismatch`, `bad_run`, `bad_session`, `bad_tenant`, `bad_user`).
pub record MintResult {
  pub token: String
  pub refusal: String
}

/// A stored token as the proxy reads it. `state` is `live`, `revoked` or `expired` (the database
/// clock); there is no value in it, and not the token or its hash.
pub record TokenInfo {
  pub tenantId: String
  pub sessionId: String
  pub runSeq: Int
  pub userId: String
  pub harness: String
  pub provider: String
  /// The key names the token may use, as the stored JSON array text.
  pub keyNames: String
  pub state: String
  pub requestCount: Int
  pub firstUsed: Bool
  pub revokedReason: String
}

func col(r: in DbRow, name: in String): String {
  return CloudAgents.PgStore.col(r, name)
}

func newId(): String {
  return Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

func refused(code: in String): Result[MintResult, CloudAgents.Db.DbError] {
  return Ok(value = MintResult(token = "", refusal = code))
}

/// Mint a token for one run and store its hash. The checks are the pure ones, repeated here so the
/// store cannot be bypassed: the harness routes to `provider`, the scope is a valid scope for that
/// provider, and the tenant, session and user are present and the run number is not negative. The row
/// expires `CloudAgents.RunModelTokens.lifetimeMinutes` after the database's now.
pub func mint(
  tenantId: in String,
  sessionId: in String,
  runSeq: in Int,
  userId: in String,
  harness: in String,
  provider: in String,
  scopeNames: in slice[String]
): Result[MintResult, CloudAgents.Db.DbError] {
  if tenantId.length.toInt() == 0 {
    return refused("bad_tenant")
  }
  if sessionId.length.toInt() == 0 {
    return refused("bad_session")
  }
  if userId.length.toInt() == 0 {
    return refused("bad_user")
  }
  if runSeq < 0 {
    return refused("bad_run")
  }
  if provider.length.toInt() == 0 or CloudAgents.RunModelTokens.providerForHarness(harness) != provider {
    return refused("provider_mismatch")
  }
  val names = match CloudAgents.RunModelTokens.validateScope(provider, scopeNames) {
    case Ok(ok) -> ok
    case Err(code) -> return refused("scope_" + code)
  }
  val raw = CloudAgents.RunModelTokens.assemble(newId(), newId(), newId())
  val params: slice[String] = [
    CloudAgents.RunModelTokens.hashToken(raw),
    sessionId,
    toString(runSeq),
    tenantId,
    userId,
    harness,
    provider,
    CloudAgents.RunModelTokens.scopeJson(names),
    toString(CloudAgents.RunModelTokens.lifetimeMinutes())
  ]
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  CloudAgents.PgStore.ex(
    u,
    "INSERT INTO run_model_tokens (token_hash, session_id, run_seq, tenant_id, user_id, harness, provider, scope, expires_at) " +
      "VALUES (@p0, @p1, @p2::integer, @p3, @p4, @p5, @p6, @p7, now() + (@p8::integer * interval '1 minute'))",
    params
  )?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = MintResult(token = raw, refusal = ""))
}

func parseCount(s: in String): Int {
  return match tryParseInt(s) {
    case Ok(n) -> n
    case Err(_) -> 0
  }
}

func toInfo(r: in DbRow): TokenInfo {
  return TokenInfo(
    tenantId = col(r, "tenant_id"),
    sessionId = col(r, "session_id"),
    runSeq = parseCount(col(r, "run_seq")),
    userId = col(r, "user_id"),
    harness = col(r, "harness"),
    provider = col(r, "provider"),
    keyNames = col(r, "scope"),
    state = col(r, "state"),
    requestCount = parseCount(col(r, "request_count")),
    firstUsed = col(r, "first_used") == "1",
    revokedReason = col(r, "revoked_reason")
  )
}

/// Look a token up by the SHA-256 the proxy computed (the proxy never needs the plaintext again). The
/// state is decided on the database clock in the same read: `revoked`, then `expired`, otherwise `live`.
/// None for an unknown hash. Nothing is written.
pub func lookupByHash(tokenHash: in String): Result[Option[TokenInfo], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val params: slice[String] = [tokenHash]
  val rows = CloudAgents.PgStore.q(
    u,
    "SELECT tenant_id, session_id, run_seq::text AS run_seq, user_id, harness, provider, scope, request_count::text AS request_count, " +
      "CASE WHEN first_used_at IS NULL THEN '0' ELSE '1' END AS first_used, revoked_reason, " +
      "CASE WHEN revoked_at IS NOT NULL THEN 'revoked' WHEN expires_at <= now() THEN 'expired' ELSE 'live' END AS state " +
      "FROM run_model_tokens WHERE token_hash = @p0",
    params
  )?
  CloudAgents.PgStore.commit(u)?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return Ok(value = Some(value = toInfo(rows[0])))
}

/// Look a presented token up: a value that does not have the token shape is unknown without a query.
pub func lookup(token: in String): Result[Option[TokenInfo], CloudAgents.Db.DbError] {
  if not CloudAgents.RunModelTokens.looksLikeToken(token) {
    return Ok(value = None)
  }
  return lookupByHash(CloudAgents.RunModelTokens.hashToken(token))
}

// ─── Revocation ──────────────────────────────────────────────────────────────
/// One UPDATE that revokes every LIVE row matching `cond` (an unrevoked row; a row already revoked
/// keeps its first time and reason, and an expired one is revoked too, which is harmless). Returns how
/// many rows changed. The time is the database clock and the trigger checks it again.
func revokeWhere(
  u: in CloudAgents.PgStore.PgUnit, cond: in String, params: in slice[String], reason: in String
): Result[Int, CloudAgents.Db.DbError] {
  var all: slice[String] = [CloudAgents.RunModelTokens.reasonOrUnknown(reason)]
  for p in params {
    all = all.append(p)
  }
  return CloudAgents.PgStore.ex(
    u, "UPDATE run_model_tokens SET revoked_at = now(), revoked_reason = @p0 WHERE revoked_at IS NULL AND " + cond, all
  )
}

func revokeOne(cond: in String, params: in slice[String], reason: in String): Result[Int, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val n = revokeWhere(u, cond, params, reason)?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n)
}

/// Revoke the token the plaintext `token` names (for a start that fails after the row exists). An
/// unknown or malformed value revokes nothing and is not an error. Returns how many rows changed.
pub func revokeToken(token: in String, reason: in String): Result[Int, CloudAgents.Db.DbError] {
  if not CloudAgents.RunModelTokens.looksLikeToken(token) {
    return Ok(value = 0)
  }
  val params: slice[String] = [CloudAgents.RunModelTokens.hashToken(token)]
  return revokeOne("token_hash = @p1", params, reason)
}

/// Revoke the tokens of one run of one session of one tenant.
pub func revokeForRun(
  tenantId: in String, sessionId: in String, runSeq: in Int, reason: in String
): Result[Int, CloudAgents.Db.DbError] {
  val params: slice[String] = [tenantId, sessionId, toString(runSeq)]
  return revokeOne("tenant_id = @p1 AND session_id = @p2 AND run_seq = @p3::integer", params, reason)
}

/// Revoke every live token of a session: its run has ended, been taken over by the sweep, or been
/// cancelled (the places that clear the callback token). A session runs one run at a time.
pub func revokeForSession(tenantId: in String, sessionId: in String, reason: in String): Result[Int, CloudAgents.Db.DbError] {
  val params: slice[String] = [tenantId, sessionId]
  return revokeOne("tenant_id = @p1 AND session_id = @p2", params, reason)
}

/// Revoke every live token of `sessionId` that does NOT belong to the run the session is RUNNING right now: the tokens of
/// runs that have ended (or been taken over), and nothing else. This is the revoke the run-end and takeover paths use
/// (`CloudAgents.PgStore.Sessions.endRun`, `releaseStrandedRun`), for two reasons (#1465):
///
///  - it is safe to REPEAT whatever happened before. The run-end revoke used to run only when the session update
///    changed a row, so once that update had gone through (and the callback token been cleared) a failed revoke
///    could never be retried: a second `endRun` saw no change and skipped it. This one is called every time and finds
///    whatever is still live;
///  - it cannot touch a NEWER run's token. A session starts its next run the moment it is IDLE, so a revoke of "every live
///    token of the session" that lands after the next `tryBeginRun` and its mint would kill the new run. This one spares
///    the token whose run is the session's running run, in the same statement.
///
/// It runs in the session owner's scope (`sc`, the scope of the `sessions` row) because `sessions` is under row-level
/// security. A session that scope cannot see revokes NOTHING (the `EXISTS` guard): an invisible session must never read as
/// "not running". The proxy independently refuses a token whose run is not the session's running run
/// (`CloudAgents.RunModelTokens.decide`: `not_running`, `wrong_run`), so this keeps the stored state honest rather than
/// being what stops a stale token. Returns how many rows changed.
pub func revokeEndedRunsOfSession(
  sc: in CloudAgents.Pg.TenantScope, sessionId: in String, reason: in String
): Result[Int, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.open(sc)?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val n = CloudAgents.PgStore.ex(
    u,
    "UPDATE run_model_tokens SET revoked_at = now(), revoked_reason = @p0 WHERE revoked_at IS NULL AND tenant_id = @p1 " +
      "AND session_id = @p2 " +
      "AND EXISTS (SELECT 1 FROM sessions s WHERE s.id = run_model_tokens.session_id AND s.tenant_id = run_model_tokens.tenant_id) " +
      "AND NOT EXISTS (SELECT 1 FROM sessions s WHERE s.id = run_model_tokens.session_id AND s.tenant_id = run_model_tokens.tenant_id " +
      "AND s.status = 'RUNNING' AND s.run_seq = run_model_tokens.run_seq)",
    [CloudAgents.RunModelTokens.reasonOrUnknown(reason), sc.tenantId, sessionId]
  )?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n)
}

/// Revoke every live token of one user in one tenant. Revoking a hand-off token calls it with the
/// token's synthetic user (`CloudAgents.Handoff.userIdFor`), so every live run of that token loses
/// model access.
pub func revokeForUser(tenantId: in String, userId: in String, reason: in String): Result[Int, CloudAgents.Db.DbError] {
  val params: slice[String] = [tenantId, userId]
  return revokeOne("tenant_id = @p1 AND user_id = @p2", params, reason)
}

/// Revoke every live token of a tenant (for example when the organisation's model key is revoked).
pub func revokeForTenant(tenantId: in String, reason: in String): Result[Int, CloudAgents.Db.DbError] {
  val params: slice[String] = [tenantId]
  return revokeOne("tenant_id = @p1", params, reason)
}

/// Revoke every live token in a freeze's scope, the same scope `Freezes.invalidateTokensInScope` clears
/// callback tokens in: global is every token, tenant is the tenant's, user is the user's (in one tenant
/// when the key names one, otherwise in all).
pub func revokeInScope(key: in CloudAgents.Freeze.FreezeKey, reason: in String): Result[Int, CloudAgents.Db.DbError] {
  if key.kind == CloudAgents.Freeze.scopeGlobal {
    val none: slice[String] = []
    return revokeOne("true", none, reason)
  }
  if key.kind == CloudAgents.Freeze.scopeTenant {
    return revokeForTenant(key.tenantId, reason)
  }
  val params: slice[String] = [key.userId, key.tenantId]
  return revokeOne("user_id = @p1 AND (@p2 = '' OR tenant_id = @p2)", params, reason)
}
