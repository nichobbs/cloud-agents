//! GitHub-synced organisations (docs/phase11-postgres-tenancy.md §6.2):
//! connecting a GitHub organisation, reconciling a user's memberships at
//! sign-in, and the operator-polled hourly re-check
//! (`POST /api/maintenance/membership-sync`).
//!
//! GitHub is the authority for `github`-sourced memberships. A failure to
//! reach GitHub keeps the existing rows (and never touches the personal
//! organisation); a token GitHub rejects suspends them until the user signs
//! in again, which bounds a removed member's access by the sync interval.
package CloudAgents.OrgSync

import Std.Core
import Std.Json
import Web
import CloudAgents.Audit
import CloudAgents.Auth
import CloudAgents.SecurityEvents
import CloudAgents.GitHubApi
import CloudAgents.OAuth
import CloudAgents.Orgs
import CloudAgents.PgStore.Orgs
import CloudAgents.Db
import CloudAgents.Streaming
import CloudAgents.KeyCache

@generate(Json)
pub record ConnectGitHubOrgRequest {
  pub githubOrg: String
}

/// At most this many users are re-checked per sweep.
val usersPerSweep = 50

/// A sweep stops claiming new users after this long, so it ends well inside
/// the maintenance poller's call timeout.
val sweepBudgetMillis = 240000

/// Each user is claimed on its own, just before it is checked, with a lease
/// longer than one user's worst case (a token refresh, ten membership pages
/// and a `/user` check, each up to the GitHub client's timeout). So no claim
/// can lapse while its user is still being checked, however long the sweep.
val syncLeaseSeconds = 900

/// GitHub pages of 100 memberships; a user in more organisations than this
/// is reconciled against the first 1000.
val maxPages = 10

val kindObject = 1

val kindArray = 2

val kindString = 3

val kindNumber = 4

func apiBase(): String {
  return "https://api.github.com"
}

func stringProp(el: in JsonElement, name: in String): String {
  return match Std.Json.tryGetProperty(el, name) {
    case Some(v) -> if Std.Json.valueKind(v) == kindString { Std.Json.getString(v) } else { "" }
    case _ -> ""
  }
}

func numberProp(el: in JsonElement, name: in String): String {
  return match Std.Json.tryGetProperty(el, name) {
    case Some(v) -> if Std.Json.valueKind(v) == kindNumber { Std.Json.getRawText(v) } else { "" }
    case _ -> ""
  }
}

/// One membership object (`GET /user/memberships/orgs[/{org}]`), or None
/// when it is not an active membership with an organisation id and login.
func membershipOf(el: in JsonElement): Option[CloudAgents.PgStore.Orgs.GitHubOrgMembership] {
  if Std.Json.valueKind(el) != kindObject or stringProp(el, "state") != "active" {
    return None
  }
  return match Std.Json.tryGetProperty(el, "organization") {
    case Some(org) -> {
      val id = numberProp(org, "id")
      val login = stringProp(org, "login")
      if id.length == 0 or login.length == 0 {
        None
      } else {
        Some(
          value = CloudAgents.PgStore.Orgs.GitHubOrgMembership(orgId = id, orgLogin = login, role = stringProp(el, "role"))
        )
      }
    }
    case _ -> None
  }
}

/// Parse one page of `GET /user/memberships/orgs`: the active memberships,
/// and how many entries the page held (to know whether another page exists).
pub record MembershipPage {
  pub items: slice[CloudAgents.PgStore.Orgs.GitHubOrgMembership]
  pub count: Int
}

pub func parseMembershipPage(body: in String): Result[MembershipPage, String] {
  val doc = match Std.Json.tryParseJson(body) {
    case Ok(d) -> d
    case Err(_) -> return Err(error = "unexpected GitHub memberships response")
  }
  defer {
    Std.Json.disposeJson(doc)
  }
  return try {
    val root = Std.Json.rootElement(doc)
    if Std.Json.valueKind(root) != kindArray {
      Err(error = "unexpected GitHub memberships response")
    } else {
      var acc: slice[CloudAgents.PgStore.Orgs.GitHubOrgMembership] = []
      var count = 0
      var cur = Std.Json.enumerateArray(root)
      while Std.Json.arrayMoveNext(cur) {
        count = count + 1
        match membershipOf(Std.Json.arrayCurrent(cur)) {
          case Some(m) -> {
            acc = acc.append(m)
          }
          case None -> ()
        }
      }
      Ok(value = MembershipPage(items = acc, count = count))
    }
  } catch Bug as b {
    Err(error = "unreadable GitHub memberships response")
  }
}

/// Parse `GET /user/memberships/orgs/{org}`.
pub func parseSingleMembership(body: in String): Option[CloudAgents.PgStore.Orgs.GitHubOrgMembership] {
  val doc = match Std.Json.tryParseJson(body) { case Ok(d) -> d; case Err(_) -> return None }
  defer {
    Std.Json.disposeJson(doc)
  }
  return try {
    membershipOf(Std.Json.rootElement(doc))
  } catch Bug as b {
    None
  }
}

/// Every active GitHub organisation membership of the token's user.
/// A user's memberships as fetched. `complete` is false when the user is in
/// more organisations than `maxPages` pages hold: memberships missing from a
/// partial list must not be read as removed.
pub record FetchedMemberships {
  pub items: slice[CloudAgents.PgStore.Orgs.GitHubOrgMembership]
  pub complete: Bool
}

pub func fetchMemberships(token: in String): Result[FetchedMemberships, String] {
  var acc: slice[CloudAgents.PgStore.Orgs.GitHubOrgMembership] = []
  var page = 1
  while page <= maxPages {
    val body = CloudAgents.GitHubApi.httpGetWithBearer(apiBase() + "/user/memberships/orgs?state=active&per_page=100&page=" + toString(page), token, CloudAgents.OAuth.userAgent())?
    val parsed = parseMembershipPage(body)?
    for m in parsed.items {
      acc = acc.append(m)
    }
    if parsed.count < 100 {
      return Ok(value = FetchedMemberships(items = acc, complete = true))
    }
    page = page + 1
  }
  return Ok(value = FetchedMemberships(items = acc, complete = false))
}

/// Whether a failed GitHub call's status says the token itself was refused:
/// 401 always does. A 403 or 404 can also mean a rate limit or a missing
/// `read:org` scope, so `isTokenRefused` checks those against `/user`.
pub func isUnauthorized(errorText: in String): Bool {
  return CloudAgents.GitHubApi.httpStatusOf(errorText) == 401
}

pub func isForbiddenOrMissing(errorText: in String): Bool {
  val status = CloudAgents.GitHubApi.httpStatusOf(errorText)
  return status == 403 or status == 404
}

/// Whether the memberships call failed because the token is unusable for it
/// (revoked, expired, or without `read:org`), as opposed to GitHub being
/// unavailable or rate-limiting. For a 403 or 404 the token is checked
/// against `GET /user`: if that works, the token is valid but lacks the
/// scope; if it fails too (a rate limit applies to both), nothing is decided.
func isTokenRefused(token: in String, errorText: in String): Bool {
  if isUnauthorized(errorText) {
    return true
  }
  if not isForbiddenOrMissing(errorText) {
    return false
  }
  return match CloudAgents.GitHubApi.httpGetWithBearer(apiBase() + "/user", token, CloudAgents.OAuth.userAgent()) {
    case Ok(_) -> true
    case Err(_) -> false
  }
}

/// Reconcile at sign-in with the token just issued (spec §6.2). Best-effort:
/// a failure is logged and never fails the sign-in.
pub func syncAtSignIn(userId: in String, token: in String): Unit {
  match fetchMemberships(token) {
    case Ok(f) -> match CloudAgents.PgStore.Orgs.reconcileGitHubMemberships(userId, f.items, f.complete) {
      case Ok(o) -> recordSync(userId, o)
      case Err(e) -> println(
        "NOTE: could not reconcile GitHub organisations for " + userId + ": " +
          CloudAgents.Db.dbErrorMessage(e)
      )
    }
    case Err(e) -> println("NOTE: could not read GitHub organisation memberships for " + userId + ": " + e)
  }
}

/// `POST /api/orgs/github`: connect a GitHub organisation. Only an admin of
/// that organisation (checked with the caller's own vaulted token) may.
pub func connectGitHubOrgHandler(req: in ConnectGitHubOrgRequest): Result[String, Web.ApiError] {
  val userId = CloudAgents.Auth.currentUserId()
  val orgLogin = req.githubOrg.trim()
  if not CloudAgents.PgStore.Orgs.isValidGitHubLogin(orgLogin) {
    return Err(Web.badRequest("githubOrg is not a valid GitHub organisation login"))
  }
  val token = CloudAgents.OAuth.ensureFreshGitHubToken(userId)?
  val body = match CloudAgents.GitHubApi.httpGetWithBearer(apiBase() + "/user/memberships/orgs/" + orgLogin, token, CloudAgents.OAuth.userAgent()) {
    case Ok(b) -> b
    case Err(e) -> {
      if isUnauthorized(e) or isForbiddenOrMissing(e) {
        return Err(
          Web.forbidden(
            "GitHub did not confirm your membership of " + orgLogin +
              "; check the name, and sign in again if your token lacks the read:org scope"
          )
        )
      }
      println("WARNING: GitHub membership check for " + orgLogin + " failed: " + e)
      return Err(Web.internalError("could not check the organisation with GitHub"))
    }
  }
  val m = match parseSingleMembership(body) {
    case Some(v) -> v
    case None -> return Err(Web.forbidden("you are not an active member of the GitHub organisation " + orgLogin))
  }
  if m.role != "admin" {
    CloudAgents.SecurityEvents.recordRequestDenied(
      CloudAgents.Audit.ActOrgGitHubConnect, "github:" + orgLogin, CloudAgents.Audit.RsNotAllowed
    )
    return Err(Web.forbidden("only an admin of the GitHub organisation " + orgLogin + " can connect it"))
  }
  return match CloudAgents.PgStore.Orgs.connectGitHubOrg(userId, m.orgId, m.orgLogin) {
    case Ok(o) -> {
      CloudAgents.SecurityEvents.recordOrgOk(o.id, CloudAgents.Audit.ActOrgGitHubConnect, "org:" + o.id + " github:" + orgLogin)
      Ok(value = "{\"org\":" + CloudAgents.Orgs.orgJson(o) + "}")
    }
    case Err(f) -> {
      if CloudAgents.SecurityEvents.isPermissionRefusal(f) {
        CloudAgents.SecurityEvents.recordRequestDenied(
          CloudAgents.Audit.ActOrgGitHubConnect, "github:" + orgLogin, CloudAgents.SecurityEvents.reasonOfOrgFailure(f)
        )
      }
      Err(CloudAgents.Orgs.apiErrorOf(f))
    }
  }
}

/// What happened to one claimed user.
pub enum SyncResult {
  case UserSynced
  case UserSuspended
  case UserSyncFailed
}

/// Re-check one claimed user against GitHub with their vaulted token.
pub func syncUser(userId: in String): SyncResult {
  val token = match CloudAgents.OAuth.ensureFreshGitHubToken(userId) {
    case Ok(t) -> t
    case Err(e) -> {
      // No vaulted token, or a refresh token GitHub no longer honours: the
      // user must sign in again.
      if e.status == 401 or e.status == 404 {
        return suspend(userId)
      }
      return UserSyncFailed
    }
  }
  match fetchMemberships(token) {
    case Ok(f) -> match CloudAgents.PgStore.Orgs.reconcileGitHubMemberships(userId, f.items, f.complete) {
      case Ok(o) -> {
        recordSync(userId, o)
        return UserSynced
      }
      case Err(e) -> {
        println("WARNING: membership sync for " + userId + ": " + CloudAgents.Db.dbErrorMessage(e))
        return UserSyncFailed
      }
    }
    case Err(e) -> {
      if isTokenRefused(token, e) {
        return suspend(userId)
      }
      // GitHub unreachable or rate-limiting: keep the rows; the lease lapses
      // and a later sweep retries.
      println("WARNING: membership sync for " + userId + " could not reach GitHub: " + e)
      return UserSyncFailed
    }
  }
}

/// Record a reconciliation that changed anything. The row has no tenant (one sync
/// can touch several organisations), so only the operator reads it; an
/// organisation's own view shows the change through its members list.
func recordSync(userId: in String, o: in CloudAgents.PgStore.Orgs.SyncOutcome): Unit {
  if o.added + o.updated + o.removed > 0 {
    CloudAgents.SecurityEvents.record(
      "", userId, CloudAgents.Audit.ActOrgMembershipSync,
      "added:" + toString(o.added) + " updated:" + toString(o.updated) + " removed:" + toString(o.removed),
      CloudAgents.Audit.OutSuccess, CloudAgents.Audit.RsNone
    )
  }
  return ()
}

func suspend(userId: in String): SyncResult {
  return match CloudAgents.PgStore.Orgs.suspendGitHubMemberships(userId) {
    case Ok(n) -> {
      if n > 0 {
        CloudAgents.SecurityEvents.record(
          "", userId, CloudAgents.Audit.ActOrgMembershipSync, "suspended:" + toString(n), CloudAgents.Audit.OutSuccess,
          CloudAgents.Audit.RsNone
        )
      }
      UserSuspended
    }
    case Err(e) -> {
      println("WARNING: suspending GitHub memberships of " + userId + ": " + CloudAgents.Db.dbErrorMessage(e))
      UserSyncFailed
    }
  }
}

/// Whether a sweep claims another user: the last claim found one (`more`),
/// fewer than `usersPerSweep` have been claimed, and the time budget is not
/// spent. A user whose check fails keeps its lease, so it is not claimed
/// again in the same sweep; it is retried once the lease lapses.
pub func sweepContinues(more: in Bool, claimed: in Int, nowMs: in Long, deadlineMs: in Long): Bool {
  return more and claimed < usersPerSweep and nowMs < deadlineMs
}

/// `POST /api/maintenance/membership-sync` (operator only): re-check the
/// users whose GitHub memberships are over an hour old.
pub func membershipSyncHandler(): Result[String, Web.ApiError] {
  if CloudAgents.Auth.currentUserId() != CloudAgents.Auth.operatorUserId() {
    return Err(Web.unauthorized("the membership sync may only be triggered by the operator identity"))
  }
  val deadline = CloudAgents.KeyCache.nowMillis() + sweepBudgetMillis.toLong()
  var synced = 0
  var suspended = 0
  var failed = 0
  var claimed = 0
  var more = true
  while sweepContinues(more, claimed, CloudAgents.KeyCache.nowMillis(), deadline) {
    val users = match CloudAgents.PgStore.Orgs.claimMembershipSync(1, syncLeaseSeconds) {
      case Ok(v) -> v
      case Err(e) -> return Err(Web.internalError("failed to claim a user for membership sync: " + CloudAgents.Db.dbErrorMessage(e)))
    }
    if users.length == 0 {
      more = false
    } else {
      claimed = claimed + 1
      match syncUser(users[0]) {
        case UserSynced -> {
          synced = synced + 1
        }
        case UserSuspended -> {
          suspended = suspended + 1
        }
        case UserSyncFailed -> {
          failed = failed + 1
        }
      }
    }
  }
  return Ok(
    value = "{\"synced\":" + toString(synced) + ",\"suspended\":" + toString(suspended) + ",\"failed\":" +
      toString(failed) +
      "}"
  )
}
