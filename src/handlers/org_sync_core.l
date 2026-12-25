//! The half of organisation-membership sync that sign-in needs: reading a token's GitHub memberships and
//! reconciling them. A leaf of `CloudAgents.OrgSync` (which re-exports it) so `CloudAgents.OAuth` can call it
//! while `OrgSync` calls `OAuth` for vaulted tokens (B0020).
@runtime_checked
package CloudAgents.OrgSync.Core

import Std.Core
import Std.Json
import CloudAgents.Audit
import CloudAgents.SecurityEvents
import CloudAgents.GitHubApi
import CloudAgents.PgStore.Orgs
import CloudAgents.Db

/// GitHub pages of 100 memberships; a user in more organisations than this
/// is reconciled against the first 1000.
val maxPages = 10

val kindObject = 1

val kindArray = 2

val kindString = 3

val kindNumber = 4

pub func apiBase(): String {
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
    val body = CloudAgents.GitHubApi.httpGetWithBearer(apiBase() + "/user/memberships/orgs?state=active&per_page=100&page=" + toString(page), token, CloudAgents.GitHubApi.userAgent())?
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

/// Record a reconciliation that changed anything. The row has no tenant (one sync
/// can touch several organisations), so only the operator reads it; an
/// organisation's own view shows the change through its members list.
pub func recordSync(userId: in String, o: in CloudAgents.PgStore.Orgs.SyncOutcome): Unit {
  if o.added + o.updated + o.removed > 0 {
    CloudAgents.SecurityEvents.record(
      "", userId, CloudAgents.Audit.ActOrgMembershipSync,
      "added:" + toString(o.added) + " updated:" + toString(o.updated) + " removed:" + toString(o.removed),
      CloudAgents.Audit.OutSuccess, CloudAgents.Audit.RsNone
    )
  }
  return ()
}
