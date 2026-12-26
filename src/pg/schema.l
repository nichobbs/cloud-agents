//! CloudAgents.Pg.Schema — the Postgres schema for the phase 11 store
//! (docs/phase11-postgres-tenancy.md §4, §5.3), as versioned migrations run by
//! `CloudAgents.Pg.Migrate` as `cloudagents_owner`.
//!
//! Three kinds of table (spec §4.2, §4.3, §4.3a):
//! - **Global** (`users`, `tenants`, `memberships`, `invitations`,
//!   `session_routes`, `github_token_cache`): read before a tenant is known,
//!   so not under row-level security. They hold identity and routing only.
//! - **Tenant-owned** (everything that belongs to an organisation): a leading
//!   `tenant_id` column, `FORCE ROW LEVEL SECURITY`, and a policy keyed on
//!   `app.current_tenant`.
//! - **User-owned** (`credentials`, `github_oauth_refresh`,
//!   `model_listing_cache`, `user_sync_state`): keyed by `user_id` with a
//!   policy on `app.current_user`, so they follow the user across
//!   organisations and stay private to them.
//!
//! Every policy and DEFAULT reads its setting through `NULLIF(..., '')`: once
//! a pooled connection has used a custom setting, an unset value reads back
//! as `''` rather than NULL (verified against Postgres 16). Without `NULLIF`
//! an unscoped insert would default `tenant_id` to `''` and the policy would
//! accept it. With it, unscoped reads match nothing and unscoped inserts are
//! rejected (by the policy's WITH CHECK, and by `NOT NULL` if it ever got that
//! far).
//!
//! Types follow what the earlier SQLite store wrote (every column was TEXT):
//! epoch-millisecond strings become `timestamptz`, with `''`/`'0'`
//! "unset" sentinels becoming NULL; `'0'`/`'1'` and `'true'`/`'false'` flags
//! become `boolean` (nullable where `''` is a third state); counts, positions
//! and sequence numbers become integers (12-digit zero padding on
//! `messages.seq` is a presentation concern, not stored). JSON stays `text`:
//! each JSON column is either compared or hashed byte for byte (capture
//! payloads, the ingest outbox body, permission rule inputs) or passed through
//! verbatim, and none is queried by path.
//!
//! No foreign keys between tenant-owned tables yet: the earlier SQLite store had
//! none and its delete paths rely on application ordering, so each is added
//! with its domain's port (slice C) once that ordering is verified. A stray
//! cross-tenant id cannot be read through, because both rows are under RLS.
//!
//! `0001_baseline` is frozen: deployments applied it before the cut-over
//! (slice E), so every change goes in a new migration.
@runtime_checked
package CloudAgents.Pg.Schema

import Std.Core

pub record PgMigration {
  pub version: String
  pub statements: slice[String]
}

pub func migrations(): slice[PgMigration] {
  return [
    PgMigration(version = "0001_baseline", statements = baselineStatements()),
    PgMigration(version = "0002_cutover", statements = cutoverStatements()),
    PgMigration(version = "0003_profile_setup_script", statements = profileSetupScriptStatements()),
    PgMigration(version = "0004_profile_delegate_allow", statements = profileDelegateAllowStatements()),
    PgMigration(version = "0005_claude_session_import", statements = claudeSessionImportStatements()),
    PgMigration(version = "0006_graph_ingest_tokens", statements = graphIngestTokenStatements()),
    PgMigration(version = "0007_security_events", statements = securityEventStatements()),
    PgMigration(version = "0008_kill_switch", statements = killSwitchStatements()),
    PgMigration(version = "0009_web_sessions", statements = webSessionStatements()),
    PgMigration(version = "0010_run_credential_grants", statements = runCredentialGrantStatements()),
    PgMigration(version = "0011_run_credential_grants_fallback", statements = runCredentialGrantFallbackStatements()),
    PgMigration(version = "0012_profile_repo_mcp_trust", statements = profileRepoMcpTrustStatements()),
    PgMigration(version = "0013_import_token_expiry", statements = importTokenExpiryStatements()),
    PgMigration(version = "0014_spaces", statements = spaceStatements()),
    PgMigration(version = "0015_capture_redaction", statements = captureRedactionStatements()),
    PgMigration(version = "0016_tenant_github_apps", statements = tenantGithubAppStatements()),
    PgMigration(version = "0017_security_events_retention", statements = securityEventRetentionStatements()),
    PgMigration(version = "0018_run_credential_renewals", statements = runCredentialRenewalStatements()),
    PgMigration(version = "0019_run_renewal_leases", statements = runRenewalLeaseStatements()),
    PgMigration(version = "0020_tenant_github_app_isolation", statements = tenantGithubAppIsolationStatements()),
    PgMigration(version = "0021_handoff_tokens", statements = handoffTokenStatements()),
    PgMigration(version = "0022_handoff_push_grants", statements = handoffPushGrantStatements()),
    PgMigration(version = "0023_handoff_push_outcomes", statements = handoffPushOutcomeStatements()),
    PgMigration(version = "0024_handoff_push_queue", statements = handoffPushQueueStatements()),
    PgMigration(version = "0025_tenant_model_credentials", statements = tenantModelCredentialStatements()),
    PgMigration(version = "0026_grant_model_source", statements = grantModelSourceStatements()),
    PgMigration(version = "0027_run_model_tokens", statements = runModelTokenStatements()),
    PgMigration(version = "0028_model_caps", statements = modelCapStatements()),
    PgMigration(version = "0029_handoff_token_org_model", statements = handoffTokenOrgModelStatements()),
    PgMigration(version = "0030_tenant_ingress_keys", statements = tenantIngressKeyStatements()),
    PgMigration(version = "0031_tenant_platform_mint_keys", statements = tenantPlatformMintKeyStatements()),
    PgMigration(version = "0032_platform_token_grants", statements = platformTokenGrantStatements()),
    PgMigration(version = "0034_ledger_detected", statements = ledgerDetectedStatements()),
    PgMigration(version = "0035_run_postures", statements = runPostureStatements()),
    PgMigration(version = "0036_egress_contacts", statements = egressContactStatements()),
    PgMigration(version = "0037_egress_reports", statements = egressReportStatements()),
    PgMigration(version = "0038_egress_credentials", statements = egressCredentialStatements())
  ]
}

pub func latestVersion(): String {
  return "0038_egress_credentials"
}

// ─── Fragments ──────────────────────────────────────────────────────────────
func tenantSetting(): String {
  return "NULLIF(current_setting('app.current_tenant', true), '')"
}

func userSetting(): String {
  return "NULLIF(current_setting('app.current_user', true), '')"
}

func tenantCol(): String {
  return "tenant_id text NOT NULL DEFAULT " + tenantSetting() + " CHECK (tenant_id <> ''), "
}

func userOwnerCol(): String {
  return "user_id text NOT NULL DEFAULT " + userSetting() + " CHECK (user_id <> ''), "
}

func appDml(table: in String): String {
  return "GRANT SELECT, INSERT, UPDATE, DELETE ON public." + table + " TO cloudagents_app"
}

/// A tenant-owned table: the CREATE (with `tenant_id` prepended to `body`),
/// forced RLS, the isolation policy, and the service-role grant.
func tenantTable(name: in String, body: in String): slice[String] {
  return [
    "CREATE TABLE public." + name + " (" + tenantCol() + body + ")",
    "ALTER TABLE public." + name + " ENABLE ROW LEVEL SECURITY",
    "ALTER TABLE public." + name + " FORCE ROW LEVEL SECURITY",
    "CREATE POLICY tenant_isolation ON public." + name + " USING (tenant_id = " + tenantSetting() +
      ") WITH CHECK (tenant_id = " +
      tenantSetting() +
      ")",
    appDml(name)
  ]
}

/// A user-owned table: `user_id` prepended to `body`, forced RLS on the user.
func userTable(name: in String, body: in String): slice[String] {
  return [
    "CREATE TABLE public." + name + " (" + userOwnerCol() + body + ")",
    "ALTER TABLE public." + name + " ENABLE ROW LEVEL SECURITY",
    "ALTER TABLE public." + name + " FORCE ROW LEVEL SECURITY",
    "CREATE POLICY user_isolation ON public." + name + " USING (user_id = " + userSetting() +
      ") WITH CHECK (user_id = " +
      userSetting() +
      ")",
    appDml(name)
  ]
}

/// Read-only access for a listing function (§5.3a): the claimer may select
/// the table's rows, never change them.
func claimerReadPolicy(name: in String): String {
  return "CREATE POLICY claimer_select ON public." + name + " FOR SELECT TO cloudagents_claimer USING (true)"
}

/// The two policies that let the claim functions (owned by
/// `cloudagents_claimer`) see and lease rows across tenants or users (spec
/// §5.3). Permissive policies combine with OR per role; the isolation policy
/// never matches for the claimer, which has no scope set.
func claimerPolicies(name: in String): slice[String] {
  return [
    "CREATE POLICY claimer_select ON public." + name + " FOR SELECT TO cloudagents_claimer USING (true)",
    "CREATE POLICY claimer_update ON public." + name + " FOR UPDATE TO cloudagents_claimer USING (true)"
  ]
}

func concat(parts: in slice[slice[String]]): slice[String] {
  var acc: slice[String] = []
  for p in parts {
    for s in p {
      acc = acc.append(s)
    }
  }
  return acc
}

// ─── Global tables ──────────────────────────────────────────────────────────
func globalTables(): slice[String] {
  return [
    "GRANT SELECT ON public.schema_migrations TO cloudagents_app",
    "CREATE TABLE public.users (" + "id text PRIMARY KEY CHECK (id <> ''), " + "github_id bigint UNIQUE, " +
      "github_login text NOT NULL DEFAULT '', " +
      "created_at timestamptz NOT NULL DEFAULT now())",
    "GRANT SELECT, INSERT, UPDATE ON public.users TO cloudagents_app",
    "CREATE TABLE public.tenants (" + "id text PRIMARY KEY CHECK (id <> ''), " + "name text NOT NULL, " +
      "kind text NOT NULL CHECK (kind IN ('personal', 'github_org', 'native')), " +
      "github_org_id bigint UNIQUE, " +
      "created_at timestamptz NOT NULL DEFAULT now(), " +
      "CHECK (kind <> 'github_org' OR github_org_id IS NOT NULL))",
    "GRANT SELECT, INSERT, UPDATE ON public.tenants TO cloudagents_app",
    "CREATE TABLE public.memberships (" + "tenant_id text NOT NULL REFERENCES public.tenants (id), " +
      "user_id text NOT NULL REFERENCES public.users (id), " +
      "role text NOT NULL CHECK (role IN ('owner', 'admin', 'member')), " +
      "source text NOT NULL CHECK (source IN ('github', 'native')), " +
      "suspended boolean NOT NULL DEFAULT false, " +
      "created_at timestamptz NOT NULL DEFAULT now(), " +
      "synced_at timestamptz, " +
      "PRIMARY KEY (tenant_id, user_id))",
    "CREATE INDEX memberships_user ON public.memberships (user_id)",
    "GRANT SELECT, INSERT, UPDATE, DELETE ON public.memberships TO cloudagents_app",
    "CREATE TABLE public.invitations (" + "id text PRIMARY KEY, " +
      "tenant_id text NOT NULL REFERENCES public.tenants (id), " +
      "token_hash text NOT NULL UNIQUE, " +
      "github_login text NOT NULL, " +
      "role text NOT NULL CHECK (role IN ('admin', 'member')), " +
      "created_by text NOT NULL REFERENCES public.users (id), " +
      "created_at timestamptz NOT NULL DEFAULT now(), " +
      "expires_at timestamptz NOT NULL, " +
      "accepted_at timestamptz)",
    "CREATE INDEX invitations_tenant ON public.invitations (tenant_id)",
    "GRANT SELECT, INSERT, UPDATE, DELETE ON public.invitations TO cloudagents_app",
    "CREATE TABLE public.session_routes (" + "session_id text PRIMARY KEY, " +
      "tenant_id text NOT NULL REFERENCES public.tenants (id), user_id text NOT NULL, " +
      "callback_token_hash text NOT NULL DEFAULT '')",
    "GRANT SELECT, INSERT, UPDATE, DELETE ON public.session_routes TO cloudagents_app",
    "CREATE TABLE public.github_token_cache (" + "token_hash text PRIMARY KEY, " +
      "user_id text NOT NULL DEFAULT '', " +
      "login text NOT NULL DEFAULT '', " +
      "expires_at timestamptz NOT NULL)",
    "GRANT SELECT, INSERT, UPDATE, DELETE ON public.github_token_cache TO cloudagents_app"
  ]
}

// ─── User-owned tables ──────────────────────────────────────────────────────
func userTables(): slice[String] {
  return concat(
    [
      userTable(
        "credentials",
        "id text NOT NULL, name text NOT NULL, value_encrypted text NOT NULL, " +
          "created_at timestamptz NOT NULL, updated_at timestamptz NOT NULL, " +
          "PRIMARY KEY (user_id, id), UNIQUE (user_id, name)"
      ),
      userTable(
        "github_oauth_refresh",
        "refresh_token text NOT NULL, access_expires_at timestamptz NOT NULL, " +
          "refresh_expires_at timestamptz NOT NULL, updated_at timestamptz NOT NULL, PRIMARY KEY (user_id)"
      ),
      userTable(
        "model_listing_cache",
        "provider text NOT NULL, body text NOT NULL, fetched_at timestamptz NOT NULL, " +
          "PRIMARY KEY (user_id, provider)"
      ),
      userTable(
        "user_sync_state",
        "github_synced_at timestamptz, claimed_until timestamptz, " +
          "PRIMARY KEY (user_id), FOREIGN KEY (user_id) REFERENCES public.users (id)"
      ),
      claimerPolicies("user_sync_state"),
      [
        "GRANT SELECT (user_id, github_synced_at, claimed_until), UPDATE (claimed_until) " +
          "ON public.user_sync_state TO cloudagents_claimer",
        "GRANT SELECT (user_id, source) ON public.memberships TO cloudagents_claimer"
      ]
    ]
  )
}

// ─── Tenant-owned tables: sessions and transcript ───────────────────────────
func sessionTables(): slice[String] {
  return concat(
    [
      tenantTable(
        "sessions",
        "id text NOT NULL, user_id text NOT NULL, repo_url text NOT NULL, " +
          "branch text NOT NULL DEFAULT '', container_id text NOT NULL DEFAULT '', harness text NOT NULL, " +
          "model text NOT NULL DEFAULT '', native_session_id text NOT NULL DEFAULT '', " +
          "status text NOT NULL CHECK (status IN ('CREATED', 'CLONING', 'IDLE', 'RUNNING', 'WARM', 'DESTROYED')), " +
          "created_at timestamptz NOT NULL, last_message_at timestamptz NOT NULL, " +
          "profile_id text NOT NULL DEFAULT '', progress_summary text NOT NULL DEFAULT '', " +
          "progress_percent smallint CHECK (progress_percent BETWEEN 0 AND 100), " +
          "is_archived boolean NOT NULL DEFAULT false, group_id text NOT NULL DEFAULT '', " +
          "last_viewed_at timestamptz, parent_session_id text NOT NULL DEFAULT '', " +
          "forked_from_message_id text NOT NULL DEFAULT '', observes_session_id text NOT NULL DEFAULT '', " +
          "run_instance text NOT NULL DEFAULT '', run_heartbeat_at timestamptz, reap_claimed_until timestamptz, " +
          "PRIMARY KEY (tenant_id, id)"
      ),
      [
        "CREATE INDEX sessions_user ON public.sessions (tenant_id, user_id)",
        "CREATE INDEX sessions_parent ON public.sessions (tenant_id, parent_session_id)",
        "CREATE INDEX sessions_running ON public.sessions (run_heartbeat_at) WHERE status = 'RUNNING'",
        "CREATE INDEX sessions_warm ON public.sessions (last_message_at) WHERE status = 'WARM'"
      ],
      // The stranded-run sweep and the warm reaper (§5.3a) find sessions in
      // every tenant through claim_stranded_runs and claim_warm_sessions; the
      // claimer sees only the columns those need, and writes only the run's
      // holder and heartbeat and the reap lease.
      claimerPolicies("sessions"),
      [
        "GRANT SELECT (tenant_id, id, user_id, status, container_id, last_message_at, is_archived, run_instance, " +
          "run_heartbeat_at, reap_claimed_until), UPDATE (run_instance, run_heartbeat_at, reap_claimed_until) " +
          "ON public.sessions TO cloudagents_claimer"
      ],
      tenantTable(
        "messages",
        "id text NOT NULL, session_id text NOT NULL, role text NOT NULL CHECK (role IN ('user', 'agent')), " +
          "content text NOT NULL, seq bigint NOT NULL CHECK (seq >= 0), created_at timestamptz NOT NULL, " +
          "search_vector tsvector GENERATED ALWAYS AS (to_tsvector('simple'::regconfig, content)) STORED, " +
          "PRIMARY KEY (tenant_id, id)"
      ),
      [
        "CREATE INDEX messages_session_seq ON public.messages (tenant_id, session_id, seq)",
        "CREATE INDEX messages_search ON public.messages USING gin (search_vector)"
      ],
      tenantTable(
        "comments",
        "id text NOT NULL, message_id text NOT NULL, session_id text NOT NULL, body text NOT NULL, " +
          "created_at timestamptz NOT NULL, PRIMARY KEY (tenant_id, id)"
      ),
      ["CREATE INDEX comments_session ON public.comments (tenant_id, session_id)"],
      tenantTable(
        "todos",
        "id text NOT NULL, session_id text NOT NULL, message_id text NOT NULL DEFAULT '', note text NOT NULL, " +
          "done boolean NOT NULL, created_at timestamptz NOT NULL, " +
          "status text NOT NULL CHECK (status IN ('pending', 'in_progress', 'done')), " +
          "updated_at timestamptz NOT NULL, source text NOT NULL DEFAULT '' CHECK (source IN ('', 'plan')), " +
          "PRIMARY KEY (tenant_id, id)"
      ),
      ["CREATE INDEX todos_session_updated ON public.todos (tenant_id, session_id, updated_at)"],
      tenantTable(
        "runs",
        "id text NOT NULL, session_id text NOT NULL, user_id text NOT NULL, prompt_preview text NOT NULL, " +
          "harness text NOT NULL, model text NOT NULL DEFAULT '', " +
          "status text NOT NULL CHECK (status IN ('running', 'succeeded', 'failed', 'cancelled')), " +
          "started_at timestamptz NOT NULL, ended_at timestamptz, PRIMARY KEY (tenant_id, id)"
      ),
      [
        "CREATE INDEX runs_session ON public.runs (tenant_id, session_id)",
        "CREATE INDEX runs_user ON public.runs (tenant_id, user_id)"
      ],
      tenantTable(
        "session_repos",
        "id text NOT NULL, session_id text NOT NULL, repo_url text NOT NULL, branch text NOT NULL DEFAULT '', " +
          "created_at timestamptz NOT NULL, PRIMARY KEY (tenant_id, id), UNIQUE (tenant_id, session_id, repo_url)"
      ),
      tenantTable(
        "session_groups",
        "id text NOT NULL, user_id text NOT NULL, name text NOT NULL, parent_id text NOT NULL DEFAULT '', " +
          "created_at timestamptz NOT NULL, PRIMARY KEY (tenant_id, id)"
      ),
      ["CREATE INDEX session_groups_user ON public.session_groups (tenant_id, user_id)"],
      tenantTable(
        "session_highlights",
        "id text NOT NULL, session_id text NOT NULL, message_id text NOT NULL DEFAULT '', " +
          "kind text NOT NULL CHECK (kind IN ('discovery', 'issue', 'workaround', 'revert', 'incomplete', 'followup')), " +
          "title text NOT NULL, detail text NOT NULL, created_at timestamptz NOT NULL, PRIMARY KEY (tenant_id, id)"
      ),
      ["CREATE INDEX session_highlights_session ON public.session_highlights (tenant_id, session_id)"],
      tenantTable(
        "highlight_scans",
        "session_id text NOT NULL, last_seq bigint NOT NULL CHECK (last_seq >= 0), PRIMARY KEY (tenant_id, session_id)"
      ),
      tenantTable(
        "session_events",
        "session_id text NOT NULL, seq bigint NOT NULL CHECK (seq >= 0), event_type text NOT NULL, " +
          "payload text NOT NULL, prev_hash text NOT NULL DEFAULT '', hash text NOT NULL, " +
          "created_at timestamptz NOT NULL, PRIMARY KEY (tenant_id, session_id, seq)"
      ),
      tenantTable(
        "session_attachments",
        "id text NOT NULL, session_id text NOT NULL, message_id text NOT NULL DEFAULT '', file_name text NOT NULL, " +
          "stored_name text NOT NULL, mime_type text NOT NULL, " +
          "kind text NOT NULL CHECK (kind IN ('image', 'document')), " +
          "size_bytes bigint NOT NULL CHECK (size_bytes >= 0), created_at timestamptz NOT NULL, " +
          "PRIMARY KEY (tenant_id, id)"
      ),
      [
        "CREATE INDEX session_attachments_session ON public.session_attachments (tenant_id, session_id)",
        "CREATE INDEX session_attachments_message ON public.session_attachments (tenant_id, message_id)"
      ],
      tenantTable(
        "artifacts",
        "id text NOT NULL, session_id text NOT NULL, file_name text NOT NULL, stored_name text NOT NULL, " +
          "mime_type text NOT NULL, description text NOT NULL DEFAULT '', " +
          "size_bytes bigint NOT NULL CHECK (size_bytes >= 0), created_at timestamptz NOT NULL, " +
          "repo_key text NOT NULL DEFAULT '', owner_user_id text NOT NULL DEFAULT '', PRIMARY KEY (tenant_id, id)"
      ),
      [
        "CREATE INDEX artifacts_session ON public.artifacts (tenant_id, session_id)",
        "CREATE INDEX artifacts_owner_repo ON public.artifacts (tenant_id, owner_user_id, repo_key)"
      ],
      tenantTable(
        "notifications",
        "id text NOT NULL, session_id text NOT NULL, " +
          "level text NOT NULL CHECK (level IN ('info', 'done', 'blocked')), summary text NOT NULL, " +
          "created_at timestamptz NOT NULL, read_at timestamptz, PRIMARY KEY (tenant_id, id)"
      ),
      ["CREATE INDEX notifications_session ON public.notifications (tenant_id, session_id)"]
    ]
  )
}

// ─── Tenant-owned tables: interactive requests ──────────────────────────────
func requestTables(): slice[String] {
  return concat(
    [
      tenantTable(
        "permission_requests",
        "id text NOT NULL, session_id text NOT NULL, tool_name text NOT NULL, input_json text NOT NULL, " +
          "status text NOT NULL CHECK (status IN ('pending', 'allowed', 'denied')), " +
          "updated_input_json text NOT NULL DEFAULT '', note text NOT NULL DEFAULT '', " +
          "created_at timestamptz NOT NULL, decided_at timestamptz, PRIMARY KEY (tenant_id, id)"
      ),
      ["CREATE INDEX permission_requests_session ON public.permission_requests (tenant_id, session_id)"],
      // input_json is matched byte for byte and can exceed a btree entry, so
      // uniqueness is enforced on a digest of it. md5 because a generated
      // column must be IMMUTABLE and sha256 needs convert_to/textsend, which
      // are only STABLE. The digest is a uniqueness key, not a security
      // boundary: a collision could only reject a distinct rule, never admit
      // one, and matching still compares input_json itself.
      tenantTable(
        "permission_rules",
        "id text NOT NULL, session_id text NOT NULL, tool_name text NOT NULL, input_json text NOT NULL, " +
          "input_digest text GENERATED ALWAYS AS (md5(input_json)) STORED, " +
          "created_at timestamptz NOT NULL, PRIMARY KEY (tenant_id, id), " +
          "UNIQUE (tenant_id, session_id, tool_name, input_digest)"
      ),
      tenantTable(
        "user_questions",
        "id text NOT NULL, session_id text NOT NULL, question text NOT NULL, options_json text NOT NULL DEFAULT '', " +
          "status text NOT NULL CHECK (status IN ('pending', 'answered', 'timed_out')), " +
          "answer text NOT NULL DEFAULT '', created_at timestamptz NOT NULL, decided_at timestamptz, " +
          "PRIMARY KEY (tenant_id, id)"
      ),
      ["CREATE INDEX user_questions_session ON public.user_questions (tenant_id, session_id)"],
      tenantTable(
        "secret_requests",
        "id text NOT NULL, session_id text NOT NULL, name text NOT NULL, reason text NOT NULL DEFAULT '', " +
          "status text NOT NULL CHECK (status IN ('pending', 'approved', 'denied', 'timed_out')), " +
          "created_at timestamptz NOT NULL, decided_at timestamptz, delivered_at timestamptz, " +
          "PRIMARY KEY (tenant_id, id)"
      ),
      ["CREATE INDEX secret_requests_session ON public.secret_requests (tenant_id, session_id)"]
    ]
  )
}

// ─── Tenant-owned tables: library, profiles, jobs ───────────────────────────
func libraryTables(): slice[String] {
  return concat(
    [
      tenantTable(
        "prompts",
        "id text NOT NULL, user_id text NOT NULL, name text NOT NULL, body text NOT NULL, " +
          "use_count integer NOT NULL DEFAULT 0 CHECK (use_count >= 0), created_at timestamptz NOT NULL, " +
          "updated_at timestamptz NOT NULL, PRIMARY KEY (tenant_id, id)"
      ),
      ["CREATE INDEX prompts_user ON public.prompts (tenant_id, user_id)"],
      tenantTable(
        "prompt_tags",
        "id text NOT NULL, prompt_id text NOT NULL, user_id text NOT NULL, tag text NOT NULL, " +
          "PRIMARY KEY (tenant_id, id), UNIQUE (tenant_id, prompt_id, tag)"
      ),
      ["CREATE INDEX prompt_tags_user_tag ON public.prompt_tags (tenant_id, user_id, tag)"],
      tenantTable(
        "profiles",
        "id text NOT NULL, user_id text NOT NULL, name text NOT NULL, harness text NOT NULL DEFAULT '', " +
          "network_policy text NOT NULL CHECK (network_policy IN ('full', 'none', 'restricted')), " +
          "credential_mode text NOT NULL CHECK (credential_mode IN ('all', 'selected')), " +
          "created_at timestamptz NOT NULL, updated_at timestamptz NOT NULL, " +
          "tool_mode text NOT NULL DEFAULT 'all' CHECK (tool_mode IN ('all', 'selected')), " +
          "PRIMARY KEY (tenant_id, id), UNIQUE (tenant_id, user_id, name)"
      ),
      profileLink("profile_credentials", "credential_name"),
      profileLink("profile_tools", "tool_name"),
      profileLink("profile_skills", "skill_id"),
      profileLink("profile_subagents", "subagent_id"),
      profileLink("profile_mcp_servers", "mcp_server_id"),
      tenantTable(
        "skills",
        "id text NOT NULL, user_id text NOT NULL, name text NOT NULL, description text NOT NULL, " +
          "body text NOT NULL, created_at timestamptz NOT NULL, updated_at timestamptz NOT NULL, " +
          "PRIMARY KEY (tenant_id, id), UNIQUE (tenant_id, user_id, name)"
      ),
      tenantTable(
        "subagents",
        "id text NOT NULL, user_id text NOT NULL, name text NOT NULL, description text NOT NULL, " +
          "system_prompt text NOT NULL, model text NOT NULL DEFAULT '', created_at timestamptz NOT NULL, " +
          "updated_at timestamptz NOT NULL, PRIMARY KEY (tenant_id, id), UNIQUE (tenant_id, user_id, name)"
      ),
      tenantTable(
        "mcp_servers",
        "id text NOT NULL, user_id text NOT NULL, name text NOT NULL, " +
          "transport text NOT NULL CHECK (transport IN ('stdio', 'url')), command text NOT NULL DEFAULT '', " +
          "url text NOT NULL DEFAULT '', created_at timestamptz NOT NULL, updated_at timestamptz NOT NULL, " +
          "enabled boolean NOT NULL DEFAULT true, PRIMARY KEY (tenant_id, id), UNIQUE (tenant_id, user_id, name)"
      ),
      mcpServerPart("mcp_server_args"),
      mcpServerPart("mcp_server_env"),
      mcpServerPart("mcp_server_headers"),
      tenantTable(
        "memories",
        "id text NOT NULL, user_id text NOT NULL, repo_key text NOT NULL, mem_key text NOT NULL, " +
          "value text NOT NULL, created_at timestamptz NOT NULL, updated_at timestamptz NOT NULL, " +
          "PRIMARY KEY (tenant_id, id), UNIQUE (tenant_id, user_id, repo_key, mem_key)"
      ),
      tenantTable(
        "repo_tasks",
        "id text NOT NULL, user_id text NOT NULL, repo_key text NOT NULL, description text NOT NULL, " +
          "status text NOT NULL CHECK (status IN ('open', 'done')), created_at timestamptz NOT NULL, " +
          "updated_at timestamptz NOT NULL, PRIMARY KEY (tenant_id, id)"
      ),
      ["CREATE INDEX repo_tasks_user_repo_status ON public.repo_tasks (tenant_id, user_id, repo_key, status)"],
      tenantTable(
        "scheduled_jobs",
        "id text NOT NULL, user_id text NOT NULL, name text NOT NULL, prompt text NOT NULL, " +
          "profile_id text NOT NULL DEFAULT '', repo_url text NOT NULL DEFAULT '', branch text NOT NULL DEFAULT '', " +
          "harness text NOT NULL DEFAULT '', model text NOT NULL DEFAULT '', run_at timestamptz, " +
          "interval_seconds integer CHECK (interval_seconds > 0), next_run_at timestamptz, " +
          "last_run_at timestamptz, session_id text NOT NULL DEFAULT '', " +
          "status text NOT NULL CHECK (status IN ('active', 'paused', 'cancelled', 'completed')), " +
          "created_at timestamptz NOT NULL, PRIMARY KEY (tenant_id, id)"
      ),
      [
        "CREATE INDEX scheduled_jobs_user ON public.scheduled_jobs (tenant_id, user_id)",
        "CREATE INDEX scheduled_jobs_due ON public.scheduled_jobs (status, next_run_at)"
      ],
      // Claimed by claim_scheduled_jobs (§5.3a), which advances the schedule
      // itself: the claimer reads the scheduling columns and writes only
      // next_run_at, last_run_at and status.
      claimerPolicies("scheduled_jobs"),
      [
        "GRANT SELECT (tenant_id, id, user_id, status, next_run_at, last_run_at, interval_seconds), " +
          "UPDATE (next_run_at, last_run_at, status) ON public.scheduled_jobs TO cloudagents_claimer"
      ],
      tenantTable(
        "webhooks",
        "id text NOT NULL, user_id text NOT NULL, url text NOT NULL, created_at timestamptz NOT NULL, " +
          "PRIMARY KEY (tenant_id, id), UNIQUE (tenant_id, user_id, url)"
      ),
      tenantTable(
        "webhook_events",
        "id text NOT NULL, user_id text NOT NULL, session_id text NOT NULL, run_id text NOT NULL, " +
          "status text NOT NULL CHECK (status IN ('succeeded', 'failed', 'cancelled')), " +
          "delivered boolean NOT NULL DEFAULT false, created_at timestamptz NOT NULL, PRIMARY KEY (tenant_id, id)"
      ),
      ["CREATE INDEX webhook_events_pending ON public.webhook_events (tenant_id, user_id, delivered)"]
    ]
  )
}

func profileLink(name: in String, col: in String): slice[String] {
  return concat(
    [
      tenantTable(
        name,
        "id text NOT NULL, profile_id text NOT NULL, user_id text NOT NULL, " + col + " text NOT NULL, " +
          "PRIMARY KEY (tenant_id, id), UNIQUE (tenant_id, profile_id, " +
          col +
          ")"
      )
    ]
  )
}

func mcpServerPart(name: in String): slice[String] {
  return concat(
    [
      tenantTable(
        name,
        "id text NOT NULL, mcp_server_id text NOT NULL, user_id text NOT NULL, " +
          "position integer NOT NULL CHECK (position >= 0), value text NOT NULL, PRIMARY KEY (tenant_id, id)"
      ),
      ["CREATE INDEX " + name + "_server ON public." + name + " (tenant_id, mcp_server_id)"]
    ]
  )
}

// ─── Tenant-owned tables: capture handoff ───────────────────────────────────
/// The graph-ingest outbox. `body` is canonical JSON whose exact bytes are
/// hashed into `body_hash` and re-sent verbatim. `given_up_at` replaces the
/// earlier SQLite store's `next_attempt_at = '99999999999999'` terminal sentinel, and
/// `claimed_until` is the §5.3 lease. `user_id` is the session owner, whose
/// scope a drain records the outcome under. The claimer may delete delivered
/// rows only, for `prune_graph_ingest_outbox`.
func outboxTables(): slice[String] {
  return concat(
    [
      tenantTable(
        "graph_ingest_outbox",
        "id text NOT NULL, user_id text NOT NULL, session_id text NOT NULL, body text NOT NULL, body_hash text NOT NULL, " +
          "url text NOT NULL, created_at timestamptz NOT NULL, attempts integer NOT NULL DEFAULT 0 CHECK (attempts >= 0), " +
          "next_attempt_at timestamptz NOT NULL, last_error text NOT NULL DEFAULT '', delivered_at timestamptz, " +
          "given_up_at timestamptz, claimed_until timestamptz, " +
          "PRIMARY KEY (tenant_id, id), UNIQUE (tenant_id, session_id, body_hash)"
      ),
      [
        "CREATE INDEX graph_ingest_outbox_due ON public.graph_ingest_outbox (next_attempt_at) " +
          "WHERE delivered_at IS NULL AND given_up_at IS NULL"
      ],
      claimerPolicies("graph_ingest_outbox"),
      [
        "CREATE POLICY claimer_delete ON public.graph_ingest_outbox FOR DELETE TO cloudagents_claimer " +
          "USING (delivered_at IS NOT NULL)",
        "GRANT SELECT (tenant_id, id, user_id, next_attempt_at, delivered_at, given_up_at, claimed_until), " +
          "UPDATE (claimed_until), DELETE ON public.graph_ingest_outbox TO cloudagents_claimer"
      ]
    ]
  )
}

// ─── Tenant-owned tables: session ledger ────────────────────────────────────
func ledgerTables(): slice[String] {
  return concat(
    [
      tenantTable(
        "ledger_sessions",
        "session_id text NOT NULL, seq bigint NOT NULL DEFAULT 0 CHECK (seq >= 0), " +
          "policy_status text NOT NULL DEFAULT '' CHECK (policy_status IN ('', 'absent', 'loaded', 'invalid')), " +
          "policy_json text NOT NULL DEFAULT '', policy_error text NOT NULL DEFAULT '', " +
          "created_at timestamptz NOT NULL, PRIMARY KEY (tenant_id, session_id)"
      ),
      tenantTable(
        "ledger_items",
        "session_id text NOT NULL, item_id text NOT NULL, title text NOT NULL, url text NOT NULL DEFAULT '', " +
          "state text NOT NULL CHECK (state IN ('queued', 'in_progress', 'pr_open', 'done', 'blocked', 'needs_human', 'skipped')), " +
          "blocked_by text NOT NULL DEFAULT '[]', blocked_reason text NOT NULL DEFAULT '', " +
          "prerequisite_proposal text NOT NULL DEFAULT '', recommendation text NOT NULL DEFAULT '', " +
          "pr_url text NOT NULL DEFAULT '', ord integer NOT NULL CHECK (ord >= 0), created_at timestamptz NOT NULL, " +
          "updated_at timestamptz NOT NULL, updated_seq bigint NOT NULL CHECK (updated_seq >= 0), " +
          "PRIMARY KEY (tenant_id, session_id, item_id)"
      ),
      tenantTable(
        "ledger_entries",
        "id text NOT NULL, session_id text NOT NULL, item_id text NOT NULL, " +
          "kind text NOT NULL CHECK (kind IN ('decision', 'deviation', 'shortcut', 'blocker', 'question', 'note')), " +
          "severity text NOT NULL CHECK (severity IN ('info', 'review', 'blocking')), " +
          "declared_severity text NOT NULL DEFAULT '' CHECK (declared_severity IN ('', 'info', 'review', 'blocking')), " +
          "summary text NOT NULL, detail text NOT NULL DEFAULT '', options_json text NOT NULL DEFAULT '[]', " +
          "chosen text NOT NULL DEFAULT '', rationale text NOT NULL DEFAULT '', recommendation text NOT NULL DEFAULT '', " +
          "proceeding_with text NOT NULL DEFAULT '', reversible boolean, files_json text NOT NULL DEFAULT '[]', " +
          "tags_json text NOT NULL DEFAULT '[]', source text NOT NULL CHECK (source IN ('declared', 'observed', 'system')), " +
          "undeclared boolean NOT NULL, matched_entry_id text NOT NULL DEFAULT '', " +
          "origin text NOT NULL DEFAULT '' CHECK (origin IN ('', 'transition')), supersedes text NOT NULL DEFAULT '', " +
          "transcript_seq bigint CHECK (transcript_seq >= 0), " +
          "review_state text NOT NULL CHECK (review_state IN ('pending', 'approved', 'rejected', 'commented', 'not_required', 'resolved')), " +
          "review_by text NOT NULL DEFAULT '', review_at timestamptz, review_comment text NOT NULL DEFAULT '', " +
          "created_at timestamptz NOT NULL, created_seq bigint NOT NULL CHECK (created_seq >= 0), " +
          "updated_seq bigint NOT NULL CHECK (updated_seq >= 0), observed_from bigint CHECK (observed_from >= 0), " +
          "confidence numeric(4,3) CHECK (confidence BETWEEN 0 AND 1), evidence text NOT NULL DEFAULT '', " +
          "provisional boolean, PRIMARY KEY (tenant_id, id)"
      ),
      ["CREATE INDEX ledger_entries_session ON public.ledger_entries (tenant_id, session_id, review_state)"],
      tenantTable(
        "ledger_transitions",
        "id text NOT NULL, session_id text NOT NULL, item_id text NOT NULL, from_state text NOT NULL, " +
          "to_state text NOT NULL, actor text NOT NULL CHECK (actor IN ('agent', 'human', 'github-sync')), " +
          "reason text NOT NULL DEFAULT '', at timestamptz NOT NULL, seq bigint NOT NULL CHECK (seq >= 0), " +
          "PRIMARY KEY (tenant_id, id)"
      ),
      ["CREATE INDEX ledger_transitions_item ON public.ledger_transitions (tenant_id, session_id, item_id)"],
      tenantTable(
        "ledger_feedback",
        "id text NOT NULL, session_id text NOT NULL, entry_id text NOT NULL DEFAULT '', item_id text NOT NULL, " +
          "kind text NOT NULL CHECK (kind IN ('approve', 'reject', 'comment', 'directive')), body text NOT NULL, " +
          "created_by text NOT NULL, created_at timestamptz NOT NULL, delivered_at timestamptz, " +
          "delivered_via text NOT NULL DEFAULT '' CHECK (delivered_via IN ('', 'mcp_poll')), " +
          "delivery_batch text NOT NULL DEFAULT '', updated_seq bigint NOT NULL CHECK (updated_seq >= 0), " +
          "PRIMARY KEY (tenant_id, id)"
      ),
      ["CREATE INDEX ledger_feedback_session ON public.ledger_feedback (tenant_id, session_id, delivered_at)"],
      tenantTable(
        "ledger_github_sync",
        "session_id text NOT NULL, item_id text NOT NULL, synced_label text NOT NULL DEFAULT '', " +
          "comment_id text NOT NULL DEFAULT '', comment_hash text NOT NULL DEFAULT '', " +
          "last_error text NOT NULL DEFAULT '', synced_at timestamptz, attempted_at timestamptz, " +
          "PRIMARY KEY (tenant_id, session_id, item_id)"
      ),
      tenantTable(
        "ledger_github_sync_runs",
        "session_id text NOT NULL, attempted_at timestamptz, last_error text NOT NULL DEFAULT '', " +
          "lease_until timestamptz, PRIMARY KEY (tenant_id, session_id)"
      ),
      // config_key replaces the old column misnamed config_hash: it is the
      // plain `harness|model|repoAccess` string, not a hash.
      tenantTable(
        "ledger_observer",
        "session_id text NOT NULL, observer_session_id text NOT NULL DEFAULT '', " +
          "cursor_seq bigint CHECK (cursor_seq >= 0), window_end bigint CHECK (window_end >= 0), " +
          "pending boolean NOT NULL DEFAULT false, pass_day integer CHECK (pass_day >= 0), " +
          "passes_today integer NOT NULL DEFAULT 0 CHECK (passes_today >= 0), last_pass_at timestamptz, " +
          "config_key text NOT NULL DEFAULT '', last_error text NOT NULL DEFAULT '', " +
          "PRIMARY KEY (tenant_id, session_id)"
      ),
      tenantTable(
        "ledger_observer_settings",
        "profile_id text NOT NULL, enabled boolean NOT NULL, harness text NOT NULL, model text NOT NULL DEFAULT '', " +
          "repo_access text NOT NULL CHECK (repo_access IN ('none', 'diff', 'workspace')), " +
          "mid_run_minutes integer NOT NULL CHECK (mid_run_minutes IN (0, 15, 30, 60)), " +
          "max_passes_per_day integer NOT NULL CHECK (max_passes_per_day BETWEEN 1 AND 500), " +
          "updated_at timestamptz NOT NULL, PRIMARY KEY (tenant_id, profile_id)"
      )
    ]
  )
}

// ─── Claim functions (spec §5.3) ────────────────────────────────────────────
//
// Each is SECURITY DEFINER, owned by the NOLOGIN claimer role (not the table
// owner: FORCE ROW LEVEL SECURITY binds the owner too, so an owner-owned
// function would see nothing), with a fixed search_path and schema-qualified
// names, EXECUTE for the service role only, a bounded limit and lease, and a
// result of scope keys only. The lease (claimed_until) is set in the same
// statement that selects the rows, because the SKIP LOCKED row lock alone is
// released when the claim's transaction commits.
func claimOutboxFn(): String {
  return "CREATE FUNCTION public.claim_graph_ingest_outbox(p_limit integer, p_lease_seconds integer) " +
    "RETURNS TABLE (tenant_id text, id text, user_id text) LANGUAGE sql SECURITY DEFINER " +
    "SET search_path = pg_catalog, pg_temp AS $fn$ " +
    "UPDATE public.graph_ingest_outbox AS o " +
    "SET claimed_until = pg_catalog.now() + pg_catalog.make_interval(secs => " +
    "LEAST(GREATEST(p_lease_seconds, 1), 3600)) " +
    "FROM (SELECT q.tenant_id, q.id FROM public.graph_ingest_outbox AS q " +
    "WHERE q.delivered_at IS NULL AND q.given_up_at IS NULL AND q.next_attempt_at <= pg_catalog.now() " +
    "AND (q.claimed_until IS NULL OR q.claimed_until < pg_catalog.now()) " +
    "ORDER BY q.next_attempt_at LIMIT LEAST(GREATEST(p_limit, 0), 100) FOR UPDATE SKIP LOCKED) AS d " +
    "WHERE o.tenant_id = d.tenant_id AND o.id = d.id " +
    "RETURNING o.tenant_id, o.id, o.user_id $fn$"
}

/// Deletes delivered outbox rows older than the retention window, in every
/// tenant, and returns how many. The window is at least one day, and the
/// claimer's delete policy admits delivered rows only, so a pending row can
/// never be removed through it.
func pruneOutboxFn(): String {
  return "CREATE FUNCTION public.prune_graph_ingest_outbox(p_retention_days integer) " +
    "RETURNS bigint LANGUAGE sql SECURITY DEFINER " +
    "SET search_path = pg_catalog, pg_temp AS $fn$ " +
    "WITH d AS (DELETE FROM public.graph_ingest_outbox AS o " +
    "WHERE o.delivered_at IS NOT NULL AND o.delivered_at < pg_catalog.now() - " +
    "pg_catalog.make_interval(days => GREATEST(p_retention_days, 1)) RETURNING 1) " +
    "SELECT pg_catalog.count(*) FROM d $fn$"
}

/// Takes over RUNNING sessions whose heartbeat is older than `p_stale_seconds`
/// (at least 30) or missing, in every tenant: the run is handed to
/// `p_sweeper` and its heartbeat renewed, so an overlapping sweep neither sees
/// it as stale nor takes it. Returns the scope keys plus the instance that
/// stopped heartbeating (an operator-side name, for the sweep's log).
func claimStrandedRunsFn(): String {
  return "CREATE FUNCTION public.claim_stranded_runs(p_limit integer, p_stale_seconds integer, p_sweeper text) " +
    "RETURNS TABLE (tenant_id text, id text, user_id text, previous_instance text) LANGUAGE sql SECURITY DEFINER " +
    "SET search_path = pg_catalog, pg_temp AS $fn$ " +
    "UPDATE public.sessions AS s " +
    "SET run_instance = p_sweeper, run_heartbeat_at = pg_catalog.now() " +
    "FROM (SELECT q.tenant_id, q.id, q.run_instance AS prev FROM public.sessions AS q " +
    "WHERE q.status = 'RUNNING' AND (q.run_heartbeat_at IS NULL OR q.run_heartbeat_at < pg_catalog.now() - " +
    "pg_catalog.make_interval(secs => GREATEST(p_stale_seconds, 30))) " +
    "ORDER BY q.run_heartbeat_at NULLS FIRST LIMIT LEAST(GREATEST(p_limit, 0), 100) FOR UPDATE SKIP LOCKED) AS d " +
    "WHERE s.tenant_id = d.tenant_id AND s.id = d.id " +
    "RETURNING s.tenant_id, s.id, s.user_id, d.prev $fn$"
}

/// Leases WARM sessions idle for at least `p_warm_window_seconds` (at least
/// 60) that still hold a container, in every tenant.
func claimWarmSessionsFn(): String {
  return "CREATE FUNCTION public.claim_warm_sessions(p_limit integer, p_lease_seconds integer, " +
    "p_warm_window_seconds integer) " +
    "RETURNS TABLE (tenant_id text, id text, user_id text) LANGUAGE sql SECURITY DEFINER " +
    "SET search_path = pg_catalog, pg_temp AS $fn$ " +
    "UPDATE public.sessions AS s " +
    "SET reap_claimed_until = pg_catalog.now() + pg_catalog.make_interval(secs => " +
    "LEAST(GREATEST(p_lease_seconds, 1), 3600)) " +
    "FROM (SELECT q.tenant_id, q.id FROM public.sessions AS q " +
    "WHERE q.status = 'WARM' AND q.container_id <> '' AND q.last_message_at <= pg_catalog.now() - " +
    "pg_catalog.make_interval(secs => GREATEST(p_warm_window_seconds, 60)) " +
    "AND (q.reap_claimed_until IS NULL OR q.reap_claimed_until < pg_catalog.now()) " +
    "ORDER BY q.last_message_at LIMIT LEAST(GREATEST(p_limit, 0), 100) FOR UPDATE SKIP LOCKED) AS d " +
    "WHERE s.tenant_id = d.tenant_id AND s.id = d.id " +
    "RETURNING s.tenant_id, s.id, s.user_id $fn$"
}

/// Observed sessions with an observer pass waiting, in every tenant, the
/// longest-waiting first: the scope keys only. Read-only; the pass itself is
/// claimed per session by clearing its pending flag under the observed
/// session's scope, so overlapping sweeps run each pass once.
func listObserverPassesFn(): String {
  return "CREATE FUNCTION public.list_observer_passes(p_limit integer) " +
    "RETURNS TABLE (tenant_id text, session_id text, user_id text) LANGUAGE sql STABLE SECURITY DEFINER " +
    "SET search_path = pg_catalog, pg_temp AS $fn$ " +
    "SELECT o.tenant_id, o.session_id, s.user_id FROM public.ledger_observer AS o " +
    "JOIN public.sessions AS s ON s.tenant_id = o.tenant_id AND s.id = o.session_id " +
    "WHERE o.pending AND NOT s.is_archived " +
    "ORDER BY o.last_pass_at NULLS FIRST, o.tenant_id, o.session_id " +
    "LIMIT LEAST(GREATEST(p_limit, 0), 100) $fn$"
}

/// Sessions with GitHub-backed items to reconcile, in every tenant, least
/// recently attempted first: the scope keys only. An issue is owned by the
/// newest unarchived session in the same tenant that registered it (as
/// `ownedIssueItems`). Read-only; each session's pass takes its own sync
/// lease under its scope, so overlapping sweeps never sync a session twice.
func listSessionsToSyncFn(): String {
  return "CREATE FUNCTION public.list_sessions_to_sync(p_limit integer) " +
    "RETURNS TABLE (tenant_id text, session_id text, user_id text) LANGUAGE sql STABLE SECURITY DEFINER " +
    "SET search_path = pg_catalog, pg_temp AS $fn$ " +
    "SELECT i.tenant_id, i.session_id, s.user_id FROM public.ledger_items AS i " +
    "JOIN public.sessions AS s ON s.tenant_id = i.tenant_id AND s.id = i.session_id " +
    "LEFT JOIN public.ledger_github_sync AS g ON g.tenant_id = i.tenant_id AND g.session_id = i.session_id " +
    "AND g.item_id = i.item_id " +
    "LEFT JOIN public.ledger_github_sync_runs AS r ON r.tenant_id = i.tenant_id AND r.session_id = i.session_id " +
    "WHERE i.item_id LIKE 'gh:%' AND NOT s.is_archived AND NOT EXISTS (" +
    "SELECT 1 FROM public.ledger_items AS o JOIN public.sessions AS os ON os.tenant_id = o.tenant_id " +
    "AND os.id = o.session_id WHERE o.tenant_id = i.tenant_id AND o.item_id = i.item_id " +
    "AND o.session_id <> i.session_id AND NOT os.is_archived AND (o.created_at > i.created_at " +
    "OR (o.created_at = i.created_at AND o.session_id COLLATE \"C\" > i.session_id COLLATE \"C\"))) " +
    "AND (g.item_id IS NULL OR g.synced_at IS NULL OR g.synced_at < i.updated_at " +
    "OR i.state IN ('blocked', 'needs_human', 'pr_open')) " +
    "GROUP BY i.tenant_id, i.session_id, s.user_id " +
    "ORDER BY max(COALESCE(r.attempted_at, timestamptz 'epoch')), i.tenant_id, i.session_id " +
    "LIMIT LEAST(GREATEST(p_limit, 0), 100) $fn$"
}

/// What the two listing functions read: row visibility on each table they
/// join, and only the columns they use.
func listingGrants(): slice[String] {
  return [
    claimerReadPolicy("ledger_items"),
    claimerReadPolicy("ledger_github_sync"),
    claimerReadPolicy("ledger_github_sync_runs"),
    claimerReadPolicy("ledger_observer"),
    "GRANT SELECT (tenant_id, session_id, item_id, state, created_at, updated_at) ON public.ledger_items TO cloudagents_claimer",
    "GRANT SELECT (tenant_id, session_id, item_id, synced_at) ON public.ledger_github_sync TO cloudagents_claimer",
    "GRANT SELECT (tenant_id, session_id, attempted_at) ON public.ledger_github_sync_runs TO cloudagents_claimer",
    "GRANT SELECT (tenant_id, session_id, pending, last_pass_at) ON public.ledger_observer TO cloudagents_claimer"
  ]
}

func claimMembershipSyncFn(): String {
  return "CREATE FUNCTION public.claim_membership_sync(p_limit integer, p_lease_seconds integer) " +
    "RETURNS TABLE (user_id text) LANGUAGE sql SECURITY DEFINER " +
    "SET search_path = pg_catalog, pg_temp AS $fn$ " +
    "UPDATE public.user_sync_state AS s " +
    "SET claimed_until = pg_catalog.now() + pg_catalog.make_interval(secs => " +
    "LEAST(GREATEST(p_lease_seconds, 1), 3600)) " +
    "FROM (SELECT q.user_id FROM public.user_sync_state AS q " +
    "WHERE (q.github_synced_at IS NULL OR q.github_synced_at < pg_catalog.now() - interval '1 hour') " +
    "AND (q.claimed_until IS NULL OR q.claimed_until < pg_catalog.now()) " +
    "AND EXISTS (SELECT 1 FROM public.memberships AS m WHERE m.user_id = q.user_id AND m.source = 'github') " +
    "ORDER BY q.github_synced_at NULLS FIRST LIMIT LEAST(GREATEST(p_limit, 0), 100) " +
    "FOR UPDATE OF q SKIP LOCKED) AS d " +
    "WHERE s.user_id = d.user_id " +
    "RETURNING s.user_id $fn$"
}

/// Scheduled jobs (§5.3a) are claimed by advancing their schedule rather than
/// leasing them, since a run can take up to 30 minutes: in one statement the
/// claim stamps `last_run_at` with the firing time and moves `next_run_at` to
/// the first slot on the job's cadence after it (a one-shot job becomes
/// `completed` with no next run), so no other caller can fire the same slot
/// and an interrupted run is never re-fired. It returns the scope keys plus
/// the slot and `last_run_at` it replaced, which a skipped run needs to
/// release the claim. The firing time is truncated to milliseconds, the
/// precision every store timestamp round-trips at, so a release can match it.
/// The due test and the advance use the same truncated now(): a
/// sub-millisecond next_run_at could otherwise be due by the raw clock yet
/// not passed by the truncated one, leaving the slot in place (#1186). The
/// multiplier is also floored at 0, so a claim always moves the schedule on.
func claimScheduledJobsFn(): String {
  return "CREATE FUNCTION public.claim_scheduled_jobs(p_limit integer) " +
    "RETURNS TABLE (tenant_id text, id text, user_id text, due_at timestamptz, previous_last_run_at timestamptz) " +
    "LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $fn$ " +
    "UPDATE public.scheduled_jobs AS j SET last_run_at = pg_catalog.date_trunc('milliseconds', pg_catalog.now()), " +
    "next_run_at = CASE WHEN j.interval_seconds IS NULL THEN NULL ELSE d.next_run_at + " +
    "pg_catalog.make_interval(secs => j.interval_seconds * (GREATEST(pg_catalog.floor(pg_catalog.date_part('epoch', " +
    "pg_catalog.date_trunc('milliseconds', pg_catalog.now()) - d.next_run_at) / j.interval_seconds), 0) + 1)) END, " +
    "status = CASE WHEN j.interval_seconds IS NULL THEN 'completed' ELSE j.status END " +
    "FROM (SELECT q.tenant_id, q.id, q.next_run_at, q.last_run_at FROM public.scheduled_jobs AS q " +
    "WHERE q.status = 'active' AND q.next_run_at <= pg_catalog.date_trunc('milliseconds', pg_catalog.now()) " +
    "ORDER BY q.next_run_at LIMIT LEAST(GREATEST(p_limit, 0), 100) FOR UPDATE SKIP LOCKED) AS d " +
    "WHERE j.tenant_id = d.tenant_id AND j.id = d.id " +
    "RETURNING j.tenant_id, j.id, j.user_id, d.next_run_at, d.last_run_at $fn$"
}

func claimFunctions(): slice[String] {
  return [
    listObserverPassesFn(),
    listSessionsToSyncFn(),
    claimOutboxFn(),
    pruneOutboxFn(),
    claimMembershipSyncFn(),
    claimScheduledJobsFn(),
    claimStrandedRunsFn(),
    claimWarmSessionsFn(),
    // Privileges first, while cloudagents_owner still owns the functions: a
    // GRANT/REVOKE by a non-owner is silently a no-op (with only a warning),
    // which would leave EXECUTE with PUBLIC. ALTER ... OWNER TO then carries
    // the ACL across to the new owner.
    "REVOKE ALL ON FUNCTION public.claim_graph_ingest_outbox(integer, integer) FROM PUBLIC",
    "REVOKE ALL ON FUNCTION public.prune_graph_ingest_outbox(integer) FROM PUBLIC",
    "REVOKE ALL ON FUNCTION public.claim_membership_sync(integer, integer) FROM PUBLIC",
    "REVOKE ALL ON FUNCTION public.claim_scheduled_jobs(integer) FROM PUBLIC",
    "REVOKE ALL ON FUNCTION public.claim_stranded_runs(integer, integer, text) FROM PUBLIC",
    "REVOKE ALL ON FUNCTION public.claim_warm_sessions(integer, integer, integer) FROM PUBLIC",
    "REVOKE ALL ON FUNCTION public.list_observer_passes(integer) FROM PUBLIC",
    "REVOKE ALL ON FUNCTION public.list_sessions_to_sync(integer) FROM PUBLIC",
    "GRANT EXECUTE ON FUNCTION public.claim_graph_ingest_outbox(integer, integer) TO cloudagents_app",
    "GRANT EXECUTE ON FUNCTION public.prune_graph_ingest_outbox(integer) TO cloudagents_app",
    "GRANT EXECUTE ON FUNCTION public.claim_membership_sync(integer, integer) TO cloudagents_app",
    "GRANT EXECUTE ON FUNCTION public.claim_scheduled_jobs(integer) TO cloudagents_app",
    "GRANT EXECUTE ON FUNCTION public.claim_stranded_runs(integer, integer, text) TO cloudagents_app",
    "GRANT EXECUTE ON FUNCTION public.claim_warm_sessions(integer, integer, integer) TO cloudagents_app",
    "GRANT EXECUTE ON FUNCTION public.list_observer_passes(integer) TO cloudagents_app",
    "GRANT EXECUTE ON FUNCTION public.list_sessions_to_sync(integer) TO cloudagents_app",
    // ALTER ... OWNER TO needs the new owner to hold CREATE on the schema;
    // grant it only for the ownership change.
    "GRANT CREATE ON SCHEMA public TO cloudagents_claimer",
    "ALTER FUNCTION public.claim_graph_ingest_outbox(integer, integer) OWNER TO cloudagents_claimer",
    "ALTER FUNCTION public.prune_graph_ingest_outbox(integer) OWNER TO cloudagents_claimer",
    "ALTER FUNCTION public.claim_membership_sync(integer, integer) OWNER TO cloudagents_claimer",
    "ALTER FUNCTION public.claim_scheduled_jobs(integer) OWNER TO cloudagents_claimer",
    "ALTER FUNCTION public.claim_stranded_runs(integer, integer, text) OWNER TO cloudagents_claimer",
    "ALTER FUNCTION public.claim_warm_sessions(integer, integer, integer) OWNER TO cloudagents_claimer",
    "ALTER FUNCTION public.list_observer_passes(integer) OWNER TO cloudagents_claimer",
    "ALTER FUNCTION public.list_sessions_to_sync(integer) OWNER TO cloudagents_claimer",
    "REVOKE CREATE ON SCHEMA public FROM cloudagents_claimer"
  ]
}

/// Grants for a one-off SQLite-export role, which slice D was to use. The
/// export was dropped (spec §7) and `0002_cutover` revokes these; the baseline
/// is frozen, so they stay here.
func migratorGrants(): slice[String] {
  return ["GRANT SELECT, INSERT ON ALL TABLES IN SCHEMA public TO cloudagents_migrator"]
}

func baselineStatements(): slice[String] {
  return concat(
    [
      globalTables(),
      userTables(),
      sessionTables(),
      requestTables(),
      libraryTables(),
      outboxTables(),
      ledgerTables(),
      listingGrants(),
      claimFunctions(),
      migratorGrants()
    ]
  )
}

/// `0002_cutover` (spec §9 slice E):
/// - the ledger's repository-policy cache may record "unavailable", a
///   transient GitHub failure the service retries (src/ledger/service.l), as
///   the earlier SQLite store did;
/// - the unused export role loses its table grants (the export was dropped,
///   spec §7). Dropping the role itself needs a superuser; provision.sql no
///   longer gives it BYPASSRLS, and the self-check still refuses to serve
///   while it can log in.
func cutoverStatements(): slice[String] {
  return [
    // The baseline declared this check inline, so its name was generated.
    // Drop whichever check constrains policy_status, by definition rather
    // than by that name.
    "DO $do$ DECLARE c text; BEGIN " + "FOR c IN SELECT conname FROM pg_catalog.pg_constraint " +
      "WHERE conrelid = 'public.ledger_sessions'::regclass AND contype = 'c' " +
      "AND pg_catalog.pg_get_constraintdef(oid) LIKE '%policy_status%' LOOP " +
      "EXECUTE pg_catalog.format('ALTER TABLE public.ledger_sessions DROP CONSTRAINT %I', c); " +
      "END LOOP; END $do$",
    "ALTER TABLE public.ledger_sessions ADD CONSTRAINT ledger_sessions_policy_status_check " +
      "CHECK (policy_status IN ('', 'absent', 'loaded', 'invalid', 'unavailable'))",
    "REVOKE ALL ON ALL TABLES IN SCHEMA public FROM cloudagents_migrator"
  ]
}

/// `0003_profile_setup_script`: a profile's setup script, run as the harness
/// user before the harness once per distinct content (docker/user-tools.sh,
/// docs/tool-installs.md). Empty means none.
func profileSetupScriptStatements(): slice[String] {
  return [
    "ALTER TABLE public.profiles ADD COLUMN setup_script text NOT NULL DEFAULT ''"
  ]
}

/// `0004_profile_delegate_allow`: which harnesses and models a session's
/// agent may hand work to through delegate-task (CLOUD_AGENTS_DELEGATE_ALLOW,
/// docs/delegation.md). Empty means no limit.
func profileDelegateAllowStatements(): slice[String] {
  return [
    "ALTER TABLE public.profiles ADD COLUMN delegate_allow text NOT NULL DEFAULT ''"
  ]
}

/// Importing findings about Claude Code cloud sessions cloud-agents did not
/// run (docs/claude-session-import.md §9): the imported marker on sessions,
/// the per-session import cursor, and import tokens. `import_tokens` is
/// global, like `invitations`: a token is resolved before any tenant is set,
/// and `CloudAgents.PgStore.Imports` authorises each call itself.
func claudeSessionImportStatements(): slice[String] {
  return concat(
    [
      [
        "ALTER TABLE public.sessions ADD COLUMN imported_from text NOT NULL DEFAULT '' " +
          "CHECK (imported_from IN ('', 'claude-cloud'))"
      ],
      tenantTable(
        "claude_session_imports",
        "ccr_session_id text NOT NULL, session_id text NOT NULL DEFAULT '', " +
          "through_event_id text NOT NULL DEFAULT '', through_ordinal bigint NOT NULL DEFAULT -1, " +
          "last_event_at text NOT NULL DEFAULT '', last_counts text NOT NULL DEFAULT '', " +
          "restart_until_ordinal bigint NOT NULL DEFAULT -1, last_restart_at timestamptz, deleted_at timestamptz, " +
          "imported_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now(), " +
          "PRIMARY KEY (tenant_id, ccr_session_id)"
      ),
      ["CREATE INDEX claude_session_imports_session ON public.claude_session_imports (tenant_id, session_id)"],
      [
        "CREATE TABLE public.import_tokens (" + "id text PRIMARY KEY, " +
          "tenant_id text NOT NULL REFERENCES public.tenants (id), " +
          "user_id text NOT NULL REFERENCES public.users (id), " +
          "token_hash text NOT NULL UNIQUE, " +
          "label text NOT NULL, " +
          "created_at timestamptz NOT NULL DEFAULT now(), " +
          "last_used_at timestamptz, " +
          "revoked_at timestamptz, " +
          "window_start timestamptz, " +
          "window_count integer NOT NULL DEFAULT 0)",
        "CREATE INDEX import_tokens_tenant_user ON public.import_tokens (tenant_id, user_id)",
        "GRANT SELECT, INSERT, UPDATE, DELETE ON public.import_tokens TO cloudagents_app",
        // GitHub sync never touches an imported session (§7.4). The function
        // is owned by the claimer, so it is replaced as the claimer; the
        // baseline's own text stays frozen, so the new body is derived from it.
        "GRANT SELECT (imported_from) ON public.sessions TO cloudagents_claimer",
        "GRANT CREATE ON SCHEMA public TO cloudagents_claimer",
        "SET ROLE cloudagents_claimer",
        listSessionsToSyncFn().replace("CREATE FUNCTION", "CREATE OR REPLACE FUNCTION").replace(
          "AND NOT s.is_archived AND NOT EXISTS",
          "AND NOT s.is_archived AND s.imported_from = '' AND NOT EXISTS"
        ),
        "RESET ROLE",
        "REVOKE CREATE ON SCHEMA public FROM cloudagents_claimer"
      ]
    ]
  )
}

/// 0006: a per-tenant bearer for the platform graph service's `POST
/// /api/ingest` (docs/capture-ingest-outbox.md §5.1). One row per tenant; the
/// value is encrypted at rest and never read back by an endpoint.
func graphIngestTokenStatements(): slice[String] {
  return tenantTable(
    "tenant_graph_ingest_tokens",
    "value_encrypted text NOT NULL, updated_by text NOT NULL, updated_at timestamptz NOT NULL DEFAULT now(), " +
      "PRIMARY KEY (tenant_id)"
  )
}

/// 0030: a per-tenant ingress-proxy key (docs/ingress-registry.md). One row per tenant; the bearer is
/// encrypted at rest and never read back by an endpoint, only decrypted to start a run.
func tenantIngressKeyStatements(): slice[String] {
  return tenantTable(
    "tenant_ingress_keys",
    "value_encrypted text NOT NULL, updated_by text NOT NULL, updated_at timestamptz NOT NULL DEFAULT now(), " +
      "PRIMARY KEY (tenant_id)"
  )
}

/// 0031: a per-tenant platform `mint` key (docs/runner-credentials.md "Platform-minted tokens"). One row per
/// tenant; the bearer is encrypted at rest and never read back by an endpoint, only decrypted to ask the
/// platform for a run's repository token.
func tenantPlatformMintKeyStatements(): slice[String] {
  return tenantTable(
    "tenant_platform_mint_keys",
    "value_encrypted text NOT NULL, updated_by text NOT NULL, updated_at timestamptz NOT NULL DEFAULT now(), " +
      "PRIMARY KEY (tenant_id)"
  )
}

/// 0016: a per-tenant GitHub App (docs/tenant-github-apps.md). One row per tenant; the
/// private key is encrypted at rest and never read back by an endpoint.
func tenantGithubAppStatements(): slice[String] {
  return tenantTable(
    "tenant_github_apps",
    "app_id text NOT NULL, key_encrypted text NOT NULL, require_tokens boolean NOT NULL DEFAULT false, " +
      "updated_by text NOT NULL, updated_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY (tenant_id)"
  )
}

/// 0007: the security audit trail (docs/security-events.md). A GLOBAL table, like
/// `invitations` and `import_tokens`: a failed authentication has no tenant, and
/// the operator reads across tenants, so row-level security keyed on one tenant
/// cannot express the reads; `CloudAgents.PgStore.SecurityEvents` authorises every
/// read itself (an organisation sees only its own rows, chosen from the caller's
/// validated scope). `tenant_id` is NULL for an event with no tenant.
///
/// Append-only by PRIVILEGE, not convention: the service role gets INSERT and
/// SELECT and nothing else, so it cannot UPDATE, DELETE or TRUNCATE a row, and
/// the startup self-check refuses to serve if that ever stops being true. The
/// owner role (which migrates and would archive or prune) is the only role that
/// can change history. `id` is an identity column, so INSERT needs no separate
/// sequence grant.
func securityEventStatements(): slice[String] {
  return [
    "CREATE TABLE public.security_events (" + "id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, " +
      "occurred_at timestamptz NOT NULL DEFAULT now(), " +
      "tenant_id text, " +
      "actor text NOT NULL CHECK (actor <> ''), " +
      "action text NOT NULL CHECK (action <> ''), " +
      "target text NOT NULL DEFAULT '', " +
      "outcome text NOT NULL CHECK (outcome IN ('success', 'failure')), " +
      "reason text NOT NULL DEFAULT '', " +
      "mechanism text NOT NULL DEFAULT '', " +
      "source_xff_unverified text NOT NULL DEFAULT '', " +
      "user_agent text NOT NULL DEFAULT '')",
    "CREATE INDEX security_events_tenant ON public.security_events (tenant_id, id DESC)",
    "CREATE INDEX security_events_action ON public.security_events (action, id DESC)",
    "CREATE INDEX security_events_actor_source ON public.security_events (actor, source_xff_unverified, occurred_at)",
    "CREATE INDEX security_events_failures ON public.security_events (occurred_at) WHERE outcome = 'failure'",
    "CREATE INDEX security_events_successes ON public.security_events (occurred_at) WHERE outcome <> 'failure'",
    "REVOKE ALL ON public.security_events FROM PUBLIC",
    "GRANT SELECT, INSERT ON public.security_events TO cloudagents_app"
  ]
}

/// 0008: the kill switch (docs/kill-switch.md). `freezes` is the CURRENT state, one
/// row per scope (`global`, `tenant`, `user`); `freeze_history` is its append-only
/// trail. Both are GLOBAL tables like `security_events`: a global freeze has no
/// tenant, and the operator reads across tenants, so `CloudAgents.PgStore.Freezes`
/// authorises each read itself. The service role may INSERT and UPDATE `freezes`
/// (a row is never deleted: an unfreeze flips `active`) and may only INSERT and
/// SELECT `freeze_history`; the startup self-check refuses to serve if it can
/// change or remove a history row.
///
/// The history is written by a TRIGGER on `freezes`, not by application code, so a
/// direct UPDATE as the service role (which the grant allows) still leaves a row
/// naming who did it. `frozen_by_role` (`operator`, `owner`, `admin`) is who placed
/// the freeze; a freeze is lifted only by the same role or a higher one.
///
/// `sessions.cancel_requested` is the cancel marker a run's start path checks;
/// `sessions.run_seq` counts the session's runs (bumped by `tryBeginRun`) so a
/// cancel aimed at one run cannot cancel the next.
///
/// `list_container_sessions` finds the sessions a freeze must stop, in any tenant:
/// every RUNNING session (a container may not exist yet) and every WARM one
/// holding a container, scope keys, container ids and ages only, sessions not yet
/// handled by a freeze first so a repeated call makes progress. Like the claim
/// functions it is SECURITY DEFINER, owned by the claimer role, with a fixed
/// search_path, EXECUTE for the service role only and a bounded limit. It bypasses
/// row-level security by design (the same risk class as the claim functions): it
/// takes no caller-supplied tenant to trust, returns no content, and only the
/// service role can call it.
func killSwitchStatements(): slice[String] {
  return [
    "CREATE TABLE public.freezes (" + "scope_kind text NOT NULL CHECK (scope_kind IN ('global', 'tenant', 'user')), " +
      "tenant_id text NOT NULL DEFAULT '', " +
      "user_id text NOT NULL DEFAULT '', " +
      "active boolean NOT NULL, " +
      "reason text NOT NULL DEFAULT '', " +
      "frozen_by text NOT NULL DEFAULT '', " +
      "frozen_by_role text NOT NULL DEFAULT '' CHECK (frozen_by_role IN ('', 'operator', 'owner', 'admin')), " +
      "frozen_at timestamptz NOT NULL DEFAULT now(), " +
      "unfrozen_by text NOT NULL DEFAULT '', " +
      "unfrozen_at timestamptz, " +
      "PRIMARY KEY (scope_kind, tenant_id, user_id), " +
      "CHECK ((scope_kind = 'global' AND tenant_id = '' AND user_id = '') " +
      "OR (scope_kind = 'tenant' AND tenant_id <> '' AND user_id = '') " +
      "OR (scope_kind = 'user' AND user_id <> '')))",
    "CREATE INDEX freezes_active ON public.freezes (scope_kind) WHERE active",
    "REVOKE ALL ON public.freezes FROM PUBLIC",
    "GRANT SELECT, INSERT, UPDATE ON public.freezes TO cloudagents_app",
    "CREATE TABLE public.freeze_history (" + "id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, " +
      "occurred_at timestamptz NOT NULL DEFAULT now(), " +
      "scope_kind text NOT NULL, " +
      "tenant_id text NOT NULL DEFAULT '', " +
      "user_id text NOT NULL DEFAULT '', " +
      "action text NOT NULL CHECK (action IN ('freeze', 'unfreeze')), " +
      "actor text NOT NULL DEFAULT '', " +
      "by_role text NOT NULL DEFAULT '', " +
      "reason text NOT NULL DEFAULT '')",
    "CREATE INDEX freeze_history_scope ON public.freeze_history (scope_kind, tenant_id, user_id, id DESC)",
    "REVOKE ALL ON public.freeze_history FROM PUBLIC",
    "GRANT SELECT, INSERT ON public.freeze_history TO cloudagents_app",
    freezeHistoryTriggerFn(),
    "CREATE TRIGGER freezes_history AFTER INSERT OR UPDATE ON public.freezes FOR EACH ROW " +
      "EXECUTE FUNCTION public.freezes_write_history()",
    "ALTER TABLE public.sessions ADD COLUMN cancel_requested boolean NOT NULL DEFAULT false",
    "ALTER TABLE public.sessions ADD COLUMN run_seq integer NOT NULL DEFAULT 0",
    "GRANT CREATE ON SCHEMA public TO cloudagents_claimer",
    "GRANT SELECT (cancel_requested) ON public.sessions TO cloudagents_claimer",
    "SET ROLE cloudagents_claimer",
    listContainerSessionsFn(),
    "REVOKE ALL ON FUNCTION public.list_container_sessions(text, text, text, integer) FROM PUBLIC",
    "GRANT EXECUTE ON FUNCTION public.list_container_sessions(text, text, text, integer) TO cloudagents_app",
    "RESET ROLE",
    "REVOKE CREATE ON SCHEMA public FROM cloudagents_claimer"
  ]
}

/// The history trigger: a row for every freeze (a new active row, or an inactive
/// one turned active, or a stronger placer role) and every unfreeze. It runs as the
/// caller (the service role may INSERT into the history), so it adds no privilege.
func freezeHistoryTriggerFn(): String {
  return "CREATE FUNCTION public.freezes_write_history() RETURNS trigger LANGUAGE plpgsql " +
    "SET search_path = pg_catalog, public AS $fn$ BEGIN " +
    "IF TG_OP = 'INSERT' THEN " +
    "IF NEW.active THEN INSERT INTO public.freeze_history (scope_kind, tenant_id, user_id, action, actor, by_role, reason) " +
    "VALUES (NEW.scope_kind, NEW.tenant_id, NEW.user_id, 'freeze', NEW.frozen_by, NEW.frozen_by_role, NEW.reason); END IF; " +
    "ELSIF NEW.active AND (NOT OLD.active OR NEW.frozen_by_role IS DISTINCT FROM OLD.frozen_by_role) THEN " +
    "INSERT INTO public.freeze_history (scope_kind, tenant_id, user_id, action, actor, by_role, reason) " +
    "VALUES (NEW.scope_kind, NEW.tenant_id, NEW.user_id, 'freeze', NEW.frozen_by, NEW.frozen_by_role, NEW.reason); " +
    "ELSIF OLD.active AND NOT NEW.active THEN " +
    "INSERT INTO public.freeze_history (scope_kind, tenant_id, user_id, action, actor, by_role, reason) " +
    "VALUES (NEW.scope_kind, NEW.tenant_id, NEW.user_id, 'unfreeze', NEW.unfrozen_by, NEW.frozen_by_role, ''); " +
    "ELSIF (NEW.scope_kind, NEW.tenant_id, NEW.user_id) IS DISTINCT FROM (OLD.scope_kind, OLD.tenant_id, OLD.user_id) THEN " +
    "INSERT INTO public.freeze_history (scope_kind, tenant_id, user_id, action, actor, by_role, reason) " +
    "VALUES (NEW.scope_kind, NEW.tenant_id, NEW.user_id, CASE WHEN NEW.active THEN 'freeze' ELSE 'unfreeze' END, " +
    "NEW.frozen_by, NEW.frozen_by_role, 'scope changed'); " +
    "END IF; RETURN NEW; END $fn$"
}

func listContainerSessionsFn(): String {
  return "CREATE FUNCTION public.list_container_sessions(p_kind text, p_tenant text, p_user text, p_limit integer) " +
    "RETURNS TABLE (tenant_id text, id text, user_id text, container_id text, status text, cancel_requested boolean, " +
    "age_seconds integer) " +
    "LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $fn$ " +
    "SELECT s.tenant_id, s.id, s.user_id, s.container_id, s.status, s.cancel_requested, " +
    "LEAST(GREATEST(pg_catalog.date_part('epoch', pg_catalog.now() - s.last_message_at), 0), 2000000000)::integer " +
    "FROM public.sessions AS s " +
    "WHERE (s.status = 'RUNNING' OR (s.status = 'WARM' AND s.container_id <> '')) " +
    "AND (p_kind = 'global' " +
    "OR (p_kind = 'tenant' AND s.tenant_id = p_tenant) " +
    "OR (p_kind = 'user' AND s.user_id = p_user AND (p_tenant = '' OR s.tenant_id = p_tenant))) " +
    "ORDER BY s.cancel_requested, s.tenant_id, s.id LIMIT LEAST(GREATEST(p_limit, 0), 5001) $fn$"
}

/// 0009: browser sessions (docs/browser-sessions.md). A GLOBAL table (a session is
/// read before any tenant is known, like `import_tokens`), so
/// `CloudAgents.PgStore.WebSessions` authorises each read itself. Only the SHA-256
/// of the session id is stored, never the id; the session's own copy of the user's
/// GitHub token is stored encrypted with the credential vault's key and format. The
/// service role may read, insert, update and delete rows (the sweep deletes ended
/// ones); nothing here is a secret in the clear.
func webSessionStatements(): slice[String] {
  return [
    "CREATE TABLE public.web_sessions (" + "token_hash text PRIMARY KEY, " +
      "public_id text NOT NULL UNIQUE, " +
      "user_id text NOT NULL CHECK (user_id <> ''), " +
      "login text NOT NULL DEFAULT '', " +
      "github_token_encrypted text NOT NULL, " +
      "created_at timestamptz NOT NULL DEFAULT now(), " +
      "last_used_at timestamptz NOT NULL DEFAULT now(), " +
      "expires_at timestamptz NOT NULL, " +
      "github_validated_at timestamptz NOT NULL DEFAULT now(), " +
      "revoked_at timestamptz, " +
      "revoked_reason text NOT NULL DEFAULT '', " +
      "created_source text NOT NULL DEFAULT '', " +
      "created_user_agent text NOT NULL DEFAULT '')",
    "CREATE INDEX web_sessions_user ON public.web_sessions (user_id, created_at DESC)",
    "CREATE INDEX web_sessions_ended ON public.web_sessions (expires_at)",
    "REVOKE ALL ON public.web_sessions FROM PUBLIC",
    "GRANT SELECT, INSERT, UPDATE, DELETE ON public.web_sessions TO cloudagents_app"
  ]
}

/// Migration 0010: `run_credential_grants`, the append-only record of which credentials
/// each run received (docs/runner-credentials.md D5). A GLOBAL table like
/// `security_events`: written by the worker thread that creates a run's container,
/// read by `CloudAgents.PgStore.CredentialGrants`, which takes the tenant from the
/// request's scope and authorises each read itself. The service role may INSERT and
/// SELECT only (the startup self-check refuses to serve if it can change or remove a
/// row). Names only: no column can hold a credential value, a token, a key or a JWT.
func runCredentialGrantStatements(): slice[String] {
  return [
    "CREATE TABLE public.run_credential_grants (" + "id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, " +
      "occurred_at timestamptz NOT NULL DEFAULT now(), " +
      "session_id text NOT NULL CHECK (session_id <> ''), " +
      "run_seq integer NOT NULL, " +
      "tenant_id text NOT NULL CHECK (tenant_id <> ''), " +
      "user_id text NOT NULL CHECK (user_id <> ''), " +
      "harness text NOT NULL DEFAULT '', " +
      "mode text NOT NULL CHECK (mode IN ('default', 'profile', 'all', 'legacy')), " +
      "credential_names text NOT NULL DEFAULT '[]', " +
      "repo_source text NOT NULL CHECK (repo_source IN ('app_token', 'vault', 'none')), " +
      "app_repos text NOT NULL DEFAULT '[]', " +
      "app_permissions text NOT NULL DEFAULT '', " +
      "app_token_expires_at text NOT NULL DEFAULT '', " +
      "installation_id text NOT NULL DEFAULT '', " +
      "grant_digest text NOT NULL CHECK (length(grant_digest) = 64))",
    "CREATE INDEX run_credential_grants_session ON public.run_credential_grants (tenant_id, session_id, id)",
    "REVOKE ALL ON public.run_credential_grants FROM PUBLIC",
    "GRANT SELECT, INSERT ON public.run_credential_grants TO cloudagents_app"
  ]
}

/// Migration 0011: a grant row can also record a credential delivered through
/// `request_secret` (source `request_secret`), and says why a configured App did not give
/// the run its token (`app_fallback`). Privileges are unchanged: INSERT and SELECT only.
func runCredentialGrantFallbackStatements(): slice[String] {
  return [
    "ALTER TABLE public.run_credential_grants DROP CONSTRAINT run_credential_grants_repo_source_check",
    "ALTER TABLE public.run_credential_grants ADD CONSTRAINT run_credential_grants_repo_source_check " +
      "CHECK (repo_source IN ('app_token', 'vault', 'none', 'request_secret'))",
    "ALTER TABLE public.run_credential_grants ADD COLUMN app_fallback text NOT NULL DEFAULT '' " +
      "CHECK (app_fallback IN ('', 'not_configured', 'no_installation', 'repos_not_covered'))"
  ]
}

/// Migration 0018: a grant row can record a renewed GitHub App token (source `app_token_renewal`,
/// docs/runner-credentials.md "Renewal"): one append-only row per token served to a run.
/// Privileges are unchanged: INSERT and SELECT only.
func runCredentialRenewalStatements(): slice[String] {
  return [
    "ALTER TABLE public.run_credential_grants DROP CONSTRAINT run_credential_grants_repo_source_check",
    "ALTER TABLE public.run_credential_grants ADD CONSTRAINT run_credential_grants_repo_source_check " +
      "CHECK (repo_source IN ('app_token', 'vault', 'none', 'request_secret', 'app_token_renewal'))"
  ]
}

/// Migration 0019: one short lease per session that serialises GitHub token renewals
/// (`CloudAgents.RunnerBroker.renewRunTokenWith`, docs/runner-credentials.md "Renewal"). The
/// holder reads the run's grant rows, decides, mints and records the renewal while it holds the
/// lease, so two simultaneous callbacks cannot both pass the per-run cap or the one-token-per-window
/// rule. `lease_until` is judged on the database clock, so a crashed holder's lease simply expires.
/// A tenant table (forced RLS), taken and released through the tenant scope.
func runRenewalLeaseStatements(): slice[String] {
  return tenantTable(
    "run_renewal_leases",
    "session_id text NOT NULL, lease_token text NOT NULL CHECK (lease_token <> ''), lease_until timestamptz NOT NULL, " +
      "PRIMARY KEY (tenant_id, session_id)"
  )
}

/// Migration 0020: a tenant's GitHub App can forbid the platform App as a fallthrough
/// (docs/tenant-github-apps.md "Strict isolation"). Off for every App that exists now.
func tenantGithubAppIsolationStatements(): slice[String] {
  return ["ALTER TABLE public.tenant_github_apps ADD COLUMN strict_isolation boolean NOT NULL DEFAULT false"]
}

/// Migration 0021: hand-off service tokens (docs/handoff-token.md), the `rf_` credential a separate
/// product holds to start and read sessions in one organisation. A GLOBAL table, like `import_tokens`:
/// a token is resolved before any tenant is known (the token is what names the tenant), so row-level
/// security keyed on a tenant cannot express the lookup, and `CloudAgents.PgStore.HandoffTokens`
/// authorises every call itself (the organisation routes check the caller's role first). Only the
/// SHA-256 of a token is stored, never the token. `expires_at` is NOT NULL and judged on the database
/// clock. The service role may read, insert and update rows and never delete one, so a revoked or
/// expired token stays visible in the list.
func handoffTokenStatements(): slice[String] {
  return [
    "CREATE TABLE public.handoff_tokens (" + "id text PRIMARY KEY, " +
      "tenant_id text NOT NULL REFERENCES public.tenants (id), " +
      "created_by text NOT NULL CHECK (created_by <> ''), " +
      "token_hash text NOT NULL UNIQUE, " +
      "label text NOT NULL CHECK (label <> ''), " +
      "created_at timestamptz NOT NULL DEFAULT now(), " +
      "last_used_at timestamptz, " +
      "revoked_at timestamptz, " +
      "expires_at timestamptz NOT NULL)",
    "CREATE INDEX handoff_tokens_tenant ON public.handoff_tokens (tenant_id, created_at DESC)",
    "REVOKE ALL ON public.handoff_tokens FROM PUBLIC",
    "GRANT SELECT, INSERT, UPDATE ON public.handoff_tokens TO cloudagents_app"
  ]
}

/// Migration 0022: a grant row can record the token cloud-agents mints to push a hand-off session's
/// branch and open its draft pull request at the end of a run (source `handoff_push`,
/// docs/runner-credentials.md "Hand-off runs"): one append-only row per push token, written before the
/// token is used. Privileges are unchanged: INSERT and SELECT only.
func handoffPushGrantStatements(): slice[String] {
  return [
    "ALTER TABLE public.run_credential_grants DROP CONSTRAINT run_credential_grants_repo_source_check",
    "ALTER TABLE public.run_credential_grants ADD CONSTRAINT run_credential_grants_repo_source_check " +
      "CHECK (repo_source IN ('app_token', 'vault', 'none', 'request_secret', 'app_token_renewal', 'handoff_push'))"
  ]
}

/// Migration 0032: a grant row can record a token the platform minted (source `platform_token`) and a
/// run that fell back to the vault token because the platform could not be reached
/// (`app_fallback = 'platform_unavailable'`). Privileges are unchanged: INSERT and SELECT only.
func platformTokenGrantStatements(): slice[String] {
  return [
    "ALTER TABLE public.run_credential_grants DROP CONSTRAINT run_credential_grants_repo_source_check",
    "ALTER TABLE public.run_credential_grants ADD CONSTRAINT run_credential_grants_repo_source_check " +
      "CHECK (repo_source IN ('app_token', 'vault', 'none', 'request_secret', 'app_token_renewal', 'handoff_push', 'platform_token'))",
    "ALTER TABLE public.run_credential_grants DROP CONSTRAINT run_credential_grants_app_fallback_check",
    "ALTER TABLE public.run_credential_grants ADD CONSTRAINT run_credential_grants_app_fallback_check " +
      "CHECK (app_fallback IN ('', 'not_configured', 'no_installation', 'repos_not_covered', 'platform_unavailable'))"
  ]
}

/// Migration 0035 (testamur#375): how each run was STARTED (network policy and oversight mode), for the
/// `run` object of its provenance ingest. Its own table rather than columns on `run_credential_grants`,
/// which gets further rows during a run (renewals, `request_secret`). Global and append-only like it.
func runPostureStatements(): slice[String] {
  return [
    "CREATE TABLE public.run_postures (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, " +
      "occurred_at timestamptz NOT NULL DEFAULT now(), " +
      "session_id text NOT NULL CHECK (session_id <> ''), " +
      "run_seq integer NOT NULL, " +
      "tenant_id text NOT NULL CHECK (tenant_id <> ''), " +
      "network_policy text NOT NULL CHECK (network_policy IN ('none', 'restricted', 'full')), " +
      "oversight_mode text NOT NULL CHECK (oversight_mode IN ('prompted', 'bypassed', 'unknown')), " +
      "started_at timestamptz NOT NULL)",
    "CREATE INDEX run_postures_session ON public.run_postures (tenant_id, session_id, run_seq)",
    "REVOKE ALL ON public.run_postures FROM PUBLIC",
    "GRANT SELECT, INSERT ON public.run_postures TO cloudagents_app"
  ]
}

/// Migration 0034 (0033 is testamur#373's): ledger entries written by the behaviour rules
/// (docs/sequence-detection.md). `detect_key` is "" for every other entry and unique per session
/// otherwise, so one (run, rule, target) is one entry however often it is hit.
func ledgerDetectedStatements(): slice[String] {
  return [
    "ALTER TABLE public.ledger_entries DROP CONSTRAINT ledger_entries_source_check",
    "ALTER TABLE public.ledger_entries ADD CONSTRAINT ledger_entries_source_check " +
      "CHECK (source IN ('declared', 'observed', 'system', 'detected'))",
    "ALTER TABLE public.ledger_entries ADD COLUMN detect_key text NOT NULL DEFAULT ''",
    "CREATE UNIQUE INDEX ledger_entries_detect_key ON public.ledger_entries (tenant_id, session_id, detect_key) " +
      "WHERE detect_key <> ''",
    // The rules a profile pre-authorises to cancel a run, comma separated; "" = never.
    "ALTER TABLE public.profiles ADD COLUMN detect_cancel_rules text NOT NULL DEFAULT ''"
  ]
}

/// Migration 0036: what each run connected to (docs/egress-policy.md "Collection").
/// `egress_contacts` holds one row per (run, host, port, decision) of counts from the proxy
/// log; `egress_batches` makes a redelivered collector batch a no-op per tenant; both are
/// tenant tables. `egress_collector` is one global row saying how far the log has been read.
/// The collector knows a run only by its session id, so `egress_session_scope` (owned by
/// the claimer, like the other cross-tenant lookups) gives the tenant and owner, nothing else.
func egressContactStatements(): slice[String] {
  return concat(
    [
      tenantTable(
        "egress_contacts",
        "session_id text NOT NULL, run_seq integer NOT NULL, host text NOT NULL, port integer NOT NULL, " +
          "decision text NOT NULL CHECK (decision IN ('allow', 'deny', 'invalid')), failed boolean NOT NULL, " +
          "attempts bigint NOT NULL, bytes bigint NOT NULL, first_at timestamptz NOT NULL, last_at timestamptz NOT NULL, " +
          "PRIMARY KEY (tenant_id, session_id, run_seq, host, port, decision, failed)"
      ),
      tenantTable(
        "egress_batches",
        "batch text NOT NULL, received_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY (tenant_id, batch)"
      ),
      [
        "CREATE TABLE public.egress_collector (id integer PRIMARY KEY CHECK (id = 1), " +
          "read_through timestamptz, gap_at timestamptz, seen_at timestamptz NOT NULL DEFAULT now())",
        "GRANT SELECT, INSERT, UPDATE ON public.egress_collector TO cloudagents_app",
        "CREATE FUNCTION public.egress_session_scope(p_session text) " +
          "RETURNS TABLE (tenant_id text, user_id text) LANGUAGE sql STABLE SECURITY DEFINER " +
          "SET search_path = pg_catalog, pg_temp AS $fn$ " +
          "SELECT s.tenant_id, s.user_id FROM public.sessions AS s WHERE s.id = p_session $fn$",
        // Privileges first, while cloudagents_owner still owns the function (see claimFunctions).
        "REVOKE ALL ON FUNCTION public.egress_session_scope(text) FROM PUBLIC",
        "GRANT EXECUTE ON FUNCTION public.egress_session_scope(text) TO cloudagents_app",
        "GRANT CREATE ON SCHEMA public TO cloudagents_claimer",
        "ALTER FUNCTION public.egress_session_scope(text) OWNER TO cloudagents_claimer",
        "REVOKE CREATE ON SCHEMA public FROM cloudagents_claimer"
      ]
    ]
  )
}

/// Migration 0037: the runs whose connections are reported to the platform (docs/egress-policy.md
/// "Reporting"). A row is written when a run starts, so every outcome is reported; `ended_at` is
/// set by `claim_egress_reports` once the session is no longer running that run. The claim (owned
/// by the claimer) returns runs whose report is due: ended and the log read past the end (or 15
/// minutes gone by), or reported already and more lines have arrived since.
func egressReportStatements(): slice[String] {
  return concat(
    [
      tenantTable(
        "egress_runs",
        "session_id text NOT NULL, run_seq integer NOT NULL, user_id text NOT NULL, harness text NOT NULL, " +
          "repo_url text NOT NULL, policy text NOT NULL CHECK (policy IN ('restricted', 'none', 'full')), " +
          "other_paths boolean NOT NULL, started_at timestamptz NOT NULL DEFAULT now(), ended_at timestamptz, " +
          "sent_at timestamptz, outbox_id text NOT NULL DEFAULT '', claimed_until timestamptz, " +
          // Bumped by every batch of lines for the run; a report records the one it read.
          "revision bigint NOT NULL DEFAULT 0, sent_revision bigint NOT NULL DEFAULT 0, " +
          "PRIMARY KEY (tenant_id, session_id, run_seq)"
      ),
      claimerPolicies("egress_runs"),
      [
        "GRANT SELECT ON public.egress_collector TO cloudagents_claimer",
        "GRANT SELECT (run_seq) ON public.sessions TO cloudagents_claimer",
        "GRANT SELECT (tenant_id, session_id, run_seq, user_id, ended_at, sent_at, claimed_until, revision, sent_revision), " +
          "UPDATE (ended_at, claimed_until) ON public.egress_runs TO cloudagents_claimer",
        "CREATE FUNCTION public.claim_egress_reports(p_limit integer, p_lease_seconds integer) " +
          "RETURNS TABLE (tenant_id text, session_id text, run_seq integer, user_id text) " +
          "LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $fn$ " +
          "UPDATE public.egress_runs AS r SET ended_at = now() WHERE r.ended_at IS NULL AND NOT EXISTS (" +
          "SELECT 1 FROM public.sessions AS s WHERE s.tenant_id = r.tenant_id AND s.id = r.session_id " +
          "AND s.status = 'RUNNING' AND s.run_seq <= r.run_seq); " +
          "UPDATE public.egress_runs AS r SET claimed_until = now() + make_interval(secs => p_lease_seconds) " +
          "FROM (SELECT q.tenant_id, q.session_id, q.run_seq FROM public.egress_runs AS q " +
          "WHERE q.ended_at IS NOT NULL AND (q.claimed_until IS NULL OR q.claimed_until < now()) AND (" +
          "(q.sent_at IS NULL AND (q.ended_at < now() - interval '15 minutes' OR EXISTS (" +
          "SELECT 1 FROM public.egress_collector AS c WHERE c.read_through > q.ended_at + interval '5 seconds'))) " +
          "OR (q.sent_at IS NOT NULL AND q.revision > q.sent_revision)) " +
          "ORDER BY q.ended_at LIMIT LEAST(GREATEST(p_limit, 0), 100) " +
          "FOR UPDATE SKIP LOCKED) AS d " +
          "WHERE r.tenant_id = d.tenant_id AND r.session_id = d.session_id AND r.run_seq = d.run_seq " +
          "RETURNING r.tenant_id, r.session_id, r.run_seq, r.user_id $fn$",
        "CREATE FUNCTION public.egress_run_scope(p_session text) " +
          "RETURNS TABLE (tenant_id text, user_id text) LANGUAGE sql STABLE SECURITY DEFINER " +
          "SET search_path = pg_catalog, pg_temp AS $fn$ " +
          "SELECT r.tenant_id, r.user_id FROM public.egress_runs AS r WHERE r.session_id = p_session LIMIT 1 $fn$",
        "REVOKE ALL ON FUNCTION public.egress_run_scope(text) FROM PUBLIC",
        "GRANT EXECUTE ON FUNCTION public.egress_run_scope(text) TO cloudagents_app",
        "REVOKE ALL ON FUNCTION public.claim_egress_reports(integer, integer) FROM PUBLIC",
        "GRANT EXECUTE ON FUNCTION public.claim_egress_reports(integer, integer) TO cloudagents_app",
        "GRANT CREATE ON SCHEMA public TO cloudagents_claimer",
        "ALTER FUNCTION public.claim_egress_reports(integer, integer) OWNER TO cloudagents_claimer",
        "ALTER FUNCTION public.egress_run_scope(text) OWNER TO cloudagents_claimer",
        "REVOKE CREATE ON SCHEMA public FROM cloudagents_claimer"
      ]
    ]
  )
}

/// Migration 0038: every proxy credential handed to a container, so it can be revoked when the
/// container's run ends (testamur#373, cloud-agents#1563). `egress_revocations` (called for the
/// log collector) revokes numbered runs that are over, marks the ones the collector says it wrote
/// to the proxy's list, and returns that list. `egress_stale_credential` answers, across tenants
/// because a home volume is shared by a user and harness, whether another credential could still
/// have been used during a run.
func egressCredentialStatements(): slice[String] {
  return concat(
    [
      tenantTable(
        "egress_credentials",
        "ref text NOT NULL CHECK (ref <> ''), user_id text NOT NULL, harness text NOT NULL, session_id text NOT NULL, " +
          "run_seq integer NOT NULL, issued_at timestamptz NOT NULL DEFAULT now(), expires_at timestamptz NOT NULL, " +
          "revoked_at timestamptz, confirmed_at timestamptz, PRIMARY KEY (tenant_id, ref)"
      ),
      claimerPolicies("egress_credentials"),
      [
        "CREATE INDEX egress_credentials_user ON public.egress_credentials (user_id, harness, expires_at)",
        "GRANT SELECT, UPDATE (revoked_at, confirmed_at) ON public.egress_credentials TO cloudagents_claimer",
        // `p_applied_through`: the `through` of the list the proxy is enforcing, "" when it has none,
        // which undoes every confirmation. `through` is a little in the past so that a revocation
        // still committing is not counted as listed. The list is never cut short: a credential that
        // dropped off it would work again.
        "CREATE FUNCTION public.egress_revocations(p_applied_through text) RETURNS TABLE (through text, refs text) " +
          "LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $fn$ " +
          "UPDATE public.egress_credentials AS c SET revoked_at = now() WHERE c.revoked_at IS NULL " +
          "AND c.run_seq >= 0 AND c.expires_at > now() AND NOT EXISTS (SELECT 1 FROM public.sessions AS s " +
          "WHERE s.tenant_id = c.tenant_id AND s.id = c.session_id AND s.status = 'RUNNING' AND s.run_seq <= c.run_seq); " +
          "UPDATE public.egress_credentials AS c SET confirmed_at = NULL WHERE p_applied_through = '' " +
          "AND c.confirmed_at IS NOT NULL AND c.expires_at > now(); " +
          "UPDATE public.egress_credentials AS c SET confirmed_at = now() WHERE c.confirmed_at IS NULL " +
          "AND c.revoked_at <= NULLIF(p_applied_through, '')::timestamptz; " +
          "SELECT to_char((now() - interval '5 seconds') AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"'), " +
          "COALESCE(string_agg(c.ref, ' '), '') FROM public.egress_credentials AS c " +
          "WHERE c.revoked_at IS NOT NULL AND c.expires_at > now() $fn$",
        // A push is not a numbered run: its credential ends with its container.
        "CREATE FUNCTION public.egress_revoke(p_ref text) RETURNS void " +
          "LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $fn$ " +
          "UPDATE public.egress_credentials AS c SET revoked_at = now() " +
          "WHERE c.ref = p_ref AND c.revoked_at IS NULL $fn$",
        "CREATE FUNCTION public.egress_stale_credential(p_user text, p_harness text, p_session text, " +
          "p_run_seq integer, p_from timestamptz, p_to timestamptz) RETURNS boolean " +
          "LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $fn$ " +
          "SELECT EXISTS (SELECT 1 FROM public.egress_credentials AS c WHERE c.user_id = p_user " +
          "AND c.harness = p_harness AND NOT (c.session_id = p_session AND c.run_seq = p_run_seq) " +
          "AND c.issued_at < p_to AND c.expires_at > p_from " +
          // Two seconds: the proxy may remember a verified credential for one.
          "AND (c.confirmed_at IS NULL OR c.confirmed_at + interval '2 seconds' > p_from)) $fn$",
        "REVOKE ALL ON FUNCTION public.egress_revocations(text) FROM PUBLIC",
        "REVOKE ALL ON FUNCTION public.egress_revoke(text) FROM PUBLIC",
        "REVOKE ALL ON FUNCTION public.egress_stale_credential(text, text, text, integer, timestamptz, timestamptz) FROM PUBLIC",
        "GRANT EXECUTE ON FUNCTION public.egress_revocations(text) TO cloudagents_app",
        "GRANT EXECUTE ON FUNCTION public.egress_revoke(text) TO cloudagents_app",
        "GRANT EXECUTE ON FUNCTION public.egress_stale_credential(text, text, text, integer, timestamptz, timestamptz) TO cloudagents_app",
        "GRANT CREATE ON SCHEMA public TO cloudagents_claimer",
        "ALTER FUNCTION public.egress_revocations(text) OWNER TO cloudagents_claimer",
        "ALTER FUNCTION public.egress_revoke(text) OWNER TO cloudagents_claimer",
        "ALTER FUNCTION public.egress_stale_credential(text, text, text, integer, timestamptz, timestamptz) OWNER TO cloudagents_claimer",
        "REVOKE CREATE ON SCHEMA public FROM cloudagents_claimer"
      ]
    ]
  )
}

/// Migration 0023: the durable outcome of the end-of-run push of a hand-off session's branch and its
/// draft pull request (docs/handoff-token.md "The hand-off summary"), so `GET
/// /api/sessions/{id}/handoff-summary` can say whether the branch was pushed and which pull request
/// was opened. One row per push step, written by `CloudAgents.HandoffPushFlow` when the step ends and
/// never changed: a tenant table (forced RLS) whose service role holds INSERT and SELECT only, like
/// the grants it sits beside (the startup self-check enforces that). `message` is bounded and holds
/// no credential. `status` allows only the outcomes the flow records (never `skipped`).
func handoffPushOutcomeStatements(): slice[String] {
  var stmts = tenantTable(
    "handoff_push_outcomes",
    "id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, " + "session_id text NOT NULL CHECK (session_id <> ''), " +
      "run_seq integer NOT NULL, " +
      "branch text NOT NULL, " +
      "status text NOT NULL CHECK (status IN ('refused', 'failed', 'nothing_to_push', 'pushed_no_pr', 'draft_opened', 'draft_exists')), " +
      "code text NOT NULL DEFAULT '' CHECK (length(code) <= 64), " +
      "message text NOT NULL DEFAULT '' CHECK (length(message) <= 300), " +
      "pr_number text NOT NULL DEFAULT '' CHECK (pr_number = '' OR pr_number ~ '^[0-9]{1,9}$'), " +
      "pr_url text NOT NULL DEFAULT '' CHECK (length(pr_url) <= 300), " +
      "sha text NOT NULL DEFAULT '' CHECK (length(sha) <= 64), " +
      "commits integer NOT NULL DEFAULT -1, " +
      "recorded_at timestamptz NOT NULL DEFAULT now()"
  )
  stmts = stmts.append("REVOKE UPDATE, DELETE, TRUNCATE ON public.handoff_push_outcomes FROM cloudagents_app")
  stmts = stmts.append("CREATE INDEX handoff_push_outcomes_session ON public.handoff_push_outcomes (tenant_id, session_id, id DESC)")
  return stmts
}

/// Migration 0024: the queue of end-of-run pushes of hand-off sessions (docs/runner-credentials.md
/// "The push is queued"). The end of a successful run writes ONE row for its run (`UNIQUE (tenant_id,
/// session_id, run_seq)`: one push per run, whatever calls the enqueue twice) and returns; the
/// operator-polled `POST /api/maintenance/drain-handoff-push` claims due rows, attempts the push, and
/// either records the final outcome in `handoff_push_outcomes` (0023) in the same transaction that
/// closes the row, or schedules a bounded retry.
///
/// A tenant table (forced RLS) like its sibling, but a STATE table, not append-only: the service role
/// holds SELECT and INSERT and UPDATE on the six state columns only (never the columns that say what
/// is pushed and for whom: session, run, owner, repository, branch, harness, profile), no DELETE and
/// no TRUNCATE, so a row is never lost and a compromised service role cannot redirect a queued push.
/// A trigger enforces the state machine the pure rules state (`CloudAgents.HandoffPushQueue.
/// transitionAllowed`): `pending` to `pushing` (a claim; attempts go up by exactly one, before the
/// token exists), `pending` to `pending` (only the due time moves), `pushing` back to `pending` (a
/// bounded retry), `pushing` to `done` or `given_up`, `pushing` to `pushing` (a lease taken over from a
/// lost worker, which then closes the row as interrupted); `done` and `given_up` are final. `claim_handoff_pushes` is the same kind of lease
/// as the graph-ingest outbox's: it selects and leases rows across tenants in one statement, returns
/// scope keys only, and the claimer role can change nothing but the lease columns.
func handoffPushQueueStatements(): slice[String] {
  var stmts = tenantTable(
    "handoff_push_queue",
    "id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, " + "session_id text NOT NULL CHECK (session_id <> ''), " +
      "run_seq integer NOT NULL CHECK (run_seq >= 0), " +
      "user_id text NOT NULL CHECK (user_id <> ''), " +
      "repo_url text NOT NULL CHECK (length(repo_url) <= 500), " +
      "branch text NOT NULL CHECK (length(branch) <= 200), " +
      "harness text NOT NULL CHECK (length(harness) <= 64), " +
      "profile_id text NOT NULL DEFAULT '' CHECK (length(profile_id) <= 200), " +
      "state text NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'pushing', 'done', 'given_up')), " +
      "attempts integer NOT NULL DEFAULT 0 CHECK (attempts >= 0 AND attempts <= 10), " +
      "next_attempt_at timestamptz NOT NULL DEFAULT now(), " +
      "claimed_until timestamptz, " +
      "last_code text NOT NULL DEFAULT '' CHECK (length(last_code) <= 64), " +
      "last_message text NOT NULL DEFAULT '' CHECK (length(last_message) <= 300), " +
      "created_at timestamptz NOT NULL DEFAULT now(), " +
      "updated_at timestamptz NOT NULL DEFAULT now(), " +
      "finished_at timestamptz, " +
      "UNIQUE (tenant_id, session_id, run_seq)"
  )
  stmts = stmts.append("REVOKE UPDATE, DELETE, TRUNCATE ON public.handoff_push_queue FROM cloudagents_app")
  stmts = stmts.append(
    "GRANT UPDATE (state, attempts, next_attempt_at, claimed_until, last_code, last_message, updated_at, finished_at) " +
      "ON public.handoff_push_queue TO cloudagents_app"
  )
  stmts = stmts.append(
    "CREATE INDEX handoff_push_queue_due ON public.handoff_push_queue (next_attempt_at) WHERE state IN ('pending', 'pushing')"
  )
  stmts = stmts.append("CREATE INDEX handoff_push_queue_session ON public.handoff_push_queue (tenant_id, session_id, run_seq DESC)")
  stmts = stmts.append(handoffPushQueueGuardFn())
  stmts = stmts.append(
    "CREATE TRIGGER handoff_push_queue_guard BEFORE UPDATE ON public.handoff_push_queue FOR EACH ROW " +
      "EXECUTE FUNCTION public.handoff_push_queue_guard()"
  )
  stmts = stmts.append("GRANT CREATE ON SCHEMA public TO cloudagents_claimer")
  stmts = stmts.append(
    "CREATE POLICY claimer_select ON public.handoff_push_queue FOR SELECT TO cloudagents_claimer USING (true)"
  )
  stmts = stmts.append(
    "CREATE POLICY claimer_update ON public.handoff_push_queue FOR UPDATE TO cloudagents_claimer USING (true)"
  )
  stmts = stmts.append(
    "GRANT SELECT (tenant_id, id, user_id, state, attempts, next_attempt_at, claimed_until), " +
      "UPDATE (state, attempts, claimed_until, updated_at) ON public.handoff_push_queue TO cloudagents_claimer"
  )
  stmts = stmts.append("SET ROLE cloudagents_claimer")
  stmts = stmts.append(claimHandoffPushesFn())
  stmts = stmts.append("REVOKE ALL ON FUNCTION public.claim_handoff_pushes(integer, integer) FROM PUBLIC")
  stmts = stmts.append("GRANT EXECUTE ON FUNCTION public.claim_handoff_pushes(integer, integer) TO cloudagents_app")
  stmts = stmts.append("RESET ROLE")
  stmts = stmts.append("REVOKE CREATE ON SCHEMA public FROM cloudagents_claimer")
  return stmts
}

/// The state machine of `handoff_push_queue`, enforced where it cannot be bypassed. A final row
/// (`done`, `given_up`) never changes; `attempts` moves by exactly one and only on the claim of a
/// `pending` row (so the attempt is counted before any token is minted, and a crash cannot give a
/// push more attempts); a retry goes back to `pending`, never to `done`.
func handoffPushQueueGuardFn(): String {
  return "CREATE FUNCTION public.handoff_push_queue_guard() RETURNS trigger LANGUAGE plpgsql " +
    "SET search_path = pg_catalog, public AS $fn$ BEGIN " +
    "IF OLD.state IN ('done', 'given_up') THEN " +
    "RAISE EXCEPTION 'handoff_push_queue: a final row does not change' USING ERRCODE = 'check_violation'; END IF; " +
    "IF NOT ((OLD.state = 'pending' AND NEW.state IN ('pending', 'pushing')) OR (OLD.state = 'pushing' AND " +
    "NEW.state IN ('pushing', 'pending', 'done', 'given_up'))) THEN " +
    "RAISE EXCEPTION 'handoff_push_queue: % to % is not a transition', OLD.state, NEW.state " +
    "USING ERRCODE = 'check_violation'; END IF; " +
    "IF NEW.attempts <> OLD.attempts + (CASE WHEN OLD.state = 'pending' AND NEW.state = 'pushing' THEN 1 ELSE 0 END) THEN " +
    "RAISE EXCEPTION 'handoff_push_queue: attempts move only when a pending row is claimed' " +
    "USING ERRCODE = 'check_violation'; END IF; " +
    "IF NEW.state IN ('done', 'given_up') AND NEW.finished_at IS NULL THEN NEW.finished_at := pg_catalog.now(); END IF; " +
    "RETURN NEW; END $fn$"
}

/// Leases due `pending` rows (and `pushing` rows whose lease ran out, which a lost worker left) in
/// every tenant: the first becomes `pushing` with `attempts` + 1, the second keeps its attempts and
/// is returned as `pushing` so the drain closes it as interrupted. The lease is set in the same
/// statement that selects the rows, because the SKIP LOCKED row lock alone is released when the
/// claim commits. Bounded limit and lease, scope keys only.
func claimHandoffPushesFn(): String {
  return "CREATE FUNCTION public.claim_handoff_pushes(p_limit integer, p_lease_seconds integer) " +
    "RETURNS TABLE (tenant_id text, id bigint, user_id text, prior_state text) LANGUAGE sql SECURITY DEFINER " +
    "SET search_path = pg_catalog, pg_temp AS $fn$ " +
    "UPDATE public.handoff_push_queue AS o " +
    "SET state = 'pushing', " +
    "attempts = o.attempts + (CASE WHEN d.prior = 'pending' THEN 1 ELSE 0 END), " +
    "claimed_until = pg_catalog.now() + pg_catalog.make_interval(secs => LEAST(GREATEST(p_lease_seconds, 1), 7200)), " +
    "updated_at = pg_catalog.now() " +
    "FROM (SELECT q.tenant_id, q.id, q.state AS prior FROM public.handoff_push_queue AS q " +
    "WHERE (q.state = 'pending' AND q.next_attempt_at <= pg_catalog.now()) " +
    "OR (q.state = 'pushing' AND q.claimed_until < pg_catalog.now()) " +
    "ORDER BY q.next_attempt_at LIMIT LEAST(GREATEST(p_limit, 0), 20) FOR UPDATE SKIP LOCKED) AS d " +
    "WHERE o.tenant_id = d.tenant_id AND o.id = d.id " +
    "RETURNING o.tenant_id, o.id, o.user_id, d.prior $fn$"
}

/// Migration 0012: whether a profile's sessions trust the cloned repository's own `.mcp.json`
/// (docs/runner-isolation.md). Off by default, for every existing profile too.
func profileRepoMcpTrustStatements(): slice[String] {
  return ["ALTER TABLE public.profiles ADD COLUMN trust_repo_mcp boolean NOT NULL DEFAULT false"]
}

/// Migration 0013: import tokens expire (docs/secret-rotation.md). `expires_at` is judged on the
/// database clock when the token is resolved. Tokens that exist now are given 90 days from this
/// migration, so nothing is immortal and nothing stops working on upgrade day (a new token gets the
/// configured default, 30 days); a revoked token's date is its creation time.
func importTokenExpiryStatements(): slice[String] {
  return [
    "ALTER TABLE public.import_tokens ADD COLUMN expires_at timestamptz",
    "UPDATE public.import_tokens SET expires_at = CASE WHEN revoked_at IS NULL THEN now() + interval '90 days' ELSE created_at END",
    "ALTER TABLE public.import_tokens ALTER COLUMN expires_at SET NOT NULL"
  ]
}

/// 0015: what redaction did to a captured event (docs/capture-redaction.md §3). The chained
/// columns are unchanged; these three describe the redaction that produced them. No hash of the
/// original line is kept (beside the redacted payload it would be a guessing oracle).
func captureRedactionStatements(): slice[String] {
  return [
    "ALTER TABLE public.session_events ADD COLUMN redacted boolean NOT NULL DEFAULT false, " +
      "ADD COLUMN redacted_kinds text NOT NULL DEFAULT '', ADD COLUMN redaction_version integer NOT NULL DEFAULT 0"
  ]
}

/// Migration 0014: spaces (docs/superpowers feature-space-mvp). A space groups sessions
/// around one plan and one contract; every table is tenant-owned (forced RLS) and, like the
/// rest of the tenant tables, carries no foreign keys: ids are matched in the store. The
/// CHECK constraints mirror the vocabularies in `CloudAgents.Spaces.Model`. A session is in
/// at most one space (`space_sessions` is keyed by session).
func spaceStatements(): slice[String] {
  return concat(
    [
      tenantTable(
        "spaces",
        "id text NOT NULL, name text NOT NULL, owner_user_id text NOT NULL, " +
          "source_ref text NOT NULL DEFAULT '', " +
          "status text NOT NULL CHECK (status IN ('planning', 'active', 'done', 'archived')), " +
          "created_at timestamptz NOT NULL, updated_at timestamptz NOT NULL, " +
          "PRIMARY KEY (tenant_id, id)"
      ),
      tenantTable(
        "space_members",
        "space_id text NOT NULL, user_id text NOT NULL, " +
          "role text NOT NULL CHECK (role IN ('owner', 'contributor', 'viewer')), " +
          "PRIMARY KEY (tenant_id, space_id, user_id)"
      ),
      tenantTable(
        "space_sessions",
        "space_id text NOT NULL, session_id text NOT NULL, area text NOT NULL DEFAULT '', " +
          "PRIMARY KEY (tenant_id, session_id)"
      ),
      tenantTable(
        "space_plans",
        "space_id text NOT NULL, version integer NOT NULL CHECK (version >= 1), body text NOT NULL, " +
          "status text NOT NULL CHECK (status IN ('draft', 'approved', 'superseded')), " +
          "created_by text NOT NULL, approved_by text NOT NULL DEFAULT '', " +
          "created_at timestamptz NOT NULL, approved_at timestamptz, " +
          "PRIMARY KEY (tenant_id, space_id, version)"
      ),
      tenantTable(
        "space_contracts",
        "space_id text NOT NULL, version integer NOT NULL CHECK (version >= 1), body text NOT NULL, " +
          "proposal_id text NOT NULL DEFAULT '', created_at timestamptz NOT NULL, " +
          "PRIMARY KEY (tenant_id, space_id, version)"
      ),
      tenantTable(
        "space_proposals",
        "id text NOT NULL, space_id text NOT NULL, " +
          "kind text NOT NULL CHECK (kind IN ('plan_change', 'contract_change', 'question')), " +
          "status text NOT NULL CHECK (status IN ('open', 'decided', 'withdrawn')), " +
          "title text NOT NULL, detail text NOT NULL DEFAULT '', options_json text NOT NULL DEFAULT '[]', " +
          "recommendation text NOT NULL DEFAULT '', proposed_body text NOT NULL DEFAULT '', " +
          "raised_by_session text NOT NULL DEFAULT '', raised_by_user text NOT NULL DEFAULT '', " +
          "decision text NOT NULL DEFAULT '' CHECK (decision IN ('', 'approved', 'rejected')), " +
          "decided_by text NOT NULL DEFAULT '', reason text NOT NULL DEFAULT '', " +
          "created_at timestamptz NOT NULL, decided_at timestamptz, " +
          "PRIMARY KEY (tenant_id, id)"
      ),
      [
        "CREATE INDEX space_proposals_space ON public.space_proposals (tenant_id, space_id, status)",
        "CREATE INDEX space_sessions_space ON public.space_sessions (tenant_id, space_id)"
      ]
    ]
  )
}

/// 0017: retention for the append-only security audit trail (docs/security-events.md
/// section 10). The service role still holds INSERT and SELECT only on
/// `security_events` (the startup self-check keeps enforcing that); the one way it
/// can remove rows is this function, which is SECURITY DEFINER, owned by the table
/// owner (`security_events` has no row-level security, so no extra role or grant is
/// needed), with a fixed search_path, EXECUTE for the service role only, and three
/// hard limits that a caller cannot argue with: rows younger than 30 days are never
/// deleted whatever `p_retention_days` says, at most 10000 rows go per call, and
/// the oldest rows go first. A compromised service role can therefore remove only
/// evidence already more than 30 days old, a bounded batch at a time.
func securityEventRetentionStatements(): slice[String] {
  return [
    "CREATE FUNCTION public.prune_security_events(p_retention_days integer, p_limit integer) " +
      "RETURNS bigint LANGUAGE sql SECURITY DEFINER " +
      "SET search_path = pg_catalog, pg_temp AS $fn$ " +
      "WITH d AS (DELETE FROM public.security_events AS e WHERE e.id IN (" +
      "SELECT q.id FROM public.security_events AS q WHERE q.occurred_at < pg_catalog.now() - " +
      "pg_catalog.make_interval(days => GREATEST(p_retention_days, 30)) " +
      "ORDER BY q.id LIMIT LEAST(GREATEST(p_limit, 0), 10000)) RETURNING 1) " +
      "SELECT pg_catalog.count(*) FROM d $fn$",
    "REVOKE ALL ON FUNCTION public.prune_security_events(integer, integer) FROM PUBLIC",
    "GRANT EXECUTE ON FUNCTION public.prune_security_events(integer, integer) TO cloudagents_app"
  ]
}

/// Migration 0025: the organisation's stored model API keys (docs/org-model-credentials.md section 2.2).
/// A tenant table (forced RLS on `tenant_id`) like `tenant_github_apps`, with one row per (tenant, name):
/// `PRIMARY KEY (tenant_id, name)` makes a write replace the value atomically (rotation). The value is
/// `CloudAgents.Crypto.encrypt` output, `k1:<key id>:<body>` exactly as the vault's, and the column is a
/// `--reencrypt` target (`CloudAgents.PgStore.Reencrypt.targets`, keyed by `name`, since a tenant has
/// several rows). `created_by` is the actor of the first write and `updated_by` of the latest, a user id
/// and never `operator`; `created_at` and `updated_at` default to the database clock. The service role
/// has the usual DML grant: a revoke deletes the row, and the history is the security events, not this
/// table. Nothing reads a value but the model proxy's authorisation service (a later build).
func tenantModelCredentialStatements(): slice[String] {
  return tenantTable(
    "tenant_model_credentials",
    "name text NOT NULL, value_encrypted text NOT NULL, created_by text NOT NULL, updated_by text NOT NULL, " +
      "created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now(), " +
      "PRIMARY KEY (tenant_id, name)"
  )
}

/// Migration 0026: which source a run's model access came from (docs/org-model-credentials.md section
/// 2.5). `''` (every existing row, and every run that gets its credentials the ordinary way) or
/// `org_proxy` (the run's container received only a per-run proxy token, so `credential_names` is the
/// SCOPE of organisation keys the token may use, not names delivered to the container). Privileges are
/// unchanged: the service role still holds INSERT and SELECT on the table and nothing else, and the
/// column is part of the row's digest only when it is non-empty (`canonicalGrantJson`).
func grantModelSourceStatements(): slice[String] {
  return [
    "ALTER TABLE public.run_credential_grants ADD COLUMN model_source text NOT NULL DEFAULT '' " +
      "CHECK (model_source IN ('', 'org_proxy'))"
  ]
}

/// Migration 0027: the per-run model proxy tokens (docs/org-model-credentials.md section 2.11.4). One row
/// per `mrt_` token minted for a run that uses an organisation's model key through the proxy: only the
/// SHA-256 of the token is stored (never the token), bound to the tenant, the session and the run, with
/// the provider and the key names it may use (`scope`, a JSON list of names, never a value).
///
/// A GLOBAL table like `run_credential_grants` and `handoff_tokens`, with no row-level security: the
/// proxy's authorisation service resolves a token by its hash before it knows any tenant (the token is
/// what names the tenant), so each store function states its tenant or session in its own WHERE clause
/// and the caller authorises it. The service role may SELECT and INSERT, UPDATE ONLY the five columns
/// that record use and revocation, and never DELETE or TRUNCATE: the identity, scope and expiry of a
/// minted token cannot change. A trigger enforces what those columns may do: a revocation is final
/// (the first time and reason stand, and the time is the database clock, never the caller's), the
/// request counter only goes up, by one, and `first_used_at` is set once. A revoked or expired token
/// stays visible.
func runModelTokenStatements(): slice[String] {
  return [
    "CREATE TABLE public.run_model_tokens (" + "token_hash text PRIMARY KEY CHECK (length(token_hash) = 64), " +
      "session_id text NOT NULL CHECK (session_id <> ''), " +
      "run_seq integer NOT NULL CHECK (run_seq >= 0), " +
      "tenant_id text NOT NULL CHECK (tenant_id <> ''), " +
      "user_id text NOT NULL CHECK (user_id <> ''), " +
      "harness text NOT NULL CHECK (harness <> ''), " +
      "provider text NOT NULL CHECK (provider IN ('anthropic', 'google')), " +
      "scope text NOT NULL CHECK (scope <> '' AND scope <> '[]' AND length(scope) <= 1000), " +
      "created_at timestamptz NOT NULL DEFAULT now(), " +
      "expires_at timestamptz NOT NULL CHECK (expires_at > created_at), " +
      "first_used_at timestamptz, " +
      "last_used_at timestamptz, " +
      "request_count integer NOT NULL DEFAULT 0 CHECK (request_count >= 0), " +
      "revoked_at timestamptz, " +
      "revoked_reason text NOT NULL DEFAULT '' CHECK (revoked_reason ~ '^[a-z_]{0,40}$'), " +
      "CHECK ((revoked_at IS NULL) = (revoked_reason = '')))",
    "CREATE INDEX run_model_tokens_session ON public.run_model_tokens (tenant_id, session_id, run_seq)",
    "CREATE INDEX run_model_tokens_live_user ON public.run_model_tokens (tenant_id, user_id) WHERE revoked_at IS NULL",
    "REVOKE ALL ON public.run_model_tokens FROM PUBLIC",
    "GRANT SELECT, INSERT ON public.run_model_tokens TO cloudagents_app",
    "GRANT UPDATE (first_used_at, last_used_at, request_count, revoked_at, revoked_reason) " +
      "ON public.run_model_tokens TO cloudagents_app",
    runModelTokenGuardFn("CREATE", false),
    "CREATE TRIGGER run_model_tokens_guard BEFORE UPDATE ON public.run_model_tokens FOR EACH ROW " +
      "EXECUTE FUNCTION public.run_model_tokens_guard()"
  ]
}

/// The clauses 0028 adds to the guard function: `first_used_at` and `last_used_at` are the database's clock whenever
/// they change. They are the ONLY difference between the 0027 and the 0028 function bodies, and a test pins that
/// (`tests/pgstore_model_caps_tests.l`): removing exactly this text from the 0028 function and changing its verb must
/// give the 0027 function, byte for byte.
pub func runModelTokenGuardClockClauses(): String {
  return "IF NEW.first_used_at IS DISTINCT FROM OLD.first_used_at THEN NEW.first_used_at := pg_catalog.now(); END IF; " +
    "IF NEW.last_used_at IS DISTINCT FROM OLD.last_used_at THEN NEW.last_used_at := pg_catalog.now(); END IF; "
}

/// What an UPDATE of a `run_model_tokens` row may do, enforced where it cannot be bypassed. Every
/// column the service role cannot update is also refused here, so the owner role's mistakes are caught
/// too (the table is never rewritten, only used and revoked).
///
/// Two variants exist and BOTH are shipped: migration 0027 creates the function with `useClock = false` and 0028
/// replaces it with `useClock = true`. A migration that has run is never edited, so 0027's text stays as it is
/// forever and a future change to the guard goes in a NEW migration that replaces the function again; when that
/// happens, add the new variant to the equality test beside the existing ones so the shared part cannot drift.
pub func runModelTokenGuardFn(createVerb: in String, useClock: in Bool): String {
  return createVerb + " FUNCTION public.run_model_tokens_guard() RETURNS trigger LANGUAGE plpgsql " +
    "SET search_path = pg_catalog, public AS $fn$ BEGIN " +
    "IF NEW.token_hash IS DISTINCT FROM OLD.token_hash OR NEW.session_id IS DISTINCT FROM OLD.session_id OR " +
    "NEW.run_seq IS DISTINCT FROM OLD.run_seq OR NEW.tenant_id IS DISTINCT FROM OLD.tenant_id OR " +
    "NEW.user_id IS DISTINCT FROM OLD.user_id OR NEW.harness IS DISTINCT FROM OLD.harness OR " +
    "NEW.provider IS DISTINCT FROM OLD.provider OR NEW.scope IS DISTINCT FROM OLD.scope OR " +
    "NEW.created_at IS DISTINCT FROM OLD.created_at OR NEW.expires_at IS DISTINCT FROM OLD.expires_at THEN " +
    "RAISE EXCEPTION 'run_model_tokens: a minted token does not change' USING ERRCODE = 'check_violation'; END IF; " +
    "IF OLD.revoked_at IS NOT NULL THEN " +
    "IF NEW.revoked_at IS DISTINCT FROM OLD.revoked_at OR NEW.revoked_reason IS DISTINCT FROM OLD.revoked_reason OR " +
    "NEW.request_count IS DISTINCT FROM OLD.request_count OR NEW.first_used_at IS DISTINCT FROM OLD.first_used_at OR " +
    "NEW.last_used_at IS DISTINCT FROM OLD.last_used_at THEN " +
    "RAISE EXCEPTION 'run_model_tokens: a revoked token does not change' USING ERRCODE = 'check_violation'; END IF; " +
    "RETURN NEW; END IF; " +
    "IF NEW.request_count NOT IN (OLD.request_count, OLD.request_count + 1) THEN " +
    "RAISE EXCEPTION 'run_model_tokens: request_count moves up by one at a time' USING ERRCODE = 'check_violation'; END IF; " +
    "IF OLD.first_used_at IS NOT NULL AND NEW.first_used_at IS DISTINCT FROM OLD.first_used_at THEN " +
    "RAISE EXCEPTION 'run_model_tokens: first_used_at is set once' USING ERRCODE = 'check_violation'; END IF; " +
    "IF OLD.last_used_at IS NOT NULL AND NEW.last_used_at IS NULL THEN " +
    "RAISE EXCEPTION 'run_model_tokens: last_used_at is not cleared' USING ERRCODE = 'check_violation'; END IF; " +
    "IF NEW.revoked_at IS NOT NULL THEN NEW.revoked_at := pg_catalog.now(); END IF; " +
    (if useClock {
      runModelTokenGuardClockClauses()
    } else {
      ""
    }) +
    "RETURN NEW; END $fn$"
}

/// Migration 0028: the caps on runs that use an organisation's model key (docs/org-model-credentials.md
/// sections 2.7 and 2.11.8). Two PARTIAL indexes on `run_credential_grants`, only over the rows the caps
/// count (`model_source = 'org_proxy'`, so the index carries nothing for ordinary runs): `(tenant_id, user_id,
/// occurred_at)` for the per-hand-off-token count and `(tenant_id, occurred_at)` for the per-organisation count,
/// which the first cannot serve as a range scan. The table stays INSERT and SELECT only; no new privilege.
///
/// It also replaces the `run_model_tokens` guard trigger function so that `first_used_at` and `last_used_at`
/// are the DATABASE's clock whenever they change, as `revoked_at` already was (a service role with a skewed or
/// hostile clock can no longer write a backdated or future use time; the audit-oriented columns are DB-timed).
///
/// Why the indexes are NOT `CREATE INDEX CONCURRENTLY` (#1468): Postgres refuses `CONCURRENTLY` inside a transaction
/// block, and `CloudAgents.Pg.Migrate` applies each migration's statements and its `schema_migrations` row in ONE
/// transaction (that atomicity, under an advisory lock, is what lets a failed migration leave the previous version
/// intact). So the plain `CREATE INDEX` is what the runner can run. It takes a SHARE lock on `run_credential_grants`
/// for the build, which blocks the INSERT of a run's grant row (a run start) until it finishes, but not reads. The
/// partial predicate does not avoid the scan of the table, only the size of the index; the scan is one sequential pass
/// over a table that holds one small row per run and is append-only, so the build is short in practice (seconds for a
/// million rows). The one-shot `migrate` service (deploy/COOLIFY.md) runs before the API starts, when no run is starting
/// from this deployment; an operator with a very large grants table and several instances running should drain runs or
/// run the migration in a quiet window. 0028 has already been applied wherever it has run, and is not edited.
func modelCapStatements(): slice[String] {
  return [
    "CREATE INDEX run_credential_grants_org_proxy_user ON public.run_credential_grants (tenant_id, user_id, occurred_at) " +
      "WHERE model_source = 'org_proxy'",
    "CREATE INDEX run_credential_grants_org_proxy_tenant ON public.run_credential_grants (tenant_id, occurred_at) " +
      "WHERE model_source = 'org_proxy'",
    runModelTokenGuardFn("CREATE OR REPLACE", true)
  ]
}

/// Migration 0029: the opt-in flag of a hand-off token (docs/org-model-credentials.md sections 2.4 and 4, PR 6).
/// `use_org_model_credentials` says that the runs of this token's sessions may use the organisation's stored
/// model key THROUGH THE MODEL PROXY (never delivered to the run). It is set only when the token is minted and is
/// IMMUTABLE after: to change it, mint a new token and revoke the old one. Every existing token reads false, which
/// is today's behaviour (no model credential).
///
/// The immutability is enforced twice. By privilege: the service role's UPDATE on `handoff_tokens` (the whole table
/// since 0021) is replaced by a column-level UPDATE on the two columns the code ever updates, `last_used_at` and
/// `revoked_at`, so a bug or an injected statement cannot flip the flag, move a token to another organisation or
/// extend its life. And by a trigger, which also refuses a change to the flag from the owner role, so a
/// maintenance statement cannot do it either (a token is not rewritten into another kind of token). The trigger
/// guards the flag only: the owner may still correct the other columns by hand, as the tests and operators do.
/// The startup self-check enforces the narrowed privilege.
func handoffTokenOrgModelStatements(): slice[String] {
  return [
    "ALTER TABLE public.handoff_tokens ADD COLUMN use_org_model_credentials boolean NOT NULL DEFAULT false",
    "REVOKE UPDATE ON public.handoff_tokens FROM cloudagents_app",
    "GRANT UPDATE (last_used_at, revoked_at) ON public.handoff_tokens TO cloudagents_app",
    "CREATE FUNCTION public.handoff_tokens_guard() RETURNS trigger LANGUAGE plpgsql " +
      "SET search_path = pg_catalog, public AS $fn$ BEGIN " +
      "IF NEW.use_org_model_credentials IS DISTINCT FROM OLD.use_org_model_credentials THEN " +
      "RAISE EXCEPTION 'handoff_tokens: use_org_model_credentials is fixed when the token is minted' " +
      "USING ERRCODE = 'check_violation'; END IF; " +
      "RETURN NEW; END $fn$",
    "CREATE TRIGGER handoff_tokens_guard BEFORE UPDATE ON public.handoff_tokens FOR EACH ROW " +
      "EXECUTE FUNCTION public.handoff_tokens_guard()"
  ]
}
