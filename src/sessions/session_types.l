//! The records and small helpers `CloudAgents.SessionStore` (which re-exports this package) and
//! `CloudAgents.PgStore.Sessions` share. A leaf, so the two do not import each other (B0020).
@runtime_checked
package CloudAgents.SessionStore.Types

import Std.Core
import CloudAgents.Auth
import CloudAgents.Pg
import CloudAgents.Db
import CloudAgents.Repository
import CloudAgents.Text
import extern System.Environment as Env
import extern System.String as DotNetString



@generate(Json)
pub record AgentSession {
  pub sessionId: String
  pub repoUrl: String
  pub branch: String
  pub containerId: String
  pub harness: String
  pub model: String
  pub nativeSessionId: String
  pub status: String
  pub isArchived: String = "0"
  /// Session-group association (migration 0029); "" = ungrouped.
  pub groupId: String = ""
  /// Epoch-millis TEXT of the user's last view (migration 0029); "0" = never.
  pub lastViewedAt: String = "0"
  /// Parent session ID if branched from another session; "" = root session.
  pub parentSessionId: String = ""
  /// Message ID from which this session branched; "" = root session.
  pub forkedFromMessageId: String = ""
}

pub func makeAgentSession(
  sessionId: in String,
  repoUrl: in String,
  branch: in String,
  containerId: in String,
  harness: in String,
  model: in String,
  nativeSessionId: in String,
  status: in String = "IDLE"
): AgentSession {
  return AgentSession(
    sessionId = sessionId,
    repoUrl = repoUrl,
    branch = branch,
    containerId = containerId,
    harness = harness,
    model = model,
    nativeSessionId = nativeSessionId,
    status = status
  )
}

/// One row of the session-list projection, every value as the store's text
/// form. Built by the Postgres store so the JSON shape
/// has a single definition (`sessionSummariesToJson`).
pub record SessionSummaryRow {
  pub sessionId: String
  pub repoUrl: String
  pub branch: String
  pub harness: String
  pub model: String
  pub status: String
  pub createdAt: String
  pub lastMessageAt: String
  pub isArchived: String
  pub groupId: String
  pub lastViewedAt: String
  pub parentSessionId: String
  pub forkedFromMessageId: String
  pub pendingCount: String
  pub ledgerAttention: String
  /// "" for a cloud-agents session; "claude-cloud" for one imported from a
  /// Claude Code cloud session (docs/claude-session-import.md §7.1), whose
  /// id there is `ccrSessionId`.
  pub importedFrom: String
  pub ccrSessionId: String
}

/// The `{"sessions":[...]}` document for the session list, in row order.
pub func sessionSummariesToJson(rows: in slice[SessionSummaryRow]): String {
  var json = "{\"sessions\":["
  var i = 0
  for r in rows {
    if i > 0 {
      json = json + ","
    }
    // `attention` is derived, not stored: the pure CloudAgents.Db.attentionFor
    // over status / lastMessageAt / lastViewedAt / pendingCount. New fields
    // are APPENDED to each object so existing consumers of the earlier fields
    // are untouched; every value is a string, matching this projection's
    // TEXT-only convention. attention's four values are fixed lowercase
    // literals, safe to embed unescaped. A session with ledger entries
    // awaiting review needs its owner just as a pending callback does;
    // attentionFor only asks whether the count is non-zero, so pick whichever
    // count is (no Long arithmetic, see docs/lyric/gotchas.md on Int64
    // subtract/compare crashes).
    var waitingText = r.pendingCount
    if waitingText == "0" or waitingText.length == 0 {
      waitingText = r.ledgerAttention
    }
    val attention = CloudAgents.Db.attentionFor(
      r.status,
      CloudAgents.Db.parseEpochMillisText(r.lastMessageAt),
      CloudAgents.Db.parseEpochMillisText(r.lastViewedAt),
      CloudAgents.Db.parseEpochMillisText(waitingText)
    )
    json = json + "{\"sessionId\":\"" + jsonEscapeField(r.sessionId) + "\",\"repoUrl\":\"" +
      jsonEscapeField(r.repoUrl) +
      "\",\"branch\":\"" +
      jsonEscapeField(r.branch) +
      "\",\"harness\":\"" +
      jsonEscapeField(r.harness) +
      "\",\"model\":\"" +
      jsonEscapeField(r.model) +
      "\",\"status\":\"" +
      jsonEscapeField(r.status) +
      "\",\"createdAt\":\"" +
      jsonEscapeField(r.createdAt) +
      "\",\"lastMessageAt\":\"" +
      jsonEscapeField(r.lastMessageAt) +
      "\",\"isArchived\":\"" +
      jsonEscapeField(r.isArchived) +
      "\",\"groupId\":\"" +
      jsonEscapeField(r.groupId) +
      "\",\"lastViewedAt\":\"" +
      jsonEscapeField(r.lastViewedAt) +
      "\",\"parentSessionId\":\"" +
      jsonEscapeField(r.parentSessionId) +
      "\",\"forkedFromMessageId\":\"" +
      jsonEscapeField(r.forkedFromMessageId) +
      "\",\"pendingCount\":\"" +
      jsonEscapeField(r.pendingCount) +
      "\",\"ledgerAttention\":\"" +
      jsonEscapeField(r.ledgerAttention) +
      "\",\"attention\":\"" +
      attention +
      "\",\"importedFrom\":\"" +
      jsonEscapeField(r.importedFrom) +
      "\",\"ccrSessionId\":\"" +
      jsonEscapeField(r.ccrSessionId) +
      "\"}"
    i = i + 1
  }
  return json + "]}"
}

/// A RUNNING session whose heartbeat is this old is stranded.
pub val strandedRunAfterMs: Int = 120000

/// This instance's name, recorded on the runs it drives:
/// `CLOUDAGENTS_INSTANCE_ID`, else the host name (a container's id under
/// Docker), else the machine name and process id. Each is fixed for the
/// process's life, so every call returns the same name without shared state
/// (#1200), and two instances never share one (#1196).
pub func instanceId(): String {
  val configured = Env.GetEnvironmentVariable("CLOUDAGENTS_INSTANCE_ID")
  if not DotNetString.IsNullOrEmpty(configured) {
    return configured
  }
  val host = Env.GetEnvironmentVariable("HOSTNAME")
  if not DotNetString.IsNullOrEmpty(host) {
    return host
  }
  // Annotated locals: an unannotated extern property inside a multi-`+`
  // expression trips the 0.7.16 builder check (lyric-lang#9603).
  val machine: String = Env.MachineName
  val pid: Int = Env.ProcessId
  return machine + "-" + toString(pid)
}

/// The name a sweep on this instance takes stranded runs over under.
pub func sweeperId(): String {
  return "sweep:" + instanceId()
}

/// A stranded run the sweep has taken over. `containerId` is the container
/// the run was using ("" if it had none yet), and `previousInstance` the
/// instance that stopped heartbeating.
pub record StrandedRun {
  pub tenantScope: CloudAgents.Pg.TenantScope
  pub sessionId: String
  pub containerId: String
  pub previousInstance: String
  pub sweeper: String
}

// ─── Idle container reaping ─────────────────────────────────────────────────────
/// A WARM session whose container is past the warm window and should be stopped.
pub record ReapTarget {
  pub tenantScope: CloudAgents.Pg.TenantScope
  pub sessionId: String
  pub containerId: String
}

/// The warm window in seconds, for the Postgres reaper's claim.
pub func warmWindowSeconds(): String {
  return toString(CloudAgents.Db.warmWindowMillis() / 1000.toLong())
}

/// Escape a field value for embedding in the session-store JSON. Without this,
/// a quote or backslash in any user-supplied field (repoUrl, branch, model...)
/// corrupts the whole store — or forges sibling fields on re-parse. Control
/// characters are escaped as `\u00XX` like the streaming and Docker layers:
/// the handler boundary rejects them today, but the store must not depend on
/// every future writer remembering to validate.
pub func jsonEscapeField(s: in String): String {
  var acc = ""
  var i = 0
  while i < s.length {
    val c = s.substring(i, 1)
    if c == "\"" {
      acc = acc + "\\\""
    } else if c == "\\" {
      acc = acc + "\\\\"
    } else if c == "\n" {
      acc = acc + "\\n"
    } else if c == "\r" {
      acc = acc + "\\r"
    } else if c == "\t" {
      acc = acc + "\\t"
    } else if CloudAgents.Text.isControlChar(c) {
      acc = acc + controlEscape(c)
    } else {
      acc = acc + c
    }
    i = i + 1
  }
  return acc
}

/// The `\u00XX` escape for a control character (code point below 0x20).
func controlEscape(c: in String): String {
  // Read the code point directly (O(1)) instead of scanning charFromCode for
  // all 32 control codes to find the one matching `c` (#171).
  val code = codeFromChar(c, 0)
  if code < 16 {
    return "\\u000" + hexDigit(code)
  }
  return "\\u001" + hexDigit(code - 16)
}

/// Inverse of charFromCode: the code point of the char at `index` in `s`. Lets
/// controlEscape resolve a control char in O(1) instead of scanning all 32
/// control codes (#171).
@externTarget("System.Char.ConvertToUtf32")
func codeFromChar(s: in String, index: in Int): Int = ()

func hexDigit(n: in Int): String {
  if n == 10 {
    return "a"
  }
  if n == 11 {
    return "b"
  }
  if n == 12 {
    return "c"
  }
  if n == 13 {
    return "d"
  }
  if n == 14 {
    return "e"
  }
  if n == 15 {
    return "f"
  }
  return toString(n)
}
