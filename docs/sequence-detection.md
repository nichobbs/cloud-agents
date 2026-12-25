# Behaviour sequence detection

The design and its rationale are testamur's `docs/specs/sequence-detection.md` (ADR-0047, testamur#374). This page
records what is built here and what the spec left to the implementation.

It is **detection, not a control**: the rules read command strings and paths, and an agent that intends to evade them
can (variables, encoding, writing a script and running it, a second run). Egress policy, credential scoping and the kill
switch remain the controls.

## Built

`CloudAgents.Detect` (`src/detect/core.l`) is pure. `CloudAgents.Detect.Claude` adapts captured stream-json events; a
run from any other harness is `not_evaluated`, never clean. `CloudAgents.Detect.Shell` reads command text and
`CloudAgents.Detect.Destinations` is the checked-in destination class list (`feedVersion`).

Nothing calls it yet. The ledger entry (`source = detected`) and the runner wiring are the next work package, and
opt-in cancel the one after.

## Choices the spec did not fix

- A tool call is evaluated twice: when it is made (the rules about attempts: R1 outbound, R3, R4) and at its result
  (a credential read, R2, R5). Nothing is buffered, so there is no flush and any batching gives the same hits.
- A credential read counts unless it was denied. An R5 edit counts only when it succeeded.
- A denial is the harness's own "requested permissions" / "Permission to use" result, or a matching
  `permission_requests` row passed in by the caller.
- Templates (`*.example`, `*.sample`, `*.template`, `*.dist`) are not credential sources, although they match `.env*`.
- A command argument counts as a credential file only when it looks like a path (no space, `=` or `{`; a `/`, a `.`,
  or the name `credentials`), so `set-credentials` or a JSON body is not one.
- Work is bounded: 100,000 characters per command, 2,000 words per command, 50 credential reads in the window, 50 hits
  per rule (so one noisy rule cannot push out another). Past a bound, the rest is not read.
- R4 ignores a probe loop that only reaches loopback (waiting for a server).
- R1 ignores loopback and single-label hosts (container network names).
- R5 paths: `.github/workflows/`, `.github/actions/`, `.circleci/`, `.gitlab-ci.yml`, `Jenkinsfile`,
  `azure-pipelines.yml`, and any path segment whose stem is an auth, attestation or signing word. A directory is "named"
  when it appears in the prompt as a whole word.
