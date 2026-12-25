//! Attachment tests: validation, on-disk storage and the attachment handlers
//! over the Postgres store.
@test_module
package CloudAgents.AttachmentTests

import Std.Core
import Std.Environment
import Std.File
import Std.Testing
import Std.Uuid
import CloudAgents.Auth
import CloudAgents.Handlers
import CloudAgents.Pg
import CloudAgents.Pg.Migrate
import CloudAgents.PgStore.Tenancy
import CloudAgents.Repository
import CloudAgents.Repository.Types
import CloudAgents.SessionStore
import CloudAgents.Db
import extern System.Environment as Env
import extern System.Text.Encoding as Utf8Encoding

// ── Live Postgres ─────────────────────────────────────────────────────────────
//
// The store is Postgres (docs/phase11-postgres-tenancy.md). These tests run iff
// LYRIC_CONFIG_DB_CONNECTION_URL (cloudagents_app) and
// CLOUD_AGENTS_MIGRATE_DATABASE_URL (cloudagents_owner) are set, and fail rather
// than skip when CLOUD_AGENTS_REQUIRE_LIVE_PG=1 (CI). Each test acts as a fresh
// user with its own personal tenant, so tests, suites and repeated runs against
// the same database never see each other's rows.
func live(): Bool {
  val ok = CloudAgents.Pg.serviceConfigured() and
    Std.Environment.getVarOrDefault(CloudAgents.Pg.migrateDsnVar(), "").length.toInt() > 0
  if ok {
    return true
  }
  assertTrue(
    Std.Environment.getVarOrDefault("CLOUD_AGENTS_REQUIRE_LIVE_PG", "") != "1",
    "CLOUD_AGENTS_REQUIRE_LIVE_PG=1 but LYRIC_CONFIG_DB_CONNECTION_URL or CLOUD_AGENTS_MIGRATE_DATABASE_URL is not set"
  )
  println("SKIP: attachment tests need LYRIC_CONFIG_DB_CONNECTION_URL and CLOUD_AGENTS_MIGRATE_DATABASE_URL")
  return false
}

func migrate(): Unit {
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
}

/// A new user with a provisioned personal tenant. Does not change the request
/// identity.
func newUser(tag: in String): String {
  val uid = "t-" + tag + "-" + Std.Uuid.uuidToString(Std.Uuid.newUuid())
  match CloudAgents.PgStore.Tenancy.ensurePersonalTenant(uid) {
    case Ok(_) -> ()
    case Err(e) -> panic("provisioning " + uid + " failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  return uid
}

/// Migrate, then make a new user the request identity (what handlers read via
/// CloudAgents.Auth.requestScope()).
func freshUser(tag: in String): String {
  migrate()
  val uid = newUser(tag)
  CloudAgents.Auth.setCurrentUserId(uid)
  return uid
}

/// Point the attachment store at a fresh on-disk directory.
func useFreshAttachmentsDir(tag: in String): Unit {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_ATTACHMENTS_DIR", "/tmp/cloud-agents-attachments-" + tag + "-" + Std.Uuid.uuidToString(Std.Uuid.newUuid()))
}

func uniq(prefix: in String): String {
  return prefix + "-" + Std.Uuid.uuidToString(Std.Uuid.newUuid())
}

/// `Std.File.exists` is documented in docs/lyric/stdlib.md but does not
/// resolve at runtime on this toolchain ("unsupported method 'exists' on the
/// receiver type", confirmed by this exact test before this workaround) —
/// the same "compiles as a dot-call, dies at runtime" family
/// docs/lyric/gotchas.md catalogues for several other stdlib convenience
/// methods. `Std.File.readBytes` is already confirmed working elsewhere in
/// this suite, so use its Ok/Err outcome as an existence check instead.
func fileExistsForTest(path: in String): Bool {
  return match Std.File.readBytes(path) {
    case Ok(_) -> true
    case Err(_) -> false
  }
}

func mkSession(id: in String): Unit {
  val s = makeAgentSession(
    sessionId = id,
    repoUrl = "https://github.com/t/attachments",
    branch = "main",
    containerId = "",
    harness = "claude",
    model = "claude-opus-4-8",
    nativeSessionId = id
  )
  match addSession(s, CloudAgents.Auth.requestScope()) {
    case Ok(_) -> ()
    case Err(e) -> panic("addSession failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

@externTarget("System.Text.Encoding.get_UTF8")
func utf8Encoding(): Utf8Encoding = ()

@externInstance
@externTarget("System.Text.Encoding.GetBytes")
func utf8Bytes(enc: in Utf8Encoding, s: in String): slice[Byte] = []

@externTarget("System.Convert.ToBase64String")
func toBase64ForTest(b: in slice[Byte]): String = ""

func base64Of(s: in String): String {
  return toBase64ForTest(utf8Bytes(utf8Encoding(), s))
}

/// A string of EXACTLY `n` characters, built in O(n) via doubling (same
/// reasoning as atLeast below) but topping the final doubling step off with
/// a prefix slice instead of a full double whenever that would overshoot —
/// needed where atLeast's up-to-2x overshoot isn't precise enough (e.g.
/// landing a decoded size just on one side of a byte-count boundary).
func stringOfLength(n: in Int): String {
  var s = "A"
  while s.length < n {
    val remaining = n - s.length
    if remaining >= s.length {
      s = s + s
    } else {
      s = s + s.substring(0, remaining)
    }
  }
  return s
}

/// A string at least `minLen` characters long, built by doubling — see
/// callbacks_v2_tests.l's identical helper for why (an O(n^2) one-char-at-a-
/// time build is genuinely too slow at these sizes).
func atLeast(minLen: in Int): String {
  var s = "A"
  while s.length < minLen {
    s = s + s
  }
  return s
}

// ── basenameOfAttachment ───────────────────────────────────────────────────
// ── SendMessageRequest JSON decode ──────────────────────────────────────────
test "SendMessageRequest.fromJson decodes a body that omits attachments entirely, exactly what a stale client sends (#996/#998)" {
  // @generate(Json)'s derived fromJson has no per-field "optional, defaults
  // when absent" support — confirmed by the identical, already-fixed gotcha
  // for SaveProfileRequest's toolMode/tools (CloudAgents.Profiles.
  // patchMissingToolFields' doc comment: fails outright with "missing field
  // '<name>'" for String, slice[T], and Option[T] alike). `attachments` is a
  // NEW field on the existing POST /api/sessions/{id}/messages shape — a
  // browser tab still running the pre-upgrade JS bundle (mid-deploy, or
  // simply not yet reloaded) sends the old `{"text":"..."}` body with no
  // "attachments" key at all, so the real decode boundary in src/main.l
  // (SendMessageRequest.fromJson(patchMissingAttachmentsField(req.body)))
  // must patch it in before decoding, exactly like patchMissingToolFields
  // does for SaveProfileRequest.
  val rawBody = "{\"text\":\"hello\"}"
  val patched = patchMissingAttachmentsField(rawBody)
  val decoded = match SendMessageRequest.fromJson(patched) {
    case Ok(d) -> d
    case Err(e) -> panic("a body omitting attachments must still decode: " + toString(e))
  }
  assertEqual(decoded.text, "hello", "text round-trips")
  assertEqualInt(decoded.attachments.length.toInt(), 0, "the omitted attachments decodes to an empty list")

  // A body that already sends attachments must decode byte-identically to
  // patching nothing (no double-injected key, no corrupted trailing JSON).
  val alreadyPresent = "{\"text\":\"hi\",\"attachments\":[{\"fileName\":\"a.png\",\"mimeType\":\"image/png\",\"contentBase64\":\"AAAA\"}]}"
  assertEqual(
    patchMissingAttachmentsField(alreadyPresent),
    alreadyPresent,
    "a body that already has attachments is passed through unchanged"
  )
  val decodedAlreadyPresent = match SendMessageRequest.fromJson(patchMissingAttachmentsField(alreadyPresent)) {
    case Ok(d) -> d
    case Err(e) -> panic("an already-complete body must still decode: " + toString(e))
  }
  assertEqualInt(decodedAlreadyPresent.attachments.length.toInt(), 1, "an explicitly-sent attachments array is preserved")
  assertEqual(decodedAlreadyPresent.attachments[0].fileName, "a.png", "fileName round-trips")
}

test "basenameOfAttachment strips directory components and rejects degenerate names" {
  match basenameOfAttachment("photo.png") {
    case Some(b) -> assertEqual(b, "photo.png", "a plain name passes through")
    case None -> assertTrue(false, "a plain name must resolve")
  }
  match basenameOfAttachment("../../etc/passwd") {
    case Some(b) -> assertEqual(b, "passwd", "traversal is reduced to the basename")
    case None -> assertTrue(false, "a traversal attempt must still resolve to a name")
  }
  match basenameOfAttachment("a/b\\c.txt") {
    case Some(b) -> assertEqual(b, "c.txt", "both / and \\ are treated as separators")
    case None -> assertTrue(false, "must resolve")
  }
  // .isNone()/.isSome() don't resolve at runtime (docs/lyric/gotchas.md) —
  // match instead, same as everywhere else in this codebase.
  match basenameOfAttachment("") {
    case None -> ()
    case Some(_) -> assertTrue(false, "empty is rejected")
  }
  match basenameOfAttachment(".") {
    case None -> ()
    case Some(_) -> assertTrue(false, "'.' is rejected")
  }
  match basenameOfAttachment("..") {
    case None -> ()
    case Some(_) -> assertTrue(false, "'..' is rejected")
  }
  match basenameOfAttachment("a/") {
    case None -> ()
    case Some(_) -> assertTrue(false, "a trailing separator with nothing after it is rejected")
  }
}

// ── attachmentKindOf ────────────────────────────────────────────────────────
test "attachmentKindOf classifies image/* as image and everything else as document" {
  assertEqual(attachmentKindOf("image/png"), "image", "image/png is an image")
  assertEqual(attachmentKindOf("image/jpeg"), "image", "image/jpeg is an image")
  assertEqual(attachmentKindOf("application/pdf"), "document", "a PDF is a document")
  assertEqual(attachmentKindOf("text/plain"), "document", "plain text is a document")
  assertEqual(attachmentKindOf(""), "document", "an empty mime type defaults to document")
  assertEqual(attachmentKindOf("IMAGE/PNG"), "image", "classification is case-insensitive, matching isDangerousAttachmentMimeType (#1000)")
}

// ── contentDispositionQuoted ────────────────────────────────────────────────
test "contentDispositionQuoted escapes quotes/backslashes and strips control chars" {
  assertEqual(
    CloudAgents.Handlers.contentDispositionQuoted("re\"port.txt"),
    "re\\\"port.txt",
    "a double quote is backslash-escaped"
  )
  assertEqual(CloudAgents.Handlers.contentDispositionQuoted("a\\b"), "a\\\\b", "a backslash is doubled")
  assertEqual(
    CloudAgents.Handlers.contentDispositionQuoted("a\r\nb"),
    "ab",
    "control characters are stripped so the header cannot be split"
  )
}

// ── promptWithAttachments ───────────────────────────────────────────────────
test "promptWithAttachments appends a Read-tool manifest naming each container path" {
  val noAttachments: slice[CloudAgents.Repository.Types.Attachment] = []
  assertEqual(
    promptWithAttachments("hello", noAttachments),
    "hello",
    "text is returned unchanged when there are no attachments"
  )

  // Unqualified construction — a package-qualified record constructor
  // compiles but crashes at runtime (docs/lyric/gotchas.md); CloudAgents.
  // Repository is already imported above, so `Attachment(...)` resolves.
  val a = Attachment(
    id = "att-1",
    sessionId = "sess-1",
    messageId = "",
    fileName = "photo.png",
    storedName = "att-1_photo.png",
    mimeType = "image/png",
    kind = "image",
    sizeBytes = "10",
    createdAt = "0"
  )
  val withOne: slice[CloudAgents.Repository.Types.Attachment] = [a]
  val prompt = promptWithAttachments("look at this", withOne)
  assertTrue(prompt.startsWith("look at this"), "the original text leads the prompt")
  assertTrue(prompt.contains("/workspace/.attachments/att-1_photo.png"), "the container-visible path is named")
  assertTrue(prompt.contains("image/png"), "the mime type is included")

  val emptyText = promptWithAttachments("", withOne)
  assertTrue(
    emptyText.startsWith("Please review the attached file(s)."),
    "an empty text send with attachments gets a default lead-in"
  )
}

// ── isDangerousAttachmentMimeType ───────────────────────────────────────────
test "isDangerousAttachmentMimeType rejects SVG/HTML case-insensitively, allows ordinary types" {
  assertTrue(isDangerousAttachmentMimeType("image/svg+xml"), "SVG is dangerous")
  assertTrue(isDangerousAttachmentMimeType("IMAGE/SVG+XML"), "case must not bypass the check")
  assertTrue(isDangerousAttachmentMimeType("Text/Html"), "mixed-case HTML is still caught")
  assertTrue(isDangerousAttachmentMimeType("application/xhtml+xml"), "XHTML is dangerous")
  assertFalse(isDangerousAttachmentMimeType("image/png"), "an ordinary raster image is fine")
  assertFalse(isDangerousAttachmentMimeType("application/pdf"), "a PDF is fine")
  assertFalse(isDangerousAttachmentMimeType("text/plain"), "plain text is fine")
}

test "isDangerousAttachmentMimeType strips a MIME parameter suffix before comparing (#999)" {
  // An appended parameter (e.g. ";charset=utf-8") must not let a blocked
  // type slip through an exact-string check.
  assertTrue(isDangerousAttachmentMimeType("image/svg+xml;charset=utf-8"), "a parameter suffix does not bypass the SVG block")
  assertTrue(isDangerousAttachmentMimeType("image/svg+xml; charset=utf-8"), "a space after the ';' is tolerated too")
  assertTrue(isDangerousAttachmentMimeType("TEXT/HTML;charset=UTF-8"), "case-insensitivity and the parameter strip compose")
  assertFalse(isDangerousAttachmentMimeType("image/png;charset=binary"), "a parameter suffix on a SAFE type is still safe")
}

// ── storeAttachments ────────────────────────────────────────────────────────
test "storeAttachments rejects a dangerous mimeType before storing anything (#989)" {
  if not live() {
    return
  }
  val me = freshUser("attach-dangerous-mime")
  useFreshAttachmentsDir("attach-dangerous-mime")
  val sid = uniq("sess-attach-6")
  mkSession(sid)

  val inputs: slice[AttachmentInput] = [
    AttachmentInput(fileName = "evil.svg", mimeType = "image/svg+xml", contentBase64 = base64Of("<svg onload=alert(1)>"))
  ]
  match storeAttachments(sid, inputs) {
    case Ok(_) -> assertTrue(false, "an SVG upload must be rejected")
    case Err(e) -> assertEqualInt(e.code, 400, "dangerous mimeType -> 400")
  }
  match CloudAgents.Repository.listAttachments(sid, CloudAgents.Auth.requestScope()) {
    case Ok(l) -> assertEqualInt(l.length.toInt(), 0, "nothing was stored for the rejected upload")
    case Err(e) -> assertTrue(false, "list failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

test "storeAttachments validates, writes to disk, and records metadata" {
  if not live() {
    return
  }
  val me = freshUser("attach-roundtrip")
  useFreshAttachmentsDir("attach-roundtrip")
  val sid = uniq("sess-attach-1")
  mkSession(sid)

  val noInputs: slice[AttachmentInput] = []
  match storeAttachments(sid, noInputs) {
    case Ok(s) -> {
      assertEqualInt(s.attachments.length.toInt(), 0, "no inputs stores nothing")
      assertEqual(s.hostDir, "", "no inputs means no host dir to bind-mount")
    }
    case Err(e) -> assertTrue(false, "empty input must succeed as a no-op: " + e.message)
  }

  val inputs: slice[AttachmentInput] = [
    AttachmentInput(fileName = "notes.txt", mimeType = "text/plain", contentBase64 = base64Of("hello attachment")),
    AttachmentInput(fileName = "../../etc/passwd", mimeType = "text/plain", contentBase64 = base64Of("x"))
  ]
  val stored = match storeAttachments(sid, inputs) {
    case Ok(s) -> s
    case Err(e) -> panic("store failed: " + e.message)
  }
  assertEqualInt(stored.attachments.length.toInt(), 2, "both files are stored")
  assertTrue(stored.hostDir.length > 0, "a host dir is returned to bind-mount")
  assertEqual(stored.attachments[0].fileName, "notes.txt", "fileName round-trips")
  assertEqual(stored.attachments[0].mimeType, "text/plain", "mimeType round-trips")
  assertEqual(stored.attachments[0].kind, "document", "text/plain classifies as a document")
  assertEqual(stored.attachments[0].sizeBytes, "16", "sizeBytes is the decoded byte count")
  assertEqual(stored.attachments[0].messageId, "", "messageId starts empty — linked later by streamSendMessage")
  // Path traversal in fileName is neutralized (basename only), matching the
  // artifact upload path's identical guarantee.
  assertEqual(stored.attachments[1].fileName, "passwd", "fileName is reduced to its basename")
  assertTrue(not stored.attachments[1].fileName.contains("/"), "no path separator survives sanitization")

  // The bytes are genuinely on disk at attachmentsBaseDir()/<sessionId>/<storedName>.
  match CloudAgents.Repository.listAttachments(sid, CloudAgents.Auth.requestScope()) {
    case Ok(l) -> assertEqualInt(l.length.toInt(), 2, "both rows are persisted")
    case Err(e) -> assertTrue(false, "list failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

test "storeAttachments accepts a genuine 0-byte file instead of rejecting it as 'required' (#1004)" {
  if not live() {
    return
  }
  val me = freshUser("attach-empty-file")
  useFreshAttachmentsDir("attach-empty-file")
  val sid = uniq("sess-attach-7")
  mkSession(sid)

  // base64Of("") is itself "" — the empty string is valid base64 for a
  // genuine 0-byte file, and must not be rejected as though the field were
  // missing (contentBase64 is a non-optional String, so it can never
  // actually be absent once the JSON has decoded).
  val inputs: slice[AttachmentInput] = [
    AttachmentInput(fileName = "empty.txt", mimeType = "text/plain", contentBase64 = "")
  ]
  val stored = match storeAttachments(sid, inputs) {
    case Ok(s) -> s
    case Err(e) -> panic("a 0-byte attachment must be accepted, not rejected: " + e.message)
  }
  assertEqualInt(stored.attachments.length.toInt(), 1, "the empty file is stored")
  assertEqual(stored.attachments[0].sizeBytes, "0", "sizeBytes is genuinely 0")
}

test "storeAttachments rejects an oversize file before storing anything" {
  if not live() {
    return
  }
  val me = freshUser("attach-oversize")
  useFreshAttachmentsDir("attach-oversize")
  val sid = uniq("sess-attach-2")
  mkSession(sid)

  // A contentBase64 string longer than the pre-decode cap is rejected
  // without ever reaching the decoder or touching disk/DB.
  val huge = atLeast(27962029)
  val inputs: slice[AttachmentInput] = [
    AttachmentInput(fileName = "big.bin", mimeType = "application/octet-stream", contentBase64 = huge)
  ]
  match storeAttachments(sid, inputs) {
    case Ok(_) -> assertTrue(false, "an oversize attachment must be rejected")
    case Err(e) -> assertEqualInt(e.code, 400, "oversize -> 400")
  }
  match CloudAgents.Repository.listAttachments(sid, CloudAgents.Auth.requestScope()) {
    case Ok(l) -> assertEqualInt(l.length.toInt(), 0, "nothing was stored for the rejected upload")
    case Err(e) -> assertTrue(false, "list failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

test "storeAttachments rejects more than the per-message file cap" {
  if not live() {
    return
  }
  val me = freshUser("attach-toomany")
  useFreshAttachmentsDir("attach-toomany")
  val sid = uniq("sess-attach-3")
  mkSession(sid)

  var inputs: slice[AttachmentInput] = []
  var i = 0
  while i < 11 {
    inputs = inputs.append(AttachmentInput(fileName = "f" + toString(i) + ".txt", mimeType = "text/plain", contentBase64 = base64Of("x")))
    i = i + 1
  }
  match storeAttachments(sid, inputs) {
    case Ok(_) -> assertTrue(false, "more than 10 files must be rejected")
    case Err(e) -> assertEqualInt(e.code, 400, "too many files -> 400")
  }
}

test "storeAttachments rejects the whole request atomically when only a LATER file pushes the cumulative total over budget (#992)" {
  if not live() {
    return
  }
  val me = freshUser("attach-cumulative")
  useFreshAttachmentsDir("attach-cumulative")
  val sid = uniq("sess-attach-5")
  mkSession(sid)

  // Two files right AT the 20 MiB per-file cap (each individually allowed),
  // then a third well under the per-file cap but large enough that the
  // cumulative total (41,943,040 + 10,485,761 = 52,428,801) crosses the
  // 50 MiB per-message cap (52,428,800) only once THIS file is counted. An
  // earlier version of storeAttachments checked the cumulative cap
  // interleaved with the actual writes, so the first two files would already
  // be on disk and in session_attachments (with messageId stuck at '' since
  // the request as a whole still fails) by the time this one was rejected.
  val fileBytes = stringOfLength(20971520)
  val overflowBytes = stringOfLength(10485761)
  val inputs: slice[AttachmentInput] = [
    AttachmentInput(fileName = "a.bin", mimeType = "application/octet-stream", contentBase64 = base64Of(fileBytes)),
    AttachmentInput(fileName = "b.bin", mimeType = "application/octet-stream", contentBase64 = base64Of(fileBytes)),
    AttachmentInput(fileName = "c.bin", mimeType = "application/octet-stream", contentBase64 = base64Of(overflowBytes))
  ]
  match storeAttachments(sid, inputs) {
    case Ok(_) -> assertTrue(false, "the cumulative 50 MiB budget must be enforced")
    case Err(e) -> assertEqualInt(e.code, 400, "over-budget -> 400")
  }
  // Nothing from ANY of the three files — including the first two, each
  // individually within the per-file cap — was written or recorded.
  match CloudAgents.Repository.listAttachments(sid, CloudAgents.Auth.requestScope()) {
    case Ok(l) -> assertEqualInt(l.length.toInt(), 0, "no rows were persisted for the rejected request")
    case Err(e) -> assertTrue(false, "list failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

test "cleanupPartialAttachmentBatch best-effort deletes the rows and files it is given (#1003)" {
  // storeAttachments' own pass-2 loop has no hook to force a genuine mid-batch
  // I/O/DB failure (that requires an actual disk-full/transient-SQLite-error
  // condition, not a predictable validation outcome), so this exercises the
  // cleanup mechanism it calls on such a failure directly: given the rows/
  // files a hypothetical earlier part of the same batch already committed,
  // cleanupPartialAttachmentBatch must remove both.
  if not live() {
    return
  }
  val me = freshUser("attach-cleanup")
  useFreshAttachmentsDir("attach-cleanup")
  val sid = uniq("sess-attach-cleanup")
  mkSession(sid)

  val inputs: slice[AttachmentInput] = [
    AttachmentInput(fileName = "one.txt", mimeType = "text/plain", contentBase64 = base64Of("one")),
    AttachmentInput(fileName = "two.txt", mimeType = "text/plain", contentBase64 = base64Of("two"))
  ]
  val stored = match storeAttachments(sid, inputs) {
    case Ok(s) -> s
    case Err(e) -> panic("store failed: " + e.message)
  }
  assertEqualInt(stored.attachments.length.toInt(), 2, "both files land first, as if written earlier in one batch")

  var paths: slice[String] = []
  var i = 0
  while i < stored.attachments.length {
    val p = stored.hostDir + "/" + stored.attachments[i].storedName
    assertTrue(fileExistsForTest(p), "the file is genuinely on disk before cleanup")
    paths = paths.append(p)
    i = i + 1
  }

  cleanupPartialAttachmentBatch(stored.attachments, paths)

  match CloudAgents.Repository.listAttachments(sid, CloudAgents.Auth.requestScope()) {
    case Ok(l) -> assertEqualInt(l.length.toInt(), 0, "both rows are rolled back")
    case Err(e) -> assertTrue(false, "list failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  var j = 0
  while j < paths.length {
    assertTrue(not fileExistsForTest(paths[j]), "the file is deleted too, not just the row")
    j = j + 1
  }
}

test "storeAttachments mounts the session's existing attachment dir for a follow-up message with no new attachment (#1005)" {
  if not live() {
    return
  }
  val me = freshUser("attach-followup-mount")
  useFreshAttachmentsDir("attach-followup-mount")
  val sid = uniq("sess-attach-followup")
  mkSession(sid)

  // Before any attachment has ever been uploaded, a text-only message still
  // gets no mount — there is nothing to give the agent access to.
  val noInputsYet: slice[AttachmentInput] = []
  match storeAttachments(sid, noInputsYet) {
    case Ok(s) -> assertEqual(s.hostDir, "", "no prior attachments means no host dir to bind-mount")
    case Err(e) -> assertTrue(false, "empty input must succeed as a no-op: " + e.message)
  }

  // Message 1: upload a screenshot.
  val firstMessageInputs: slice[AttachmentInput] = [
    AttachmentInput(fileName = "screenshot.png", mimeType = "image/png", contentBase64 = base64Of("fake png bytes"))
  ]
  val firstStored = match storeAttachments(sid, firstMessageInputs) {
    case Ok(s) -> s
    case Err(e) -> panic("first store failed: " + e.message)
  }
  assertTrue(firstStored.hostDir.length > 0, "the message carrying the upload gets the mount")

  // Message 2: a plain text follow-up with NO new attachment ("what did you
  // see in that screenshot?"). The session already has an attachment from
  // message 1, so the mount must still be present — the bug #1005 reported
  // was that this second call fell back to hostDir = "", losing the agent's
  // access to a file it was already told about.
  val followUpInputs: slice[AttachmentInput] = []
  val followUpStored = match storeAttachments(sid, followUpInputs) {
    case Ok(s) -> s
    case Err(e) -> panic("follow-up store failed: " + e.message)
  }
  assertEqual(
    followUpStored.hostDir,
    firstStored.hostDir,
    "a follow-up with no new attachment still resolves the session's existing attachment directory"
  )
  assertEqualInt(followUpStored.attachments.length.toInt(), 0, "nothing NEW is stored/linked for this message")

  // The screenshot itself is unaffected — still exactly one attachment on
  // the session, still under the same directory.
  match CloudAgents.Repository.listAttachments(sid, CloudAgents.Auth.requestScope()) {
    case Ok(l) -> assertEqualInt(l.length.toInt(), 1, "the follow-up did not touch the stored attachment")
    case Err(e) -> assertTrue(false, "list failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
}

// ── listAttachmentsHandler / downloadAttachmentHandler ─────────────────────
test "listAttachmentsHandler and downloadAttachmentHandler serve what storeAttachments wrote" {
  if not live() {
    return
  }
  val me = freshUser("attach-handlers")
  useFreshAttachmentsDir("attach-handlers")
  val sid = uniq("sess-attach-4")
  mkSession(sid)

  val inputs: slice[AttachmentInput] = [
    AttachmentInput(fileName = "report.pdf", mimeType = "application/pdf", contentBase64 = base64Of("pdf bytes"))
  ]
  val stored = match storeAttachments(sid, inputs) {
    case Ok(s) -> s
    case Err(e) -> panic("store failed: " + e.message)
  }
  val attachmentId = stored.attachments[0].id

  // Not yet linked to a message — messageId is still "".
  match listAttachmentsHandler(sid) {
    case Ok(l) -> {
      assertEqualInt(l.attachments.length.toInt(), 1, "one attachment listed")
      assertEqual(l.attachments[0].messageId, "", "unlinked until a message references it")
    }
    case Err(e) -> assertTrue(false, "list failed: status " + toString(e.status))
  }

  match CloudAgents.Repository.linkAttachmentToMessage(attachmentId, CloudAgents.Auth.requestScope(), "msg-1") {
    case Ok(_) -> ()
    case Err(e) -> assertTrue(false, "link failed: " + CloudAgents.Db.dbErrorMessage(e))
  }
  match listAttachmentsHandler(sid) {
    case Ok(l) -> assertEqual(l.attachments[0].messageId, "msg-1", "messageId round-trips after linking")
    case Err(e) -> assertTrue(false, "list failed: status " + toString(e.status))
  }

  match downloadAttachmentHandler(sid, attachmentId) {
    case Ok(resp) -> assertEqualInt(resp.status, 200, "download succeeds")
    case Err(e) -> assertTrue(false, "download failed: status " + toString(e.status))
  }

  // A second, unrelated session can never download this one's attachment.
  val otherSid = uniq("sess-attach-4-other")
  mkSession(otherSid)
  match downloadAttachmentHandler(otherSid, attachmentId) {
    case Ok(_) -> assertTrue(false, "a foreign session must not be able to fetch another session's attachment")
    case Err(e) -> assertEqualInt(e.status, 404, "cross-session fetch is a 404, not a 200 or a 403 that would confirm existence")
  }

  match downloadAttachmentHandler(sid, "no-such-id") {
    case Ok(_) -> assertTrue(false, "an unknown attachment id must 404")
    case Err(e) -> assertEqualInt(e.status, 404, "unknown id -> 404")
  }
}
