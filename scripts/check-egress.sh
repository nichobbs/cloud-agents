#!/usr/bin/env bash
# Live check of the default-deny egress path (docs/egress-policy.md, #360).
#
# Needs a Docker daemon and, for the "allowed host passes" assertion, internet
# access. Two modes:
#
#   scripts/check-egress.sh
#       Standalone. Builds a throwaway INTERNAL network, runs the repo's squid
#       config + allowlist (deploy/egress/) as the proxy on it, the repo's callback
#       gateway Caddyfile in front of a stub API, and a client container on the
#       internal network. This is what CI runs.
#
#   scripts/check-egress.sh --live
#       Against a RUNNING compose stack: runs the client on the stack's restricted
#       network (CLOUD_AGENTS_RESTRICTED_NETWORK, default cloud-agents-egress) with
#       the stack's proxy (CLOUD_AGENTS_EGRESS_PROXY, default http://egress-proxy:3128).
#       Run it on the Docker host after `docker compose up`.
#
# From a container with exactly the network a restricted agent gets it asserts:
#   1. an allowlisted host is reachable THROUGH the proxy;
#   2. an arbitrary host, a bare IP (even one whose reverse DNS is allowlisted) and a
#      non-443 port on an allowed host are each refused by the proxy (403 on CONNECT);
#   3. with NO proxy the same destinations are unreachable (curl exit 6/7/28, never a
#      harness failure), and a random name does not resolve (DNS exfiltration);
#   4. every "unreachable" above has a positive control: a peer on the same network
#      answers directly, so a broken client or network cannot pass as "blocked";
#   5. (standalone) the callback gateway forwards a callback path, 404s the rest and
#      replaces a client-supplied X-Forwarded-For;
#   6. (standalone) the proxy's stdout log has the right allow/deny lines.
#
# Environment:
#   ALLOWED_URL    an allowlisted URL      (default https://api.github.com/)
#   DENIED_URL     a host NOT on the list  (default https://example.com/)
#   OFFLINE=1      skip assertion 1 (no internet access from this machine)
#   SQUID_IMAGE    the proxy image         (default: the tag in deploy/docker-compose.yml)
#   CURL_IMAGE     the client image        (default curlimages/curl:8.10.1)
#   CADDY_IMAGE    the gateway image       (default caddy:2)
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ALLOWED_URL="${ALLOWED_URL:-https://api.github.com/}"
DENIED_URL="${DENIED_URL:-https://example.com/}"
# One source for the proxy image: the compose default (check-compose-paths.sh keeps the two compose files equal).
DEFAULT_SQUID_IMAGE="$(sed -n 's/.*CLOUD_AGENTS_EGRESS_PROXY_IMAGE:-\([^}]*\)}.*/\1/p' "$REPO_ROOT/deploy/docker-compose.yml" | head -n1)"
SQUID_IMAGE="${SQUID_IMAGE:-$DEFAULT_SQUID_IMAGE}"
CURL_IMAGE="${CURL_IMAGE:-curlimages/curl:8.10.1}"
STUB_IMAGE="${STUB_IMAGE:-busybox:1.36}"
CADDY_IMAGE="${CADDY_IMAGE:-caddy:2}"
MODE=standalone
[ "${1:-}" = "--live" ] && MODE=live

FAILS=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; FAILS=$((FAILS + 1)); }

if [ -z "$SQUID_IMAGE" ]; then
  echo "could not read the proxy image default from deploy/docker-compose.yml" >&2
  exit 2
fi
if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  echo "no reachable Docker daemon: this check needs one (see the header)" >&2
  exit 2
fi

# start_proxy <CLOUD_AGENTS_NPM_PROXY_ONLY> [CLOUD_AGENTS_EGRESS_AUTH_SECRET]: the proxy with the compose files' own entrypoint and mounts.
start_proxy() {
  docker run -d --name "$PROXY_CTR" --network "$NET_INTERNAL" --network-alias egress-proxy \
    -e CLOUD_AGENTS_NPM_PROXY_ONLY="$1" \
    -e CLOUD_AGENTS_EGRESS_AUTH_SECRET="${2:-}" \
    -v "$REPO_ROOT/deploy/egress/run-auth.pl:/etc/squid/run-auth.pl:ro" \
    -v "$REPO_ROOT/deploy/egress/squid.conf:/etc/squid/squid.conf:ro" \
    -v "$REPO_ROOT/deploy/egress/allowed-domains.txt:/etc/squid/allowed-domains.txt:ro" \
    -v "$REPO_ROOT/deploy/egress/start.sh:/etc/squid/start.sh:ro" \
    --entrypoint sh "$SQUID_IMAGE" /etc/squid/start.sh >/dev/null || exit 2
  docker network connect "$NET_OUT" "$PROXY_CTR" || exit 2
  # Wait for the same healthcheck the compose file uses; a proxy that never becomes ready is a failure.
  local ready=0
  for _ in $(seq 1 30); do
    if docker exec "$PROXY_CTR" squid -k check -f /etc/squid/squid.conf >/dev/null 2>&1; then ready=1; break; fi
    sleep 1
  done
  if [ "$ready" != 1 ]; then
    echo "FAIL - the proxy never became ready (squid -k check kept failing); its output:" >&2
    docker logs "$PROXY_CTR" 2>&1 | tail -n 30 >&2
    exit 1
  fi
}

SUFFIX="$$"
NET_INTERNAL=""
NET_OUT=""
NET_BACK=""
PROXY_CTR=""
STUB_CTR=""
API_CTR=""
GW_CTR=""
ERR="$(mktemp)"
cleanup() {
  for c in "$STUB_CTR" "$API_CTR" "$GW_CTR"; do
    [ -n "$c" ] && docker rm -f "$c" >/dev/null 2>&1
  done
  if [ "$MODE" = standalone ]; then
    [ -n "$PROXY_CTR" ] && docker rm -f "$PROXY_CTR" >/dev/null 2>&1
    for n in "$NET_INTERNAL" "$NET_OUT" "$NET_BACK"; do
      [ -n "$n" ] && docker network rm "$n" >/dev/null 2>&1
    done
  fi
  rm -f "$ERR"
  return 0
}
trap cleanup EXIT

if [ "$MODE" = live ]; then
  NET_INTERNAL="${CLOUD_AGENTS_RESTRICTED_NETWORK:-cloud-agents-egress}"
  PROXY_URL="${CLOUD_AGENTS_EGRESS_PROXY:-http://egress-proxy:3128}"
  docker network inspect "$NET_INTERNAL" >/dev/null 2>&1 || { echo "network $NET_INTERNAL not found: is the stack up?" >&2; exit 2; }
  INTERNAL_FLAG="$(docker network inspect -f '{{.Internal}}' "$NET_INTERNAL")"
  [ "$INTERNAL_FLAG" = "true" ] && pass "network $NET_INTERNAL is internal" || fail "network $NET_INTERNAL is NOT internal: containers on it could bypass the proxy"
else
  NET_INTERNAL="egress-check-internal-$SUFFIX"
  NET_OUT="egress-check-out-$SUFFIX"
  NET_BACK="egress-check-back-$SUFFIX"
  PROXY_CTR="egress-check-proxy-$SUFFIX"
  PROXY_URL="http://egress-proxy:3128"
  docker network create --internal "$NET_INTERNAL" >/dev/null || exit 2
  docker network create "$NET_OUT" >/dev/null || exit 2
  docker network create --internal "$NET_BACK" >/dev/null || exit 2
  start_proxy ""
fi

# A peer on the internal network: the positive control for every "unreachable" assertion.
STUB_CTR="egress-check-peer-$SUFFIX"
docker run -d --name "$STUB_CTR" --network "$NET_INTERNAL" --network-alias egress-check-peer \
  "$STUB_IMAGE" sh -c 'mkdir -p /www && echo peer-ok > /www/index.html && exec httpd -f -p 8080 -h /www' >/dev/null || exit 2
sleep 2

# client <curl args>: curl in a client with the environment a restricted agent gets.
client() {
  docker run --rm --network "$NET_INTERNAL" \
    -e HTTP_PROXY="$PROXY_URL" -e HTTPS_PROXY="$PROXY_URL" -e http_proxy="$PROXY_URL" -e https_proxy="$PROXY_URL" \
    -e NO_PROXY="egress-check-peer,callback-gateway,localhost,127.0.0.1" -e no_proxy="egress-check-peer,callback-gateway,localhost,127.0.0.1" \
    "$CURL_IMAGE" "$@"
}

# blocked <label> <curl args>: passes only when curl itself ran and could not connect
# (6 resolve, 7 connect, 28 timeout). A docker failure (125/126/127) or any other exit is a
# harness error, not "blocked".
blocked() {
  local label="$1"; shift
  client -sS -o /dev/null --noproxy '*' --max-time 8 "$@" 2>"$ERR"
  local rc=$?
  case "$rc" in
    6|7|28) pass "$label (curl exit $rc)" ;;
    0) fail "$label: it was REACHABLE" ;;
    125|126|127) fail "$label: the client could not run (docker/curl exit $rc), so nothing was tested: $(cat "$ERR")" ;;
    *) fail "$label: unexpected curl exit $rc: $(cat "$ERR")" ;;
  esac
}

# refused <label> <curl args>: the proxy answered 403 to the CONNECT / request.
refused() {
  local label="$1"; shift
  client -sS -o /dev/null --max-time 20 "$@" 2>"$ERR"
  local rc=$?
  if [ "$rc" = 0 ]; then fail "$label: it was reachable through the proxy"
  elif grep -q "403" "$ERR"; then pass "$label (proxy 403)"
  else fail "$label: failed, but not with a proxy 403 (curl exit $rc): $(cat "$ERR")"; fi
}

echo "mode=$MODE network=$NET_INTERNAL proxy=$PROXY_URL image=$SQUID_IMAGE"

# A live stack with per-run authentication on refuses a client with no credential, so mint one.
if [ "$MODE" = live ] && [ -n "${CLOUD_AGENTS_EGRESS_AUTH_SECRET:-}" ]; then
  LIVE_REF="r1.check-egress.-1.$(($(date +%s) + 900))"
  LIVE_MAC="$(printf '%s' "cloudagents-egress:v1:$LIVE_REF" | openssl dgst -sha256 -hmac "$CLOUD_AGENTS_EGRESS_AUTH_SECRET" | sed 's/^.* //')"
  PROXY_URL="${PROXY_URL%%://*}://$LIVE_REF:$LIVE_MAC@${PROXY_URL#*://}"
fi

# Positive control: a peer on the network answers with NO proxy. Without this the
# "unreachable" assertions below could pass on a broken client or network.
if [ "$(client -sS --noproxy '*' --max-time 8 http://egress-check-peer:8080/ 2>/dev/null)" = "peer-ok" ]; then
  pass "control: a peer on the internal network is reachable directly (no proxy)"
else
  fail "control: a peer on the internal network is NOT reachable directly; the unreachable assertions below prove nothing"
fi

# 1. An allowlisted host is reachable through the proxy.
if [ "${OFFLINE:-0}" = "1" ]; then
  echo "skip - allowlisted host through the proxy (OFFLINE=1)"
else
  CODE="$(client -sS -o /dev/null -w '%{http_code}' --max-time 20 "$ALLOWED_URL" 2>"$ERR")"
  if [ -n "$CODE" ] && [ "$CODE" != "000" ]; then pass "allowlisted $ALLOWED_URL reached through the proxy (HTTP $CODE)"; else fail "allowlisted $ALLOWED_URL NOT reachable through the proxy: $(cat "$ERR")"; fi
fi

# 2. The proxy refuses everything off the list.
refused "arbitrary host $DENIED_URL refused" "$DENIED_URL"
refused "CONNECT to a bare IP refused (no reverse-DNS allowlist match)" -k https://1.1.1.1/
refused "CONNECT to an allowlisted host on a non-443 port refused" "$(printf '%s' "$ALLOWED_URL" | sed -E 's#^(https://[^/:]+).*#\1:8443/#')"

# 3. Without the proxy there is no route out at all.
blocked "arbitrary host $DENIED_URL unreachable without the proxy" "$DENIED_URL"
blocked "bare IP 1.1.1.1 unreachable without the proxy" -k https://1.1.1.1/
blocked "the allowlisted host is unreachable without the proxy" "$ALLOWED_URL"

# 3b. DNS exfiltration: a random name must not resolve, while the peer's name does (control).
RND="x$(date +%s)$$.example.com"
docker run --rm --network "$NET_INTERNAL" --entrypoint getent "$CURL_IMAGE" hosts egress-check-peer >/dev/null 2>&1 \
  && pass "control: an internal name resolves" || fail "control: an internal name does not resolve; the DNS assertion below proves nothing"
if docker run --rm --network "$NET_INTERNAL" --entrypoint getent "$CURL_IMAGE" hosts "$RND" >/dev/null 2>&1; then
  fail "an external name ($RND) RESOLVED: DNS is a covert channel"
else
  pass "an external name does not resolve from the restricted network"
fi

# 5 and 6 need containers this script starts itself.
if [ "$MODE" = standalone ]; then
  # The repo's callback gateway in front of a stub API. The API is reachable only from the gateway.
  API_CTR="egress-check-api-$SUFFIX"
  GW_CTR="egress-check-gw-$SUFFIX"
  docker run -d --name "$API_CTR" --network "$NET_BACK" --network-alias api "$STUB_IMAGE" sh -c \
    'mkdir -p /www/api/sessions/s1/callbacks /www/api/maintenance && echo callback-ok > /www/api/sessions/s1/callbacks/ping && echo maint > /www/api/maintenance/x && exec httpd -f -p 8080 -h /www' >/dev/null || exit 2
  docker run -d --name "$GW_CTR" --network "$NET_BACK" \
    -v "$REPO_ROOT/deploy/egress/callback-gateway.Caddyfile:/etc/caddy/Caddyfile:ro" "$CADDY_IMAGE" >/dev/null || exit 2
  docker network connect --alias callback-gateway "$NET_INTERNAL" "$GW_CTR" || exit 2
  sleep 3
  GW=http://callback-gateway:8080
  [ "$(client -sS --max-time 8 "$GW/api/sessions/s1/callbacks/ping" 2>/dev/null)" = "callback-ok" ] \
    && pass "gateway forwards a callback route to the API" || fail "gateway did not forward /api/sessions/s1/callbacks/ping"
  for path in /api/maintenance/x /api/sessions/s1/callbacks/answer /api/sessions/s1/callbacks/pending /api/sessions/s1/callbacks/../../../maintenance/x /; do
    code="$(client -sS -o /dev/null -w '%{http_code}' --path-as-is --max-time 8 "$GW$path" 2>/dev/null)"
    [ "$code" = 404 ] && pass "gateway answers 404 for $path" || fail "gateway answered $code (not 404) for $path"
  done
  # The API itself must not be reachable from the agent network at all.
  blocked "the API is not reachable from the agent network (name does not resolve)" http://api:8080/api/maintenance/x

  # 6. The proxy's stdout log: deny for the refused destinations, allow for the allowed one, with a source.
  sleep 1
  LOG="$(docker logs "$PROXY_CTR" 2>&1)"
  DENIED_HOST="$(printf '%s' "$DENIED_URL" | sed -E 's#^[a-z]+://([^/:]+).*#\1#')"
  ALLOWED_HOST="$(printf '%s' "$ALLOWED_URL" | sed -E 's#^[a-z]+://([^/:]+).*#\1#')"
  echo "$LOG" | grep -q "decision=deny src=[0-9.]* run=- .*host=$DENIED_HOST " && pass "log: deny line for $DENIED_HOST with a source address" || fail "log: no deny line for $DENIED_HOST"
  echo "$LOG" | grep -q "decision=deny src=[0-9.]* .*host=1.1.1.1 " && pass "log: deny line for the bare IP" || fail "log: no deny line for the bare IP"
  if [ "${OFFLINE:-0}" != "1" ]; then
    echo "$LOG" | grep -q "decision=allow src=[0-9.]* .*host=$ALLOWED_HOST " && pass "log: allow line for $ALLOWED_HOST with a source address" || fail "log: no allow line for $ALLOWED_HOST"
  fi
  echo "--- proxy log (tail) ---"
  echo "$LOG" | tail -n 12
fi

# 7. With CLOUD_AGENTS_NPM_PROXY_ONLY the public npm registry is refused although it is on the allowlist
# (docs/ingress-registry.md). The refusals need no internet: squid denies before it connects.
if [ "$MODE" = standalone ]; then
  if [ "${OFFLINE:-0}" != "1" ]; then
    CODE="$(client -sS -o /dev/null -w '%{http_code}' --max-time 20 https://registry.npmjs.org/ 2>"$ERR")"
    [ "$CODE" = 200 ] && pass "control: registry.npmjs.org is reachable with the switch off" || fail "control: registry.npmjs.org NOT reachable with the switch off (HTTP $CODE): $(cat "$ERR")"
  fi
  docker rm -f "$PROXY_CTR" >/dev/null 2>&1
  start_proxy 1
  for url in https://registry.npmjs.org/ https://registry.npmjs.org./ https://REGISTRY.NPMJS.ORG/ https://registry.npmjs.com/; do
    refused "npm proxy only: $url refused" "$url"
  done
  code="$(client -sS -o /dev/null -w '%{http_code}' --max-time 20 http://registry.npmjs.org/ 2>/dev/null)"
  [ "$code" = 403 ] && pass "npm proxy only: plain-http registry refused" || fail "npm proxy only: plain-http registry answered $code, not 403"
  if [ "${OFFLINE:-0}" != "1" ]; then
    CODE="$(client -sS -o /dev/null -w '%{http_code}' --max-time 20 "$ALLOWED_URL" 2>"$ERR")"
    if [ -n "$CODE" ] && [ "$CODE" != "000" ]; then pass "npm proxy only: $ALLOWED_URL still reached"; else fail "npm proxy only: $ALLOWED_URL NOT reachable: $(cat "$ERR")"; fi
  fi
fi

# 8. Per-run authentication (docs/egress-policy.md "Attribution"): without a valid credential every
# request is refused with 407; with one, the log names the run, for allowed and denied destinations.
if [ "$MODE" = standalone ]; then
  SECRET="check-egress-secret-0123456789abcdef"
  docker rm -f "$PROXY_CTR" >/dev/null 2>&1
  start_proxy "" "$SECRET"
  REF="r1.11111111-1111-1111-1111-111111111111.3.$(($(date +%s) + 600))"
  OTHER="r1.22222222-2222-2222-2222-222222222222.1.$(($(date +%s) + 600))"
  OLD="r1.11111111-1111-1111-1111-111111111111.3.1000000000"
  # The same function CloudAgents.EgressAuth.password computes.
  mac() { printf '%s' "cloudagents-egress:v1:$1" | openssl dgst -sha256 -hmac "$SECRET" | sed 's/^.* //'; }
  unauthorised() {
    local label="$1" proxy="$2"
    client -sS -o /dev/null --max-time 20 -x "$proxy" "$DENIED_URL" 2>"$ERR"
    local rc=$?
    if [ "$rc" != 0 ] && grep -q "407" "$ERR"; then pass "$label (proxy 407)"; else fail "$label: curl exit $rc: $(cat "$ERR")"; fi
  }
  unauthorised "no credential refused" "http://egress-proxy:3128"
  unauthorised "wrong password refused" "http://$REF:$(mac "$OTHER")@egress-proxy:3128"
  unauthorised "another run's password refused" "http://$OTHER:$(mac "$REF")@egress-proxy:3128"
  unauthorised "expired credential refused" "http://$OLD:$(mac "$OLD")@egress-proxy:3128"
  client -sS -o /dev/null --max-time 20 -x "http://$REF:$(mac "$REF")@egress-proxy:3128" "$DENIED_URL" 2>"$ERR"
  grep -q "403" "$ERR" && pass "with a credential a denied host is still refused (403)" || fail "with a credential: $(cat "$ERR")"
  client -sS -o /dev/null --max-time 20 -x "http://$REF:$(mac "$REF")@egress-proxy:3128" "${DENIED_URL%/}:8443/" 2>"$ERR"
  if [ "${OFFLINE:-0}" != "1" ]; then
    CODE="$(client -sS -o /dev/null -w '%{http_code}' --max-time 20 -x "http://$REF:$(mac "$REF")@egress-proxy:3128" "$ALLOWED_URL" 2>"$ERR")"
    if [ -n "$CODE" ] && [ "$CODE" != "000" ]; then pass "with a credential $ALLOWED_URL is reached"; else fail "with a credential $ALLOWED_URL NOT reached: $(cat "$ERR")"; fi
  fi
  # A forwarded request stays attributed whatever the origin answers, and a wrong password for a
  # user squid has cached names no run. Needs the internet (a real origin that answers an error).
  client -sS -o /dev/null --max-time 20 -x "http://$REF:wrong@egress-proxy:3128" "$DENIED_URL" 2>/dev/null
  if [ "${OFFLINE:-0}" != "1" ]; then
    client -sS -o /dev/null --max-time 20 -x "http://$REF:$(mac "$REF")@egress-proxy:3128" -X BOGUS http://github.com/ 2>/dev/null
  fi
  sleep 1
  LOG="$(docker logs "$PROXY_CTR" 2>&1)"
  echo "$LOG" | grep "status=407" | grep -q "run=r1" && fail "log: a 407 refusal names a run" || pass "log: no 407 refusal names a run"
  if [ "${OFFLINE:-0}" != "1" ]; then
    echo "$LOG" | grep "method=BOGUS" | grep -q "run=$REF " && pass "log: a forwarded request with an error status keeps its run" || fail "log: an origin error status dropped the run"
  fi
  DENIED_HOST="$(printf '%s' "$DENIED_URL" | sed -E 's#^[a-z]+://([^/:]+).*#\1#')"
  echo "$LOG" | grep -q "decision=deny src=[0-9.]* run=$REF .*host=$DENIED_HOST port=443 " && pass "log: the denied host names the run" || fail "log: no deny line naming the run"
  echo "$LOG" | grep -q "decision=deny src=[0-9.]* run=$REF .*host=$DENIED_HOST port=8443 " && pass "log: a refused port names the run too" || fail "log: the refused port is not attributed"
  if [ "${OFFLINE:-0}" != "1" ]; then
    echo "$LOG" | grep -q "decision=allow src=[0-9.]* run=$REF " && pass "log: the allowed host names the run" || fail "log: no allow line naming the run"
  fi
  echo "$LOG" | grep -q "run=$OTHER" && fail "log: a refused credential was recorded as that run" || pass "log: a refused credential names no run"
  echo "$LOG" | grep -q "$(mac "$REF")" && fail "log: the password appears in the log" || pass "log: no password in the log"
  # Revocation (docs/egress-policy.md "Revocation"): a listed credential is refused, the accepted-credential
  # cache notwithstanding; others are not.
  docker exec "$PROXY_CTR" sh -c "mkdir -p /var/lib/egress-revoked && echo '$REF' >/var/lib/egress-revoked/revoked && chmod 644 /var/lib/egress-revoked/revoked"
  sleep 3
  unauthorised "revoked credential refused" "http://$REF:$(mac "$REF")@egress-proxy:3128"
  client -sS -o /dev/null --max-time 20 -x "http://$OTHER:$(mac "$OTHER")@egress-proxy:3128" "$DENIED_URL" 2>"$ERR"
  grep -q "403" "$ERR" && pass "another credential still accepted" || fail "another credential refused: $(cat "$ERR")"
fi

if [ "$FAILS" -gt 0 ]; then
  echo "$FAILS check(s) FAILED"
  exit 1
fi
echo "egress checks passed"
