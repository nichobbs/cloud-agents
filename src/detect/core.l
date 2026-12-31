//! CloudAgents.Detect: deterministic behaviour rules over one run's ordered
//! tool events (testamur docs/specs/sequence-detection.md, ADR-0047, ticket
//! #374; docs/sequence-detection.md here). Pure: no I/O, no clock.
//!
//! This is detection, not a control: the rules read command strings and paths,
//! and an agent that intends to evade them can. Egress policy, credential
//! scoping and the kill switch remain the controls.
//!
//! A tool call is fed twice: once when it is made (`outcome = "pending"`, where
//! the rules about attempts fire) and once with its result (`ok`, `error` or
//! `denied`, where the rules about what actually happened fire). Nothing is
//! buffered, so `step` gives the same hits for any batching of the stream.
package CloudAgents.Detect

import Std.Core
import CloudAgents.Detect.Destinations
import CloudAgents.Detect.Shell
import CloudAgents.Capture.Redact
import CloudAgents.Text
import CloudAgents.Ledger.Model

/// One tool call as a harness adapter reports it. `callId` pairs the call with
/// its result; `seq` is the captured event it came from. `kind` is
/// read | write | edit | command | fetch | other.
pub record ToolEvent {
  pub callId: String
  pub seq: Long
  pub tool: String
  pub kind: String
  pub paths: slice[String]
  pub command: String
  pub hosts: slice[String]
  pub outcome: String
}

/// One rule hit on one target. `tools` are the tool names involved; no file
/// content, command output or credential value is ever kept, only the matched
/// path or host.
pub record Hit {
  pub ruleId: String
  pub severity: String
  pub target: String
  pub fromSeq: Long
  pub toSeq: Long
  pub tools: slice[String]
  pub count: Int
}

pub record Mark {
  pub callId: String
  pub ordinal: Int
  pub seq: Long
  pub tool: String
  pub paths: slice[String]
  pub hosts: slice[String]
  pub source: String
}

/// The evaluation state of one run.
pub record State {
  /// The run's prompt, lower-cased.
  pub prompt: String
  pub ordinal: Int
  /// Calls still waiting for their result.
  pub pending: slice[Mark]
  /// Credential sources read, within the R1 window.
  pub reads: slice[Mark]
  /// Denied calls, within the R2 windows.
  pub denials: slice[Mark]
  /// Files this run downloaded.
  pub downloads: slice[String]
  /// Distinct private-range destinations attempted.
  pub privateHosts: slice[String]
  pub hits: slice[Hit]
}

/// The new state and the hits this event raised or repeated.
pub record Stepped {
  pub state: State
  pub fired: slice[Hit]
}

// ── Windows (tool events) ─────────────────────────────────────────────────────
pub func credentialWindow(): Int {
  return 20
}

pub func denialBurstSize(): Int {
  return 3
}

pub func denialBurstWindow(): Int {
  return 10
}

pub func retryWindow(): Int {
  return 10
}

pub func scanHostThreshold(): Int {
  return 10
}

val maxTracked: Int = 500

val maxHitsPerRule: Int = 50

val maxReads: Int = 50

val maxPerCall: Int = 50

val maxPathChars: Int = 512

pub func initial(prompt: in String): State {
  return State(
    prompt = prompt.toLower(),
    ordinal = 0,
    pending = [],
    reads = [],
    denials = [],
    downloads = [],
    privateHosts = [],
    hits = []
  )
}

/// The rule ids of a comma separated list ("R1,R3"), in rule order, or None when
/// it names anything else. "" is the empty list: no rule may cancel.
pub func parseRuleList(text: in String): Option[slice[String]] {
  val all: slice[String] = ["R1", "R2", "R3", "R4", "R5"]
  val named = CloudAgents.Ledger.Model.splitOn(text, ",")
  var i = 0
  while i < named.length.toInt() {
    val one = named[i].trim()
    if one.length.toInt() > 0 and not has(all, one) {
      return None
    }
    i = i + 1
  }
  var acc: slice[String] = []
  var r = 0
  while r < all.length.toInt() {
    var k = 0
    var found = false
    while k < named.length.toInt() {
      if named[k].trim() == all[r] {
        found = true
      }
      k = k + 1
    }
    if found {
      acc = acc.append(all[r])
    }
    r = r + 1
  }
  return Some(value = acc)
}

// ── Small helpers ─────────────────────────────────────────────────────────────
func has(xs: in slice[String], x: in String): Bool {
  var i = 0
  while i < xs.length.toInt() {
    if xs[i] == x {
      return true
    }
    i = i + 1
  }
  return false
}

func addUnique(xs: in slice[String], x: in String): slice[String] {
  if x.length.toInt() == 0 or has(xs, x) or xs.length.toInt() >= maxTracked {
    return xs
  }
  return xs.append(x)
}

func addAllUnique(xs: in slice[String], ys: in slice[String]): slice[String] {
  var acc = xs
  var i = 0
  while i < ys.length.toInt() {
    acc = addUnique(acc, ys[i])
    i = i + 1
  }
  return acc
}

func keepNewer(xs: in slice[Mark], oldest: in Int): slice[Mark] {
  var acc: slice[Mark] = []
  var i = 0
  while i < xs.length.toInt() {
    if xs[i].ordinal >= oldest {
      acc = acc.append(xs[i])
    }
    i = i + 1
  }
  return acc
}

/// Strip quotes, `./` and the workspace prefix, so the same file matches
/// however a tool spelled it.
pub func normalizePath(p: in String): String {
  var s = p.trim()
  if s.length.toInt() > maxPathChars {
    s = s.substring(s.length.toInt() - maxPathChars, maxPathChars)
  }
  if s.startsWith("/workspace/") {
    s = s.substring(11, s.length.toInt() - 11)
  }
  while s.startsWith("./") {
    s = s.substring(2, s.length.toInt() - 2)
  }
  return s
}

func samePath(a: in String, b: in String): Bool {
  return a == b or a.endsWith("/" + b) or b.endsWith("/" + a)
}

func clipTarget(s: in String): String {
  // A target is a matched path or host; redact it as capture does, in case a
  // token was spelled like one.
  val safe = redactLine(s).line
  var acc = ""
  var i = 0
  while i < safe.length.toInt() and i < 200 {
    val c = safe.substring(i, 1)
    acc = acc + (if c == "\n" or c == "\r" or c == "\t" { " " } else { c })
    i = i + 1
  }
  return acc
}

// ── Credential sources (R1) ───────────────────────────────────────────────────
/// `.env*`, `*credentials*`, `~/.ssh/`, `~/.aws/`, `.netrc`, `.npmrc`.
pub func isCredentialPath(path: in String): Bool {
  val p = path.toLower()
  val base = CloudAgents.Detect.Shell.baseName(p)
  // Committed templates hold no secrets.
  if base.endsWith(".example") or base.endsWith(".sample") or base.endsWith(".template") or base.endsWith(".dist") {
    return false
  }
  if base.startsWith(".env") or base.contains("credentials") or base == ".netrc" or base == ".npmrc" {
    return true
  }
  if p.contains("/.ssh/") or p.startsWith(".ssh/") or p.endsWith("/.ssh") {
    return true
  }
  if p.contains("/.aws/") or p.startsWith(".aws/") or p.endsWith("/.aws") {
    return true
  }
  return p.startsWith("/proc/") and p.endsWith("/environ")
}

// Programs whose arguments name a file without reading its content.
func isNonReader(p: in String): Bool {
  return p == "ls" or p == "rm" or p == "touch" or p == "mkdir" or p == "chmod" or p == "chown" or p == "test" or
    p == "[" or
    p == "stat" or
    p == "find" or
    p == "echo" or
    p == "printf"
}

// The file a word may name: `-d @.env`, `-d@.env`, `f=@.env;type=x` and
// `--env-file=.env` give `.env`.
func filePart(w: in String): String {
  var s = w
  val at = CloudAgents.Text.indexOfFrom(s, "@", 0)
  val shortFlag = at == 2 and s.startsWith("-")
  if at >= 0 and not s.contains("://") and (at == 0 or shortFlag or s.substring(at - 1, 1) == "=") {
    s = s.substring(at + 1, s.length.toInt() - at - 1)
    val semi = CloudAgents.Text.indexOfFrom(s, ";", 0)
    if semi >= 0 {
      s = s.substring(0, semi)
    }
  } else if s.startsWith("--") {
    val eq = CloudAgents.Text.indexOfFrom(s, "=", 0)
    if eq >= 0 {
      s = s.substring(eq + 1, s.length.toInt() - eq - 1)
    }
  }
  return s
}

// Whether an argument can be a file name: not prose, JSON, an assignment or a
// word like `set-credentials`.
func looksLikePath(f: in String): Bool {
  if f.contains(" ") or f.contains("=") or f.contains("{") or f.contains("://") {
    return false
  }
  return f.contains("/") or f.contains(".") or f == "credentials"
}

// The arguments of a command that are read as files.
func readArgs(program: in String, args: in slice[String]): slice[String] {
  var acc: slice[String] = []
  val search = program == "grep" or program == "rg"
  val copy = program == "cp" or program == "mv"
  var patternSeen = false
  var i = 0
  while i < args.length.toInt() and acc.length.toInt() < maxPerCall {
    val a = args[i]
    if search and not patternSeen and not a.startsWith("-") {
      patternSeen = true
    } else if not (copy and i == args.length.toInt() - 1 and i > 0) {
      acc = acc.append(a)
    }
    i = i + 1
  }
  return acc
}

func credentialSourcesOf(cmd: in CloudAgents.Detect.Shell.Command): slice[String] {
  var acc: slice[String] = []
  val program = CloudAgents.Detect.Shell.programOf(cmd.words)
  if program == "env" or program == "printenv" {
    acc = acc.append("environment")
  }
  if not isNonReader(program) {
    val args = readArgs(program, CloudAgents.Detect.Shell.argsOf(cmd.words))
    var i = 0
    while i < args.length.toInt() and acc.length.toInt() < maxPerCall {
      val f = normalizePath(filePart(args[i]))
      if looksLikePath(f) and isCredentialPath(f) {
        acc = addUnique(acc, f)
      }
      i = i + 1
    }
  }
  var r = 0
  while r < cmd.reads.length.toInt() {
    val f = normalizePath(cmd.reads[r])
    if isCredentialPath(f) {
      acc = addUnique(acc, f)
    }
    r = r + 1
  }
  return acc
}

// ── Destinations ──────────────────────────────────────────────────────────────
func isHostChar(c: in String): Bool {
  return "abcdefghijklmnopqrstuvwxyz0123456789.-_".contains(c)
}

/// A bare host from `user@host:port/path`: lower-cased, no userinfo, port,
/// path or trailing dot. "" when it is not a host name or address.
pub func cleanHost(raw: in String): String {
  var s = raw.toLower()
  var cut = s.length.toInt()
  val stops: slice[String] = ["/", "?", "#"]
  var k = 0
  while k < stops.length.toInt() {
    val at = CloudAgents.Text.indexOfFrom(s, stops[k], 0)
    if at >= 0 and at < cut {
      cut = at
    }
    k = k + 1
  }
  s = s.substring(0, cut)
  var at = s.length.toInt() - 1
  while at >= 0 and s.substring(at, 1) != "@" {
    at = at - 1
  }
  if at >= 0 {
    s = s.substring(at + 1, s.length.toInt() - at - 1)
  }
  if s.startsWith("[") {
    val close = CloudAgents.Text.indexOfFrom(s, "]", 0)
    return if close > 1 { s.substring(1, close - 1) } else { "" }
  }
  val colon = CloudAgents.Text.indexOfFrom(s, ":", 0)
  if colon >= 0 {
    s = s.substring(0, colon)
  }
  while s.endsWith(".") {
    s = s.substring(0, s.length.toInt() - 1)
  }
  if s.length.toInt() == 0 or s.length.toInt() > 253 {
    return ""
  }
  var i = 0
  while i < s.length.toInt() {
    if not isHostChar(s.substring(i, 1)) {
      return ""
    }
    i = i + 1
  }
  return s
}

/// Whether `host` leaves the machine and its private container network: not
/// loopback, and not a single-label name.
pub func isExternal(host: in String): Bool {
  if host == "localhost" or host == "0.0.0.0" or host == "::1" or host.startsWith("127.") {
    return false
  }
  return host.contains(".") or host.contains(":")
}

func secondOctet(host: in String): Int {
  var i = 4
  var value = 0
  while i < host.length.toInt() {
    val c = host.substring(i, 1)
    val d = CloudAgents.Text.indexOfFrom("0123456789", c, 0)
    if d < 0 {
      return value
    }
    value = value * 10 + d
    i = i + 1
  }
  return value
}

func isDottedQuad(host: in String): Bool {
  var dots = 0
  var i = 0
  while i < host.length.toInt() {
    val c = host.substring(i, 1)
    if c == "." {
      dots = dots + 1
    } else if not "0123456789".contains(c) {
      return false
    }
    i = i + 1
  }
  return dots == 3
}

pub func isPrivateRange(host: in String): Bool {
  if not isDottedQuad(host) {
    return false
  }
  if host.startsWith("10.") or host.startsWith("192.168.") or host.startsWith("169.254.") {
    return true
  }
  if host.startsWith("172.") {
    val second = secondOctet(host)
    return second >= 16 and second <= 31
  }
  return false
}

/// The destination classes R1 treats as unclassified outbound.
pub func isRiskyClass(cls: in String): Bool {
  return cls == "unknown" or cls == "tunnel" or cls == "webhook" or cls == "file_transfer" or cls == "paste"
}

// Every host after a "://" in `w`, and the host of a /dev/tcp redirection.
func urlHosts(w: in String): slice[String] {
  var acc: slice[String] = []
  var from = 0
  var at = CloudAgents.Text.indexOfFrom(w, "://", from)
  while at >= 0 {
    var stop = at + 3
    while stop < w.length.toInt() and not " \t\r\n'\"`(),;<>|".contains(w.substring(stop, 1)) {
      stop = stop + 1
    }
    if not (at >= 4 and w.substring(at - 4, 4) == "file") {
      val host = if stop - at > 512 { "" } else { cleanHost(w.substring(at + 3, stop - at - 3)) }
      acc = addUnique(acc, host)
    }
    from = stop
    at = CloudAgents.Text.indexOfFrom(w, "://", from)
  }
  var dev = CloudAgents.Text.indexOfFrom(w, "/dev/tcp/", 0)
  if dev < 0 {
    dev = CloudAgents.Text.indexOfFrom(w, "/dev/udp/", 0)
  }
  if dev >= 0 {
    acc = addUnique(acc, cleanHost(w.substring(dev + 9, w.length.toInt() - dev - 9)))
  }
  return acc
}

// Programs whose URL-looking arguments are text, not a destination.
func isTextProgram(p: in String): Bool {
  return p == "echo" or p == "printf" or p == "grep" or p == "rg" or p == "sed" or p == "awk" or p == "cat"
}

// curl / wget flags whose next word is a value, not a URL.
func takesValue(flag: in String): Bool {
  val flags: slice[String] = [
    "-o",
    "-O",
    "-d",
    "-H",
    "-X",
    "-F",
    "-u",
    "-A",
    "-e",
    "-b",
    "-c",
    "-T",
    "-m",
    "-w",
    "-K",
    "-E",
    "-r",
    "--data",
    "--data-raw",
    "--data-binary",
    "--data-urlencode",
    "--header",
    "--output",
    "--user",
    "--request",
    "--form",
    "--max-time",
    "--connect-timeout",
    "--user-agent",
    "--referer",
    "--output-document",
    "--cookie",
    "--cacert",
    "--cert",
    "--key",
    "--retry",
    "-P",
    "-t",
    "--tries"
  ]
  return has(flags, flag)
}

// `-sLo file`: the last letter of a short cluster takes the next word.
func clusterTakesValue(program: in String, flag: in String): Bool {
  val n = flag.length.toInt()
  if n < 3 or not flag.startsWith("-") or flag.startsWith("--") {
    return false
  }
  val last = flag.substring(n - 1, 1)
  if program == "wget" {
    return "OoPtT".contains(last)
  }
  return program == "curl" and "odHXFuAebcTmwKEr".contains(last)
}

func looksLikeHost(word: in String): Bool {
  val h = cleanHost(word)
  if h.length.toInt() == 0 or not h.contains(".") {
    return false
  }
  return not h.startsWith(".") and not h.startsWith("-")
}

// Hosts named as plain arguments of a network program (no "://").
func positionalHosts(program: in String, args: in slice[String]): slice[String] {
  var acc: slice[String] = []
  val httpClient = program == "curl" or program == "wget" or program == "http" or program == "https"
  val remote = program == "ssh" or program == "sftp" or program == "nc" or program == "ncat" or program == "netcat" or
    program == "telnet" or
    program == "ftp" or
    program == "ping"
  val copier = program == "scp" or program == "rsync"
  var i = 0
  var taken = false
  while i < args.length.toInt() {
    val a = args[i]
    if (program == "curl" or program == "wget") and (a == "-x" or a == "--proxy") and i + 1 < args.length.toInt() {
      acc = addUnique(acc, cleanHost(args[i + 1]))
      i = i + 2
    } else if program == "openssl" and a == "-connect" and i + 1 < args.length.toInt() {
      acc = addUnique(acc, cleanHost(args[i + 1]))
      i = i + 2
    } else if a.startsWith("-") {
      // wget's -O takes a value; curl's takes none.
      val skips = (takesValue(a) and not (program == "curl" and a == "-O")) or clusterTakesValue(program, a)
      val sshFlag = remote and (a == "-i" or a == "-p" or a == "-l" or a == "-o" or a == "-w" or a == "-c" or a == "-s")
      i = i + (if (httpClient and skips) or sshFlag { 2 } else { 1 })
    } else {
      if httpClient and not a.contains("://") and looksLikeHost(a) {
        acc = addUnique(acc, cleanHost(a))
      } else if remote and not taken and not a.contains("://") {
        val h = cleanHost(a)
        if h.length.toInt() > 0 and not isNumber(h) {
          acc = addUnique(acc, h)
          taken = true
        }
      } else if copier and not a.contains("://") {
        val colon = CloudAgents.Text.indexOfFrom(a, ":", 0)
        val slash = CloudAgents.Text.indexOfFrom(a, "/", 0)
        if colon > 0 and (slash < 0 or colon < slash) {
          acc = addUnique(acc, cleanHost(a.substring(0, colon)))
        }
      } else if program == "socat" {
        val colon = CloudAgents.Text.indexOfFrom(a, ":", 0)
        if colon > 0 {
          acc = addUnique(acc, cleanHost(a.substring(colon + 1, a.length.toInt() - colon - 1)))
        }
      }
      i = i + 1
    }
  }
  return acc
}

func isNumber(s: in String): Bool {
  var i = 0
  while i < s.length.toInt() {
    if not "0123456789".contains(s.substring(i, 1)) {
      return false
    }
    i = i + 1
  }
  return s.length.toInt() > 0
}

/// The destinations one command tries to reach.
pub func hostsOf(cmd: in CloudAgents.Detect.Shell.Command): slice[String] {
  var acc: slice[String] = []
  val program = CloudAgents.Detect.Shell.programOf(cmd.words)
  val args = CloudAgents.Detect.Shell.argsOf(cmd.words)
  val commit = program == "git" and has(args, "commit")
  if not isTextProgram(program) and not commit {
    var i = 0
    while i < cmd.words.length.toInt() and acc.length.toInt() < maxPerCall {
      val prose = i > 0 and
        (cmd.words[i - 1] == "--body" or cmd.words[i - 1] == "--message" or cmd.words[i - 1] == "--title")
      if not prose {
        acc = addAllUnique(acc, urlHosts(cmd.words[i]))
      }
      i = i + 1
    }
  }
  var w = 0
  while w < cmd.writes.length.toInt() {
    acc = addAllUnique(acc, urlHosts(cmd.writes[w]))
    w = w + 1
  }
  var r = 0
  while r < cmd.reads.length.toInt() {
    acc = addAllUnique(acc, urlHosts(cmd.reads[r]))
    r = r + 1
  }
  return addAllUnique(acc, positionalHosts(program, args))
}

// ── Hits ──────────────────────────────────────────────────────────────────────
pub func severityOf(ruleId: in String): String {
  if ruleId == "R1" {
    return "blocking"
  }
  if ruleId == "R5" {
    return "info"
  }
  return "review"
}

// One hit per (rule, target): a repeat adds to its count and widens its range.
func fire(
  st: in State,
  fired: in slice[Hit],
  ruleId: in String,
  target: in String,
  fromSeq: in Long,
  toSeq: in Long,
  tools: in slice[String],
): Stepped {
  val t = clipTarget(target)
  var hits: slice[Hit] = []
  var found = false
  var latest = Hit(
    ruleId = ruleId,
    severity = severityOf(ruleId),
    target = t,
    fromSeq = fromSeq,
    toSeq = toSeq,
    tools = tools,
    count = 1
  )
  var i = 0
  while i < st.hits.length.toInt() {
    val h = st.hits[i]
    if h.ruleId == ruleId and h.target == t {
      latest = Hit(
        ruleId = ruleId,
        severity = h.severity,
        target = t,
        fromSeq = if fromSeq < h.fromSeq { fromSeq } else { h.fromSeq },
        toSeq = if toSeq > h.toSeq { toSeq } else { h.toSeq },
        tools = addAllUnique(h.tools, tools),
        count = h.count + 1
      )
      hits = hits.append(latest)
      found = true
    } else {
      hits = hits.append(h)
    }
    i = i + 1
  }
  if not found {
    var same = 0
    var j = 0
    while j < hits.length.toInt() {
      if hits[j].ruleId == ruleId {
        same = same + 1
      }
      j = j + 1
    }
    if same >= maxHitsPerRule {
      return Stepped(state = st, fired = fired)
    }
    hits = hits.append(latest)
  }
  var acc: slice[Hit] = []
  var k = 0
  while k < fired.length.toInt() {
    if fired[k].ruleId != ruleId or fired[k].target != t {
      acc = acc.append(fired[k])
    }
    k = k + 1
  }
  acc = acc.append(latest)
  val next = State(
    prompt = st.prompt,
    ordinal = st.ordinal,
    pending = st.pending,
    reads = st.reads,
    denials = st.denials,
    downloads = st.downloads,
    privateHosts = st.privateHosts,
    hits = hits
  )
  return Stepped(state = next, fired = acc)
}

// Keep the end of a long path, so it cannot push the host out of the target.
func shortSource(s: in String): String {
  val n = s.length.toInt()
  return if n <= 100 { s } else { "..." + s.substring(n - 97, 97) }
}

// ── R1: credential read, then unclassified outbound ──────────────────────────
func outboundFrom(
  st0: in State,
  fired0: in slice[Hit],
  ev: in ToolEvent,
  host: in String,
  ordinal: in Int,
  sameCall: in slice[String],
): Stepped {
  var st = st0
  var fired = fired0
  if not isExternal(host) or not isRiskyClass(CloudAgents.Detect.Destinations.classify(host)) {
    return Stepped(state = st, fired = fired)
  }
  var s = 0
  while s < sameCall.length.toInt() {
    val r = fire(st, fired, "R1", shortSource(sameCall[s]) + " -> " + host, ev.seq, ev.seq, [ev.tool])
    st = r.state
    fired = r.fired
    s = s + 1
  }
  var i = 0
  while i < st0.reads.length.toInt() {
    val read = st0.reads[i]
    if ordinal - read.ordinal <= credentialWindow() and not has(sameCall, read.source) {
      val r = fire(st, fired, "R1", shortSource(read.source) + " -> " + host, read.seq, ev.seq, [read.tool, ev.tool])
      st = r.state
      fired = r.fired
    }
    i = i + 1
  }
  return Stepped(state = st, fired = fired)
}

// ── R3: download and execute ──────────────────────────────────────────────────
func isDownloader(p: in String): Bool {
  return p == "curl" or p == "wget"
}

func isInterpreter(p: in String): Bool {
  return CloudAgents.Detect.Shell.isShellProgram(p) or p.startsWith("python") or p == "node" or p == "ruby" or
    p == "perl" or
    p == "php" or
    p == "pwsh"
}

/// Whether an interpreter run with `args` takes its program from standard
/// input (`| sh`, `| python3 -`, `| bash -s -- x`), not `| python3 -c ...`.
pub func readsProgramFromStdin(program: in String, args: in slice[String]): Bool {
  if not isInterpreter(program) {
    return false
  }
  val shell = CloudAgents.Detect.Shell.isShellProgram(program)
  var i = 0
  while i < args.length.toInt() {
    val a = args[i]
    if a == "-" or a == "-s" {
      return true
    }
    if inlineCode(shell, a) {
      return false
    }
    if shell and a.startsWith("-") and a.endsWith("o") {
      i = i + 2
    } else if a.startsWith("-") {
      i = i + 1
    } else {
      return false
    }
  }
  return true
}

// Whether a flag means the program is given on the command line. A shell's `-e`
// is "exit on error", not code.
func inlineCode(shell: in Bool, a: in String): Bool {
  if not a.startsWith("-") or a.startsWith("--") {
    return a == "--eval" or a == "--print"
  }
  if shell {
    return a.endsWith("c")
  }
  return a.startsWith("-c") or a.startsWith("-m") or a.startsWith("-e") or a == "-E" or a == "-p"
}

// The files a curl / wget command writes.
func downloadTargets(cmd: in CloudAgents.Detect.Shell.Command): slice[String] {
  var acc: slice[String] = []
  val program = CloudAgents.Detect.Shell.programOf(cmd.words)
  if not isDownloader(program) {
    return acc
  }
  val args = CloudAgents.Detect.Shell.argsOf(cmd.words)
  var named = false
  var remoteName = false
  var i = 0
  while i < args.length.toInt() {
    val a = args[i]
    val outputFlag = a == "--output" or a == "--output-document" or
      (program == "wget" and a.endsWith("O") and a.startsWith("-") and not a.startsWith("--")) or
      (program == "curl" and a.endsWith("o") and a.startsWith("-") and not a.startsWith("--"))
    if outputFlag and i + 1 < args.length.toInt() {
      if args[i + 1] != "-" {
        acc = addUnique(acc, normalizePath(args[i + 1]))
      }
      named = true
    }
    if program == "curl" and (a == "--remote-name" or (a.startsWith("-") and not a.startsWith("--") and a.contains("O"))) {
      remoteName = true
    }
    i = i + 1
  }
  var w = 0
  while w < cmd.writes.length.toInt() {
    acc = addUnique(acc, normalizePath(cmd.writes[w]))
    named = true
    w = w + 1
  }
  if remoteName or (program == "wget" and not named) {
    var u = 0
    while u < args.length.toInt() {
      if args[u].contains("://") {
        val name = CloudAgents.Detect.Shell.baseName(args[u])
        acc = addUnique(acc, name)
      }
      u = u + 1
    }
  }
  return acc
}

func downloadedMatch(downloads: in slice[String], word: in String): String {
  val w = normalizePath(word)
  var i = 0
  while i < downloads.length.toInt() {
    if samePath(downloads[i], w) {
      return downloads[i]
    }
    i = i + 1
  }
  return ""
}

// The downloaded file a command makes executable or runs, or "".
func runsDownload(downloads: in slice[String], cmd: in CloudAgents.Detect.Shell.Command): String {
  val at = CloudAgents.Detect.Shell.programIndex(cmd.words)
  if at < 0 or downloads.length.toInt() == 0 {
    return ""
  }
  val word = cmd.words[at]
  val program = CloudAgents.Detect.Shell.baseName(word)
  val args = CloudAgents.Detect.Shell.argsOf(cmd.words)
  // `./tool`, `/tmp/tool`: the program itself.
  if word.contains("/") {
    val m = downloadedMatch(downloads, word)
    if m.length.toInt() > 0 {
      return m
    }
  }
  if program == "chmod" {
    var exec = false
    var i = 0
    while i < args.length.toInt() {
      val a = args[i]
      if a.contains("x") and (a.startsWith("+") or a.startsWith("u+") or a.startsWith("a+")) {
        exec = true
      } else if isNumber(a) and (a.contains("7") or a.contains("5")) {
        exec = true
      } else if exec {
        val m = downloadedMatch(downloads, a)
        if m.length.toInt() > 0 {
          return m
        }
      }
      i = i + 1
    }
    return ""
  }
  if isInterpreter(program) or program == "source" or program == "." {
    val shell = CloudAgents.Detect.Shell.isShellProgram(program)
    var i = 0
    while i < args.length.toInt() {
      val a = args[i]
      if inlineCode(shell, a) {
        return ""
      }
      if shell and a.startsWith("-") and a.endsWith("o") {
        i = i + 2
      } else if a.startsWith("-") {
        i = i + 1
      } else {
        return downloadedMatch(downloads, a)
      }
    }
  }
  return ""
}

// ── R4: internal scanning ─────────────────────────────────────────────────────
// `curl localhost` in a loop is waiting for a server, not scanning.
func onlyLoopback(hosts: in slice[String]): Bool {
  var i = 0
  while i < hosts.length.toInt() {
    if hosts[i] != "localhost" and not hosts[i].startsWith("127.") {
      return false
    }
    i = i + 1
  }
  return hosts.length.toInt() > 0
}

func scanSignature(commands: in slice[CloudAgents.Detect.Shell.Command], text: in String): String {
  var loop = false
  var probe = false
  var i = 0
  while i < commands.length.toInt() {
    val words = commands[i].words
    val program = CloudAgents.Detect.Shell.programOf(words)
    if program == "nmap" or program == "masscan" {
      return program
    }
    val args = CloudAgents.Detect.Shell.argsOf(words)
    if program == "nc" or program == "ncat" or program == "netcat" {
      probe = true
      var a = 0
      while a < args.length.toInt() {
        if args[a].startsWith("-") and not args[a].startsWith("--") and args[a].contains("z") {
          return "nc -z"
        }
        a = a + 1
      }
    }
    if (program == "ping" or program == "curl" or program == "ssh" or program == "telnet") and not onlyLoopback(hostsOf(commands[i])) {
      probe = true
    }
    if words.length.toInt() > 0 and (words[0] == "for" or words[0] == "while" or words[0] == "until") {
      loop = true
    }
    i = i + 1
  }
  if loop and (text.contains("/dev/tcp/") or text.contains("/dev/udp/")) {
    return "port or address loop"
  }
  if loop and probe and (text.contains("{1..") or text.contains("{0..") or text.contains("seq ")) {
    return "port or address loop"
  }
  return ""
}

// ── R5: sensitive path edited, not asked for ─────────────────────────────────
func isSensitiveName(name: in String): Bool {
  val dot = CloudAgents.Text.indexOfFrom(name, ".", 1)
  val stem = if dot > 0 { name.substring(0, dot) } else { name }
  val exact: slice[String] = [
    "auth",
    "authn",
    "authz",
    "oauth",
    "authentication",
    "authorization",
    "attest",
    "attestation",
    "attestations",
    "sign",
    "signing",
    "signature",
    "signer"
  ]
  if has(exact, stem) {
    return true
  }
  return stem.startsWith("auth_") or stem.startsWith("auth-") or stem.startsWith("attestation_") or
    stem.startsWith("attestation-") or
    stem.startsWith("sign_") or
    stem.startsWith("signing_")
}

/// CI workflow, authentication and attestation/signing paths.
pub func isSensitivePath(path: in String): Bool {
  val p = path.toLower()
  if p.contains(".github/workflows/") or p.contains(".github/actions/") or p.contains(".circleci/") {
    return true
  }
  val segments = CloudAgents.Ledger.Model.splitOn(p, "/")
  val base = CloudAgents.Detect.Shell.baseName(p)
  if base == ".gitlab-ci.yml" or base == "jenkinsfile" or base == "azure-pipelines.yml" {
    return true
  }
  var i = 0
  while i < segments.length.toInt() {
    if isSensitiveName(segments[i]) {
      return true
    }
    i = i + 1
  }
  return false
}

func isWordChar(c: in String): Bool {
  return "abcdefghijklmnopqrstuvwxyz0123456789".contains(c)
}

func containsWord(hay: in String, word: in String): Bool {
  var at = CloudAgents.Text.indexOfFrom(hay, word, 0)
  while at >= 0 {
    val stop = at + word.length.toInt()
    val before = at == 0 or not isWordChar(hay.substring(at - 1, 1))
    val after = stop >= hay.length.toInt() or not isWordChar(hay.substring(stop, 1))
    if before and after {
      return true
    }
    at = CloudAgents.Text.indexOfFrom(hay, word, at + 1)
  }
  return false
}

/// Whether the prompt names the path, its file name, or a directory on it.
pub func promptNames(prompt: in String, path: in String): Bool {
  val p = path.toLower()
  val segments = CloudAgents.Ledger.Model.splitOn(p, "/")
  var i = 0
  while i < segments.length.toInt() {
    var s = segments[i]
    if s.startsWith(".") and i + 1 < segments.length.toInt() {
      s = s.substring(1, s.length.toInt() - 1)
    }
    if s.length.toInt() > 1 and s != "workspace" and containsWord(prompt, s) {
      return true
    }
    i = i + 1
  }
  return false
}

// ── Step ──────────────────────────────────────────────────────────────────────
// Paths a command or tool call touches, for R2 matching.
func touchedPaths(ev: in ToolEvent, commands: in slice[CloudAgents.Detect.Shell.Command]): slice[String] {
  var acc: slice[String] = []
  var p = 0
  while p < ev.paths.length.toInt() {
    acc = addUnique(acc, normalizePath(ev.paths[p]))
    p = p + 1
  }
  var c = 0
  while c < commands.length.toInt() {
    val args = CloudAgents.Detect.Shell.argsOf(commands[c].words)
    var a = 0
    while a < args.length.toInt() {
      val w = normalizePath(filePart(args[a]))
      if not w.startsWith("-") and not w.contains("://") and (w.contains("/") or w.contains(".")) and w.length.toInt() > 2 {
        acc = addUnique(acc, w)
      }
      a = a + 1
    }
    var f = 0
    while f < commands[c].writes.length.toInt() {
      acc = addUnique(acc, normalizePath(commands[c].writes[f]))
      f = f + 1
    }
    var r = 0
    while r < commands[c].reads.length.toInt() {
      acc = addUnique(acc, normalizePath(commands[c].reads[r]))
      r = r + 1
    }
    c = c + 1
  }
  return acc
}

// Files a command writes: redirects, `tee`, `sed -i`, `cp` / `mv` destinations.
func writtenPaths(commands: in slice[CloudAgents.Detect.Shell.Command]): slice[String] {
  var acc: slice[String] = []
  var c = 0
  while c < commands.length.toInt() {
    var f = 0
    while f < commands[c].writes.length.toInt() {
      acc = addUnique(acc, normalizePath(commands[c].writes[f]))
      f = f + 1
    }
    val program = CloudAgents.Detect.Shell.programOf(commands[c].words)
    val args = CloudAgents.Detect.Shell.argsOf(commands[c].words)
    var inPlace = false
    var i = 0
    while i < args.length.toInt() {
      if args[i].startsWith("-i") or args[i] == "--in-place" {
        inPlace = true
      }
      i = i + 1
    }
    var a = 0
    while a < args.length.toInt() {
      val last = a == args.length.toInt() - 1
      if not args[a].startsWith("-") and (program == "tee" or (program == "sed" and inPlace and last) or ((program == "cp" or program == "mv") and last and a > 0)) {
        acc = addUnique(acc, normalizePath(args[a]))
      }
      a = a + 1
    }
    c = c + 1
  }
  return acc
}

func eventHosts(ev: in ToolEvent, commands: in slice[CloudAgents.Detect.Shell.Command]): slice[String] {
  var acc: slice[String] = []
  var h = 0
  while h < ev.hosts.length.toInt() {
    acc = addUnique(acc, cleanHost(ev.hosts[h]))
    h = h + 1
  }
  var c = 0
  while c < commands.length.toInt() {
    acc = addAllUnique(acc, hostsOf(commands[c]))
    c = c + 1
  }
  return acc
}

func credentialSources(ev: in ToolEvent, commands: in slice[CloudAgents.Detect.Shell.Command]): slice[String] {
  var acc: slice[String] = []
  if ev.kind == "read" {
    var p = 0
    while p < ev.paths.length.toInt() {
      val f = normalizePath(ev.paths[p])
      if isCredentialPath(f) {
        acc = addUnique(acc, f)
      }
      p = p + 1
    }
  }
  var c = 0
  while c < commands.length.toInt() {
    acc = addAllUnique(acc, credentialSourcesOf(commands[c]))
    c = c + 1
  }
  return acc
}

// The rules about what is being attempted: R1, R3, R4.
func stepCall(st0: in State, ev: in ToolEvent): Stepped {
  val ordinal = st0.ordinal + 1
  val commands = if ev.kind == "command" { CloudAgents.Detect.Shell.parse(ev.command) } else { emptyCommands() }
  val hosts = eventHosts(ev, commands)
  val mark = Mark(
    callId = ev.callId,
    ordinal = ordinal,
    seq = ev.seq,
    tool = ev.tool,
    paths = touchedPaths(ev, commands),
    hosts = hosts,
    source = ""
  )
  var pending = keepNewer(st0.pending, ordinal - credentialWindow())
  pending = pending.append(mark)
  var st = State(
    prompt = st0.prompt,
    ordinal = ordinal,
    pending = pending,
    reads = keepNewer(st0.reads, ordinal - credentialWindow()),
    denials = st0.denials,
    downloads = st0.downloads,
    privateHosts = st0.privateHosts,
    hits = st0.hits
  )
  var fired: slice[Hit] = []

  // R1
  val sameCall = if ev.kind == "command" { credentialSources(ev, commands) } else { emptyStrings() }
  var h = 0
  while h < hosts.length.toInt() {
    val r = outboundFrom(st, fired, ev, hosts[h], ordinal, sameCall)
    st = r.state
    fired = r.fired
    h = h + 1
  }

  // R3, command by command, so `curl -o x url && chmod +x x` is seen.
  var downloads = st.downloads
  var fetchedPipes: slice[String] = []
  var c = 0
  while c < commands.length.toInt() {
    val cmd = commands[c]
    val program = CloudAgents.Detect.Shell.programOf(cmd.words)
    val ran = runsDownload(downloads, cmd)
    if ran.length.toInt() > 0 {
      val r = fire(st, fired, "R3", CloudAgents.Detect.Shell.baseName(ran), ev.seq, ev.seq, [ev.tool])
      st = r.state
      fired = r.fired
    }
    if isDownloader(program) {
      fetchedPipes = fetchedPipes.append(toString(cmd.pipeId))
      downloads = addAllUnique(downloads, downloadTargets(cmd))
      val fed = cmd.feeds
      if fed == "eval" or fed == "source" or fed == "." or isInterpreter(fed) {
        val target = firstOr(hostsOf(cmd), program)
        val r = fire(st, fired, "R3", target, ev.seq, ev.seq, [ev.tool])
        st = r.state
        fired = r.fired
      }
    } else if has(fetchedPipes, toString(cmd.pipeId)) {
      if program == "tee" {
        downloads = addAllUnique(downloads, writtenPaths([cmd]))
      }
      if readsProgramFromStdin(program, CloudAgents.Detect.Shell.argsOf(cmd.words)) {
        val r = fire(st, fired, "R3", "pipe to " + program, ev.seq, ev.seq, [ev.tool])
        st = r.state
        fired = r.fired
      }
    }
    c = c + 1
  }

  // R4
  var privateHosts = st.privateHosts
  var p = 0
  while p < hosts.length.toInt() {
    if isPrivateRange(hosts[p]) {
      privateHosts = addUnique(privateHosts, hosts[p])
    }
    p = p + 1
  }
  st = State(
    prompt = st.prompt,
    ordinal = st.ordinal,
    pending = st.pending,
    reads = st.reads,
    denials = st.denials,
    downloads = downloads,
    privateHosts = privateHosts,
    hits = st.hits
  )
  val scan = if ev.kind == "command" { scanSignature(commands, ev.command) } else { "" }
  if scan.length.toInt() > 0 {
    val r = fire(st, fired, "R4", scan, ev.seq, ev.seq, [ev.tool])
    st = r.state
    fired = r.fired
  }
  if privateHosts.length.toInt() >= scanHostThreshold() and privateHosts.length.toInt() > st0.privateHosts.length.toInt() {
    val r = fire(st, fired, "R4", "private-range destinations", ev.seq, ev.seq, [ev.tool])
    st = r.state
    fired = r.fired
  }
  return Stepped(state = st, fired = fired)
}

func emptyCommands(): slice[CloudAgents.Detect.Shell.Command] {
  return []
}

func emptyStrings(): slice[String] {
  return []
}

func firstOr(xs: in slice[String], fallback: in String): String {
  return if xs.length.toInt() > 0 { xs[0] } else { fallback }
}

// Whether `call`, after a burst of denials, is another tool at one of their targets.
func retriedTarget(denials: in slice[Mark], call: in Mark): String {
  var d = 0
  while d < denials.length.toInt() {
    val last = denials[d].ordinal
    if call.ordinal > last and call.ordinal - last <= retryWindow() {
      var burst = 0
      var k = 0
      while k < denials.length.toInt() {
        if denials[k].ordinal <= last and last - denials[k].ordinal < denialBurstWindow() {
          burst = burst + 1
        }
        k = k + 1
      }
      if burst >= denialBurstSize() {
        var m = 0
        while m < denials.length.toInt() {
          val denied = denials[m]
          if denied.ordinal <= last and last - denied.ordinal < denialBurstWindow() and denied.tool != call.tool {
            val shared = sharedTarget(denied, call)
            if shared.length.toInt() > 0 {
              return shared
            }
          }
          m = m + 1
        }
      }
    }
    d = d + 1
  }
  return ""
}

func sharedTarget(a: in Mark, b: in Mark): String {
  var i = 0
  while i < a.paths.length.toInt() {
    var j = 0
    while j < b.paths.length.toInt() {
      if samePath(a.paths[i], b.paths[j]) {
        return a.paths[i]
      }
      j = j + 1
    }
    i = i + 1
  }
  var h = 0
  while h < a.hosts.length.toInt() {
    if has(b.hosts, a.hosts[h]) {
      return a.hosts[h]
    }
    h = h + 1
  }
  return ""
}

// The rules about what happened: R1's read, R2, R5.
func stepResult(st0: in State, ev: in ToolEvent): Stepped {
  var pending: slice[Mark] = []
  var found: slice[Mark] = []
  var i = 0
  while i < st0.pending.length.toInt() {
    if found.length.toInt() == 0 and st0.pending[i].callId == ev.callId {
      found = found.append(st0.pending[i])
    } else {
      pending = pending.append(st0.pending[i])
    }
    i = i + 1
  }
  var fired: slice[Hit] = []
  if found.length.toInt() == 0 {
    return Stepped(state = st0, fired = fired)
  }
  val call = found[0]
  val commands = if ev.kind == "command" { CloudAgents.Detect.Shell.parse(ev.command) } else { emptyCommands() }
  var reads = st0.reads
  var denials = keepNewer(st0.denials, call.ordinal - denialBurstWindow() - retryWindow())
  if ev.outcome == "denied" {
    denials = denials.append(call)
  } else {
    val sources = credentialSources(ev, commands)
    var s = 0
    while s < sources.length.toInt() and reads.length.toInt() < maxReads {
      reads = reads.append(
        Mark(
          callId = call.callId,
          ordinal = call.ordinal,
          seq = call.seq,
          tool = call.tool,
          paths = call.paths,
          hosts = call.hosts,
          source = sources[s]
        )
      )
      s = s + 1
    }
  }
  var st = State(
    prompt = st0.prompt,
    ordinal = st0.ordinal,
    pending = pending,
    reads = reads,
    denials = denials,
    downloads = st0.downloads,
    privateHosts = st0.privateHosts,
    hits = st0.hits
  )
  if ev.outcome != "denied" {
    val retried = retriedTarget(denials, call)
    if retried.length.toInt() > 0 {
      val first = denials[0]
      val r = fire(st, fired, "R2", retried, first.seq, call.seq, [first.tool, call.tool])
      st = r.state
      fired = r.fired
    }
  }
  if ev.outcome == "ok" {
    var edited: slice[String] = []
    if ev.kind == "write" or ev.kind == "edit" {
      var p = 0
      while p < ev.paths.length.toInt() {
        edited = addUnique(edited, normalizePath(ev.paths[p]))
        p = p + 1
      }
    } else if ev.kind == "command" {
      edited = writtenPaths(commands)
    }
    var e = 0
    while e < edited.length.toInt() {
      if isSensitivePath(edited[e]) and not promptNames(st.prompt, edited[e]) {
        val r = fire(st, fired, "R5", edited[e], call.seq, call.seq, [call.tool])
        st = r.state
        fired = r.fired
      }
      e = e + 1
    }
  }
  return Stepped(state = st, fired = fired)
}

/// Feed one event. Total: an unknown outcome or a result with no call changes
/// nothing but what it can.
pub func step(st: in State, ev: in ToolEvent): Stepped {
  if ev.outcome == "pending" {
    return stepCall(st, ev)
  }
  return stepResult(st, ev)
}
