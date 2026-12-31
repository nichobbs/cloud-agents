# Spec: `session_events` store

Status: **Implemented.** Persistence half of the provenance-capture work
(Testamur §4.1 / ADR-0004; `docs/CAPABILITY_AUDIT.md` WP4). Follows the capture
core (`docs/capture-stream-json.md`) and the checkpoint bridge
(`docs/capture-checkpoint.md`).

## 1. Purpose and scope

`CloudAgents.Capture` parses a `claude -p --output-format stream-json` run into
hash-chained `CaptureEvent`s; `CloudAgents.CheckpointBridge` maps them to the
Testamur checkpoint format. Both are pure and in-memory. This work package makes
the captured chain **durable**: a `session_events` table plus append/read
Repository accessors, so a session's events survive the runner process and can
be re-read (and re-verified) later.

**In scope:** the `session_events` schema (SQLite-era migration `0030`; since phase 11 it lives in the `0001_baseline` Postgres migration, and `0030` is `0030_tenant_ingress_keys`), an idempotent
batch **append** of `CaptureEvent`s for a session, and a **read** of a session's
events with `seq` strictly greater than a cursor (oldest first) — the shape the
audit endpoint and the checkpoint bridge both consume.

**Out of scope / deferred:** the `GET /api/sessions/{id}/events?after=seq`
HTTP endpoint (the other half of the WP4 acceptance — it needs the running
`Lyric.Web` server to verify, so it lands as a follow-up on top of this store);
wiring the Docker runner to write these rows (needs a Docker host + the real
`claude` harness); and the graph handoff to the platform.

## 2. Schema (SQLite-era migration `0030_session_events`; now in `0001_baseline`)

```
CREATE TABLE IF NOT EXISTS session_events (
  session_id  TEXT NOT NULL,
  seq         TEXT NOT NULL,   -- CaptureEvent.seq, digits; ordered via CAST AS INTEGER
  event_type  TEXT NOT NULL,   -- verbatim "type" or "malformed"
  payload     TEXT NOT NULL,   -- the raw NDJSON line, verbatim
  prev_hash   TEXT NOT NULL,   -- chain links (CloudAgents.Capture)
  hash        TEXT NOT NULL,
  created_at  TEXT NOT NULL,   -- store-time stamp (audit only; not part of the chain)
  PRIMARY KEY (session_id, seq)
)
```

`seq` is stored as digit TEXT and compared with `CAST(seq AS INTEGER)` so it
orders numerically. It is **not** zero-padded — every query casts, so no
`padSeq` is needed (this differs from the `messages` table, which zero-pads).
The composite primary key `(session_id, seq)` both enforces
one row per event and serves the session-scoped, seq-ordered read (SQLite
builds the covering index), so no separate index is added. `created_at` is a
store-time value and is deliberately **not** part of the hash preimage (the
chain covers `prev_hash|seq|event_type|payload` only), so persisting never
invalidates a captured chain.

## 3. Accessors (`CloudAgents.Repository`)

- `appendSessionEvents(sessionId, events: slice[CaptureEvent]) -> Result[Int, DbError]`
  inserts a batch in **one transaction** (`executeTransaction`) — either the
  whole batch lands or none of it does, preserving chain contiguity. Inserts are
  `INSERT OR IGNORE` on `(session_id, seq)`, so re-appending an already-stored
  prefix that is byte-identical (a resumed/retried capture) is an idempotent
  no-op rather than a primary-key error. Returns the number of events
  *submitted* (`events.length`); because `INSERT OR IGNORE` skips a row already
  present, that is the submitted count, not necessarily the count newly
  inserted. **Conflict detection (#965):** before inserting, a single indexed
  range query fetches whatever is already stored across the incoming batch's
  seq span; if any already-stored `(session_id, seq)` carries a different
  `payload`/`hash` than the incoming event for that seq, the call returns
  `Err(ValidationFailed(...))` and inserts nothing — a content mismatch at an
  existing seq is a signal (a re-parse bug, or tamper/corruption), not a
  silent no-op.
- `sessionEventsAfterSeq(sessionId, afterSeq: String) -> Result[slice[CaptureEvent], DbError]`
  returns the session's events with `seq` strictly greater than `afterSeq`,
  oldest first — decoded back into `CaptureEvent`s so a reader can `verifyChain`
  them. `CaptureEvent` seq starts at **0**, so the empty cursor `""` maps to the
  sentinel `"-1"` (`seq > -1` includes event 0) — "from the beginning". `"0"` is
  a real `after=0` cursor and excludes the first event. `afterSeq` is compared as
  an integer, never interpolated as raw SQL (all values go through `sqlLiteral`).
- `latestSessionEventCursor(sessionId) -> Result[SessionEventCursor, DbError]`
  returns the hash-chain cursor `{ nextSeq: Long, lastHash: String }` a NEW run's
  capture must resume from: one past the session's highest stored `seq`, and that
  event's own `hash` (the `prevHash` the next captured event chains from).
  Defaults to `{ nextSeq: 0, lastHash: "" }` — the fresh-chain start — for a
  session with no captured events yet. A session accumulates events across
  *every* run against it (each run spawns its own container, whose own log
  starts at byte 0), so `docker_manager.l`'s `streamSessionMessage` seeds its
  local `nextSeq`/`lastHash` from this cursor at the start of every run rather
  than hardcoding `(0, "")`: doing the latter for a session's second or later
  run re-derives events at `seq` `0..` that collide with the *first* run's
  already-stored `0..`, and `appendSessionEvents`' conflict check (#965)
  correctly — but unhelpfully — rejects the whole batch as content-mismatched,
  silently dropping that run's capture provenance behind a WARNING log line.

Both `appendSessionEvents` and `sessionEventsAfterSeq` are parameterized through
`sqlLiteral` (single quotes doubled), so a payload full of JSON quotes/
apostrophes stores and round-trips verbatim.

## 4. Test strategy (two tiers, matching the repo)

- **Offline SQL-shape** (`tests/db_tests.l`, always run, no DB): the schema DDL
  names every column and the `(session_id, seq)` PK; the insert SQL is
  `INSERT OR IGNORE` and escapes a payload containing a `'`; the select SQL
  filters by `session_id`, compares `CAST(seq AS INTEGER)`, and orders ascending.
- **Live-SQLite round-trip** (`tests/session_events_tests.l`, gated on the native
  SQLite lib like the other live suites): parse a fixture stream-json chunk with
  `CloudAgents.Capture`, `appendSessionEvents`, then `sessionEventsAfterSeq("")`
  returns the same events (verbatim payloads, seq order) and they `verifyChain`;
  `sessionEventsAfterSeq` with a mid cursor returns only the tail; a second
  append of the same batch is an idempotent no-op (row count unchanged); a
  re-append of an existing seq with a different payload/hash returns
  `Err(ValidationFailed(...))` and leaves the stored row untouched (#965);
  `latestSessionEventCursor` defaults to `(0, "")` for an empty session and
  otherwise resumes one past the last stored seq with that event's own hash;
  and a second run's fixture, parsed with `parseStreamJson` seeded from that
  cursor rather than `(0, "")`, appends alongside a first run's events without
  conflicting them, with the whole two-run chain verifying from genesis.

## 5. Acceptance criteria

1. The schema (baseline migration) applies cleanly on a fresh DB (`initSchema`).
2. A captured batch appends and reads back verbatim, in seq order, and the
   read-back events `verifyChain` (live).
3. `sessionEventsAfterSeq` honors the cursor (strictly greater, oldest first).
4. Re-appending an already-stored, byte-identical prefix is an idempotent
   no-op (live).
5. Offline SQL-shape suite passes with no DB; payloads with quotes are safe.
6. Re-appending an existing seq with different content surfaces a typed
   `ValidationFailed` and does not overwrite the stored row (live, #965).
7. A session's second (and every later) run resumes the capture hash chain
   from `latestSessionEventCursor` instead of restarting at `(0, "")`, so its
   events append alongside an earlier run's without a spurious conflict, and
   the whole session's chain still `verifyChain`s from genesis (live).

## 6. Deferred (sequenced follow-ups)

`GET /api/sessions/{id}/events?after=seq` (endpoint half of WP4 acceptance);
runner wiring to write these rows; audit-row enrichment; graph handoff; NuGet
migration of the vendored checkpoint contract.
