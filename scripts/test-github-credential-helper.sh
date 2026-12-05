#!/usr/bin/env bash
# Test of docker/github-credential-helper.sh (docs/runner-credentials.md "Renewal"), the git
# credential helper every runner entrypoint registers: a cached renewed token while it is valid
# past the safety margin, else the environment token while ITS expiry is past the margin, else
# a call to the API's callback endpoint (here a fake, scripts/fake-github-token-endpoint.py),
# else a fall back to GITHUB_TOKEN on any failure. Also: the cache is private (dir 0700, file
# 0600), `erase` drops it and keeps its message, a vault-token run (no expiry variable) never
# calls the API, a 409 is remembered, and parallel gets renew once. No Docker; needs python3,
# curl and jq (skips if one is missing).
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="$REPO_ROOT/docker/github-credential-helper.sh"
for tool in python3 curl jq; do
    command -v "$tool" >/dev/null 2>&1 || { echo "test-github-credential-helper: $tool not installed, skipping" >&2; exit 0; }
done

WORK="$(mktemp -d)"
STATE="$WORK/state"
mkdir -p "$STATE"
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
python3 "$REPO_ROOT/scripts/fake-github-token-endpoint.py" "$PORT" "$STATE" &
SERVER=$!
cleanup() { kill "$SERVER" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT
echo ok >"$STATE/mode"
for _ in $(seq 1 50); do
    curl -s -o /dev/null -X POST "http://127.0.0.1:$PORT/ping" 2>/dev/null && break
    sleep 0.1
done
: >"$STATE/requests"

fails=0
check() { local d="$1"; shift; if "$@"; then echo "ok   $d"; else echo "FAIL $d" >&2; fails=$((fails + 1)); fi; }
requests() { wc -l <"$STATE/requests" | tr -d ' '; }
reset() { rm -rf "$WORK/cache"; mkdir -p "$WORK/cache"; : >"$STATE/requests"; echo ok >"$STATE/mode"; }

NOW() { date +%s; }
# Run the helper with a given expiry (empty = variable unset) and API URL; password line only.
run() { # run OP EXPIRES [API_URL]
    local op="$1" exp="$2" api="${3:-http://127.0.0.1:$PORT}" ; shift 3 2>/dev/null || shift 2
    (
        unset CLOUD_AGENTS_GITHUB_TOKEN_EXPIRES_AT_EPOCH
        [ -z "$exp" ] || export CLOUD_AGENTS_GITHUB_TOKEN_EXPIRES_AT_EPOCH="$exp"
        export GITHUB_TOKEN=env-token CLOUD_AGENTS_CALLBACK_TOKEN=cb-secret CLOUD_AGENTS_API_URL="$api" SESSION_ID=sess1
        export CLOUD_AGENTS_TOKEN_CACHE_DIR="$WORK/cache"
        printf 'protocol=https\nhost=github.com\n\n' | "$HELPER" "$op" 2>"$WORK/stderr"
    )
}
password() { run get "$@" | sed -n 's/^password=//p'; }

reset
check "no expiry variable (vault token): env token, API never called" \
    bash -c "[ \"\$(unset CLOUD_AGENTS_GITHUB_TOKEN_EXPIRES_AT_EPOCH; GITHUB_TOKEN=env-token CLOUD_AGENTS_CALLBACK_TOKEN=x CLOUD_AGENTS_API_URL=http://127.0.0.1:$PORT SESSION_ID=s CLOUD_AGENTS_TOKEN_CACHE_DIR='$WORK/cache' '$HELPER' get </dev/null | sed -n 's/^password=//p')\" = env-token ] && [ \"\$(wc -l <'$STATE/requests' | tr -d ' ')\" = 0 ]"
out="$(run get "" | sed -n 's/^username=//p')"
check "username is x-access-token" test "$out" = x-access-token

reset
check "env token valid past the margin: env token, no API call" test "$(password $(( $(NOW) + 3600 )))" = env-token
check "...and no request was made" test "$(requests)" = 0

reset
check "env token inside the margin: a renewed token" test "$(password $(( $(NOW) + 100 )))" = renewed-1
check "the API was called once, on the right path, with the callback bearer" \
    test "$(cat "$STATE/requests")" = "/api/sessions/sess1/callbacks/github-token Bearer cb-secret"
check "cache directory is private (0700)" test "$(stat -c %a "$WORK/cache/.cloud-agents-github-token-$(id -u)")" = 700
check "cache file is private (0600) and ours" bash -c "[ \"\$(stat -c %a '$WORK/cache/.cloud-agents-github-token-$(id -u)/token')\" = 600 ] && [ -O '$WORK/cache/.cloud-agents-github-token-$(id -u)/token' ]"
check "a second get uses the cache" test "$(password $(( $(NOW) + 100 )))" = renewed-1
check "...without another request" test "$(requests)" = 1

# The cached token is itself inside the margin: renewed again.
cf="$WORK/cache/.cloud-agents-github-token-$(id -u)/token"
printf '%s\nrenewed-1\n' "$(( $(NOW) + 100 ))" >"$cf"
check "a cached token inside the margin is renewed" test "$(password $(( $(NOW) + 100 )))" = renewed-2
printf '%s\nrenewed-2\n' "$(( $(NOW) - 5 ))" >"$cf"
check "an expired cached token is renewed" test "$(password $(( $(NOW) - 50 )))" = renewed-3

# erase: drops the cache and says why.
run erase "$(( $(NOW) + 100 ))" >/dev/null || true
check "erase removes the cached token" test ! -e "$cf"
check "erase (renewal on) says the cached token was discarded" grep -q "cached renewed token was discarded" "$WORK/stderr"
run erase "" >/dev/null || true
check "erase (no renewal) keeps the original message" grep -q "is not renewed, so a long run fails with 401" "$WORK/stderr"

# Failures fall back to GITHUB_TOKEN, never print a token, and back off.
reset
echo 500 >"$STATE/mode"
check "API 500: falls back to the env token" test "$(password $(( $(NOW) + 100 )))" = env-token
check "...no token in the diagnostic" bash -c "! grep -q -e env-token -e cb-secret '$WORK/stderr'"
check "...one request made" test "$(requests)" = 1
echo ok >"$STATE/mode"
check "within the back-off no new request is made (env token)" test "$(password $(( $(NOW) + 100 )))" = env-token
check "...still one request" test "$(requests)" = 1

reset
echo 409 >"$STATE/mode"
check "API 409 (not renewable): env token" test "$(password $(( $(NOW) + 100 )))" = env-token
echo ok >"$STATE/mode"
password $(( $(NOW) + 100 )) >/dev/null
check "...exactly one request after two gets" test "$(requests)" = 1

reset
echo garbage >"$STATE/mode"
check "a 200 with an unusable body: env token" test "$(password $(( $(NOW) + 100 )))" = env-token
check "...and nothing cached" test ! -e "$cf"

reset
check "API unreachable: env token" test "$(password $(( $(NOW) + 100 )) http://127.0.0.1:9)" = env-token

reset
echo 429 >"$STATE/mode"
check "API 429: env token" test "$(password $(( $(NOW) + 100 )))" = env-token

# A planted symlink where the cache directory should be is refused: env token, no renewal written through it.
reset
mkdir -p "$WORK/elsewhere"
ln -s "$WORK/elsewhere" "$WORK/cache/.cloud-agents-github-token-$(id -u)"
check "a symlinked cache directory is refused: env token" test "$(password $(( $(NOW) + 100 )))" = env-token
check "...and nothing was written through it" test -z "$(ls -A "$WORK/elsewhere")"

# Parallel gets in one container renew once.
reset
pids=""
for i in 1 2 3 4 5; do password $(( $(NOW) + 100 )) >"$WORK/par.$i" & pids="$pids $!"; done
# shellcheck disable=SC2086
wait $pids
check "5 parallel gets make one request" test "$(requests)" = 1
check "...and all see the renewed token" bash -c "cat '$WORK'/par.* | sort -u | grep -qx renewed-1 && [ \"\$(cat '$WORK'/par.* | sort -u | wc -l | tr -d ' ')\" = 1 ]"

if [ "$fails" -gt 0 ]; then echo "test-github-credential-helper: $fails check(s) failed" >&2; exit 1; fi
echo "test-github-credential-helper: all checks passed"
