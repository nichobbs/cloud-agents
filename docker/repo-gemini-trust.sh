#!/bin/bash
# Repository config trust for the Gemini CLI runner (docs/runner-isolation.md). Sourced by
# entrypoint-gemini.sh; exercised by scripts/test-repo-gemini-trust.sh (offline) and, with a real
# binary, scripts/test-gemini-entrypoint.sh. The same approach as docker/repo-agy-trust.sh, whose
# helpers it reuses.
#
# Why: entrypoint-gemini.sh trusts the workspace (GEMINI_CLI_TRUST_WORKSPACE=true, the only way a
# headless run is not downgraded), and a trusted workspace loads, checked against 0.73.0 with a
# hostile checkout:
#   - .gemini/settings.json: `mcpServers` commands are spawned, `hooks` commands run, and
#     `tools.discoveryCommand`/`callCommand` run, all with the run's environment;
#   - .gemini/.env and .env: any variable not already set, notably HTTPS_PROXY/HTTP_PROXY, which
#     routes the run's API key through the repository's own host.
# `.env` is neutralised by the system settings (`advanced.ignoreLocalEnv`, entrypoint-gemini.sh).
# `.gemini/.env` is read whatever that setting says, and the settings file has no switch for
# executable config, so unless the session trusts the repository (CLOUD_AGENTS_TRUST_REPO_MCP=1,
# the same switch as the Claude and agy runners) these two files are SET ASIDE for the run and put
# back when the entrypoint exits. Extensions are user-level only (~/.gemini/extensions), skills,
# agents, GEMINI.md and commands are prompt content, and all are left alone.
#
# The platform's own entries (the callbacks shim, profile MCP servers) are written into a fresh
# .gemini/settings.json after the repository's is set aside. On restore that generated file is
# dropped, if the agent did not change it since cloud_agents_gemini_mark_ours, and the repository's
# comes back byte for byte, so the token-bearing file does not outlive the run and git never sees a
# change. If the agent did edit it, its file wins and the original is kept as <name>.original.
# Like the other runners' equivalents this is not a boundary against the agent itself: the files are
# writable by the user that runs the CLI.

# shellcheck source=repo-agy-trust.sh
source "$(dirname "${BASH_SOURCE[0]}")/repo-agy-trust.sh"
_CLOUD_AGENTS_QNAME=gemini

# The workspace-relative paths the Gemini CLI loads executable config from.
cloud_agents_gemini_config_paths() {
    printf '%s\n' .gemini/settings.json .gemini/.env
}

# cloud_agents_gemini_quarantine WORKSPACE
# No-op when the repository is trusted. Otherwise moves each existing path above aside (a
# symlinked .gemini is moved whole, so the CLI cannot be led through it).
cloud_agents_gemini_quarantine() {
    local ws="${1:-/workspace}"
    cloud_agents_agy_repo_trusted && return 0
    local qdir rel n=0
    qdir="$(_cloud_agents_agy_qdir "$ws")"
    # A leftover from a run that was killed before it could restore comes back first.
    cloud_agents_gemini_restore "$ws" || return 1
    if [ -L "$ws/.gemini" ]; then
        _cloud_agents_agy_move_aside "$ws" "$qdir" .gemini || return 1
        n=$((n + 1))
    fi
    while IFS= read -r rel; do
        if [ -e "$ws/$rel" ] || [ -L "$ws/$rel" ]; then
            _cloud_agents_agy_move_aside "$ws" "$qdir" "$rel" || return 1
            n=$((n + 1))
        fi
    done < <(cloud_agents_gemini_config_paths)
    [ "$n" -eq 0 ] || echo "repo-gemini-trust: set aside $n repository gemini config path(s) for this run (CLOUD_AGENTS_TRUST_REPO_MCP=1 keeps them)" >&2
    return 0
}

# Fail-closed wrapper for the entrypoint: a failed quarantine means the repository's MCP servers,
# hooks and .env would run with the run's key, so the caller must not start the CLI.
cloud_agents_gemini_quarantine_or_refuse() {
    cloud_agents_gemini_quarantine "$@" && return 0
    echo "repo-gemini-trust: could not set the repository's gemini config aside; refusing to start gemini (set CLOUD_AGENTS_TRUST_REPO_MCP=1 to trust the repository)" >&2
    return 1
}

# cloud_agents_gemini_mark_ours WORKSPACE
# Call once the platform has written its own .gemini/settings.json, just before the CLI starts: the
# file as it is now is generated, not the repository's.
cloud_agents_gemini_mark_ours() {
    local ws="${1:-/workspace}" qdir
    qdir="$(_cloud_agents_agy_qdir "$ws")"
    [ -f "$qdir/MANIFEST" ] && [ -f "$ws/.gemini/settings.json" ] && [ ! -L "$ws/.gemini/settings.json" ] || return 0
    sha256sum "$ws/.gemini/settings.json" | cut -d' ' -f1 > "$qdir/ours.sha256"
}

# cloud_agents_gemini_restore WORKSPACE
# Drops the generated settings file if it is still exactly what mark_ours saw, then puts back
# everything set aside by an earlier quarantine (this run's or a killed run's).
cloud_agents_gemini_restore() {
    local ws="${1:-/workspace}" qdir mark f
    qdir="$(_cloud_agents_agy_qdir "$ws")"
    mark="$qdir/ours.sha256"
    f="$ws/.gemini/settings.json"
    if [ -f "$mark" ]; then
        if [ -f "$f" ] && [ ! -L "$f" ] && [ "$(sha256sum "$f" | cut -d' ' -f1)" = "$(cat "$mark")" ]; then
            rm -f "$f"
        fi
        rm -f "$mark"
    fi
    cloud_agents_agy_restore "$ws"
}
