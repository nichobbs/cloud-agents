//! The store facade: persistence for the conversation transcript, comments,
//! todos and the rest of the app's data. Its functions delegate to the
//! Postgres implementations in `src/pgstore/*.l` (`CloudAgents.PgStore.*`),
//! which map result rows to the domain records declared here. This is the
//! seam the HTTP handlers depend on — they never see SQL or `extern`
//! handles, only records and `Result`.
@runtime_checked
package CloudAgents.Repository

import Std.Core
import Std.Uuid
import Std.File
pub use CloudAgents.Repository.Types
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
import CloudAgents.PgStore
import CloudAgents.PgStore.Credentials
import CloudAgents.PgStore.GraphIngest
import CloudAgents.PgStore.IngressKeys
import CloudAgents.PgStore.PlatformMintKeys
import CloudAgents.PgStore.Interactive
import CloudAgents.PgStore.Jobs
import CloudAgents.PgStore.Library
import CloudAgents.PgStore.Messages
import CloudAgents.PgStore.Prompts
import CloudAgents.PgStore.SessionData
import CloudAgents.PgStore.SessionEvents
import CloudAgents.PgStore.TenantGithubApps
import CloudAgents.PgStore.TokenCache
import CloudAgents.PgStore.Webhooks

/// A liveness probe against the database.
pub func ping(): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.ping()
}

/// Append a message to a session's transcript and return the stored record
/// (with its freshly minted id and sequence number).
pub func addMessage(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, role: in String, content: in String
): Result[Message, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Messages.addMessage(sessionId, sc, role, content)
}

/// All messages in a session, oldest first.
pub func listMessages(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[slice[Message], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Messages.listMessages(sessionId, sc)
}

/// Full-text search across every message in the caller's own sessions,
/// newest first. `term` is the user's raw search text: each whitespace-
/// separated word must match as a prefix (the Postgres store turns it into a
/// safe prefix tsquery over `messages.search_vector`). A term with no words
/// matches nothing.
pub func searchMessages(
  sc: in CloudAgents.Pg.TenantScope, term: in String, limit: in Int
): Result[slice[Message], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Messages.searchMessages(sc, term, limit)
}

/// Look up the session that owns a message. Used to bind comments to the
/// correct session without trusting client-supplied sessionId values.
pub func getMessageSessionId(
  messageId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[String], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Messages.getMessageSessionId(messageId, sc)
}

/// Attach a comment to a message.
pub func addComment(
  messageId: in String, sc: in CloudAgents.Pg.TenantScope, sessionId: in String, body: in String
): Result[Comment, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Messages.addComment(messageId, sc, sessionId, body)
}

/// All comments on a message, oldest first.
pub func listComments(
  messageId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[slice[Comment], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Messages.listComments(messageId, sc)
}

/// Create a todo / bookmark, optionally anchored to a message (pass "" for a
/// free-standing todo). New todos start 'pending'.
pub func addTodo(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, messageId: in String, note: in String
): Result[Todo, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Messages.addTodo(sessionId, sc, messageId, note)
}

/// Replace a session's plan-ingested todos (source = 'plan') with the
/// agent's latest restated plan, in a SINGLE transaction (#791 — the same
/// delete+insert-multiple shape addPromptWithTags runs transactionally, so
/// a partial failure can never leave the plan half-replaced). `notes` and
/// `statuses` are parallel slices (extra entries in the longer one are
/// ignored); each row is anchored to `messageId`, the agent message the
/// plan was parsed from. Never touches human/tool-created rows (source '').
pub func replacePlanTodos(
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  messageId: in String,
  notes: in slice[String],
  statuses: in slice[String],
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Messages.replacePlanTodos(sessionId, sc, messageId, notes, statuses)
}

/// Set a todo's lifecycle status directly (pending/in_progress/done) — the
/// three-state counterpart of toggleTodo. `done` is kept in lockstep by the
/// SQL itself. Validation of the status literal happens in the handlers.
pub func setTodoStatus(
  id: in String, sc: in CloudAgents.Pg.TenantScope, status: in String
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Messages.setTodoStatus(id, sc, status)
}

/// Todos changed strictly after `afterUpdatedAt`, oldest change first —
/// mirrors artifactsCreatedAfter for SSE emission.
pub func todosUpdatedAfter(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, afterUpdatedAt: in String
): Result[slice[TodoUpdate], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Messages.todosUpdatedAfter(sessionId, sc, afterUpdatedAt)
}

/// Look up the session that owns a todo — the container-originated status
/// endpoint verifies the todo belongs to the calling session before mutating
/// it (mirrors getMessageSessionId).
pub func getTodoSessionId(
  id: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[String], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Messages.getTodoSessionId(id, sc)
}

/// All todos for a session, newest first.
pub func listTodos(sessionId: in String, sc: in CloudAgents.Pg.TenantScope): Result[slice[Todo], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Messages.listTodos(sessionId, sc)
}

/// Flip a todo's done flag.
pub func toggleTodo(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Messages.toggleTodo(id, sc)
}

/// Delete a todo.
pub func deleteTodo(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Messages.deleteTodo(id, sc)
}

/// Replace a prompt's tag set atomically (clear, then insert each). Returned by
/// callers through executeTransaction so the set is consistent on partial fail.
pub func setPromptTags(
  promptId: in String, sc: in CloudAgents.Pg.TenantScope, tags: in slice[String]
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Prompts.setPromptTags(promptId, sc, tags)
}

/// Save a new prompt to a user's library and return the stored record (no tags
/// yet). Kept for callers/tests that don't set tags; the handler uses the
/// transactional addPromptWithTags.
pub func addPrompt(
  sc: in CloudAgents.Pg.TenantScope, name: in String, body: in String
): Result[Prompt, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Prompts.addPrompt(sc, name, body)
}

/// Save a new prompt AND its tag set in a single transaction (#244), returning
/// the stored record with tags attached — so the prompt row and its tags are
/// never left inconsistent by a partial failure.
pub func addPromptWithTags(
  sc: in CloudAgents.Pg.TenantScope, name: in String, body: in String, tags: in slice[String]
): Result[Prompt, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Prompts.addPromptWithTags(sc, name, body, tags)
}

/// All prompts in a user's library, alphabetical by name (each with its tags).
pub func listPrompts(sc: in CloudAgents.Pg.TenantScope): Result[slice[Prompt], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Prompts.listPrompts(sc)
}

/// A user's prompts, most-used first (ties alphabetical).
pub func listPromptsByUsage(sc: in CloudAgents.Pg.TenantScope): Result[slice[Prompt], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Prompts.listPromptsByUsage(sc)
}

/// A user's prompts carrying a given tag, alphabetical by name. Each prompt
/// carries its *full* tag set (not just the filter tag). Fetches the matching
/// rows and all tag pairs in two queries rather than a per-prompt getPrompt
/// round trip (#339), reusing the same batching as listPrompts (#246).
pub func listPromptsByTag(
  sc: in CloudAgents.Pg.TenantScope, tag: in String
): Result[slice[Prompt], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Prompts.listPromptsByTag(sc, tag)
}

/// A single prompt owned by a user (with tags), or None.
pub func getPrompt(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Option[Prompt], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Prompts.getPrompt(id, sc)
}

/// Update a prompt's name/body. Returns the number of rows affected (0 when
/// the prompt does not exist or is not owned by the user — the handler maps
/// that to 404).
pub func updatePrompt(
  id: in String, sc: in CloudAgents.Pg.TenantScope, name: in String, body: in String
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Prompts.updatePrompt(id, sc, name, body)
}

/// Update a prompt's name/body AND replace its tag set in one transaction
/// (#244). Returns rows affected on the prompt (0 = not found / not owned) —
/// taken from the transaction's own UPDATE on the prompts row (deliberately
/// the last statement), not from the pre-check below, so a prompt removed by
/// a concurrent request between the pre-check and this transaction correctly
/// reports 0 rather than a stale 1 (same class of gap as #238, fixed the same
/// way here since executeTransaction now returns a rows-affected count).
pub func updatePromptWithTags(
  id: in String,
  sc: in CloudAgents.Pg.TenantScope,
  name: in String,
  body: in String,
  tags: in slice[String],
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Prompts.updatePromptWithTags(id, sc, name, body, tags)
}

/// Record one use of a prompt. Returns rows affected (0 = not found).
pub func markPromptUsed(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Prompts.markPromptUsed(id, sc)
}

/// Delete a prompt and its tags in one transaction (#254), consistent with the
/// atomicity standard used for profiles and prompt writes. Returns rows
/// affected on the prompt (0 = not found) — taken from the transaction's own
/// DELETE on the prompts row (deliberately the last statement), not from the
/// pre-check below, for the same reason as deleteProfile (#238).
pub func deletePrompt(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Prompts.deletePrompt(id, sc)
}

/// Store (or replace) a user's credential, encrypting the value at rest.
pub func putCredential(
  sc: in CloudAgents.Pg.UserScope, name: in String, value: in String
): Result[Unit, CredentialError] {
  return CloudAgents.PgStore.Credentials.putCredential(sc, name, value)
}

/// List a user's credential names (never values).
pub func listCredentialNames(sc: in CloudAgents.Pg.UserScope): Result[slice[CredentialName], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Credentials.listCredentialNames(sc)
}

/// Delete a credential by name. Returns rows affected (0 = not found).
/// Deleting GITHUB_TOKEN also drops any GitHub OAuth refresh-token metadata
/// (#668): otherwise a still-valid refresh token would silently re-vault a
/// fresh GITHUB_TOKEN on the tenant's next request, resurrecting a
/// credential the tenant just deleted. Best-effort — a cleanup failure here
/// must never block the credential deletion itself.
pub func deleteCredential(sc: in CloudAgents.Pg.UserScope, name: in String): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Credentials.deleteCredential(sc, name)
}

/// Whether a user has a credential stored under exactly `name`. Used by
/// request_secret's fail-fast validation (docs/phase6-mcp-callbacks.md
/// §7.1): the create endpoint refuses a request for a name that isn't
/// actually configured, instead of creating a pending row a human could
/// only ever deny.
pub func credentialNameExists(sc: in CloudAgents.Pg.UserScope, name: in String): Result[Bool, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Credentials.credentialNameExists(sc, name)
}

/// Decrypt a user's stored credentials for injection into a container
/// environment. Best-effort per credential: a single undecryptable row (a
/// rotated ENCRYPTION_KEY, a tampered value) is skipped with a warning rather
/// than failing the whole batch — otherwise one bad secret would block every
/// future run, including runs that never needed it. A database-read failure
/// (can't reach the store at all) is still fatal.
pub func decryptedCredentials(sc: in CloudAgents.Pg.UserScope): Result[slice[CredentialValue], CredentialError] {
  return CloudAgents.PgStore.Credentials.decryptedCredentials(sc)
}

/// Decrypt a single named credential for server-side use (the CloudAgents.Proxy
/// endpoints call provider APIs with vault keys). Returns Ok(None) when the
/// user has no credential of that name — decided BEFORE any decryption, so a
/// deployment without ENCRYPTION_KEY (or with an unreadable blob) still
/// answers "absent" cleanly for an empty vault instead of erroring. Unlike
/// the injection paths above, a present-but-undecryptable value is an error,
/// not a skip: the caller asked for exactly this credential, so silently
/// treating it as absent would misreport a rotated-key problem as "no key".
pub func decryptedCredentialValue(
  sc: in CloudAgents.Pg.UserScope, name: in String
): Result[Option[String], CredentialError] {
  return CloudAgents.PgStore.Credentials.decryptedCredentialValue(sc, name)
}

/// Write a refreshed Claude login back to the vault when it is newer than the
/// stored one; see CloudAgents.PgStore.Credentials.refreshClaudeLogin.
pub func refreshClaudeLogin(sc: in CloudAgents.Pg.UserScope, fresh: in String): Result[Bool, CredentialError] {
  return CloudAgents.PgStore.Credentials.refreshClaudeLogin(sc, fresh)
}

/// Store (or replace) a tenant's refresh-token metadata after a successful
/// GitHub OAuth exchange or refresh, encrypting the refresh token at rest.
/// `accessExpiresInSeconds`/`refreshExpiresInSeconds` are GitHub's own
/// `expires_in`/`refresh_token_expires_in` response fields, verbatim.
pub func upsertGitHubOAuthRefresh(
  sc: in CloudAgents.Pg.UserScope,
  refreshToken: in String,
  accessExpiresInSeconds: in String,
  refreshExpiresInSeconds: in String,
): Result[Unit, CredentialError] {
  return CloudAgents.PgStore.Credentials.upsertGitHubOAuthRefresh(
    sc,
    refreshToken,
    accessExpiresInSeconds,
    refreshExpiresInSeconds
  )
}

/// Look up a tenant's refresh-token status: the decrypted refresh token plus
/// whether the access token and/or refresh token have expired. Returns
/// Ok(None) for a tenant with no expiring-token metadata (the common case).
pub func githubOAuthRefreshStatus(
  sc: in CloudAgents.Pg.UserScope
): Result[Option[GitHubOAuthRefreshStatus], CredentialError] {
  return CloudAgents.PgStore.Credentials.githubOAuthRefreshStatus(sc)
}

/// Drop a tenant's refresh-token metadata — the refresh token itself expired
/// or GitHub rejected it, so there's no point retrying a dead refresh token
/// on the next request.
pub func deleteGitHubOAuthRefresh(sc: in CloudAgents.Pg.UserScope): Result[Unit, CredentialError] {
  return CloudAgents.PgStore.Credentials.deleteGitHubOAuthRefresh(sc)
}

/// The network policy a session's profile pins. Drives the container's
/// NetworkMode in CloudAgents.Docker. Consistent with decryptedCredentialsForProfile
/// (#231): an empty profileId means "no profile" -> the deployment default
/// (CLOUD_AGENTS_DEFAULT_NETWORK_POLICY, restricted unless set; "full" is only ever
/// an explicit profile value),
/// but a non-empty profileId that can't be resolved fails closed to "none"
/// (isolated), so a session whose profile was deleted doesn't silently regain
/// full network access.
pub func profileNetworkPolicy(
  sc: in CloudAgents.Pg.TenantScope, profileId: in String
): Result[String, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.profileNetworkPolicy(sc, profileId)
}

/// Record the start of a run (status 'running'), returning the run id so the
/// caller can finish it. Best-effort bookkeeping — a failure here must not stop
/// the actual run, so callers ignore the error and pass "" as the run id.
pub func recordRunStart(
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  prompt: in String,
  harness: in String,
  model: in String,
): Result[String, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.recordRunStart(sessionId, sc, prompt, harness, model)
}

/// Move a run to a terminal status ('succeeded' | 'failed' | 'cancelled').
pub func recordRunEnd(
  runId: in String, sc: in CloudAgents.Pg.TenantScope, status: in String
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.recordRunEnd(runId, sc, status)
}

/// Mark every still-'running' run for a session terminal — used when a run ends
/// without the run id in hand (a cancel from another request), so history never
/// strands a phantom 'running' row.
pub func finishSessionRuns(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, status: in String
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.finishSessionRuns(sessionId, sc, status)
}

/// A session's run history, newest first.
pub func listRuns(sessionId: in String, sc: in CloudAgents.Pg.TenantScope): Result[slice[Run], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.listRuns(sessionId, sc)
}

/// A session's linked repositories, oldest first.
pub func listSessionRepos(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[slice[SessionRepo], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.listSessionRepos(sessionId, sc)
}

/// How many repositories are linked to a session (for the per-session cap).
pub func countSessionRepos(sessionId: in String, sc: in CloudAgents.Pg.TenantScope): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.countSessionRepos(sessionId, sc)
}

/// Whether a session already has a repo linked at the given URL (duplicate guard).
pub func sessionRepoUrlExists(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, repoUrl: in String
): Result[Bool, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.sessionRepoUrlExists(sessionId, sc, repoUrl)
}

/// Link a repository to a session and return the stored record.
pub func addSessionRepo(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, repoUrl: in String, branch: in String
): Result[SessionRepo, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.addSessionRepo(sessionId, sc, repoUrl, branch)
}

/// Unlink a repository from a session. Returns rows affected (0 = not found).
pub func deleteSessionRepo(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, repoId: in String
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.deleteSessionRepo(sessionId, sc, repoId)
}

/// Remove every repository linked to a session (session-deletion cleanup).
pub func deleteSessionReposForSession(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.deleteSessionReposForSession(sessionId, sc)
}

/// One user's groups, alphabetical by name.
pub func listSessionGroups(sc: in CloudAgents.Pg.TenantScope): Result[slice[SessionGroup], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.listSessionGroups(sc)
}

/// A single group owned by a user, or None (unknown and foreign look the same).
pub func getSessionGroup(
  id: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[SessionGroup], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.getSessionGroup(id, sc)
}

/// Create a group and return the stored record.
pub func addSessionGroup(
  sc: in CloudAgents.Pg.TenantScope, name: in String, parentId: in String
): Result[SessionGroup, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.addSessionGroup(sc, name, parentId)
}

/// Full update of a group's name and parent. Returns rows affected (0 = not
/// found / not owned). Parent-chain validation happens in the handler.
pub func updateSessionGroup(
  id: in String, sc: in CloudAgents.Pg.TenantScope, name: in String, parentId: in String
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.updateSessionGroup(id, sc, name, parentId)
}

/// Delete a group, reparenting its child groups AND reassigning its sessions
/// to the deleted group's own parent (`newParentId`, '' when it was a root) —
/// all three statements in ONE transaction so a mid-delete failure can never
/// leave orphaned children pointing at a gone group.
pub func deleteSessionGroupReparenting(
  id: in String, sc: in CloudAgents.Pg.TenantScope, newParentId: in String
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.deleteSessionGroupReparenting(id, sc, newParentId)
}

/// Register a webhook target URL (idempotent per (user, url)); returns the
/// actually-persisted record. Because the insert is ON CONFLICT DO NOTHING, a
/// re-registration is a no-op — so we read the row back by (user, url) and
/// return its real id/created_at rather than the freshly-minted ones, which for
/// an already-registered URL would not match any stored row (#255).
pub func addWebhook(sc: in CloudAgents.Pg.TenantScope, url: in String): Result[Webhook, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Webhooks.addWebhook(sc, url)
}

/// A user's registered webhooks, newest first.
pub func listWebhooks(sc: in CloudAgents.Pg.TenantScope): Result[slice[Webhook], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Webhooks.listWebhooks(sc)
}

/// Delete a webhook by id. Returns rows affected (0 = not found).
pub func deleteWebhook(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Webhooks.deleteWebhook(id, sc)
}

/// Whether a user has at least one registered webhook.
pub func userHasWebhooks(sc: in CloudAgents.Pg.TenantScope): Result[Bool, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Webhooks.userHasWebhooks(sc)
}

/// Enqueue a run-completion event for delivery — but only when the user has a
/// registered webhook, so the outbox doesn't grow unbounded on a deployment
/// that never configured one (#251). Best-effort bookkeeping: a failure here
/// must not affect the run, so callers ignore the error.
pub func enqueueWebhookEvent(
  sc: in CloudAgents.Pg.TenantScope,
  sessionId: in String,
  runId: in String,
  status: in String,
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Webhooks.enqueueWebhookEvent(sc, sessionId, runId, status)
}

/// A user's undelivered outbox events, oldest first (for the external deliverer).
pub func listPendingWebhookEvents(
  sc: in CloudAgents.Pg.TenantScope
): Result[slice[WebhookEvent], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Webhooks.listPendingWebhookEvents(sc)
}

/// Mark an outbox event delivered. Returns rows affected (0 = not found).
pub func markWebhookEventDelivered(
  id: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Webhooks.markWebhookEventDelivered(id, sc)
}

/// Save a new profile and its granted credential/skill/subagent/MCP-server
/// sets, returning the stored record.
pub func addProfile(
  sc: in CloudAgents.Pg.TenantScope,
  name: in String,
  harness: in String,
  networkPolicy: in String,
  credentialMode: in String,
  credentials: in slice[String],
  skillIds: in slice[String],
  subagentIds: in slice[String],
  mcpServerIds: in slice[String],
  toolMode: in String,
  tools: in slice[String],
): Result[Profile, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.addProfile(
    sc,
    name,
    harness,
    networkPolicy,
    credentialMode,
    credentials,
    skillIds,
    subagentIds,
    mcpServerIds,
    toolMode,
    tools
  )
}

/// addProfile, also storing the runner settings (setup script, delegation
/// allowlist).
pub func addProfileWithRunnerSettings(
  sc: in CloudAgents.Pg.TenantScope,
  name: in String,
  harness: in String,
  networkPolicy: in String,
  credentialMode: in String,
  credentials: in slice[String],
  skillIds: in slice[String],
  subagentIds: in slice[String],
  mcpServerIds: in slice[String],
  toolMode: in String,
  tools: in slice[String],
  setupScript: in String,
  delegateAllow: in String,
): Result[Profile, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.addProfileWithRunnerSettings(
    sc,
    name,
    harness,
    networkPolicy,
    credentialMode,
    credentials,
    skillIds,
    subagentIds,
    mcpServerIds,
    toolMode,
    tools,
    setupScript,
    delegateAllow
  )
}

/// All of a user's profiles (each with its granted credential names and
/// library-item ids), by name.
pub func listProfiles(sc: in CloudAgents.Pg.TenantScope): Result[slice[Profile], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.listProfiles(sc)
}

/// The id of a user's profile with the given name, or None if the name is
/// free. Used to turn a duplicate name into a 400 instead of a UNIQUE-constraint
/// 500 (#236).
pub func profileIdByName(
  sc: in CloudAgents.Pg.TenantScope, name: in String
): Result[Option[String], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.profileIdByName(sc, name)
}

/// A single profile owned by a user (with its granted credentials and
/// library-item ids), or None.
pub func getProfile(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Option[Profile], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.getProfile(id, sc)
}

/// Update a profile's settings and every grant set. Returns rows affected
/// on the profiles row (0 = not found / not owned, mapped to 404 by the handler).
pub func updateProfile(
  id: in String,
  sc: in CloudAgents.Pg.TenantScope,
  name: in String,
  harness: in String,
  networkPolicy: in String,
  credentialMode: in String,
  credentials: in slice[String],
  skillIds: in slice[String],
  subagentIds: in slice[String],
  mcpServerIds: in slice[String],
  toolMode: in String,
  tools: in slice[String],
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.updateProfile(
    id,
    sc,
    name,
    harness,
    networkPolicy,
    credentialMode,
    credentials,
    skillIds,
    subagentIds,
    mcpServerIds,
    toolMode,
    tools
  )
}

/// updateProfile, also replacing the runner settings (updateProfile leaves
/// them unchanged).
pub func updateProfileWithRunnerSettings(
  id: in String,
  sc: in CloudAgents.Pg.TenantScope,
  name: in String,
  harness: in String,
  networkPolicy: in String,
  credentialMode: in String,
  credentials: in slice[String],
  skillIds: in slice[String],
  subagentIds: in slice[String],
  mcpServerIds: in slice[String],
  toolMode: in String,
  tools: in slice[String],
  setupScript: in String,
  delegateAllow: in String,
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.updateProfileWithRunnerSettings(
    id,
    sc,
    name,
    harness,
    networkPolicy,
    credentialMode,
    credentials,
    skillIds,
    subagentIds,
    mcpServerIds,
    toolMode,
    tools,
    setupScript,
    delegateAllow
  )
}

/// Delete a profile and every grant set (atomically, #230). Returns rows
/// affected (0 = not found / not owned) — taken from the transaction's own
/// DELETE on the profiles row (deliberately the last statement), not from the
/// pre-check below, so a profile removed by a concurrent request between the
/// pre-check and this transaction correctly reports 0 rather than a stale 1
/// (#238).
pub func deleteProfile(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.deleteProfile(id, sc)
}

/// Decrypt only the credentials a profile grants, for least-privilege
/// injection. In 'all' mode this is every credential (identical to
/// decryptedCredentials); in 'selected' mode only the named grants are
/// included. Best-effort per credential, exactly like decryptedCredentials.
///
/// Fail-closed on an unresolved profile (review #231): an EMPTY profileId means
/// "no profile" and falls open to all credentials (the explicit legacy opt-out),
/// but a NON-EMPTY profileId that can't be resolved (e.g. the profile was
/// deleted after the session was created) injects NOTHING rather than silently
/// escalating a scoped session to every secret.
pub func decryptedCredentialsForProfile(
  sc: in CloudAgents.Pg.TenantScope, profileId: in String
): Result[slice[CredentialValue], CredentialError] {
  return CloudAgents.PgStore.Credentials.decryptedCredentialsForProfile(sc, profileId)
}

/// `decryptedCredentialsForProfile` that never decrypts the credentials named in `skip` (every other rule is the same). An
/// org-proxy run passes the model credential variable names, which its environment drops, so the vault's model keys are not
/// read for it (#1473).
pub func decryptedCredentialsForProfileWithout(
  sc: in CloudAgents.Pg.TenantScope, profileId: in String, skip: in slice[String]
): Result[slice[CredentialValue], CredentialError] {
  return CloudAgents.PgStore.Credentials.decryptedCredentialsForProfileWithout(sc, profileId, skip)
}

/// What the profile `profileId` (empty: none) says about credentials. A non-empty id
/// that does not resolve is `found = false`: the caller must inject nothing.
pub func profileCredentialInfo(
  sc: in CloudAgents.Pg.TenantScope, profileId: in String
): Result[ProfileCredentialInfo, CredentialError] {
  return CloudAgents.PgStore.Credentials.profileCredentialInfo(sc, profileId)
}

/// Decrypt only the named credentials of the user (the least-privilege default:
/// a run asks for exactly what its harness needs). A name the vault lacks is simply
/// absent; an undecryptable one is skipped with a warning.
pub func decryptedCredentialsByName(
  sc: in CloudAgents.Pg.UserScope, names: in slice[String]
): Result[slice[CredentialValue], CredentialError] {
  return CloudAgents.PgStore.Credentials.decryptedCredentialsByName(sc, names)
}

/// The CLOUD_AGENTS_ENABLED_TOOLS value to inject for a profile's session,
/// via CloudAgents.ToolPolicy.enabledToolsEnvValue: "" means no restriction
/// (register every tool — the shim's own default).
///
/// Deliberately fails OPEN rather than closed, unlike
/// decryptedCredentialsForProfile above: an empty profileId, an 'all'-mode
/// profile, AND a profile that no longer resolves (deleted after the
/// session was created) all resolve to "" (docs/phase7-autonomy.md §7).
/// Tool enablement is not a hard security boundary in v1 — host-side
/// rejection of a disabled tool's callback endpoint is an explicit
/// follow-up, not this slice — so a dangling profile reference should not
/// silently disable every tool in the session; it should behave exactly
/// like "no profile" instead.
pub func enabledToolsForProfile(
  sc: in CloudAgents.Pg.TenantScope, profileId: in String
): Result[String, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.enabledToolsForProfile(sc, profileId)
}

/// Whether the profile opts in to trusting the cloned repository's `.mcp.json`.
pub func profileRepoMcpTrust(
  sc: in CloudAgents.Pg.TenantScope, profileId: in String
): Result[Bool, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.profileRepoMcpTrust(sc, profileId)
}

pub func setProfileRepoMcpTrust(
  sc: in CloudAgents.Pg.TenantScope, profileId: in String, trust: in Bool
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.setProfileRepoMcpTrust(sc, profileId, trust)
}

/// The setup script to pass to a profile's session container: "" for no
/// profile, one that no longer resolves, or one without a script. Unlike
/// credentials, a dangling profile reference needs no fail-closed handling
/// here: running no setup script grants nothing.
pub func setupScriptForProfile(
  sc: in CloudAgents.Pg.TenantScope, profileId: in String
): Result[String, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.setupScriptForProfile(sc, profileId)
}

pub func detectCancelRules(
  sc: in CloudAgents.Pg.TenantScope, profileId: in String
): Result[Option[String], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.detectCancelRules(sc, profileId)
}

pub func setDetectCancelRules(
  sc: in CloudAgents.Pg.TenantScope, profileId: in String, rules: in String
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.setDetectCancelRules(sc, profileId, rules)
}

/// The CLOUD_AGENTS_DELEGATE_ALLOW value for a profile's session container:
/// "" (no limit) for no profile; a dangling profile id gets a list matching
/// nothing, so a session whose profile was deleted does not gain delegation
/// it was limited from.
pub func delegateAllowForProfile(
  sc: in CloudAgents.Pg.TenantScope, profileId: in String
): Result[String, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.delegateAllowForProfile(sc, profileId)
}

/// Save a new skill.
pub func addSkill(
  sc: in CloudAgents.Pg.TenantScope, name: in String, description: in String, body: in String
): Result[Skill, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.addSkill(sc, name, description, body)
}

/// All of a user's skills, by name.
pub func listSkills(sc: in CloudAgents.Pg.TenantScope): Result[slice[Skill], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.listSkills(sc)
}

pub func skillIdByName(
  sc: in CloudAgents.Pg.TenantScope, name: in String
): Result[Option[String], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.skillIdByName(sc, name)
}

pub func getSkill(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Option[Skill], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.getSkill(id, sc)
}

/// Returns rows affected on the skills row (0 = not found / not owned) — the
/// real count `execute` returns, not a hardcoded 1 (#598, same class of gap
/// as updateProfile/#238): a concurrent delete between the pre-check below
/// and this UPDATE would otherwise still report success.
pub func updateSkill(
  id: in String,
  sc: in CloudAgents.Pg.TenantScope,
  name: in String,
  description: in String,
  body: in String,
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.updateSkill(id, sc, name, description, body)
}

/// Delete a skill and every profile grant referencing it (#230-style
/// atomicity — a dangling grant would otherwise silently no-op at injection
/// time, which is harmless, but cleaning it up keeps profile_skills honest).
/// Returns rows affected on the skills row (0 = not found / not owned) —
/// taken from the transaction's own DELETE on the skills row (deliberately
/// the last statement), not from the pre-check below or a hardcoded 1
/// (#598), so a skill removed by a concurrent request between the pre-check
/// and this transaction correctly reports 0.
pub func deleteSkill(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.deleteSkill(id, sc)
}

/// Save a new subagent.
pub func addSubagent(
  sc: in CloudAgents.Pg.TenantScope,
  name: in String,
  description: in String,
  systemPrompt: in String,
  model: in String,
): Result[Subagent, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.addSubagent(sc, name, description, systemPrompt, model)
}

/// All of a user's subagents, by name.
pub func listSubagents(sc: in CloudAgents.Pg.TenantScope): Result[slice[Subagent], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.listSubagents(sc)
}

pub func subagentIdByName(
  sc: in CloudAgents.Pg.TenantScope, name: in String
): Result[Option[String], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.subagentIdByName(sc, name)
}

pub func getSubagent(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Option[Subagent], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.getSubagent(id, sc)
}

/// Returns rows affected on the subagents row (0 = not found / not owned) —
/// the real count `execute` returns, not a hardcoded 1 (#598), matching
/// updateSkill above.
pub func updateSubagent(
  id: in String,
  sc: in CloudAgents.Pg.TenantScope,
  name: in String,
  description: in String,
  systemPrompt: in String,
  model: in String,
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.updateSubagent(id, sc, name, description, systemPrompt, model)
}

/// Returns rows affected on the subagents row (0 = not found / not owned) —
/// taken from the transaction's own DELETE on the subagents row (deliberately
/// the last statement), not a hardcoded 1 (#598), matching deleteSkill above.
pub func deleteSubagent(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.deleteSubagent(id, sc)
}

/// Save a new MCP server and its ordered args/env/headers.
pub func addMcpServer(
  sc: in CloudAgents.Pg.TenantScope,
  name: in String,
  transport: in String,
  command: in String,
  args: in slice[String],
  url: in String,
  env: in slice[String],
  enabled: in String = "1",
  headers: in slice[String] = [],
): Result[McpServer, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.addMcpServer(sc, name, transport, command, args, url, env, enabled, headers)
}

/// All of a user's MCP servers (each with its args/env/headers), by name.
pub func listMcpServers(sc: in CloudAgents.Pg.TenantScope): Result[slice[McpServer], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.listMcpServers(sc)
}

pub func mcpServerIdByName(
  sc: in CloudAgents.Pg.TenantScope, name: in String
): Result[Option[String], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.mcpServerIdByName(sc, name)
}

pub func getMcpServer(
  id: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[McpServer], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.getMcpServer(id, sc)
}

/// Returns rows affected on the mcp_servers row (0 = not found / not owned) —
/// taken from the transaction's own UPDATE on the mcp_servers row
/// (deliberately the LAST statement — see the reordering note below), not a
/// hardcoded 1 (#598).
pub func updateMcpServer(
  id: in String,
  sc: in CloudAgents.Pg.TenantScope,
  name: in String,
  transport: in String,
  command: in String,
  args: in slice[String],
  url: in String,
  env: in slice[String],
  enabled: in String = "1",
  headers: in slice[String] = [],
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.updateMcpServer(id, sc, name, transport, command, args, url, env, enabled, headers)
}

/// Returns rows affected on the mcp_servers row (0 = not found / not owned) —
/// taken from the transaction's own DELETE on the mcp_servers row
/// (deliberately the last statement), not a hardcoded 1 (#598).
pub func deleteMcpServer(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.deleteMcpServer(id, sc)
}

/// The skills a profile grants, resolved to full records. Dangling ids
/// (the skill was deleted after being granted) are silently skipped — same
/// tolerance as a stale credential grant name matching nothing at injection
/// time. Empty profileId -> no grants (unlike credentials/network policy,
/// there is no "fall open to everything" for a sessionless/profileless run,
/// since library items are opt-in additions, not access-control scope).
pub func skillsForProfile(
  sc: in CloudAgents.Pg.TenantScope, profileId: in String
): Result[slice[Skill], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.skillsForProfile(sc, profileId)
}

/// The subagents a profile grants, resolved to full records. See
/// skillsForProfile for the dangling-id and empty-profile semantics.
pub func subagentsForProfile(
  sc: in CloudAgents.Pg.TenantScope, profileId: in String
): Result[slice[Subagent], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.subagentsForProfile(sc, profileId)
}

/// The MCP servers a profile grants, resolved to full records — EXCLUDING
/// any granted server whose `enabled` is '0'. This is the one call site
/// that must filter: CloudAgents.Docker's container-injection path (the
/// only consumer of this function) is the sole place a disabled server
/// could actually reach a running container, so gating here is sufficient
/// on its own (docker/inject-library.sh trusts whatever JSON it's handed
/// completely, with no enabled/disabled concept of its own). getMcpServer/
/// listMcpServers deliberately do NOT filter — the library CRUD UI needs to
/// show a user their disabled servers so they can be edited/enabled, this
/// function's callers is not those callers. See skillsForProfile for the
/// dangling-id and empty-profile semantics, both unchanged here.
pub func mcpServersForProfile(
  sc: in CloudAgents.Pg.TenantScope, profileId: in String
): Result[slice[McpServer], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Library.mcpServersForProfile(sc, profileId)
}

/// Cache a successful validation. The expired-row sweep is best-effort.
pub func cacheGitHubToken(
  tokenHash: in String, userId: in String, login: in String
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.TokenCache.cacheGitHubToken(tokenHash, userId, login)
}

/// Cache a *denial* briefly — an empty userId marks the entry as negative.
/// Only for tokens GitHub itself rejected (no identity to re-check); a
/// whitelist miss caches the real identity positively instead, so whitelist
/// additions take effect immediately (#429). Blunts repeated presentations
/// of the same bad bearer, which would otherwise each cost an outbound
/// GitHub round trip that blocks a request thread (#425).
pub func cacheGitHubTokenDenied(tokenHash: in String): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.TokenCache.cacheGitHubTokenDenied(tokenHash)
}

/// How many distinct bad bearers are currently negatively cached (i.e. seen
/// within the last minute). The authentication path uses this as a global
/// flood backstop (#425).
pub func activeNegativeGitHubTokens(): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.TokenCache.activeNegativeGitHubTokens()
}

/// Record a GitHub-rejected authorization code (marker login 'oauth-code',
/// so these never count toward the bearer backstop and vice versa — #434).
pub func cacheOAuthCodeRejected(codeHash: in String): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.TokenCache.cacheOAuthCodeRejected(codeHash)
}

/// How many distinct GitHub-rejected authorization codes are in-window (#434).
pub func activeRejectedOAuthCodes(): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.TokenCache.activeRejectedOAuthCodes()
}

/// The still-valid cache entry for a token hash, or None (missing or expired).
pub func cachedGitHubToken(tokenHash: in String): Result[Option[GitHubTokenCacheEntry], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.TokenCache.cachedGitHubToken(tokenHash)
}

/// Look up a token's cache entry even if expired (for identifying the tenant during token refresh).
pub func lookupHistoricalGitHubToken(
  tokenHash: in String
): Result[Option[GitHubTokenCacheEntry], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.TokenCache.lookupHistoricalGitHubToken(tokenHash)
}

/// Look up the GitHub login handle for a given userId from the token cache.
pub func lookupGitHubLoginForUser(userId: in String): Result[String, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.TokenCache.lookupGitHubLoginForUser(userId)
}

/// Server-side logout: delete a token's cache row so the next presentation of
/// that token must revalidate live. Deleting a row that does not exist is
/// still Ok — logout is idempotent.
pub func invalidateGitHubToken(tokenHash: in String): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.TokenCache.invalidateGitHubToken(tokenHash)
}

/// A still-fresh cached listing body for (user, provider), or None.
pub func cachedModelListing(
  sc: in CloudAgents.Pg.UserScope, provider: in String
): Result[Option[String], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Credentials.cachedModelListing(sc, provider)
}

/// Cache a provider's freshly-fetched listing body for a user. Sweeps expired
/// rows first (best-effort), mirroring the token cache's write path (#432).
pub func cacheModelListing(
  sc: in CloudAgents.Pg.UserScope, provider: in String, body: in String
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Credentials.cacheModelListing(sc, provider, body)
}

/// Create a permission request. When `preApproved` is true (an allow-always
/// rule already matched this exact (tool, input) pair for the session) the
/// row is created already decided ('allowed', with an explanatory note) so
/// the container's very first poll sees the decision — no prompt round trip.
pub func createPermissionRequest(
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  toolName: in String,
  inputJson: in String,
  preApproved: in Bool,
): Result[PermissionRequest, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.createPermissionRequest(sessionId, sc, toolName, inputJson, preApproved)
}

/// A permission request by id, or None.
pub func getPermissionRequest(
  id: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[PermissionRequest], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.getPermissionRequest(id, sc)
}

/// Permission requests created for a session strictly after `afterCreatedAt`,
/// oldest first — used by the streaming poll loop to discover new requests to
/// emit as SSE events.
pub func permissionRequestsCreatedAfter(
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  afterCreatedAt: in String,
): Result[slice[PermissionRequest], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.permissionRequestsCreatedAfter(sessionId, sc, afterCreatedAt)
}

/// Answer a still-pending permission request. Returns rows affected (0 = not
/// pending anymore — already answered, or already timed out — the handler
/// maps that to 409).
pub func answerPermissionRequest(
  id: in String,
  sc: in CloudAgents.Pg.TenantScope,
  status: in String,
  updatedInputJson: in String,
  note: in String,
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.answerPermissionRequest(id, sc, status, updatedInputJson, note)
}

/// Host-side fail-closed timeout backstop (docs/phase6-mcp-callbacks.md §3
/// step 4): deny a still-pending request once it has been pending at least
/// `timeoutMillis`. Write-once — safe to call on every poll.
pub func timeoutPendingPermissionRequest(
  id: in String, sc: in CloudAgents.Pg.TenantScope, timeoutMillis: in Long
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.timeoutPendingPermissionRequest(id, sc, timeoutMillis)
}

/// Whether an allow-always rule exists for this exact (session, tool, input).
pub func permissionRuleMatches(
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  toolName: in String,
  inputJson: in String,
): Result[Bool, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.permissionRuleMatches(sessionId, sc, toolName, inputJson)
}

/// Persist an allow-always rule for a (session, tool, input) triple.
/// Idempotent (ON CONFLICT DO NOTHING at the SQL layer).
pub func addPermissionRule(
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  toolName: in String,
  inputJson: in String,
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.addPermissionRule(sessionId, sc, toolName, inputJson)
}

/// Create a user question (ask_user MCP tool). `optionsJson` is "" for a
/// free-text question or a JSON array of choices for multiple-choice.
pub func createUserQuestion(
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  question: in String,
  optionsJson: in String,
): Result[UserQuestion, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.createUserQuestion(sessionId, sc, question, optionsJson)
}

/// A user question by id, or None.
pub func getUserQuestion(
  id: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[UserQuestion], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.getUserQuestion(id, sc)
}

/// User questions created for a session strictly after `afterCreatedAt`,
/// oldest first — mirrors permissionRequestsCreatedAfter for SSE emission.
pub func userQuestionsCreatedAfter(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, afterCreatedAt: in String
): Result[slice[UserQuestion], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.userQuestionsCreatedAfter(sessionId, sc, afterCreatedAt)
}

/// Answer a still-pending question. Returns rows affected (0 = already
/// answered/timed out — the handler maps that to 409).
pub func answerUserQuestion(
  id: in String, sc: in CloudAgents.Pg.TenantScope, answer: in String
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.answerUserQuestion(id, sc, answer)
}

/// Host-side fail-closed timeout backstop for questions: marks a still-pending
/// question 'timed_out' (distinct from an empty-string answer) once it has
/// been pending at least `timeoutMillis`.
pub func timeoutPendingUserQuestion(
  id: in String, sc: in CloudAgents.Pg.TenantScope, timeoutMillis: in Long
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.timeoutPendingUserQuestion(id, sc, timeoutMillis)
}

/// Set a session's latest reported progress (report_progress MCP tool,
/// fire-and-forget).
pub func updateSessionProgress(
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  summary: in String,
  percent: in String,
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.updateSessionProgress(sessionId, sc, summary, percent)
}

/// A session's latest reported progress (both fields "" if never reported).
pub func sessionProgress(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[SessionProgress, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.sessionProgress(sessionId, sc)
}

/// Create a secret request (request_secret MCP tool). Callers must have
/// already verified the named credential exists for the session owner
/// (CloudAgents.Callbacks does this before calling here) — this function
/// itself does not re-check, matching createPermissionRequest/
/// createUserQuestion's division of labor (validation lives one layer up).
pub func createSecretRequest(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, name: in String, reason: in String
): Result[SecretRequest, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.createSecretRequest(sessionId, sc, name, reason)
}

/// A secret request by id, or None.
pub func getSecretRequest(
  id: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[SecretRequest], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.getSecretRequest(id, sc)
}

/// Secret requests created for a session strictly after `afterCreatedAt`,
/// oldest first — for the `secret_request` SSE event (name/reason only,
/// never a value, so this is safe to stream unconditionally).
pub func secretRequestsCreatedAfter(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, afterCreatedAt: in String
): Result[slice[SecretRequest], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.secretRequestsCreatedAfter(sessionId, sc, afterCreatedAt)
}

/// Answer a still-pending secret request. `status` is 'approved' or
/// 'denied' — this IS the audit trail's decision column, written once.
/// Returns rows affected (0 = not pending anymore, the handler maps that to
/// 409, mirroring answerPermissionRequest).
pub func answerSecretRequest(
  id: in String, sc: in CloudAgents.Pg.TenantScope, status: in String
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.answerSecretRequest(id, sc, status)
}

/// Host-side fail-closed timeout backstop, mirroring
/// timeoutPendingPermissionRequest.
pub func timeoutPendingSecretRequest(
  id: in String, sc: in CloudAgents.Pg.TenantScope, timeoutMillis: in Long
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.timeoutPendingSecretRequest(id, sc, timeoutMillis)
}

/// Write-once delivery guard (docs/phase6 §7.1 step 3: the decrypted value
/// is returned in the long-poll response AT MOST ONCE). Returns true when
/// THIS call is the one that flips the guard — i.e. the caller may now
/// decrypt and hand back the value; false means some earlier poll already
/// delivered it.
pub func markSecretRequestDelivered(
  id: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Bool, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.markSecretRequestDelivered(id, sc)
}

/// Base directory for artifact bytes, mirroring CloudAgents.Db.dbPath's
/// override convention: CLOUD_AGENTS_ARTIFACTS_DIR when set, else a relative
/// default in the working directory. Actual files live at
/// `<this>/<sessionId>/<storedName>`. Exported so CloudAgents.Callbacks
/// (which owns the file I/O) and tests share one definition.
pub func artifactsBaseDir(): String {
  val p = Env.GetEnvironmentVariable("CLOUD_AGENTS_ARTIFACTS_DIR")
  if DotNetString.IsNullOrEmpty(p) {
    return "cloud-agents-artifacts"
  }
  return p
}

/// Record an uploaded artifact's metadata (the caller has already written
/// the bytes to disk). `sizeBytes` is the decoded byte count as a decimal
/// string, matching this schema's TEXT-for-numerics convention. `repoKey` is
/// '' for a session-only artifact (today's exact behavior) or the normalized
/// repo identity for a repo-scoped one (docs/phase7-autonomy.md §6);
/// `sessionId` is always the reporting session either way. `ownerUserId` is
/// '' for a session-only artifact (unused — session ownership already
/// covers it) or the reporting session's owner for a repo-scoped one,
/// denormalized so the artifact's ownership survives the reporting session
/// being deleted (#619).
pub func createArtifact(
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  fileName: in String,
  storedName: in String,
  mimeType: in String,
  description: in String,
  sizeBytes: in String,
  repoKey: in String,
  ownerUserId: in String,
): Result[Artifact, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.createArtifact(
    sessionId,
    sc,
    fileName,
    storedName,
    mimeType,
    description,
    sizeBytes,
    repoKey,
    ownerUserId
  )
}

/// An artifact by id, or None.
pub func getArtifact(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Option[Artifact], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.getArtifact(id, sc)
}

/// A session's artifacts, oldest first.
pub func listArtifacts(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[slice[Artifact], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.listArtifacts(sessionId, sc)
}

/// A repo's durable artifacts for ONE user, oldest first
/// (docs/phase7-autonomy.md §6). Scoped by (user_id, repo_key) — never by
/// repo_key alone, since repoKeys derive from public git URLs and are not
/// secret.
pub func listRepoArtifacts(
  sc: in CloudAgents.Pg.TenantScope, repoKey: in String
): Result[slice[Artifact], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.listRepoArtifacts(sc, repoKey)
}

/// A single repo-scoped artifact by id, owner-scoped by `owner_user_id`
/// (#619) — never by the reporting session, so this survives that session
/// being deleted. Backs the session-independent repo-artifact download
/// route; returns None for an unknown id, a session-scoped artifact, or one
/// owned by a different user.
pub func getRepoArtifactById(
  id: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[Artifact], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.getRepoArtifactById(id, sc)
}

/// Record an uploaded attachment's metadata (the caller has already written
/// the bytes to disk). `sizeBytes` is the decoded byte count as a decimal
/// string, matching this schema's TEXT-for-numerics convention. `messageId`
/// starts '' — linkAttachmentToMessage sets it once the user message this
/// attachment was sent with has been persisted.
pub func createAttachment(
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  fileName: in String,
  storedName: in String,
  mimeType: in String,
  kind: in String,
  sizeBytes: in String,
): Result[Attachment, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.createAttachment(
    sessionId,
    sc,
    fileName,
    storedName,
    mimeType,
    kind,
    sizeBytes
  )
}

/// Link a stored attachment to the user message it was sent with.
/// Best-effort from the caller's perspective (streamSendMessage tolerates a
/// failure here the same way it tolerates addMessage failing) — a missed
/// link only means the attachment won't show up grouped under its message in
/// the transcript; it still lists under the session and its bytes are
/// already safely on disk.
pub func linkAttachmentToMessage(
  id: in String, sc: in CloudAgents.Pg.TenantScope, messageId: in String
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.linkAttachmentToMessage(id, sc, messageId)
}

/// An attachment by id, or None.
pub func getAttachment(
  id: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[Attachment], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.getAttachment(id, sc)
}

/// Remove one attachment row by id. Best-effort rollback helper for
/// storeAttachments' pass-2 partial-failure cleanup (#1003) — not used on any
/// normal (non-error) path, so callers ignore the Result (`val _ = ...`)
/// exactly as this codebase's other best-effort cleanup calls do.
pub func deleteAttachment(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.deleteAttachment(id, sc)
}

/// A session's attachments, oldest first.
pub func listAttachments(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[slice[Attachment], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.listAttachments(sessionId, sc)
}

pub func sessionOwnerAndRepo(
  id: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[SessionOwnerRepo], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.sessionOwnerAndRepo(id, sc)
}

/// Upsert a memory entry under a per-repo entry cap, atomically (#575, #586).
/// Overwriting an existing key is always allowed (it doesn't grow the store);
/// a NEW key is written only while the repo holds fewer than `maxEntries`.
/// created_at is preserved on overwrite. Returns true when the entry was
/// written, false when the cap blocked a new key — race-free, since the whole
/// decision is a single serialized SQL statement, not a check-then-act.
pub func upsertMemoryCapped(
  sc: in CloudAgents.Pg.TenantScope,
  repoKey: in String,
  memKey: in String,
  value: in String,
  maxEntries: in Int,
): Result[Bool, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.upsertMemoryCapped(sc, repoKey, memKey, value, maxEntries)
}

/// All memory entries for (user, repo), key-ordered.
pub func listMemory(
  sc: in CloudAgents.Pg.TenantScope, repoKey: in String
): Result[slice[MemoryRecord], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.listMemory(sc, repoKey)
}

/// Single memory entry lookup by exact (user, repo, key) (#590). Returns
/// None when no such key exists in the repo's store. Backs a keyed
/// `recall(key)` with a targeted row fetch instead of `listMemory` + a
/// client-side filter.
pub func getMemory(
  sc: in CloudAgents.Pg.TenantScope, repoKey: in String, memKey: in String
): Result[Option[MemoryRecord], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.getMemory(sc, repoKey, memKey)
}

/// Delete a memory entry by key (#592). Returns true when a row was removed,
/// false when no entry existed under that key.
pub func deleteMemory(
  sc: in CloudAgents.Pg.TenantScope, repoKey: in String, memKey: in String
): Result[Bool, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.deleteMemory(sc, repoKey, memKey)
}

/// Artifacts reported for a session strictly after `afterCreatedAt`, oldest
/// first — for the `artifact_reported` SSE event.
pub func artifactsCreatedAfter(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, afterCreatedAt: in String
): Result[slice[Artifact], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.artifactsCreatedAfter(sessionId, sc, afterCreatedAt)
}

/// Create a brand-new OPEN task under a per-repo OPEN-task entry cap,
/// atomically (mirrors upsertMemoryCapped, but simpler: there is no existing
/// key to overwrite, every call is a fresh row). The cap counts only
/// currently-open tasks, so completing a task frees capacity for a new one.
pub func addTaskCapped(
  sc: in CloudAgents.Pg.TenantScope,
  repoKey: in String,
  description: in String,
  maxOpenTasks: in Int,
): Result[AddTaskResult, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.addTaskCapped(sc, repoKey, description, maxOpenTasks)
}

/// All tasks for (user, repo), newest first. `statusFilter` None/empty means
/// every status; Some("open")/Some("done") filters to just that status.
pub func listTasks(
  sc: in CloudAgents.Pg.TenantScope, repoKey: in String, statusFilter: in Option[String]
): Result[slice[RepoTask], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.listTasks(sc, repoKey, statusFilter)
}

/// Mark a task done. Looks the task up scoped to (userId, repoKey) FIRST, so
/// a task id that exists but belongs to a different scope reports
/// TaskNotFound exactly like a genuinely absent id (no scope leak, mirroring
/// downloadArtifactHandler's session-scope check) — then applies a
/// write-once guarded UPDATE (status = 'open' in the WHERE clause) so a
/// concurrent second completion can never double-apply.
pub func completeTask(
  sc: in CloudAgents.Pg.TenantScope, repoKey: in String, taskId: in String
): Result[CompleteTaskOutcome, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.completeTask(sc, repoKey, taskId)
}

/// Record a fire-and-forget notification for a session.
pub func createNotification(
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  level: in String,
  summary: in String,
): Result[Notification, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.createNotification(sessionId, sc, level, summary)
}

/// A session's notifications, newest first — for the UI feed.
pub func listNotifications(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[slice[Notification], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.listNotifications(sessionId, sc)
}

/// Notifications for a session strictly after `afterCreatedAt`, oldest
/// first — for the `notification` SSE event, mirroring artifactsCreatedAfter.
pub func notificationsCreatedAfter(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, afterCreatedAt: in String
): Result[slice[Notification], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Interactive.notificationsCreatedAfter(sessionId, sc, afterCreatedAt)
}

/// Store one extracted highlight, anchored to the agent message it came from.
pub func addHighlight(
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  messageId: in String,
  kind: in String,
  title: in String,
  detail: in String,
): Result[Highlight, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.addHighlight(sessionId, sc, messageId, kind, title, detail)
}

/// A session's highlights, newest first.
pub func listHighlights(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[slice[Highlight], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.listHighlights(sessionId, sc)
}

/// The highest transcript seq already scanned for highlights, or "" when the
/// session has never been scanned.
pub func highlightScanSeq(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[String, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.highlightScanSeq(sessionId, sc)
}

/// Record the highest transcript seq scanned for highlights.
pub func setHighlightScanSeq(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, lastSeq: in String
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.setHighlightScanSeq(sessionId, sc, lastSeq)
}

/// Append a session's captured events in one transaction (all-or-nothing, so a
/// stored chain never has a hole). Inserts are `INSERT OR IGNORE` on
/// `(session_id, seq)`, so re-appending an already-stored prefix that is
/// byte-identical (a resumed or retried capture) is an idempotent no-op.
/// Returns the number of events *submitted* (`events.length`) — because
/// `INSERT OR IGNORE` silently skips a row already present, this is the
/// submitted count, not necessarily the count newly inserted (query back with
/// `sessionEventsAfterSeq` for the stored set).
///
/// Tamper-evidence boundary (#965): before inserting anything, the incoming
/// batch's seq range is compared against what is already stored for those
/// seqs. If any already-stored `(session_id, seq)` carries a DIFFERENT
/// `payload`/`hash` than the incoming event for that same seq, the whole batch
/// is rejected as `ValidationFailed` — no partial insert — rather than
/// silently discarding the divergent content via `INSERT OR IGNORE`. This
/// keeps the store from masking a genuine tamper/corruption signal (or a bug
/// elsewhere producing a divergent re-parse) behind the "idempotent no-op"
/// path, which is meant for byte-identical retries only. A caller that
/// legitimately needs to replace stored events (not just append/retry) must go
/// through some other, explicit path — this accessor never overwrites.
pub func appendSessionEvents(
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  events: in slice[CloudAgents.Capture.CaptureEvent],
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionEvents.appendSessionEvents(sessionId, sc, events)
}

/// `appendSessionEvents` for events that went through redaction: also records, per event, whether
/// it was redacted, the kinds and counts and the redaction version (docs/capture-redaction.md §3).
pub func appendSessionEventsRedacted(
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  events: in slice[CloudAgents.Capture.CaptureEvent],
  detections: in slice[CloudAgents.Capture.Detection],
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionEvents.appendSessionEventsRedacted(sessionId, sc, events, detections)
}

/// A session's captured events with seq strictly greater than `afterSeq`,
/// oldest first — decoded back into CaptureEvents so a reader can
/// `CloudAgents.Capture.verifyChain` them. Pass "" for "from the beginning":
/// CaptureEvent seq starts at 0, so the empty cursor maps to the sentinel "-1"
/// (`seq > -1` includes seq 0), NOT "0" (which, as a real `after=0` cursor,
/// excludes the first event).
pub func sessionEventsAfterSeq(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, afterSeq: in String
): Result[slice[CloudAgents.Capture.CaptureEvent], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionEvents.sessionEventsAfterSeq(sessionId, sc, afterSeq)
}

/// A session's captured events in the window `fromExclusive < seq <=
/// toInclusive` (bounded to 500), ascending — for ledger transcript excerpts.
pub func sessionEventsInRange(
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  fromExclusive: in String,
  toInclusive: in String,
): Result[slice[CloudAgents.Capture.CaptureEvent], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionEvents.sessionEventsInRange(sessionId, sc, fromExclusive, toInclusive)
}

/// The highest captured event seq for a session, or "" when nothing has been
/// captured yet — the transcript position a ledger entry is anchored to.
/// Up to `limit` captured events after `afterSeq`, oldest first: one
/// observer window's worth, without loading the whole session.
pub func sessionEventsAfterSeqLimited(
  sessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  afterSeq: in String,
  limit: in Int,
): Result[slice[CloudAgents.Capture.CaptureEvent], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionEvents.sessionEventsAfterSeqLimited(sessionId, sc, afterSeq, limit)
}

pub func latestSessionEventSeq(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[String, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionEvents.latestSessionEventSeq(sessionId, sc)
}

/// The cursor `docker_manager.l`'s `streamSessionMessage` must seed `nextSeq`/
/// `lastHash` from at the start of EVERY run against a session, not just its
/// first: each run parses its OWN container's log from byte 0, but
/// `session_events` accumulates across every run for the session, so
/// restarting the hash chain at (0, "") on the second and later runs collides
/// with the first run's already-stored seq 0.. and `appendSessionEvents`'
/// tamper-evidence check (#965) rejects the whole batch as a content
/// mismatch, silently dropping that run's capture provenance.
pub func latestSessionEventCursor(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope
): Result[SessionEventCursor, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionEvents.latestSessionEventCursor(sessionId, sc)
}

/// A session's agent messages with a sequence number above `afterSeq`.
pub func agentMessagesAfterSeq(
  sessionId: in String, sc: in CloudAgents.Pg.TenantScope, afterSeq: in String
): Result[slice[Message], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Messages.agentMessagesAfterSeq(sessionId, sc, afterSeq)
}

/// Create a new job owned by the caller. `nextRunAt` is `runAt` when a
/// one-shot/start time was given, else "now" (a pure-interval job fires on
/// the very next poll tick, then recurs from there).
pub func createScheduledJob(
  sc: in CloudAgents.Pg.TenantScope,
  name: in String,
  prompt: in String,
  profileId: in String,
  repoUrl: in String,
  branch: in String,
  harness: in String,
  model: in String,
  runAt: in String,
  intervalSeconds: in String,
): Result[ScheduledJob, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Jobs.createScheduledJob(
    sc,
    name,
    prompt,
    profileId,
    repoUrl,
    branch,
    harness,
    model,
    runAt,
    intervalSeconds
  )
}

/// Create a new job with `sessionId` already attached, atomically — used
/// only by the schedule_job MCP callback, which always attaches the calling
/// session immediately. Doing the insert and the attach in one transaction
/// closes a race (#877): a pure-interval job is due at once, so a two-step
/// insert-then-attach could let a concurrent trigger poll claim the job and
/// attach a different, freshly created session in the gap.
pub func createScheduledJobWithSession(
  sc: in CloudAgents.Pg.TenantScope,
  name: in String,
  prompt: in String,
  runAt: in String,
  intervalSeconds: in String,
  sessionId: in String,
): Result[ScheduledJob, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Jobs.createScheduledJobWithSession(sc, name, prompt, runAt, intervalSeconds, sessionId)
}

/// One of the caller's jobs, or None (unknown id or foreign owner — both
/// look identical to the caller, mirroring getProfile).
pub func getScheduledJob(
  id: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[ScheduledJob], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Jobs.getScheduledJob(id, sc)
}

/// All of the caller's jobs, newest first.
pub func listScheduledJobs(sc: in CloudAgents.Pg.TenantScope): Result[slice[ScheduledJob], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Jobs.listScheduledJobs(sc)
}

/// Claim up to `limit` due jobs across every tenant, earliest-due first. Each
/// claim is a conditional UPDATE (claimDueScheduledJobSql), so overlapping
/// trigger polls never fire the same slot twice. A run that is interrupted
/// (the instance dies) is not re-fired: its slot is already advanced.
pub func claimDueScheduledJobs(limit: in Int): Result[slice[ClaimedJob], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Jobs.claimDueScheduledJobs(limit)
}

/// Undo a claim whose run was skipped (its session was busy), so the slot is
/// retried on the next poll. A no-op if the row changed since the claim (an
/// edit, pause or cancel), which then stands.
pub func releaseScheduledJobClaim(c: in ClaimedJob): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Jobs.releaseScheduledJobClaim(c)
}

/// Attach a session to a job on its first run (or immediately, for a job an
/// in-container schedule_job call created for its own calling session) — a
/// no-op if the job already has one (attachScheduledJobSessionSql's guard).
pub func attachScheduledJobSession(
  id: in String, sc: in CloudAgents.Pg.TenantScope, sessionId: in String
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Jobs.attachScheduledJobSession(id, sc, sessionId)
}

/// Update one of the caller's jobs. Returns the affected row count (0 means
/// no such job under this owner). `writeNextRunAt` (#891) controls whether
/// `next_run_at` is written at all: an ordinary edit that doesn't touch the
/// schedule passes `false`, so it can't write back a stale slot over one a
/// concurrent claim just advanced.
pub func updateScheduledJob(
  id: in String,
  sc: in CloudAgents.Pg.TenantScope,
  name: in String,
  prompt: in String,
  profileId: in String,
  runAt: in String,
  intervalSeconds: in String,
  nextRunAt: in String,
  status: in String,
  writeNextRunAt: in Bool,
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Jobs.updateScheduledJob(
    id,
    sc,
    name,
    prompt,
    profileId,
    runAt,
    intervalSeconds,
    nextRunAt,
    status,
    writeNextRunAt
  )
}

/// Delete one of the caller's jobs. Returns the affected row count.
pub func deleteScheduledJob(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.Jobs.deleteScheduledJob(id, sc)
}

// ─── Chat Thread Branching ────────────────────────────────────────────────────
record IdMapEntry {
  pub oldId: String
  pub newId: String
}

/// Branch an existing session from a specified message turn into a new child session.
/// Copies transcript messages up to the chosen message (or all if forkedMessageId is empty),
/// creates new message IDs while preserving sequence numbers, and clones anchored comments,
/// attachments (with disk files), todos, highlights, linked repos, and profile settings.
pub func branchSession(
  parentSessionId: in String,
  forkedMessageId: in String,
  newSessionId: in String,
  sc: in CloudAgents.Pg.TenantScope,
  newBranch: in String,
): Result[Unit, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.SessionData.branchSession(parentSessionId, forkedMessageId, newSessionId, sc, newBranch)
}

/// Enqueue a session's emitted ingest body for durable delivery. Idempotent
/// per (sessionId, body) — a byte-identical re-enqueue (e.g. a retried
/// `emitRunnerCheckpoint` reproducing the same mapped objects) returns the
/// EXISTING row (whatever its current attempts/delivered state actually is)
/// rather than minting a duplicate, mirroring `addWebhook`'s
/// insert-then-read-back-by-natural-key idiom for an `ON CONFLICT DO NOTHING`
/// insert. The caller (`CloudAgents.GraphIngestDrain.enqueueAndAttemptDelivery`)
/// then claims the row before its immediate delivery attempt, so an
/// already-delivered or mid-backoff row is never re-POSTed early.
pub func enqueueGraphIngest(
  sessionId: in String, body: in String, url: in String, sc: in CloudAgents.Pg.TenantScope
): Result[GraphIngestOutboxRow, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.GraphIngest.enqueueGraphIngest(sessionId, body, url, sc)
}

/// One row by id, or None.
pub func getGraphIngest(
  id: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Option[GraphIngestOutboxRow], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.GraphIngest.getGraphIngest(id, sc)
}

/// Claim one row for an immediate delivery attempt: true when the row is
/// undelivered, due and not held by another claim, in which case the caller
/// now holds it for `CloudAgents.GraphIngestOutbox.leaseSeconds`
/// (docs/phase11-postgres-tenancy.md §5.3a).
pub func claimGraphIngest(id: in String, sc: in CloudAgents.Pg.TenantScope): Result[Bool, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.GraphIngest.claimGraphIngest(id, sc)
}

/// Claim up to `limit` due rows across every user, earliest-due first. Each
/// claimed row is held for `leaseSeconds` (see
/// `CloudAgents.GraphIngestOutbox.drainLeaseSeconds`): no
/// other drain or immediate attempt takes it until its outcome is recorded
/// or the lease runs out, so a drain that dies mid-row leaves it for a later
/// one. Each row carries its session owner's scope.
pub func claimDueGraphIngest(
  limit: in Int, leaseSeconds: in Int
): Result[slice[ClaimedGraphIngest], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.GraphIngest.claimDueGraphIngest(limit, leaseSeconds)
}

/// Record a retryable delivery failure: bump `attempts` to the caller-computed
/// new count, store the (already-bounded) error, and schedule the next
/// attempt at `nowMillisStr + delayMillis` (computed in SQL — see
/// `updateGraphIngestOutboxAttemptSql`'s doc comment), releasing the claim.
/// Returns rows affected (0 if the row was concurrently delivered or no
/// longer exists).
pub func markGraphIngestAttempt(
  id: in String,
  newAttempts: in String,
  error: in String,
  nowMillisStr: in String,
  delayMillis: in Int,
  sc: in CloudAgents.Pg.TenantScope,
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.GraphIngest.markGraphIngestAttempt(id, newAttempts, error, nowMillisStr, delayMillis, sc)
}

/// Record that a row has exhausted its retry budget: bump `attempts`, store
/// the terminal-labelled error, and exclude it from every later claim.
/// Returns rows affected.
pub func markGraphIngestTerminal(
  id: in String,
  newAttempts: in String,
  error: in String,
  sc: in CloudAgents.Pg.TenantScope,
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.GraphIngest.markGraphIngestTerminal(id, newAttempts, error, sc)
}

/// Mark a row delivered. Returns rows affected (0 = already delivered by a
/// concurrent drain, or the row no longer exists).
pub func markGraphIngestDelivered(
  id: in String, deliveredAt: in String, sc: in CloudAgents.Pg.TenantScope
): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.GraphIngest.markGraphIngestDelivered(id, deliveredAt, sc)
}

/// Delete delivered rows older than `retentionDays`, across every user.
/// Returns rows deleted. Best-effort housekeeping — a caller
/// (`CloudAgents.GraphIngestDrain`) runs this on every drain call and doesn't
/// fail the drain if it errors.
pub func pruneDeliveredGraphIngest(retentionDays: in Int): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.GraphIngest.pruneDeliveredGraphIngest(retentionDays)
}

// ─── Per-tenant graph-ingest bearer (docs/capture-ingest-outbox.md §5.1) ──────
/// Store (or replace) the tenant's graph-ingest bearer, encrypted at rest.
pub func putTenantGraphIngestToken(token: in String, sc: in CloudAgents.Pg.TenantScope): Result[Unit, CredentialError] {
  return CloudAgents.PgStore.GraphIngest.putTenantGraphIngestToken(token, sc)
}

/// Remove the tenant's graph-ingest bearer; rows affected (0 = none stored).
pub func deleteTenantGraphIngestToken(sc: in CloudAgents.Pg.TenantScope): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.GraphIngest.deleteTenantGraphIngestToken(sc)
}

/// `Some(updatedAt epoch-ms text)` when a bearer is stored, else `None`.
/// Never decrypts.
pub func tenantGraphIngestTokenStatus(sc: in CloudAgents.Pg.TenantScope): Result[Option[String], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.GraphIngest.tenantGraphIngestTokenStatus(sc)
}

/// The tenant's decrypted bearer, server-side use only; `None` when unset.
pub func tenantGraphIngestToken(sc: in CloudAgents.Pg.TenantScope): Result[Option[String], CredentialError] {
  return CloudAgents.PgStore.GraphIngest.tenantGraphIngestToken(sc)
}

// ─── Per-tenant ingress-proxy key (docs/ingress-registry.md) ─────────────────
/// Store (or replace) the tenant's ingress key, encrypted at rest.
pub func putTenantIngressKey(key: in String, sc: in CloudAgents.Pg.TenantScope): Result[Unit, CredentialError] {
  return CloudAgents.PgStore.IngressKeys.putTenantIngressKey(key, sc)
}

/// Remove the tenant's ingress key; rows affected (0 = none stored).
pub func deleteTenantIngressKey(sc: in CloudAgents.Pg.TenantScope): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.IngressKeys.deleteTenantIngressKey(sc)
}

/// `Some(updatedAt epoch-ms text)` when a key is stored, else `None`. Never decrypts.
pub func tenantIngressKeyStatus(sc: in CloudAgents.Pg.TenantScope): Result[Option[String], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.IngressKeys.tenantIngressKeyStatus(sc)
}

/// The tenant's decrypted ingress key, for the run start path only; `None` when unset.
pub func tenantIngressKey(sc: in CloudAgents.Pg.TenantScope): Result[Option[String], CredentialError] {
  return CloudAgents.PgStore.IngressKeys.tenantIngressKey(sc)
}

// ─── Per-tenant platform mint key (docs/runner-credentials.md "Platform-minted tokens") ──────────────────
/// Store (or replace) the tenant's platform mint key, encrypted at rest.
pub func putTenantPlatformMintKey(key: in String, sc: in CloudAgents.Pg.TenantScope): Result[Unit, CredentialError] {
  return CloudAgents.PgStore.PlatformMintKeys.putTenantPlatformMintKey(key, sc)
}

/// Remove the tenant's platform mint key; rows affected (0 = none stored).
pub func deleteTenantPlatformMintKey(sc: in CloudAgents.Pg.TenantScope): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.PlatformMintKeys.deleteTenantPlatformMintKey(sc)
}

/// `Some(updatedAt epoch-ms text)` when a key is stored, else `None`. Never decrypts.
pub func tenantPlatformMintKeyStatus(sc: in CloudAgents.Pg.TenantScope): Result[Option[String], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.PlatformMintKeys.tenantPlatformMintKeyStatus(sc)
}

/// The tenant's decrypted platform mint key, for the run start path only; `None` when unset.
pub func tenantPlatformMintKey(sc: in CloudAgents.Pg.TenantScope): Result[Option[String], CredentialError] {
  return CloudAgents.PgStore.PlatformMintKeys.tenantPlatformMintKey(sc)
}

// ─── Per-tenant GitHub App (docs/tenant-github-apps.md) ──────────────────────
/// Store (or replace) the tenant's GitHub App; the key is encrypted at rest.
pub func putTenantGithubApp(
  appId: in String, keyPem: in String, requireTokens: in Bool, strictIsolation: in Bool, sc: in CloudAgents.Pg.TenantScope
): Result[Unit, CredentialError] {
  return CloudAgents.PgStore.TenantGithubApps.putTenantGithubApp(appId, keyPem, requireTokens, strictIsolation, sc)
}

/// Remove the tenant's GitHub App; rows affected (0 = none stored).
pub func deleteTenantGithubApp(sc: in CloudAgents.Pg.TenantScope): Result[Int, CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.TenantGithubApps.deleteTenantGithubApp(sc)
}

/// The tenant's App without its key; never decrypts.
pub func tenantGithubAppStatus(
  sc: in CloudAgents.Pg.TenantScope
): Result[Option[CloudAgents.PgStore.TenantGithubApps.TenantGithubAppStatus], CloudAgents.Db.DbError] {
  return CloudAgents.PgStore.TenantGithubApps.tenantGithubAppStatus(sc)
}

/// The tenant's App with its key decrypted, for the run-credential broker only.
pub func tenantGithubApp(
  sc: in CloudAgents.Pg.TenantScope
): Result[Option[CloudAgents.PgStore.TenantGithubApps.TenantGithubApp], CredentialError] {
  return CloudAgents.PgStore.TenantGithubApps.tenantGithubApp(sc)
}
