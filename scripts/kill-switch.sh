#!/usr/bin/env bash
# Operator helper for the kill switch (docs/kill-switch.md). Calls the API with the
# operator token; nothing here needs Docker.
#
#   scripts/kill-switch.sh status
#   scripts/kill-switch.sh freeze global  "reason"
#   scripts/kill-switch.sh freeze tenant  <tenant-id> "reason"
#   scripts/kill-switch.sh freeze user    <user-id> [<tenant-id>] -- "reason"
#   scripts/kill-switch.sh unfreeze global
#   scripts/kill-switch.sh unfreeze tenant <tenant-id>
#   scripts/kill-switch.sh unfreeze user   <user-id> [<tenant-id>]
#
# Environment: CLOUD_AGENTS_API_URL (default http://localhost:8080) and
# CLOUD_AGENTS_API_TOKEN (the operator token; required).
set -euo pipefail

API="${CLOUD_AGENTS_API_URL:-http://localhost:8080}"
: "${CLOUD_AGENTS_API_TOKEN:?set CLOUD_AGENTS_API_TOKEN to the operator token}"

json_escape() { python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1"; }

call() { # method path [body]
  curl -fsS -X "$1" -H "Authorization: Bearer $CLOUD_AGENTS_API_TOKEN" -H 'Content-Type: application/json' \
    ${3:+--data "$3"} "$API$2"
  echo
}

action="${1:-}"
case "$action" in
  status)
    call GET /api/admin/freeze
    ;;
  freeze | unfreeze)
    scope="${2:?scope: global, tenant or user}"
    tenant=""; user=""; reason=""
    case "$scope" in
      global) reason="${3:-}" ;;
      tenant) tenant="${3:?tenant id required}"; reason="${4:-}" ;;
      user)
        user="${3:?user id required}"
        shift 3
        if [ "${1:-}" != "--" ] && [ -n "${1:-}" ]; then tenant="$1"; shift; fi
        if [ "${1:-}" = "--" ]; then shift; fi
        reason="${1:-}"
        ;;
      *) echo "unknown scope: $scope" >&2; exit 2 ;;
    esac
    body="{\"scope\":$(json_escape "$scope"),\"tenantId\":$(json_escape "$tenant"),\"userId\":$(json_escape "$user"),\"reason\":$(json_escape "$reason")}"
    call POST "/api/admin/$action" "$body"
    ;;
  *)
    sed -n '2,15p' "$0" >&2
    exit 2
    ;;
esac
