#!/bin/bash
# Runner entrypoint for a single Codex CLI invocation.
#
# Inputs (environment variables set by the API server):
#   PROMPT            - the user's message text (required)
#   REPO_URL          - git remote to clone on first run (required)
#   BRANCH            - branch to check out (default: main)
#   MODEL             - OpenAI model to use (default: o4-mini)
#   HARNESS           - harness identifier, e.g. "codex" (required; used by
#                       create-fallback-branch.sh and inject-library.sh)
#   SESSION_ID        - cloud-agents session ID, distinct from NATIVE_SESSION_ID
#                       (required; used for fallback branch naming)
#   NATIVE_SESSION_ID - session ID for conversation continuity (reserved for Phase 2)
#   OPENAI_API_KEY    - OpenAI API key (required)
#
# State persists across runs via two mounted volumes:
#   /workspace        - the cloned repository
#   /home/codex-user  - Codex CLI config and session history

set -euo pipefail

# An empty NODE_EXTRA_CA_CERTS (the common case — no corporate/proxy root CA
# baked in at build time) breaks TLS for codex's bundled Node runtime; see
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
MODEL="${MODEL:-o4-mini}"

if [ -z "${PROMPT:-}" ]; then
    echo "entrypoint-codex: PROMPT is required" >&2
    exit 64
fi
if [ -z "${OPENAI_API_KEY:-}" ]; then
    echo "entrypoint-codex: OPENAI_API_KEY is required" >&2
    exit 64
fi

# Configure git credential helper and push defaults dynamically inside the container.
if [ -n "${GITHUB_TOKEN:-}" ]; then
    echo "entrypoint-codex: configuring git credential helper for GitHub" >&2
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
    /usr/local/bin/ingress-registry-setup || echo "entrypoint-codex: ingress registry setup failed; package installs will be refused by the proxy" >&2
fi
unset CLOUD_AGENTS_INGRESS_KEY

if [ ! -d /workspace/.git ]; then
    if [ "${CLOUD_AGENTS_OBSERVER:-0}" = "1" ]; then
        # A ledger observer (docs/session-ledger.md §10) works from the window
        # the host hands it, plus at most a read-only /workspace/observed: it
        # has no repository of its own.
        echo "entrypoint-codex: observer session, no repository to clone" >&2
        mkdir -p /workspace
    else
        if [ -z "${REPO_URL:-}" ]; then
            echo "entrypoint-codex: REPO_URL is required for the first run" >&2
            exit 64
        fi
        echo "entrypoint-codex: cloning ${REPO_URL} (${BRANCH})" >&2
        git clone "${REPO_URL}" --branch "${BRANCH}" /workspace
    fi
fi

# Reconcile linked repositories (multi-repo sessions): clone the repos
# currently linked to the session, prune any that were unlinked. Shared
# across all five harness entrypoints (#468).
/usr/local/bin/reconcile-repos.sh "entrypoint-codex"
cd /workspace

# Safety net: ensure we're not on the starting branch. Shared across all five
# harness entrypoints (#725) — see create-fallback-branch.sh.
create-fallback-branch.sh "entrypoint-codex" "${HARNESS}" "${BRANCH}" "${SESSION_ID:-}"

# Render the session's profile-granted skills/subagents/MCP servers into
# Codex's own native config (docker/inject-library.sh). Reconciled every
# message; best-effort so a rendering hiccup never blocks the actual prompt
# run.
/usr/local/bin/inject-library.sh "codex" || echo "entrypoint-codex: library injection failed, continuing without it" >&2

# User-space tool installs (~/.local, on the shared home volume) and the
# profile's setup script, run once per script change (docker/user-tools.sh,
# docs/tool-installs.md). Neither can block the prompt run.
# shellcheck source=user-tools.sh
source /usr/local/bin/user-tools.sh
cloud_agents_phase "entrypoint-codex" prepared
cloud_agents_timing_report "entrypoint-codex"
cloud_agents_user_tools_env
cloud_agents_install_timing_env
cloud_agents_run_setup_script "entrypoint-codex"
cloud_agents_phase "entrypoint-codex" tools_ready

# Register (or strip) the cloud-agents MCP callback shim in
# .codex/config.toml, reconciled every message — gives Codex the ledger_*/
# report_progress/... tools (docker/register-callbacks-mcp.sh).
# Best-effort: a registration hiccup must never block the prompt run.
if [ -f /usr/local/bin/register-callbacks-mcp.sh ]; then
    # shellcheck source=register-callbacks-mcp.sh
    source /usr/local/bin/register-callbacks-mcp.sh
    register_callbacks_mcp "codex" /workspace || echo "entrypoint-codex: callback MCP registration failed, continuing without it" >&2
fi

# Codex reads its config from $CODEX_HOME (default ~/.codex), NOT the
# workspace — point it at the workspace .codex/ that this entrypoint and
# inject-library.sh actually write (#808), so the MCP registration and the
# library-granted subagents/servers rendered there are genuinely
# discovered. Auth is env-based here and each run is stateless, so nothing in
# the default ~/.codex is lost by the override.
export CODEX_HOME=/workspace/.codex
# Codex 0.145 authenticates with CODEX_API_KEY; given only OPENAI_API_KEY it
# sends no credentials and every request fails with 401 "Missing bearer".
export CODEX_API_KEY="${CODEX_API_KEY:-$OPENAI_API_KEY}"
# Codex refuses to start when CODEX_HOME does not exist, and nothing above is
# guaranteed to have created it (both writers are best-effort).
mkdir -p "$CODEX_HOME"
# Codex also keeps its runtime state there: sqlite databases, logs, shell
# snapshots, its bundled skills and a plugin checkout with its own .git. Keep
# all of it out of the agent's commits. Only .codex/agents/ (inject-library.sh)
# stays visible; config.toml is excluded too, which register-callbacks-mcp.sh
# already requires because it carries the callback token. Appending a negation
# for config.toml here would undo that, so there isn't one.
codex_gitdir=$(git -C /workspace rev-parse --git-common-dir 2>/dev/null) || codex_gitdir=""
if [ -n "$codex_gitdir" ]; then
    case "$codex_gitdir" in /*) ;; *) codex_gitdir="/workspace/$codex_gitdir" ;; esac
    mkdir -p "$codex_gitdir/info"
    for pattern in '/.codex/*' '!/.codex/agents/'; do
        grep -qxF -- "$pattern" "$codex_gitdir/info/exclude" 2>/dev/null \
            || printf '%s\n' "$pattern" >> "$codex_gitdir/info/exclude"
    done
fi

# Codex can't use a rules file for branch policy (it would override the
# user's AGENTS.md), so the instruction is prepended to the prompt instead.
# Always send it — Codex is stateless (no conversation continuity), so
# there's no way to know if a previous message already handled the rename.
# The instruction itself says "rename the current branch", which is safe to
# repeat: if already on a descriptive branch, Codex will just rename it
# again (harmless) or leave it (if it judges the name adequate).
CODEX_BRANCH_INSTRUCTION="BRANCH POLICY: Before making any changes, rename the current branch using: git branch -m codex/<short-description>. Push with: git push -u origin <branch-name>. Never work on the starting branch.

"
# A run started from a hand-off holds a read-only token and cloud-agents pushes its branch itself (#1440):
# stay on the checked-out rf/ branch, commit, and never push or open a pull request.
if [ "${CLOUD_AGENTS_HANDOFF:-}" = "1" ]; then
    CODEX_BRANCH_INSTRUCTION="BRANCH POLICY: This session was started from a hand-off. Stay on the branch that is already checked out (rf/...); do not rename it and do not switch branches. Commit your work on it: only committed work is kept. Do NOT run git push and do not open a pull request: your GitHub token is read-only on purpose, and cloud-agents pushes the branch and opens a draft pull request itself when your run ends.

"
fi
# Session-visibility conventions (docker/session-tools-guide.md) — Codex
# can't discover a rules file (see above), so a condensed version rides the
# same prompt prefix: the session-ledger conventions (or, without the
# ledger tools, a parseable checkbox plan), and a Session notes section the
# highlights summarizer mines.
CODEX_SESSION_INSTRUCTION="SESSION VISIBILITY: The human reviews a session ledger asynchronously, not your transcript; anything not in the ledger is invisible to them. If the cloud-agents MCP tools include ledger_get_state: call it at the start of every run and after context compaction; call ledger_register_items once you know the work items (issues like #12, or local:<slug> for a single task); call ledger_set_item_status on every state change (in_progress, pr_open, done, skipped); if an item needs other work first, set it blocked with blockedBy and/or prerequisiteProposal plus a recommendation, then move on instead of stopping; record a decision (ledger_record_decision) whenever a reviewer might have chosen differently and a deviation or shortcut (ledger_record_deviation) whenever you depart from the issue/plan or skip/weaken tests, stub, leave TODOs or suppress warnings, always with a recommendation; use ledger_ask with the default you proceed with instead of waiting; call ledger_check_feedback before each new item and before opening a PR, and apply it. If those tools are unavailable, instead restate your plan at the END of each response as a markdown checkbox list (- [ ] pending, - [~] in progress, - [x] done; one item per line, at least two items) — the session UI parses and displays it. Either way, end your final response with a '## Session notes' section listing (as short, specific bullets) any unexpected discoveries, issues/tickets opened or closed (with number/URL), workarounds, reverts, and incomplete or skipped work; omit the section only if none apply.

"
# `codex exec` is the non-interactive mode; the bare `codex` command is the
# TUI and rejects --json (and 0.145 has no --full-auto at all), so the old
# invocation exited 2 before doing any work. The container is the sandbox, as
# with --yolo in entrypoint-gemini.sh: Codex's own sandbox would block the
# network the branch policy needs for `git push`. --ephemeral keeps session
# files out of $CODEX_HOME, which is inside the repository checkout.
exec codex exec --model "${MODEL}" --json --ephemeral --dangerously-bypass-approvals-and-sandbox -- "${CODEX_BRANCH_INSTRUCTION}${CODEX_SESSION_INSTRUCTION}${PROMPT}"
