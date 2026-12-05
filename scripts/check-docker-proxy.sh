#!/usr/bin/env bash
# Live check of the Docker proxy and the runner isolation policy (docs/runner-isolation.md). Needs Docker;
# skips (exit 0) when there is none. It
#   1. runs the proxy's unit tests (no Docker);
#   2. builds the proxy image and a small runner-like test image whose entrypoint mirrors the Claude
#      runner's root prelude (chown, chmod, runuser to an unprivileged user);
#   3. starts the proxy as a container EXACTLY as the compose files do (non-root with the socket's group,
#      read-only, all capabilities dropped, no-new-privileges), in front of this host's dockerd;
#   4. runs deploy/docker-proxy/test_live.py against it: a runner-like create comes out with the
#      dropped capabilities, no-new-privileges, memory, PID and CPU limits and the label (read back with
#      `docker inspect`), start/wait/logs/stop/remove pass through, hostile creates (privileged, host binds,
#      docker.sock, a symlink planted in the attachments directory, host network and PID, extra capabilities, devices,
#      a foreign image) are refused and create nothing, the log driver and its size cap are forced, the rest of the daemon API is unreachable, a container the proxy did not label cannot be started or
#      removed, and the proxy runs unprivileged;
#      The shared `default` bridge is refused (named, empty or omitted; #1374) while the dedicated
#      full and restricted runner networks are accepted, a proxy still configured with `default` refuses to
#      start, and a container on a dedicated full network cannot reach a service on another network;
#   5. re-runs scripts/test-entrypoint-privsep.sh (the REAL docker/entrypoint.sh) under the policy's flags, the
#      empirical check that the capability set it grants is enough for the root prelude and the drop to the agent
#      user.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROXY_DIR="$REPO_ROOT/deploy/docker-proxy"

echo "== unit tests (no Docker) =="
(cd "$PROXY_DIR" && python3 -m unittest test_policy test_proxy)

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    echo "check-docker-proxy: Docker not available, skipping the live checks" >&2
    exit 0
fi

SUFFIX="$$"
PROXY_IMAGE="cloud-agents-docker-proxy:ci-$SUFFIX"
TEST_IMAGE="cloud-agents-proxy-test-runner:ci-$SUFFIX"
PROXY_NAME="ca-docker-proxy-ci-$SUFFIX"
PORT="${DOCKER_PROXY_CI_PORT:-12375}"
WORK="$(mktemp -d)"
RO_DIR="$WORK/attachments"
mkdir -p "$RO_DIR/s1"
ln -s / "$RO_DIR/evil"   # what a compromised API could plant: the daemon would follow it
chmod 755 "$WORK" "$RO_DIR" "$RO_DIR/s1"

cleanup() {
    docker rm -f "$PROXY_NAME" "${VICTIM_NAME:-}" >/dev/null 2>&1 || true
    docker network rm "${FULL_NET:-}" "${RESTRICTED_NET:-}" "${VICTIM_NET:-}" >/dev/null 2>&1 || true
    docker rmi -f "$PROXY_IMAGE" "$TEST_IMAGE" >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

echo "== build the proxy image =="
docker build -q -t "$PROXY_IMAGE" "$PROXY_DIR" >/dev/null

echo "== build the runner-like test image =="
cat > "$WORK/entry.sh" <<'ENTRY'
#!/bin/sh
# Mirrors docker/entrypoint.sh's root prelude: ownership and mode changes on a directory the agent user owns
# (CHOWN, DAC_OVERRIDE, FOWNER), then the drop to the agent user (SETUID, SETGID). The agent reports what it holds.
set -e
mkdir -p /workspace/.cfg
chown -R agent:agent /workspace /home/agent || true
chmod 700 /home/agent /workspace/.cfg
exec runuser -u agent -- sh -c 'printf "uid=%s capeff=%s nonewprivs=%s\n" "$(id -u)" "$(awk "/CapEff/ {print \$2}" /proc/self/status)" "$(awk "/NoNewPrivs/ {print \$2}" /proc/self/status)"'
ENTRY
cat > "$WORK/Dockerfile" <<'DOCKERFILE'
FROM debian:bookworm-slim
RUN useradd --uid 1000 --create-home --home-dir /home/agent agent
COPY entry.sh /usr/local/bin/entry.sh
RUN chmod +x /usr/local/bin/entry.sh
ENTRYPOINT ["/usr/local/bin/entry.sh"]
DOCKERFILE
docker build -q -t "$TEST_IMAGE" "$WORK" >/dev/null

echo "== the runner networks (the compose files' agent_egress and runner_full) =="
FULL_NET="ca-runner-full-ci-$SUFFIX"
RESTRICTED_NET="ca-egress-ci-$SUFFIX"
VICTIM_NET="ca-service-ci-$SUFFIX"
VICTIM_NAME="ca-victim-ci-$SUFFIX"
docker network create "$FULL_NET" >/dev/null                      # non-internal, like runner_full
docker network create --internal "$RESTRICTED_NET" >/dev/null     # internal, like agent_egress
docker network create "$VICTIM_NET" >/dev/null                    # where the API, postgres, the proxy live

echo "== a proxy whose env still lists the shared default bridge refuses to start, loudly (#1374) =="
if OUT="$(docker run --rm -e DOCKER_PROXY_ALLOWED_NETWORKS="default,none" -e DOCKER_PROXY_ALLOWED_IMAGES="$TEST_IMAGE" "$PROXY_IMAGE" 2>&1)"; then
    echo "the proxy started with DOCKER_PROXY_ALLOWED_NETWORKS=default,none" >&2; exit 1
fi
case "$OUT" in
    *"DOCKER_PROXY_ALLOWED_NETWORKS"*"CLOUD_AGENTS_FULL_NETWORK"*) echo "ok: refused with a message naming both variables" ;;
    *) echo "the refusal does not say what to change: $OUT" >&2; exit 1 ;;
esac

echo "== start the proxy as the compose files do =="
SOCKET_GID="$(stat -c %g /var/run/docker.sock)"
docker run -d --name "$PROXY_NAME" \
    --user 10002:10002 --group-add "$SOCKET_GID" \
    --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges:true \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v "$RO_DIR:$RO_DIR:ro" \
    -p "127.0.0.1:$PORT:2375" \
    -e DOCKER_PROXY_ALLOWED_IMAGES="$TEST_IMAGE" \
    -e DOCKER_PROXY_ALLOWED_NETWORKS="none,$RESTRICTED_NET,$FULL_NET" \
    -e DOCKER_PROXY_ALLOWED_HOST_RO_DIRS="$RO_DIR" \
    "$PROXY_IMAGE" >/dev/null
for _ in $(seq 1 30); do
    if python3 - "$PORT" <<'PY' 2>/dev/null
import http.client, sys
c = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=2)
c.request("GET", "/_ping")
sys.exit(0 if c.getresponse().status == 200 else 1)
PY
    then break; fi
    sleep 1
done
docker logs "$PROXY_NAME" 2>&1 | head -3

echo "== live checks through the proxy =="
(
    cd "$PROXY_DIR"
    DOCKER_PROXY_LIVE_URL="127.0.0.1:$PORT" \
    DOCKER_PROXY_LIVE_IMAGE="$TEST_IMAGE" \
    DOCKER_PROXY_LIVE_RO_DIR="$RO_DIR" \
    DOCKER_PROXY_LIVE_CONTAINER="$PROXY_NAME" \
    DOCKER_PROXY_LIVE_FULL_NETWORK="$FULL_NET" \
    DOCKER_PROXY_LIVE_RESTRICTED_NETWORK="$RESTRICTED_NET" \
        python3 -m unittest -v test_live
)

echo "== a runner on the full network has the internet's route but cannot reach a service on another network =="
# A service on its own network (standing for the API/postgres/proxy), a runner-like container on the
# dedicated full network: connecting to the service's address must fail (Docker keeps separate bridges apart).
docker run -d --name "$VICTIM_NAME" --network "$VICTIM_NET" --entrypoint python3 "$PROXY_IMAGE" -m http.server 8000 >/dev/null
VICTIM_IP="$(docker inspect -f "{{(index .NetworkSettings.Networks \"$VICTIM_NET\").IPAddress}}" "$VICTIM_NAME")"
sleep 2
if ! docker run --rm --network "$VICTIM_NET" --entrypoint bash "$TEST_IMAGE" -c "exec 3<>/dev/tcp/$VICTIM_IP/8000" 2>/dev/null; then
    echo "the control (a container on the service's own network) could not reach it either: the check proves nothing" >&2; exit 1
fi
if docker run --rm --network "$FULL_NET" --entrypoint bash "$TEST_IMAGE" -c "exec 3<>/dev/tcp/$VICTIM_IP/8000" 2>/dev/null; then
    echo "a runner on the full network reached a service on another network ($VICTIM_IP)" >&2; exit 1
fi
echo "ok: reachable from its own network, unreachable from $FULL_NET"

echo "== the real entrypoint's privilege drop under the policy's flags =="
PRIVSEP_RUN_FLAGS="--cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER --cap-add SETUID --cap-add SETGID --security-opt no-new-privileges:true --pids-limit 512 --memory 4g --memory-swap 4g --cpus 2" \
    "$REPO_ROOT/scripts/test-entrypoint-privsep.sh"

echo "check-docker-proxy: OK"
