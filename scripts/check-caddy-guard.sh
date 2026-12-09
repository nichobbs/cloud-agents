#!/usr/bin/env bash
# Live check that the public Caddy listener never serves /api/maintenance* (#1351).
#
# Validates deploy/Caddyfile and deploy/Caddyfile.coolify with `caddy validate`, then runs
# each (site address rewritten to plain :80) in front of stub upstreams named `api` and
# `frontend` that answer 200 "UPSTREAM" for every path, and asserts that every spelling of
# the maintenance prefix is answered 404 by Caddy itself and never reaches a stub. The paths
# include mixed case (Caddy's path matcher is case-insensitive, so Caddy refuses those too; the
# app's CloudAgents.Auth.isMaintenanceRoute is an exact, case-sensitive prefix match and does not
# treat a mixed-case path as a maintenance route at all, which tests/auth_tests.l pins; Caddy's
# guard is the layer that covers every spelling), double slashes, dot segments and percent-encoding.
#
# Needs a Docker daemon. Without one it skips (exit 0) on a developer machine, but FAILS when
# REQUIRE_DOCKER=1 or CI=true, so the CI job can never pass without having checked anything (#1413).
# The plain-HTTP rewrite of each Caddyfile is asserted too: the result must contain the `:80 {`
# site and no leftover `agent.example.com {` address, else the test would run a different config
# than the one deployed. CADDY_IMAGE overrides caddy:2.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CADDY_IMAGE="${CADDY_IMAGE:-caddy:2}"
STUB_IMAGE="${STUB_IMAGE:-busybox:1.36}"
CURL_IMAGE="${CURL_IMAGE:-curlimages/curl:8.10.1}"

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  if [ "${REQUIRE_DOCKER:-}" = "1" ] || [ "${CI:-}" = "true" ]; then
    echo "check-caddy-guard: Docker is required (REQUIRE_DOCKER=1 or CI=true) but not available" >&2
    exit 1
  fi
  echo "check-caddy-guard: Docker not available, skipping (set REQUIRE_DOCKER=1 to fail instead)" >&2
  exit 0
fi

SUF="$$"
NET="caddy-guard-$SUF"
WORK="$(mktemp -d)"
FAILS=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; FAILS=$((FAILS + 1)); }
cleanup() {
  docker rm -f "caddy-guard-api-$SUF" "caddy-guard-fe-$SUF" "caddy-guard-caddy-$SUF" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

docker network create "$NET" >/dev/null || exit 2
# A stub that answers every request, whatever the path, 200 "UPSTREAM", so a 404 below can only
# have come from Caddy's guard and not from the upstream. `nc -ll` keeps ONE listener open and forks
# a handler per connection (busybox's plain `nc -l` closes its socket after each connection, leaving
# a window with nothing listening in which a request is refused and Caddy answers 502, which made the
# controls and the "unexpected" branch flaky). The handler reads the request headers before it answers.
STUB_HANDLER='while IFS= read -r l; do [ "$l" = "$(printf "\r")" ] && break; done; printf "HTTP/1.1 200 OK\r\nContent-Length: 9\r\nConnection: close\r\n\r\nUPSTREAM\n"'
STUB_LOOP='exec nc -ll -p "$0" -e sh -c "$1"'
docker run -d --name "caddy-guard-api-$SUF" --network "$NET" --network-alias api \
  "$STUB_IMAGE" sh -c "$STUB_LOOP" 8080 "$STUB_HANDLER" >/dev/null || exit 2
docker run -d --name "caddy-guard-fe-$SUF" --network "$NET" --network-alias frontend \
  "$STUB_IMAGE" sh -c "$STUB_LOOP" 80 "$STUB_HANDLER" >/dev/null || exit 2

# Paths sent byte-for-byte (curl --path-as-is). Every one must be refused with a 404.
BLOCKED=(
  /api/maintenance
  /api/maintenance/
  /api/maintenance/x
  /api/maintenance/reap
  /API/MAINTENANCE/x
  /Api/Maintenance/x
  /api/Maintenance
  //api/maintenance/x
  /api//maintenance/x
  //api//maintenance//x
  /api/maintenancex
  /api/./maintenance/x
  /api/foo/../maintenance/x
  /api/%6Daintenance/x
  /api/maintenance%2Fx
)

req() { # <caddy container> <path> -> "<body> <status>"
  docker run --rm --network "$NET" "$CURL_IMAGE" -s --path-as-is -o - -w ' %{http_code}' "http://$1$2"
}

run_variant() {
  local name="$1" file="$2" cname="caddy-guard-caddy-$SUF" out p
  echo "== $name =="
  if docker run --rm -v "$file:/etc/caddy/Caddyfile:ro" "$CADDY_IMAGE" \
      caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
    pass "$name validates unmodified"
  else
    fail "$name does not validate"
  fi

  # Plain-HTTP copy: replace the public site address with :80 and disable auto https.
  sed -E 's/^agent\.example\.com \{/:80 {/' "$file" > "$WORK/Caddyfile.test"
  if ! grep -qE '^:80 \{' "$WORK/Caddyfile.test" || grep -qE '^agent\.example\.com \{' "$WORK/Caddyfile.test"; then
    fail "$name: the plain-HTTP rewrite did not produce a ':80 {' site (did the site address change?)"
    return
  fi
  if ! grep -q '^{' "$WORK/Caddyfile.test"; then
    { printf '{\n\tauto_https off\n}\n'; cat "$WORK/Caddyfile.test"; } > "$WORK/Caddyfile.t2"
    mv "$WORK/Caddyfile.t2" "$WORK/Caddyfile.test"
  fi
  docker rm -f "$cname" >/dev/null 2>&1
  if ! docker run -d --name "$cname" --network "$NET" -v "$WORK/Caddyfile.test:/etc/caddy/Caddyfile:ro" \
      "$CADDY_IMAGE" >/dev/null; then
    fail "$name: caddy did not start"
    return
  fi
  for _ in $(seq 1 30); do
    out="$(req "$cname" /)"
    case "$out" in *200) break ;; esac
    sleep 1
  done
  # Positive controls: ordinary routes reach the stubs, so a 404 below means the guard.
  out="$(req "$cname" /api/health)"
  case "$out" in *UPSTREAM*200) pass "control: /api/health reaches the API" ;; *) fail "control: /api/health -> $out" ;; esac
  out="$(req "$cname" /)"
  case "$out" in *UPSTREAM*200) pass "control: / reaches the frontend" ;; *) fail "control: / -> $out" ;; esac
  for p in "${BLOCKED[@]}"; do
    out="$(req "$cname" "$p")"
    case "$out" in
      *UPSTREAM*) fail "$name: $p REACHED an upstream ($out)" ;;
      *" 404") pass "$name: $p -> 404" ;;
      *) fail "$name: $p -> unexpected '$out'" ;;
    esac
  done
  docker rm -f "$cname" >/dev/null 2>&1
}

run_variant Caddyfile "$REPO_ROOT/deploy/Caddyfile"
run_variant Caddyfile.coolify "$REPO_ROOT/deploy/Caddyfile.coolify"

if [ "$FAILS" -eq 0 ]; then
  echo "all caddy guard checks passed"
else
  echo "$FAILS check(s) FAILED"
  exit 1
fi
