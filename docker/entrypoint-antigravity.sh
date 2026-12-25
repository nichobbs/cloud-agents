#!/bin/bash
# Runner entrypoint for a single invocation of the genuine Antigravity CLI
# (`agy`, a closed Google binary installed from the vendor manifest at a pinned
# version, docker/antigravity-cli.pin; NOT the Gemini CLI, which is the separate
# `gemini` harness). docs/org-model-credentials.md 2.11.3 has the evidence.
#
# Inputs (environment variables set by the API server):
#   PROMPT              - the user's message text (required)
#   REPO_URL            - git remote to clone on first run (required)
#   BRANCH              - branch to check out (default: main)
#   MODEL               - an `agy --model` slug (see `agy models`; default
#                         ${CLOUD_AGENTS_AGY_DEFAULT_MODEL:-gemini-3.1-pro}).
#                         gemini-2.5-pro, the API's default for this harness, is
#                         not a slug agy knows and is replaced by the default.
#   HARNESS             - harness identifier, "antigravity" (required; used by
#                         create-fallback-branch.sh and inject-library.sh)
#   SESSION_ID          - cloud-agents session ID (required; fallback branch
#                         naming, the conversation-id state file and the shim)
#   NATIVE_SESSION_ID   - used only if it already names an agy conversation on
#                         the home volume. agy generates its own conversation
#                         ids and refuses others, so the id is captured from
#                         the first run's JSON output and kept per session.
#   GEMINI_API_KEY      - Gemini API key (required). The only key agy reads:
#                         GOOGLE_API_KEY and ANTIGRAVITY_API_KEY are NOT
#                         accepted (agy exits "GEMINI_API_KEY ... is not set").
#   GOOGLE_GEMINI_BASE_URL - optional endpoint override (the model proxy);
#                         taken from the environment only, never from a repo.
#   CLOUD_AGENTS_TRUST_REPO_MCP - exactly 1: leave the repository's own agy
#                         MCP/hook/plugin config in place (docker/repo-agy-trust.sh)
#
# State persists across runs via two mounted volumes:
#   /workspace              - the cloned repository (per-session volume)
#   /home/antigravity-user  - agy config and conversation history
#                             (antigravity-home-default, mounted per harness; see
#                             CloudAgents.Db.homeVolumeBindForHarness)
#
# Output: `--output-format json` (one JSON object when the run ends). Its
# `response` field is rendered by CloudAgents.Capture.Render as-is, but agy's
# stream-json is NOT Claude's shape and is not parsed by the capture layer
# (text_delta lives under step_update, the result under result.response), so
# there is no live streaming and no hash-chained capture for this harness
# until an adapter exists (docs/org-model-credentials.md 2.11.3, row 9).

set -euo pipefail

# An empty NODE_EXTRA_CA_CERTS (the common case — no corporate/proxy root CA
# baked in at build time) breaks TLS for antigravity's bundled Node runtime;
# see sanitize-empty-node-extra-ca-certs.sh's header comment for the full
# root-cause (confirmed live for claude, same mechanism applies here).
# shellcheck source=sanitize-empty-node-extra-ca-certs.sh
source /usr/local/bin/sanitize-empty-node-extra-ca-certs.sh

# Workspace-inspect mode (workspace inspector, src/handlers/workspace.l):
# when CLOUD_AGENTS_INSPECT_MODE is set this container is a short-lived,
# read-only look at /workspace — the API server started it with NO
# credentials, NO home volume, and NetworkMode "none"
# (docker_manager.l's runInspectContainer), so nothing below this block
# (credential helpers, clone, harness launch) may run. Prints the
# CLOUD_AGENTS_INSPECT_OK / ===CLOUD_AGENTS_SECTION=== /
# CLOUD_AGENTS_INSPECT_ERR marker protocol that the pure
# CloudAgents.Workspace package parses out of the container logs — keep the
# two in byte-for-byte sync — and ALWAYS exits 0 so waitForContainer treats
# the run as complete. Every command is guarded so `set -e`/pipefail can
# never kill the script before a marker is printed (e.g. `head -5000`
# SIGPIPE-ing `git ls-files` under pipefail).
# Hand-off push mode (docker/handoff-push.sh, docs/runner-credentials.md "Hand-off runs"): the API runs this
# image once after a hand-off session's run to push its branch; the script takes over before anything else here.
if [ "${CLOUD_AGENTS_INSPECT_MODE:-}" = "push" ]; then
    exec /usr/local/bin/handoff-push
fi

if [ -n "${CLOUD_AGENTS_INSPECT_MODE:-}" ]; then
    if [ ! -d /workspace/.git ]; then
        # The workspace volume auto-creates on bind, so it always mounts —
        # but no run has ever cloned a repo into it yet.
        echo "CLOUD_AGENTS_INSPECT_ERR no workspace"
        exit 0
    fi
    cd /workspace || { echo "CLOUD_AGENTS_INSPECT_ERR no workspace"; exit 0; }
    # The checkout is typically owned by the harness user while inspect runs
    # as root; without this, modern git refuses with "dubious ownership".
    # The normal-run path sidesteps that by chown-ing — inspect stays
    # read-only instead.
    git config --global --add safe.directory /workspace >/dev/null 2>&1 || true
    case "${CLOUD_AGENTS_INSPECT_MODE}" in
        diff)
            echo "CLOUD_AGENTS_INSPECT_OK"
            git status --porcelain || true
            echo "===CLOUD_AGENTS_SECTION==="
            { git diff HEAD --numstat 2>/dev/null || git diff --numstat; } || true
            echo "===CLOUD_AGENTS_SECTION==="
            { git diff HEAD 2>/dev/null || git diff; } || true
            ;;
        tree)
            echo "CLOUD_AGENTS_INSPECT_OK"
            { git ls-files --cached --others --exclude-standard | head -5000; } || true
            ;;
        file)
            if [ -f "${CLOUD_AGENTS_INSPECT_PATH:-}" ]; then
                echo "CLOUD_AGENTS_INSPECT_OK"
                wc -c < "${CLOUD_AGENTS_INSPECT_PATH}" || true
                echo "===CLOUD_AGENTS_SECTION==="
                { head -c 1048576 "${CLOUD_AGENTS_INSPECT_PATH}" | base64; } || true
            else
                echo "CLOUD_AGENTS_INSPECT_ERR not found"
            fi
            ;;
        *)
            echo "CLOUD_AGENTS_INSPECT_ERR bad mode"
            ;;
    esac
    exit 0
fi

BRANCH="${BRANCH:-main}"
AGY_DEFAULT_MODEL="${CLOUD_AGENTS_AGY_DEFAULT_MODEL:-gemini-3.1-pro}"
MODEL="${MODEL:-}"
# gemini-2.5-pro is what the API passes for any harness that has no model of its
# own; agy rejects it ("not recognized as a known model"), so it means "default".
if [ -z "$MODEL" ] || [ "$MODEL" = "gemini-2.5-pro" ]; then
    [ -z "$MODEL" ] || echo "entrypoint-antigravity: model gemini-2.5-pro is not an agy model; using ${AGY_DEFAULT_MODEL}" >&2
    MODEL="$AGY_DEFAULT_MODEL"
fi

if [ -z "${PROMPT:-}" ]; then
    echo "entrypoint-antigravity: PROMPT is required" >&2
    exit 64
fi

# agy reads GEMINI_API_KEY and nothing else (checked against 1.6.2: with only
# GOOGLE_API_KEY it exits). No alias is accepted and no other binary is tried.
if [ -z "${GEMINI_API_KEY:-}" ]; then
    echo "entrypoint-antigravity: GEMINI_API_KEY is required (GOOGLE_API_KEY and ANTIGRAVITY_API_KEY are not accepted by agy)" >&2
    exit 64
fi
# The vendor's self-updater would replace the pinned binary and phone home.
export AGY_CLI_DISABLE_AUTO_UPDATE=true
# The callbacks shim is registered once, without secrets, in ~/.gemini/config
# (register-callbacks-mcp.sh); agy hands it this environment.
export CLOUD_AGENTS_SESSION_ID="${SESSION_ID:-}"

# Configure git credential helper and push defaults dynamically inside the container.
if [ -n "${GITHUB_TOKEN:-}" ]; then
    echo "entrypoint-antigravity: configuring git credential helper for GitHub" >&2
    if [ "$(id -u)" -eq 0 ]; then
        # Scoped to github.com only (docs/runner-credentials.md D6): an unscoped helper would hand the
        # token to ANY https host git contacts that answers 401. The unset also clears an unscoped
        # helper an older run left in the persisted home volume's ~/.gitconfig.
        git config --system --unset-all credential.helper || true
        git config --system credential.https://github.com.helper /usr/local/bin/github-credential-helper
        git config --system push.autoSetupRemote true
    else
        # Scoped to github.com only (docs/runner-credentials.md D6): an unscoped helper would hand the
        # token to ANY https host git contacts that answers 401. The unset also clears an unscoped
        # helper an older run left in the persisted home volume's ~/.gitconfig.
        git config --global --unset-all credential.helper || true
        git config --global credential.https://github.com.helper /usr/local/bin/github-credential-helper
        git config --global push.autoSetupRemote true
    fi
fi

# Point npm at the tenant's registry proxy when the run has an ingress key (docs/ingress-registry.md);
# the key then lives only in ~/.npmrc (mode 600), not in the environment the harness inherits. Runs on
# every start, key or not: the home volume persists, so a cleared key must remove the old block.
if [ -x /usr/local/bin/ingress-registry-setup ]; then
    /usr/local/bin/ingress-registry-setup || echo "entrypoint-antigravity: ingress registry setup failed; package installs will be refused by the proxy" >&2
fi
unset CLOUD_AGENTS_INGRESS_KEY

if [ ! -d /workspace/.git ]; then
    if [ "${CLOUD_AGENTS_OBSERVER:-0}" = "1" ]; then
        # A ledger observer (docs/session-ledger.md §10) works from the window
        # the host hands it, plus at most a read-only /workspace/observed: it
        # has no repository of its own.
        echo "entrypoint-antigravity: observer session, no repository to clone" >&2
        mkdir -p /workspace
    else
        if [ -z "${REPO_URL:-}" ]; then
            echo "entrypoint-antigravity: REPO_URL is required for the first run" >&2
            exit 64
        fi
        echo "entrypoint-antigravity: cloning ${REPO_URL} (${BRANCH})" >&2
        git clone "${REPO_URL}" --branch "${BRANCH}" /workspace
    fi
fi

# Reconcile linked repositories (multi-repo sessions): clone the repos
# currently linked to the session, prune any that were unlinked.
/usr/local/bin/reconcile-repos.sh "entrypoint-antigravity"
cd /workspace

# Safety net: ensure we're not on the starting branch. Shared across harness entrypoints.
create-fallback-branch.sh "entrypoint-antigravity" "${HARNESS}" "${BRANCH}" "${SESSION_ID:-}"

# The repository's own agy config can start MCP servers and run hooks with this
# run's environment (checked against 1.6.2: .agents/mcp_config.json,
# .agents/hooks.json, .agents/plugins/*). Set it aside for this run unless the
# session trusts it (docker/repo-agy-trust.sh), and put it back when we exit. It
# must come before the library injection, which writes its own files.
# shellcheck source=repo-agy-trust.sh
source /usr/local/bin/repo-agy-trust.sh
cloud_agents_agy_restore /workspace
# Fail closed: if the repository's config cannot be set aside, agy must not start (#1458).
cloud_agents_agy_quarantine_or_refuse /workspace || exit 70
agy_pid=""
agy_cleanup() { cloud_agents_agy_restore /workspace || true; }
trap agy_cleanup EXIT
trap '[ -z "$agy_pid" ] || kill -TERM "$agy_pid" 2>/dev/null; exit 143' TERM INT

# Render the session's profile-granted skills/subagents/MCP servers into agy's
# own config (.agents/skills, .agents/agents, ~/.gemini/config/mcp_config.json).
/usr/local/bin/inject-library.sh "antigravity" || echo "entrypoint-antigravity: library injection failed, continuing without it" >&2

# User-space tool installs (~/.local, on the shared home volume) and the
# profile's setup script, run once per script change (docker/user-tools.sh,
# docs/tool-installs.md). Neither can block the prompt run.
# shellcheck source=user-tools.sh
source /usr/local/bin/user-tools.sh
cloud_agents_phase "entrypoint-antigravity" prepared
cloud_agents_timing_report "entrypoint-antigravity"
cloud_agents_user_tools_env
cloud_agents_install_timing_env
cloud_agents_run_setup_script "entrypoint-antigravity"
cloud_agents_phase "entrypoint-antigravity" tools_ready

# Register (or strip) the cloud-agents MCP callback shim in
# ~/.gemini/config/mcp_config.json, the file agy reads MCP servers from.
if [ -f /usr/local/bin/register-callbacks-mcp.sh ]; then
    # shellcheck source=register-callbacks-mcp.sh
    source /usr/local/bin/register-callbacks-mcp.sh
    register_callbacks_mcp "antigravity" /workspace || echo "entrypoint-antigravity: callback MCP registration failed, continuing without it" >&2
fi

# --- launch ---------------------------------------------------------------
# agy runs as a child (not exec'd) so the conversation id can be captured and
# the repository config put back afterwards. Flags (checked against 1.6.2):
#   --settings '{"modelProvider":"gemini"}'  API-key mode for this run only. Without
#                       it agy starts an OAuth login. It is inline, never a file a
#                       cloned repository could supply (agy reads settings only from
#                       ~/.gemini/antigravity-cli/settings.json, this flag and the
#                       environment; scripts/test-agy-repo-config.sh checks the
#                       repository's copies are ignored).
#   --dangerously-skip-permissions   agy has no --yolo. Same trust model as the
#                       other harnesses: the container is the sandbox. Without it a
#                       tool needing approval is silently soft-denied.
#   --output-format json             gives conversation_id and the response.
#   --conversation ID   resume (ids are agy's own, captured below).
state_dir="${HOME}/.cloud-agents/agy-conversations"
conv_file="${state_dir}/${SESSION_ID:-none}"
conv_dir="${HOME}/.gemini/antigravity-cli/conversations"
uuid_re='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
conversation_id=""
case "${SESSION_ID:-}" in
    ''|*[!A-Za-z0-9._-]*) conv_file="" ;;
esac
if [ -n "$conv_file" ] && [ -f "$conv_file" ]; then
    conversation_id="$(head -c 64 "$conv_file" | tr -d '[:space:]')"
elif [[ "${NATIVE_SESSION_ID:-}" =~ $uuid_re ]] && [ -f "${conv_dir}/${NATIVE_SESSION_ID}.db" ]; then
    conversation_id="$NATIVE_SESSION_ID"
fi
if [ -n "$conversation_id" ] && { ! [[ "$conversation_id" =~ $uuid_re ]] || [ ! -f "${conv_dir}/${conversation_id}.db" ]; }; then
    echo "entrypoint-antigravity: conversation ${conversation_id} is not on this home volume; starting a new one" >&2
    conversation_id=""
fi

agy_args=(--settings '{"modelProvider":"gemini"}' --model "${MODEL}" --dangerously-skip-permissions --output-format json)
if [ -n "$conversation_id" ]; then
    agy_args+=(--conversation "${conversation_id}")
fi

# `--output-format json` is one object written when the run ends (checked against 1.6.2), so
# there is nothing to stream; agy's `stream-json` events are not the shape the capture layer parses
# (docs/org-model-credentials.md 2.11.3, row 9). The output goes to a temp file so the conversation id
# and status can be read from it, and is flushed to stdout and removed on EVERY exit path, so a
# freeze, cancel or timeout (TERM, exit 143) loses nothing agy had written and leaves no file behind.
agy_out="$(mktemp)"
agy_flushed=0
agy_flush() {
    [ "$agy_flushed" = 0 ] || return 0
    agy_flushed=1
    [ ! -f "$agy_out" ] || cat "$agy_out" || true
}
agy_cleanup() {
    agy_flush
    rm -f "$agy_out"
    cloud_agents_agy_restore /workspace || true
}
# After a TERM or INT has been passed on, wait for the child to finish (bounded: KILL after
# CLOUD_AGENTS_TERM_GRACE_SECONDS, default 5, under the 10s
# stop grace the API gives the container, so the EXIT handler still runs before Docker's SIGKILL; #1495) before
# `exit` runs the EXIT handler, so agy has written its last bytes before the output file is flushed and the
# repository config is restored (#1484).
agy_wait_after_term() {
    [ -n "$agy_pid" ] || return 0
    local killer
    ( sleep "${CLOUD_AGENTS_TERM_GRACE_SECONDS:-5}"; kill -KILL "$agy_pid" 2>/dev/null ) >/dev/null 2>&1 &
    killer=$!
    wait "$agy_pid" 2>/dev/null || true
    kill "$killer" 2>/dev/null || true
}
trap agy_cleanup EXIT
trap '[ -z "$agy_pid" ] || kill -TERM "$agy_pid" 2>/dev/null; agy_wait_after_term; exit 143' TERM INT
agy "${agy_args[@]}" --print "${PROMPT}" > "$agy_out" &
agy_pid=$!
rc=0
wait "$agy_pid" || rc=$?
agy_pid=""
agy_flush

# Keep this session's conversation id for the next message.
new_id="$(jq -rs '[.[] | select(type == "object") | .conversation_id // empty | select(. != "")] | last // empty' "$agy_out" 2>/dev/null || true)"
if [ -n "$conv_file" ] && [[ "$new_id" =~ $uuid_re ]]; then
    mkdir -p "$state_dir"
    printf '%s\n' "$new_id" > "${conv_file}.tmp.$$" && mv "${conv_file}.tmp.$$" "$conv_file"
fi
# A failed run can still exit 0: agy reports it as status ERROR in the JSON.
status="$(jq -rs '[.[] | select(type == "object") | .status // empty] | last // empty' "$agy_out" 2>/dev/null || true)"
if [ "$rc" -eq 0 ] && [ -n "$status" ] && [ "$status" != "SUCCESS" ]; then
    echo "entrypoint-antigravity: agy finished with status ${status}" >&2
    rc=1
fi
exit "$rc"
