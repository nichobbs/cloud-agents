#!/usr/bin/env bash
# One-time cleanup (docs/runner-isolation.md): runner containers created before the Docker proxy
# carry no `cloud-agents.managed` label, so the proxy refuses to stop or remove them (403).
# This lists them on the Docker host and, with --yes, force-removes them.
#
# A "runner container" here is one started from one of the five runner images (the proxy's image
# allowlist, deploy/docker-proxy/policy.json) that lacks the label. Dry run by default. Run it on
# the Docker host as a user that can reach the socket; it never touches the proxy, the API, the
# database or any volume.
#
#   scripts/remove-unlabelled-runners.sh          # list only
#   scripts/remove-unlabelled-runners.sh --yes    # remove what was listed
set -euo pipefail
yes=0
case "${1:-}" in
    "") ;;
    --yes) yes=1 ;;
    *) echo "usage: $0 [--yes]" >&2; exit 2 ;;
esac
command -v docker >/dev/null 2>&1 || { echo "remove-unlabelled-runners: docker not found" >&2; exit 1; }

found=0
images="${RUNNER_IMAGES:-claude-code:base codex:base opencode:base gemini:base antigravity:base}"
while IFS=$'\t' read -r id name image; do
    [ -n "$id" ] || continue
    case " $images " in *" $image "*) ;; *) continue ;; esac
    label="$(docker inspect --format '{{index .Config.Labels "cloud-agents.managed"}}' -- "$id" 2>/dev/null || true)"
    [ "$label" = "1" ] && continue
    found=$((found + 1))
    if [ "$yes" -eq 1 ]; then
        echo "removing $name ($id)"
        docker rm -f -- "$id" >/dev/null
    else
        echo "would remove $name ($id)"
    fi
done < <(docker ps -a --no-trunc --format '{{.ID}}	{{.Names}}	{{.Image}}')

if [ "$found" -eq 0 ]; then
    echo "no unlabelled runner containers"
elif [ "$yes" -eq 0 ]; then
    echo "$found container(s) listed; re-run with --yes to remove them"
fi
