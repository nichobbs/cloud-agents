#!/bin/bash
# Repository config trust for the genuine Antigravity CLI (`agy`) runner
# (docs/runner-isolation.md). Sourced by entrypoint-antigravity.sh; exercised by
# scripts/test-repo-agy-trust.sh (offline) and scripts/test-agy-repo-config.sh
# (against a real agy).
#
# What agy reads from a cloned workspace (investigated on 1.5.29, rechecked on 1.6.2, see
# docs/org-model-credentials.md 2.11.3):
#   - <root>/.agents/mcp_config.json            MCP servers: the command is spawned at
#     start, with agy's environment (this run's proxy token and callback token), no prompt
#   - <root>/.agents/hooks.json                 lifecycle hooks that run commands
#   - <root>/.agents/plugins/*/{mcp_config,hooks}.json and .agents/plugins.json (which can
#     register plugin paths anywhere in the repository)
#   (also under .agent/, _agents/ and _agent/, which agy accepts for .agents/)
#   - NOT the model provider, the endpoint or the auth: `modelProvider` comes from the
#     inline --settings and the user-level settings file only, GOOGLE_GEMINI_BASE_URL from
#     the environment only; workspace settings files and .env files are ignored (checked).
# None of the first group has a switch to turn it off, and a same-named global server does
# not disable a workspace one, so unless the session trusts the repository
# (CLOUD_AGENTS_TRUST_REPO_MCP=1, the same switch as the Claude runner's .mcp.json) these
# paths are SET ASIDE for the run and put back when the entrypoint exits.
#
# Set aside means moved into the git directory (or .cloud-agents/ for a non-git workspace),
# and for tracked paths marked skip-worktree so the missing files do not show as deletions
# that an agent could commit. Skills, rules, GEMINI.md/AGENTS.md and .agents/agents are
# prompt content and are left alone. Like the Claude runner's equivalent this is not a
# boundary against the agent itself: the files are writable by the user that runs agy.

cloud_agents_agy_repo_trusted() {
    [ "${CLOUD_AGENTS_TRUST_REPO_MCP:-}" = "1" ]
}

# The workspace-relative paths agy loads executable config from.
cloud_agents_agy_config_paths() {
    local d
    for d in .agents .agent _agents _agent; do
        printf '%s\n' "$d/mcp_config.json" "$d/hooks.json" "$d/plugins.json" "$d/plugins"
    done
}

# The quarantine directory is named after the harness (_CLOUD_AGENTS_QNAME, default agy;
# docker/repo-gemini-trust.sh sets gemini and reuses the helpers below).
_cloud_agents_agy_qdir() {
    local ws="$1" gitdir
    if gitdir="$(git -C "$ws" rev-parse --absolute-git-dir 2>/dev/null)" && [ -d "$gitdir" ]; then
        printf '%s\n' "$gitdir/cloud-agents-${_CLOUD_AGENTS_QNAME:-agy}-quarantine"
    else
        printf '%s\n' "$ws/.cloud-agents/${_CLOUD_AGENTS_QNAME:-agy}-quarantine"
    fi
}

# cloud_agents_agy_quarantine WORKSPACE
# No-op when the repository is trusted. Otherwise moves each existing path above aside
# (a symlinked .agents directory is moved whole, so agy cannot be led through it).
cloud_agents_agy_quarantine() {
    local ws="${1:-/workspace}"
    cloud_agents_agy_repo_trusted && return 0
    local qdir rel d n=0
    qdir="$(_cloud_agents_agy_qdir "$ws")"
    # A leftover from a run that was killed before it could restore comes back first.
    cloud_agents_agy_restore "$ws" || return 1
    for d in .agents .agent _agents _agent; do
        if [ -L "$ws/$d" ]; then
            _cloud_agents_agy_move_aside "$ws" "$qdir" "$d" || return 1
            n=$((n + 1))
        fi
    done
    while IFS= read -r rel; do
        if [ -e "$ws/$rel" ] || [ -L "$ws/$rel" ]; then
            _cloud_agents_agy_move_aside "$ws" "$qdir" "$rel" || return 1
            n=$((n + 1))
        fi
    done < <(cloud_agents_agy_config_paths)
    [ "$n" -eq 0 ] || echo "repo-agy-trust: set aside $n repository agy config path(s) for this run (CLOUD_AGENTS_TRUST_REPO_MCP=1 keeps them)" >&2
    return 0
}

# Fail-closed wrapper for the entrypoint: a failed quarantine means the repository's MCP
# servers and hooks would run with the run's tokens, so the caller must not start agy.
cloud_agents_agy_quarantine_or_refuse() {
    cloud_agents_agy_quarantine "$@" && return 0
    echo "repo-agy-trust: could not set the repository's agy config aside; refusing to start agy (set CLOUD_AGENTS_TRUST_REPO_MCP=1 to trust the repository)" >&2
    return 1
}

_cloud_agents_agy_move_aside() {
    local ws="$1" qdir="$2" rel="$3" flat
    flat="$(printf '%s' "$rel" | tr '/' '%')"
    mkdir -p "$qdir" || return 1
    # Tracked files: hide the coming deletion from git before moving.
    if git -C "$ws" ls-files --error-unmatch -- "$rel" > /dev/null 2>&1; then
        git -C "$ws" ls-files -z -- "$rel" | git -C "$ws" update-index --skip-worktree -z --stdin || return 1
        printf '%s\ttracked\n' "$rel" >> "$qdir/MANIFEST"
    else
        printf '%s\tuntracked\n' "$rel" >> "$qdir/MANIFEST"
    fi
    rm -rf "${qdir:?}/$flat"
    mv "$ws/$rel" "$qdir/$flat"
}

# cloud_agents_agy_restore WORKSPACE
# Puts back everything set aside by an earlier quarantine (this run's or a killed run's).
# A path the agent re-created meanwhile wins; the original stays in the quarantine
# directory as <name>.original and is reported.
cloud_agents_agy_restore() {
    local ws="${1:-/workspace}" qdir rel kind flat rc=0
    qdir="$(_cloud_agents_agy_qdir "$ws")"
    [ -f "$qdir/MANIFEST" ] || return 0
    while IFS=$'\t' read -r rel kind; do
        [ -n "$rel" ] || continue
        flat="$(printf '%s' "$rel" | tr '/' '%')"
        if ! [ -e "$qdir/$flat" ] && ! [ -L "$qdir/$flat" ]; then
            :   # the move never happened: nothing to put back
        elif [ -e "$ws/$rel" ] || [ -L "$ws/$rel" ]; then
            echo "repo-agy-trust: $rel was re-created during the run; the repository's copy is kept in $qdir/$flat.original" >&2
            rm -rf "${qdir:?}/$flat.original"
            mv "$qdir/$flat" "$qdir/$flat.original" || rc=1
        else
            mkdir -p "$(dirname "$ws/$rel")" && mv "$qdir/$flat" "$ws/$rel" || rc=1
        fi
        if [ "$kind" = tracked ]; then
            git -C "$ws" ls-files -z -- "$rel" | git -C "$ws" update-index --no-skip-worktree -z --stdin || rc=1
        fi
    done < "$qdir/MANIFEST"
    [ "$rc" -eq 0 ] && rm -f "$qdir/MANIFEST"
    return "$rc"
}
