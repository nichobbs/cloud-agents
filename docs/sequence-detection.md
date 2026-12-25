# Behaviour sequence detection

The design and its rationale are testamur's `docs/specs/sequence-detection.md` (ADR-0047, testamur#374). This page
records what is built here and what the spec left to the implementation.

It is **detection, not a control**: the rules read command strings and paths, and an agent that intends to evade them
can (variables, encoding, writing a script and running it, a second run). Egress policy, credential scoping and the kill
switch remain the controls.

## Built

`CloudAgents.Detect` (`src/detect/core.l`) is pure. `CloudAgents.Detect.Claude` adapts captured stream-json events; a
run from any other harness is `not_evaluated`, never clean. `CloudAgents.Detect.Shell` reads command text and
`CloudAgents.Detect.Destinations` is the destination class list: testamur's `testamur-list/1` (testamur
`src/egress/feed.l`, change it there first) plus two local additions, gists as paste sites and the harness login and
installer endpoints, under `feed_version` `testamur-list/1+cloud-agents`.

These two additions are deliberate differences from testamur's list, kept for now:

- **Gists are paste sites** (`gist.github.com`, `gist.githubusercontent.com`). testamur classes them as source hosts, so
  R1 would miss a secret uploaded to one. This difference errs toward detection.
- **Harness login and installer endpoints are classified** (for example `claude.ai`, `oauth2.googleapis.com`,
  `sh.rustup.rs`). testamur leaves them unclassified, so R1 would fire on a harness's own login. This one errs away from
  false hits.

## In a run

`CloudAgents.Detect.Monitor` is called by the runner (`src/docker_manager.l`): per captured batch in the streaming
path, once over the whole output in the scheduled (no live client) path. Each hit is one ledger entry per
(run, rule, target) with `source = detected` (migration `0034`, `ledger_entries.detect_key`); a repeat updates its
count. The agent never sees these entries: not in `ledger_get_state`, not in the observer's window, not as a
`supersedes` target, and a review of one is not sent to it. Notes that nothing was checked (evaluation failed, timed out
with no output, a result not saved, an unreadable event) are severity `review`, so they reach the inbox. A harness with no adapter gets a "not evaluated" entry. A run that fails, times out or loses its client gets a
"partly evaluated" entry: output after the last batch read is not checked. Nothing here fails or stops a run.

## Opt-in cancel

Off by default. A profile names the rules that may cancel (`GET`/`POST /api/profiles/{pid}/detect-cancel`,
`{"rules":"R1,R3"}`, `profiles.detect_cancel_rules`, or the boxes in the profile form). Only the profile's owner can
change it; nothing in a repository and nothing an agent can call turns it on or off. No profile, an empty value or a
failed read all mean never cancel. A hit on a named rule while the run is in progress cancels that run only, the same
way the user's cancel does (never a freeze), and the hit's ledger entry says what happened. A profile with cancel rules
makes a scheduled run read its log every 5 seconds; a run is otherwise checked at its end. Containment is only as
timely as the log: what the agent did before the next read has already happened. An agent can also get ahead of it: a
log too large to fetch in 1.5 seconds, or one the runtime has rotated, stops mid-run reading. A hit seen only after the
run ended cannot cancel, and its entry says so. A cancel that fails is tried three times; the run keeps going and is not
reported as cancelled. Run the rules in report-only mode over
real sessions and read their hits before naming any here.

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
