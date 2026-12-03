#!/usr/bin/env bash
# End-to-end check of feature spaces (docs/spaces.md) against a RUNNING local
# API backed by Postgres. No Docker host is needed: nothing here starts a run.
#
# Flow (each step asserts the HTTP status and the fields it relies on):
#   1. create a space (status planning, caller is owner)
#   2. plan gate: a non-planner session is refused 409 "space plan not approved"
#   3. save a plan draft, approve it (space becomes active); a second approval is 409
#   4. create a session in the space (area "backend")
#   5. TEST SCAFFOLDING: give that session a callback token (see below)
#   6. raise a contract_change proposal through the agent callback route with
#      that token (and see a wrong token refused 401)
#   7. decide it as owner: no reason is 400, approved with a reason succeeds, a
#      second decision is 409
#   8. assert the contract version went 0 -> 1 and that the agent sees it
#      through space_check_decisions
# Ends with the line `spaces: ok`; any failure prints `spaces: FAIL ...` to
# stderr and exits non-zero (set -euo pipefail).
#
# Environment:
#   SPACES_BASE_URL    API base URL (default http://127.0.0.1:${CLOUD_AGENTS_PORT:-8080})
#   SPACES_API_TOKEN   operator bearer (default $CLOUD_AGENTS_API_TOKEN). Leave both
#                      empty only when the server runs with no auth configured.
#   LYRIC_CONFIG_DB_CONNECTION_URL  cloudagents_app DSN, used by psql for the one
#                      scaffolding statement in step 5 (the same DSN the server uses)
#
# Test scaffolding (step 5): the callback token is minted by the runner when a
# run starts (`createRunnerContainer`), which needs a Docker host. Here we have
# none, so the script writes the SHA-256 of a token it chose into
# `session_routes.callback_token_hash` for the session it just created — exactly
# the column and hash (`CloudAgents.Auth.hashCallbackToken`, lowercase hex
# SHA-256) the server compares against, the same seeding scripts/e2e-http.sh
# does. No production check is weakened: the callback route still demands the
# bearer, and the script also proves a wrong token is refused.
#
# The rows it creates (a space, its session) are left behind with unique names;
# point it at a scratch database, never at one holding real data.
set -euo pipefail

BASE="${SPACES_BASE_URL:-http://127.0.0.1:${CLOUD_AGENTS_PORT:-8080}}"
TOKEN="${SPACES_API_TOKEN:-${CLOUD_AGENTS_API_TOKEN:-}}"

fail() {
  echo "spaces: FAIL $*" >&2
  exit 1
}

for tool in curl jq sha256sum psql; do
  command -v "$tool" >/dev/null || fail "'$tool' is not on PATH"
done
[ -n "${LYRIC_CONFIG_DB_CONNECTION_URL:-}" ] || fail "LYRIC_CONFIG_DB_CONNECTION_URL is not set (needed for the callback-token scaffolding in step 5)"

CODE=""
BODY=""
# call <method> <path> [json-body] [bearer-override]; sets CODE and BODY.
call() {
  local method="$1" path="$2" data="${3:-}" bearer="${4-$TOKEN}"
  local args=(-sS --connect-timeout 5 --max-time 30 -X "$method" -w $'\n%{http_code}')
  [ -n "$bearer" ] && args+=(-H "Authorization: Bearer ${bearer}")
  [ -n "$data" ] && args+=(-H "Content-Type: application/json" --data "$data")
  local out
  out=$(curl "${args[@]}" "${BASE}${path}" 2>&1) || fail "$method $path: could not reach ${BASE} (is the API running?): $out"
  CODE="${out##*$'\n'}"
  BODY="${out%$'\n'*}"
}

# expect <status> <what>: the last call must have answered <status>.
expect() {
  [ "$CODE" = "$1" ] || fail "$2: expected HTTP $1, got $CODE: $BODY"
  echo "ok   $2 (HTTP $CODE)"
}

# field <jq-filter> <what>: print a non-empty value from the last body.
field() {
  local v
  v=$(printf '%s' "$BODY" | jq -er "$1" 2>/dev/null) || fail "$2: no ${1} in: $BODY"
  printf '%s' "$v"
}

# assert_eq <got> <want> <what>
assert_eq() {
  [ "$1" = "$2" ] || fail "$3: expected '$2', got '$1'"
  echo "ok   $3 ($2)"
}

STAMP="$(date +%s)-$$"

call GET /api/health "" ""
expect 200 "health"

# 1. create a space
call POST /api/spaces "{\"name\":\"verify-spaces ${STAMP}\",\"sourceRef\":\"https://github.com/example/verify-spaces\"}"
expect 200 "create space"
SPACE=$(field .id "create space")
assert_eq "$(field .status 'space status')" planning "new space is in planning"
assert_eq "$(field .role 'creator role')" owner "creator is the owner"

# 2. the plan gate refuses a non-planner session while planning
SESSION_BODY='{"repoUrl":"https://github.com/example/verify-spaces.git","branch":"main","harness":"claude","model":"","spaceId":"'"$SPACE"'","area":"backend"}'
call POST /api/sessions "$SESSION_BODY"
expect 409 "plan gate refuses a backend session before approval"
case "$BODY" in *"space plan not approved"*) echo "ok   gate message is 'space plan not approved'" ;; *) fail "gate message: $BODY" ;; esac

# 3. save a draft plan, approve it
call POST "/api/spaces/${SPACE}/plan" '{"body":"Plan v1: add the widget API; backend owns /widgets."}'
expect 200 "save plan draft"
PLAN_VERSION=$(field .version "plan version")
call POST "/api/spaces/${SPACE}/plan/${PLAN_VERSION}/approve" ""
expect 200 "owner approves the plan"
call POST "/api/spaces/${SPACE}/plan/${PLAN_VERSION}/approve" ""
expect 409 "approving the same version twice is refused"
call GET "/api/spaces/${SPACE}"
expect 200 "get space"
assert_eq "$(field .status 'space status')" active "first plan approval moved the space to active"

# 4. create a session in the space (the gate now lets a normal area through)
call POST /api/sessions "$SESSION_BODY"
expect 200 "create a session in the space"
SESSION=$(field .sessionId "session id")
call GET "/api/spaces/${SPACE}/sessions"
expect 200 "list space sessions"
assert_eq "$(field '.sessions | length' 'attached sessions')" 1 "the session is attached"

# 5. TEST SCAFFOLDING: a callback token without a Docker host (see header)
CALLBACK_TOKEN="verify-spaces-token-${STAMP}"
TOKEN_HASH=$(printf '%s' "$CALLBACK_TOKEN" | sha256sum | cut -d' ' -f1)
UPDATED=$(psql "$LYRIC_CONFIG_DB_CONNECTION_URL" -X -q -At -v ON_ERROR_STOP=1 \
  -c "UPDATE session_routes SET callback_token_hash = '${TOKEN_HASH}' WHERE session_id = '${SESSION}' RETURNING session_id") \
  || fail "could not write the scaffolding callback token hash"
assert_eq "$UPDATED" "$SESSION" "scaffolding: callback token hash stored for the session"

# 6. the agent raises a contract proposal through the callback route
call POST "/api/sessions/${SESSION}/callbacks/space/propose" \
  '{"kind":"contract_change","title":"Add GET /widgets","detail":"Backend needs a list endpoint","optionsConsidered":["GET /widgets","GET /items"],"recommendation":"GET /widgets","proposedBody":"GET /widgets -> 200 {widgets:[...]}"}' \
  "wrong-${CALLBACK_TOKEN}"
expect 401 "callback with a wrong token is refused"
call POST "/api/sessions/${SESSION}/callbacks/space/propose" \
  '{"kind":"contract_change","title":"Add GET /widgets","detail":"Backend needs a list endpoint","optionsConsidered":["GET /widgets","GET /items"],"recommendation":"GET /widgets","proposedBody":"GET /widgets -> 200 {widgets:[...]}"}' \
  "$CALLBACK_TOKEN"
expect 200 "agent raises a contract_change proposal"
assert_eq "$(field .ok 'envelope ok')" true "callback envelope ok"
PROPOSAL=$(printf '%s' "$BODY" | jq -er '.reply | fromjson | .id') || fail "no proposal id in reply: $BODY"
assert_eq "$(printf '%s' "$BODY" | jq -er '.reply | fromjson | .status')" open "proposal is open"
call POST "/api/sessions/${SESSION}/callbacks/space/decide" '{}' "$CALLBACK_TOKEN"
expect 404 "agents have no decide operation"

call GET "/api/spaces/${SPACE}/contract"
expect 200 "contract before the decision"
assert_eq "$(field '.versions | length' 'contract versions')" 0 "no contract version yet"

call GET "/api/spaces/${SPACE}/needs-you"
expect 200 "needs-you"
assert_eq "$(printf '%s' "$BODY" | jq -er --arg id "$PROPOSAL" '[.items[] | select(.kind=="proposal" and .id==$id)] | length')" 1 "the open proposal is in needs-you"

# 7. the owner decides it
call POST "/api/spaces/${SPACE}/proposals/${PROPOSAL}/decide" '{"decision":"approved","reason":"   "}'
expect 400 "deciding without a reason is refused"
call POST "/api/spaces/${SPACE}/proposals/${PROPOSAL}/decide" '{"decision":"approved","reason":"Matches the plan; keep the list endpoint minimal."}'
expect 200 "owner approves the proposal with a reason"
assert_eq "$(field .status 'proposal status')" decided "proposal is decided"
assert_eq "$(field .reason 'stored reason')" "Matches the plan; keep the list endpoint minimal." "the reason is stored"
call POST "/api/spaces/${SPACE}/proposals/${PROPOSAL}/decide" '{"decision":"rejected","reason":"too late"}'
expect 409 "a second decision is refused"

# 8. the contract version incremented, and the agent can see it
call GET "/api/spaces/${SPACE}/contract"
expect 200 "contract after the decision"
assert_eq "$(field '.versions | length' 'contract versions')" 1 "exactly one contract version"
assert_eq "$(field .latest.version 'latest contract version')" 1 "contract version incremented 0 -> 1"
assert_eq "$(field .latest.proposalId 'contract proposal')" "$PROPOSAL" "the version records the proposal that produced it"
call POST "/api/sessions/${SESSION}/callbacks/space/check-decisions" '{"sinceVersion":0}' "$CALLBACK_TOKEN"
expect 200 "agent calls space_check_decisions"
assert_eq "$(printf '%s' "$BODY" | jq -er '.reply | fromjson | .contractVersion')" 1 "agent sees contract version 1"

echo "spaces: ok"
