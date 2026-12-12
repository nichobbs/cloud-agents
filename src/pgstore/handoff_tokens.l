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
import CloudAgents.PgStore.RunModelTokens
import CloudAgents.RunModelTokens
import CloudAgents.Db
import CloudAgents.Crypto
import CloudAgents.Handoff
import CloudAgents.OrgModelSelection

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
  /// Whether the runs of this token's sessions may use the organisation's stored model key through the model proxy
  /// (docs/org-model-credentials.md 2.4). Fixed when the token is minted and never changed: the service role cannot
  /// update the column and a trigger refuses it (migration 0029).
  pub useOrgModelCredentials: Bool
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
  /// Who minted it: the actor label recorded at mint time (`operator`, or the minting user's id).
  pub createdBy: String
}

/// The outcome of minting: the token, or the organisation's live-token cap.
pub union HandoffCreate {
  case HandoffCreated(created: CreatedHandoffToken)
  case HandoffCapReached(live: Int)
}

/// How a presented hand-off token resolved. Distinct cases for a genuine token whose life has
/// ended (expired or revoked) or whose minter has left: refused and recorded, but not a credential-guessing failure.
pub union HandoffResolution {
  case HandoffResolved(principal: HandoffPrincipal)
  case HandoffExpired(tokenId: String)
  case HandoffRevoked(tokenId: String)
  /// A live token whose minter is no longer an active owner or admin of its organisation
  /// (removed, suspended or demoted). Refused, nothing written: it works again if the person is
  /// restored to owner or admin (docs/handoff-token.md "When the minter leaves").
  case HandoffMinterInactive(tokenId: String)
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
    "CASE WHEN expires_at <= now() THEN '1' ELSE '0' END AS expired, " +
    "CASE WHEN use_org_model_credentials THEN '1' ELSE '0' END AS use_org_model"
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
    expired = col(r, "expired") == "1",
    useOrgModelCredentials = col(r, "use_org_model") == "1"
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
  return createHandoffTokenWith(tenantId, createdBy, label, ttlDays, maxLive, false)
}

/// `createHandoffToken` with the opt-in flag: when `useOrgModelCredentials` is true the token's runs may use the
/// organisation's stored model key through the model proxy (docs/org-model-credentials.md 2.4). The flag is written
/// by this INSERT and by nothing else: it is immutable afterwards. The caller has authorised the mint (an owner or
/// admin of the organisation, or the operator), exactly as for a token without the flag.
pub func createHandoffTokenWith(
  tenantId: in String, createdBy: in String, label: in String, ttlDays: in Int, maxLive: in Int, useOrgModelCredentials: in Bool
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
  val params: slice[String] = [id, tenantId, createdBy, hashHandoffToken(raw), label, toString(ttlDays), if useOrgModelCredentials { "true" } else { "false" }]
  CloudAgents.PgStore.ex(u, "INSERT INTO handoff_tokens (id, tenant_id, created_by, token_hash, label, expires_at, use_org_model_credentials) " + "VALUES (@p0, @p1, @p2, @p3, @p4, now() + @p5::integer * interval '1 day', @p6::boolean)", params)?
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
  if n > 0 {
    // Every live run of the token loses model access with it (docs/org-model-credentials.md 2.11.4): its
    // sessions belong to the synthetic user `handoff:<id>`. Revoking again repeats this, so a failure
    // here is retried by the caller revoking once more.
    CloudAgents.PgStore.RunModelTokens.revokeForUser(tenantId, CloudAgents.Handoff.userIdFor(id), CloudAgents.RunModelTokens.reasonHandoffRevoked)?
  }
  return Ok(value = n > 0)
}

/// How often a token's `last_used_at` is refreshed at most: a use inside this window of the last
/// recorded one writes nothing.
pub val lastUsedWindowSeconds: Int = 60

/// Resolve a raw token, telling an expired, revoked or orphaned one from an unknown one. A token that
/// does not start with `rf_` is `HandoffUnknown` without a query.
///
/// One read decides, on the database clock, in this order: revoked, expired, then "the minter is
/// no longer an active owner or admin of the token's organisation" (a token the operator minted,
/// `created_by = 'operator'`, has no minter to check). Only a live token whose minter still holds
/// the role is `HandoffResolved`. The read is a plain SELECT: it takes no row lock and writes nothing.
/// `last_used_at` is then advanced by a second, guarded UPDATE (`... AND (last_used_at IS NULL OR
/// last_used_at < now() - 1 minute)`) in the same transaction, so a burst of polling writes the row
/// at most once a minute (re-checked under the row lock, so concurrent requests do not each write)
/// and a request that cannot be admitted writes nothing.
pub func resolveHandoffTokenState(raw: in String): Result[HandoffResolution, CloudAgents.Db.DbError] {
  if not raw.startsWith(CloudAgents.Handoff.tokenPrefix) {
    return Ok(value = HandoffUnknown)
  }
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val h = hashHandoffToken(raw)
  val rows = CloudAgents.PgStore.q(u, resolveSql(), [h, CloudAgents.Handoff.operatorMinter])?
  if rows.length.toInt() == 0 {
    CloudAgents.PgStore.commit(u)?
    return Ok(value = HandoffUnknown)
  }
  val r = rows[0]
  val id = col(r, "id")
  val state = col(r, "state")
  if state == "live" {
    CloudAgents.PgStore.ex(u, "UPDATE handoff_tokens SET last_used_at = now() WHERE id = @p0 " + "AND (last_used_at IS NULL OR last_used_at < now() - @p1::integer * interval '1 second')", [id, toString(lastUsedWindowSeconds)])?
    CloudAgents.PgStore.commit(u)?
    return Ok(value = HandoffResolved(principal = HandoffPrincipal(tokenId = id, tenantId = col(r, "tenant_id"), createdBy = col(r, "created_by"))))
  }
  CloudAgents.PgStore.commit(u)?
  if state == "revoked" {
    return Ok(value = HandoffRevoked(tokenId = id))
  }
  if state == "expired" {
    return Ok(value = HandoffExpired(tokenId = id))
  }
  return Ok(value = HandoffMinterInactive(tokenId = id))
}

/// The statement behind `resolveHandoffTokenState`: `@p0` the token hash, `@p1` the `created_by`
/// label of a token the operator minted. `state` is `revoked`, `expired`, `minter_inactive` or `live`.
func resolveSql(): String {
  return stateSelect() + "WHERE t.token_hash = @p0"
}

/// The select shared by `resolveSql` and `stateById`: the row's id, tenant, minter and its state. Ends with a
/// space so a WHERE clause can follow.
func stateSelect(): String {
  return "SELECT t.id AS id, t.tenant_id AS tenant_id, t.created_by AS created_by, " + "CASE WHEN t.revoked_at IS NOT NULL THEN 'revoked' " +
    "WHEN t.expires_at <= now() THEN 'expired' " +
    "WHEN t.created_by <> @p1 AND NOT EXISTS (SELECT 1 FROM memberships m WHERE m.tenant_id = t.tenant_id " +
    "AND m.user_id = t.created_by AND NOT m.suspended AND m.role IN ('owner', 'admin')) THEN 'minter_inactive' " +
    "ELSE 'live' END AS state FROM handoff_tokens t "
}

/// The state of the hand-off token `tokenId` of `tenantId` by its id (not its secret), for the model proxy's
/// per-request check that the token a run belongs to still stands (docs/org-model-credentials.md 2.11.5 step 5):
/// `live`, `revoked`, `expired`, `minter_inactive` (the same rules, on the same clock, as `resolveHandoffTokenState`)
/// or `unknown` for no such token in that tenant. A plain SELECT: it writes nothing, not even `last_used_at`.
pub func stateById(tenantId: in String, tokenId: in String): Result[String, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, stateSelect() + "WHERE t.id = @p0 AND t.tenant_id = @p2", [tokenId, CloudAgents.Handoff.operatorMinter, tenantId])?
  CloudAgents.PgStore.commit(u)?
  if rows.length.toInt() == 0 {
    return Ok(value = "unknown")
  }
  return Ok(value = col(rows[0], "state"))
}

/// What the start path and admission need to decide whether a hand-off token's run uses the organisation's model key
/// (`CloudAgents.OrgModelSelection.optIn`): whether the token `tokenId` of `tenantId` exists, its immutable opt-in flag,
/// and its state (`live`, `revoked`, `expired` or `minter_inactive`, the same rules and clock as `stateById`). One
/// plain SELECT in the token's own tenant: it writes nothing and returns no secret.
pub func optInRow(tenantId: in String, tokenId: in String): Result[CloudAgents.OrgModelSelection.TokenOptInRow, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(
    u,
    "SELECT CASE WHEN t.use_org_model_credentials THEN '1' ELSE '0' END AS flag, " +
      "CASE WHEN t.revoked_at IS NOT NULL THEN 'revoked' " +
      "WHEN t.expires_at <= now() THEN 'expired' " +
      "WHEN t.created_by <> @p1 AND NOT EXISTS (SELECT 1 FROM memberships m WHERE m.tenant_id = t.tenant_id " +
      "AND m.user_id = t.created_by AND NOT m.suspended AND m.role IN ('owner', 'admin')) THEN 'minter_inactive' " +
      "ELSE 'live' END AS state FROM handoff_tokens t WHERE t.id = @p0 AND t.tenant_id = @p2",
    [tokenId, CloudAgents.Handoff.operatorMinter, tenantId]
  )?
  CloudAgents.PgStore.commit(u)?
  if rows.length.toInt() == 0 {
    return Ok(value = CloudAgents.OrgModelSelection.noTokenRow())
  }
  return Ok(
    value = CloudAgents.OrgModelSelection.TokenOptInRow(
      found = true, flag = col(rows[0], "flag") == "1", state = col(rows[0], "state")
    )
  )
}
