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
| an organisation **owner** | their active organisation, and any active member of it (including another owner), in that organisation only |
| an organisation **admin** | the same, except an admin cannot freeze an owner |
| a plain **member** | nothing (403; the refusal is recorded) |
| someone with no active membership of the organisation | nothing; they get 404, as the organisation routes answer, and their attempt is filed under no organisation |

Further rules:

- An owner or admin acts on the organisation named by `X-CloudAgents-Org` (the
  active organisation); a `tenantId` for any other organisation is refused. They
  cannot freeze `global`, nor a user "in every tenant".
- **A freeze the operator placed can be lifted only by the operator** (an owner
  cannot undo the operator's containment). An operator re-freeze of an
  organisation's own freeze marks it operator-placed.
- The freeze routes are **not themselves frozen**: you can always unfreeze.
- Personal tenants have no owner or admin to call the API; the operator freezes a
  personal tenant (`tenantId` `personal:<user id>`) or the user.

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
  network `none`, no credentials, no agent.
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
3. **If the API is down**, freeze straight in Postgres as the owner role (the next
   API start reads it; containers are not stopped, so also `docker rm -f` them):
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

What is *not* exercised even there: the call sites in `createRunnerContainer` and
`runSessionMessageAsync` (they live in the Docker package, which tests cannot
import); they are small calls to the tested `Freezes.startRefusal`, and the live
drill above is the check. The send handler's 403 and the observer pass's skip are
the same `gate` call and are covered by review, not by a test.
