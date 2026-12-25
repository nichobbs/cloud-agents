package CloudAgents.Handlers

import Std.Core
import CloudAgents.Pg
import Std.Collections
import Std.Errors
import Std.File
import Std.Json
import Web
import CloudAgents.Auth
import CloudAgents.Handoff
import CloudAgents.Harnesses
import CloudAgents.Ledger.Observer
import CloudAgents.Ledger.Store
import CloudAgents.Docker
import CloudAgents.Interactions
import CloudAgents.NetworkPolicy
import CloudAgents.Proxy
import CloudAgents.PgStore.Freezes
import CloudAgents.PgStore.RunModelTokens
import CloudAgents.RunModelTokens
import CloudAgents.Repository
import CloudAgents.Repository.Types
import CloudAgents.Ledger.Service
import CloudAgents.SessionStore
import CloudAgents.SessionStore.Types
import CloudAgents.Db
import CloudAgents.Streaming
import CloudAgents.Capture.Render
import CloudAgents.Spaces
import CloudAgents.Text
import CloudAgents.Webhooks
import Std.Uuid

pub func generateSessionId(): String {
  val u = Std.Uuid.newUuid()
  return Std.Uuid.uuidToString(u)
}

val maxPromptLen = 131072

val maxRepoUrlLen = 2048

val maxBranchLen = 255

val maxModelLen = 128

// ─── Chat attachments (uploads) ───────────────────────────────────────────────
//
// Bytes live on disk under CloudAgents.Repository.attachmentsBaseDir()/
// <sessionId>/<storedName> — never in the database, mirroring CloudAgents.Callbacks'
// report_artifact storage split. The per-file/per-message caps are enforced
// twice: a cheap pre-decode length check on the base64 text, then the
// authoritative check on the actual decoded byte count (non-standard base64
// padding can't be used to sneak past the first check) — same two-step
// CloudAgents.Callbacks.uploadArtifactHandler uses.
val maxAttachmentFileNameLen = 255

val maxAttachmentMimeTypeLen = 256

val maxAttachmentsPerMessage = 10

/// 20 MiB per file (chosen as a reasonable cap for images/scans/short PDFs
/// given uploads travel as base64 JSON in the request body).
val maxAttachmentBytes = 20971520

/// ceil(maxAttachmentBytes / 3) * 4 — the largest base64 text that could
/// possibly decode to <= maxAttachmentBytes, used as a cheap pre-decode
/// reject so an oversized upload never reaches the (comparatively expensive)
/// base64 decode at all. Mirrors CloudAgents.Callbacks.maxArtifactBase64Len's
/// reasoning.
val maxAttachmentBase64Len = 27962028

/// 50 MiB total across every attachment on one message.
val maxTotalAttachmentBytes = 52428800

// Bound to this package (not shared with CloudAgents.Callbacks' identical
// extern/helpers) per docs/lyric/gotchas.md: cross-package `pub val`/extern
// reuse has its own sharp edges, and this codebase's convention is small
// local duplication over a premature shared abstraction across unrelated
// packages (CloudAgents.Callbacks.basenameOf's own doc comment states this
// explicitly).
@externTarget("System.Convert.FromBase64String")
func decodeAttachmentBase64(s: in String): slice[Byte] = []

func tryDecodeAttachmentBytes(base64: in String): Result[slice[Byte], String] {
  return try {
    Ok(value = decodeAttachmentBase64(base64))
  } catch Bug as b {
    Err(error = "contentBase64 is not valid base64")
  }
}

/// `Std.File.delete` is documented in docs/lyric/stdlib.md but does not
/// resolve at runtime on this toolchain — `unsupported method 'delete' on
/// the receiver type (no matching user method, extern binding, or built-in
/// intrinsic)`, confirmed by cleanupPartialAttachmentBatch's own test before
/// this workaround. Same "compiles as a dot-call, dies at runtime" family
/// docs/lyric/gotchas.md catalogues for several other stdlib convenience
/// methods. Bind directly to the BCL method instead.
@externTarget("System.IO.File.Delete")
func externDeleteFile(path: in String): Unit = ()

/// Best-effort wrapper around externDeleteFile for
/// cleanupPartialAttachmentBatch (#1003): a failed delete (locked file,
/// permission error, already gone) must never propagate as an exception —
/// cleanup here is already best-effort by design, not a second point of
/// failure for the pass-2 error it's cleaning up after.
func bestEffortDeleteAttachmentFile(path: in String): Unit {
  try {
    externDeleteFile(path)
  } catch Bug as b {
    ()
  }
  return ()
}

/// The final path segment of `name`, defending against `../` traversal in a
/// client-supplied fileName. None for a result that is empty, '.', or '..' —
/// a name with no separator that would still resolve to a directory entry.
pub func basenameOfAttachment(name: in String): Option[String] {
  var lastSep = -1
  var i = 0
  while i < name.length {
    val c = name.substring(i, 1)
    if c == "/" or c == "\\" {
      lastSep = i
    }
    i = i + 1
  }
  val base = if lastSep < 0 { name } else { name.substring(lastSep + 1, name.length - lastSep - 1) }
  if base.length == 0 or base == "." or base == ".." {
    return None
  }
  return Some(value = base)
}

/// 'image' for an image/* mime type, else 'document' — the only two kinds
/// the composer distinguishes (images render as thumbnails, everything else
/// is a downloadable file chip; the agent's own Read tool handles both kinds
/// identically once the file is on disk).
pub func attachmentKindOf(mimeType: in String): String {
  // Case-insensitive, matching isDangerousAttachmentMimeType below (#1000)
  // — nothing about mimeType is guaranteed lowercase since it's entirely
  // client-supplied, so an "IMAGE/PNG" would otherwise misclassify as a
  // document.
  if asciiLowerAttachmentMimeType(mimeType).startsWith("image/") {
    return "image"
  }
  return "document"
}

/// The index of the last occurrence of a single-character `target` in `s`,
/// or -1 — mirrors CloudAgents.Profiles.lastIndexOfChar (duplicated per
/// docs/lyric/gotchas.md's cross-package reuse caveat). Only ever called on
/// a string already confirmed to parse as valid JSON, where the last '}' is
/// always that document's own outermost closing brace (see
/// patchMissingAttachmentsField's doc comment).
func lastIndexOfChar(s: in String, target: in String): Int {
  var i = s.length - 1
  while i >= 0 {
    if s.substring(i, 1) == target {
      return i
    }
    i = i - 1
  }
  return -1
}

/// `@generate(Json)`'s derived `fromJson` requires every field present in
/// the body — no per-field "optional, defaults to X when absent" support
/// (confirmed precedent: CloudAgents.Profiles.patchMissingToolFields, added
/// for the identical reason when `toolMode`/`tools` were appended to
/// SaveProfileRequest — its own doc comment records this failing outright
/// with "missing field '<name>'" for String, slice[T], and Option[T] alike).
/// `attachments` is a NEW field on the existing
/// `POST /api/sessions/{id}/messages` request shape — a browser tab still
/// running the pre-upgrade JS bundle (mid-deploy, or simply not yet
/// reloaded) sends the old `{"text":"..."}` body with no `"attachments"` key
/// at all, which would otherwise fail SendMessageRequest.fromJson and 400
/// every send from that tab until it reloads.
///
/// Patches `"attachments":[]` into the raw body BEFORE decoding, but only
/// when that key is actually absent (a body that already sends it — every
/// current-build client — is passed through byte-identical). Uses Std.Json's
/// real parser to detect absence (not a blind string search, which could
/// false-positive on a nested value that happens to contain the substring
/// `"attachments"`), then splices the addition in right before the body's
/// own closing '}' — safe because a string that already parsed successfully
/// as one JSON object always has its own outermost closing brace as the last
/// '}' character in the text (no valid JSON document has any unescaped '}'
/// after the true end of its root object, whitespace aside). Same technique
/// as patchMissingToolFields, simplified to one field.
pub func patchMissingAttachmentsField(body: in String): String {
  val doc = match Std.Json.tryParseJson(body) { case Ok(d) -> d; case Err(_) -> return body }
  defer {
    Std.Json.disposeJson(doc)
  }
  val root = Std.Json.rootElement(doc)
  match Std.Json.tryGetProperty(root, "attachments") {
    case Some(_) -> return body
    case None -> ()
  }
  val closeIdx = lastIndexOfChar(body, "}")
  if closeIdx < 0 {
    return body
  }
  return body.substring(0, closeIdx) + ",\"attachments\":[]" + body.substring(closeIdx, body.length - closeIdx)
}

/// Same technique and reason as `patchMissingAttachmentsField`, for the two
/// optional feature-space fields appended to CreateSessionRequest: a client
/// that predates them (or simply has no space) sends a body with no `spaceId`
/// / `area` key, which the derived decoder would reject (verified: without
/// this patch such a body fails to decode, see tests/spaces_handlers_tests.l).
/// Patches `"spaceId":""` and/or `"area":""` in only when the key is absent;
/// a body that already carries both is returned byte-identical.
pub func patchMissingSpaceFields(body: in String): String {
  val doc = match Std.Json.tryParseJson(body) { case Ok(d) -> d; case Err(_) -> return body }
  defer {
    Std.Json.disposeJson(doc)
  }
  val root = Std.Json.rootElement(doc)
  // Only an object can lack a key: `null`, an array, a string or a number is
  // returned unchanged so the decoder rejects it as a clean 400. (JsonValueKind
  // Object = 1.)
  if Std.Json.valueKind(root) != 1 {
    return body
  }
  var extra = ""
  match Std.Json.tryGetProperty(root, "spaceId") {
    case Some(_) -> ()
    case None -> { extra = extra + ",\"spaceId\":\"\"" }
  }
  match Std.Json.tryGetProperty(root, "area") {
    case Some(_) -> ()
    case None -> { extra = extra + ",\"area\":\"\"" }
  }
  if extra.length == 0 {
    return body
  }
  val closeIdx = lastIndexOfChar(body, "}")
  if closeIdx < 0 {
    return body
  }
  return body.substring(0, closeIdx) + extra + body.substring(closeIdx, body.length - closeIdx)
}

/// One ASCII letter, uppercase -> lowercase; anything else unchanged. An
/// explicit enumeration — matching this codebase's own `digitValue`
/// (`src/handlers/proxy.l`) precedent for character-level work — rather than
/// codepoint arithmetic: `String.toLowerCase()`/`.toUpperCase()` don't
/// resolve at runtime in the current Lyric toolchain (docs/lyric/gotchas.md),
/// and there's no confirmed-working codepoint-shift primitive in this
/// codebase to build a shorter version safely.
func lowerAsciiChar(c: in String): String {
  if c == "A" {
    return "a"
  }
  if c == "B" {
    return "b"
  }
  if c == "C" {
    return "c"
  }
  if c == "D" {
    return "d"
  }
  if c == "E" {
    return "e"
  }
  if c == "F" {
    return "f"
  }
  if c == "G" {
    return "g"
  }
  if c == "H" {
    return "h"
  }
  if c == "I" {
    return "i"
  }
  if c == "J" {
    return "j"
  }
  if c == "K" {
    return "k"
  }
  if c == "L" {
    return "l"
  }
  if c == "M" {
    return "m"
  }
  if c == "N" {
    return "n"
  }
  if c == "O" {
    return "o"
  }
  if c == "P" {
    return "p"
  }
  if c == "Q" {
    return "q"
  }
  if c == "R" {
    return "r"
  }
  if c == "S" {
    return "s"
  }
  if c == "T" {
    return "t"
  }
  if c == "U" {
    return "u"
  }
  if c == "V" {
    return "v"
  }
  if c == "W" {
    return "w"
  }
  if c == "X" {
    return "x"
  }
  if c == "Y" {
    return "y"
  }
  if c == "Z" {
    return "z"
  }
  return c
}

/// ASCII-lowercase, one character at a time via lowerAsciiChar above — the
/// mime types this feeds into are always ASCII, so that's the only
/// case-folding this needs.
func asciiLowerAttachmentMimeType(mimeType: in String): String {
  var lowered = ""
  var i = 0
  while i < mimeType.length {
    lowered = lowered + lowerAsciiChar(mimeType.substring(i, 1))
    i = i + 1
  }
  return lowered
}

/// Mime types capable of executing as active content when a browser
/// navigates directly to them (SVG scripts, HTML), rather than merely being
/// decoded as passive image/document bytes. `mimeType` is entirely
/// client-supplied and echoed straight back as the download response's
/// Content-Type; storing/serving one of these would let an uploaded file
/// execute script at this app's own origin the moment anyone opens it (a
/// stored-XSS vector) — reject it at upload time so it's never on disk or in
/// the database at all, the strongest of the defenses here (the download
/// route's `Content-Disposition: attachment` and the frontend's `download`
/// attribute on the image "view full size" link are the other two).
/// Case-insensitive: a mime type is conventionally lowercase, but nothing
/// stops a client sending `IMAGE/SVG+XML` to slip past a case-sensitive
/// check.
pub func isDangerousAttachmentMimeType(mimeType: in String): Bool {
  // Strip a MIME parameter suffix (e.g. "image/svg+xml; charset=utf-8")
  // before comparing — an exact match against the bare type alone lets a
  // trivially-appended parameter slip a blocked type past the check (#999),
  // since attachmentKindOf's own "image/" prefix test that decides how a
  // file gets rendered doesn't care about any suffix either.
  val semiIdx = CloudAgents.Text.indexOfFrom(mimeType, ";", 0)
  val bare = if semiIdx < 0 { mimeType } else { mimeType.substring(0, semiIdx) }
  val lower = asciiLowerAttachmentMimeType(bare.trim())
  return lower == "image/svg+xml" or lower == "text/html" or lower == "application/xhtml+xml"
}

// isHttpsUrl/isSafeRepoUrl/isBlockedRepoHost/isSafeBranchName/isKnownHarness/
// isSafeModelName are `pub` so CloudAgents.Jobs (docs/phase8-scheduling.md)
// can reuse the exact same repo/branch/harness/model validation
// createSession uses, including the SSRF blocklist, rather than duplicating
// this security-sensitive logic in a second package.
pub func isHttpsUrl(url: in String): Bool {
  // startsWith already handles a URL shorter than the prefix; no need to
  // hand-roll the length check + substring compare (#44).
  return url.startsWith("https://")
}

pub func isSafeRepoUrl(url: in String): Bool {
  if not CloudAgents.Text.withinMaxLength(url, maxRepoUrlLen) {
    return false
  }
  if url.contains(" ") or url.contains("\"") or url.contains("\\") {
    return false
  }
  return not CloudAgents.Text.containsControlChar(url)
}

/// Whether a repoUrl points at an internal/loopback/private host that the runner
/// must not `git clone` from (SSRF, #33). Reuses the webhook registration
/// blocklist — the same loopback/private/link-local + non-dotted-IP-literal
/// rules, already hardened against authority-parsing bypasses (#257/#260/#264/
/// #266) — rather than duplicating (and risking drift from) that logic. Assumes
/// the `https://` prefix is already verified (webhookHost parses from offset 8).
///
/// Also resolves the hostname and rejects it if any answer is loopback/
/// private/link-local/ULA/metadata (#300): the literal-string check above
/// only catches a repoUrl that IS an IP literal — a public DNS name an
/// attacker controls (e.g. resolving to 169.254.169.254) sailed straight
/// through it, and the actual SSRF happened later, at `git clone` time,
/// inside the session's Docker container. Unlike the webhook path the
/// literal blocklist is reused from, there is no secondary backstop here for
/// the common case: a profile that stores `'full'` gets an unrestricted bridge
/// network (see `createRunnerContainer` in docker_manager.l), and a
/// restricted session's proxy only denies private destinations once the clone
/// is already inside the container, so this is the control that rejects a
/// metadata-endpoint `repoUrl` up front.
/// `CloudAgents.NetworkPolicy.isBlockedResolvedHost`'s own doc comment
/// covers the residual TOCTOU/DNS-rebinding risk this still can't close.
pub func isBlockedRepoHost(url: in String): Bool {
  val host = CloudAgents.Webhooks.webhookHost(url)
  if CloudAgents.Webhooks.isBlockedWebhookHost(host) {
    return true
  }
  return CloudAgents.NetworkPolicy.isBlockedResolvedHost(host)
}

/// Git ref-name safety: rejects names git itself refuses, plus anything that
/// could be misread as a command-line option (leading '-').
pub func isSafeBranchName(branch: in String): Bool {
  if branch.length == 0 or not CloudAgents.Text.withinMaxLength(branch, maxBranchLen) {
    return false
  }
  if branch == "@" {
    return false // reserved ref name
  }
  if branch.startsWith("-") or branch.startsWith("/") or branch.endsWith("/") or branch.endsWith(".") or branch.endsWith(".lock") {
    return false
  }
  // No component may start with '.' (covers a leading '.' and 'x/.y').
  if branch.startsWith(".") or branch.contains("/.") {
    return false
  }
  if branch.contains(" ") or branch.contains("\"") or branch.contains("\\") or branch.contains("~") or branch.contains("^") or branch.contains(":") or branch.contains("?") or branch.contains("*") or branch.contains("[") or branch.contains("..") or branch.contains("@{") {
    return false
  }
  return not CloudAgents.Text.containsControlChar(branch)
}

pub func isSafeModelName(model: in String): Bool {
  if not CloudAgents.Text.withinMaxLength(model, maxModelLen) {
    return false
  }
  if model.contains(" ") or model.contains("\"") or model.contains("\\") or model.contains("{") or model.contains("}") {
    return false
  }
  return not CloudAgents.Text.containsControlChar(model)
}

pub func isKnownHarness(harness: in String): Bool {
  return CloudAgents.Harnesses.isSupportedHarness(harness)
}

@generate(Json)
pub record CreateSessionRequest {
  pub repoUrl: String
  pub branch: String
  pub harness: String
  pub model: String
  /// Optional (default ""): create the session inside this feature space.
  pub spaceId: String = ""
  /// Optional (default ""): the session's area in that space; required with spaceId.
  pub area: String = ""
}

@generate(Json)
pub record SetProfileRequest {
  pub profileId: String
}

@generate(Json)
pub record SessionProfileRef {
  pub profileId: String
}

@generate(Json)
pub record UpdateSessionRequest {
  pub model: String
}

@generate(Json)
pub record CreateSessionResponse {
  pub sessionId: String
}

@generate(Json)
pub record AttachmentInput {
  pub fileName: String
  pub mimeType: String
  /// Standard base64 (not URL-safe), matching CloudAgents.Callbacks.
  /// UploadArtifactRequest.contentBase64's convention.
  pub contentBase64: String
}

@generate(Json)
pub record SendMessageRequest {
  pub text: String
  pub attachments: slice[AttachmentInput]
}

@generate(Json)
pub record AttachmentSummary {
  pub id: String
  pub sessionId: String
  pub messageId: String
  pub fileName: String
  pub mimeType: String
  pub kind: String
  pub sizeBytes: String
  pub createdAt: String
}

@generate(Json)
pub record AttachmentListResponse {
  pub attachments: slice[AttachmentSummary]
}

func attachmentSummaryOf(a: in CloudAgents.Repository.Types.Attachment): AttachmentSummary {
  return AttachmentSummary(
    id = a.id,
    sessionId = a.sessionId,
    messageId = a.messageId,
    fileName = a.fileName,
    mimeType = a.mimeType,
    kind = a.kind,
    sizeBytes = a.sizeBytes,
    createdAt = a.createdAt
  )
}

/// A message's attachments, already validated and written to disk, plus the
/// host directory CloudAgents.Docker should bind-mount into the runner
/// container for this run (empty when there were no attachments — the
/// common case, so a plain text-only send never touches the filesystem or
/// gains an extra bind).
pub record StoredAttachments {
  pub attachments: slice[CloudAgents.Repository.Types.Attachment]
  pub hostDir: String
}

/// One fully-validated, base64-decoded attachment awaiting the actual disk
/// write — storeAttachments' pass-1 output, never returned to callers (pure
/// internal bookkeeping, so no `pub`).
record ValidatedAttachmentInput {
  fileName: String
  mimeType: String
  bytes: slice[Byte]
  sizeBytes: Int
}

/// storeAttachments' error shape — deliberately NOT Web.ApiError: this
/// streaming handler's pre-chunk failures are already all written directly
/// via writeStreamError(w, code, message) (see every other error path in
/// streamSendMessage below), so a small local (code, message) pair is all
/// the caller needs, with no assumption about Web.ApiError's own field
/// layout.
pub record StoreAttachmentsError {
  pub code: Int
  pub message: String
}

@generate(Json)
pub record AddRepoRequest {
  pub repoUrl: String
  pub branch: String
}

@generate(Json)
pub record BranchSessionRequest {
  pub messageId: String = ""
  pub branch: String = ""
}

/// Upper bound on repositories linked to one session, so the EXTRA_REPOS env
/// value passed to a container stays bounded.
val maxSessionRepos = 20

/// Create a persistent session workspace.
pub func createSession(req: in CreateSessionRequest): Result[CreateSessionResponse, Web.ApiError] {
  if req.repoUrl.length == 0 {
    return Err(Web.badRequest("repoUrl is required"))
  }
  if not isHttpsUrl(req.repoUrl) {
    return Err(Web.badRequest("repoUrl must use the https:// scheme"))
  }
  if not isSafeRepoUrl(req.repoUrl) {
    return Err(Web.badRequest("repoUrl contains invalid characters or is too long"))
  }
  // Reject internal/loopback/private targets before the runner clones the repo
  // (SSRF, #33). isHttpsUrl above guarantees the prefix webhookHost expects.
  if isBlockedRepoHost(req.repoUrl) {
    return Err(Web.badRequest("repoUrl must not point at an internal, loopback, or private host"))
  }
  if req.branch.length == 0 {
    return Err(Web.badRequest("branch is required"))
  }
  if not isSafeBranchName(req.branch) {
    return Err(Web.badRequest("branch is not a valid git branch name"))
  }
  // A hand-off token (docs/handoff-token.md) may only start a session on an `rf/<ticket-key>-<slug>`
  // branch and never inside a feature space (a space's membership is a user's, and a token is none).
  if CloudAgents.Auth.currentHandoffTokenId().length > 0 {
    val branchProblem = CloudAgents.Handoff.branchProblem(req.branch)
    if branchProblem.length > 0 {
      return Err(Web.badRequest(branchProblem))
    }
    if req.spaceId.length > 0 or req.area.length > 0 {
      return Err(Web.badRequest("a hand-off token cannot create a session in a feature space"))
    }
  }
  if req.harness.length > 0 and not isKnownHarness(req.harness) {
    return Err(Web.badRequest("harness must be one of: " + CloudAgents.Harnesses.harnessIdsText()))
  }
  if not isSafeModelName(req.model) {
    return Err(Web.badRequest("model contains invalid characters or is too long"))
  }

  // Feature-space plan gate. After the existing validation and before any row
  // exists (the container only starts at send time), so a refused request
  // leaves no session. A request without spaceId never reaches the spaces store.
  val inSpace = req.spaceId.length > 0
  if inSpace {
    CloudAgents.Spaces.spaceGateForNewSession(req.spaceId, req.area)?
  } else {
    if req.area.length > 0 {
      return Err(Web.badRequest("area requires spaceId"))
    }
  }
  val sessionId = generateSessionId()
  val harness = if req.harness.length == 0 { "claude" } else { req.harness }
  // CLOUD_AGENTS_ENABLED_HARNESSES (#523) was UI-only — nothing server-side
  // enforced it at session-creation time, so bypassing the frontend picker
  // still reached createRunnerContainer with a harness this deployment never
  // built a runner image for, only to fail later with an opaque Docker
  // "image not found" instead of a clean 400 (#560). Checked on the
  // RESOLVED harness (after the empty -> "claude" default above), not just
  // an explicitly-requested one, so a deployment that disables the default
  // harness itself is covered too.
  if not CloudAgents.Proxy.isHarnessEnabled(harness) {
    return Err(Web.badRequest("harness '" + harness + "' is not enabled on this deployment"))
  }
  val model = if req.model.length == 0 { CloudAgents.SessionStore.defaultModelForHarness(harness) } else { req.model }
  val session = makeAgentSession(
    sessionId = sessionId,
    repoUrl = req.repoUrl,
    branch = req.branch,
    containerId = "",
    harness = harness,
    model = model,
    nativeSessionId = sessionId
  )  // pre-assigned so every run gets a stable resume ID

  match addSession(session, CloudAgents.Auth.requestScope()) {
    case Ok(_) -> ()
    case Err(e) -> return Err(Web.internalError("failed to persist session: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  if inSpace {
    // Same request: attach right after the row exists. A failure here must not
    // be reported as success, so remove the half-created row (best effort; the
    // row is the caller's own and unattached, never a runnable session).
    match CloudAgents.Spaces.attachNewSession(req.spaceId, sessionId, req.area) {
      case Ok(_) -> ()
      case Err(e) -> {
        match CloudAgents.SessionStore.deleteSessionRecord(sessionId, CloudAgents.Auth.requestScope()) {
          case Ok(_) -> ()
          case Err(_) -> println("WARN: could not remove unattached session " + sessionId)
        }
        return Err(e)
      }
    }
  }
  return Ok(CreateSessionResponse(sessionId = sessionId))
}

/// `GET /api/sessions/{id}`: one of the caller's sessions, without its infrastructure handles
/// (container and native session ids): enough to tell whether a run is going (`status`). 404 for
/// an unknown or foreign session, like every other session sub-resource.
pub func getSessionHandler(id: in String): Result[String, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  match CloudAgents.SessionStore.getSession(id, CloudAgents.Auth.requestScope()) {
    case Ok(Some(s)) -> {
      val archived = if s.isArchived == "1" then "true" else "false"
      return Ok(
        value = "{\"sessionId\":\"" + CloudAgents.SessionStore.jsonEscapeField(s.sessionId) + "\",\"repoUrl\":\"" +
          CloudAgents.SessionStore.jsonEscapeField(s.repoUrl) +
          "\",\"branch\":\"" +
          CloudAgents.SessionStore.jsonEscapeField(s.branch) +
          "\",\"harness\":\"" +
          CloudAgents.SessionStore.jsonEscapeField(s.harness) +
          "\",\"model\":\"" +
          CloudAgents.SessionStore.jsonEscapeField(s.model) +
          "\",\"status\":\"" +
          CloudAgents.SessionStore.jsonEscapeField(s.status) +
          "\",\"isArchived\":" +
          archived +
          "}"
      )
    }
    case Ok(None) -> return Err(Web.notFound("Session not found"))
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
}

/// Branch an existing session from a specified message turn into a new child session (thread).
pub func branchSession(
  parentSessionId: in String, req: in BranchSessionRequest
): Result[CreateSessionResponse, Web.ApiError] {
  if parentSessionId.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  if req.branch.length > 0 and not isSafeBranchName(req.branch) {
    return Err(Web.badRequest("branch is not a valid git branch name"))
  }
  val userId = CloudAgents.Auth.currentUserId()
  val newSessionId = generateSessionId()

  match CloudAgents.Repository.branchSession(parentSessionId, req.messageId, newSessionId, CloudAgents.Pg.personalScope(userId), req.branch) {
    case Ok(_) -> return Ok(CreateSessionResponse(sessionId = newSessionId))
    case Err(e) -> {
      val msg = CloudAgents.Db.dbErrorMessage(e)
      if msg == "parent session not found or not owned by user" {
        return Err(Web.notFound("Session not found"))
      }
      if msg == "forked message not found" or msg == "forked message does not belong to parent session" {
        return Err(Web.badRequest(msg))
      }
      return Err(Web.internalError("failed to branch session: " + msg))
    }
  }
}

/// Attach a profile to a session (or clear it with an empty profileId). The
/// profile governs credential injection and network access on the session's
/// runs, and pins the harness if it sets one (applied at send time). Kept
/// separate from session creation so existing create-session clients are
/// unaffected and a session's profile can be changed later.
pub func setSessionProfileHandler(id: in String, req: in SetProfileRequest): Result[Unit, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val userId = CloudAgents.Auth.currentUserId()
  // The session must exist and be owned by the caller.
  match getSession(id, CloudAgents.Auth.requestScope()) {
    case Ok(Some(_)) -> ()
    case Ok(None) -> return Err(Web.notFound("Session not found"))
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  // A non-empty profile must exist and be owned by the caller.
  if req.profileId.length > 0 {
    match CloudAgents.Repository.getProfile(req.profileId, CloudAgents.Pg.personalScope(userId)) {
      case Ok(Some(_)) -> ()
      case Ok(None) -> return Err(Web.badRequest("profileId does not reference a known profile"))
      case Err(e) -> return Err(Web.internalError("profile lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
    }
  }
  match CloudAgents.SessionStore.setSessionProfile(id, CloudAgents.Auth.requestScope(), req.profileId) {
    case Ok(_) -> return Ok(())
    case Err(e) -> return Err(Web.internalError("failed to attach profile: " + CloudAgents.Db.dbErrorMessage(e)))
  }
}

/// The profile currently attached to a session ("" when none). Lets the UI
/// reflect the stored profile — the session list projection doesn't carry it.
/// 404 for an unknown/foreign session (#270).
pub func getSessionProfileHandler(id: in String): Result[SessionProfileRef, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  match CloudAgents.SessionStore.sessionProfileId(id, CloudAgents.Auth.requestScope()) {
    case Ok(Some(pid)) -> return Ok(SessionProfileRef(profileId = pid))
    case Ok(None) -> return Err(Web.notFound("Session not found"))
    case Err(e) -> return Err(Web.internalError("session profile lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
}

/// List every stored session as `{"sessions":[...]}`. Lets a client rebuild
/// its session list after local state is lost (new browser, cleared storage)
/// instead of stranding server-side sessions forever. The projection —
/// including status/createdAt/lastMessageAt, excluding infrastructure handles
/// (containerId, nativeSessionId) — is built in CloudAgents.SessionStore,
/// where the raw rows with those bookkeeping columns are visible.
pub func listSessions(): Result[String, Web.ApiError] {
  match CloudAgents.SessionStore.sessionSummariesJson(CloudAgents.Auth.requestScope()) {
    case Ok(json) -> return Ok(value = json)
    case Err(e) -> return Err(Web.internalError("failed to list sessions: " + CloudAgents.Db.dbErrorMessage(e)))
  }
}

// ── Linked repositories (multi-repo sessions) ────────────────────────────────
//
// A session may have additional repositories linked beyond its primary repo, so
// an agent can work across several checkouts in one run. These handlers touch
// only CloudAgents.Repository + CloudAgents.SessionStore (no CloudAgents.Docker),
// so — unlike sendMessage — they can be invoked directly from the test harness.
/// The extra repositories linked to a session (beyond its primary repo). 404
/// for an unknown/foreign session, consistent with the other session
/// sub-resource endpoints.
pub func listSessionReposHandler(id: in String): Result[SessionRepoList, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  match getSession(id, CloudAgents.Auth.requestScope()) {
    case Ok(Some(_)) -> ()
    case Ok(None) -> return Err(Web.notFound("Session not found"))
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  match CloudAgents.Repository.listSessionRepos(id, CloudAgents.Auth.requestScope()) {
    case Ok(repos) -> return Ok(SessionRepoList(repos = repos))
    case Err(e) -> return Err(Web.internalError("failed to list linked repositories: " + CloudAgents.Db.dbErrorMessage(e)))
  }
}

/// Link an additional repository to a session. Same URL / host / branch
/// validation as session creation, except the branch may be empty (meaning the
/// repo's default branch). 404 unknown session; 400 invalid input, duplicate,
/// or over the per-session cap.
pub func addSessionRepoHandler(id: in String, req: in AddRepoRequest): Result[SessionRepo, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  if req.repoUrl.length == 0 {
    return Err(Web.badRequest("repoUrl is required"))
  }
  if not isHttpsUrl(req.repoUrl) {
    return Err(Web.badRequest("repoUrl must use the https:// scheme"))
  }
  if not isSafeRepoUrl(req.repoUrl) {
    return Err(Web.badRequest("repoUrl contains invalid characters or is too long"))
  }
  // Reject internal/loopback/private targets before the runner ever clones the
  // repo (SSRF, #33), exactly as createSession does for the primary repo.
  if isBlockedRepoHost(req.repoUrl) {
    return Err(Web.badRequest("repoUrl must not point at an internal, loopback, or private host"))
  }
  // Branch is optional for a linked repo: empty means the repo's default
  // branch (the entrypoint clones without --branch). A non-empty branch must
  // still be a valid git ref name.
  if req.branch.length > 0 and not isSafeBranchName(req.branch) {
    return Err(Web.badRequest("branch is not a valid git branch name"))
  }
  // A '|' would corrupt the "url|branch" packing these linked repos travel in
  // (EXTRA_REPOS) — unlike the primary repo, which rides its own REPO_URL /
  // BRANCH env vars — so reject it here specifically. The general validators
  // above don't cover it because it's only a delimiter in this one encoding.
  if req.repoUrl.contains("|") {
    return Err(Web.badRequest("repoUrl must not contain the '|' character"))
  }
  if req.branch.contains("|") {
    return Err(Web.badRequest("branch must not contain the '|' character"))
  }
  // The session must exist and be owned by the caller (getSession is owner-scoped).
  match getSession(id, CloudAgents.Auth.requestScope()) {
    case Ok(Some(_)) -> ()
    case Ok(None) -> return Err(Web.notFound("Session not found"))
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  // Cap the number of linked repos (keeps the EXTRA_REPOS env bounded).
  match CloudAgents.Repository.countSessionRepos(id, CloudAgents.Auth.requestScope()) {
    case Ok(n) -> if n >= maxSessionRepos {
      return Err(Web.badRequest("too many linked repositories (max " + toString(maxSessionRepos) + ")"))
    }
    case Err(e) -> return Err(Web.internalError("failed to count linked repositories: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  // Refuse a duplicate URL so a repo is never cloned twice into the workspace.
  match CloudAgents.Repository.sessionRepoUrlExists(id, CloudAgents.Auth.requestScope(), req.repoUrl) {
    case Ok(exists) -> if exists { return Err(Web.badRequest("repository already linked to this session")) }
    case Err(e) -> return Err(Web.internalError("failed to check linked repositories: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  match CloudAgents.Repository.addSessionRepo(id, CloudAgents.Auth.requestScope(), req.repoUrl, req.branch) {
    case Ok(repo) -> return Ok(repo)
    case Err(e) -> return Err(Web.internalError("failed to link repository: " + CloudAgents.Db.dbErrorMessage(e)))
  }
}

/// Unlink a repository from a session. 404 for an unknown session or an unknown
/// repo id under it.
pub func deleteSessionRepoHandler(id: in String, repoId: in String): Result[Unit, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  if repoId.length == 0 {
    return Err(Web.badRequest("repo id is required"))
  }
  match getSession(id, CloudAgents.Auth.requestScope()) {
    case Ok(Some(_)) -> ()
    case Ok(None) -> return Err(Web.notFound("Session not found"))
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  match CloudAgents.Repository.deleteSessionRepo(id, CloudAgents.Auth.requestScope(), repoId) {
    case Ok(n) -> {
      if n > 0 {
        return Ok(())
      }
      return Err(Web.notFound("Linked repository not found"))
    }
    case Err(e) -> return Err(Web.internalError("failed to unlink repository: " + CloudAgents.Db.dbErrorMessage(e)))
  }
}

/// Build the EXTRA_REPOS env value from a session's linked repos: one
/// `url|branch` entry per repo, space-separated. Values are pre-validated at
/// link time (no spaces, quotes, or backslashes in a URL; git-ref-safe
/// branches), so neither the space separators nor the '|' delimiter can ever
/// appear inside a value — the entrypoint splits on them unambiguously. An
/// empty branch is emitted as `url|`, which the entrypoint reads as "clone the
/// default branch". pub so the formatting can be tested without invoking the
/// Docker-referencing send path.
pub func extraReposEnvValue(repos: in slice[CloudAgents.Repository.SessionRepo]): String {
  var acc = ""
  var i = 0
  while i < repos.length {
    if i > 0 {
      acc = acc + " "
    }
    acc = acc + repos[i].repoUrl + "|" + repos[i].branch
    i = i + 1
  }
  return acc
}

/// Write a pre-stream error as a normal (non-streamed) HTTP response: a status
/// code + JSON body, committed before any SSE chunk. Used for validation and
/// lookup failures the client should see as a real 4xx/5xx (the frontend's
/// api.sendMessage throws on a non-2xx, exactly as it did for the old buffered
/// handler). Safe only before the first writeChunk — once output has streamed,
/// the 200/headers are already on the wire.
pub func writeStreamError(w: in Web.ResponseWriter, code: in Int, msg: in String): Unit {
  Web.writeStatus(w, code)
  Web.writeHeader(w, "Content-Type", "application/json")
  val _ = Web.writeChunk(w, "{\"error\":\"" + CloudAgents.Streaming.jsonEscape(msg) + "\"}")
  return ()
}

/// Whether `text` is over streamSendMessage's prompt-length cap (#334). pub +
/// pure so the exact cap enforcement can be tested directly: streamSendMessage
/// itself calls CloudAgents.Docker.streamSessionMessage further down and so
/// cannot be invoked from the test harness at all (docs/lyric/gotchas.md — a
/// @test_module can't invoke a function that reaches an async-bearing
/// package), the same reason cancelRun/getRunOutput have no direct test (see
/// tests/session_tests.l). Thin wrapper over CloudAgents.Text.withinMaxByteLength
/// (already generically tested in tests/text_tests.l) so the maxPromptLen
/// constant itself — the thing a future refactor could accidentally remove or
/// raise — is what's actually pinned by a test using this function. Byte, not
/// char, length: maxPromptLen bounds actual payload/storage size (memory
/// pressure), and a char-count check alone lets a multi-byte-heavy payload
/// (CJK, emoji) land up to ~4x over the stated budget (#64).
pub func promptExceedsMaxLength(text: in String): Bool {
  return not CloudAgents.Text.withinMaxByteLength(text, maxPromptLen)
}

/// storeAttachments' behavior when the CURRENT message carries no new
/// attachments (#1005): a text-only follow-up still needs
/// /workspace/.attachments mounted for the run whenever the SESSION already
/// has attachments from an EARLIER message, so the agent can revisit a file
/// it was told about in a prior turn (e.g. "what did you see in that
/// screenshot?" -> "now fix that bug") instead of losing access to it the
/// moment one message in the thread happens to carry no new upload.
/// `attachments` on the result is always empty here — there is nothing NEW
/// in this message to link to the message row streamSendMessage is about to
/// create — only `hostDir` differs from the old always-"" behavior.
/// Fails open (hostDir = "", same as the pre-#1005 behavior) on a
/// listAttachments error rather than failing the whole send: unlike the
/// profile lookup below (a security boundary that must fail closed), losing
/// visibility into prior attachments on a transient read hiccup is a
/// degraded-but-safe outcome, not a security concern, and matches this
/// function's own error-tolerant precedent (addMessage/linkAttachmentToMessage
/// failures are swallowed the same way just below).
func existingAttachmentsHostDir(sessionId: in String): Result[StoredAttachments, StoreAttachmentsError] {
  match CloudAgents.Repository.listAttachments(sessionId, CloudAgents.Auth.requestScope()) {
    case Ok(existing) -> {
      if existing.length == 0 {
        return Ok(value = StoredAttachments(attachments = [], hostDir = ""))
      }
      return Ok(
        value = StoredAttachments(
          attachments = [],
          hostDir = CloudAgents.Repository.attachmentsBaseDir() + "/" + sessionId
        )
      )
    }
    case Err(_) -> return Ok(value = StoredAttachments(attachments = [], hostDir = ""))
  }
}

/// Validate and persist a message's attachments to disk under
/// attachmentsBaseDir()/<sessionId>/, and record their metadata (each row
/// starts with an empty messageId — streamSendMessage links them to the
/// user message once addMessage mints its id). Empty `inputs` writes nothing
/// new but still resolves `hostDir` to the session's existing attachment
/// directory when one exists — see existingAttachmentsHostDir below (#1005).
/// The directory is per-SESSION (not per-message), flat, and collision-free
/// via the attachment id prefix on storedName — so a session with
/// attachments on more than one message simply accumulates files there, and
/// CloudAgents.Docker re-binds the whole directory (not just this message's
/// new files, and not only when this message itself carries a new
/// attachment) on every later message, giving the agent access to
/// everything uploaded so far in the session, not just the latest batch.
pub func storeAttachments(
  sessionId: in String, inputs: in slice[AttachmentInput]
): Result[StoredAttachments, StoreAttachmentsError] {
  if inputs.length == 0 {
    return existingAttachmentsHostDir(sessionId)
  }
  if inputs.length > maxAttachmentsPerMessage {
    return Err(
      error = StoreAttachmentsError(
        code = 400,
        message = "too many attachments (max " + toString(maxAttachmentsPerMessage) + " per message)"
      )
    )
  }
  // Pass 1: validate + decode EVERY input, accumulating the running total
  // decoded size, WITHOUT writing anything to disk or the database yet. The
  // per-file cap can be checked file-by-file safely, but the cumulative
  // per-message cap cannot: checking it interleaved with writes (as an
  // earlier version of this function did) let a later file's overage reject
  // the whole request only after EARLIER files were already written and
  // inserted — orphaned rows with messageId forever '', invisible to any UI
  // flow, with no cleanup path. Collecting every input's validated bytes
  // here first (bounded by maxAttachmentsPerMessage <= 10 entries, so the
  // slice-append-in-a-loop gotcha docs/lyric/gotchas.md warns about for
  // genuinely hot loops does not apply) means the whole request is accepted
  // or rejected atomically, matching the per-file/per-count checks' own
  // pre-write ordering.
  var validated: slice[ValidatedAttachmentInput] = []
  var totalBytes = 0
  var i = 0
  while i < inputs.length {
    val input = inputs[i]
    if input.fileName.length == 0 {
      return Err(error = StoreAttachmentsError(code = 400, message = "attachment fileName is required"))
    }
    if not CloudAgents.Text.withinMaxByteLength(input.fileName, maxAttachmentFileNameLen) {
      return Err(
        error = StoreAttachmentsError(
          code = 400,
          message = "attachment fileName is too long (max " + toString(maxAttachmentFileNameLen) + " bytes)"
        )
      )
    }
    val fileName = match basenameOfAttachment(input.fileName) {
      case Some(b) -> b
      case None -> return Err(error = StoreAttachmentsError(code = 400, message = "attachment fileName is invalid"))
    }
    if input.mimeType.length == 0 {
      return Err(error = StoreAttachmentsError(code = 400, message = "attachment mimeType is required"))
    }
    if not CloudAgents.Text.withinMaxLength(input.mimeType, maxAttachmentMimeTypeLen) {
      return Err(
        error = StoreAttachmentsError(
          code = 400,
          message = "attachment mimeType is too long (max " + toString(maxAttachmentMimeTypeLen) +
            " characters)"
        )
      )
    }
    // Reject mime types capable of executing as active content — see
    // isDangerousAttachmentMimeType's doc comment. Checked before anything
    // is written to disk or the database.
    if isDangerousAttachmentMimeType(input.mimeType) {
      return Err(
        error = StoreAttachmentsError(
          code = 400,
          message = "attachment '" + input.fileName + "' has an unsupported mimeType (" + input.mimeType +
            ")"
        )
      )
    }
    // No "contentBase64 is required" rejection here (#1004): an empty string
    // is itself valid base64 for a genuine 0-byte file (decodeAttachmentBase64
    // decodes it to an empty slice, no error), so treating it as a missing
    // field would reject a legitimate empty attachment with a misleading
    // error. contentBase64 is a non-optional String field on AttachmentInput
    // — it can't actually be absent once the JSON has decoded — so there is
    // no "field missing" case left to distinguish from "empty file" here.
    if not CloudAgents.Text.withinMaxLength(input.contentBase64, maxAttachmentBase64Len) {
      return Err(
        error = StoreAttachmentsError(
          code = 400,
          message = "attachment '" + fileName + "' exceeds the 20 MiB per-file limit"
        )
      )
    }
    val bytes = match tryDecodeAttachmentBytes(input.contentBase64) {
      case Ok(b) -> b
      case Err(msg) -> return Err(error = StoreAttachmentsError(code = 400, message = "attachment '" + fileName + "': " + msg))
    }
    val sizeBytes = bytes.length.toInt()
    if sizeBytes > maxAttachmentBytes {
      return Err(
        error = StoreAttachmentsError(
          code = 400,
          message = "attachment '" + fileName + "' exceeds the 20 MiB per-file limit"
        )
      )
    }
    totalBytes = totalBytes + sizeBytes
    if totalBytes > maxTotalAttachmentBytes {
      return Err(error = StoreAttachmentsError(code = 400, message = "attachments exceed the 50 MiB per-message limit"))
    }
    validated = validated.append(
      ValidatedAttachmentInput(
        fileName = fileName,
        mimeType = input.mimeType,
        bytes = bytes,
        sizeBytes = sizeBytes
      )
    )
    i = i + 1
  }
  // Pass 2: every input validated — now actually persist. This loop is
  // itself not wrapped in a DB transaction (store access here goes through
  // one statement at a time, same as everywhere else in this codebase), so a
  // failure partway through a multi-file request (disk full, a transient
  // database error) COULD leave files already written/inserted earlier in
  // THIS loop orphaned — messageId permanently '', same failure shape pass 1
  // exists to rule out for the far more common validation-rejection case.
  // Fixed for #1003: on any pass-2 failure, cleanupPartialAttachmentBatch
  // below best-effort deletes every row/file this call already committed
  // earlier in the same batch before returning Err, so a disk-full/DB hiccup
  // on file N doesn't strand files 1..N-1. "Best-effort" because the cleanup
  // itself can fail too (the same disk-full condition that caused the
  // original error can just as well block the delete) — at that point the
  // orphan this comment used to accept as a known limitation can still
  // occur, but only on a second independent failure, not on the common case
  // this fix actually closes.
  val hostDir = CloudAgents.Repository.attachmentsBaseDir() + "/" + sessionId
  match Std.File.createDir(hostDir) {
    case Ok(_) -> ()
    case Err(e) -> return Err(
      error = StoreAttachmentsError(
        code = 500,
        message = "failed to create attachment storage: " + IOError.message(e)
      )
    )
  }
  var stored: slice[CloudAgents.Repository.Types.Attachment] = []
  var writtenPaths: slice[String] = []
  var j = 0
  while j < validated.length {
    val v = validated[j]
    val kind = attachmentKindOf(v.mimeType)
    val attachmentId = Std.Uuid.uuidToString(Std.Uuid.newUuid())
    val storedName = attachmentId + "_" + v.fileName
    val path = hostDir + "/" + storedName
    match Std.File.writeBytes(path, v.bytes) {
      case Ok(_) -> ()
      case Err(e) -> {
        cleanupPartialAttachmentBatch(stored, writtenPaths)
        return Err(error = StoreAttachmentsError(code = 500, message = "failed to store attachment: " + IOError.message(e)))
      }
    }
    writtenPaths = writtenPaths.append(path)
    match CloudAgents.Repository.createAttachment(sessionId, CloudAgents.Auth.requestScope(), v.fileName, storedName, v.mimeType, kind, toString(v.sizeBytes)) {
      case Ok(a) -> {
        stored = stored.append(a)
      }
      case Err(e) -> {
        cleanupPartialAttachmentBatch(stored, writtenPaths)
        return Err(
          error = StoreAttachmentsError(
            code = 500,
            message = "failed to record attachment: " + CloudAgents.Db.dbErrorMessage(e)
          )
        )
      }
    }
    j = j + 1
  }
  return Ok(value = StoredAttachments(attachments = stored, hostDir = hostDir))
}

/// Best-effort rollback for storeAttachments' pass-2 loop (#1003): undoes
/// what THIS call already committed earlier in the same batch when a later
/// file's write or DB insert fails, so the failure doesn't leave orphaned
/// bytes/rows (messageId permanently '') behind for files 1..N-1. `stored`
/// carries every attachment that got BOTH its file written and its DB row
/// inserted; `writtenPaths` carries every file written so far regardless —
/// deliberately a superset, since it also covers the one path (if any) whose
/// write succeeded but whose createAttachment call is what just failed, which
/// has no corresponding `stored` entry to delete a row for. Each delete is
/// independently best-effort: this function is already on the way to
/// returning the original error either way, so a cleanup failure (e.g. the
/// same disk-full condition that caused the original error) is swallowed
/// rather than replacing or masking that error. `pub` (rather than private to
/// this package) purely so tests/attachment_tests.l can exercise the cleanup
/// mechanism directly — storeAttachments' own pass-2 loop has no test hook to
/// force a genuine mid-batch I/O/DB failure the way validation failures can
/// be forced, the same reason promptExceedsMaxLength above is pub+pure.
pub func cleanupPartialAttachmentBatch(
  stored: in slice[CloudAgents.Repository.Types.Attachment],
  writtenPaths: in slice[String],
): Unit {
  var i = 0
  while i < stored.length {
    val _ = CloudAgents.Repository.deleteAttachment(stored[i].id, CloudAgents.Auth.requestScope())
    i = i + 1
  }
  var k = 0
  while k < writtenPaths.length {
    bestEffortDeleteAttachmentFile(writtenPaths[k])
    k = k + 1
  }
  return ()
}

/// Appends a file manifest to the prompt the CONTAINER receives, naming each
/// attachment's in-container path (CloudAgents.Docker bind-mounts
/// attachmentsBaseDir()/<sessionId>/ at /workspace/.attachments for this run)
/// so the agent's own Read tool — already multimodal, so this covers images
/// and text/document files alike with no separate vision-payload plumbing —
/// picks them up. Returns `text` untouched when there are no attachments.
/// The ORIGINAL `text` (not this augmented version) is what streamSendMessage
/// persists to the transcript — only the container-bound prompt carries the
/// manifest, so the UI shows what the user actually typed.
pub func promptWithAttachments(text: in String, attachments: in slice[CloudAgents.Repository.Types.Attachment]): String {
  if attachments.length == 0 {
    return text
  }
  var manifest = "\n\n[The user attached " + toString(attachments.length) +
    " file(s) to this message. Read each one with the Read tool before responding:\n"
  var i = 0
  while i < attachments.length {
    val a = attachments[i]
    manifest = manifest + "- /workspace/.attachments/" + a.storedName + " (" + a.mimeType + ")\n"
    i = i + 1
  }
  manifest = manifest + "]"
  val base = if text.length == 0 { "Please review the attached file(s)." } else { text }
  return base + manifest
}

/// Escape a filename for an RFC 6266 `filename="..."` quoted-string —
/// mirrors CloudAgents.Callbacks.contentDispositionQuoted (duplicated per
/// docs/lyric/gotchas.md's cross-package reuse caveat, same as the base64/
/// basename helpers above).
pub func contentDispositionQuoted(name: in String): String {
  var escaped = ""
  var i = 0
  while i < name.length {
    val c = name.substring(i, 1)
    if c == "\"" or c == "\\" {
      escaped = escaped + "\\" + c
    } else if c >= " " {
      escaped = escaped + c
    }
    i = i + 1
  }
  return escaped
}

/// GET /api/sessions/{id}/attachments — user-originated. Lists every
/// attachment uploaded to a session, oldest first, so the client can
/// re-render past uploads (thumbnails, download chips) after a reload,
/// grouping by messageId.
pub func listAttachmentsHandler(id: in String): Result[AttachmentListResponse, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  match getSession(id, CloudAgents.Auth.requestScope()) {
    case Ok(Some(_)) -> ()
    case Ok(None) -> return Err(Web.notFound("Session not found"))
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  match CloudAgents.Repository.listAttachments(id, CloudAgents.Auth.requestScope()) {
    case Ok(atts) -> {
      var acc: slice[AttachmentSummary] = []
      var i = 0
      while i < atts.length {
        acc = acc.append(attachmentSummaryOf(atts[i]))
        i = i + 1
      }
      return Ok(value = AttachmentListResponse(attachments = acc))
    }
    case Err(e) -> return Err(Web.internalError("failed to list attachments: " + CloudAgents.Db.dbErrorMessage(e)))
  }
}

/// GET /api/sessions/{id}/attachments/{aid} — user-originated. Streams the
/// stored bytes with Content-Disposition set from the sanitized fileName,
/// mirroring CloudAgents.Callbacks.downloadArtifactHandler. `id` must match
/// the attachment's own sessionId (not just any session the caller owns) so
/// one session can never fetch another's uploads by guessing an id.
pub func downloadAttachmentHandler(id: in String, aid: in String): Result[Web.Response, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  if aid.length == 0 {
    return Err(Web.badRequest("attachment id is required"))
  }
  match getSession(id, CloudAgents.Auth.requestScope()) {
    case Ok(Some(_)) -> ()
    case Ok(None) -> return Err(Web.notFound("Session not found"))
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  val a = match CloudAgents.Repository.getAttachment(aid, CloudAgents.Auth.requestScope()) {
    case Ok(Some(att)) -> att
    case Ok(None) -> return Err(Web.notFound("Attachment not found"))
    case Err(e) -> return Err(Web.internalError("attachment lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  if a.sessionId != id {
    return Err(Web.notFound("Attachment not found"))
  }
  val path = CloudAgents.Repository.attachmentsBaseDir() + "/" + a.sessionId + "/" + a.storedName
  val bytes = match Std.File.readBytes(path) {
    case Ok(b) -> b
    case Err(e) -> return Err(Web.internalError("failed to read attachment: " + IOError.message(e)))
  }
  val resp = Web.bytesResponse(200, a.mimeType, bytes)
  // `attachment` (not `inline`), matching CloudAgents.Callbacks.
  // readArtifactBytesResponse's identical convention: mimeType is entirely
  // client-supplied, so a browser that ever navigates here directly must
  // save the file rather than render it as a document — the frontend's own
  // thumbnails/previews already go through fetch()+Blob, which never reads
  // Content-Disposition, so this doesn't affect them.
  return Ok(
    value = Web.withResponseHeader(
      resp,
      "Content-Disposition",
      "attachment; filename=\"" + contentDispositionQuoted(a.fileName) + "\""
    )
  )
}

/// Accept a user prompt and STREAM the container's output back as it is
/// produced, using Lyric.Web 0.4.33's streaming-handler API: each new slice of
/// container output is written as a `data: {"chunk":"..."}` SSE frame the
/// moment it appears, and a terminal `done` frame carries the persisted agent
/// message id. This replaces the old buffer-the-whole-run-then-return handler;
/// the `/output` + `/output/{offset}` polling endpoints remain only as a bridge
/// for the pre-first-chunk window and as a fallback for older clients.
///
/// Lifecycle (claim run -> persist prompt -> resolve profile/harness -> record
/// run -> stream -> persist reply -> done frame) mirrors the old handler; only
/// the transport changed. An error BEFORE the first chunk becomes a real
/// 4xx/5xx via writeStreamError; a failure once streaming has begun is surfaced
/// as an error line in the stream, since status/headers are already committed.
pub func streamSendMessage(
  id: in String,
  text: in String,
  attachments: in slice[AttachmentInput],
  w: in Web.ResponseWriter,
): Unit {
  if id.length == 0 {
    writeStreamError(w, 400, "id is required")
    return ()
  }
  if text.length == 0 and attachments.length == 0 {
    writeStreamError(w, 400, "text or an attachment is required")
    return ()
  }
  if promptExceedsMaxLength(text) {
    writeStreamError(w, 400, "text is too long (max " + toString(maxPromptLen) + " bytes)")
    return ()
  }
  // A hand-off token sends text only: no attachment is written to the host on its behalf.
  if attachments.length > 0 and CloudAgents.Auth.currentHandoffTokenId().length > 0 {
    writeStreamError(w, 400, "a hand-off token cannot send attachments")
    return ()
  }

  // Capture identity + linked repos on the request thread (the async run body
  // can't read the thread-local identity) — same rationale as the old handler.
  val userId = CloudAgents.Auth.currentUserId()
  val extraRepos = match CloudAgents.Repository.listSessionRepos(id, CloudAgents.Pg.personalScope(userId)) {
    case Ok(rs) -> extraReposEnvValue(rs)
    case Err(_) -> ""
  }

  val maybeSession = match getSession(id, CloudAgents.Auth.requestScope()) {
    case Ok(m) -> m
    case Err(e) -> {
      writeStreamError(w, 500, "session lookup failed: " + CloudAgents.Db.dbErrorMessage(e))
      return ()
    }
  }
  match maybeSession {
    case None -> {
      writeStreamError(w, 404, "Session not found")
      return ()
    }
    case Some(session) -> {
      // One run per session: atomically claim RUNNING (a guarded UPDATE) so two
      // concurrent sends cannot both win and race the workspace volume. Claimed
      // BEFORE storeAttachments (below) so a lock-race loser never reaches
      // storeAttachments at all — validating/persisting attachments only after
      // the lock is safely held means a bad upload's own 400 (and every other
      // exit from this point on) is covered by the defer below, with no window
      // where an upload could be written/recorded and then orphaned by a lost
      // race (#994; the two-pass validation inside storeAttachments already
      // rules out the equivalent orphan risk *within* one call — see #992 —
      // this closes the same class of risk one level up).
      // The kill switch (docs/kill-switch.md): refused before a run is claimed, so a
      // frozen scope leaves no RUNNING session behind. The container path checks
      // again (CloudAgents.Docker.startRefusal), which is the guarantee; this gives
      // the client a clear 403 first. Fails closed when the state cannot be read.
      val runGate = CloudAgents.PgStore.Freezes.gate(CloudAgents.Auth.requestScope().tenantId, userId)
      if not runGate.allowed {
        writeStreamError(w, 403, runGate.message)
        return ()
      }
      val began = match CloudAgents.SessionStore.tryBeginRun(id, CloudAgents.Auth.requestScope()) {
        case Ok(b) -> b
        case Err(e) -> {
          writeStreamError(w, 500, "failed to claim session for run: " + CloudAgents.Db.dbErrorMessage(e))
          return ()
        }
      }
      if not began {
        writeStreamError(w, 409, "a run is already in progress for this session")
        return ()
      }

      // Release the claim on every exit (normal, error, or a Bug/panic) so a
      // failure can never strand the session in RUNNING (#208). Registered
      // before storeAttachments runs, so a validation failure there is covered
      // too.
      defer {
        match CloudAgents.SessionStore.endRun(id, CloudAgents.Auth.requestScope()) {
          case Ok(_) -> ()
          case Err(e) -> println(
            "WARNING: failed to release run claim for session " + id + " (stays RUNNING until recovery): " +
              CloudAgents.Db.dbErrorMessage(e)
          )
        }
      }

      val stored = match storeAttachments(id, attachments) {
        case Ok(s) -> s
        case Err(e) -> {
          writeStreamError(w, e.code, e.message)
          return ()
        }
      }

      // Persist the user's prompt (best-effort — a storage hiccup must not stop
      // the run). The ORIGINAL text is stored (not the attachment-manifest-
      // augmented prompt built below) so the transcript shows what the user
      // actually typed. Once a message id exists, link this send's stored
      // attachments to it (also best-effort: a missed link only means the
      // attachment won't show up grouped under its message in the UI — its
      // bytes are already safely on disk and it still lists under the
      // session).
      match CloudAgents.Repository.addMessage(id, CloudAgents.Pg.personalScope(userId), "user", text) {
        case Ok(m) -> {
          var ai = 0
          while ai < stored.attachments.length {
            val _ = CloudAgents.Repository.linkAttachmentToMessage(
              stored.attachments[ai].id,
              CloudAgents.Pg.personalScope(userId),
              m.id
            )
            ai = ai + 1
          }
        }
        case Err(_) -> ()
      }

      // The session's profile governs credential injection and network access;
      // a DB error resolving it must FAIL the run, not fall open to "no profile"
      // (#232). Ok(None) genuinely means no profile.
      val profileId = match CloudAgents.SessionStore.sessionProfileId(id, CloudAgents.Auth.requestScope()) {
        case Ok(Some(pid)) -> pid
        case Ok(None) -> ""
        case Err(e) -> {
          writeStreamError(w, 500, "failed to resolve session profile: " + CloudAgents.Db.dbErrorMessage(e))
          return ()
        }
      }
      // Profile-pinned harness (empty = the session's own). Not a privilege
      // boundary, so a lookup miss/error is best-effort; credentials and network
      // fail closed in the layers below.
      var harness = session.harness
      if profileId.length > 0 {
        match CloudAgents.Repository.getProfile(profileId, CloudAgents.Pg.personalScope(userId)) {
          case Ok(Some(p)) -> if p.harness.length > 0 { harness = p.harness }
          case Ok(None) -> ()
          case Err(_) -> ()
        }
      }

      // Record the run (best-effort bookkeeping; proceed with an empty id).
      val runId = match CloudAgents.Repository.recordRunStart(id, CloudAgents.Auth.requestScope(), text, harness, session.model) {
        case Ok(rid) -> rid
        case Err(_) -> ""
      }

      // Commit the SSE stream: status + headers are still settable (no chunk
      // written yet), then hand the writer to the streaming run loop. 200 is
      // set explicitly (it is also the default) to mirror the error paths and
      // the upstream usage example.
      Web.writeStatus(w, 200)
      Web.writeHeader(w, "Content-Type", "text/event-stream")
      Web.writeHeader(w, "Cache-Control", "no-cache")
      Web.writeHeader(w, "Connection", "keep-alive")
      Web.writeHeader(w, "X-Accel-Buffering", "no")

      val streamResult = CloudAgents.Docker.streamSessionMessage(
        repoUrl = session.repoUrl,
        branch = session.branch,
        prompt = CloudAgents.Ledger.Service.nextRunPromptPrefix(id, profileId) +
          promptWithAttachments(text, stored.attachments),
        sessionId = id,
        harness = harness,
        model = session.model,
        nativeSessionId = session.nativeSessionId,
        profileId = profileId,
        userId = userId,
        extraRepos = extraRepos,
        attachmentsHostDir = stored.hostDir,
        w = w
      )

      match streamResult {
        case Ok(logs) -> {
          if runId.length > 0 {
            val _ = CloudAgents.Repository.recordRunEnd(runId, CloudAgents.Auth.requestScope(), "succeeded")
            val _ = CloudAgents.Repository.enqueueWebhookEvent(CloudAgents.Auth.requestScope(), id, runId, "succeeded")
            // Session ledger observer (docs/session-ledger.md §10): queue an
            // end-of-run pass if this session is observed. Best-effort.
            CloudAgents.Ledger.Observer.onRunFinished(id)
          }
          // Persist the agent reply and close the stream with a done frame that
          // carries the message id (so the client can anchor comments/todos).
          match CloudAgents.Repository.addMessage(id, CloudAgents.Pg.personalScope(userId), "agent", logs) {
            case Ok(m) -> {
              // Env-gated (off by default): materialize a markdown checkbox
              // plan in the reply into todos rows (source='plan') — see
              // CloudAgents.Interactions.ingestAgentPlan. Best-effort; a
              // failure never affects the run's own completion. Synchronous
              // and AFTER the run-loop await, so no cross-await local state
              // is at stake (lyric-lang#6249).
              if CloudAgents.Interactions.planIngestEnabled() {
                match CloudAgents.Interactions.ingestAgentPlan(id, CloudAgents.Pg.personalScope(userId), m.id, logs) {
                  case Ok(_) -> ()
                  case Err(e) -> println(
                    "WARNING: agent-plan ingestion failed for session " + id + ": " + CloudAgents.Db.dbErrorMessage(e)
                  )
                }
              }
              val _ = Web.writeChunk(w, CloudAgents.Streaming.sseDoneWithMessage(m.id))
            }
            case Err(e) -> {
              println("WARNING: failed to persist agent message for session " + id + ": " + CloudAgents.Db.dbErrorMessage(e))
              val _ = Web.writeChunk(w, CloudAgents.Streaming.sseDone())
            }
          }
        }
        case Err(err) -> {
          if runId.length > 0 {
            val _ = CloudAgents.Repository.recordRunEnd(runId, CloudAgents.Auth.requestScope(), "failed")
            val _ = CloudAgents.Repository.enqueueWebhookEvent(CloudAgents.Auth.requestScope(), id, runId, "failed")
            // Session ledger observer (docs/session-ledger.md §10): queue an
            // end-of-run pass if this session is observed. Best-effort.
            CloudAgents.Ledger.Observer.onRunFinished(id)
          }
          // Status/headers are already committed (200 sent at the first chunk),
          // so the failure can't be an HTTP status. Emit a distinct `event:
          // error` frame the frontend recognises as a failed send (#485) — NOT
          // a plain data chunk, which the client would fold into the transcript
          // as if the run succeeded. A client-disconnect error makes this write
          // fail harmlessly.
          val _ = Web.writeChunk(w, CloudAgents.Streaming.sseError(err))
        }
      }
    }
  }
}

/// Everything a cancel does AFTER its marker is recorded: take the callback token
/// away, terminate the container, mark the run 'cancelled' (only once the container
/// is gone), send the completion webhook and queue the observer pass. Shared by
/// `cancelRun` (the session's owner) and `stopPausedRun` (a space owner pausing a
/// member's session); `sc` is always the SESSION OWNER's scope, since the run's
/// rows are the owner's. Behaviour of `cancelRun` is unchanged by the extraction.
func finishCancelledRun(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Unit, Web.ApiError] {
  val containerId = match getSession(id, sc) {
    case Ok(Some(fresh)) -> fresh.containerId
    case Ok(None) -> ""
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  // The callback token dies with the cancel: a run that is being stopped gets no
  // more API access in the meantime (best-effort; the run's end clears it too).
  val _ = CloudAgents.SessionStore.invalidateCallbackToken(id, sc)
  // So does the run's model proxy token, if it had one (docs/org-model-credentials.md 2.11.4).
  // A failed revoke is logged (never the token or its hash) rather than dropped: the token then lives until the
  // run's end revokes it or its 35-minute expiry, and the proxy refuses a run that is no longer RUNNING (#1463).
  match CloudAgents.PgStore.RunModelTokens.revokeForSession(sc.tenantId, id, CloudAgents.RunModelTokens.reasonCancel) {
    case Ok(_) -> ()
    case Err(e) -> println(
      "WARNING: could not revoke the model proxy token of cancelled session " + id + ": " + CloudAgents.Db.dbErrorMessage(e)
    )
  }
  // Capture the active run's id BEFORE finishSessionRuns marks it
  // 'cancelled', so the completion webhook can carry the real run id rather
  // than an empty one (#258). Best-effort: on a lookup miss/error we skip
  // the event rather than emit one with an empty run_id (same rationale as
  // #256). There is at most one 'running' row per session.
  var runId = ""
  match CloudAgents.Repository.listRuns(id, sc) {
    case Ok(runs) -> {
      var k = 0
      while k < runs.length and runId.length == 0 {
        if runs[k].status == "running" {
          runId = runs[k].id
        }
        k = k + 1
      }
    }
    case Err(_) -> ()
  }
  if containerId.length > 0 {
    match CloudAgents.Docker.terminateSessionContainer(containerId) {
      case Ok(_) -> ()
      case Err(e) -> return Err(Web.internalError("failed to terminate container: " + e))
    }
  }
  // No container to wait for (or it is gone): record the cancel.
  val _ = CloudAgents.Repository.finishSessionRuns(id, sc, "cancelled")
  // A cancel is a run completion too — notify like succeeded/failed
  // (#252), but only with a real run id (#258).
  if runId.length > 0 {
    val _ = CloudAgents.Repository.enqueueWebhookEvent(sc, id, runId, "cancelled")
    // Session ledger observer (docs/session-ledger.md §10): queue an
    // end-of-run pass if this session is observed. Best-effort.
    CloudAgents.Ledger.Observer.onRunFinished(id)
  }
  return Ok(())
}

/// The Docker half of a space pause (docs/superpowers plan "Feature space MVP",
/// Task 8). Called by the `/api/spaces/{id}/sessions/{sid}/pause` route ONLY after
/// `CloudAgents.Spaces.pauseSessionMarker` returned true, i.e. after the space
/// owner check, the space-membership/attachment gate and the cancel marker. The
/// session owner's scope comes from the session's route (the run's rows are the
/// owner's). Same effect as `cancelRun`: container terminated, run marked
/// 'cancelled', callback token cleared.
pub func stopPausedRun(id: in String): Result[Unit, Web.ApiError] {
  val sc = match CloudAgents.SessionStore.sessionRouteScope(id) {
    case Ok(Some(v)) -> v
    case Ok(None) -> return Err(Web.notFound("Session not found"))
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  return finishCancelledRun(id, sc)
}

/// Cancel an in-progress run. The cancel is recorded FIRST, as a marker on the
/// session the run's start path checks (CloudAgents.Docker.startRefusal), so it
/// works at every point of a run's life:
/// - before the container exists: the marker is set, the run's history row is
///   marked 'cancelled', and the start path refuses to create or start a container
///   (it checks before creating, before starting, and the container id is stored
///   before the last check, so a container created in the same instant is found
///   here or refused there, never left running);
/// - once the container exists: it is terminated, and only then is the history row
///   marked 'cancelled', so history never claims a cancel that did not take effect.
/// The run's callback token is invalidated either way. 409 when nothing is running.
pub func cancelRun(id: in String): Result[Unit, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val userId = CloudAgents.Auth.currentUserId()
  val maybeSession = match getSession(id, CloudAgents.Auth.requestScope()) {
    case Ok(m) -> m
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  match maybeSession {
    case None -> return Err(Web.notFound("Session not found"))
    case Some(_) -> {
      val status = match CloudAgents.SessionStore.sessionStatus(id, CloudAgents.Auth.requestScope()) {
        case Ok(s) -> s
        case Err(e) -> return Err(Web.internalError("status lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
      }
      val isRunning = match status {
        case Some(s) -> s == "RUNNING"
        case None -> false
      }
      if not isRunning {
        return Err(Web.conflict("no run is in progress for this session"))
      }
      // Marker first, container id second (see the doc comment above). The marker
      // carries the number of the run observed running, so a cancel aimed at this
      // run that lands after the next one began changes nothing.
      val runSeq = match CloudAgents.SessionStore.currentRunSeq(id, CloudAgents.Auth.requestScope()) {
        case Ok(Some(n)) -> n
        case Ok(None) -> return Err(Web.conflict("no run is in progress for this session"))
        case Err(e) -> return Err(Web.internalError("run lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
      }
      match CloudAgents.SessionStore.requestCancelRun(id, CloudAgents.Auth.requestScope(), runSeq) {
        case Ok(true) -> ()
        case Ok(false) -> return Err(Web.conflict("the run ended or a new one began; nothing was cancelled"))
        case Err(e) -> return Err(Web.internalError("failed to record the cancel: " + CloudAgents.Db.dbErrorMessage(e)))
      }
      return finishCancelledRun(id, CloudAgents.Auth.requestScope())
    }
  }
}

/// A session's run history, newest first. 404 for an unknown/foreign session,
/// consistent with the other session sub-resource endpoints (#239).
pub func getRuns(id: in String): Result[RunList, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  match getSession(id, CloudAgents.Auth.requestScope()) {
    case Ok(Some(_)) -> ()
    case Ok(None) -> return Err(Web.notFound("Session not found"))
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  match CloudAgents.Repository.listRuns(id, CloudAgents.Auth.requestScope()) {
    case Ok(rs) -> return Ok(RunList(runs = rs))
    case Err(e) -> return Err(Web.internalError("failed to list runs: " + CloudAgents.Db.dbErrorMessage(e)))
  }
}

/// Most stranded runs one maintenance call takes over; the rest wait for
/// the next call.
val maxStrandedRunsPerSweep = 25

/// Free one stranded run: stop its container, fail the run rows it left
/// "running" (with the usual failed-run webhook), then return the session to
/// IDLE. A container Docker no longer has (the usual case after a Docker or
/// host restart) counts as stopped: `terminateSessionContainer` returns Ok for
/// it, since `deleteRunnerContainer` treats Docker's 404 as removed (#1210).
/// Any other failure to stop it leaves the session held by this sweep rather
/// than freed, so it never points away from an agent that may still be
/// running (#1201); its renewed heartbeat goes stale again and a later sweep
/// retries. Returns whether the session was freed.
func sweepStrandedRun(r: in CloudAgents.SessionStore.StrandedRun): Bool {
  println(
    "stranded run: session " + r.sessionId + " had no heartbeat from instance '" + r.previousInstance + "' for " +
      toString(CloudAgents.SessionStore.Types.strandedRunAfterMs / 1000) +
      "s; stopping it"
  )
  if r.containerId.length > 0 {
    match CloudAgents.Docker.terminateSessionContainer(r.containerId) {
      case Ok(_) -> ()
      case Err(e) -> {
        println(
          "WARNING: could not terminate stranded container " + r.containerId + " of session " + r.sessionId + ": " + e +
            "; leaving the session held for a later sweep"
        )
        return false
      }
    }
  }
  match CloudAgents.Repository.listRuns(r.sessionId, r.tenantScope) {
    case Ok(rl) -> {
      val runs: slice[CloudAgents.Repository.Run] = rl
      for run in runs {
        if run.status == "running" {
          val _ = CloudAgents.Repository.recordRunEnd(run.id, r.tenantScope, "failed")
          val _ = CloudAgents.Repository.enqueueWebhookEvent(r.tenantScope, r.sessionId, run.id, "failed")
        }
      }
    }
    case Err(e) -> println(
      "WARNING: could not list runs of stranded session " + r.sessionId + ": " +
        CloudAgents.Db.dbErrorMessage(e)
    )
  }
  return match CloudAgents.SessionStore.releaseStrandedRun(r) {
    case Ok(b) -> b
    case Err(e) -> {
      println("WARNING: could not free stranded session " + r.sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
      false
    }
  }
}

/// The maintenance sweep behind `POST /api/maintenance/reap`, for an external
/// scheduler to poll (Lyric.Web has no in-process timer yet). Safe to call
/// repeatedly and from several instances at once
/// (docs/phase11-postgres-tenancy.md §5.3a):
///
/// - Stranded runs: a RUNNING session whose driving instance stopped renewing
///   its heartbeat (`CloudAgents.SessionStore.strandedRunAfterMs`) is taken
///   over, its container stopped, its runs marked failed, and the session
///   returned to IDLE.
/// - Idle WARM containers past the warm window are stopped and their
///   sessions freed; a session is freed before its container is stopped, and
///   only while it is still WARM on that container, so a run that has since
///   started keeps its container and two reapers never both stop it.
///
/// A system-wide, cross-tenant sweep, so it is restricted to the operator
/// identity like the other maintenance endpoints (triggerDueJobsHandler,
/// ledgerSyncHandler): an ordinary OAuth user must not be able to stop other
/// tenants' warm containers or fail their stranded runs.
///
/// Returns `{"reaped":N,"stranded":M}`.
pub func reapContainers(): Result[String, Web.ApiError] {
  if CloudAgents.Auth.currentUserId() != CloudAgents.Auth.operatorUserId() {
    return Err(Web.unauthorized("the container reaping sweep may only be triggered by the operator identity"))
  }
  val stranded = match CloudAgents.SessionStore.claimStrandedRuns(maxStrandedRunsPerSweep) {
    case Ok(t) -> t
    case Err(e) -> return Err(Web.internalError("failed to list stranded runs: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  var freed = 0
  for r in stranded {
    if sweepStrandedRun(r) {
      freed = freed + 1
    }
  }
  val targets = match CloudAgents.SessionStore.reapableWarmContainers() {
    case Ok(t) -> t
    case Err(e) -> return Err(Web.internalError("failed to list reapable containers: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  var reaped = 0
  for t in targets {
    match CloudAgents.SessionStore.reapWarmSession(t) {
      case Ok(true) -> {
        // The session no longer references the container, so a failed
        // terminate is logged with its id for the operator to remove by
        // hand (#1195); it may simply be gone already.
        match CloudAgents.Docker.terminateSessionContainer(t.containerId) {
          case Ok(_) -> ()
          case Err(e) -> println(
            "WARNING: reaped session " + t.sessionId + " but could not terminate container " + t.containerId +
              ": " +
              e
          )
        }
        reaped = reaped + 1
      }
      case Ok(false) -> ()
      case Err(e) -> println("WARNING: could not reap session " + t.sessionId + ": " + CloudAgents.Db.dbErrorMessage(e))
    }
  }
  return Ok(value = "{\"reaped\":" + toString(reaped) + ",\"stranded\":" + toString(freed) + "}")
}

// ─── getRunOutput reconnect cache (#974) ───────────────────────────────────
// getRunOutput's RUNNING branch used to call renderFullLog on the ENTIRE
// accumulated container log on every call — O(total log size so far) of
// NDJSON parsing work per reconnect/poll, repeated on every reconnect during
// a single run. RunOutputCacheEntry + advanceRunOutputCache below carry the
// render forward incrementally instead, mirroring the same
// offset/nextSeq/lastHash hash-chain cursor streamSessionMessage's poll loop
// and getRunOutputFrom already use — a call only re-parses the log bytes
// APPENDED since the last call for this session, not the whole log again.
/// Cached render state for one session's getRunOutput reconnect path:
/// `offset` is the raw container-log byte offset already rendered,
/// `nextSeq`/`lastHash` are the NDJSON hash-chain cursor at that offset (as
/// `CloudAgents.Capture.Render.renderLogDelta` threads them), and `rendered`
/// is the accumulated visible transcript so far — what getRunOutput's
/// response contract requires (the whole transcript, not just a delta).
pub record RunOutputCacheEntry {
  pub offset: Int = 0
  pub nextSeq: Long = 0.toLong()
  pub lastHash: String = ""
  pub rendered: String = ""
}

/// Pure: advance `prev` against the CURRENT raw container log, returning the
/// updated cache entry. `atEnd = false` throughout — like
/// `runOutputRenderedDeltaJson`'s incremental path, this only ever runs while
/// the session is RUNNING (the log may end mid-line), so a partial trailing
/// NDJSON line is left unconsumed for the next call rather than parsed as if
/// the run had finished (parsing a truncated line as final would also
/// desync the offset — the completing bytes on a LATER call would then be
/// fed to the parser as a new, unrelated line).
///
/// `logs` shorter than `prev.offset` means the container's log is no longer
/// an extension of what was cached (e.g. a new run reused the session id) —
/// re-rendered from scratch rather than treated as a delta. `logs` at
/// exactly `prev.offset`, or a delta with no complete line yet, is a no-op:
/// `prev` is returned unchanged (still correct, just not yet advanced).
pub func advanceRunOutputCache(prev: in RunOutputCacheEntry, logs: in String): RunOutputCacheEntry {
  val total = logs.length.toInt()
  if total < prev.offset {
    val rd = CloudAgents.Capture.Render.renderLogDelta(logs, 0, 0.toLong(), "", false)
    return RunOutputCacheEntry(
      offset = rd.consumed,
      nextSeq = rd.nextSeq,
      lastHash = rd.lastHash,
      rendered = rd.displayText
    )
  }
  if total == prev.offset {
    return prev
  }
  val rd = CloudAgents.Capture.Render.renderLogDelta(logs, prev.offset, prev.nextSeq, prev.lastHash, false)
  if rd.consumed == 0 {
    return prev
  }
  return RunOutputCacheEntry(
    offset = prev.offset + rd.consumed,
    nextSeq = rd.nextSeq,
    lastHash = rd.lastHash,
    rendered = prev.rendered + rd.displayText
  )
}

// The live cache itself: one entry per currently-polled RUNNING session,
// keyed by session id. Not thread-synchronized — a race between two
// concurrent getRunOutput calls for the SAME session can only lose an
// update (fall back to re-rendering more of the log next time), never
// return wrong output to either caller, since each call always returns the
// entry IT just computed rather than trusting a racing read back from the
// map. Evicted on the non-RUNNING branch below so it stays bounded by the
// number of sessions currently RUNNING, not every session ever polled.
// Keyed by parallel slices rather than a Map: Std.Collections.Map's
// `Map.empty` does not resolve on Lyric >= 0.6.x (it lowers to a .NET
// Dictionary with no `empty` member), and the cache is bounded by the number
// of RUNNING sessions, so a linear scan is cheaper than the abstraction.
protected type RunOutputCache {
  var ids: slice[String] = []
  var entries: slice[RunOutputCacheEntry] = []
  entry slotOf(id: in String): Int {
    var i = 0
    while i < ids.length {
      if ids[i] == id {
        return i
      }
      i = i + 1
    }
    return -1
  }
  entry get(id: in String): RunOutputCacheEntry {
    val idx = slotOf(id)
    if idx >= 0 {
      return entries[idx]
    }
    return RunOutputCacheEntry(offset = 0, nextSeq = 0.toLong(), lastHash = "", rendered = "")
  }
  entry put(id: in String, e: in RunOutputCacheEntry): Unit {
    val idx = slotOf(id)
    if idx < 0 {
      ids = ids.append(id)
      entries = entries.append(e)
      return
    }
    var nextEntries: slice[RunOutputCacheEntry] = []
    var i = 0
    while i < entries.length {
      if i == idx {
        nextEntries = nextEntries.append(e)
      } else {
        nextEntries = nextEntries.append(entries[i])
      }
      i = i + 1
    }
    entries = nextEntries
  }
  entry evict(id: in String): Unit {
    val idx = slotOf(id)
    if idx < 0 {
      return
    }
    var nextIds: slice[String] = []
    var nextEntries: slice[RunOutputCacheEntry] = []
    var i = 0
    while i < ids.length {
      if i != idx {
        nextIds = nextIds.append(ids[i])
        nextEntries = nextEntries.append(entries[i])
      }
      i = i + 1
    }
    ids = nextIds
    entries = nextEntries
  }
}

val runOutputCache = RunOutputCache()

/// The most recent AGENT-role message's content in `msgs` (oldest-first, as
/// returned by CloudAgents.Repository.listMessages), or "" if there is none.
/// Pure — pulled out of getRunOutput so it stays directly testable: the
/// function it serves reaches CloudAgents.Docker in its RUNNING branch and so
/// cannot itself be invoked from a @test_module (docs/lyric/gotchas.md — see
/// the parseOutputOffset doc comment above for the same reasoning).
pub func lastAgentMessageContent(msgs: in slice[CloudAgents.Repository.Message]): String {
  var i = msgs.length - 1
  while i >= 0 {
    if msgs[i].role == "agent" {
      return msgs[i].content
    }
    i = i - 1
  }
  return ""
}

/// Live output for an in-progress run. The frontend polls this while a send is
/// outstanding to show incremental container output, since the send itself
/// blocks until the run finishes and Lyric.Web cannot stream a response.
///
/// A run is in progress exactly when the session's status is `RUNNING` (set
/// synchronously at send time, before the container exists, and cleared when
/// the run ends). While running, we return the container's logs-so-far once it
/// exists; once the run ends we return the transcript's persisted output
/// instead of an empty string (#387 — this endpoint used to hand back a
/// hardcoded `""` on this path, on the theory that the client would always
/// switch to GET /api/sessions/{id}/messages once `running` goes false; a
/// client that only ever polls this endpoint, e.g. a plain API consumer,
/// silently lost the run's output). Status — not container id — drives the
/// RUNNING check, so the first poll (which races container creation) doesn't
/// see an empty id and wrongly report "not running"; see the inline comment
/// below.
/// Returns `{"running":"true|false","output":"..."}` as a hand-built JSON
/// string, mirroring listSessions — no @generate(Json) response record on this
/// path (a fresh record here tripped the JSON source generator at runtime with
/// "The signature is incorrect").
pub func getRunOutput(id: in String): Result[String, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val maybeStatus = match CloudAgents.SessionStore.sessionStatus(id, CloudAgents.Auth.requestScope()) {
    case Ok(m) -> m
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  match maybeStatus {
    case None -> return Err(Web.notFound("Session not found"))
    case Some(status) -> {
      // A run is in progress while status is RUNNING (set synchronously at
      // send time, before the container is created). Basing this on the
      // container id would make the first poll — which races container
      // creation — see an empty id and report "not running", causing the
      // client to stop polling for the whole run.
      if status != "RUNNING" {
        // The run just ended (or was never running) — this session no longer
        // needs its reconnect-cache entry (#974); drop it so the cache stays
        // bounded by sessions currently RUNNING rather than growing over
        // every session ever polled. A session with no entry is a no-op.
        runOutputCache.evict(id)
        // Best-effort: a transcript lookup failure must not turn a completed
        // run's status poll into a 500 — fall back to "" the same as before,
        // but (#904) log it so a real DB problem on this path isn't silently
        // invisible, matching this file's other best-effort error paths
        // (endRun's defer, ingestAgentPlan, addMessage in streamSendMessage).
        var lastOutput = ""
        match CloudAgents.Repository.listMessages(id, CloudAgents.Auth.requestScope()) {
          case Ok(msgs) -> {
            lastOutput = lastAgentMessageContent(msgs)
          }
          case Err(e) -> println(
            "WARNING: failed to load transcript for output fallback, session " + id + ": " +
              CloudAgents.Db.dbErrorMessage(e)
          )
        }
        return Ok(value = "{\"running\":\"false\",\"output\":\"" + CloudAgents.Streaming.jsonEscape(lastOutput) + "\"}")
      }
      // Logs only once the container exists; until then the run is up but has
      // produced nothing to fetch yet.
      var containerId = ""
      match getSession(id, CloudAgents.Auth.requestScope()) {
        case Ok(Some(s)) -> {
          containerId = s.containerId
        }
        case Ok(None) -> ()
        case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
      }
      val logs = if containerId.length > 0 { CloudAgents.Docker.partialContainerLogs(containerId) } else { "" }
      // Render the NDJSON log to the visible assistant transcript the PWA expects,
      // so the whole-log read-back path does not surface raw JSON. Incremental
      // (#974): only the log bytes appended since the LAST getRunOutput call for
      // this session are re-parsed, via the cached offset/hash-chain cursor,
      // instead of re-parsing the whole accumulated log from byte 0 on every
      // reconnect/poll.
      val updated = advanceRunOutputCache(runOutputCache.get(id), logs)
      runOutputCache.put(id, updated)
      // `length` is the raw log byte length — the cursor the incremental
      // /output/{offset} endpoint advances against.
      return Ok(
        value = "{\"running\":\"true\",\"length\":\"" + toString(logs.length.toInt()) + "\",\"output\":\"" +
          CloudAgents.Streaming.jsonEscape(updated.rendered) +
          "\"}"
      )
    }
  }
}

// ── Incremental run output ────────────────────────────────────────────────────
// Decimal digit value of a single-character string, -1 when not a digit.
// Mirrors the parser helper in src/main.l's isValidPort — that digitValue is
// package CloudAgents (non-pub) and not importable from here, so Handlers
// keeps its own copy.
func digitValue(c: in String): Int {
  if c == "0" {
    return 0
  }
  if c == "1" {
    return 1
  }
  if c == "2" {
    return 2
  }
  if c == "3" {
    return 3
  }
  if c == "4" {
    return 4
  }
  if c == "5" {
    return 5
  }
  if c == "6" {
    return 6
  }
  if c == "7" {
    return 7
  }
  if c == "8" {
    return 8
  }
  if c == "9" {
    return 9
  }
  return -1
}

/// Parse a client-supplied output offset: 1..9 decimal digits, so the value
/// fits comfortably in Int (999,999,999 is far beyond any realistic container
/// log). Returns -1 for anything else — empty, too long, sign, non-digit —
/// which getRunOutputFrom maps to a 400. pub so the test suite can cover the
/// validation boundary directly (the handler itself references
/// CloudAgents.Docker and cannot be invoked from tests — see the getRunOutput
/// NOTE in tests/session_tests.l).
pub func parseOutputOffset(offsetStr: in String): Int {
  if offsetStr.length == 0 or offsetStr.length > 9 {
    return -1
  }
  var n = 0
  var i = 0
  while i < offsetStr.length {
    val d = digitValue(offsetStr.substring(i, 1))
    if d < 0 {
      return -1
    }
    n = n * 10 + d
    i = i + 1
  }
  return n
}

/// Build the `{"running":..,"length":..,"chunk":..}` body for the incremental
/// output endpoint. `length` is the CURRENT total log length; the client feeds
/// it back as its next offset. All values are strings, matching the TEXT-only
/// hand-built JSON style of getRunOutput/listSessions (a fresh
/// @generate(Json) record on this path tripped the JSON source generator at
/// runtime — see getRunOutput's doc comment).
///
/// IMPORTANT resync subtlety: an offset PAST the current total means the
/// client polled across a log truncation (e.g. a new run replaced the
/// container, so the log restarted from empty). That offset is treated as
/// offset = 0 and the FULL log is returned as the chunk with the new length —
/// the client sees `length` below the offset it sent and REPLACES its
/// accumulated output instead of appending, resyncing in one round trip. An
/// offset EQUAL to the total means the client is caught up: empty chunk.
pub func runOutputDeltaJson(running: in Bool, logs: in String, offset: in Int): String {
  val total = logs.length.toInt()
  val effective = if offset > total { 0 } else { offset }
  val chunk = if effective >= total { "" } else { logs.substring(effective, total - effective) }
  val runningStr = if running { "true" } else { "false" }
  return "{\"running\":\"" + runningStr + "\",\"length\":\"" + toString(total) + "\",\"chunk\":\"" +
    CloudAgents.Streaming.jsonEscape(chunk) +
    "\"}"
}

/// The stream-json-aware counterpart of `runOutputDeltaJson`: the runner now
/// emits NDJSON, so the incremental read-back (reconnect/replay) renders the
/// VISIBLE assistant text of the log delta rather than returning raw JSON. Only
/// complete NDJSON lines past `offset` are rendered; `length` is the advanced
/// line-boundary offset the client polls from next (a partial trailing line is
/// re-read). Resync is preserved: an `offset` past the current total (the
/// container restarted with a shorter log) re-renders from 0, so the client
/// replaces rather than appends — the same rule `runOutputDeltaJson` documents.
/// `chunk` is display text and `length` is a raw-log cursor: the client already
/// treats the two independently (append `chunk`, poll from `length`).
pub func runOutputRenderedDeltaJson(running: in Bool, logs: in String, offset: in Int): String {
  val total = logs.length.toInt()
  val effective = if offset > total { 0 } else { offset }
  // atEnd = false: this path only runs while the session is RUNNING, so the log
  // may end mid-line; leave a partial trailing line for the next poll. The
  // finished-run render happens on the whole-log path (renderFullLog, atEnd=true).
  val rd = CloudAgents.Capture.Render.renderLogDelta(logs, effective, 0.toLong(), "", false)
  val newLength = effective + rd.consumed
  val runningStr = if running { "true" } else { "false" }
  return "{\"running\":\"" + runningStr + "\",\"length\":\"" + toString(newLength) + "\",\"chunk\":\"" +
    CloudAgents.Streaming.jsonEscape(rd.displayText) +
    "\"}"
}

/// Incremental live output for an in-progress run — GET
/// /api/sessions/{id}/output/{offset}. Same status/container lookups as
/// getRunOutput above, but instead of returning the ENTIRE container log on
/// every poll tick, returns only the bytes past the client's `offset` as
/// `{"running":"true|false","length":"<total>","chunk":"<escaped>"}`, so a
/// long, chatty run's polling cost is proportional to NEW output rather than
/// to the whole accumulated log on every tick. The client feeds the returned
/// `length` back as its next offset; when `length` comes back below the
/// offset it sent, the chunk is the full (truncated/replaced) log and the
/// client resyncs — see runOutputDeltaJson for the exact rule.
///
/// `offsetStr` must be 1..9 decimal digits (parseOutputOffset); anything else
/// is a 400. When the session is not RUNNING the body is
/// `{"running":"false","length":"0","chunk":""}` and the client stops
/// polling. The plain /output route is kept untouched for older clients.
pub func getRunOutputFrom(id: in String, offsetStr: in String): Result[String, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val offset = parseOutputOffset(offsetStr)
  if offset < 0 {
    return Err(Web.badRequest("offset must be a decimal integer of 1 to 9 digits"))
  }
  val maybeStatus = match CloudAgents.SessionStore.sessionStatus(id, CloudAgents.Auth.requestScope()) {
    case Ok(m) -> m
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  match maybeStatus {
    case None -> return Err(Web.notFound("Session not found"))
    case Some(status) -> {
      // Status — not container id — decides "running", for the same
      // first-poll-races-container-creation reason documented on getRunOutput.
      if status != "RUNNING" {
        return Ok(value = runOutputDeltaJson(false, "", 0))
      }
      var containerId = ""
      match getSession(id, CloudAgents.Auth.requestScope()) {
        case Ok(Some(s)) -> {
          containerId = s.containerId
        }
        case Ok(None) -> ()
        case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
      }
      val logs = if containerId.length > 0 { CloudAgents.Docker.partialContainerLogs(containerId) } else { "" }
      return Ok(value = runOutputRenderedDeltaJson(true, logs, offset))
    }
  }
}

/// Stop and tear down container and associated session synchronously.
func removeObserverOf(observedId: in String): Unit {
  val sc = CloudAgents.Auth.requestScope()
  val st = match CloudAgents.Ledger.Store.observerState(observedId, sc) {
    case Ok(s) -> s
    case Err(e) -> {
      println("WARNING: reading the observer of " + observedId + " failed: " + CloudAgents.Db.dbErrorMessage(e))
      return ()
    }
  }
  if st.observerSessionId.length > 0 {
    match CloudAgents.Ledger.Store.sessionRunFacts(st.observerSessionId, sc) {
      case Ok(Some(f)) -> {
        if f.containerId.length > 0 {
          val _ = CloudAgents.Docker.terminateSessionContainer(f.containerId)
        }
      }
      case _ -> ()
    }
    val _ = CloudAgents.Docker.deleteWorkspaceVolume(CloudAgents.Auth.currentUserId(), st.observerSessionId)
    val _ = CloudAgents.Ledger.Store.deleteObserverSessionRow(st.observerSessionId, sc)
  }
  val _ = CloudAgents.Ledger.Store.deleteObserverState(observedId, sc)
}

pub func deleteSession(id: in String): Result[Unit, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }

  // Terminate the container BEFORE dropping the session record: if teardown
  // fails, the session (and its containerId) survives so the delete can be
  // retried, instead of orphaning a running container with no record of it.
  val maybeSession = match getSession(id, CloudAgents.Auth.requestScope()) {
    case Ok(m) -> m
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  match maybeSession {
    case None -> return Err(Web.notFound("Session not found"))
    case Some(session) -> {
      // Refuse to delete a session with a run in flight (#210): a mid-run delete
      // would race the blocking send (which still holds the claim and writes the
      // run record on exit), risking an orphaned container the send re-creates
      // and a dangling run row. Cancel the run first, then delete.
      val status = match CloudAgents.SessionStore.sessionStatus(id, CloudAgents.Auth.requestScope()) {
        case Ok(s) -> s
        case Err(e) -> return Err(Web.internalError("status lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
      }
      match status {
        case Some(s) -> if s == "RUNNING" {
          return Err(Web.conflict("a run is in progress; cancel it before deleting the session"))
        }
        case None -> ()
      }
      val containerId = session.containerId
      if containerId.length > 0 {
        val terminateResult = CloudAgents.Docker.terminateSessionContainer(containerId)
        match terminateResult {
          case Ok(_) -> ()
          case Err(err) -> return Err(Web.internalError("Failed to terminate container (session retained, retry delete): " + err))
        }
      }
      val _ = CloudAgents.Docker.deleteWorkspaceVolume(CloudAgents.Auth.currentUserId(), id)
      // Drop any linked repositories first (best-effort: leftover rows are
      // only reachable through this now-deleted session, so a failure here is
      // harmless bookkeeping, not a blocker for the delete).
      val _ = CloudAgents.Repository.deleteSessionReposForSession(id, CloudAgents.Auth.requestScope())
      // Its ledger observer (docs/session-ledger.md §10), if it has one, goes
      // with it: container, volume, session row and state. Best-effort, like
      // the linked repos above: nothing can reach an orphaned observer.
      removeObserverOf(id)
      // We already fetched and existence-checked the session above, so delete
      // the row directly rather than via removeSession (which would re-read it)
      // — avoids a redundant second lookup (#172).
      match CloudAgents.SessionStore.deleteSessionRecord(id, CloudAgents.Auth.requestScope()) {
        case Ok(_) -> return Ok(())
        case Err(e) -> return Err(Web.internalError("failed to remove session: " + CloudAgents.Db.dbErrorMessage(e)))
      }
    }
  }
}

/// Restart the session's container: terminate the running container if any, and
/// reset the session status back to IDLE so a fresh one starts on the next message.
pub func restartSessionContainer(id: in String): Result[Unit, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }

  val maybeSession = match getSession(id, CloudAgents.Auth.requestScope()) {
    case Ok(m) -> m
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  var hasSession = false
  var containerId = ""
  match maybeSession {
    case Some(session) -> {
      hasSession = true
      containerId = session.containerId
    }
    case None -> ()
  }
  if not hasSession {
    return Err(Web.notFound("Session not found"))
  }

  // Refuse to restart if a run is in progress
  val maybeStatus = match CloudAgents.SessionStore.sessionStatus(id, CloudAgents.Auth.requestScope()) {
    case Ok(s) -> s
    case Err(e) -> return Err(Web.internalError("status lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  var isRunning = false
  match maybeStatus {
    case Some(s) -> if s == "RUNNING" { isRunning = true }
    case None -> ()
  }
  if isRunning {
    return Err(Web.conflict("a run is in progress; cancel or wait for it to finish before restarting the container"))
  }

  if containerId.length > 0 {
    // Best-effort: terminate the container even if it's already gone
    match CloudAgents.Docker.terminateSessionContainer(containerId) {
      case Ok(_) -> ()
      case Err(_) -> ()
    }
  }

  match CloudAgents.SessionStore.resetSessionContainer(id, CloudAgents.Auth.requestScope()) {
    case Ok(_) -> return Ok(())
    case Err(e) -> return Err(Web.internalError("failed to reset session status: " + CloudAgents.Db.dbErrorMessage(e)))
  }
}

/// Switch the active model for a session (stays on the same harness).
/// The next message will use this model; existing transcript is unaffected.
pub func updateSessionModel(id: in String, req: in UpdateSessionRequest): Result[Unit, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  if req.model.length == 0 {
    return Err(Web.badRequest("model is required"))
  }
  if not isSafeModelName(req.model) {
    return Err(Web.badRequest("model contains invalid characters or is too long"))
  }
  val maybeSession = match getSession(id, CloudAgents.Auth.requestScope()) {
    case Ok(m) -> m
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  match maybeSession {
    case None -> return Err(Web.notFound("Session not found"))
    case Some(_) -> match CloudAgents.SessionStore.updateSessionModel(id, CloudAgents.Auth.requestScope(), req.model) {
      case Ok(_) -> return Ok(())
      case Err(e) -> return Err(Web.internalError("failed to update model: " + CloudAgents.Db.dbErrorMessage(e)))
    }
  }
}

pub func archiveSession(id: in String): Result[Unit, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val maybeSession = match getSession(id, CloudAgents.Auth.requestScope()) {
    case Ok(m) -> m
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  match maybeSession {
    case None -> return Err(Web.notFound("Session not found"))
    case Some(_) -> match CloudAgents.SessionStore.updateSessionArchived(id, CloudAgents.Auth.requestScope(), "1") {
      case Ok(_) -> return Ok(())
      case Err(e) -> return Err(Web.internalError("failed to archive session: " + CloudAgents.Db.dbErrorMessage(e)))
    }
  }
}

pub func unarchiveSession(id: in String): Result[Unit, Web.ApiError] {
  if id.length == 0 {
    return Err(Web.badRequest("id is required"))
  }
  val maybeSession = match getSession(id, CloudAgents.Auth.requestScope()) {
    case Ok(m) -> m
    case Err(e) -> return Err(Web.internalError("session lookup failed: " + CloudAgents.Db.dbErrorMessage(e)))
  }
  match maybeSession {
    case None -> return Err(Web.notFound("Session not found"))
    case Some(_) -> match CloudAgents.SessionStore.updateSessionArchived(id, CloudAgents.Auth.requestScope(), "0") {
      case Ok(_) -> return Ok(())
      case Err(e) -> return Err(Web.internalError("failed to unarchive session: " + CloudAgents.Db.dbErrorMessage(e)))
    }
  }
}

/// Retrieve service health, including a live database probe.
pub func checkHealth(): Result[String, Web.ApiError] {
  match CloudAgents.Repository.ping() {
    case Ok(_) -> return Ok("Healthy")
    case Err(e) -> {
      // /api/health is reachable unauthenticated; the raw DB error can include
      // connection details, so log the detail server-side and return a
      // generic message to the caller (#55).
      println("WARNING: health probe failed: " + CloudAgents.Db.dbErrorMessage(e))
      return Err(Web.internalError("database unavailable"))
    }
  }
}

/// List all sessions for the authenticated user, as a typed response.
///
/// NOT wired into the router: `/api/sessions` is already served by
/// `listSessions()`/`RouteListSessions` above (a hand-built JSON string via
/// `CloudAgents.SessionStore.sessionSummariesJson()`), which is what
/// `src/main.l` actually registers with `Web.addGet`. `@get(...)` on a
/// handler here does NOT self-register a route in this Web version —
/// confirmed by grepping the built `CloudAgents.dll` for the `/api/sessions`
/// literal, which appears exactly once, from `main.l`'s manual
/// `Web.addGet` call (see docs/review-2026-07-03.md's "dead code" section,
/// which already flagged `@get`/`@post` as unconfirmed-live). This type
/// exists for a future typed `/api/sessions` response; do not add a second
/// route registration for it without first removing/renaming the existing
/// one, since both would otherwise claim the same path.
///
/// This function previously assigned `CloudAgents.SessionStore.getSessions()`
/// — a `Result[AgentSessionArray, DbError]` — directly into `sessions:
/// slice[AgentSession]` with neither the `Result` unwrapped nor the extern
/// `AgentSessionArray` (a raw .NET array, see session_manager.l) converted to
/// a Lyric `slice`. That type-invalid construction compiled with no error or
/// warning (`lyric build`/`lyric check` both silently accepted it) but
/// produced malformed IL: at runtime it corrupted JIT codegen for unrelated
/// methods across the whole `output = "single"` bundle — every
/// `CloudAgents.Handlers` handler plus the entirely separate
/// `CloudAgents.Callbacks`-family packages compiled into the same DLL all
/// started throwing a bare `System.InvalidProgramException` ("Common
/// Language Runtime detected an invalid program"), exactly the corruption
/// class documented in docs/BUILD.md's Bug 5 and lyric-lang#6232/#6134/#6133
/// (all three confirmed fixed as of lyric 0.7.3 — docs/lyric/gotchas.md no
/// longer documents that family for that reason; this project now pins
/// 0.7.5, which also has the fix),
/// but via a new trigger: a type-invalid record-field assignment slipping
/// past the type checker, not an async/await ordering issue. That specific
/// gap is also closed on 0.7.3 — the same assignment now fails at compile
/// time (error[T0104]) instead of reaching the JIT at all. Confirmed by
/// fixing exactly this construction (match on the Result, hand-roll the
/// array-to-slice copy below) and re-running the full suite: the ~24
/// failures across CloudAgents.SessionTests and every CloudAgents.Callbacks-
/// family suite (CallbacksTests, CallbacksV2Tests, RepoTasksTests,
/// NotifyTests, RepoArtifactsTests) all cleared. No upstream issue was filed
/// for this specific trigger since a source-level fix was found; the
/// `match`-based fix below stays regardless of toolchain, since it's a real
/// logic fix, not a workaround for a compiler defect.
@generate(Json)
pub record ListSessionsResponse {
  pub sessions: slice[AgentSession]
}

pub func listSessionsResponse(authHeader: in String = ""): Result[ListSessionsResponse, Web.ApiError] {
  match CloudAgents.SessionStore.getSessions(CloudAgents.Auth.requestScope()) {
    case Ok(arr) -> {
      var sessions: slice[AgentSession] = []
      var i = 0
      val len = CloudAgents.SessionStore.getSessionArrayLength(arr)
      while i < len {
        sessions = sessions.append(CloudAgents.SessionStore.getSessionArrayValue(arr, i))
        i = i + 1
      }
      return Ok(ListSessionsResponse(sessions = sessions))
    }
    case Err(e) -> return Err(Web.internalError("failed to list sessions: " + CloudAgents.Db.dbErrorMessage(e)))
  }
}
