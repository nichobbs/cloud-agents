//! CloudAgents.Ledger.Redact — scrubs secrets out of ledger text before it is
//! stored (docs/claude-session-import.md §12). Imported findings quote and
//! paraphrase transcripts, and transcripts carry pasted tokens, environment
//! values and command output, so every free-text field is run through
//! `redactText` on ingest. A match is replaced with `[redacted:<kind>]`.
//!
//! The rules, in the order they apply at each word boundary:
//!   - PEM private key blocks (a pre-pass, since they span lines);
//!   - URL user info (`scheme://user:pass@host`, also a pre-pass);
//!   - prefixed tokens: GitHub (`ghp_` and friends, `github_pat_`), Anthropic
//!     (`sk-ant-`) and other `sk-` keys, this system's import tokens (`cai_`),
//!     AWS access key ids (`AKIA`/`ASIA` + 16);
//!   - `Bearer`/`Basic` credentials;
//!   - the value of a secret-named key (`API_KEY=…`, `"password": "…"`);
//!   - long high-entropy runs (32+ base64 characters, `/` included, mixing
//!     upper case, lower case and digits), except pure hex, `session_`/`cse_`
//!     ids and anything that looks like a path. That rule is skipped for file
//!     paths (`redactPath`).
//! Pure, and idempotent: redacting redacted text changes nothing.
package CloudAgents.Ledger.Redact

import Std.Core

val upperChars = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"

val lowerChars = "abcdefghijklmnopqrstuvwxyz"

val digitChars = "0123456789"

val hexChars = "0123456789abcdefABCDEF"

val marker = "[redacted:"

/// `s` with every secret replaced by a `[redacted:<kind>]` marker.
pub func redactText(s: in String): String {
  return redactWith(s, true).text
}

/// `redactText` for a file path: the high-entropy rule is skipped, since long
/// mixed-case path segments are common and not secret. Every other rule still
/// applies.
pub func redactPath(s: in String): String {
  return redactWith(s, false).text
}

/// The redacted text and, one entry per replacement, the kind of each marker
/// written (`github-token`, `secret`, ...). Counting hits here, rather than by
/// scanning the output for markers, keeps text that already contains a literal
/// marker from being miscounted.
pub record RedactResult {
  pub text: String
  pub kinds: slice[String]
}

pub func redactTextHits(s: in String): RedactResult {
  return redactWith(s, true)
}

/// `redactTextHits` without the high-entropy rule, for fields (a signature, an
/// id) where long mixed-case runs are structure, not secrets.
pub func redactTextHitsNoEntropy(s: in String): RedactResult {
  return redactWith(s, false)
}

func redactWith(s: in String, entropy: in Bool): RedactResult {
  val a = redactPem(s)
  val b = redactUrlCredentials(a.text)
  val c = redactTokens(b.text, entropy)
  return RedactResult(text = c.text, kinds = concatKinds(concatKinds(a.kinds, b.kinds), c.kinds))
}

func concatKinds(a: in slice[String], b: in slice[String]): slice[String] {
  var merged = a
  var i = 0
  while i < b.length.toInt() {
    merged = merged.append(b[i])
    i = i + 1
  }
  return merged
}

/// The kind named by a replacement that contains a marker, or "".
func kindOfReplacement(rep: in String): String {
  val at = indexFrom(rep, marker, 0)
  if at < 0 {
    return ""
  }
  val from = at + marker.length.toInt()
  val close = indexFrom(rep, "]", from)
  if close < 0 {
    return ""
  }
  return rep.substring(from, close - from)
}

@externInstance
@externTarget("System.String.ToLowerInvariant")
func lowerAscii(s: in String): String = ()

// ── Character classes ─────────────────────────────────────────────────────────
func charAt(s: in String, i: in Int): String {
  return s.substring(i, 1)
}

func isUpper(c: in String): Bool {
  return upperChars.contains(c)
}

func isLower(c: in String): Bool {
  return lowerChars.contains(c)
}

func isDigit(c: in String): Bool {
  return digitChars.contains(c)
}

func isAlnum(c: in String): Bool {
  return isUpper(c) or isLower(c) or isDigit(c)
}

/// Characters a key name or prefixed token is made of.
func isWordChar(c: in String): Bool {
  return isAlnum(c) or c == "_" or c == "-"
}

/// Characters a high-entropy run is made of: base64 (standard and URL-safe)
/// without `/`, so a path splits into segments.
func isRunChar(c: in String): Bool {
  return isWordChar(c) or c == "+" or c == "="
}

func isSpace(c: in String): Bool {
  return c == " " or c == "\t" or c == "\n" or c == "\r"
}

/// The end of a run of word characters starting at `from`.
func scanWord(s: in String, from: in Int): Int {
  var j = from
  while j < s.length.toInt() and isWordChar(charAt(s, j)) {
    j = j + 1
  }
  return j
}

func scanRun(s: in String, from: in Int): Int {
  var j = from
  while j < s.length.toInt() and isRunChar(charAt(s, j)) {
    j = j + 1
  }
  return j
}

func skipSpaces(s: in String, from: in Int): Int {
  var j = from
  while j < s.length.toInt() and (charAt(s, j) == " " or charAt(s, j) == "\t") {
    j = j + 1
  }
  return j
}

/// The first index of `sub` in `s` at or after `from`, or -1.
func indexFrom(s: in String, sub: in String, from: in Int): Int {
  val n = s.length.toInt()
  val m = sub.length.toInt()
  if m == 0 {
    return from
  }
  val first = charAt(sub, 0)
  var i = from
  while i + m <= n {
    if charAt(s, i) == first and s.substring(i, m) == sub {
      return i
    }
    i = i + 1
  }
  return -1
}

func startsAt(s: in String, i: in Int, prefix: in String): Bool {
  val m = prefix.length.toInt()
  return i >= 0 and i + m <= s.length.toInt() and s.substring(i, m) == prefix
}

// ── Pre-passes ───────────────────────────────────────────────────────────────
/// PEM private key blocks, BEGIN line through END line.
func redactPem(s: in String): RedactResult {
  var acc = ""
  var kinds: slice[String] = []
  var i = 0
  while i < s.length.toInt() {
    val begin = indexFrom(s, "-----BEGIN ", i)
    if begin < 0 {
      acc = acc + s.substring(i, s.length.toInt() - i)
      i = s.length.toInt()
    } else {
      val headerEnd = indexFrom(s, "-----", begin + 11)
      val header = if headerEnd < 0 then "" else s.substring(begin, headerEnd - begin)
      val endLine = if headerEnd < 0 then -1 else indexFrom(s, "-----END ", headerEnd + 5)
      val endClose = if endLine < 0 then -1 else indexFrom(s, "-----", endLine + 9)
      if header.contains("PRIVATE KEY") and endClose >= 0 {
        acc = acc + s.substring(i, begin - i) + marker + "private-key]"
        kinds = kinds.append("private-key")
        i = endClose + 5
      } else if header.contains("PRIVATE KEY") and s.length.toInt() - headerEnd - 5 >= 64 {
        // A block cut off before its END line (a truncated log line): the key
        // material runs to the end of the text, so redact to the end.
        acc = acc + s.substring(i, begin - i) + marker + "private-key]"
        kinds = kinds.append("private-key")
        i = s.length.toInt()
      } else {
        acc = acc + s.substring(i, begin + 11 - i)
        i = begin + 11
      }
    }
  }
  return RedactResult(text = acc, kinds = kinds)
}

/// `scheme://user:pass@host`: the user info, when it carries a password.
func redactUrlCredentials(s: in String): RedactResult {
  var acc = ""
  var kinds: slice[String] = []
  var i = 0
  while i < s.length.toInt() {
    val sep = indexFrom(s, "://", i)
    if sep < 0 {
      acc = acc + s.substring(i, s.length.toInt() - i)
      i = s.length.toInt()
    } else {
      val start = sep + 3
      var j = start
      var at = -1
      while j < s.length.toInt() and at < 0 and not isSpace(charAt(s, j)) and charAt(s, j) != "/" {
        if charAt(s, j) == "@" {
          at = j
        }
        j = j + 1
      }
      val userInfo = if at < 0 then "" else s.substring(start, at - start)
      if at > start and userInfo.contains(":") {
        acc = acc + s.substring(i, start - i) + marker + "credentials]"
        kinds = kinds.append("credentials")
        i = at
      } else {
        acc = acc + s.substring(i, start - i)
        i = start
      }
    }
  }
  return RedactResult(text = acc, kinds = kinds)
}

// ── Word rules ───────────────────────────────────────────────────────────────
/// A prefixed token kind and the fewest characters it needs after the prefix.
record Prefix {
  pub text: String
  pub kind: String
  pub minRest: Int
}

func prefixes(): slice[Prefix] {
  return [
    Prefix(text = "github_pat_", kind = "github-token", minRest = 20),
    Prefix(text = "ghp_", kind = "github-token", minRest = 20),
    Prefix(text = "gho_", kind = "github-token", minRest = 20),
    Prefix(text = "ghu_", kind = "github-token", minRest = 20),
    Prefix(text = "ghs_", kind = "github-token", minRest = 20),
    Prefix(text = "ghr_", kind = "github-token", minRest = 20),
    Prefix(text = "sk-ant-", kind = "anthropic-key", minRest = 20),
    Prefix(text = "sk-", kind = "api-key", minRest = 20),
    Prefix(text = "sk_live_", kind = "api-key", minRest = 16),
    Prefix(text = "sk_test_", kind = "api-key", minRest = 16),
    Prefix(text = "rk_live_", kind = "api-key", minRest = 16),
    Prefix(text = "cai_", kind = "import-token", minRest = 16)
  ]
}

/// A word-boundary match: the text it replaces up to `stop` (exclusive), and what replaces it.
record Match {
  pub stop: Int
  pub replacement: String
  /// For a high-entropy run judged to be a path: the index to which the
  /// high-entropy rule is not applied again (its inner segments are not runs of
  /// their own). -1 when not set.
  pub skip: Int
}

func noMatch(): Match {
  return Match(stop = -1, replacement = "", skip = -1)
}

func hit(stop: in Int, replacement: in String): Match {
  return Match(stop = stop, replacement = replacement, skip = -1)
}

func prefixedToken(s: in String, i: in Int): Match {
  val ps = prefixes()
  var k = 0
  while k < ps.length.toInt() {
    val p = ps[k]
    if startsAt(s, i, p.text) {
      val stop = scanWord(s, i + p.text.length.toInt())
      if stop - i - p.text.length.toInt() >= p.minRest {
        return hit(stop, marker + p.kind + "]")
      }
      return noMatch()
    }
    k = k + 1
  }
  return noMatch()
}

func awsKeyId(s: in String, i: in Int): Match {
  if not (startsAt(s, i, "AKIA") or startsAt(s, i, "ASIA")) {
    return noMatch()
  }
  var j = i + 4
  while j < s.length.toInt() and (isUpper(charAt(s, j)) or isDigit(charAt(s, j))) {
    j = j + 1
  }
  val boundary = j >= s.length.toInt() or not isWordChar(charAt(s, j))
  if j - i == 20 and boundary {
    return hit(j, marker + "aws-key-id]")
  }
  return noMatch()
}

/// Whether the text just before `i` is `Authorization:` (any case, optional space).
func afterAuthorizationHeader(s: in String, i: in Int): Bool {
  val from = if i > 24 { i - 24 } else { 0 }
  val before = lowerAscii(s.substring(from, i - from)).trimEnd()
  return before.endsWith("authorization:") or before.endsWith("authorization")
}

/// `Bearer xyz` / `Basic xyz` (and `token xyz` right after `Authorization:`):
/// the scheme is kept, the credential replaced.
func authScheme(s: in String, i: in Int): Match {
  val n = s.length.toInt()
  val head = lowerAscii(s.substring(i, if i + 7 <= n { 7 } else { n - i }))
  var scheme = ""
  if head.startsWith("bearer ") {
    scheme = s.substring(i, 6)
  } else if head.startsWith("basic ") {
    scheme = s.substring(i, 5)
  } else if head.startsWith("token ") and afterAuthorizationHeader(s, i) {
    scheme = s.substring(i, 5)
  } else {
    return noMatch()
  }
  val start = skipSpaces(s, i + scheme.length.toInt())
  if isMarkerAt(s, start) {
    return noMatch()
  }
  var j = start
  while j < s.length.toInt() and (isRunChar(charAt(s, j)) or charAt(s, j) == "." or charAt(s, j) == "/" or charAt(s, j) == "~") {
    j = j + 1
  }
  if j - start >= 8 {
    return hit(j, scheme + " " + marker + "credential]")
  }
  return noMatch()
}

/// A complete marker (`[redacted:<kind>]`, kind of word characters) starts at `i`.
func isMarkerAt(s: in String, i: in Int): Bool {
  if not startsAt(s, i, marker) {
    return false
  }
  var j = i + marker.length.toInt()
  val kindStart = j
  while j < s.length.toInt() and isWordChar(charAt(s, j)) {
    j = j + 1
  }
  return j > kindStart and j < s.length.toInt() and charAt(s, j) == "]"
}

func allDigitsOrColon(v: in String): Bool {
  var k = 0
  while k < v.length.toInt() {
    val c = charAt(v, k)
    if not (isDigit(c) or c == ":") {
      return false
    }
    k = k + 1
  }
  return true
}

/// Command-line credentials: `-u user:pass` / `--user user:pass` (the password
/// part), `--password value` / `--password=value` (the value).
func cliCredentials(s: in String, i: in Int): Match {
  var optEnd = -1
  var needsColon = false
  if startsAt(s, i, "--password ") or startsAt(s, i, "--password=") {
    optEnd = i + 11
  } else if startsAt(s, i, "--passwd ") or startsAt(s, i, "--passwd=") {
    optEnd = i + 9
  } else if startsAt(s, i, "--user ") {
    optEnd = i + 7
    needsColon = true
  } else if startsAt(s, i, "-u ") {
    optEnd = i + 3
    needsColon = true
  }
  if optEnd < 0 {
    return noMatch()
  }
  var p = skipSpaces(s, optEnd)
  var quote = ""
  if p < s.length.toInt() and (charAt(s, p) == "\"" or charAt(s, p) == "'") {
    quote = charAt(s, p)
    p = p + 1
  }
  var stop = p
  while stop < s.length.toInt() and (if quote == "" { not isSpace(charAt(s, stop)) } else { charAt(s, stop) != quote }) {
    stop = stop + 1
  }
  val value = s.substring(p, stop - p)
  if isMarkerAt(s, p) or isPlaceholderValue(value) {
    return noMatch()
  }
  if needsColon {
    val colon = indexFrom(value, ":", 0)
    if colon < 0 or colon + 1 >= value.length.toInt() or isPlaceholderValue(value.substring(colon + 1, value.length.toInt() - colon - 1)) {
      return noMatch()
    }
    // `docker run -u 1000:1000` / `sudo -u 0:0`: numeric uid:gid, not a credential.
    if allDigitsOrColon(value) {
      return noMatch()
    }
    return hit(stop, s.substring(i, p - i) + value.substring(0, colon + 1) + marker + "credentials]")
  }
  if value.length.toInt() < 4 {
    return noMatch()
  }
  return hit(stop, s.substring(i, p - i) + marker + "secret]")
}

/// Whether a key name says its value is secret. Matching on the name's ending
/// keeps `max_tokens` and `tokens_used` out while catching `GITHUB_TOKEN`,
/// `apiToken`, `client_secret` and the plurals `secrets` / `passwords` (a plain
/// `tokens` is left out: `max_tokens`-style counters end that way).
pub func isSecretKeyName(name: in String): Bool {
  val n = lowerAscii(name)
  val endings = ["token", "secret", "password", "passwd", "pwd", "apikey", "api_key", "api-key", "private_key", "access_key", "authorization", "credential", "credentials", "secrets", "passwords", "api_keys", "apikeys", "private_keys", "access_keys"]
  var i = 0
  while i < endings.length.toInt() {
    if n.endsWith(endings[i]) {
      return true
    }
    i = i + 1
  }
  return false
}

func isPlaceholderValue(v: in String): Bool {
  val l = lowerAscii(v)
  return l == "true" or l == "false" or l == "null" or l == "none" or l == "undefined" or l == "bearer" or l == "basic" or l == "token" or isMarkerAt(v, 0) and v.endsWith("]") and indexFrom(v, "]", 0) == v.length.toInt() - 1
}

/// `KEY=value`, `key: value`, `"key": "value"`: the value of a secret-named key.
func secretAssignment(s: in String, i: in Int): Match {
  val nameEnd = scanWord(s, i)
  if nameEnd == i or not isSecretKeyName(s.substring(i, nameEnd - i)) {
    return noMatch()
  }
  var p = nameEnd
  if p < s.length.toInt() and (charAt(s, p) == "\"" or charAt(s, p) == "'") {
    p = p + 1
  }
  p = skipSpaces(s, p)
  if p >= s.length.toInt() or not (charAt(s, p) == "=" or charAt(s, p) == ":") {
    return noMatch()
  }
  p = skipSpaces(s, p + 1)
  if p >= s.length.toInt() {
    return noMatch()
  }
  val q = charAt(s, p)
  var start = p
  var stop = p
  if q == "\"" or q == "'" {
    start = p + 1
    stop = start
    while stop < s.length.toInt() and charAt(s, stop) != q {
      stop = stop + 1
    }
  } else {
    while stop < s.length.toInt() and not isSpace(charAt(s, stop)) and not ",;}&)".contains(charAt(s, stop)) {
      stop = stop + 1
    }
  }
  val value = s.substring(start, stop - start)
  if value.length.toInt() < 4 or isPlaceholderValue(value) {
    return noMatch()
  }
  return hit(stop, s.substring(i, start - i) + marker + "secret]")
}

func isAllHex(run: in String): Bool {
  var i = 0
  while i < run.length.toInt() {
    val c = charAt(run, i)
    if not (hexChars.contains(c) or c == "-") {
      return false
    }
    i = i + 1
  }
  return true
}

/// Whether a `/`-separated segment reads like a path component: three or
/// more characters, all lower-case letters, `-` or `_` (`src`, `docs`,
/// `node_modules`). A random base64 segment that long is rarely all lower case.
func isPathWord(seg: in String): Bool {
  if seg.length.toInt() < 3 {
    return false
  }
  var k = 0
  while k < seg.length.toInt() {
    val c = charAt(seg, k)
    if not (isLower(c) or c == "-" or c == "_") {
      return false
    }
    k = k + 1
  }
  return true
}

/// Whether a `.` at `stop` starts a file extension (`.md`, `.ts`): a letter
/// or digit follows it. A `.` that ends a sentence is followed by a space, a
/// quote or nothing, so a secret at the end of a sentence still counts.
func extensionAt(s: in String, stop: in Int): Bool {
  return stop + 1 < s.length.toInt() and charAt(s, stop) == "." and isAlnum(charAt(s, stop + 1))
}

/// A path or host component that is never part of a secret: three or more
/// lower-case letters (`docs`, `api`, `com`), a segment shorter than three
/// characters, or a number.
func trivialSegment(seg: in String): Bool {
  if seg.length.toInt() < 3 or isPathWord(seg) {
    return true
  }
  var k = 0
  while k < seg.length.toInt() {
    if not isDigit(charAt(seg, k)) {
      return false
    }
    k = k + 1
  }
  return true
}

/// Whether a candidate run is a long mix of upper case, lower case and digits,
/// and not pure hex or a known id.
func entropyClass(run: in String): Bool {
  if run.length.toInt() < 32 or isAllHex(run) or run.startsWith("session_") or run.startsWith("cse_") {
    return false
  }
  var upper = false
  var lower = false
  var digit = false
  var k = 0
  while k < run.length.toInt() {
    val c = charAt(run, k)
    upper = upper or isUpper(c)
    lower = lower or isLower(c)
    digit = digit or isDigit(c)
    k = k + 1
  }
  return upper and lower and digit
}

/// A long run mixing upper case, lower case and digits. The run is made of
/// base64 characters including `/`, so a standard-base64 secret is judged
/// whole. A run with `/` first sheds the leading and trailing components that
/// are plainly path or host (`https://example.com/api/webhooks/123/` before a
/// webhook token, `docs/` before a pasted key): only what remains is judged, and
/// only that is replaced, so the surrounding path survives. A run that ends in
/// `/`, has an empty segment, is followed by a file extension, or sheds to
/// nothing is a path and is left alone. Accepted gaps, kept deliberately: pure
/// hex of any length (commit SHAs and content hashes are common in evidence; a
/// hex secret after a secret-named key is still caught by `secretAssignment`),
/// runs without all three character classes (for example lower-case base32
/// tokens), and a secret that is the first path segment of a directory listing
/// (`<secret>/`).
func highEntropy(s: in String, i: in Int): Match {
  var stop = i
  while stop < s.length.toInt() and (isRunChar(charAt(s, stop)) or charAt(s, stop) == "/") {
    stop = stop + 1
  }
  if stop - i < 32 {
    return noMatch()
  }
  val run = s.substring(i, stop - i)
  if not run.contains("/") {
    if entropyClass(run) {
      return hit(stop, marker + "high-entropy]")
    }
    return noMatch()
  }
  // A path: its inner segments are not runs of their own.
  val isPath = Match(stop = -1, replacement = "", skip = stop)
  if run.endsWith("/") or run.contains("//") or extensionAt(s, stop) {
    return isPath
  }
  val segs = run.split("/")
  var lo = 0
  while lo < segs.length.toInt() and trivialSegment(segs[lo]) {
    lo = lo + 1
  }
  var hi = segs.length.toInt()
  while hi > lo and trivialSegment(segs[hi - 1]) {
    hi = hi - 1
  }
  if lo >= hi {
    return isPath
  }
  var prefixLen = 0
  var k = 0
  while k < lo {
    prefixLen = prefixLen + segs[k].length.toInt() + 1
    k = k + 1
  }
  var midLen = 0
  k = lo
  while k < hi {
    midLen = midLen + segs[k].length.toInt()
    if k > lo {
      midLen = midLen + 1
    }
    k = k + 1
  }
  val mid = run.substring(prefixLen, midLen)
  if not entropyClass(mid) {
    return isPath
  }
  val suffixStart = prefixLen + midLen
  return hit(stop, run.substring(0, prefixLen) + marker + "high-entropy]" + run.substring(suffixStart, run.length.toInt() - suffixStart))
}

func firstMatch(s: in String, i: in Int, entropy: in Bool): Match {
  val pre = prefixedToken(s, i)
  if pre.stop >= 0 {
    return pre
  }
  val aws = awsKeyId(s, i)
  if aws.stop >= 0 {
    return aws
  }
  val auth = authScheme(s, i)
  if auth.stop >= 0 {
    return auth
  }
  val cli = cliCredentials(s, i)
  if cli.stop >= 0 {
    return cli
  }
  val assign = secretAssignment(s, i)
  if assign.stop >= 0 {
    return assign
  }
  if entropy {
    return highEntropy(s, i)
  }
  return noMatch()
}

func redactTokens(s: in String, entropy: in Bool): RedactResult {
  var acc = ""
  var kinds: slice[String] = []
  var copyFrom = 0
  var entropyFrom = 0
  var i = 0
  val n = s.length.toInt()
  while i < n {
    val boundary = i == 0 or not isRunChar(charAt(s, i - 1))
    // A word starts here; `-` is a word character, so options such as `-u` and `--password` qualify.
    if boundary and isRunChar(charAt(s, i)) and not startsAt(s, i - 1, marker) {
      val m = firstMatch(s, i, entropy and i >= entropyFrom)
      if m.stop >= 0 {
        acc = acc + s.substring(copyFrom, i - copyFrom) + m.replacement
        kinds = kinds.append(kindOfReplacement(m.replacement))
        i = m.stop
        copyFrom = i
      } else {
        if m.skip > entropyFrom {
          entropyFrom = m.skip
        }
        i = i + 1
      }
    } else {
      i = i + 1
    }
  }
  acc = acc + s.substring(copyFrom, n - copyFrom)
  return RedactResult(text = acc, kinds = kinds)
}

/// Whether `v` is a value that stands for no secret (`true`, `null`, an exact
/// `[redacted:<kind>]` marker, ...). Exposed for structure-aware callers that
/// redact a whole value by its key (CloudAgents.Capture.Redact).
pub func isPlaceholder(v: in String): Bool {
  return isPlaceholderValue(v)
}
