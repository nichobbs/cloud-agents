# Kill switch: freeze a deployment, an organisation or a user

Containment used to be one session at a time. The kill switch stops everything
running in a scope with one call, and keeps new work from starting until someone
lifts it. It is built for an incident: a leaked key, a misbehaving agent, a
compromised account.

Code: `src/freeze/freeze.l` (`CloudAgents.Freeze`: scopes, the decision, who may do
what; pure), `src/pgstore/freezes.l` (`CloudAgents.PgStore.Freezes`: state and the
one choke point, `gate`), `src/handlers/freeze.l` (`CloudAgents.FreezeHandlers`: the
routes and the sweep), `src/handlers/freeze_docker.l` (the real container stopper),
migration `0008_kill_switch` in `src/pg/schema.l`. Tests: `tests/freeze_tests.l`
(pure), `tests/freeze_store_tests.l` and `tests/freeze_handlers_tests.l` (live
Postgres). Operator helper: `scripts/kill-switch.sh`.

## What a freeze does

Freezing a scope does four things, in this order:

1. **Records the freeze** in Postgres, durably, in one transaction with its history
   row. From the moment this commits, every instance of the API refuses what is
   listed under "Refused while frozen". It survives a restart. Everything after this
   step is best-effort: a failure to stop a container never leaves the scope
   unfrozen.
2. **Invalidates the callback tokens** of every session in scope, so an agent that
   is still running loses its access to the API (permission requests, secrets,
   progress, the ledger, scheduling) at once.
   The same step revokes every live per-run model proxy token (`run_model_tokens`, reason `freeze`) in the
   scope, so a run loses its use of an organisation's model key too (`docs/org-model-credentials.md` 2.11.4).
3. **Marks every running session in scope cancelled** (the cancel marker, below) and
   its run history `cancelled`.
4. **Stops and removes each running container** in scope (the same
   `terminateSessionContainer` the per-session cancel uses), one session at a time,
   best-effort: one failure does not stop the rest. The response says how many were
   `stopped`, `failed`, had `noContainer` yet (a run in the middle of starting; its
   start path refuses it) and were `skipped` because the sweep's four-minute budget
   ran out. **Freezing again retries the failures and the skipped**, so the call is
   safe to repeat; the already-stopped containers are simply gone.

### Refused while frozen

Every path that starts a run or hands out a credential asks one function,
`CloudAgents.PgStore.Freezes.gate(tenantId, userId)`, which reads the active
freezes that could apply and **fails closed**: if the state cannot be read the
answer is "refused", never "allowed".

| Path | Where | What happens |
|---|---|---|
| Send a message (starts a run) | `streamSendMessage` (`src/handlers/sessions.l`) | 403 `frozen: ...` before the run is claimed |
| Container creation (every run: interactive, scheduled, observer) | `createRunnerContainer` (`src/docker_manager.l`) via `Freezes.startRefusal` | checked before any credential is decrypted, again just before the container is created, and again after it exists and before it is started (a container created in that window is removed, never started) |
| Scheduled jobs | `runOneJob` (`src/handlers/jobs.l`) | the job is *skipped* and its claim released: it stays due and is retried on the next poll after the unfreeze. A freeze queues nothing and replays no missed slots: a recurring job runs once after the unfreeze, not once per slot that passed |
| Observer passes | `runPass` (`src/handlers/observer.l`) | skipped; the pass stays pending and runs after the unfreeze |
| `request_secret` (agent asks for a vault value) | `createSecretRequestHandler` (`src/handlers/callbacks.l`) | 403, recorded as a failed `secret_delivery` (reason `frozen`, the credential *name* as target) |
| Delivery of an approved secret | `getSecretRequestHandler` | 403 before the one-time delivery slot is consumed, same audit |
| Container environment injection of vault values | `createRunnerContainer` | the first check above runs before `decryptedCredentialsForProfile` is called |

Claude Code *import* runs no containers and is untouched. The observer's and
the import's own tokens are separate (import tokens never reach a container).

### Scopes

| Scope | Names | Applies to |
|---|---|---|
| `global` | nothing | every tenant and user |
| `tenant` | `tenantId` | every user acting in that tenant (an organisation, or a `personal:<user>` tenant) |
| `user` | `userId`, optional `tenantId` | that user acting in that tenant; with no `tenantId`, in every tenant (operator only) |

A run or delivery is refused when **any** active freeze applies. Freezing a scope
that is already frozen is a no-op for the state (the sweep still runs again); two
overlapping freezes (say, a user and their tenant) are independent, and the user
is free only once both are lifted.

## Who may call it

| Caller | May freeze or unfreeze |
|---|---|
| the operator token (`CLOUD_AGENTS_API_TOKEN`) | any scope: global, any tenant, any user, a user in every tenant |
| an organisation **owner** | their active organisation as a whole, and any active member of it (including another owner), in that organisation only |
| an organisation **admin** | any active member of their organisation **except an owner**; **not** the organisation as a whole (a tenant-wide freeze stops the owners' own runs too, so only an owner or the operator places or lifts one) |
| a plain **member** | nothing (403; the refusal is recorded) |
| someone with no active membership of the organisation | nothing; they get 404, as the organisation routes answer, and their attempt is filed under no organisation |

Further rules:

- An owner or admin acts on the organisation named by `X-CloudAgents-Org` (the
  active organisation); a `tenantId` for any other organisation is refused. They
  cannot freeze `global`, nor a user "in every tenant".
- **A freeze is lifted only by the role that placed it or a higher one.** Each freeze
  records who placed it (`operator`, `owner` or `admin`; the operator outranks an
  owner, who outranks an admin). An admin cannot lift an owner's freeze, an owner
  cannot lift the operator's. A higher role freezing again takes over as the placer.
  The rule is part of the `UPDATE` that lifts the freeze, under the row lock, so a
  concurrent re-freeze cannot be undone by a lift that was authorised a moment
  earlier.
- **A frozen caller cannot unfreeze anything** unless they are the operator: an
  owner or admin who is frozen (a user freeze, or a tenant freeze covering them)
  cannot lift their own freeze, and the freeze on the only owner of an organisation
  is lifted by the operator or another owner. Freezing others is still allowed.
- The freeze routes are **not themselves frozen**: a non-frozen caller can always
  unfreeze what they may.
- Personal tenants have no owner or admin to call the API; the operator freezes a
  personal tenant (`tenantId` `personal:<user id>`) or the user.
- **A user freeze is tenant-bound unless the operator omits the tenant.** An owner's
  freeze of a member covers that member in that organisation only, not in their
  personal tenant. To contain a compromised account everywhere, the operator freezes
  the user with no `tenantId` (every tenant), or also freezes `tenant` =
  `personal:<user id>`.
- **Open mode** (no operator token configured) has **no API kill switch**: the freeze
  routes treat nobody as the operator, so only organisation owners and admins can
  use them. See "When the API cannot be used".

## The API

All three are under `/api/admin/` and need a normal bearer. Authorisation is inside
the handler (above).

```
POST /api/admin/freeze
{ "scope": "tenant", "tenantId": "<org id>", "userId": "", "reason": "leaked token" }
```
Only `scope` is required. For an owner or admin `tenantId` defaults to the active
organisation. Response:
```
{ "frozen": true, "alreadyFrozen": false, "scope": "tenant", "tenantId": "...", "userId": "",
  "sweep": { "listed": 3, "stopped": 2, "failed": 1, "noContainer": 0, "skipped": 0,
             "tokensInvalidated": 3, "listError": "" } }
```
`failed` or `skipped` above zero, or a non-empty `listError`, means **call freeze
again**; the scope is frozen regardless.

```
POST /api/admin/unfreeze        same body; { "unfrozen": true } (false: nothing was frozen)
GET  /api/admin/freeze          { "frozen", "effectiveScope", "canManage", "tenantId", "globalActive", "freezes": [...] }
```
`GET` tells any member whether they are frozen and by which scope; the list of
freezes (with reason, who and when) is shown only to the operator (all of them) and
to owners and admins (their organisation's, never the global one's detail).
Unfreezing restarts nothing: cancelled runs stay cancelled and a user sends again.

`scripts/kill-switch.sh` wraps these with the operator token.

Refusals say `frozen: the kill switch is active for the deployment | this
organisation | this user; ...` and nothing more: no reason text, no actor.

## Cancel before the container exists, and the cancel marker

`POST /api/sessions/{id}/cancel` used to refuse in the window between a run being
claimed and its container existing. It now sets a **cancel marker**
(`sessions.cancel_requested`) *first*, then reads the container id:

- no container yet: the run's history is marked `cancelled` and the call returns.
  The start path checks the marker before it creates the container, and again after
  it has stored the container id and before it starts it (removing the container if
  it is set);
- a container exists: it is terminated, then the history is marked `cancelled`.

The ordering is what closes the race. The cancel path *writes the marker, then reads
the container id*; the start path *stores the container id, then reads the marker*.
Whichever way two such operations interleave, at least one of them sees the other's
write, so a container created in the same instant as a cancel is either stopped by
the cancel or refused by the start path, never left running. `tryBeginRun` clears
the marker, so a new run is not born cancelled. The freeze sweep sets the same
marker.

## Callback tokens

A session's callback bearer token (the container's credential for
`/api/sessions/{id}/callbacks/...`) used to stay valid after its run ended, until the
next run minted another. It is now cleared (the stored hash set to empty; an empty
hash authorises nothing):

- when the run ends (`endRun`, success or failure), when a stranded run is recovered
  (`releaseStrandedRun`), on cancel, and for every session in scope on a freeze.

The container has exited by the time a run ends, and the host reads the run's own
pending requests from the database, not through the token, so nothing legitimate is
cut off. A *straggler* callback that arrives after the end (say a request still in
flight when the container was killed) gets 401, which is the intent. A run that is
cancelled or frozen mid-flight loses API access at once, before its container is
stopped, so it cannot request a secret in the meantime. Observer passes mint their
own token per pass and lose it at the pass's end.

## Organisation sessions, and what the run path still does in the wrong scope

A session in an organisation lives in the organisation's tenant. The runner used to
read and write the session's own state through the OWNER'S PERSONAL scope, which
matches no row of such a session (row-level security): the container id was never
stored, so the sweep found no container to stop, the heartbeat and token writes went
nowhere, and the cancel ordering argument did not hold. The run path now uses the
session's own scope (`CloudAgents.Docker.runScope`: the tenant and owner on the
session's route) for the container id, the heartbeat, the callback token and the
event cursors, and the send and cancel handlers record run history in the request's
scope.

Two further safeguards, because the kill switch finds a run's container only through
the stored id:

- the id is **read back** after it is written; a container whose id cannot be
  recorded is removed and the run fails, rather than running where nothing can stop
  it;
- a session that has been `RUNNING` for more than 120 seconds (the start grace) with
  **no** container id is reported as **`unknown`** (with its id in `unknownSessions`)
  and its history is not marked cancelled. The sweep cannot find that container.
  `Lyric.Docker` (0.7.16) can neither name, label nor list containers, so a stop by
  name or label is not possible here; find it on the host with
  `docker ps --filter volume=session-<user>-<session>-workspace` and remove it. Such
  a session can only be a run started before this fix (its id was lost); after it,
  the start path cannot leave one.

**Pre-existing limitations (not changed):** `createRunnerContainer` still resolves
the profile's credential grants, tool and library grants, network policy and setup
script through the owner's personal scope, and the send handler's `addMessage`,
`listSessionRepos`, `getProfile` and `branchSession` do the same. For an organisation
session these read the personal tenant's data (an organisation profile is not found
there). That is wrong in general but is a separate fix (it changes which credentials
and policy an organisation session gets), and none of it affects stopping a run or
refusing a credential.

## Sweep behaviour at scale

- Containers are stopped with a **one second grace** (SIGKILL after one second), one
  after another. Stops are sequential: parallel stops would need background tasks
  inside one async function, which this codebase avoids (docs/lyric/gotchas.md,
  lyric-lang#6249). A container that traps SIGTERM costs about a second, so a sweep of
  a hundred takes minutes, within the four-minute budget; past it the rest are
  `skipped` and the response says so.
- At most 5000 sessions are handled per call. The store is asked for one more than
  that: if it returns it, the response has `"truncated": true`. Sessions the freeze
  has already marked (cancel marker set, which a WARM session holding a container gets too, cleared by its next run) sort **last**, so calling again reaches the
  ones not yet handled instead of re-listing the same first 5000. Both `truncated`
  and `skipped` above zero mean: **call freeze again**.

## Cancel runs by number

`sessions.run_seq` counts a session's runs (bumped by every `tryBeginRun`). The cancel
handler reads the number of the run it sees, and the marker is set only for that
number (`requestCancelRun`): a cancel that lands after the next run began matches
nothing and the caller gets a 409 instead of cancelling the new run. A freeze's
sweep cancels whatever is running (it uses `requestCancel`, not the numbered form).

## Audit

- Every freeze and unfreeze is a security event, written by the same transaction's
  trigger into `freeze_history` too; the history table is the authoritative trail
  (a direct `UPDATE` of `freezes` by the service role, which the grant allows,
  still writes a history row, naming whatever it claimed).
- **Refusal rows are capped per actor** (10 per minute): after that a refused attempt
  goes to stdout only (`store="actor_capped"`), so one authenticated account looping
  on refused calls cannot use up the table's global failure budget and blind failure
  auditing for everyone. Real freezes and unfreezes are never capped.
- `list_container_sessions` is `SECURITY DEFINER` and bypasses row-level security by
  design, like the claim functions: it takes no caller-supplied tenant, returns scope
  keys, container ids and ages only (no content), and only the service role can call
  it. That risk class is accepted.

## When the API cannot be used

The API kill switch needs the API and the operator token. If the API is down, or the
deployment runs in **open mode** (no `CLOUD_AGENTS_API_TOKEN`, so nobody is "the
operator" and only organisation owners and admins can use the routes), use
`scripts/kill-switch-db.sh` on the Docker host with a superuser DSN. It does what
the API's freeze does, in order: records the global freeze, **invalidates every
callback token**, **sets the cancel marker on every running session**, and prints
the `docker rm -f` line. The Postgres-only `INSERT INTO freezes` of the runbook
below sets the freeze but none of those other steps: a running agent keeps its
token and container until you do them.

## Browser sessions and the kill switch

A freeze does not end anyone's browser session (`docs/browser-sessions.md`): a frozen
user keeps their cookie and can read, but starts no runs and receives no secrets. When
the account itself is suspect, also end its sessions: `POST /api/admin/web-sessions/revoke`
with `{"userId": "gh-<id>"}` (operator token), which ends every session at once, on
every instance. Revoking sessions does not stop containers; freeze does.

## What is NOT stopped

- **The API itself and every read**: listing sessions, transcripts, the audit trail,
  sign-in, the freeze routes. A frozen user can still read their history.
- **Human actions**: answering approvals and questions, managing credentials and
  profiles, organisation membership. (An approval given while frozen delivers
  nothing: delivery is refused.)
- **Server-side use of vault tokens that is not a run**: the GitHub listings the UI
  shows (`CloudAgents.Proxy`), organisation membership sync, GitHub ledger
  reconciliation. These use the user's stored GitHub token, but not inside an agent
  container.
- **Inspect containers** (the read-only workspace diff and Claude-login helpers):
  network `none`, no credentials, no agent. The workspace *read* endpoints
  (`GET .../workspace/...`) ARE refused while frozen: the volume holds what a frozen
  account's runs fetched.
- **Maintenance work already captured**: the graph-ingest and webhook outboxes keep
  delivering what runs already produced.
- **Credentials are not rotated.** The kill switch withholds them and destroys the
  containers that held them, but a value an agent already exfiltrated is still
  valid. Rotate it.
- **Anything an agent already sent out** (see `docs/egress-policy.md` for the
  channels an allowlist leaves open).

## Incident runbook

1. **Contain.** Pick the narrowest scope that covers it, the widest if unsure:
   ```sh
   export CLOUD_AGENTS_API_URL=https://agents.example.org CLOUD_AGENTS_API_TOKEN=...
   scripts/kill-switch.sh freeze global "suspected key leak"            # everything
   scripts/kill-switch.sh freeze tenant org-123 "compromised agent"     # one organisation
   scripts/kill-switch.sh freeze user gh-456 org-123 -- "account taken over"
   ```
   An organisation's owner can do the same from **Organisations** in the app.
2. **Check the summary.** `failed` or `skipped` above zero: run the same command
   again. Then confirm on the Docker host: `docker ps --filter ancestor=claude-code:base`
   (and the other runner images) should show nothing in scope. Anything left:
   `docker rm -f <id>`.
3. **If the API is down, or in open mode**, use `scripts/kill-switch-db.sh freeze` (it
   also clears tokens and sets cancel markers, and prints the containers to remove).
   The bare SQL below only records the freeze (the next API start reads it); a running
   agent keeps its token and container until you also do those steps:
   ```sql
   INSERT INTO public.freezes (scope_kind, active, reason, frozen_by, frozen_by_operator)
   VALUES ('global', true, 'incident', 'dba', true)
   ON CONFLICT (scope_kind, tenant_id, user_id)
   DO UPDATE SET active = true, reason = EXCLUDED.reason, frozen_by = EXCLUDED.frozen_by,
                 frozen_by_operator = true, frozen_at = now(), unfrozen_by = '', unfrozen_at = NULL;
   ```
4. **Investigate.** `GET /api/security-events?action=freeze` and `?action=secret_delivery`
   show who froze what and every refused delivery; `freeze_history` has the full
   freeze/unfreeze trail (`SELECT * FROM public.freeze_history ORDER BY id DESC`).
   See `docs/security-events.md`.
5. **Rotate** every credential an agent in scope could have read (the vault still
   holds the old values; replace them in Credentials).
6. **Unfreeze** when it is safe: `scripts/kill-switch.sh unfreeze global` (or the
   scope you froze). Users then send again; due scheduled jobs run on the next
   maintenance poll; pending observer passes run on the next observe poll.

## Effect on schedules and the maintenance poller

`POST /api/maintenance/trigger-jobs` keeps being polled. For a frozen scope each
due job is claimed, skipped and released again in the same call: a bounded amount of
work per poll (at most the poll's job limit), no run, no queue. The same for observer
passes. The poller needs no change and need not be stopped.

## Verification status

Verified offline, in the test suites above (live Postgres, no Docker):

- the scopes and the decision; who may do what; the stop sweep against a fake
  container stopper (best-effort per session, idempotent, other tenants untouched);
- the state, the history and its append-only privilege (and that the startup
  self-check refuses a service role that could change it);
- the gate at the scheduled-job start, the secret request and delivery callbacks,
  and the start path's refusal (`Freezes.startRefusal`, the function the container
  path calls), including the cancel marker and its clearing;
- callback-token invalidation at run end, on demand and per scope.

**Not verifiable without a Docker host**, and so a manual live check (do this once
after deploying, on the Docker host):

1. Start a long run in a test organisation (a prompt such as "run `sleep 600`").
2. Freeze the organisation (`scripts/kill-switch.sh freeze tenant <org> "drill"`);
   expect `stopped: 1` and `docker ps` to show the runner gone within seconds.
3. Send another message: expect 403 `frozen: ...`. Expect no new container.
4. `scripts/kill-switch.sh unfreeze tenant <org>`; send again; expect a normal run.
5. Cancel drill: send a message and call `POST /api/sessions/{id}/cancel` as fast as
   you can; expect either a stopped container or "cancelled before it started", and
   never a running container for a cancelled run.

Added after review, all in the live-PG suites: organisation-session container ids
and the sweep stopping them, the unknown/paging/budget sweep behaviour (fake
stopper), role-ranked lifting and frozen-caller refusal, a direct `UPDATE` leaving a
history row, the fail-closed gate on a read error, the self-check refusing an
updatable history table, stale-cancel by run number, per-actor refusal cap, the
secret poll refused when the request cannot be read, cancel before the container
exists through the real `cancelRun`, and the observer pass skipped while frozen.

Still **not testable offline**: the send handler's 403 (it needs a response writer),
the workspace-read gate (its package imports the Docker package) and the three call
sites in `createRunnerContainer` / `runSessionMessageAsync` (also Docker package);
each calls the tested `gate` / `startRefusal`.

What is *not* exercised even there: the call sites in `createRunnerContainer` and
`runSessionMessageAsync` (they live in the Docker package, which tests cannot
import); they are small calls to the tested `Freezes.startRefusal`, and the live
drill above is the check. The send handler's 403 and the observer pass's skip are
the same `gate` call and are covered by review, not by a test.
