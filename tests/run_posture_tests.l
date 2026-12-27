//! The `run` object of a provenance ingest (testamur#375): the oversight and network
//! claims never overstate supervision, the object has testamur's exact field set, and
//! (live Postgres) a run's facts are read back from its own rows only.
@test_module
package CloudAgents.RunPostureTests

import Std.Core
import Std.Collections
import Std.Environment
import Std.Testing
import Std.Uuid
import CloudAgents.Db
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.PgStore
import CloudAgents.PgStore.CredentialGrants
import CloudAgents.PgStore.RunPostures
import CloudAgents.PgStore.Tenancy
import CloudAgents.RunnerCredentials
import CloudAgents.RunPosture
import CloudAgents.Scope
import Testamur.CheckpointFormat.Canon

func envsOf(a: in String, b: in String): slice[String] {
  val e: slice[String] = [a, b]
  return e
}

test "oversight mode: bypass-flag harnesses, and claude is prompted only when nothing bypasses" {
  val both = envsOf("CLOUD_AGENTS_CALLBACK_TOKEN=t", "CLOUD_AGENTS_DELEGATE_ALLOW=none:")
  for h in ["codex", "gemini", "antigravity"] {
    assertEqual(oversightMode(h, both), "bypassed", h)
  }
  assertEqual(oversightMode("claude", both), "prompted", "token and no delegation")
  assertEqual(oversightMode("", both), "prompted", "default harness is claude")
  assertEqual(oversightMode("claude", envsOf("CLOUD_AGENTS_CALLBACK_TOKEN=t", "X=1")), "unknown", "delegation unlimited")
  assertEqual(oversightMode("claude", envsOf("CLOUD_AGENTS_CALLBACK_TOKEN=t", "CLOUD_AGENTS_DELEGATE_ALLOW=codex:*")), "unknown", "delegation limited, not off")
  assertEqual(oversightMode("claude", envsOf("CLOUD_AGENTS_CALLBACK_TOKEN=", "CLOUD_AGENTS_DELEGATE_ALLOW=none:")), "unknown", "empty token")
  assertEqual(oversightMode("claude", envsOf("X=1", "CLOUD_AGENTS_DELEGATE_ALLOW=none:")), "unknown", "no prompt tool")
  assertEqual(oversightMode("claude", envsOf("CLOUD_AGENTS_OBSERVER=1", "CLOUD_AGENTS_CALLBACK_TOKEN=t")), "unknown", "observer")
  assertEqual(oversightMode("opencode", both), "unknown", "a harness with no rule")
  val script: slice[String] = ["CLOUD_AGENTS_CALLBACK_TOKEN=t", "CLOUD_AGENTS_DELEGATE_ALLOW=none:", "CLOUD_AGENTS_SETUP_SCRIPT_B64=eA=="]
  assertEqual(oversightMode("claude", script), "unknown", "a setup script runs unprompted")
  val trusted: slice[String] = ["CLOUD_AGENTS_CALLBACK_TOKEN=t", "CLOUD_AGENTS_DELEGATE_ALLOW=none:", "CLOUD_AGENTS_TRUST_REPO_MCP=1"]
  assertEqual(oversightMode("claude", trusted), "unknown", "so do trusted repository MCP servers")
  val mcp: slice[String] = ["CLOUD_AGENTS_CALLBACK_TOKEN=t", "CLOUD_AGENTS_DELEGATE_ALLOW=none:", "CLOUD_AGENTS_MCP_SERVERS_B64=eA=="]
  assertEqual(oversightMode("claude", mcp), "unknown", "and profile-granted MCP servers")
}

test "network: what the container really gets" {
  assertEqual(recordedNetwork("restricted", "egress-net"), "restricted", "restricted")
  assertEqual(recordedNetwork("restricted", "none"), "none", "restricted with no egress network")
  assertEqual(recordedNetwork("full", "full-net"), "full", "full")
  assertEqual(recordedNetwork("none", "callback-only-net"), "none", "none plus the callback network")
  assertEqual(recordedNetwork("restricted", "bridge"), "full", "the default bridge restricts nothing")
}

func row(names: in String, source: in String, repos: in String, model: in String): RunGrantRow {
  return RunGrantRow(credentialNames = names, repoSource = source, appRepos = repos, modelSource = model)
}

func facts(mode: in String, network: in String, grants: in List[RunGrantRow], known: in Bool): RunFacts {
  return RunFacts(runRef = "s/1", harness = "claude", networkPolicy = network, oversightMode = mode, grants = grants,
    decisionsKnown = known, approved = 2, denied = 1, promptDecisions = 3)
}

func rows(a: in RunGrantRow): List[RunGrantRow] {
  val xs: List[RunGrantRow] = newList()
  xs.add(a)
  return xs
}

test "the run object has testamur's exact field set, in canonical form" {
  val one = rows(row("[\"ANTHROPIC_API_KEY\",\"GITHUB_TOKEN\"]", "app_token", "[\"acme/web\"]", ""))
  assertEqual(
    encodeCanonical(runObject(facts("prompted", "full", one, true), 10)),
    "{\"control\":{\"cancellable\":true},\"deps\":{\"viaProxy\":\"unknown\"},\"egress\":{\"coverage\":\"unknown\",\"denied\":\"unknown\",\"unclassified\":\"unknown\",\"via\":\"unknown\"},\"harness\":\"claude\",\"harnessVersion\":\"unknown\",\"imageDigest\":\"unknown\",\"oversight\":{\"approved\":2,\"autoAllowed\":7,\"denied\":1,\"mode\":\"prompted\"},\"ref\":\"s/1\",\"scope\":{\"credentialNames\":[\"ANTHROPIC_API_KEY\",\"GITHUB_TOKEN\"],\"network\":\"full\",\"repos\":[\"acme/web\"]}}",
    "exact shape"
  )
}

test "what is not held is unknown: no posture, no grants, a vault token, an org proxy's model keys" {
  val none: List[RunGrantRow] = newList()
  val nothing = encodeCanonical(runObject(facts("", "", none, false), 3))
  assertTrue(nothing.contains("\"mode\":\"unknown\""), "mode")
  assertTrue(nothing.contains("\"network\":\"unknown\""), "network")
  assertTrue(nothing.contains("\"approved\":\"unknown\""), "approved")
  assertTrue(nothing.contains("\"repos\":\"unknown\""), "repos")
  assertTrue(nothing.contains("\"credentialNames\":\"unknown\""), "names")
  val bypassed = encodeCanonical(runObject(facts("bypassed", "none", rows(row("[]", "none", "[]", "")), true), 3))
  assertTrue(bypassed.contains("\"autoAllowed\":\"unknown\""), "auto-allowed only means something when prompted")
  assertTrue(bypassed.contains("\"repos\":[]"), "no repository credential")
  val vault = encodeCanonical(runObject(facts("bypassed", "full", rows(row("[\"GITHUB_TOKEN\"]", "vault", "[]", "")), true), 0))
  assertTrue(vault.contains("\"repos\":\"unknown\""), "a vault token's reach is not known")
  val pat = encodeCanonical(runObject(facts("bypassed", "full", rows(row("[\"GH_TOKEN\"]", "none", "[]", "")), true), 0))
  assertTrue(pat.contains("\"repos\":\"unknown\""), "a vault GitHub token under another name is not \"no repositories\"")
  val requested = encodeCanonical(runObject(facts("bypassed", "full", rows(row("[\"GITHUB_PAT\"]", "request_secret", "[]", "")), true), 0))
  assertTrue(requested.contains("\"repos\":\"unknown\""), "nor a requested one")
  val both = rows(row("[\"GITHUB_TOKEN\",\"GH_TOKEN\"]", "app_token", "[\"acme/web\"]", ""))
  assertTrue(encodeCanonical(runObject(facts("bypassed", "full", both, true), 0)).contains("\"repos\":\"unknown\""), "nor one beside the App token")
  val proxied = encodeCanonical(runObject(
    facts("bypassed", "full", rows(row("[\"ANTHROPIC_API_KEY\",\"CLOUD_AGENTS_CALLBACK_TOKEN\"]", "none", "[]", "org_proxy")), true), 0))
  assertTrue(proxied.contains("\"credentialNames\":[\"CLOUD_AGENTS_CALLBACK_TOKEN\"]"), "scope-only model keys are not delivered")
  val broken = encodeCanonical(runObject(facts("bypassed", "full", rows(row("not json", "none", "[]", "")), true), 0))
  assertTrue(broken.contains("\"credentialNames\":\"unknown\""), "an unreadable row is not an empty list")
}

// ─── live ───────────────────────────────────────────────────────────────────
func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    val conn = match CloudAgents.Pg.connectDsn(Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "")) {
      case Ok(c) -> c
      case Err(e) -> panic(CloudAgents.Pg.pgErrorMessage(e))
    }
    defer {
      conn.close()
    }
    match CloudAgents.Pg.Migrate.migrate(conn) {
      case Ok(_) -> ()
      case Err(e) -> panic("migrate failed: " + CloudAgents.Pg.pgErrorMessage(e))
    }
    return true
  }
  assertTrue(Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1", "live Postgres required but not configured")
  println("SKIP: run posture live tests need the Postgres DSNs")
  return false
}

func uid(): String {
  return Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

func sql(sc: in CloudAgents.Pg.TenantScope, stmt: in String, params: in slice[String]): Unit {
  val u = match CloudAgents.PgStore.open(sc) { case Ok(v) -> v; case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
  defer {
    CloudAgents.PgStore.release(u)
  }
  match CloudAgents.PgStore.ex(u, stmt, params) { case Ok(_) -> (); case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
  match CloudAgents.PgStore.commit(u) { case Ok(_) -> (); case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e)) }
}

func factsOf(session: in String, runSeq: in Int, sc: in CloudAgents.Pg.TenantScope): RunFacts {
  return match CloudAgents.PgStore.RunPostures.factsFor(session, runSeq, sc, "claude") {
    case Ok(f) -> f
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
}

test "live PG: a run's facts come from its own posture, grants and decisions" {
  if not live() {
    return
  }
  val user = "t-posture-" + uid()
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(user) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  val sc = CloudAgents.Scope.TenantScope(tenantId = CloudAgents.Scope.personalTenantId(user), userId = user)
  val session = "s-" + uid()
  val insertPermission = "INSERT INTO permission_requests (id, session_id, tool_name, input_json, status, created_at) " +
    "VALUES (@p0, @p1, 'Bash', '{}', @p2, now())"
  val insertSecret = "INSERT INTO secret_requests (id, session_id, name, status, created_at) VALUES (@p0, @p1, 'K', @p2, now())"
  // An earlier run's decision must not be counted for this one.
  val earlier: slice[String] = [uid(), session, "allowed"]
  sql(sc, insertPermission, earlier)
  sql(sc, "UPDATE permission_requests SET created_at = now() - interval '1 hour' WHERE session_id = @p0", [session])
  match CloudAgents.PgStore.RunPostures.record(session, 2, sc.tenantId, "restricted", "prompted") {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }
  for status in ["allowed", "allowed", "denied", "pending"] {
    val p: slice[String] = [uid(), session, status]
    sql(sc, insertPermission, p)
  }
  for status in ["approved", "timed_out"] {
    val p: slice[String] = [uid(), session, status]
    sql(sc, insertSecret, p)
  }
  val names: slice[String] = ["GITHUB_TOKEN"]
  val repos: slice[String] = ["acme/web"]
  match CloudAgents.PgStore.CredentialGrants.record(CloudAgents.RunnerCredentials.GrantRecord(
    sessionId = session, runSeq = 2, tenantId = sc.tenantId, userId = user, harness = "claude", mode = "default",
    credentialNames = names, repoSource = "app_token", appRepos = repos, appPermissions = "{}",
    appTokenExpiresAt = "2026-12-30T00:00:00Z", installationId = "1", appFallback = "", modelSource = "")) {
    case Ok(_) -> ()
    case Err(e) -> panic(CloudAgents.Db.dbErrorMessage(e))
  }

  val f = factsOf(session, 2, sc)
  assertEqual(f.networkPolicy, "restricted", "network")
  assertEqual(f.oversightMode, "prompted", "mode")
  assertTrue(f.decisionsKnown, "counts known")
  assertEqual(toString(f.approved), "3", "two allowed and one approved, not the earlier run's")
  assertEqual(toString(f.denied), "2", "one denied and one timed out")
  assertEqual(toString(f.promptDecisions), "3", "only the decided permission prompts")
  assertEqual(toString(f.grants.count), "1", "this run's grant")

  val other = factsOf(session, 3, sc)
  assertEqual(other.networkPolicy, "", "a run with no posture has no network claim")
  assertFalse(other.decisionsKnown, "and no counts")
  assertEqual(toString(other.grants.count), "0", "and no grants")

  val stranger = CloudAgents.Scope.TenantScope(tenantId = "tenant-" + uid(), userId = user)
  assertEqual(factsOf(session, 2, stranger).networkPolicy, "", "another tenant reads nothing")
}
