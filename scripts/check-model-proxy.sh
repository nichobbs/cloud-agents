#!/usr/bin/env bash
# Live check of the model proxy's front (docs/org-model-credentials.md section 2.11, deploy/model-proxy/Caddyfile).
#
# Needs a Docker daemon (images: caddy:2, python:3.12-alpine, curlimages/curl). No internet access and no real provider
# credential: the upstream is a stub that records what reaches it, and the key is a throwaway canary.
#
#   scripts/check-model-proxy.sh
#       Standalone (what CI runs). Runs the repo's Caddyfile on an INTERNAL "agent" network, with a contract stub of
#       `model-auth` (scripts/fake-model-auth.py) and the stub upstream (scripts/fake-model-upstream.py) on a second
#       network the agent is not on, and a client container on the agent network. It checks the Caddy file, not the
#       Lyric policy: tests/model_auth_tests.l and tests/model_auth_live_tests.l check the decisions against Postgres.
#
# It asserts:
#   1. a valid request reaches the upstream with the organisation's key in the provider's header and WITHOUT the
#      run's token, the agent's Host, X-Forwarded-*, Cookie or any agent-sent X-Model-Upstream-Key; the response
#      the agent sees holds neither the key nor the token;
#   2. revoked, expired, unknown and over-cap tokens are refused with the provider-shaped error body, with the
#      auth answer's status and retry headers, and nothing reaches the upstream;
#   3. a token revoked mid-run ends the run cleanly (the next request is refused, earlier ones went through);
#   4. server-sent events (a long one, and many requests in a row) arrive unbuffered;
#   5. a request body over the cap is refused with 413 before authorisation;
#   6. paths and headers outside the allowlist are refused, an agent-supplied Host or alternate-provider header
#      cannot redirect the upstream, and a redirect from the upstream is not followed;
#   6b. the header ALLOWLIST (#1471): each allowed header reaches the upstream with its value, a header the runner
#      invents (a billing project, a quota user, any x-goog-*, x-amz-* or custom header) does not, an allowed header the
#      runner did not send is not sent empty, and only the provider's own extra headers pass on its route;
#   7. HEAD /api/hello is answered locally, and an unreachable telemetry host (play.googleapis.com) does not
#      disturb the proxy;
#   8. the agent network cannot reach model-auth or the upstream at all;
#   9. the proxy's own log holds no header, token, key or query.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CADDY_IMAGE="${CADDY_IMAGE:-caddy:2}"
PY_IMAGE="${PY_IMAGE:-python:3.12-alpine}"
CURL_IMAGE="${CURL_IMAGE:-curlimages/curl:8.10.1}"
FRONT_SECRET="front-secret-for-the-check-0123456789abcdef"
CANARY="sk-ant-CANARY-$(date +%s)-do-not-leak"
while [ $# -gt 0 ]; do
  case "$1" in
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
done

FAILS=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; FAILS=$((FAILS + 1)); }
check() { # check "<description>" <command...>
  local d="$1"; shift
  if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi
}

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  echo "no reachable Docker daemon: this check needs one (see the header)" >&2
  exit 2
fi

SUFFIX="$$"
NET_AGENT="mp-agent-$SUFFIX"
NET_BACK="mp-back-$SUFFIX"
C_PROXY="mp-proxy-$SUFFIX"
C_AUTH="mp-auth-$SUFFIX"
C_UP="mp-up-$SUFFIX"
C_CLIENT="mp-client-$SUFFIX"
cleanup() {
  for c in "$C_CLIENT" "$C_PROXY" "$C_AUTH" "$C_UP"; do docker rm -f "$c" >/dev/null 2>&1; done
  for n in "$NET_AGENT" "$NET_BACK"; do docker network rm "$n" >/dev/null 2>&1; done
}
trap cleanup EXIT

docker network create --internal "$NET_AGENT" >/dev/null || exit 2
docker network create "$NET_BACK" >/dev/null || exit 2

docker run -d --name "$C_AUTH" --network "$NET_BACK" --network-alias model-auth \
  -v "$REPO_ROOT/scripts/fake-model-auth.py:/app/auth.py:ro" "$PY_IMAGE" \
  python3 /app/auth.py 8090 "$FRONT_SECRET" "$CANARY" >/dev/null || exit 2
docker run -d --name "$C_UP" --network "$NET_BACK" --network-alias upstream \
  -v "$REPO_ROOT/scripts/fake-model-upstream.py:/app/up.py:ro" "$PY_IMAGE" \
  python3 /app/up.py 9000 9001 "$CANARY" >/dev/null || exit 2

# The proxy: the repo's Caddyfile, unchanged, the same environment the compose file gives it.
PROXY_ENV=(-e "CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET=$FRONT_SECRET"
  -e "MODEL_PROXY_ANTHROPIC_UPSTREAM=http://upstream:9000" -e "MODEL_PROXY_GOOGLE_UPSTREAM=http://upstream:9000"
  -e "MODEL_PROXY_MAX_REQUEST_BYTES=1048576")
docker create --name "$C_PROXY" --network "$NET_BACK" --network-alias model-proxy "${PROXY_ENV[@]}" \
  -v "$REPO_ROOT/deploy/model-proxy/Caddyfile:/etc/caddy/Caddyfile:ro" "$CADDY_IMAGE" >/dev/null || exit 2
docker network connect --alias model-proxy "$NET_AGENT" "$C_PROXY" || exit 2
docker start "$C_PROXY" >/dev/null || exit 2
docker run -d --name "$C_CLIENT" --network "$NET_AGENT" --entrypoint sleep "$CURL_IMAGE" 600 >/dev/null || exit 2

up_ctl() { docker exec "$C_UP" python3 -c "import urllib.request,sys; print(urllib.request.urlopen(urllib.request.Request('http://127.0.0.1:9001/$1', method='$2')).read().decode())" 2>/dev/null; }
up_log() { up_ctl log GET; }
up_count() { up_log | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))'; }
up_reset() { up_ctl reset POST >/dev/null; }
# curl from the agent network: prints "<status>" on the first line then the response headers and body.
agent() { docker exec "$C_CLIENT" curl -sS -i --max-time 30 "$@" 2>&1; }
status_of() { head -n1 | awk '{print $2}'; }

# Wait for Caddy to come up (it answers 401 for no token once model-auth is reachable).
ready=""
for _ in $(seq 1 40); do
  code="$(agent http://model-proxy:8081/v1/messages -X POST -d '{}' | status_of)"
  [ -n "$code" ] && [ "$code" != "000" ] && { ready=1; break; }
  sleep 0.5
done
if [ -z "$ready" ]; then
  echo "the proxy did not come up:"; docker logs "$C_PROXY" 2>&1 | tail -20; exit 2
fi
up_reset

A=(-H "Authorization: Bearer mrt_valid" -H "content-type: application/json" -H "anthropic-version: 2023-06-01")
G=(-H "x-goog-api-key: mrt_valid" -H "content-type: application/json")

# 1. a valid request, and what the upstream sees ----------------------------------------------------------------
R="$(agent http://model-proxy:8081/v1/messages -X POST "${A[@]}" -H 'X-Model-Upstream-Key: agent-supplied' -H 'X-Forwarded-Host: evil.example' -d '{"model":"m"}')"
[ "$(printf '%s' "$R" | status_of)" = 200 ] && pass "valid anthropic request answered 200" || { fail "valid anthropic request answered 200"; printf '%s\n' "$R" | head -20; }
printf '%s' "$R" | grep -q 'STUB-OK' && pass "the upstream's body reaches the agent" || fail "the upstream's body reaches the agent"
printf '%s' "$R" | grep -qi "$CANARY" && fail "the agent's response holds the key" || pass "the agent's response holds no key"
printf '%s' "$R" | grep -qi 'mrt_valid' && fail "the agent's response holds the token" || pass "the agent's response holds no token"
L="$(up_log)"
lget() { printf '%s' "$L" | python3 -c "import json,sys; l=json.load(sys.stdin); e=l[$1]; h=e['headers']; print(h.get('$2','<absent>'))"; }
[ "$(printf '%s' "$L" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')" = 1 ] && pass "exactly one request reached the upstream" || fail "exactly one request reached the upstream"
[ "$(lget 0 x-api-key)" = "$CANARY" ] && pass "upstream saw the organisation's key in x-api-key" || fail "upstream saw the organisation's key in x-api-key (got $(lget 0 x-api-key))"
for h in authorization cookie x-forwarded-host x-forwarded-for x-forwarded-proto x-real-ip forwarded x-model-upstream-key proxy-authorization; do
  [ "$(lget 0 $h)" = "<absent>" ] && pass "upstream did not see $h" || fail "upstream saw $h: $(lget 0 $h)"
done
[ "$(lget 0 host)" = "upstream:9000" ] && pass "upstream saw its own Host" || fail "upstream saw its own Host (got $(lget 0 host))"
[ "$(lget 0 anthropic-version)" = "2023-06-01" ] && pass "harmless headers pass through" || fail "harmless headers pass through"

# 1b. Google: the key goes in x-goog-api-key
up_reset
R="$(agent 'http://model-proxy:8082/v1beta/models/gemini-x:generateContent' -X POST "${G[@]}" -d '{}')"
[ "$(printf '%s' "$R" | status_of)" = 200 ] && pass "valid google request answered 200" || fail "valid google request answered 200"
L="$(up_log)"
[ "$(lget 0 x-goog-api-key)" = "$CANARY" ] && pass "upstream saw the key in x-goog-api-key" || fail "upstream saw the key in x-goog-api-key"

# 2. refusals ----------------------------------------------------------------------------------------------------
up_reset
refused() { # refused <desc> <token> <status> <jsonfragment>
  local R; R="$(agent http://model-proxy:8081/v1/messages -X POST -H "Authorization: Bearer $2" -H 'content-type: application/json' -d '{}')"
  if [ "$(printf '%s' "$R" | status_of)" = "$3" ] && printf '%s' "$R" | grep -q "$4"; then pass "$1"; else fail "$1"; printf '%s\n' "$R" | head -12; fi
  printf '%s' "$R" | grep -qi "$CANARY" && fail "$1 leaks the key"
  return 0
}
refused "revoked token refused 403 with the Anthropic error shape" mrt_revoked 403 '"type": \?"error"'
refused "expired token refused 403" mrt_expired 403 '"permission_error"'
refused "unknown token refused 401" mrt_nobody 401 '"type": \?"error"'
refused "over-cap token refused 429" mrt_overcap 429 '"permission_error"'
R="$(agent http://model-proxy:8081/v1/messages -X POST -H 'Authorization: Bearer mrt_overcap' -d '{}')"
printf '%s' "$R" | grep -qi '^retry-after: 3600' && pass "retry-after passed through" || fail "retry-after passed through"
printf '%s' "$R" | grep -qi '^x-should-retry: false' && pass "x-should-retry passed through" || fail "x-should-retry passed through"
R="$(agent 'http://model-proxy:8082/v1beta/models/g:generateContent' -X POST -H 'x-goog-api-key: mrt_revoked' -d '{}')"
{ [ "$(printf '%s' "$R" | status_of)" = 403 ] && printf '%s' "$R" | grep -q '"status"'; } && pass "google refusal has the Google error shape" || fail "google refusal has the Google error shape"
R="$(agent http://model-proxy:8081/v1/messages -X POST -d '{}')"
[ "$(printf '%s' "$R" | status_of)" = 401 ] && pass "no token refused 401" || fail "no token refused 401"
[ "$(up_count)" = 0 ] && pass "no refused request reached the upstream" || fail "no refused request reached the upstream"

# 3. a mid-run revoke ---------------------------------------------------------------------------------------------
codes=""
for _ in 1 2 3 4 5; do codes="$codes $(agent http://model-proxy:8081/v1/messages -X POST -H 'Authorization: Bearer mrt_midrun' -d '{}' | status_of)"; done
[ "$codes" = " 200 200 200 403 403" ] && pass "a mid-run revoke ends the run cleanly ($codes )" || fail "a mid-run revoke ends the run cleanly (got:$codes)"
[ "$(up_count)" = 3 ] && pass "exactly the requests before the revoke reached the upstream" || fail "exactly the requests before the revoke reached the upstream"

# 4. streaming -----------------------------------------------------------------------------------------------------
up_reset
OUT="$(docker exec "$C_CLIENT" curl -sN --max-time 40 -o /tmp/sse -w '%{http_code} %{time_starttransfer} %{time_total}' \
  'http://model-proxy:8081/v1/messages?stub=stream:20:0.3' -X POST "${A[@]}" -d '{}' 2>&1)"
read -r code ttfb total <<<"$OUT"
events="$(docker exec "$C_CLIENT" grep -c '^event: ping' /tmp/sse 2>/dev/null)"
[ "$code" = 200 ] && [ "$events" = 20 ] && pass "a long SSE response arrives whole (20 events)" || fail "a long SSE response arrives whole ($OUT, $events events)"
python3 -c "import sys; sys.exit(0 if float('$ttfb') < 1.5 and float('$total') > 4.5 else 1)" && pass "SSE is not buffered (first byte ${ttfb}s, total ${total}s)" || fail "SSE is not buffered (first byte ${ttfb}s, total ${total}s)"
ok=0
for i in $(seq 1 25); do
  [ "$(agent http://model-proxy:8081/v1/messages -X POST "${A[@]}" -d "{\"turn\":$i}" | status_of)" = 200 ] && ok=$((ok + 1))
done
[ "$ok" = 25 ] && pass "25 requests in a row (a tool-using run) all pass" || fail "25 requests in a row all pass (got $ok)"

# 5. the body cap ---------------------------------------------------------------------------------------------------
up_reset
docker exec "$C_CLIENT" sh -c 'head -c 2097152 /dev/zero > /tmp/big'
R="$(agent http://model-proxy:8081/v1/messages -X POST "${A[@]}" --data-binary @/tmp/big)"
[ "$(printf '%s' "$R" | status_of)" = 413 ] && pass "a body over the cap is refused 413" || fail "a body over the cap is refused 413 ($(printf '%s' "$R" | status_of))"
[ "$(up_count)" = 0 ] && pass "the oversized body never reached the upstream" || fail "the oversized body never reached the upstream"

# 6. allowlists, Host, redirects ------------------------------------------------------------------------------------
up_reset
for path in /v1/organizations /v1/files /api/oauth/profile '/v1/messages/../models' /v1/other; do
  code="$(agent "http://model-proxy:8081$path" -X POST "${A[@]}" -d '{}' --path-as-is | status_of)"
  [ "$code" = 403 ] || [ "$code" = 404 ] && pass "path $path refused ($code)" || fail "path $path refused (got $code)"
done
code="$(agent http://model-proxy:8081/v1/messages -X POST "${A[@]}" -H 'x-api-key: agent-own-key' -d '{}' | status_of)"
[ "$code" = 403 ] && pass "an agent-supplied x-api-key is refused" || fail "an agent-supplied x-api-key is refused (got $code)"
code="$(agent http://model-proxy:8081/v1/messages -X POST "${A[@]}" -H 'x-goog-api-key: other' -d '{}' | status_of)"
[ "$code" = 403 ] && pass "an alternate-provider header is refused" || fail "an alternate-provider header is refused (got $code)"
[ "$(up_count)" = 0 ] && pass "no refused path or header reached the upstream" || fail "no refused path or header reached the upstream"
R="$(agent 'http://model-proxy:8081/v1/messages?stub=echo-key' -X POST "${A[@]}" -H 'Host: evil.example' -H 'X-Forwarded-Host: evil.example' -H 'Forwarded: host=evil.example' -d '{}')"
L="$(up_log)"
{ [ "$(lget 0 host)" = "upstream:9000" ] && [ "$(lget 0 x-api-key)" = "$CANARY" ]; } && pass "an agent-supplied Host cannot redirect the upstream" || fail "an agent-supplied Host cannot redirect the upstream"
R="$(agent 'http://model-proxy:8081/v1/messages?stub=redirect' -X POST "${A[@]}" -d '{}')"
[ "$(printf '%s' "$R" | status_of)" = 302 ] && pass "an upstream redirect is passed on, not followed" || fail "an upstream redirect is passed on, not followed"

# 6b. the header allowlist (#1471) -------------------------------------------------------------------------------------
# Every header Caddy is told to keep, with a distinct value; and headers it must not pass, none of which the stub
# `model-auth` refuses (it probes only the credential-bearing ones), so only the Caddyfile can stop them.
UNLISTED=(X-Goog-User-Project X-Goog-Quota-User X-Goog-Request-Reason X-Billing-Project X-Custom-Thing X-Stainless-Lang X-App
  X-Amz-Meta-Foo Anthropic-Version-Override Baggage Traceparent)
unlisted_args() { local out=() h; for h in "${UNLISTED[@]}"; do out+=(-H "$h: runner-$h"); done; printf '%s\0' "${out[@]}"; }
mapfile -d '' UNLISTED_ARGS < <(unlisted_args)
up_reset
R="$(agent http://model-proxy:8081/v1/messages -X POST "${A[@]}" "${UNLISTED_ARGS[@]}" -H 'Accept: application/json' -H 'Accept-Encoding: identity' \
  -H 'Accept-Language: en-AU' -H 'User-Agent: allowlist-check/1' -H 'anthropic-beta: beta-one,beta-two' -H 'x-goog-api-client: not-on-this-route' -d '{}')"
L="$(up_log)"
[ "$(printf '%s' "$R" | status_of)" = 200 ] && pass "a request with extra headers is answered 200" || fail "a request with extra headers is answered 200"
for pair in "accept=application/json" "accept-encoding=identity" "accept-language=en-AU" "user-agent=allowlist-check/1" \
  "content-type=application/json" "anthropic-version=2023-06-01" "anthropic-beta=beta-one,beta-two"; do
  n="${pair%%=*}"; v="${pair#*=}"
  [ "$(lget 0 "$n")" = "$v" ] && pass "allowed header $n reaches the anthropic upstream" || fail "allowed header $n reaches the anthropic upstream (got $(lget 0 "$n"))"
done
for h in "${UNLISTED[@]}" x-goog-api-client; do
  n="$(printf '%s' "$h" | tr 'A-Z' 'a-z')"
  [ "$(lget 0 "$n")" = "<absent>" ] && pass "unlisted header $n does not reach the anthropic upstream" || fail "unlisted header $n reached the anthropic upstream: $(lget 0 "$n")"
done
# Only the headers the runner sent are put back: none is sent empty.
up_reset
R="$(agent http://model-proxy:8081/v1/messages -X POST "${A[@]}" -d '{}')"
L="$(up_log)"
for n in anthropic-beta accept-language x-goog-api-client; do
  [ "$(lget 0 "$n")" = "<absent>" ] && pass "$n the runner did not send is not sent upstream" || fail "$n the runner did not send was sent upstream: '$(lget 0 "$n")'"
done
# The Google route has its own list.
up_reset
R="$(agent 'http://model-proxy:8082/v1beta/models/gemini-x:generateContent' -X POST "${G[@]}" "${UNLISTED_ARGS[@]}" -H 'x-goog-api-client: genai-js/1' \
  -H 'anthropic-beta: not-on-this-route' -H 'anthropic-version: 2023-06-01' -d '{}')"
L="$(up_log)"
[ "$(printf '%s' "$R" | status_of)" = 200 ] && pass "a google request with extra headers is answered 200" || fail "a google request with extra headers is answered 200"
[ "$(lget 0 x-goog-api-client)" = "genai-js/1" ] && pass "allowed header x-goog-api-client reaches the google upstream" || fail "allowed header x-goog-api-client reaches the google upstream"
[ "$(lget 0 x-goog-api-key)" = "$CANARY" ] && pass "the injected key is the google upstream's only credential" || fail "the injected key is the google upstream's only credential"
for n in anthropic-beta anthropic-version x-goog-user-project x-goog-quota-user x-goog-request-reason x-billing-project x-custom-thing x-app authorization; do
  [ "$(lget 0 "$n")" = "<absent>" ] && pass "$n does not reach the google upstream" || fail "$n reached the google upstream: $(lget 0 "$n")"
done

# 7. hello and telemetry ---------------------------------------------------------------------------------------------
up_reset
code="$(agent -I http://model-proxy:8081/api/hello | status_of)"
[ "$code" = 404 ] && [ "$(up_count)" = 0 ] && pass "HEAD /api/hello answered 404 locally" || fail "HEAD /api/hello answered 404 locally (got $code)"
if agent --max-time 6 https://play.googleapis.com/log -X POST -d '{}' | grep -q 'HTTP/'; then
  fail "play.googleapis.com is unreachable from the agent network"
else
  pass "play.googleapis.com is unreachable from the agent network (a harness must tolerate that)"
fi
[ "$(agent http://model-proxy:8081/v1/messages -X POST "${A[@]}" -d '{}' | status_of)" = 200 ] && pass "the proxy still serves after the blocked telemetry call" || fail "the proxy still serves after the blocked telemetry call"

# 8. isolation --------------------------------------------------------------------------------------------------------
for target in http://model-auth:8090/healthz http://upstream:9000/v1/messages http://upstream:9001/log; do
  if docker exec "$C_CLIENT" curl -s --max-time 4 "$target" >/dev/null 2>&1; then fail "the agent network reaches $target"; else pass "the agent network cannot reach $target"; fi
done
code="$(docker run --rm --network "$NET_BACK" "$CURL_IMAGE" -s -o /dev/null -w '%{http_code}' -H 'X-Model-Provider: anthropic' -H 'X-Front-Secret: wrong' -H 'X-Forwarded-Uri: /v1/messages' -H 'Authorization: Bearer mrt_valid' http://model-auth:8090/authorize)"
[ "$code" = 403 ] && pass "model-auth refuses a wrong front secret" || fail "model-auth refuses a wrong front secret (got $code)"

code="$(agent 'http://model-proxy:8081/v1/messages?beta=SENTINEL-QUERY' -X POST "${A[@]}" -d '{}' | status_of)"
[ "$code" = 200 ] && pass "a query string passes (the query allowlist is model-auth's)" || fail "a query string passes (got $code)"
code="$(agent http://model-proxy:8081/v1/messages -X POST "${A[@]}" -H 'Cookie: sid=1' -d '{}' | status_of)"
[ "$code" = 403 ] && pass "a cookie is refused" || fail "a cookie is refused (got $code)"

# 9. the proxy's own log ---------------------------------------------------------------------------------------------
LOGS="$(docker logs "$C_PROXY" 2>&1)"
printf '%s' "$LOGS" | grep -q '"request"' && pass "the proxy logs access lines" || fail "the proxy logs access lines"
for secret in SENTINEL-QUERY "$CANARY" mrt_valid mrt_revoked "$FRONT_SECRET" agent-supplied agent-own-key; do
  printf '%s' "$LOGS" | grep -q -- "$secret" && fail "the proxy log holds $secret" || pass "the proxy log holds no $secret"
done
printf '%s' "$LOGS" | grep -q '"headers"' && fail "the proxy log holds headers" || pass "the proxy log holds no headers"

echo
if [ "$FAILS" -eq 0 ]; then echo "model proxy check: all assertions passed"; else echo "model proxy check: $FAILS FAILED"; echo "--- proxy log tail ---"; echo "$LOGS" | tail -15; exit 1; fi
