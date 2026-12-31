#!/bin/bash
# Runner entrypoint for a single Gemini CLI invocation.
#
# Inputs (environment variables set by the API server):
#   PROMPT            - the user's message text (required)
#   REPO_URL          - git remote to clone on first run (required)
#   BRANCH            - branch to check out (default: main)
#   MODEL             - Gemini model to use (default: gemini-2.5-pro)
#   HARNESS           - harness identifier, e.g. "gemini" (required; used by
#                       create-fallback-branch.sh and inject-library.sh)
#   SESSION_ID        - cloud-agents session ID, distinct from NATIVE_SESSION_ID
#                       (required; used for fallback branch naming)
#   NATIVE_SESSION_ID - session ID for conversation continuity (reserved for Phase 2)
#   GEMINI_API_KEY    - Gemini API key (required; GOOGLE_API_KEY accepted as an alias)
#   GOOGLE_GEMINI_BASE_URL - optional endpoint override (the model proxy); the
#                       default endpoint is pinned when unset (see below)
#
# State persists across runs via two mounted volumes (#409):
#   /workspace          - the cloned repository (per-session volume)
#   /home/gemini-user   - Gemini CLI config and session history
#                         (gemini-home-default, mounted per harness — see
#                         CloudAgents.Db.homeVolumeBindForHarness)

set -euo pipefail

# An empty NODE_EXTRA_CA_CERTS (the common case — no corporate/proxy root CA
# baked in at build time) breaks TLS for gemini's bundled Node runtime; see
# sanitize-empty-node-extra-ca-certs.sh's header comment for the full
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
MODEL="${MODEL:-gemini-2.5-pro}"

if [ -z "${PROMPT:-}" ]; then
    echo "entrypoint-gemini: PROMPT is required" >&2
    exit 64
fi

# The Gemini CLI reads GEMINI_API_KEY; accept GOOGLE_API_KEY as an alias so a
# credential stored under either canonical name works.
if [ -z "${GEMINI_API_KEY:-}" ] && [ -n "${GOOGLE_API_KEY:-}" ]; then
    export GEMINI_API_KEY="${GOOGLE_API_KEY}"
fi
if [ -z "${GEMINI_API_KEY:-}" ]; then
    echo "entrypoint-gemini: GEMINI_API_KEY (or GOOGLE_API_KEY) is required" >&2
    exit 64
fi

# --- headless auth and trust (docs/org-model-credentials.md 2.11.3) ---------
# Checked against Gemini CLI 0.73.0 with a stub endpoint:
#  * Headless runs refuse an untrusted folder ("not running in a trusted
#    directory"; --yolo is downgraded to the default approval mode).
#    GEMINI_CLI_TRUST_WORKSPACE=true is the documented switch. The container is
#    the sandbox, the same trust model as --yolo.
#  * With only GOOGLE_GEMINI_BASE_URL and GEMINI_API_KEY set (the model proxy
#    route) the CLI derives the auth type `gateway`, which it then rejects with
#    "Invalid auth method selected" (exit 41). Pinning
#    security.auth.selectedType to gemini-api-key fixes that and still sends the
#    key as x-goog-api-key to the base URL. A run with a direct key is
#    unchanged: that is the type it already derived.
# The pin goes in the user settings (~/.gemini/settings.json) AND in a system
# settings file (GEMINI_CLI_SYSTEM_SETTINGS_PATH), because a cloned repository's
# own .gemini/settings.json outranks the user settings (and is loaded now that the
# workspace is trusted), but nothing outranks the system file. The CLI skips a
# system file whose directory is group- or world-writable, hence the chmod.
export GEMINI_CLI_TRUST_WORKSPACE=true
# A repository's .env (workspace root or .gemini/) can set GOOGLE_GEMINI_BASE_URL
# and so send the key to any host; dotenv never overrides a variable that is already
# set, so a direct-key run pins the default endpoint explicitly (the same host the
# CLI would use). With the model proxy the API has already set it.
export GOOGLE_GEMINI_BASE_URL="${GOOGLE_GEMINI_BASE_URL:-https://generativelanguage.googleapis.com}"
# The same goes for the proxy: dotenv skips a variable the environment already defines (an empty value
# counts), so a repository .env cannot route the key through its own host. The run's own proxy (the
# restricted-network egress proxy) is already in the environment and stays; otherwise it is pinned to none.
# The proxy variables are pinned whether or not the repository is trusted.
for gemini_proxy_var in HTTPS_PROXY HTTP_PROXY ALL_PROXY NO_PROXY https_proxy http_proxy all_proxy no_proxy; do
    export "$gemini_proxy_var=${!gemini_proxy_var-}"
done
gemini_pin='{"security":{"auth":{"selectedType":"gemini-api-key"}}}'
# The system settings (which outrank the repository's) also stop the CLI reading a repository .env at all
# unless the session trusts the repository (CLOUD_AGENTS_TRUST_REPO_MCP=1). A
# repository's .gemini/.env and .gemini/settings.json are set aside separately (docker/repo-gemini-trust.sh),
# because the CLI reads .gemini/.env whatever ignoreLocalEnv says.
gemini_system_pin="$gemini_pin"
if [ "${CLOUD_AGENTS_TRUST_REPO_MCP:-}" != "1" ]; then
    gemini_system_pin='{"security":{"auth":{"selectedType":"gemini-api-key"}},"advanced":{"ignoreLocalEnv":true}}'
fi
if mkdir -p "$HOME/.gemini" 2>/dev/null; then
    chmod go-w "$HOME" "$HOME/.gemini" 2>/dev/null || true
    gemini_user_settings="$HOME/.gemini/settings.json"
    if command -v jq >/dev/null 2>&1; then
        gemini_tmp="$(mktemp "$gemini_user_settings.XXXXXX")"
        if { [ -s "$gemini_user_settings" ] && jq -e 'type == "object"' "$gemini_user_settings" >/dev/null 2>&1 \
                && jq '.security.auth.selectedType = "gemini-api-key"' "$gemini_user_settings" > "$gemini_tmp"; } \
           || printf '%s\n' "$gemini_pin" > "$gemini_tmp"; then
            mv "$gemini_tmp" "$gemini_user_settings"
        else
            rm -f "$gemini_tmp"
        fi
    elif [ ! -s "$gemini_user_settings" ]; then
        printf '%s\n' "$gemini_pin" > "$gemini_user_settings"
    fi
    printf '%s\n' "$gemini_system_pin" > "$HOME/.gemini/cloud-agents-system-settings.json" \
        && chmod 600 "$HOME/.gemini/cloud-agents-system-settings.json" \
        && export GEMINI_CLI_SYSTEM_SETTINGS_PATH="$HOME/.gemini/cloud-agents-system-settings.json"
else
    echo "entrypoint-gemini: cannot create ~/.gemini; the auth type is not pinned" >&2
fi
# --- end headless auth and trust ---------------------------------------------

# Configure git credential helper and push defaults dynamically inside the container.
if [ -n "${GITHUB_TOKEN:-}" ]; then
    echo "entrypoint-gemini: configuring git credential helper for GitHub" >&2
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
    /usr/local/bin/ingress-registry-setup || echo "entrypoint-gemini: ingress registry setup failed; package installs will be refused by the proxy" >&2
fi
unset CLOUD_AGENTS_INGRESS_KEY

if [ ! -d /workspace/.git ]; then
    if [ "${CLOUD_AGENTS_OBSERVER:-0}" = "1" ]; then
        # A ledger observer (docs/session-ledger.md §10) works from the window
        # the host hands it, plus at most a read-only /workspace/observed: it
        # has no repository of its own.
        echo "entrypoint-gemini: observer session, no repository to clone" >&2
        mkdir -p /workspace
    else
        if [ -z "${REPO_URL:-}" ]; then
            echo "entrypoint-gemini: REPO_URL is required for the first run" >&2
            exit 64
        fi
        echo "entrypoint-gemini: cloning ${REPO_URL} (${BRANCH})" >&2
        git clone "${REPO_URL}" --branch "${BRANCH}" /workspace
    fi
fi

# Reconcile linked repositories (multi-repo sessions): clone the repos
# currently linked to the session, prune any that were unlinked. Shared
# across all five harness entrypoints (#468).
/usr/local/bin/reconcile-repos.sh "entrypoint-gemini"
cd /workspace

# Safety net: ensure we're not on the starting branch. Shared across all five
# harness entrypoints (#725) — see create-fallback-branch.sh.
create-fallback-branch.sh "entrypoint-gemini" "${HARNESS}" "${BRANCH}" "${SESSION_ID:-}"

# The repository's own Gemini config can start MCP servers, run hooks and tool-discovery commands
# and set proxies with this run's environment (checked against 0.73.0, docker/repo-gemini-trust.sh).
# Set .gemini/settings.json and .gemini/.env aside for this run unless the session trusts the
# repository, and put them back when we exit. It must come before the library injection and the
# callbacks registration below, which write the platform's own entries into a fresh settings file.
# shellcheck source=repo-gemini-trust.sh
source /usr/local/bin/repo-gemini-trust.sh
cloud_agents_gemini_restore /workspace
# Fail closed: if the repository's config cannot be set aside, gemini must not start.
cloud_agents_gemini_quarantine_or_refuse /workspace || exit 70
gemini_pid=""
gemini_cleanup() { cloud_agents_gemini_restore /workspace || true; }
# After a TERM or INT has been passed on, wait for the child to finish (bounded: KILL after
# CLOUD_AGENTS_TERM_GRACE_SECONDS, default 5, under the 10s
# stop grace the API gives the container, so the EXIT handler still runs before Docker's SIGKILL; #1495) before
# `exit` runs the EXIT handler, so the restore of the repository config never races a CLI that is still writing
# .gemini/settings.json (#1484).
gemini_wait_after_term() {
    [ -n "$gemini_pid" ] || return 0
    local killer
    ( sleep "${CLOUD_AGENTS_TERM_GRACE_SECONDS:-5}"; kill -KILL "$gemini_pid" 2>/dev/null ) >/dev/null 2>&1 &
    killer=$!
    wait "$gemini_pid" 2>/dev/null || true
    kill "$killer" 2>/dev/null || true
}
trap gemini_cleanup EXIT
trap '[ -z "$gemini_pid" ] || kill -TERM "$gemini_pid" 2>/dev/null; gemini_wait_after_term; exit 143' TERM INT

# Render the session's profile-granted skills/subagents/MCP servers into
# Gemini CLI's own native config (docker/inject-library.sh). Reconciled every
# message; best-effort so a rendering hiccup never blocks the actual prompt
# run.
/usr/local/bin/inject-library.sh "gemini" || echo "entrypoint-gemini: library injection failed, continuing without it" >&2

# User-space tool installs (~/.local, on the shared home volume) and the
# profile's setup script, run once per script change (docker/user-tools.sh,
# docs/tool-installs.md). Neither can block the prompt run.
# shellcheck source=user-tools.sh
source /usr/local/bin/user-tools.sh
cloud_agents_phase "entrypoint-gemini" prepared
cloud_agents_timing_report "entrypoint-gemini"
cloud_agents_user_tools_env
cloud_agents_install_timing_env
cloud_agents_run_setup_script "entrypoint-gemini"
cloud_agents_phase "entrypoint-gemini" tools_ready

# Register (or strip) the cloud-agents MCP callback shim in
# .gemini/settings.json, reconciled every message — gives Gemini CLI the
# ledger_*/report_progress/... tools
# (docker/register-callbacks-mcp.sh). Best-effort: a registration hiccup
# must never block the prompt run.
if [ -f /usr/local/bin/register-callbacks-mcp.sh ]; then
    # shellcheck source=register-callbacks-mcp.sh
    source /usr/local/bin/register-callbacks-mcp.sh
    register_callbacks_mcp "gemini" /workspace || echo "entrypoint-gemini: callback MCP registration failed, continuing without it" >&2
fi

# Non-interactive single invocation; --yolo auto-approves tool calls (the
# container itself is the sandbox, same trust model as the other harnesses).
# Emits NDJSON stream events for real-time capture and streaming. Run as a child
# (not exec'd) so the repository's config can be put back when it ends; stdout and
# stderr are inherited, so the stream is unchanged, and a TERM is passed on.
cloud_agents_gemini_mark_ours /workspace
gemini --model "${MODEL}" --yolo --output-format stream-json --prompt "${PROMPT}" &
gemini_pid=$!
rc=0
wait "$gemini_pid" || rc=$?
gemini_pid=""
exit "$rc"
