//! CloudAgents.EgressReport: one run's connections as the platform's `testamur/egress/v1`
//! document (testamur docs/specs/egress-events.md). Pure.
@runtime_checked
package CloudAgents.EgressReport

import Std.Core
import Std.Collections

/// The platform refuses a batch with more destinations.
pub val maxDestinations = 1000

/// What a run row records when the run starts.
pub record ReportRun {
  pub sessionId: String
  pub runSeq: Int
  pub harness: String
  pub repoUrl: String
  pub policy: String      // restricted | none | full
  pub otherPaths: Bool    // a model or registry proxy, or a NO_PROXY host, was available
  pub startedAt: String
}

/// One aggregated destination; numbers are decimal digits from the database.
pub record Contact {
  pub host: String
  pub port: String
  pub decision: String
  pub attempts: String
  pub bytes: String
  pub firstAt: String
  pub lastAt: String
}

/// `full` has no log, so no coverage. `none` has no network. A restricted run is complete only
/// when the log was read past its end with nothing lost, only the forward proxy was available
/// to it, every destination fits, and something was seen: an agent that reached nothing through
/// the proxy is more likely unlogged (or using another run's credential) than silent.
pub func coverage(
  policy: in String, otherPaths: in Bool, readPastEnd: in Bool, lostData: in Bool, truncated: in Bool, destinations: in Int,
): String {
  if policy == "full" {
    return "none"
  }
  if policy == "none" {
    return "complete"
  }
  return if otherPaths or not readPastEnd or lostData or truncated or destinations == 0 { "partial" } else { "complete" }
}

/// `s` as JSON string contents: quotes, backslashes and control characters escaped.
pub func escapeJson(s: in String): String {
  var acc = ""
  var i = 0
  val n = s.length
  while i < n {
    val code = s.codeUnitAt(i)
    if code == 34 {
      acc = acc + "\\\""
    } else if code == 92 {
      acc = acc + "\\\\"
    } else if code < 32 or code == 127 {
      acc = acc + " "
    } else if code >= 55296 and code <= 57343 {
      acc = acc + "?"
    } else {
      acc = acc + s.substring(i, 1)
    }
    i = i + 1
  }
  return acc
}

/// The repository URL without userinfo, query or fragment, any of which can hold a token.
pub func withoutSecrets(url: in String): String {
  var start = 0
  var i = 0
  while i + 2 < url.length {
    if url.substring(i, 3) == "://" {
      start = i + 3
      break
    }
    i = i + 1
  }
  var at = -1
  var query = -1
  var j = start
  while j < url.length {
    val code = url.codeUnitAt(j)
    if code == 64 {
      at = j
    } else if (code == 63 or code == 35) and query < 0 {
      query = j
    }
    j = j + 1
  }
  // An '@' after a '?' or '#' cannot be told from userinfo holding one, so nothing is sent.
  if query >= 0 and at > query {
    return ""
  }
  val from = if at < 0 { start } else { at + 1 }
  val to = if query < 0 { url.length } else { query }
  return url.substring(0, start) + url.substring(from, to - from)
}

// The platform bars control characters and caps the workspace at 512.
func workspaceText(url: in String): String {
  val clean = withoutSecrets(url)
  var text = ""
  var i = 0
  while i < clean.length and text.length < 500 {
    val code = clean.codeUnitAt(i)
    if code >= 32 and code < 127 {
      text = text + clean.substring(i, 1)
    }
    i = i + 1
  }
  return if text.length == 0 { "unknown" } else { text }
}

/// The document. `contacts` must already be ordered with allowed destinations first; only the
/// first `maxDestinations` are sent, so junk refused requests cannot push a real one out.
pub func document(run: in ReportRun, contacts: in List[Contact], coverageValue: in String): String {
  var body = "{\"schema\":\"testamur/egress/v1\",\"run\":{\"ref\":\"" + escapeJson(run.sessionId) + "~" +
    toString(run.runSeq) +
    "\",\"principal\":{\"kind\":\"agent\",\"id\":\"agent:" +
    escapeJson(run.harness) +
    "\",\"display\":\"" +
    escapeJson(run.harness) +
    "\"},\"workspace\":\"" +
    escapeJson(workspaceText(run.repoUrl)) +
    "\",\"startedAt\":\"" +
    run.startedAt +
    "\",\"sessionId\":\"\",\"policy\":\"" +
    run.policy +
    "\",\"coverage\":\"" +
    coverageValue +
    "\"},\"destinations\":["
  var i = 0
  while i < contacts.count and i < maxDestinations {
    val c = contacts[i]
    if i > 0 {
      body = body + ","
    }
    body = body + "{\"host\":\"" + escapeJson(c.host) + "\",\"port\":" + c.port + ",\"decision\":\"" + c.decision +
      "\",\"via\":\"forward_proxy\",\"attempts\":" +
      c.attempts +
      ",\"bytes\":" +
      c.bytes +
      ",\"firstAt\":\"" +
      c.firstAt +
      "\",\"lastAt\":\"" +
      c.lastAt +
      "\"}"
    i = i + 1
  }
  return body + "]}"
}

/// The egress endpoint beside the configured graph ingest endpoint, `None` when that URL is not
/// an http(s) `.../api/ingest`.
pub func egressUrl(ingestUrl: in String): Option[String] {
  if not (ingestUrl.startsWith("http://") or ingestUrl.startsWith("https://")) or not ingestUrl.endsWith("/api/ingest") {
    return None
  }
  return Some(ingestUrl.substring(0, ingestUrl.length - "/api/ingest".length) + "/api/egress")
}
