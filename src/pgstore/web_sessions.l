//! CloudAgents.PgStore.WebSessions — storage for browser sessions
//! (docs/browser-sessions.md).
//!
//! `web_sessions` is a GLOBAL table (a session is looked up before any tenant is
//! known), so every function here runs in an unscoped unit and takes only values the
//! caller has already authenticated: a session HASH (never the id), or a user id the
//! handler took from the authenticated request. Nothing here takes a tenant.
//!
//! What is stored: the SHA-256 of the session id, a random public handle, the user,
//! the SHA-256 of the CSRF token, and the user's GitHub token ENCRYPTED with the
//! credential vault's key and format. The session id, the CSRF token and the GitHub
//! token are never stored in the clear and never logged.
//!
//! Times are read back as milliseconds relative to the database's clock (until
//! expiry, since last use, since GitHub last confirmed the token), so no instance's
//! clock enters a decision.
@runtime_checked
package CloudAgents.PgStore.WebSessions

import Std.Core
import Db
import CloudAgents.Crypto
import CloudAgents.Db
import CloudAgents.Pg
import CloudAgents.PgStore
import CloudAgents.WebSession

/// A session as stored, without the GitHub token.
pub record StoredSession {
  pub tokenHash: String
  pub publicId: String
  pub userId: String
  pub login: String
  /// Milliseconds until the absolute expiry (0 when already past).
  pub msUntilExpiry: Long
  pub msSinceUsed: Long
  pub msSinceValidated: Long
  pub revoked: Bool
  pub revokedReason: String
}

/// One row of a user's own session list.
pub record ListedSession {
  pub publicId: String
  pub createdAtMs: String
  pub lastUsedAtMs: String
  pub expiresAtMs: String
  pub userAgent: String
  pub source: String
  pub tokenHash: String
}

func col(r: in DbRow, name: in String): String {
  return CloudAgents.PgStore.col(r, name)
}

func parseLong(s: in String): Long {
  var n = 0.toLong()
  var i = 0
  while i < s.length.toInt() and i < 18 {
    val c = s.codeUnitAt(i)
    if c >= 48 and c <= 57 {
      n = n * 10.toLong() + (c - 48).toLong()
    }
    i = i + 1
  }
  return n
}

func unscoped(stmtText: in String, params: in slice[String]): Result[slice[DbRow], CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val rows = CloudAgents.PgStore.q(u, stmtText, params)?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = rows)
}

func unscopedExec(stmtText: in String, params: in slice[String]): Result[Int, CloudAgents.Db.DbError] {
  val u = CloudAgents.PgStore.openUnscoped()?
  defer {
    CloudAgents.PgStore.release(u)
  }
  val n = CloudAgents.PgStore.ex(u, stmtText, params)?
  CloudAgents.PgStore.commit(u)?
  return Ok(value = n)
}

/// Delete sessions that ended (revoked, or past their absolute expiry) more than
/// `keepEndedDays` ago. Best-effort housekeeping on every create: a failure is
/// logged and never fails the sign-in.
pub func sweepEnded(): Unit {
  match unscopedExec(
    "DELETE FROM web_sessions WHERE (revoked_at IS NOT NULL AND revoked_at < now() - make_interval(days => @p0::int)) " + "OR expires_at < now() - make_interval(days => @p0::int)",
    [toString(CloudAgents.WebSession.keepEndedDays)]
  ) {
    case Ok(_) -> ()
    case Err(e) -> println("NOTE: could not sweep ended browser sessions: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

/// Store a new session. `githubToken` is encrypted here; a deployment with no
/// working encryption key cannot hold sessions and says so (the sign-in fails
/// closed rather than keeping the token in the clear).
pub func create(
  tokenHash: in String,
  publicId: in String,
  userId: in String,
  login: in String,
  githubToken: in String,
  absoluteMs: in Long,
  source: in String,
  userAgent: in String,
): Result[Unit, CloudAgents.Db.DbError] {
  val blob = match CloudAgents.Crypto.encrypt(githubToken) {
    case Ok(b) -> b
    case Err(e) -> return Err(error = CloudAgents.Db.ValidationFailed(message = "cannot store the session's GitHub token: " + CloudAgents.Crypto.cryptoErrorMessage(e)))
  }
  sweepEnded()
  unscopedExec(
    "INSERT INTO web_sessions (token_hash, public_id, user_id, login, github_token_encrypted, expires_at, created_source, created_user_agent) " + "VALUES (@p0, @p1, @p2, @p3, @p4, now() + @p5::bigint * interval '1 millisecond', @p6, @p7)",
    [tokenHash, publicId, userId, login, blob, toString(absoluteMs), source, userAgent]
  )?
  enforceCap(userId, maxLiveSessionsPerUser)?
  return Ok(value = ())
}

/// The most live sessions one user may hold: the oldest beyond this are revoked when a
/// new one is created (reason `session_cap`). Sign-in revokes nothing else.
pub val maxLiveSessionsPerUser: Int = 20

/// Keep only the newest `cap` live sessions of a user, revoking the rest (reason
/// `session_cap`). How many were revoked.
pub func enforceCap(userId: in String, cap: in Int): Result[Int, CloudAgents.Db.DbError] {
  return unscopedExec(
    "UPDATE web_sessions SET revoked_at = now(), revoked_reason = 'session_cap' WHERE user_id = @p0 AND revoked_at IS NULL AND token_hash IN (SELECT token_hash FROM web_sessions WHERE user_id = @p0 AND revoked_at IS NULL ORDER BY created_at DESC, token_hash OFFSET @p1::int)",
    [userId, toString(cap)]
  )
}


/// The session with this hash, or None.
pub func lookup(tokenHash: in String): Result[Option[StoredSession], CloudAgents.Db.DbError] {
  val rows = unscoped(
    "SELECT token_hash, public_id, user_id, login, (revoked_at IS NOT NULL)::text AS revoked, revoked_reason, " + "GREATEST((extract(epoch FROM expires_at - now()) * 1000)::bigint, 0)::text AS until_expiry, " + "GREATEST((extract(epoch FROM now() - last_used_at) * 1000)::bigint, 0)::text AS since_used, " + "GREATEST((extract(epoch FROM now() - github_validated_at) * 1000)::bigint, 0)::text AS since_validated " + "FROM web_sessions WHERE token_hash = @p0",
    [tokenHash]
  )?
  if rows.length == 0 {
    return Ok(value = None)
  }
  val r = rows[0]
  return Ok(
    value = Some(
      value = StoredSession(
        tokenHash = col(r, "token_hash"),
        publicId = col(r, "public_id"),
        userId = col(r, "user_id"),
        login = col(r, "login"),
        msUntilExpiry = parseLong(col(r, "until_expiry")),
        msSinceUsed = parseLong(col(r, "since_used")),
        msSinceValidated = parseLong(col(r, "since_validated")),
        revoked = col(r, "revoked") == "true",
        revokedReason = col(r, "revoked_reason")
      )
    )
  )
}

/// The session's GitHub token, decrypted: None when there is no such session,
/// an error when the stored blob cannot be decrypted (a rotated key: the session
/// is unusable and the caller ends it).
pub func githubToken(tokenHash: in String): Result[Option[String], CloudAgents.Db.DbError] {
  val rows = unscoped("SELECT github_token_encrypted FROM web_sessions WHERE token_hash = @p0 AND revoked_at IS NULL", [tokenHash])?
  if rows.length == 0 {
    return Ok(value = None)
  }
  return match CloudAgents.Crypto.decrypt(col(rows[0], "github_token_encrypted")) {
    case Ok(t) -> Ok(value = Some(value = t))
    case Err(e) -> Err(error = CloudAgents.Db.ValidationFailed(message = "cannot read the session's GitHub token: " + CloudAgents.Crypto.cryptoErrorMessage(e)))
  }
}

/// Replace the session's GitHub token (after a refresh) and mark it just validated.
pub func replaceGitHubToken(tokenHash: in String, githubToken: in String): Result[Unit, CloudAgents.Db.DbError] {
  val blob = match CloudAgents.Crypto.encrypt(githubToken) {
    case Ok(b) -> b
    case Err(e) -> return Err(error = CloudAgents.Db.ValidationFailed(message = "cannot store the session's GitHub token: " + CloudAgents.Crypto.cryptoErrorMessage(e)))
  }
  unscopedExec("UPDATE web_sessions SET github_token_encrypted = @p1, github_validated_at = now() WHERE token_hash = @p0 AND revoked_at IS NULL", [tokenHash, blob])?
  return Ok(value = ())
}

/// GitHub just confirmed the session's token.
pub func markValidated(tokenHash: in String): Result[Unit, CloudAgents.Db.DbError] {
  unscopedExec("UPDATE web_sessions SET github_validated_at = now() WHERE token_hash = @p0 AND revoked_at IS NULL", [tokenHash])?
  return Ok(value = ())
}

/// Move the idle clock forward.
pub func touch(tokenHash: in String): Result[Unit, CloudAgents.Db.DbError] {
  unscopedExec("UPDATE web_sessions SET last_used_at = now() WHERE token_hash = @p0 AND revoked_at IS NULL", [tokenHash])?
  return Ok(value = ())
}

/// End one session. True when it was live (not already revoked): the reason is kept
/// from the FIRST revocation.
pub func revoke(tokenHash: in String, reason: in String): Result[Bool, CloudAgents.Db.DbError] {
  val n = unscopedExec("UPDATE web_sessions SET revoked_at = now(), revoked_reason = @p1 WHERE token_hash = @p0 AND revoked_at IS NULL", [tokenHash, reason])?
  return Ok(value = n > 0)
}

/// End one of `userId`'s OWN sessions by its public handle. False for a handle that
/// does not exist, is already ended, or belongs to someone else (the caller answers
/// 404 for all three, so a handle never confirms another user's session).
pub func revokeByPublicId(userId: in String, publicId: in String, reason: in String): Result[Bool, CloudAgents.Db.DbError] {
  val n = unscopedExec("UPDATE web_sessions SET revoked_at = now(), revoked_reason = @p2 WHERE public_id = @p1 AND user_id = @p0 AND revoked_at IS NULL", [userId, publicId, reason])?
  return Ok(value = n > 0)
}

/// End every live session of a user; how many were live.
pub func revokeAllForUser(userId: in String, reason: in String): Result[Int, CloudAgents.Db.DbError] {
  return unscopedExec("UPDATE web_sessions SET revoked_at = now(), revoked_reason = @p1 WHERE user_id = @p0 AND revoked_at IS NULL", [userId, reason])
}

/// A user's live (not revoked, not expired) sessions, newest first.
pub func listForUser(userId: in String): Result[slice[ListedSession], CloudAgents.Db.DbError] {
  val rows = unscoped(
    "SELECT token_hash, public_id, " + CloudAgents.Pg.msOut("created_at") + " AS created_at, " + CloudAgents.Pg.msOut("last_used_at") + " AS last_used_at, " + CloudAgents.Pg.msOut("expires_at") + " AS expires_at, created_user_agent, created_source " + "FROM web_sessions WHERE user_id = @p0 AND revoked_at IS NULL AND expires_at > now() ORDER BY created_at DESC",
    [userId]
  )?
  var acc: slice[ListedSession] = []
  for r in rows {
    acc = acc.append(
      ListedSession(
        publicId = col(r, "public_id"),
        createdAtMs = col(r, "created_at"),
        lastUsedAtMs = col(r, "last_used_at"),
        expiresAtMs = col(r, "expires_at"),
        userAgent = col(r, "created_user_agent"),
        source = col(r, "created_source"),
        tokenHash = col(r, "token_hash")
      )
    )
  }
  return Ok(value = acc)
}

/// Whether the session is still live for an OPEN STREAM: not revoked and not past
/// its absolute expiry (the idle clock is ignored while a stream is the activity).
/// An unreadable state is "not live": a stream whose session cannot be confirmed ends.
pub func isLiveForStream(tokenHash: in String): Bool {
  return match unscoped("SELECT 1 AS live FROM web_sessions WHERE token_hash = @p0 AND revoked_at IS NULL AND expires_at > now()", [tokenHash]) {
    case Ok(rows) -> rows.length > 0
    case Err(e) -> {
      println("ERROR: browser session state unreadable, ending the stream: " + CloudAgents.Db.dbErrorMessage(e))
      false
    }
  }
}
