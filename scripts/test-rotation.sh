#!/usr/bin/env bash
# End-to-end rotation test (docs/secret-rotation.md): start the built API against Postgres and rotate
# the operator token, the maintenance token and the vault key on the running service, asserting
# that both the old and the new value work during the overlap and that the old one stops working
# once the previous value is removed. No Docker is needed; the routes used never reach Docker.
#
# Assumes bin/CloudAgents.dll is built (scripts/build-full.sh). Environment:
#   LYRIC_CONFIG_DB_CONNECTION_URL     (required) cloudagents_app DSN
#   CLOUD_AGENTS_MIGRATE_DATABASE_URL  (optional) cloudagents_owner DSN; when set, --migrate runs first
# Needs psql, curl and dotnet on PATH. The rows it creates (a user with one vault credential) are
# removed on exit; point it at a scratch database, never at one holding real data.
#
# Exit 0 = every assertion passed.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$REPO_ROOT/bin/CloudAgents.dll"
PORT="${ROTATION_PORT:-18090}"
BASE="http://127.0.0.1:${PORT}"
for c in curl dotnet psql; do command -v "$c" >/dev/null || { echo "test-rotation: '$c' not on PATH" >&2; exit 1; }; done
[ -f "$OUT" ] || { echo "test-rotation: $OUT not found; run scripts/build-full.sh first" >&2; exit 1; }
[ -n "${LYRIC_CONFIG_DB_CONNECTION_URL:-}" ] || { echo "test-rotation: LYRIC_CONFIG_DB_CONNECTION_URL is not set" >&2; exit 1; }
PGURL="$LYRIC_CONFIG_DB_CONNECTION_URL"

b64key() { head -c 32 /dev/urandom | base64 | tr -d '\n'; }
hexval() { head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'; }

OP_A="op-a-$(hexval)"; OP_B="op-b-$(hexval)"
MT_A="mt-a-$(hexval)"; MT_B="mt-b-$(hexval)"
KEY_A="$(b64key)"; KEY_B="$(b64key)"
export LYRIC_CONFIG_WEB_SERVER_PORT="$PORT"

LOG="$(mktemp -t cloud-agents-rotation-XXXXXX)"
SERVER_PID=""
cleanup() {
  if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID" 2>/dev/null || true; wait "$SERVER_PID" 2>/dev/null || true; fi
  rm -f "$LOG"
}
trap cleanup EXIT

fails=0
ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1" >&2; fails=$((fails + 1)); }

# start_server VAR=VALUE... : a fresh server process with exactly these variables set (the rotation
# variables are cleared first so a previous run's values never leak in).
start_server() {
  if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID" 2>/dev/null || true; wait "$SERVER_PID" 2>/dev/null || true; fi
  (
    unset CLOUD_AGENTS_API_TOKEN CLOUD_AGENTS_API_TOKEN_PREVIOUS CLOUD_AGENTS_MAINTENANCE_TOKEN \
      CLOUD_AGENTS_MAINTENANCE_TOKEN_PREVIOUS ENCRYPTION_KEY ENCRYPTION_KEY_PREVIOUS
    for kv in "$@"; do export "$kv"; done
    exec dotnet "$OUT" --port "$PORT"
  ) >"$LOG" 2>&1 &
  SERVER_PID=$!
  for _ in $(seq 1 60); do
    kill -0 "$SERVER_PID" 2>/dev/null || { echo "server exited during startup" >&2; sed -e 's/^/  /' "$LOG" >&2; exit 1; }
    [ "$(curl -sS --max-time 5 -o /dev/null -w '%{http_code}' "$BASE/api/health" 2>/dev/null || echo 000)" = "200" ] && return 0
    sleep 1
  done
  echo "server did not become healthy" >&2; sed -e 's/^/  /' "$LOG" >&2; exit 1
}

# code <method> <path> <bearer> [body] : the HTTP status
code() {
  local args=(-sS --max-time 20 -o /dev/null -w '%{http_code}' -X "$1" -H "Authorization: Bearer $3")
  [ -n "${4:-}" ] && args+=(-H "Content-Type: application/json" --data "$4")
  curl "${args[@]}" "$BASE$2" 2>/dev/null || echo 000
}
expect() { # expect <desc> <want> <method> <path> <bearer> [body]
  local got; got="$(code "$3" "$4" "$5" "${6:-}")"
  if [ "$got" = "$2" ]; then ok "$1 (HTTP $got)"; else fail "$1: wanted HTTP $2, got $got"; fi
}
log_has() { grep -q -- "$1" "$LOG" && ok "log: $2" || fail "log lacks: $2"; }
log_lacks() { grep -q -- "$1" "$LOG" && fail "log must not contain: $2" || ok "log: no $2"; }

if [ -n "${CLOUD_AGENTS_MIGRATE_DATABASE_URL:-}" ]; then
  echo "==> applying migrations"
  dotnet "$OUT" --migrate
fi

# --reencrypt is global: values under keys this script does not know would make its exit codes
# meaningless. Refuse to run against a database that holds any (use a scratch database).
env ENCRYPTION_KEY="$KEY_A" dotnet "$OUT" --reencrypt --dry-run >"$LOG.pre" 2>&1 && pre=0 || pre=$?
if [ "$pre" != "0" ]; then
  echo "test-rotation: this database already holds encrypted values under other keys; run it on a scratch database" >&2
  sed -e 's/^/  /' "$LOG.pre" >&2
  rm -f "$LOG.pre"
  exit 1
fi
rm -f "$LOG.pre"

echo "==> phase 1: tokens A, vault key A"
start_server CLOUD_AGENTS_API_TOKEN="$OP_A" CLOUD_AGENTS_MAINTENANCE_TOKEN="$MT_A" ENCRYPTION_KEY="$KEY_A"
expect "operator A works"               200 GET  /api/sessions "$OP_A"
expect "operator B not yet valid"       401 GET  /api/sessions "$OP_B"
expect "maintenance A works"            200 POST /api/maintenance/membership-sync "$MT_A"
expect "maintenance B not yet valid"    401 POST /api/maintenance/membership-sync "$MT_B"
CRED="ROTATION_TEST_$(hexval | head -c 8)"
expect "store a vault credential under key A" 204 POST /api/credentials "$OP_A" "{\"name\":\"$CRED\",\"value\":\"rotation-test-secret\"}"
# The first 12 characters of the stored blob: `k1:<8 hex key id>`. Never the value.
blob_prefix() {
  PGOPTIONS="-c app.current_user=default" psql "$PGURL" -X -q -At -c "SELECT left(value_encrypted, 12) FROM credentials WHERE name = '$CRED'"
}
PFX_A="$(blob_prefix)"
case "$PFX_A" in k1:*) ok "the stored value is keyed ($PFX_A)";; *) fail "the stored value is not in the keyed format: $PFX_A";; esac

echo "==> phase 2: tokens B with A as previous, vault key B with A as previous"
start_server CLOUD_AGENTS_API_TOKEN="$OP_B" CLOUD_AGENTS_API_TOKEN_PREVIOUS="$OP_A" \
  CLOUD_AGENTS_MAINTENANCE_TOKEN="$MT_B" CLOUD_AGENTS_MAINTENANCE_TOKEN_PREVIOUS="$MT_A" \
  ENCRYPTION_KEY="$KEY_B" ENCRYPTION_KEY_PREVIOUS="$KEY_A"
log_has "CLOUD_AGENTS_API_TOKEN_PREVIOUS is set" "operator previous banner"
log_has "CLOUD_AGENTS_MAINTENANCE_TOKEN_PREVIOUS is set" "maintenance previous banner"
log_has "previous key id" "vault previous banner"
log_lacks "$OP_A" "the old operator token"
log_lacks "$MT_A" "the old maintenance token"
log_lacks "$KEY_A" "the old vault key"
expect "operator B works"               200 GET  /api/sessions "$OP_B"
expect "operator A still works (overlap)" 200 GET /api/sessions "$OP_A"
expect "maintenance B works"            200 POST /api/maintenance/membership-sync "$MT_B"
expect "maintenance A still works (overlap)" 200 POST /api/maintenance/membership-sync "$MT_A"
expect "previous maintenance token is no operator token" 401 GET /api/sessions "$MT_A"
expect "unknown token refused"          401 GET  /api/sessions "nope-$(hexval)"
events="$(curl -sS --max-time 20 -H "Authorization: Bearer $OP_B" "$BASE/api/security-events?limit=200" 2>/dev/null || true)"
case "$events" in *operator:previous*) ok "events say the previous operator token was used";; *) fail "no operator:previous event: $events";; esac
case "$events" in *maintenance:previous*) ok "events say the previous maintenance token was used";; *) fail "no maintenance:previous event";; esac
case "$events" in *"$OP_A"*|*"$MT_A"*) fail "an event contains a token value";; *) ok "no event contains a token value";; esac
expect "a credential written now is stored under key B" 204 POST /api/credentials "$OP_B" "{\"name\":\"${CRED}_NEW\",\"value\":\"new-secret\"}"

echo "==> phase 3: --reencrypt under key B (previous key A)"
env CLOUD_AGENTS_API_TOKEN="$OP_B" ENCRYPTION_KEY="$KEY_B" ENCRYPTION_KEY_PREVIOUS="$KEY_A" \
  dotnet "$OUT" --reencrypt --dry-run >"$LOG.dry" 2>&1 && fail "dry run with pending values should exit 1: $(cat "$LOG.dry")" || ok "--reencrypt --dry-run exits non-zero while values are pending"
grep -q "(previous)" "$LOG.dry" && ok "the dry run counts values under the previous key" || fail "dry run shows nothing under the previous key: $(cat "$LOG.dry")"
[ "$(blob_prefix)" = "$PFX_A" ] && ok "the dry run changed nothing" || fail "the dry run changed the stored value"
env ENCRYPTION_KEY="$KEY_B" ENCRYPTION_KEY_PREVIOUS="$KEY_A" dotnet "$OUT" --reencrypt >"$LOG.run" 2>&1 \
  && ok "--reencrypt exits 0" || fail "--reencrypt failed: $(cat "$LOG.run")"
grep -q "orphan check in docs/secret-rotation.md" "$LOG.run" && ok "it says the previous key can go" || fail "no all-clear: $(cat "$LOG.run")"
[ "$(blob_prefix)" != "$PFX_A" ] && ok "the stored value is now under another key id" || fail "the stored value was not rewritten"
env ENCRYPTION_KEY="$KEY_B" ENCRYPTION_KEY_PREVIOUS="$KEY_A" dotnet "$OUT" --reencrypt >"$LOG.run2" 2>&1 \
  && grep -q "rewritten: 0" "$LOG.run2" && ok "a second --reencrypt rewrites nothing" || fail "second run: $(cat "$LOG.run2")"
env ENCRYPTION_KEY="$KEY_A" dotnet "$OUT" --reencrypt --dry-run >"$LOG.refuse" 2>&1 && rc=0 || rc=$?
[ "$rc" = "2" ] && ok "with the wrong current key and no previous it refuses (exit 2)" || fail "expected exit 2, got $rc: $(cat "$LOG.refuse")"

echo "==> phase 4: previous values removed"
start_server CLOUD_AGENTS_API_TOKEN="$OP_B" CLOUD_AGENTS_MAINTENANCE_TOKEN="$MT_B" ENCRYPTION_KEY="$KEY_B"
log_lacks "PREVIOUS is set" "any previous banner"
expect "operator B works"               200 GET  /api/sessions "$OP_B"
expect "operator A refused"             401 GET  /api/sessions "$OP_A"
expect "maintenance B works"            200 POST /api/maintenance/membership-sync "$MT_B"
expect "maintenance A refused"          401 POST /api/maintenance/membership-sync "$MT_A"
env ENCRYPTION_KEY="$KEY_B" dotnet "$OUT" --reencrypt --dry-run >"$LOG.final" 2>&1 \
  && ok "with only key B every stored value reads and none is pending" || fail "final dry run: $(cat "$LOG.final")"
expect "cleanup: delete the test credential"     204 DELETE "/api/credentials/$CRED" "$OP_B"
expect "cleanup: delete the second test credential" 204 DELETE "/api/credentials/${CRED}_NEW" "$OP_B"
rm -f "$LOG".dry "$LOG".run "$LOG".run2 "$LOG".refuse "$LOG".final

if [ "$fails" -ne 0 ]; then
  echo "==> test-rotation: $fails assertion(s) failed" >&2
  sed -e 's/^/  /' "$LOG" | tail -40 >&2
  exit 1
fi
echo "==> test-rotation: all assertions passed"
