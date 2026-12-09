# Cloud hand-off from Rangefinder (design)

Status: design for review. Nothing here is built. Rangefinder is the author's lens over a delivery team's tracker and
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
   grants, the freeze gate). The agent works on the `rf/...` branch and is not given permission to open or merge a
   pull request.
4. Rangefinder writes the same `started`, `finished`, `failed` lines to the slice's note, with preset `cloud-agents`
   and the cloud-agents session id, and learns the run has ended by polling.
5. On `finished`, Rangefinder reads back the branch and commit count (from source control, not from the agent), the
   cloud-agents ledger entries (decisions, deviations, shortcuts, blockers) and whether the capture chain verifies.
   These appear on the task as **captured, not verified**: they show what happened, and the review of the pull
   request is still the check.
6. Rangefinder pushes nothing and merges nothing. A person opens the pull request with their own tools, as today.

## Decisions for the author

1. **Who pushes.** Rangefinder's rule is that nothing it does pushes. A cloud runner has to push the `rf/` branch for
   the work to leave the container. Recommendation: the runner pushes only to branches matching `rf/*` (enforced by
   the per-run installation token's repository list plus a branch-name check in the runner), never to a default or
   protected branch, and Rangefinder still opens no pull request. Rangefinder's hand-off page would then say
   "Rangefinder never pushes; the runner pushes one `rf/` branch".
2. **Service credential.** cloud-agents today authenticates a browser session, the operator token, an organisation
   member, or an import token that works on no other route. A server-to-server caller needs a narrow credential.
   Proposal: an `rf_` token minted by an organisation owner or admin that may only create sessions and read the
   sessions it created, with an expiry, recorded in security events and covered by `docs/secret-rotation.md`.
   Rangefinder holds it in its own vault, never in the browser.
3. **Where Rangefinder may run it.** Hand-off refuses to start unless Rangefinder is loopback-only, because it starts
   an agent as whoever runs Rangefinder. A cloud hand-off acts as the organisation, so the loopback rule is the wrong
   lock. Recommendation: allow it on a shared server only with a signed-in person and the `rf_` token, and leave the
   local mode as it is.
4. **Proof status.** Recommendation: captured material is shown beside the slice as "captured by the runner", a third
   status next to "stand-in" and "real", and counts for nothing in the ready conditions. Only a person's answers to
   the tester's two questions do.
5. **Which task becomes which session.** The book's task is one change reviewed and deployed alone, and a slice has
   several. Recommendation: one cloud-agents session per task, grouped in one cloud-agents space (shown as the slice)
   so the owner-approved plan, the contract between areas and the decision queue are shared. Rangefinder's approved
   plan could seed the space plan.

## What would be built

Rangefinder: an `AgentDispatch` port beside `AgentRuntime`, an `adapter-dispatch-cloud-agents` adapter that must pass
the same contract tests as the in-memory one, a `handoff.mode` of `cloud`, and the third proof status. Every port
method that writes takes the signed-in person as `actor`, as its architecture requires.

cloud-agents: the `rf_` token and its route allowlist, a branch-name restriction for runs started with one, a
`GET /api/sessions/{id}/handoff-summary` that returns the branch, the commit count, the ledger summary and the chain
check in one bounded response, and tests for each. No change to the credential or freeze rules: every run still goes
through `RunnerCredentials.selectCredentials`, `Freezes.gate` and `run_credential_grants`.

## Not in scope

Opening or approving a pull request, moving a ticket, merging, and any change to how Rangefinder reads boards.
Rangefinder stays the place boards are read; the cloud-agents inbox is not a fourth board and should link to the
slice instead of repeating it.
