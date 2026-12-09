# Feature slices (spaces)

A **slice** (called a **space** in the API, routes, tables and code) is a shared
workspace for one slice of a feature, in the sense of the book "More Waste, Less
Speed": one version of a feature that could be released on its own. It groups
ordinary sessions (one per area, any harness), which are the slice's **tasks**,
and adds what plain sessions lack: members with read access to each other's
sessions, an owner-approved plan (the book's plan check) before agents start, a
versioned interface contract, and a board of agent proposals the slice owner
decides. The existing `/sessions` UI and routes are unchanged; spaces are new
`/api/spaces/...` routes (and `/spaces` in the PWA, titled "Slices"). The PWA
does not yet call the member-removal, role-change or status routes.

The words used for the same things in the UI, the API and these docs are in
`docs/vocabulary.md`. The rest of this document uses "space" where it names the
API object, route, table or tool, and "slice" and "task" where it describes the
workflow a person sees.

Everything below is checkable in the code. Paths:

| Piece | File |
|---|---|
| Pure model and rules (vocabularies, `mayApprove`, `mayContribute`, needs-you ordering) | `src/spaces/model.l` |
| Migration `0014_spaces` | `src/pg/schema.l` |
| Store (membership gate in SQL, locking) | `src/pgstore/spaces.l`, plus space-scoped reads in `src/pgstore/sessions.l`, `src/pgstore/messages.l`, `src/pgstore/ledger.l` |
| HTTP handlers | `src/handlers/spaces.l` (package `CloudAgents.Spaces`) |
| Agent callbacks | `src/handlers/space_callbacks.l` (package `CloudAgents.SpaceCallbacks`) |
| Routes | `src/main.l` (grep `/api/spaces`, `callbacks/space`) |
| Shim tools | `shim/src/space_tools.l`, registered in `shim/src/main.l` |
| End-to-end check | `scripts/verify-spaces.sh` |

## Tenancy

A space belongs to an organisation (tenant); the caller's scope comes from
`CloudAgents.Auth.requestScope()` (the `X-CloudAgents-Org` header, default the
personal tenant). The space tables use forced row-level security like the other
tenant tables and have no foreign keys between them. A space lives in one
tenant, so only members who act in that organisation can see it.

## Roles

| Role | Can |
|---|---|
| `owner` | everything below, plus approve a plan, decide or withdraw a proposal, add and remove members, change a member's role, move the space to `done`/`archived` (or reopen it), pause and redirect sessions |
| `contributor` | read, save plan drafts, attach own sessions, create sessions in the space |
| `viewer` | read only |

The rules are two functions in `src/spaces/model.l`: `mayApprove(role)` (true
only for `owner`) and `mayContribute(role)` (`owner` or `contributor`). Every
approval path calls `mayApprove`; there is no quorum, and `mayApprove` is the
single seam where one would go.

**Only the creator is an owner in the MVP.** `addMemberHandler` accepts the
roles `contributor` and `viewer` only (`owner` or anything else is 400), so
nobody else can become an owner. The store (`PgStore.Spaces.addMember`,
`removeMember`, which refuses to remove the last owner) can hold several
owners, kept for a later quorum or ownership transfer. `spaces.owner_user_id`
is the creator and informational; authority comes from the `space_members` role.

**Managing members** (owner only; 404 non-member, 403 other roles):

- *Remove* (`DELETE /api/spaces/{id}/members/{userId}`): the target must be a
  member (404) and must not be an owner (409), which also means an owner cannot
  remove themself. A removed member loses access (404 on the space). **Their
  already-attached sessions are not detached**: they stay attached and visible
  to the space, and the removed member's agent callbacks answer "session is not
  in a space" (the membership test runs against the session's owner).
- *Change role* (`POST /api/spaces/{id}/members/{userId}/role` `{role}`): only
  `contributor` or `viewer` (400 for `owner` or anything unknown, checked before
  any write); the target must be an existing non-owner member (404 not a member,
  409 an owner). A demoted contributor is refused 403 on its next write.
  `PgStore.Spaces.setMemberRole` takes the space lock and never rewrites an
  `owner` row.
- *Set status* (`POST /api/spaces/{id}/status` `{status}`): see below.

Only users who are active members of the caller's organisation can be added
(400 otherwise, the same message for an unknown id).

## The 404-versus-403 rule

Every space handler first asks `memberRole`. A caller who is not a member (or a
space that does not exist) gets **404 "Space not found"**, never 403, so a space
id reveals nothing. A member without the needed role gets **403**. Validation
(400) comes after the role check, then the store call. A session id that is not
attached to this space is 404 for every member, whatever else holds.

## Statuses and the plan gate

A space is `planning`, `active`, `done` or `archived` (`validSpaceStatus`,
`canMoveSpace` in the model). A new space is `planning`.

While a space is `planning`, `createSession` with a `spaceId` accepts only the
area `planner`; any other area is refused **409 "space plan not approved"**
(`spaceGateForNewSession` in `src/handlers/spaces.l`, called from
`createSession` in `src/handlers/sessions.l` before any row exists, so a refusal
leaves no session). The gate's other refusals, in order: blank or over-long
`area` (400; an `area` without `spaceId` is also 400), a non-member (404), a
viewer (403), a `done` or `archived` space (409 "space is not accepting new
sessions"). A request without `spaceId` never touches the spaces store and
behaves as before.

The plan is versioned text. A contributor or owner saves a draft
(`POST /api/spaces/{id}/plan`), the owner approves a version. **The first plan
approval moves the space from `planning` to `active`** (`approvePlan` in the
store, same transaction; so does an approved `plan_change` proposal, below). Approving supersedes the previously approved version.
A **stale draft cannot be approved**: `approvePlan` refuses (409) a draft whose
version is lower than an already-approved version, and also a version that is
not a draft (missing, malformed, already approved); nothing changes. The owner
must re-save a draft to approve after a newer plan has landed.

**Changing the status by hand** (`POST /api/spaces/{id}/status`, owner only):
`status` must be a known status (400). The move is checked with `canMoveSpace`
against the status read in the request and written by `moveSpaceStatus`
(`UPDATE ... WHERE status = <that status>` under the space lock), so a concurrent
change loses with 409. Allowed: `active -> done`, `done -> active` (reopen) and
any non-archived status `-> archived`. Refused 409: the same status, an invalid
transition, anything out of `archived`, and **`planning -> active` ("approve a
plan first")**: approving a plan (or an approved `plan_change`) is the only way
out of `planning`, so the plan gate cannot be bypassed. A `done` or `archived`
space refuses new sessions as before.

## Proposals

Agents propose; the owner decides. A proposal has a kind (`plan_change`,
`contract_change`, `question`), title (at most 200 characters), detail, options
considered, a recommendation and, for plan and contract changes, the complete
new text in `proposedBody` (required for `plan_change` and `contract_change`,
see `validateProposal`).

- The owner decides with `decision` `approved` or `rejected` and a **required,
  non-blank reason**, stored with the decision and returned. An **approval must
  also quote `reviewedHash`**, the proposal's `contentHash` (SHA-256 over its kind,
  title, detail, options, recommendation and proposed body, derived on read and
  never stored). A client can only learn it by fetching the proposal, so no
  approval is made unseen; a missing or stale hash is **409**, an unknown
  proposal 404. A rejection needs no hash. It is an acknowledgement of content,
  not proof that a person read it (a GET cannot record a view: no GET route may
  change state).
- Deciding is serialised: the space row is locked `FOR UPDATE` and the update is
  `WHERE status = 'open'`, so a proposal is decided at most once and the loser
  gets **409 "Proposal is not open"**. Withdrawn proposals are also 409.
- Approving a `contract_change` inserts **exactly one new contract version**
  (`max(version)+1`, recording `proposal_id`) in the same transaction. Rejecting
  creates none. Approving a `plan_change` inserts a new approved plan version and
  supersedes the previous one, and moves a `planning` space to `active` in the
  same transaction (an already `active` space is left alone; a rejection changes
  nothing), so the planner's `space_propose` `plan_change` opens the plan gate
  once the owner approves it. A `question` produces no version.
- The owner can also withdraw an open proposal.

## The agent tools

Three shim tools forward to `POST /api/sessions/{id}/callbacks/space/{op}`
(`get-context`, `propose`, `check-decisions`), authenticated by the session's
callback bearer token exactly like the ledger callbacks (404 unknown session,
401 missing or wrong token). AuthMiddleware exempts `/callbacks/` paths, so that
check is the only gate. Domain errors come back in-band: HTTP 200 with
`{ok:false, error, reply}`.

| Tool | Does |
|---|---|
| `space_get_context` | the approved plan, the current contract and its version, open proposals, recent decisions (newest 20 each) and the session's `area` |
| `space_propose` | raises a proposal; `raisedBySession` is the token's session id, never taken from the body; `raisedByUser` is left empty |
| `space_check_decisions` | `sinceVersion` (default 0): contract versions newer than it and decisions since, newest 20 each with a `truncated` flag |

Properties to rely on:

- **Agents never decide.** There is no approve, decide or withdraw operation; any
  other op is 404 (`isSpaceOp`).
- The agent acts as its session: the principal is the session's route scope (its
  tenant and its owning user), so the SQL membership test runs against the
  session's owner. If that owner has been removed from the space, every op
  answers "session is not in a space", the same words as for a session that was
  never in one. An owner demoted to `viewer` can read but not propose.
- Size caps reject (nothing written): `detail` 20000, `recommendation` 5000,
  `proposedBody` 100000, at most 20 options of at most 1000 characters. Proposal
  lists omit `proposedBody` (the approved plan and contract carry the text).
- **Existing profiles in `selected` tool mode must be granted the three tools
  manually** (Profiles page); there is no migration (`all`-mode profiles get
  them). The names are kept in sync across four copies that the CI step "Verify the
  shim's tool list is in sync" checks (`shim/src/main.l`,
  `shim/tests/config_tests.l`, `src/handlers/profiles.l` and
  `frontend/src/pages/Profiles.tsx`), plus `shim/src/space_tools.l`, where the
  tools are defined.
- The tools are **not on observer sessions**: the observer branch of
  `shim/src/main.l` registers only the two observer tools.
- **`space_propose` is not blocked for `done` or `archived` spaces.** Proposals
  can still be raised there; the gate that refuses new sessions does not apply
  to callbacks. Accepted for the MVP.
- The guidance agents see is in `docker/session-tools-guide.md`, section Spaces.

## Needs you

`GET /api/spaces/{id}/needs-you` answers `{"items":[...]}`: the newest plan draft
not yet superseded by an approved version (`plan_draft`), every open proposal
(`proposal`), and the pending blocking or review ledger entries of the space's
sessions (`ledger_entry`, via `inboxForSpace`, which tests membership in SQL;
the owner-scoped `/api/ledger/inbox` is unchanged). Blocking entries come first,
then oldest first (`orderNeedsYou`). `actionable` is `"true"` only for a caller
who `mayApprove`. Any member can read it.

## Attaching and creating sessions

A session joins a space by being created in it (`createSession` with `spaceId`
and `area`) or by attaching one of the caller's own sessions
(`POST /api/spaces/{id}/sessions`). A session is in at most one space (one row
per session; a second attach is 409). Attaching someone else's, an unknown
session, a hidden **observer** session or a read-only **imported** session
(`isOwnShareableSession`) is the same 403, so the answer is no oracle for other
users' session ids and observer and imported sessions cannot be attached.

## Transcript read, pause and redirect

- **Transcript** (`GET .../sessions/{sid}/messages`): any member. The session is
  looked up with `getSessionInSpace` first, which tests the caller's membership
  and the attachment in SQL, so a non-member, a removed member, a session of
  another space and an unknown id all get 404 and no data.
- **Pause** (`POST .../sessions/{sid}/pause`): owner only. The space handler sets
  the session's cancel marker (`requestCancelInSpace`) and answers whether a run
  was in progress. Only then does the route in `src/main.l` call
  `CloudAgents.Handlers.stopPausedRun` to stop the container. A session that is
  not running answers `paused:false, active:false` and nothing changes. The
  DB half is covered by live-Postgres tests; **the Docker half (stopping the
  container, and the `finishCancelledRun` extraction that finishes a cancelled
  run) is verified only by compile and code reading and needs a Docker host.**
- **Redirect** (`POST .../sessions/{sid}/redirect`, body `{body}`): owner only.
  It stores a ledger `directive` feedback on the session (`addFeedbackInSpace`),
  validated by the ledger's own rules (non-blank, at most 8000 characters). The
  agent gets it at its **next boundary**: the prompt nudge at the next run start,
  or `ledger_check_feedback`. A running session cannot take a new message, so
  there is no mid-run injection.

## Endpoints

Auth is the normal API auth (operator token or sign-in) for everything except
the callback routes, which use the session callback token. "Member" means any
role; 404 means not a member (or not found), 403 under-privileged, 409 a state
conflict, 400 a bad request.

| Method and path | Who | Success | Refusals |
|---|---|---|---|
| `POST /api/spaces` `{name, sourceRef}` | any caller | 200 space (role owner, status planning) | 400 blank name (max 200), `sourceRef` over 500 |
| `GET /api/spaces` | any caller | 200 `{spaces:[...]}` the caller's spaces with role | |
| `GET /api/spaces/{id}` | member | 200 space with role | 404 |
| `POST /api/spaces/{id}/members` `{userId, role}` | owner | 200 member | 404, 403, 400 (role not contributor/viewer, blank id, not in the organisation), 409 already a member |
| `DELETE /api/spaces/{id}/members/{userId}` | owner | 200 the removed member `{spaceId, userId, role}` | 404 (non-member caller, or target not a member), 403, 409 target is an owner (including yourself) |
| `POST /api/spaces/{id}/members/{userId}/role` `{role}` | owner | 200 `{spaceId, userId, role}` | 404 (caller or target not a member), 403, 400 (role not contributor/viewer), 409 target is an owner |
| `POST /api/spaces/{id}/status` `{status}` | owner | 200 `{spaceId, status}` | 404, 403, 400 unknown status, 409 (same status, invalid move, out of archived, `planning -> active` "approve a plan first") |
| `POST /api/spaces/{id}/sessions` `{sessionId, area}` | 200 attachment | 404, 403 (viewer, not yours, observer, imported), 400 blank `sessionId` or area too long, 409 already in a space |
| `GET /api/spaces/{id}/sessions` | member | 200 `{sessions:[...]}` with area, status, harness, last activity | 404 |
| `POST /api/spaces/{id}/plan` `{body}` | owner, contributor | 200 draft plan version | 404, 403 viewer, 400 blank body |
| `POST /api/spaces/{id}/plan/{version}/approve` | owner | 200 `{status:"approved"}` | 404, 403, 409 not an approvable draft or stale |
| `GET /api/spaces/{id}/plan` | member | 200 `{approved, latest, versions}` | 404 |
| `GET /api/spaces/{id}/contract` | member | 200 `{latest, versions}` | 404 |
| `GET /api/spaces/{id}/proposals?status=` | member | 200 `{proposals:[...]}` | 404, 400 unknown status |
| `POST /api/spaces/{id}/proposals/{pid}/decide` `{decision, reason, reviewedHash}` | owner | 200 decided proposal | 404, 403, 400 (decision, blank reason), 400 (body without `reviewedHash`), 409 (not open, or an approval without the current `contentHash`), 404 (approving an unknown proposal) |
| `POST /api/spaces/{id}/proposals/{pid}/withdraw` | owner | 200 `{status:"withdrawn"}` | 404, 403, 409 not open |
| `GET /api/spaces/{id}/needs-you` | member | 200 `{items:[...]}` | 404 |
| `GET /api/spaces/{id}/sessions/{sid}/messages` | member | 200 `{messages:[...]}` | 404 (non-member, other space, unknown) |
| `POST /api/spaces/{id}/sessions/{sid}/pause` | owner | 200 `{paused, active}` | 404, 403 |
| `POST /api/spaces/{id}/sessions/{sid}/redirect` `{body}` | owner | 200 feedback | 404, 403, 400 invalid body |
| `POST /api/sessions` with `spaceId`, `area` | owner, contributor | 200 session id | 400, 404, 403, 409 (plan not approved, space not accepting) |
| `POST /api/sessions/{id}/callbacks/space/{op}` | session token | 200 envelope `{ok, error, reply}` | 404 unknown session or op, 401 bad token |

Scalars cross JSON as strings (versions, timestamps are epoch-ms strings).

## Limits

- **No mid-run injection.** A redirect lands at the next run boundary; pause
  stops a run, it does not steer it.
- **Transcripts are as live as the existing SSE allows.** The space transcript is
  a read of stored messages; there is no new live stream.
- **No true two-caller race tests.** Concurrency rests on locking: the space row
  `FOR UPDATE` in `removeMember`, `approvePlan` and `decideProposal` (and plan
  drafts), with the `(tenant, space, version)` primary key as the backstop. The
  test harness has no threads, so only sequential double-decide and
  double-approve are tested, plus the lock statement itself.
- **No quorum.** One accountable owner; `mayApprove` is the seam.
- Pause's Docker half and `finishCancelledRun` are unverified without a Docker
  host (above).
- `requestCancelInSpace` sets the marker without a run-sequence guard, so a pause
  racing a run's end can leave a marker that the next run start clears
  (`tryBeginRun` resets the flag).
- Size caps: a plan draft body is at most 100000 characters and a decision
  reason at most 8000 (both 400 over). `listPlans`, `listContracts` and
  `listProposals` return at most the newest 500 rows, still oldest first, so a
  space with more history shows its most recent 500 (the older rows stay in the
  database; there is no paging yet). There is no per-space proposal count limit.

- **Removing a member does not detach their sessions** (see Roles): the sessions
  stay in the space, owned by someone who can no longer see it.

Deferred by the design (not built): roles beyond owner approval, structured
decision records with integrations, spawn-session automation, non-supported
harnesses, per-user lead-view settings, ownership transfer.

## Verifying

`scripts/verify-spaces.sh` runs the whole flow against a running local API with
Postgres and prints `spaces: ok` on success: create a space, see the gate refuse
a backend session, save and approve a plan, create a session, raise a contract
proposal through the callback route, decide it, and check the contract went from
version 0 to 1; it then changes a member's role, removes that member, and moves the
space `done`, back to `active` and to `archived` (a second member is seeded with
`psql`, since there is no second signed-in user). Without a Docker host a session has no callback token, so the
script writes the SHA-256 of a token it chose into `session_routes.callback_token_hash`
with `psql` (the same column and hash `scripts/e2e-http.sh` uses; this script
UPDATEs the route row the new session already has, where e2e-http.sh INSERTs
one). That is test scaffolding only; the callback route still requires the
bearer and the script checks a wrong token is refused. Use a scratch database:
the script leaves its space, its session and that session's `session_routes`
row behind.
