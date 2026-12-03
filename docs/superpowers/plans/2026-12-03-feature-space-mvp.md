# Feature Space MVP Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add team-oriented "feature spaces" to cloud-agents: a shared workspace for one feature slice with an owner-approved plan, a live versioned interface contract, agent proposals the owner decides, and a phone-first "Needs you" view, without changing the existing session UI.

**Architecture:** A space groups ordinary sessions (one per area, any harness) and adds four things the repo lacks: space membership with read access to member sessions, a plan-approval gate, a versioned contract with a proposals board, and a space-level "Needs you" aggregation. Backend follows the existing layering (pure core, `PgStore`, handlers, routes in `main.l`, shim callbacks); the frontend adds sibling `/spaces` routes. Decisions reuse the session ledger's reasoning model rather than a new one: a decided proposal stores the owner's reason, and redirects reuse ledger `directive` feedback.

**Tech Stack:** Lyric on .NET 11 (`lyric build` / `lyric test`), Postgres with forced row-level security, `Lyric.Web` handlers, in-container MCP shim (Lyric), React 18 + React Router 6 + Vite + Vitest.

**Spec:** [Feature Space design doc](https://claude.ai/artifact/8W8DZd1NgNxBiSxyH8E4Dp) (read it with this plan; sections "What cloud-agents already provides", "MVP design" and "User interface" are the ones that bind).

## Global Constraints

- One accountable owner per space. For the MVP only the owner may approve a plan or decide a proposal. Keep the rule behind one function, `mayApprove(role)`, so quorum can replace it later.
- Agents propose and agree options; they never decide a plan or contract change.
- The existing `/sessions` UI and routes are unchanged. Spaces are new `/spaces` and `/spaces/:id` routes beside them.
- The space page is one scrolling column, phone first, and leads with "Needs you".
- Each agent runs in its own session (own branch or worktree). Awareness comes from the shared surface (plan, contract, proposals), not shared files.
- Pause is the existing per-session cancel. A running session cannot take a new message, so a redirect is a ledger `directive` feedback delivered at the next boundary.
- Spaces are tenant-owned (a space belongs to an organisation) and every new table uses `tenantTable(...)` (forced RLS). Existing session read paths are not widened: only new space-scoped routes read other members' sessions.
- Migrations: add `0012_spaces` as a new `PgMigration` and update `latestVersion()`. `0001_baseline` is frozen. No foreign keys between tenant tables.
- Lyric rules from `AGENTS.md`: SQL through `Db.sql("...")` with `@pN` placeholders only; never name a variable `sql`; scalars cross JSON as strings; timestamps are epoch-ms strings via `CloudAgents.Pg.msOut/msIn`; handler packages contain no `async` so `@test_module` suites can call them; read scope once at entry with `CloudAgents.Auth.requestScope()`.
- Live-Postgres tests follow `tests/pgstore_ledger_tests.l` (skip unless `LYRIC_CONFIG_DB_CONNECTION_URL` and `CLOUD_AGENTS_MIGRATE_DATABASE_URL` are set; `CLOUD_AGENTS_REQUIRE_LIVE_PG=1` makes a skip a failure).
- Shim tool names are kept in sync across five places (see Task 8) or CI fails.

## Review Focus

1. A non-member reading a space session's transcript (by guessing ids, or after being removed) must get 404, never data.
2. A session attached to two spaces, or attached by someone who does not own it, must be refused.
3. Deciding a proposal twice, or two owners deciding at once, must yield one decision and a 409 for the loser; a contract change approved twice must create exactly one contract version.
4. A contributor or viewer approving a plan or deciding a proposal must get 403 and change nothing.
5. Existing clients that create sessions without `spaceId`/`area` must behave exactly as before.

## File Structure

- Create `src/spaces/model.l` (pure: vocabularies, records, rules) and `tests/spaces_core_tests.l`.
- Modify `src/pg/schema.l` (migration `0012_spaces`); create `src/pgstore/spaces.l` and `tests/pgstore_spaces_tests.l`.
- Modify `src/pgstore/sessions.l` and `src/pgstore/messages.l` (space-scoped reads only).
- Create `src/handlers/spaces.l` (package `CloudAgents.Spaces`) and `tests/spaces_handlers_tests.l`; modify `src/main.l` (routes) and `src/handlers/sessions.l` (`spaceId`/`area`).
- Create `src/handlers/space_callbacks.l` and `shim/src/space_tools.l`; modify `shim/src/main.l`, `src/handlers/profiles.l`, `frontend/src/pages/Profiles.tsx`, `shim/tests/config_tests.l`, `docker/session-tools-guide.md`.
- Create `frontend/src/lib/spaces.ts`, `frontend/src/hooks/useSpace.ts`, `frontend/src/pages/Spaces.tsx`, `frontend/src/pages/SpaceDetail.tsx`, `frontend/src/components/NeedsYouPanel.tsx`, `frontend/src/components/SpaceAgentsPanel.tsx` and a `.test.ts(x)` for each; modify `frontend/src/lib/api.ts`, `frontend/src/App.tsx`, `frontend/src/components/Nav.tsx`.
- Create `docs/spaces.md`; modify `docs/PROGRESS.md`.

---

### Task 1: Pure space model and rules

**Files:**
- Create: `src/spaces/model.l` (package `CloudAgents.Spaces.Model`)
- Test: `tests/spaces_core_tests.l` (`@test_module`, no database)

**Interfaces:**
- Produces records (all fields `String`): `Space {id, name, ownerUserId, sourceRef, status, createdAt, updatedAt}`, `SpaceMember {spaceId, userId, role}`, `SpaceSession {spaceId, sessionId, area}`, `PlanVersion {spaceId, version, body, status, createdBy, approvedBy, createdAt, approvedAt}`, `ContractVersion {spaceId, version, body, proposalId, createdAt}`, `Proposal {id, spaceId, kind, status, title, detail, optionsJson, recommendation, proposedBody, raisedBySession, raisedByUser, decision, decidedBy, reason, createdAt, decidedAt}`. Each is `@generate(Json)`.
- Produces: `validSpaceStatus(s: in String): Bool` (`planning|active|done|archived`), `validProposalKind(s: in String): Bool` (`plan_change|contract_change|question`), `validProposalStatus(s: in String): Bool` (`open|decided|withdrawn`), `validDecision(s: in String): Bool` (`approved|rejected`), `validMemberRole(s: in String): Bool` (`owner|contributor|viewer`), `canMoveSpace(from: in String, to: in String): Bool`, `mayApprove(role: in String): Bool` (true only for `owner`), `mayContribute(role: in String): Bool` (`owner|contributor`), `validateProposal(kind: in String, title: in String, proposedBody: in String): Option[String]` (an error message, or `None` when valid).

- [ ] **Step 1: Write the failing tests** in `tests/spaces_core_tests.l`: `Test canMoveSpace allows planning to active and active to done`; `Test canMoveSpace refuses done to planning and anything from archived`; `Test mayApprove is true only for owner`; `Test mayContribute excludes viewer`; `Test validateProposal requires proposedBody for contract_change`; `Test validateProposal rejects an empty or 201 character title`; `Test vocabularies reject unknown values`.
- [ ] **Step 2: Run** `lyric test` and confirm the new module fails to compile (symbols undefined).
- [ ] **Step 3: Implement** the records and functions in `src/spaces/model.l`. Vocabularies are validated strings, not unions (see `docs/session-ledger.md` section 3 for why). `canMoveSpace` allows `planning->active`, `active->done`, `done->active`, and any non-archived state `->archived`.
- [ ] **Step 4: Run** `lyric test`; expect the new suite to pass with the existing suites unchanged.
- [ ] **Step 5: Commit** `git add src/spaces tests/spaces_core_tests.l && git commit -m "feat(spaces): pure space model and rules"`

### Task 2: Migration `0012_spaces`

**Files:**
- Modify: `src/pg/schema.l` (add to `migrations()`, update `latestVersion()`, add `spaceStatements()`)
- Test: `tests/pgstore_spaces_tests.l` (first tests only)

**Interfaces:**
- Produces tables (all via `tenantTable`): `spaces(id, name, owner_user_id, source_ref, status, created_at, updated_at)` PK `(tenant_id,id)`; `space_members(space_id, user_id, role)` PK `(tenant_id,space_id,user_id)`; `space_sessions(space_id, session_id, area)` PK `(tenant_id,session_id)` (a session is in at most one space); `space_plans(space_id, version int, body, status draft|approved|superseded, created_by, approved_by, created_at, approved_at)` PK `(tenant_id,space_id,version)`; `space_contracts(space_id, version int, body, proposal_id, created_at)` PK `(tenant_id,space_id,version)`; `space_proposals(id, space_id, kind, status, title, detail, options_json, recommendation, proposed_body, raised_by_session, raised_by_user, decision, decided_by, reason, created_at, decided_at)` PK `(tenant_id,id)`. CHECK constraints mirror the Task 1 vocabularies. Index `space_proposals_space (tenant_id, space_id, status)` and `space_sessions_space (tenant_id, space_id)`.

- [ ] **Step 1: Write failing tests** in `tests/pgstore_spaces_tests.l` using the `live()`/`migrate()`/`fresh()` helpers copied from `tests/pgstore_ledger_tests.l`: `Test migration 0012 applies and records its version`; `Test space tables are isolated between tenants` (insert a space under one `personalScope`, expect zero rows under another).
- [ ] **Step 2: Run** `lyric test`; expect FAIL (no such table) when Postgres is configured.
- [ ] **Step 3: Implement** `spaceStatements(): slice[String]` and register `PgMigration(version = "0012_spaces", ...)`; update `latestVersion()`. If `src/pg/self_check.l` enumerates tenant tables or grants, add the new tables there.
- [ ] **Step 4: Run** `lyric test`; expect PASS, and `lyric test` for every existing Pg suite still passing.
- [ ] **Step 5: Commit** `git commit -m "feat(spaces): migration 0012 space tables"`

### Task 3: Store for spaces, members and attached sessions

**Files:**
- Create: `src/pgstore/spaces.l` (package `CloudAgents.PgStore.Spaces`)
- Test: `tests/pgstore_spaces_tests.l`

**Interfaces:**
- Consumes: Task 1 records, Task 2 tables, `CloudAgents.PgStore.{open,q,ex,commit,release,col}`, `CloudAgents.Pg.TenantScope`.
- Produces (all `... : Result[T, CloudAgents.Db.DbError]`, last argument `sc: in CloudAgents.Pg.TenantScope`):
  - `createSpace(name: in String, sourceRef: in String, sc)`: `Space` (status `planning`; inserts the owner member in the same unit)
  - `listSpaces(sc)`: `slice[Space]` (spaces the caller is a member of, most recently updated first)
  - `getSpace(spaceId: in String, sc)`: `Option[Space]` (members only)
  - `memberRole(spaceId: in String, sc)`: `Option[String]` (the caller's role)
  - `listMembers(spaceId: in String, sc)`: `slice[SpaceMember]`
  - `addMember(spaceId: in String, userId: in String, role: in String, sc)`: `Unit`
  - `removeMember(spaceId: in String, userId: in String, sc)`: `Bool` (false when it would remove the last owner)
  - `attachSession(spaceId: in String, sessionId: in String, area: in String, sc)`: `Bool` (false when the session is already in a space)
  - `listSpaceSessions(spaceId: in String, sc)`: `slice[SpaceSession]`
  - `spaceOfSession(sessionId: in String, sc)`: `Option[String]`
  - `setSpaceStatus(spaceId: in String, status: in String, sc)`: `Unit`

- [ ] **Step 1: Write failing tests**: `Test createSpace makes the caller owner and status planning`; `Test listSpaces returns only spaces the caller belongs to`; `Test removeMember refuses the last owner`; `Test attachSession refuses a session already attached to a space`; `Test getSpace returns None for a non-member in the same tenant`.
- [ ] **Step 2: Run** and expect FAIL (package missing).
- [ ] **Step 3: Implement** each function with `CloudAgents.PgStore` helpers, following `src/pgstore/prompts.l` for structure. `attachSession` relies on the `space_sessions` primary key and reports a conflict as `false` (use `ON CONFLICT DO NOTHING` and the affected row count). Membership is checked in SQL (join on `space_members`), not in the handler.
- [ ] **Step 4: Run** and expect PASS.
- [ ] **Step 5: Commit** `git commit -m "feat(spaces): store for spaces, members and attached sessions"`

### Task 4: Store for plans, contract and proposals

**Files:**
- Modify: `src/pgstore/spaces.l`
- Test: `tests/pgstore_spaces_tests.l`

**Interfaces:**
- Consumes: Task 3 store, Task 1 records.
- Produces (same result convention):
  - `savePlanDraft(spaceId: in String, body: in String, createdBy: in String, sc)`: `PlanVersion` (next version number, status `draft`)
  - `approvePlan(spaceId: in String, version: in String, approvedBy: in String, sc)`: `Bool` (false if not a draft; supersedes the previous approved version; moves the space `planning->active` the first time; one transaction)
  - `listPlans(spaceId: in String, sc)`: `slice[PlanVersion]`; `latestApprovedPlan(spaceId: in String, sc)`: `Option[PlanVersion]`
  - `currentContract(spaceId: in String, sc)`: `Option[ContractVersion]`; `listContracts(spaceId: in String, sc)`: `slice[ContractVersion]`
  - `raiseProposal(p: in Proposal, sc)`: `Proposal` (assigns id and `createdAt`, status `open`)
  - `listProposals(spaceId: in String, status: in String, sc)`: `slice[Proposal]` (`""` = all)
  - `decideProposal(spaceId: in String, proposalId: in String, decision: in String, reason: in String, decidedBy: in String, sc)`: `Option[Proposal]` (`None` when the proposal is not open, so the handler returns 409). In one transaction it marks the proposal decided; when `approved` and kind is `contract_change` it inserts the next contract version from `proposedBody`; when `approved` and kind is `plan_change` it inserts the next plan version as `approved` and supersedes the previous.
  - `withdrawProposal(spaceId: in String, proposalId: in String, sc)`: `Bool`

- [ ] **Step 1: Write failing tests**: `Test approvePlan activates the space and supersedes the previous approved plan`; `Test approvePlan on a non-draft returns false`; `Test decideProposal approved contract_change creates exactly one new contract version`; `Test decideProposal twice returns None the second time and adds no second contract version`; `Test decideProposal rejected changes no contract or plan`; `Test plan_change approved creates an approved plan version`.
- [ ] **Step 2: Run** and expect FAIL.
- [ ] **Step 3: Implement.** Make `decideProposal`'s open-check part of the `UPDATE ... WHERE status = 'open'` statement and use the affected row count to decide whether to continue, so concurrent deciders cannot both succeed. Version numbers come from `max(version)+1` inside the same transaction guarded by the primary key (a retry on a key conflict is acceptable).
- [ ] **Step 4: Run** and expect PASS.
- [ ] **Step 5: Commit** `git commit -m "feat(spaces): plan, contract and proposal persistence"`

### Task 5: Space-scoped session reads

**Files:**
- Modify: `src/pgstore/sessions.l`, `src/pgstore/messages.l`
- Test: `tests/pgstore_spaces_tests.l`

**Interfaces:**
- Produces: `CloudAgents.PgStore.Sessions.getSessionInSpace(spaceId: in String, sessionId: in String, sc): Result[Option[CloudAgents.SessionStore.AgentSession], DbError]` (session returned only if it is attached to that space AND the caller is a member of it; not owner-filtered); `CloudAgents.PgStore.Messages.listMessagesInSession(sessionId: in String, sc)` mirroring `listMessages` (`src/pgstore/messages.l:91`) without the owner filter. Callers must have checked space membership first; document this in the doc comment.
- Existing `getSession` and `listMessages` are unchanged.

- [ ] **Step 1: Write failing tests**: `Test getSessionInSpace returns another member's session`; `Test getSessionInSpace returns None for a non-member`; `Test getSessionInSpace returns None for a session attached to a different space`; `Test getSession still refuses another user's session`.
- [ ] **Step 2: Run** and expect FAIL.
- [ ] **Step 3: Implement** both functions; the membership join lives in the SQL of `getSessionInSpace`.
- [ ] **Step 4: Run** and expect PASS.
- [ ] **Step 5: Commit** `git commit -m "feat(spaces): membership-gated session reads"`

### Task 6: Space handlers, part 1 (spaces, members, sessions) and routes

**Files:**
- Create: `src/handlers/spaces.l` (package `CloudAgents.Spaces`, no `async`)
- Modify: `src/main.l` (route records and registration next to the ledger routes near line 3034)
- Test: `tests/spaces_handlers_tests.l`

**Interfaces:**
- Consumes: Task 3 store, `CloudAgents.Auth.requestScope()`.
- Produces handlers returning `Result[String, Web.ApiError]` (JSON text) and these routes (all owner or member scoped as noted):
  - `POST /api/spaces` body `{name, sourceRef}` -> `createSpaceHandler(req: in CreateSpaceRequest)`
  - `GET /api/spaces` -> `listSpacesHandler()`; `GET /api/spaces/{id}` -> `getSpaceHandler(spaceId)` (404 for non-members, includes `role` and `status`)
  - `POST /api/spaces/{id}/members` body `{userId, role}` -> `addMemberHandler` (owner only, 403 otherwise; user must already be a member of the organisation)
  - `POST /api/spaces/{id}/sessions` body `{sessionId, area}` -> `attachSessionHandler` (contributor or owner; the caller must own the session via `getSession`; 409 if already in a space)
  - `GET /api/spaces/{id}/sessions` -> `listSpaceSessionsHandler` (members; returns session id, area, status, harness, last activity)

- [ ] **Step 1: Write failing tests** in `tests/spaces_handlers_tests.l` (pattern: `tests/groups_tests.l`): `Test createSpaceHandler rejects an empty name`; `Test getSpaceHandler is 404 for a non-member`; `Test addMemberHandler is 403 for a contributor`; `Test attachSessionHandler is 403 when the caller does not own the session`; `Test attachSessionHandler is 409 for a session already in a space`.
- [ ] **Step 2: Run** and expect FAIL.
- [ ] **Step 3: Implement** the handlers and one `Route...` record plus `Web.addGet/addPost` line per route, following `RouteGetLedger` in `src/main.l`. Use `mayContribute`/`mayApprove` from Task 1 for every role check.
- [ ] **Step 4: Run** `lyric test` and `lyric build`; expect PASS.
- [ ] **Step 5: Commit** `git commit -m "feat(spaces): space, member and session handlers"`

### Task 7: Space handlers, part 2 (plan, contract, proposals, needs-you)

**Files:**
- Modify: `src/handlers/spaces.l`, `src/main.l`
- Test: `tests/spaces_handlers_tests.l`

**Interfaces:**
- Consumes: Task 4 store, Task 6 handlers.
- Produces routes and handlers:
  - `POST /api/spaces/{id}/plan` body `{body}` -> `savePlanDraftHandler` (contributor or owner)
  - `POST /api/spaces/{id}/plan/{version}/approve` -> `approvePlanHandler` (owner only; 409 if not a draft)
  - `GET /api/spaces/{id}/plan` and `GET /api/spaces/{id}/contract` -> latest version plus history (members)
  - `GET /api/spaces/{id}/proposals?status=` -> `listProposalsHandler` (members)
  - `POST /api/spaces/{id}/proposals/{pid}/decide` body `{decision, reason}` -> `decideProposalHandler` (owner only; `reason` required and non-empty; 409 when not open)
  - `POST /api/spaces/{id}/proposals/{pid}/withdraw` -> `withdrawProposalHandler` (owner)
  - `GET /api/spaces/{id}/needs-you` -> `needsYouHandler`: a JSON list of `NeedsYouItem {kind, id, title, sessionId, actionable, createdAt}` where `kind` is `plan_draft`, `proposal` or `ledger_entry`. `actionable` is `"true"` only for the owner. Sources: the latest unapproved plan draft, open proposals, and pending `blocking`/`review` ledger entries of the space's sessions (reuse the query behind `GET /api/ledger/inbox`, filtered to the space's session ids). Blocking items first, then oldest first.

- [ ] **Step 1: Write failing tests**: `Test approvePlanHandler is 403 for a contributor and changes nothing`; `Test decideProposalHandler requires a reason`; `Test decideProposalHandler is 409 the second time`; `Test needsYouHandler marks items actionable only for the owner`; `Test needsYouHandler lists blocking ledger entries before open proposals`.
- [ ] **Step 2: Run** and expect FAIL.
- [ ] **Step 3: Implement** handlers and routes. The reason is stored on the proposal and is the "why" the design requires; echo it back in the response.
- [ ] **Step 4: Run** and expect PASS.
- [ ] **Step 5: Commit** `git commit -m "feat(spaces): plan, contract, proposals and needs-you endpoints"`

### Task 8: Transcript read, pause and redirect

**Files:**
- Modify: `src/handlers/spaces.l`, `src/main.l`
- Test: `tests/spaces_handlers_tests.l`

**Interfaces:**
- Consumes: Task 5 reads; the existing per-session cancel (`CloudAgents.PgStore.Sessions.requestCancel`) and the ledger `directive` feedback path used by `ledgerFeedbackHandler` in `src/handlers/ledger.l`.
- Produces: `GET /api/spaces/{id}/sessions/{sid}/messages` -> `spaceMessagesHandler` (members; 404 if the session is not in the space); `POST /api/spaces/{id}/sessions/{sid}/pause` -> `pauseSessionHandler` (owner; cancels the running container and answers whether a run was active); `POST /api/spaces/{id}/sessions/{sid}/redirect` body `{body}` -> `redirectSessionHandler` (owner; stores a ledger feedback of kind `directive` so it is delivered at the next run start or by `ledger_check_feedback`).

- [ ] **Step 1: Write failing tests**: `Test spaceMessagesHandler is 404 for a non-member`; `Test spaceMessagesHandler is 404 for a session in another space`; `Test pauseSessionHandler is 403 for a contributor`; `Test redirectSessionHandler stores a directive feedback for the session`.
- [ ] **Step 2: Run** and expect FAIL.
- [ ] **Step 3: Implement** the three handlers and routes. Reuse, do not copy, the cancel and feedback calls; the owner-of-session check in those calls is bypassed only after the space-owner check passes, so add space-scoped variants rather than loosening the originals.
- [ ] **Step 4: Run** and expect PASS.
- [ ] **Step 5: Commit** `git commit -m "feat(spaces): space transcript read, pause and redirect"`

### Task 9: Plan gate on session creation

**Files:**
- Modify: `src/handlers/sessions.l` (`CreateSessionRequest`, `createSession` at line 539)
- Test: `tests/spaces_handlers_tests.l`

**Interfaces:**
- Produces: `CreateSessionRequest` gains `spaceId: String` and `area: String` (both optional; empty means no space). When `spaceId` is set: the caller must be a contributor or owner (403), and while the space status is `planning` only `area == "planner"` is allowed (409 with the message `"space plan not approved"`). On success the session is attached with `attachSession` in the same request.

- [ ] **Step 1: Write failing tests**: `Test createSession without spaceId behaves as before`; `Test createSession decodes a body that omits spaceId and area`; `Test createSession in a planning space is 409 for a non-planner area`; `Test createSession in a planning space allows the planner area`; `Test createSession in an active space attaches the session`.
- [ ] **Step 2: Run** and expect FAIL.
- [ ] **Step 3: Implement** the check after the existing validation and before the container starts. If `@generate(Json)` requires every field to be present, make the decoder default the two new fields to `""` (verify with the second test above before relying on it).
- [ ] **Step 4: Run** `lyric test`; expect PASS and every existing `createSession` test unchanged.
- [ ] **Step 5: Commit** `git commit -m "feat(spaces): plan gate on session creation"`

### Task 10: Agent tools (callbacks and shim)

**Files:**
- Create: `src/handlers/space_callbacks.l` (package `CloudAgents.SpaceCallbacks`), `shim/src/space_tools.l`
- Modify: `src/main.l` (callback route), `shim/src/main.l`, `src/handlers/profiles.l` (`validShimToolNames`), `frontend/src/pages/Profiles.tsx` (`SHIM_TOOL_NAMES`), `shim/tests/config_tests.l` (`allShimToolNames`), `docker/session-tools-guide.md`
- Test: `tests/space_callbacks_tests.l`, `shim/tests/space_tools_tests.l`

**Interfaces:**
- Produces three shim tools forwarding to `POST /api/sessions/{id}/callbacks/space/{op}` (auth: the session's callback bearer token, pattern `src/handlers/ledger.l` `authorizeContainer`; 200 with a `LedgerToolEnvelope`-style `{ok, error, reply}` body for domain errors):
  - `space_get_context` (no arguments) -> reply JSON with the approved plan, current contract and its version, open and recently decided proposals, and this session's `area`. Not in a space: `ok=false`, error "session is not in a space".
  - `space_propose` arguments `{kind, title, detail, optionsConsidered[], recommendation, proposedBody}` -> raises a `Proposal` via `validateProposal` + `raiseProposal`, with `raisedBySession` set from the token's session.
  - `space_check_decisions` argument `{sinceVersion}` -> decided proposals and contract versions after that point.
- Sync points: add the three names to the lists in `src/handlers/profiles.l`, `frontend/src/pages/Profiles.tsx`, `shim/tests/config_tests.l`, the tool-count comment in `shim/src/main.l`, and register them in `shim/src/main.l` like the ledger tools; run the CI step "Verify the shim's tool list is in sync across every copy" locally (see `.github/workflows/ci.yml`).

- [ ] **Step 1: Write failing tests**: host side `Test space_get_context is ok=false for a session outside a space`; `Test space_propose creates an open proposal attributed to the calling session`; `Test space_propose rejects a contract_change without proposedBody`; `Test space callbacks are 401 without the session token`; shim side `Test space tool specs are registered with the expected names`.
- [ ] **Step 2: Run** `lyric test` (and the shim's tests in `shim/`); expect FAIL.
- [ ] **Step 3: Implement** the callback handlers and shim tool specs, mirroring `shim/src/ledger_tools.l` and the ledger callback route. Add a short "Spaces" section to `docker/session-tools-guide.md` telling agents to call `space_get_context` at start, propose rather than decide, and check decisions before changing an interface.
- [ ] **Step 4: Run** both test suites and the sync check; expect PASS.
- [ ] **Step 5: Commit** `git commit -m "feat(spaces): agent callbacks and shim tools"`

### Task 11: Frontend client, types and polling hook

**Files:**
- Create: `frontend/src/lib/spaces.ts`, `frontend/src/hooks/useSpace.ts`
- Modify: `frontend/src/lib/api.ts`
- Test: `frontend/src/lib/spaces.test.ts`, `frontend/src/hooks/useSpace.test.ts`

**Interfaces:**
- Produces in `lib/spaces.ts` (every scalar a string, matching the backend): types `Space`, `SpaceSessionSummary`, `PlanVersion`, `ContractVersion`, `Proposal`, `NeedsYouItem`; (no `sortNeedsYou`: the page renders the backend's order, blocking ledger entries first then oldest first, replaced after the final review); `needsYouCount(items: NeedsYouItem[], actionableOnly: boolean): number`.
- Produces on `api`: `listSpaces()`, `createSpace(name, sourceRef)`, `getSpace(id)`, `listSpaceSessions(id)`, `getNeedsYou(id)`, `getPlan(id)`, `getContract(id)`, `listProposals(id, status)`, `decideProposal(id, pid, decision, reason)`, `approvePlan(id, version)`, `pauseSession(id, sid)`, `redirectSession(id, sid, body)`, mirroring how `api.getLedger` is written.
- Produces `useSpace(spaceId: string): { space, sessions, needsYou, loaded, error, refresh }`, polling every 5 s while visible and 15 s when idle, paused while the tab is hidden, modelled on `hooks/useLedger.ts`.

- [ ] **Step 1: Write failing tests**: `SpaceDetail renders the needs-you queue in the order the backend sent it` (replaces the `sortNeedsYou` test); `needsYouCount counts only actionable items when asked`; `useSpace stops polling while the tab is hidden and resumes when shown`; `useSpace.refresh polls immediately even when a poll is in flight`.
- [ ] **Step 2: Run** `npm test -- spaces` in `frontend/`; expect FAIL.
- [ ] **Step 3: Implement** the types, helpers, api methods and hook.
- [ ] **Step 4: Run** `npm test` in `frontend/`; expect PASS.
- [ ] **Step 5: Commit** `git commit -m "feat(spaces): frontend client and polling hook"`

### Task 12: Spaces list, space page and navigation

**Files:**
- Create: `frontend/src/pages/Spaces.tsx`, `frontend/src/pages/SpaceDetail.tsx`, `frontend/src/components/NeedsYouPanel.tsx`, `frontend/src/components/SpaceAgentsPanel.tsx`
- Modify: `frontend/src/App.tsx` (routes `/spaces`, `/spaces/:id` inside `RequireAuth`), `frontend/src/components/Nav.tsx` (add `{ to: '/spaces', label: 'Spaces' }` after Sessions)
- Test: a `.test.tsx` beside each new file; extend `frontend/src/components/Nav.test.tsx`

**Interfaces:**
- Consumes: Task 11 hook and api.
- Produces: `Spaces` (list of cards: name, owner, plan state, count of items waiting on the viewer); `SpaceDetail` (single column: header with plan state, `NeedsYouPanel`, `SpaceAgentsPanel`, then tabs Plan, Contract, Decisions, Activity); `NeedsYouPanel({ items: NeedsYouItem[], onDecide, onApprovePlan })` rendering Approve/Reject with a required reason field only when `actionable`; `SpaceAgentsPanel({ sessions, isOwner, onPause, onRedirect })` where each agent links to `/sessions/:id`. The Decisions tab lists decided proposals with their recorded reason. Reuse `LedgerEntryCard`, `CommentThread` and the styles in `components/ledgerStyles.ts` where they fit.

- [ ] **Step 1: Write failing tests**: `NeedsYouPanel shows decision buttons only for actionable items`; `NeedsYouPanel disables Approve until a reason is entered`; `SpaceAgentsPanel hides pause and redirect for non-owners`; `Spaces shows the waiting count on each card`; `SpaceDetail renders Needs you before the agents`; `Nav lists Spaces beside Sessions`.
- [ ] **Step 2: Run** `npm test` in `frontend/`; expect FAIL.
- [ ] **Step 3: Implement** the pages and components with the existing inline-style conventions (`ledgerStyles.ts`); no layout wider than one column at phone width.
- [ ] **Step 4: Run** `npm test` and `npm run build` in `frontend/`; expect PASS and a clean build.
- [ ] **Step 5: Commit** `git commit -m "feat(spaces): spaces list, space page and navigation"`

### Task 13: Documentation and end-to-end check

**Files:**
- Create: `docs/spaces.md` (what a space is, roles, the plan gate, the proposal flow, the endpoints, the limits: no mid-run injection, transcripts as live as the existing SSE allows)
- Modify: `docs/PROGRESS.md` (add a "Feature spaces MVP" section with the status of each task above)

- [ ] **Step 1: Write the end-to-end script** `scripts/verify-spaces.sh` that, against a running local API with Postgres, creates a space, saves and approves a plan, creates a session in it, raises a contract proposal through the callback route with a session token, decides it as owner, and asserts the contract version incremented. Expected output ends with `spaces: ok`.
- [ ] **Step 2: Run** the script locally; expect `spaces: ok`. If the environment cannot run the stack, record that in `docs/PROGRESS.md` rather than claiming it passed.
- [ ] **Step 3: Write** `docs/spaces.md` and the `PROGRESS.md` entry.
- [ ] **Step 4: Run** `lyric build && lyric test` and `npm test && npm run build` in `frontend/`; expect all green.
- [ ] **Step 5: Commit** `git commit -m "docs(spaces): spaces guide and progress"`

---

## Self-Review Notes

- **Spec coverage:** space from a source ref (Tasks 2, 3, 6), plan before delegation with owner approval (4, 7, 9), agents in separate sessions (9), shared plan/contract/proposals (4, 7, 10), agents propose and owner decides with a recorded reason (4, 7, 10), transcripts visible to members (5, 8), pause and redirect (8), "Needs you" lead and separate UI (7, 11, 12). Deferred by the spec: roles beyond owner approval, structured decision records with integrations, spawn-session automation, non-supported harnesses, per-user lead-view settings.
- **Open items the implementer must settle** (from the spec's "Left to the builder"): contract representation (this plan stores it as a versioned text body); how a missing `spaceId` decodes in `CreateSessionRequest` (Task 9 tests it); the exact ledger service call for a `directive` (Task 8).
- **Known risk:** the plan was written from the repository docs and a read of the code layout; signatures in Lyric (`Result`, `Option`, helper names) follow the files cited, and the first compile of Task 1 will confirm the style before later tasks build on it.
