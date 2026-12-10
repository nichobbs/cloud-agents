//! CloudAgents.PgStore.HandoffTokens — storage for hand-off service tokens, the `rf_` credential a
//! separate product (Rangefinder) holds to start and read sessions in one organisation
//! (docs/handoff-token.md, docs/rangefinder-handoff.md decision 2).
//!
//! `handoff_tokens` is a global table, like `import_tokens`: a token is resolved before any tenant
//! is known (the token is what names the tenant), so these units are unscoped and the caller of
//! each function has authorised it (`CloudAgents.PgStore.Orgs.requireHandoffTokenManager` for the
//! organisation routes; the auth middleware for `resolveHandoffTokenState`). Only a token's hash is
//! stored, and expiry is judged by the database clock in the statement that records the use.
//!
//! A token acts as no user. The sessions it creates are owned by `CloudAgents.Handoff.userIdFor`
//! its id, in the token's tenant, and live in the ordinary tenant-scoped tables with their
//! forced row-level security.
@runtime_checked
package CloudAgents.PgStore.HandoffTokens

import Std.Core
import Std.Parse
import Std.Uuid
import Db
import CloudAgents.Pg
import CloudAgents.PgStore
import CloudAgents.Db
import CloudAgents.Crypto
import CloudAgents.Handoff

/// A hand-off token as listed. Times are epoch-millisecond text ("" for none); the value is never
/// part of it.
pub record HandoffTokenInfo {
  pub id: String
  pub label: String
  pub createdBy: String
  pub createdAt: String
  pub lastUsedAt: String
  pub revoked: Bool
  /// Epoch-millisecond text, on the database's clock.
  pub expiresAt: String
  pub expired: Bool
}

/// A newly created token. The raw token exists only here.
pub record CreatedHandoffToken {
  pub info: HandoffTokenInfo
  pub token: String
}

/// Which organisation a resolved token acts in.
pub record HandoffPrincipal {
  pub tokenId: String
  pub tenantId: String
}

/// The outcome of minting: the token, or the organisation's live-token cap.
pub union HandoffCreate {
  case HandoffCreated(created: CreatedHandoffToken)
  case HandoffCapReached(live: Int)
}

/// How a presented hand-off token resolved. Distinct cases for a genuine token whose life has
/// ended (expired or revoked): refused and recorded, but not a credential-guessing failure.
pub union HandoffResolution {
  case HandoffResolved(principal: HandoffPrincipal)
  case HandoffExpired(tokenId: String)
  case HandoffRevoked(tokenId: String)
  case HandoffUnknown
}

/// The most tokens one listing returns.
pub val maxListed: Int = 200

pub func hashHandoffToken(token: in String): String {
  return CloudAgents.Crypto.sha256Base64("handoff:" + token)
}

func newId(): String {
  return Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

func col(r: in DbRow, name: in String): String {
  return CloudAgents.PgStore.col(r, name)
}

func tokenCols(): String {
  return "id, label, created_by, " + CloudAgents.Pg.msOut("created_at") + " AS created_at, " +
    "COALESCE(" + CloudAgents.Pg.msOut("last_used_at") + ", '') AS last_used_at, " +
    "CASE WHEN revoked_at IS NULL THEN '0' ELSE '1' END AS revoked, " +
    CloudAgents.Pg.msOut("expires_at") + " AS expires_at, " +
    "CASE WHEN expires_at <= now() THEN '1' ELSE '0' END AS expired"
}

func toInfo(r: in DbRow): HandoffTokenInfo {
  return HandoffTokenInfo(
    id = col(r, "id"),
    label = col(r, "label"),
    createdBy = col(r, "created_by"),
    createdAt = col(r, "created_at"),
    lastUsedAt = col(r, "last_used_at"),
    revoked = col(r, "revoked") == "1",
    expiresAt = col(r, "expires_at"),
    expired = col(r, "expired") == "1"
  )
}

func liveWhere(): String {
  return "tenant_id = @p0 AND revoked_at IS NULL AND expires_at > now()"
}

// ─── Tokens ─────────────────────────────────────────────────────────────────
/// Mint a token for `tenantId` (the caller has been authorised by the organisation check),
/// recording `createdBy` (an actor label, never a credential). The tenant row is locked first, so
/// two concurrent mints cannot both pass the cap. `ttlDays` is already validated
/// (`CloudAgents.Handoff.ttlDaysFor`). `HandoffCapReached` and nothing written when the
/// organisation already holds `maxLive` live tokens (not revoked, not expired).
pub func createHandoffToken(
  tenantId: in String, createdBy: in String, label: in String, ttlDays: in Int, maxLive: in Int
): Result[HandoffCreate, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  // The lock serialises mints for this organisation. A missing tenant is refused by the INSERT's
  // foreign key (and the organisation check has already run), so nothing is checked here.
  CloudAgents.PgStore.q(u, "SELECT id FROM tenants WHERE id = @p0 FOR UPDATE", [tenantId])?
  val live = CloudAgents.PgStore.q(u, "SELECT count(*)::text AS n FROM handoff_tokens WHERE " + liveWhere(), [tenantId])?
  val n = match tryParseInt(col(live[0], "n")) {
    case Ok(v) -> v
    case Err(_) -> maxLive
  }
  if n >= maxLive {
    CloudAgents.PgStore.commit(u)?
    return Ok(value = HandoffCapReached(live = n))
  }
  val raw = CloudAgents.Handoff.tokenPrefix + newId().replace("-", "") + newId().replace("-", "")
  val id = newId()
  val params: slice[String] = [id, tenantId, createdBy, hashHandoffToken(raw), label, toString(ttlDays)]
  CloudAgents.PgStore.ex(u, "INSERT INTO handoff_tokens (id, tenant_id, created_by, token_hash, label, expires_at) " + "VALUES (@p0, @p1, @p2, @p3, @p4, now() + @p5::integer * interval '1 day')", params)?
  val rows = CloudAgents.PgStore.q(u, "SELECT " + tokenCols() + " FROM handoff_tokens WHERE id = @p0", [id])?
  CloudAgents.PgStore.commit(u)?
  return Ok(
    value = HandoffCreated(created = CreatedHandoffToken(info = toInfo(rows[0]), token = raw))
  )
}

/// The organisation's tokens, newest first (revoked and expired ones included, so the list shows
/// what was issued). Never a value.
pub func listHandoffTokens(tenantId: in String): Result[slice[HandoffTokenInfo], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, "SELECT " + tokenCols() + " FROM handoff_tokens WHERE tenant_id = @p0 " + "ORDER BY created_at DESC, id LIMIT " + toString(maxListed), [tenantId])?
  CloudAgents.PgStore.commit(u)?
  var acc: slice[HandoffTokenInfo] = []
  for r in rows {
    acc = acc.append(toInfo(r))
  }
  return Ok(value = acc)
}

/// Revoke one of the organisation's tokens; false when it has no such token. Revoking twice is
/// fine (the first revocation time stands).
pub func revokeHandoffToken(tenantId: in String, id: in String): Result[Bool, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val n = CloudAgents.PgStore.ex(u, "UPDATE handoff_tokens SET revoked_at = COALESCE(revoked_at, now()) " + "WHERE tenant_id = @p0 AND id = @p1", [tenantId, id])?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n > 0)
}

/// Resolve a raw token, telling an expired or revoked one from an unknown one. Expiry is judged by
/// the database clock in the same statement that records the use, so an instance's clock never
/// decides it. A token that does not start with `rf_` is `HandoffUnknown` without a query.
pub func resolveHandoffTokenState(raw: in String): Result[HandoffResolution, CloudAgents.Db.DbError] {
  if not raw.startsWith(CloudAgents.Handoff.tokenPrefix) {
    return Ok(value = HandoffUnknown)
  }
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val h = hashHandoffToken(raw)
  val rows = CloudAgents.PgStore.q(u, "UPDATE handoff_tokens SET last_used_at = now() WHERE token_hash = @p0 " + "AND revoked_at IS NULL AND expires_at > now() RETURNING id, tenant_id", [h])?
  if rows.length.toInt() > 0 {
    CloudAgents.PgStore.commit(u)?
    val r = rows[0]
    return Ok(value = HandoffResolved(principal = HandoffPrincipal(tokenId = col(r, "id"), tenantId = col(r, "tenant_id"))))
  }
  val ended = CloudAgents.PgStore.q(u, "SELECT id, CASE WHEN revoked_at IS NULL THEN 'expired' ELSE 'revoked' END AS why " + "FROM handoff_tokens WHERE token_hash = @p0", [h])?
  CloudAgents.PgStore.commit(u)?
  if ended.length.toInt() > 0 {
    if col(ended[0], "why") == "revoked" {
      return Ok(value = HandoffRevoked(tokenId = col(ended[0], "id")))
    }
    return Ok(value = HandoffExpired(tokenId = col(ended[0], "id")))
  }
  return Ok(value = HandoffUnknown)
}
