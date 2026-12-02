#!/usr/bin/env bash
# Live check of the default-deny egress path (docs/egress-policy.md, #360).
#
# Needs a Docker daemon and, for the "allowed host passes" assertion, internet
# access. Two modes:
#
#   scripts/check-egress.sh
#       Standalone. Builds a throwaway INTERNAL network, runs the repo's squid
#       config + allowlist (deploy/egress/) as the proxy on it, and runs a client
#       container on that network. This is what CI runs.
#
#   scripts/check-egress.sh --live
#       Against a RUNNING compose stack: runs the client on the stack's restricted
#       network (CLOUD_AGENTS_RESTRICTED_NETWORK, default cloud-agents-egress) with
#       the stack's proxy (CLOUD_AGENTS_EGRESS_PROXY, default http://egress-proxy:3128).
#       Run it on the Docker host after `docker compose up`.
#
# It asserts, from a container with exactly the network a restricted agent gets:
#   1. an allowlisted host is reachable THROUGH the proxy;
#   2. an arbitrary host through the proxy is refused (403 on CONNECT);
#   3. the same arbitrary host and a bare IP with NO proxy cannot be reached at all
#      (the network is internal, so the proxy env vars are not what protects it);
#   4. a peer on the internal network (stands in for the callback API) is reachable
#      directly, as NO_PROXY makes it;
#   5. (standalone only) the proxy's access log recorded one allow and one deny line
#      for the destinations above, with the client address.
#
# Environment:
#   ALLOWED_URL    an allowlisted URL      (default https://api.github.com/)
#   DENIED_URL     a host NOT on the list  (default https://example.com/)
#   OFFLINE=1      skip assertion 1 (no internet access from this machine)
#   SQUID_IMAGE    the proxy image         (default: the tag in the compose files)
#   CURL_IMAGE     the client image        (default curlimages/curl:8.10.1)
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ALLOWED_URL="${ALLOWED_URL:-https://api.github.com/}"
DENIED_URL="${DENIED_URL:-https://example.com/}"
SQUID_IMAGE="${SQUID_IMAGE:-ubuntu/squid:6.6-24.04_beta}"
CURL_IMAGE="${CURL_IMAGE:-curlimages/curl:8.10.1}"
STUB_IMAGE="${STUB_IMAGE:-busybox:1.36}"
MODE=standalone
[ "${1:-}" = "--live" ] && MODE=live

FAILS=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; FAILS=$((FAILS + 1)); }

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  echo "no reachable Docker daemon: this check needs one (see the header)" >&2
  exit 2
fi

SUFFIX="$$"
NET_INTERNAL=""
NET_OUT=""
PROXY_CTR=""
STUB_CTR=""
cleanup() {
  [ -n "$STUB_CTR" ] && docker rm -f "$STUB_CTR" >/dev/null 2>&1
  if [ "$MODE" = standalone ]; then
    [ -n "$PROXY_CTR" ] && docker rm -f "$PROXY_CTR" >/dev/null 2>&1
    [ -n "$NET_INTERNAL" ] && docker network rm "$NET_INTERNAL" >/dev/null 2>&1
    [ -n "$NET_OUT" ] && docker network rm "$NET_OUT" >/dev/null 2>&1
  fi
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
  PROXY_CTR="egress-check-proxy-$SUFFIX"
  PROXY_URL="http://egress-proxy:3128"
  docker network create --internal "$NET_INTERNAL" >/dev/null || exit 2
  docker network create "$NET_OUT" >/dev/null || exit 2
  docker run -d --name "$PROXY_CTR" --network "$NET_INTERNAL" --network-alias egress-proxy \
    -v "$REPO_ROOT/deploy/egress/squid.conf:/etc/squid/squid.conf:ro" \
    -v "$REPO_ROOT/deploy/egress/allowed-domains.txt:/etc/squid/allowed-domains.txt:ro" \
    --entrypoint sh "$SQUID_IMAGE" -c \
    'touch /var/log/squid/egress.log && chown proxy:proxy /var/log/squid/egress.log && { tail -F /var/log/squid/egress.log & } && exec squid -N -f /etc/squid/squid.conf' >/dev/null || exit 2
  docker network connect "$NET_OUT" "$PROXY_CTR" || exit 2
  # Wait for squid to accept connections.
  for _ in $(seq 1 30); do
    docker exec "$PROXY_CTR" squid -k check -f /etc/squid/squid.conf >/dev/null 2>&1 && break
    sleep 1
  done
fi

# A stand-in for the callback API: a peer on the internal network reached directly.
STUB_CTR="egress-check-api-$SUFFIX"
docker run -d --name "$STUB_CTR" --network "$NET_INTERNAL" --network-alias egress-check-api \
  "$STUB_IMAGE" sh -c 'mkdir -p /www && echo callback-ok > /www/index.html && exec httpd -f -p 8080 -h /www' >/dev/null || exit 2
sleep 2

# Run curl in a client with the same environment a restricted agent gets.
client() {
  docker run --rm --network "$NET_INTERNAL" \
    -e HTTP_PROXY="$PROXY_URL" -e HTTPS_PROXY="$PROXY_URL" -e http_proxy="$PROXY_URL" -e https_proxy="$PROXY_URL" \
    -e NO_PROXY="egress-check-api,localhost,127.0.0.1" -e no_proxy="egress-check-api,localhost,127.0.0.1" \
    "$CURL_IMAGE" "$@"
}

echo "mode=$MODE network=$NET_INTERNAL proxy=$PROXY_URL"

# 1. An allowlisted host is reachable through the proxy.
if [ "${OFFLINE:-0}" = "1" ]; then
  echo "skip - allowlisted host through the proxy (OFFLINE=1)"
else
  CODE="$(client -sS -o /dev/null -w '%{http_code}' --max-time 20 "$ALLOWED_URL" 2>/tmp/egress-check-1.err)"
  if [ "$CODE" != "000" ] && [ -n "$CODE" ]; then pass "allowlisted $ALLOWED_URL reached through the proxy (HTTP $CODE)"; else fail "allowlisted $ALLOWED_URL NOT reachable through the proxy: $(cat /tmp/egress-check-1.err)"; fi
fi

# 2. An arbitrary host through the proxy is refused.
if client -sS -o /dev/null --max-time 20 "$DENIED_URL" 2>/tmp/egress-check-2.err; then
  fail "arbitrary host $DENIED_URL was reachable through the proxy"
else
  if grep -q "403" /tmp/egress-check-2.err; then pass "arbitrary host $DENIED_URL refused by the proxy (403)"; else fail "arbitrary host $DENIED_URL failed, but not with a proxy 403: $(cat /tmp/egress-check-2.err)"; fi
fi

# 3. Without the proxy there is no route out at all.
if client -sS -o /dev/null --noproxy '*' --max-time 8 "$DENIED_URL" 2>/dev/null; then
  fail "arbitrary host $DENIED_URL reachable DIRECTLY, bypassing the proxy"
else
  pass "arbitrary host $DENIED_URL unreachable without the proxy"
fi
if client -sS -o /dev/null --noproxy '*' --max-time 8 -k https://1.1.1.1/ 2>/dev/null; then
  fail "bare IP 1.1.1.1 reachable DIRECTLY, bypassing the proxy"
else
  pass "bare IP 1.1.1.1 unreachable without the proxy"
fi
if client -sS -o /dev/null --noproxy '*' --max-time 8 "${ALLOWED_URL}" 2>/dev/null; then
  fail "the allowlisted host is reachable directly: the network is not internal"
else
  pass "even the allowlisted host is unreachable without the proxy"
fi

# 4. A peer on the internal network (the callback API) is reachable directly.
if [ "$(client -sS --max-time 8 http://egress-check-api:8080/ 2>/dev/null)" = "callback-ok" ]; then
  pass "an internal peer (callback API stand-in) is reachable directly via NO_PROXY"
else
  fail "an internal peer is NOT reachable directly"
fi

# 5. The proxy logged an allow and a deny, with the client address.
if [ "$MODE" = standalone ]; then
  LOG="$(docker exec "$PROXY_CTR" cat /var/log/squid/egress.log 2>/dev/null)"
  DENIED_HOST="$(printf '%s' "$DENIED_URL" | sed -E 's#^[a-z]+://([^/:]+).*#\1#')"
  ALLOWED_HOST="$(printf '%s' "$ALLOWED_URL" | sed -E 's#^[a-z]+://([^/:]+).*#\1#')"
  echo "$LOG" | grep -q "decision=deny src=[0-9.]* .*host=$DENIED_HOST " && pass "access log has a deny line for $DENIED_HOST with a source address" || fail "access log has no deny line for $DENIED_HOST"
  if [ "${OFFLINE:-0}" != "1" ]; then
    echo "$LOG" | grep -q "decision=allow src=[0-9.]* .*host=$ALLOWED_HOST " && pass "access log has an allow line for $ALLOWED_HOST with a source address" || fail "access log has no allow line for $ALLOWED_HOST"
  fi
  echo "--- access log ---"
  echo "$LOG" | tail -n 12
fi

if [ "$FAILS" -gt 0 ]; then
  echo "$FAILS check(s) FAILED"
  exit 1
fi
echo "egress checks passed"
