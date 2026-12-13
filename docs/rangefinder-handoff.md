# Cloud hand-off from Rangefinder (design)

Status: design for review. The `rf_` service token (decision 2, credential half) is built: see `docs/handoff-token.md`. The hand-off summary (build step 3, `GET /api/sessions/{id}/handoff-summary`, with the "captured by the runner" proof label of decision 4 carried in its response) is built: see "The hand-off summary" in `docs/handoff-token.md`. The end-of-run push and draft pull request (build step 2) is built:
the agent's own token is read-only for a hand-off run and cloud-agents pushes the `rf/` branch and opens the draft
itself with a separate per-run token, see "Hand-off runs" in `docs/runner-credentials.md` (the Docker side is
not verified without a Docker host and a real App). A run still has no model API key until organisation-level model credentials are built: see `docs/org-model-credentials.md` (design, decisions recorded; the key is injected by a model proxy and never reaches the agent). The Rangefinder side is not built. Rangefinder is the author's lens over a delivery team's tracker and
source control (`rangefinder-dev/rangefinder`); its **Hand to agent** step (`docs/handoff.md` there) cuts a git
worktree on the person's own machine and starts their own agent, and never pushes, opens a pull request, moves a
ticket or merges. This document is about letting that same step run a cloud-agents session instead, so the work
happens in an isolated runner and comes back as proof. Words follow the book: a slice, its tasks, proved.

## What each side already has

| Rangefinder | cloud-agents |
|---|---|
| A context pack for a slice or one task of an approved plan, fenced so tracker text is data | `POST /api/sessions` (repo, branch, harness, model, profile) then `POST /api/sessions/{id}/messages` (text) |
| A `handoff` note of dated lines on the slice's ticket: started, finished, failed, discarded | Per-run credential grants, a freeze switch, a session ledger, hash-chained capture events, a checkpoint with a `file_change` step |
| Proof: evidence keyed to examples, shown as "stand-in" or "real" | `GET /api/sessions/{id}/events`, the ledger routes and `GET /api/sessions/{id}/credential-grants` |
| A rule that nothing approves or merges, and a person opens the pull request | Runners that can push to a branch with a per-run App token restricted to the session's repositories |

## The flow

1. In Rangefinder a person presses **Hand to agent (cloud)** on a task of an approved plan. The existing gate
   `handoff-unready` applies unchanged.
2. Rangefinder builds the pack exactly as it does today and calls cloud-agents: create a session on the repo, on a
   branch `rf/<ticket-key>-<slug>`, with a named profile; then send the pack as the first message. The pack is data in
   a fenced block, never an instruction to cloud-agents.
3. cloud-agents runs the agent in a runner under the existing credential policy (default-deny egress, the profile's
   grants, the freeze gate). The agent works on the `rf/...` branch in the workspace and is told not to push or open a
   pull request: cloud-agents does both at the end (decision 1). The instruction is a convenience, not the control:
   the control is that the agent's repository token is read-only (see "How the agent is kept from pushing" below).
4. Rangefinder writes the same `started`, `finished`, `failed` lines to the slice's note, with preset `cloud-agents`
   and the cloud-agents session id, and learns the run has ended by polling.
5. On `finished`, Rangefinder reads back the branch and commit count (from source control, not from the agent), the
   cloud-agents ledger entries (decisions, deviations, shortcuts, blockers) and whether the capture chain verifies.
   These appear on the task as **captured by the runner**, not verified: they show what happened, and the review of the pull
   request is still the check.
6. Rangefinder pushes nothing and merges nothing. cloud-agents pushes the `rf/` branch and opens a draft pull request
   when the run ends; a person reviews it, marks it ready and merges it with their own tools.

## Decisions for the author

Decision 1 is the author's ruling. Decisions 2 to 5 are recommendations the author found reasonable, not yet ruled
on one by one; each still needs its own review when built.

1. **Who pushes. Decided:** cloud-agents is a separate product from Rangefinder, so it may push and open pull
   requests, in draft by default. Rangefinder itself still never pushes, opens a pull request, moves a ticket,
   approves or merges, and its hand-off page would say so about itself. For a run started from a hand-off the branch
   is `rf/<ticket-key>-<slug>`. Restricting a run to `rf/*` cannot be done by the installation token (its repository
   list limits repositories, not branches) or by a check inside the runner (the agent holds the token). Sound options,
   to choose between: a GitHub ruleset or branch protection that denies the App everything outside `rf/*` (an
   operator setting that cloud-agents cannot check today, so a check would have to be built), or the agent holding no write token at all and cloud-agents
   pushing the `rf/` branch itself from the workspace when the run ends. Recommendation: the second, because it also
   makes the end-of-run draft pull request below one step in one place, with the ruleset as defence in depth (#1427). Recommendation for how the
   draft is guaranteed: the agent is told not to open the pull request, and cloud-agents opens it itself when the run
   ends, as a draft, from the branch the run pushed, through the per-run installation token (a token minted for that one step, with
   `pull_requests: write` and `contents: write` on the session's repositories only, and never held by the agent). Relying on the agent to choose draft would leave it
   unenforced, and today a runner's agent opens pull requests with whatever tool it has. The pull request is never
   marked ready, approved or merged by cloud-agents.
2. **Service credential.** cloud-agents today authenticates a browser session, the operator token, an organisation
   member, or an import token that works on no other route. A server-to-server caller needs a narrow credential.
   Proposal: an `rf_` token minted by an organisation owner or admin that may only create sessions and read the
   sessions it created, with an expiry, recorded in security events and covered by `docs/secret-rotation.md`.
   Rangefinder holds it in its own vault, never in the browser.
   Built (`docs/handoff-token.md`): the token ends with its minter's authority. It is refused (401, reason
   `minter_inactive`, not charged as a guess, reversible if the person is restored) once the person who minted it is no
   longer an active owner or admin of the organisation, and a user-scope freeze on that person stops its new sessions and
   runs. It is capped at 100 sessions created per token per 24 hours
   (`CLOUDAGENTS_HANDOFF_MAX_SESSIONS_PER_TOKEN_PER_DAY`). Rangefinder should treat a 401 as "ask for a new token", and a
   429 on create as "wait".
3. **Where Rangefinder may run it.** Hand-off refuses to start unless Rangefinder is loopback-only, because it starts
   an agent as whoever runs Rangefinder. A cloud hand-off acts as the organisation, so the loopback rule is the wrong
   lock. Recommendation: allow it on a shared server only with a signed-in person and the `rf_` token, and leave the
   local mode as it is.
4. **Proof status.** Recommendation: captured material is shown beside the slice as "captured by the runner", a third
   status next to "stand-in" and "real", and counts for nothing in the ready conditions. Only a person's answers to
   the tester's two questions do. cloud-agents side built: `GET /api/sessions/{id}/handoff-summary` carries the label
   explicitly (`proof.status` `captured_by_runner`, `verified: false`, `countsTowardReady: false`, constants rather than derived
   values), so Rangefinder does not have to infer it. The Rangefinder half (showing the third status and keeping it out of
   the ready conditions) is Rangefinder's to build.
5. **Which task becomes which session.** The book's task is one change reviewed and deployed alone, and a slice has
   several. Recommendation: one cloud-agents session per task, grouped in one cloud-agents space (shown as the slice)
   so the owner-approved plan, the contract between areas and the decision queue are shared. Rangefinder's approved
   plan could seed the space plan.

## How the agent is kept from pushing

"Never held by the agent" in decision 1 holds because of the following, each of which can be checked in the code or
through `GET /api/sessions/{id}/credential-grants`; none of it relies on the prompt.

1. **A read-only clone credential for these runs.** A run of a session started by an `rf_` token mints its repository
   token with `HandoffPush.runPermissionsJson` (`contents`, `pull_requests`, `checks` and `metadata` at `read`, no
   write permission) on the session's repository only. GitHub rejects a push or a pull request made with it by
   any tool (git, `gh`, an MCP server, `curl`). The run's grant row records the permissions.
2. **The vault token cannot stand in for it.** The owner of such a session is the synthetic `handoff:<token id>`, not
   a user, so it has no vault and a run's vault lookup is empty: when no GitHub App can mint (no App, no
   installation, an uncovered repository) the run has no repository credential at all, and the push step refuses
   rather than use any other token (`requireApp`). A token cannot set a session profile, so no profile grant can
   add one either.
3. **The renewal helper cannot widen it.** `RunnerBroker` renews with `HandoffPush.renewalPermissionsJson` of the
   permissions the run's base grant recorded: a read-only run is renewed read-only, and a recorded set it does not
   recognise narrows to read-only.
4. **The write token never reaches the agent.** The push token (`contents: write`, `pull_requests: write`) is minted
   for the end-of-run step only, after the run has ended, goes into a short-lived push container with the workspace
   mounted read-only, and is revoked when the step ends (`docs/runner-credentials.md` "Hand-off runs").

What is not controlled: the agent can still commit to the workspace, and a branch policy text that told it to push
would only waste turns (the hand-off branch policy tells it to commit and stay on the `rf/` branch). The
defence-in-depth ruleset of #1427 is an operator setting that cloud-agents cannot check.

## What would be built

Rangefinder: an `AgentDispatch` port beside `AgentRuntime`, an `adapter-dispatch-cloud-agents` adapter that must pass
the same contract tests as the in-memory one, a `handoff.mode` of `cloud`, and the third proof status. Every port
method that writes takes the signed-in person as `actor`, as its architecture requires.

cloud-agents: the `rf_` token and its route allowlist (built), an end-of-run push of the `rf/` branch and draft pull request (built, with a read-only agent token; the ruleset in #1427 stays as defence in depth), a
`draft` default for pull requests it opens (a per-profile setting, on unless an owner turns it off) with the
end-of-run opener described above, a
`GET /api/sessions/{id}/handoff-summary` (built) that returns the branch, whether it was pushed, the draft pull request, the commit count, the ledger summary and the chain
check in one bounded response, with the "captured by the runner" label on every response and a durable record of the push outcome (migration `0023`), shown only for the session's current run (`push.state` is `pending`, `in_progress`, `not_recorded` or `unknown` when the current run has no outcome, which a consumer must read as not pushed; the push is queued at run end and made by the operator-polled `drain-handoff-push` route, #1439), and tests for each. The credential and freeze rules do not loosen, but the end-of-run push and draft-PR step is a NEW credential
path, so it must be minted after `Freezes.gate`, go through `RunnerCredentials.selectCredentials`, be restricted to
the session's repositories, and be recorded as its own `run_credential_grants` row before it is used. It also needs a
section in `docs/runner-credentials.md` (#1429, #1433).

**Minting a token whose runs have a model key.** A run started by an `rf_` token has no vault, so for the agent to call its
model, an organisation owner or admin stores the organisation's key (`PUT /api/orgs/{id}/model-credentials/{name}`,
docs/org-model-credentials.md) and mints the token with the opt-in flag, which is fixed at mint:

```sh
curl -sS -X POST "$API/api/orgs/$ORG/handoff-tokens" -H "Authorization: Bearer $CALLER" \
  -H 'Content-Type: application/json' -d '{"label":"rangefinder","ttlDays":30,"useOrgModelCredentials":true}'
```

The agent then holds only a short-lived per-run token for the model proxy, never the key. Rangefinder should treat these
refusals of a send as final until the organisation is fixed, and match the body's `code`, not the wording: 409
`no_model_credential` (nothing stored for the session's harness), `model_proxy_not_configured`, `model_harness_unsupported`
(only `claude`, `gemini` and `antigravity` are routed), `model_harness_gated` (`antigravity` is off by default); 429
`throttled` (a daily run cap; retry later). The same `code` field is on the hand-off 401s (`handoff_token_expired`,
`handoff_token_revoked`, `handoff_minter_inactive`), the 403s (`handoff_route_not_allowed`, `frozen`) and the 429
`session_cap`.

## Not in scope

Rangefinder opening or approving a pull request, moving a ticket, merging, and any change to how Rangefinder reads
boards. cloud-agents marking a pull request ready, approving or merging it is also out of scope.
Rangefinder stays the place boards are read; the cloud-agents inbox is not a fourth board and should link to the
slice instead of repeating it.
