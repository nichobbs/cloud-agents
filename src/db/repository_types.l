//! The records the store facade (`CloudAgents.Repository`, which re-exports this package) and the Postgres
//! implementations (`CloudAgents.PgStore.*`) share, with the small helpers both need. A leaf: the facade and the
//! implementations may not import each other (B0020), so what they share lives here.
@runtime_checked
package CloudAgents.Repository.Types

import Std.Core
import Std.Uuid
import Std.File
import CloudAgents.Crypto
import CloudAgents.GraphIngestOutbox
import CloudAgents.Pg
import CloudAgents.Scope
import CloudAgents.Db
import CloudAgents.ToolPolicy
import CloudAgents.Capture
import CloudAgents.Ledger.Schema
import Std.Collections
import extern System.Environment as Env
import extern System.String as DotNetString

@generate(Json)
pub record Message {
  pub id: String
  pub sessionId: String
  pub role: String
  pub content: String
  pub seq: String
  pub createdAt: String
}

@generate(Json)
pub record Comment {
  pub id: String
  pub messageId: String
  pub sessionId: String
  pub body: String
  pub createdAt: String
}

@generate(Json)
pub record Todo {
  pub id: String
  pub sessionId: String
  pub messageId: String
  pub note: String
  pub done: String
  pub createdAt: String
  /// 'pending' | 'in_progress' | 'done' (migration 0021). `done` is the
  /// derived two-state view and stays in lockstep.
  pub status: String
}

@generate(Json)
pub record Prompt {
  pub id: String
  pub userId: String
  pub name: String
  pub body: String
  pub useCount: String
  pub createdAt: String
  pub updatedAt: String
  pub tags: slice[String]
}

@generate(Json)
pub record PromptList {
  pub prompts: slice[Prompt]
}

@generate(Json)
pub record MessageList {
  pub messages: slice[Message]
}

@generate(Json)
pub record CommentList {
  pub comments: slice[Comment]
}

@generate(Json)
pub record TodoList {
  pub todos: slice[Todo]
}

// Std.Time.Instant.now() emits a broken extern binding in the current
// toolchain — it fails at runtime with "Method not found: 'Void
// System.DateTime.now()'" (lowercase `now`, which the BCL has never had).
// Surfaced by the live-DB tests, the first code path to ever execute this;
// bind the BCL clock directly instead. See docs/lyric/gotchas.md.
extern type DateTimeOffset = "System.DateTimeOffset"

@externTarget("System.DateTimeOffset.get_UtcNow")
func dtoUtcNow(): DateTimeOffset = ()

@externInstance
@externTarget("System.DateTimeOffset.ToUnixTimeMilliseconds")
func dtoToUnixMillis(t: in DateTimeOffset): Long = ()

/// Wall-clock epoch milliseconds as the TEXT the schema stores. Exported so
/// other storage packages (SessionStore) share one working clock binding.
pub func nowMillis(): String {
  return toString(dtoToUnixMillis(dtoUtcNow()))
}

/// Wall-clock epoch milliseconds as a numeric Long, for callers that compare or
/// subtract timestamps (e.g. the streaming run loop's elapsed-time cap) rather
/// than store them as TEXT.
pub func nowMillisLong(): Long {
  return dtoToUnixMillis(dtoUtcNow())
}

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

/// Parse a run of decimal digits into an Int, ignoring non-digit characters.
pub func parseNatString(s: in String): Int {
  var n = 0
  var i = 0
  while i < s.length {
    val d = digitValue(s.substring(i, 1))
    if d >= 0 {
      n = n * 10 + d
    }
    i = i + 1
  }
  return n
}

/// The poll-loop-relevant view of one changed todo, for `todo_update` SSE
/// forwarding — deliberately NOT the full Todo record (and not JSON-generated),
/// so the wire shape shim/frontend already decode stays untouched.
pub record TodoUpdate {
  pub id: String
  pub note: String
  pub status: String
  pub updatedAt: String
}

/// A (prompt_id, tag) pair, used to attach tags to a whole list of prompts from
/// a single query rather than one lookup per prompt (#246).
pub record PromptTag {
  pub promptId: String
  pub tag: String
}

// ─── Credentials ─────────────────────────────────────────────────────────────
//
// Values are AES-256-CBC + HMAC-SHA256 encrypted (CloudAgents.Crypto) before they touch the database,
// and decrypted only when building a container's environment — never returned
// to any HTTP response. The store surfaces credential *names* to the API, not
// their values.
@generate(Json)
pub record CredentialName {
  pub name: String
  pub updatedAt: String
}

@generate(Json)
pub record CredentialNameList {
  pub credentials: slice[CredentialName]
}

/// One decrypted secret ready to inject into a container's environment.
pub record CredentialValue {
  pub name: String
  pub value: String
}

/// What a profile says about credentials: whether it resolves, its mode (`all` or
/// `selected`) and, in `selected` mode, the names it grants.
pub record ProfileCredentialInfo {
  pub found: Bool
  pub mode: String
  pub grants: slice[String]
}

/// Failure at the credential layer: either the database or the crypto boundary.
pub union CredentialError {
  case Db(error: CloudAgents.Db.DbError)
  case Crypto(error: CloudAgents.Crypto.CryptoError)
}

// ─── GitHub OAuth token refresh ─────────────────────────────────────────────────
//
// Most GitHub OAuth Apps issue non-expiring user tokens, but ones enrolled in
// GitHub's "expiring user access tokens" feature (common for corporate/
// enterprise-governed OAuth Apps) additionally return a refresh_token,
// expires_in, and refresh_token_expires_in on exchange. A tenant with no row
// here simply has a non-expiring token — the common case is unaffected.
/// A tenant's decoded GitHub OAuth refresh-token status.
pub record GitHubOAuthRefreshStatus {
  pub refreshToken: String
  pub accessTokenExpired: Bool
  pub refreshTokenExpired: Bool
}

// ─── Profiles ──────────────────────────────────────────────────────────────────
//
// A per-container policy: which harness runs, what network access the container
// gets, and which credentials are injected (least privilege). See
// CloudAgents.Db profiles DDL for the field vocabulary. The `credentials` slice
// on the record is the set of granted credential names (empty unless
// credentialMode == "selected").
@generate(Json)
pub record Profile {
  pub id: String
  pub userId: String
  pub name: String
  pub harness: String
  pub networkPolicy: String
  pub credentialMode: String
  pub credentials: slice[String]
  pub skillIds: slice[String]
  pub subagentIds: slice[String]
  pub mcpServerIds: slice[String]
  pub toolMode: String
  pub tools: slice[String]
  /// Run as the harness user before the harness, once per distinct content
  /// (docker/user-tools.sh, docs/tool-installs.md). "" for none.
  pub setupScript: String
  /// Harnesses/models delegate-task may use: comma-separated HARNESS or
  /// HARNESS:MODEL-GLOB patterns (docs/delegation.md). "" for no limit.
  pub delegateAllow: String
  pub createdAt: String
  pub updatedAt: String
}

@generate(Json)
pub record ProfileList {
  pub profiles: slice[Profile]
}

@generate(Json)
pub record Run {
  pub id: String
  pub sessionId: String
  pub userId: String
  pub promptPreview: String
  pub harness: String
  pub model: String
  pub status: String
  pub startedAt: String
  pub endedAt: String
}

@generate(Json)
pub record RunList {
  pub runs: slice[Run]
}

// ─── Session repositories (multi-repo sessions) ─────────────────────────────
//
// Extra git repositories linked to a session beyond its primary repo, so an
// agent can work across several checkouts in one run. Access is always scoped
// through an owner-checked session lookup in the handler layer (the table has
// no user_id of its own), the same indirection comments/todos use.
@generate(Json)
pub record SessionRepo {
  pub id: String
  pub sessionId: String
  pub repoUrl: String
  pub branch: String
  pub createdAt: String
}

@generate(Json)
pub record SessionRepoList {
  pub repos: slice[SessionRepo]
}

// ─── Session groups (tree) ───────────────────────────────────────────────────
//
// User-owned, tree-shaped groups sessions can be filed under (migration
// 0029). userId is passed explicitly (the handlers capture
// CloudAgents.Auth.currentUserId()) and scopes every statement; the record
// carries only the wire-shape fields (no userId), matching
// selectSessionGroupsSql's projection.
@generate(Json)
pub record SessionGroup {
  pub id: String
  pub name: String
  pub parentId: String
  pub createdAt: String
}

@generate(Json)
pub record SessionGroupList {
  pub groups: slice[SessionGroup]
}

// ─── Webhooks (transactional outbox) ─────────────────────────────────────────────
//
// Registered target URLs + an outbox of run-completion events. HTTP delivery is
// external (a worker polls listPendingWebhookEvents and marks rows delivered),
// so this layer is pure storage — see CloudAgents.Db for the design note.
@generate(Json)
pub record Webhook {
  pub id: String
  pub userId: String
  pub url: String
  pub createdAt: String
}

@generate(Json)
pub record WebhookList {
  pub webhooks: slice[Webhook]
}

@generate(Json)
pub record WebhookEvent {
  pub id: String
  pub userId: String
  pub sessionId: String
  pub runId: String
  pub status: String
  pub createdAt: String
}

@generate(Json)
pub record WebhookEventList {
  pub events: slice[WebhookEvent]
}

// ─── Library: skills, subagents, MCP servers ───────────────────────────────────
//
// A per-user library of harness-agnostic building blocks, grantable to
// profiles exactly like credentials (profile_skills/profile_subagents/
// profile_mcp_servers mirror profile_credentials). See CloudAgents.Db's
// "Library" section for the field vocabulary. Name/content validation lives
// in CloudAgents.Library (the handler package) — these functions trust an
// already-validated caller, matching addProfile/updateProfile above.
@generate(Json)
pub record Skill {
  pub id: String
  pub userId: String
  pub name: String
  pub description: String
  pub body: String
  pub createdAt: String
  pub updatedAt: String
}

@generate(Json)
pub record SkillList {
  pub skills: slice[Skill]
}

@generate(Json)
pub record Subagent {
  pub id: String
  pub userId: String
  pub name: String
  pub description: String
  pub systemPrompt: String
  pub model: String
  pub createdAt: String
  pub updatedAt: String
}

@generate(Json)
pub record SubagentList {
  pub subagents: slice[Subagent]
}

/// transport: 'stdio' (command + args + env) | 'url' (remote endpoint).
/// enabled: '1' | '0' (TEXT flag, matching AgentSession.isArchived's
/// convention) — '0' means saved but withheld from every profile's
/// container injection (see mcpServersForProfile below), for a server whose
/// required credential/config isn't in place yet.
@generate(Json)
pub record McpServer {
  pub id: String
  pub userId: String
  pub name: String
  pub transport: String
  pub command: String
  pub args: slice[String]
  pub url: String
  pub env: slice[String]
  pub createdAt: String
  pub updatedAt: String
  pub enabled: String = "1"
  // Literal "Name=Value" HTTP header entries — only meaningful for
  // transport 'url' (see CloudAgents.Db.mcpServerHeadersSchemaSql). No
  // default (like `args`/`env` above): every construction site is updated
  // explicitly rather than relying on slice-typed record-field defaults,
  // which have no precedent elsewhere in this codebase.
  pub headers: slice[String]
}

@generate(Json)
pub record McpServerList {
  pub mcpServers: slice[McpServer]
}

// ─── GitHub OAuth token-validation cache ────────────────────────────────────
//
// Successful bearer validations (api.github.com/user round trips) are cached
// for a short TTL, keyed by the token's SHA-256 so the table never stores a
// usable secret. Reads exclude expired rows in SQL (CAST comparison, like the
// warm-reap query); writes opportunistically sweep expired rows first.
/// A cached, still-valid token validation.
pub record GitHubTokenCacheEntry {
  pub userId: String
  pub login: String
}

// ─── Phase 6: MCP callbacks ──────────────────────────────────────────────────
//
// Permission requests / user questions / allow-always rules / progress
// (docs/phase6-mcp-callbacks.md; schema in CloudAgents.Db). Every function
// here is deliberately UNSCOPED by user_id: a container's callback bearer
// token (verified one layer up, in CloudAgents.Callbacks) is the
// authorization, not a user identity the container doesn't have — and the
// human "answer" path derives its ownership check from the parent session
// lookup (CloudAgents.SessionStore.getSession, owner-scoped) before ever
// reaching these functions, the same indirection comments/todos use via
// getMessageSessionId.
@generate(Json)
pub record PermissionRequest {
  pub id: String
  pub sessionId: String
  pub toolName: String
  pub inputJson: String
  pub status: String
  pub updatedInputJson: String
  pub note: String
  pub createdAt: String
  pub decidedAt: String
}

@generate(Json)
pub record UserQuestion {
  pub id: String
  pub sessionId: String
  pub question: String
  pub optionsJson: String
  pub status: String
  pub answer: String
  pub createdAt: String
  pub decidedAt: String
}

@generate(Json)
pub record SessionProgress {
  pub summary: String
  pub percent: String
}

// ─── Phase 6 §7: request_secret ──────────────────────────────────────────────
//
// docs/phase6-mcp-callbacks.md §7.1. `secret_requests` is the audit trail
// itself (name, reason, decision-as-status, timestamps) — there is
// deliberately no column anywhere in this table for the credential value.
// The decrypted value is fetched fresh from CloudAgents.Repository's
// existing encrypted credential store (decryptedCredentialValue) only at
// the moment of first delivery, by CloudAgents.Callbacks, and is never
// passed into or returned from any function in this section.
@generate(Json)
pub record SecretRequest {
  pub id: String
  pub sessionId: String
  pub name: String
  pub reason: String
  pub status: String
  pub createdAt: String
  pub decidedAt: String
}

// ─── Phase 6 §7: report_artifact ─────────────────────────────────────────────
//
// docs/phase6-mcp-callbacks.md §7.3. Metadata only — bytes live on disk
// under artifactsBaseDir()/<sessionId>/<storedName>; CloudAgents.Callbacks
// owns the actual file I/O, this section only owns the DB row.
@generate(Json)
pub record Artifact {
  pub id: String
  pub sessionId: String
  pub fileName: String
  pub storedName: String
  pub mimeType: String
  pub description: String
  pub sizeBytes: String
  pub createdAt: String
  pub repoKey: String
  pub ownerUserId: String
}

// ─── Session attachments (chat uploads) ──────────────────────────────────────
//
// Metadata only — bytes live on disk under
// attachmentsBaseDir()/<sessionId>/<storedName>; CloudAgents.Handlers owns
// the actual file I/O (mirrors the Phase 6 §7 artifacts section above, the
// same split but for container-reported output rather than user input).
// `messageId` is '' until linkAttachmentToMessage sets it, right after the
// user message row is created — an upload is validated and written to disk
// BEFORE the message exists, so the message id can't be known at insert time.
@generate(Json)
pub record Attachment {
  pub id: String
  pub sessionId: String
  pub messageId: String
  pub fileName: String
  pub storedName: String
  pub mimeType: String
  /// 'image' or 'document', derived from mimeType at upload time.
  pub kind: String
  pub sizeBytes: String
  pub createdAt: String
}

// ─── Phase 7: repo-scoped memory (remember / recall) ─────────────────────────
//
// docs/phase7-autonomy.md §4. Memory is scoped to (user_id, repo_key); the
// callback handler resolves both from the session (owner + normalized
// repo_url) before calling in here.
/// A session's owning user id + primary repo_url, resolved together for the
/// container-originated memory endpoints (unscoped by current identity).
pub record SessionOwnerRepo {
  pub userId: String
  pub repoUrl: String
}

/// One stored memory entry (the API-relevant columns of a `memory` row).
pub record MemoryRecord {
  pub memKey: String
  pub value: String
  pub updatedAt: String
}

// ─── Phase 7 §8: repo-scoped task list (add_task / list_tasks / complete_task)
//
// docs/phase7-autonomy.md §8. A cross-session, repo-scoped worklist with an
// open->done lifecycle, distinct from the session ledger's per-session work
// items (docs/session-ledger.md): this is an agent-completable
// shared backlog scoped to (user_id, repo_key), reusing sessionOwnerAndRepo
// and CloudAgents.RepoKey exactly as the memory slice does.
/// One stored task (the API-relevant columns of a `repo_tasks` row).
pub record RepoTask {
  pub id: String
  pub description: String
  pub status: String
  pub createdAt: String
  pub updatedAt: String
}

/// The outcome of a capped task creation: whether a new row was actually
/// written (false = the open-task cap blocked it), and the id that was (or
/// would have been) minted — a record rather than a tuple since this crosses
/// the CloudAgents.Callbacks package boundary (idioms: named records over
/// tuples for pub functions).
pub record AddTaskResult {
  pub created: Bool
  pub id: String
}

/// The result of attempting to complete a task: whether it existed in this
/// exact (user, repo) scope at all, and if so, whether this call is the one
/// that flipped it to done (as opposed to it already being done — a
/// no-op success per complete_task's idempotency contract, docs/phase7 §8).
pub union CompleteTaskOutcome {
  case TaskNotFound
  case TaskAlreadyDone
  case TaskCompleted
}

// ─── Phase 7 §5: notify ─────────────────────────────────────────────────────────
//
// docs/phase7-autonomy.md §5. A fire-and-forget push a container sends the
// human at a milestone (done/blocked/needs input). Session-scoped, unlike
// memory — notify has no repo-scoping story in v1.
pub record Notification {
  pub id: String
  pub sessionId: String
  pub level: String
  pub summary: String
  pub createdAt: String
  pub readAt: String
}

// ─── Session highlights ─────────────────────────────────────────────────────────
//
// Migration 0022: notable items an operator-configured summarizer model
// extracted from agent responses (discoveries, issues, workarounds, reverts,
// incomplete work) — see CloudAgents.Highlights. `highlight_scans` tracks the
// highest transcript seq already scanned per session so a refresh only ever
// summarizes new agent messages.
/// One stored highlight row.
@generate(Json)
pub record Highlight {
  pub id: String
  pub sessionId: String
  pub messageId: String
  pub kind: String
  pub title: String
  pub detail: String
  pub createdAt: String
}

@generate(Json)
pub record HighlightList {
  pub highlights: slice[Highlight]
}

/// The hash-chain cursor a fresh run's capture must resume from: one past the
/// highest stored seq, and that highest event's own hash (the `prevHash` the
/// next captured event must chain from). Defaults to (0, "") — a fresh
/// chain's start — when the session has no captured events yet.
pub record SessionEventCursor {
  pub nextSeq: Long = 0.toLong()
  pub lastHash: String = ""
}

// ─── Phase 8: scheduled jobs (docs/phase8-scheduling.md) ────────────────────
//
// A job pairs a prompt + optional profile with either a one-shot run time, a
// recurring interval, or both. `sessionId` starts empty; the first trigger
// creates a session (or, for a job an in-container schedule_job call
// created, attaches the calling session immediately) and every later trigger
// continues that same session, so the agent's work accumulates across runs.
pub record ScheduledJob {
  pub id: String
  pub userId: String
  pub name: String
  pub prompt: String
  pub profileId: String
  pub repoUrl: String
  pub branch: String
  pub harness: String
  pub model: String
  pub runAt: String
  pub intervalSeconds: String
  pub nextRunAt: String
  pub lastRunAt: String
  pub sessionId: String
  pub status: String
  pub createdAt: String
}

/// A job this caller claimed to fire (docs/phase11-postgres-tenancy.md
/// §5.3a). The claim has already stamped the row's `last_run_at` with
/// `claimedAt` and advanced its schedule (`claimedNextRunAt`, "" for a
/// one-shot, which the claim also marked `completed`), so no other caller can
/// fire the same slot and nothing needs recording after the run. `job` is the
/// row as it was just before the claim: its `nextRunAt` is the slot it was
/// due at. `tenantScope` is the job owner's scope in the job's tenant; the
/// whole run happens in it.
pub record ClaimedJob {
  pub tenantScope: CloudAgents.Pg.TenantScope
  pub job: ScheduledJob
  pub claimedAt: String
  pub claimedNextRunAt: String
  pub claimedStatus: String
}

// ─── Graph ingest outbox (docs/capture-ingest-outbox.md) ────────────────────
//
// Durable, at-least-once storage for the runner's provenance-object POST to
// the platform's graph service, replacing the old fire-and-forget send.
// `CloudAgents.GraphIngestDrain` (src/handlers/graph_ingest_drain.l) is the
// only caller of the write accessors below — this layer is pure storage,
// same division as the webhook outbox above.
/// One durable outbox row: a session's emitted graph-ingest body, its
/// delivery destination, and its retry state.
@generate(Json)
pub record GraphIngestOutboxRow {
  pub id: String
  pub sessionId: String
  pub body: String
  pub url: String
  pub createdAt: String
  pub attempts: String
  pub nextAttemptAt: String
  pub lastError: String
  pub deliveredAt: String
}

/// A row a drain has claimed, with the scope its outcome is recorded under.
pub record ClaimedGraphIngest {
  pub tenantScope: CloudAgents.Pg.TenantScope
  pub row: GraphIngestOutboxRow
}

// ─── Run history ───────────────────────────────────────────────────────────────
//
// A compact per-run record (status + timing + a bounded prompt preview) for
// history/usage views. The full prompt lives in `messages`; this table is the
// lifecycle/audit surface. Scoped by user_id.
val runPreviewMaxLen = 500

/// First `runPreviewMaxLen` characters of a prompt, for the lean run record.
pub func promptPreview(prompt: in String): String {
  if prompt.length <= runPreviewMaxLen {
    return prompt
  }
  return prompt.substring(0, runPreviewMaxLen)
}

/// Base directory for uploaded attachment bytes, mirroring artifactsBaseDir's
/// override convention: CLOUD_AGENTS_ATTACHMENTS_DIR when set, else a
/// relative default in the working directory. Actual files live at
/// `<this>/<sessionId>/<storedName>`. Exported so CloudAgents.Handlers (which
/// owns the file I/O) and CloudAgents.Docker (which bind-mounts a session's
/// directory into the runner container) share one definition.
pub func attachmentsBaseDir(): String {
  val p = Env.GetEnvironmentVariable("CLOUD_AGENTS_ATTACHMENTS_DIR")
  if DotNetString.IsNullOrEmpty(p) {
    return "cloud-agents-attachments"
  }
  return p
}

pub func copyFileIfExists(sourcePath: in String, targetDir: in String, targetPath: in String): Unit {
  match Std.File.readBytes(sourcePath) {
    case Ok(b) -> {
      match Std.File.createDir(targetDir) {
        case Ok(_) -> ()
        case Err(_) -> ()
      }
      match Std.File.writeBytes(targetPath, b) {
        case Ok(_) -> ()
        case Err(_) -> ()
      }
    }
    case Err(_) -> ()
  }
}

pub func credentialErrorMessage(e: in CredentialError): String {
  return match e {
    case Db(dbErr) -> CloudAgents.Db.dbErrorMessage(dbErr)
    case Crypto(cErr) -> CloudAgents.Crypto.cryptoErrorMessage(cErr)
  }
}

extern type CultureInfo = "System.Globalization.CultureInfo"

@externTarget("System.Globalization.CultureInfo.get_InvariantCulture")
func invariantCulture(): CultureInfo = ()

// The (format, provider) overload, so the format is rendered against the
// invariant culture — NOT the process's current culture (#1022). Some cultures
// shape digits (e.g. Arabic-Indic) or otherwise alter numeric output; the
// checkpoint format requires ASCII `YYYY-MM-DDTHH:MM:SSZ`, and this timestamp
// feeds content-addressed ids, so a culture-dependent rendering would be wrong.
@externInstance
@externTarget("System.DateTimeOffset.ToString")
func dtoToStringFmt(t: in DateTimeOffset, format: in String, provider: in CultureInfo): String = ()

/// Wall-clock instant as a strict RFC 3339 UTC second-precision timestamp
/// (`YYYY-MM-DDTHH:MM:SSZ`) — the format the Testamur checkpoint format requires
/// for `Session.startedAt`/`Step.at` (`Model.isRfc3339UtcSeconds`). `dtoUtcNow()`
/// is a UTC `DateTimeOffset`, so the literal `Z` is correct. Rendered against the
/// INVARIANT culture (#1022) so no locale can shape the digits/separators. Shared
/// so the runner (`docker_manager.l`) can stamp a checkpoint's `startedAt` without
/// re-binding the clock. `'T'`/`'Z'` are quoted as literals (both are custom-format
/// letters in .NET and would otherwise be interpreted or throw).
pub func nowRfc3339Utc(): String {
  return dtoToStringFmt(dtoUtcNow(), "yyyy-MM-dd'T'HH:mm:ss'Z'", invariantCulture())
}
