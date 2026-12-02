#!/usr/bin/env bash
# Kill switch WITHOUT the API (docs/kill-switch.md "When the API cannot be used"):
# for an API that is down, or a deployment in open mode (no operator token, so the
# freeze routes refuse everyone). Run it on the Docker host as a Postgres role that
# bypasses row-level security (the superuser). It does what the API's freeze does,
# in the same order: records the freeze, invalidates callback tokens, sets the
# cancel marker on every running session, and prints the containers to remove.
#
#   DATABASE_URL=postgres://postgres@localhost/cloudagents scripts/kill-switch-db.sh freeze [reason]
#   DATABASE_URL=...                                      scripts/kill-switch-db.sh unfreeze
#   DATABASE_URL=...                                      scripts/kill-switch-db.sh containers
#
# Only the global scope is offered; for one tenant, edit the WHERE clauses. It does
# NOT stop containers (nothing here talks to Docker): run the printed
# `docker rm -f` line, and for sessions listed without a container id look on the
# host: docker ps --filter volume=session-<user>-<session>-workspace
set -euo pipefail
: "${DATABASE_URL:?set DATABASE_URL to a superuser (RLS-bypassing) DSN}"
action="${1:-}"
reason="${2:-database kill switch}"
psql_() { psql -X -v ON_ERROR_STOP=1 "$DATABASE_URL" "$@"; }

case "$action" in
  freeze)
    psql_ -v reason="$reason" <<'SQL'
INSERT INTO public.freezes (scope_kind, active, reason, frozen_by, frozen_by_role)
VALUES ('global', true, :'reason', 'dba', 'operator')
ON CONFLICT (scope_kind, tenant_id, user_id)
DO UPDATE SET active = true, reason = EXCLUDED.reason, frozen_by = 'dba', frozen_by_role = 'operator',
              frozen_at = now(), unfrozen_by = '', unfrozen_at = NULL;
UPDATE public.session_routes SET callback_token_hash = '' WHERE callback_token_hash <> '';
UPDATE public.sessions SET cancel_requested = true WHERE status = 'RUNNING';
SQL
    "$0" containers
    ;;
  unfreeze)
    psql_ <<'SQL'
UPDATE public.freezes SET active = false, unfrozen_by = 'dba', unfrozen_at = now()
 WHERE scope_kind = 'global' AND active;
SQL
    ;;
  containers)
    echo "-- running sessions and their containers (empty container = none recorded):"
    psql_ -At -F ' ' -c "SELECT tenant_id, user_id, id, container_id FROM public.sessions WHERE status = 'RUNNING' OR (status = 'WARM' AND container_id <> '') ORDER BY tenant_id, id"
    echo "-- stop them:"
    psql_ -At -c "SELECT 'docker rm -f ' || string_agg(container_id, ' ') FROM public.sessions WHERE container_id <> '' AND status IN ('RUNNING', 'WARM')"
    ;;
  *)
    sed -n '2,16p' "$0" >&2
    exit 2
    ;;
esac
