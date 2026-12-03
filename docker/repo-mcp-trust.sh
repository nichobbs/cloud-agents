#!/bin/bash
# Repository MCP trust for the Claude runner (docs/runner-isolation.md). Sourced by
# entrypoint.sh; also exercised by scripts/test-repo-mcp-trust.sh.
#
# A cloned repository's own `.mcp.json` defines MCP servers whose commands Claude Code runs at
# startup, with no tool-permission prompt and with the run's environment. The runner pre-accepts
# the workspace trust dialog (so the settings allowlist is honoured), which would otherwise leave
# that decision implicit. Here it is explicit and off unless the runner was told to trust it
# (CLOUD_AGENTS_TRUST_REPO_MCP=1, set by the API only when the deployment says `always`, or a
# profile opts in and the deployment does not say `never`).
#
#   off: settings get enableAllProjectMcpServers=false, the repo's server names go in
#        disabledMcpjsonServers, any enabledMcpjsonServers is removed, and (as root) a
#        MANAGED settings file, which the repository cannot override, says
#        enableAllProjectMcpServers=false.
#   on:  settings get enableAllProjectMcpServers=true and the managed file is removed.

cloud_agents_repo_mcp_trusted() {
    [ "${CLOUD_AGENTS_TRUST_REPO_MCP:-}" = "1" ]
}

# cloud_agents_apply_repo_mcp_policy SETTINGS_FILE MCP_JSON
# Rewrites SETTINGS_FILE (the project settings the entrypoint just rendered). MCP_JSON is the
# repository's own .mcp.json (may be absent or unreadable: then no names are listed, and the
# explicit enableAll=false still holds). Returns non-zero, leaving the file untouched, when jq
# is missing or the settings are not valid JSON.
cloud_agents_apply_repo_mcp_policy() {
    local settings="$1" mcp="${2:-}"
    [ -f "$settings" ] || return 0
    command -v jq >/dev/null 2>&1 || return 1
    local tmp="${settings}.tmp.$$"
    if cloud_agents_repo_mcp_trusted; then
        jq '.enableAllProjectMcpServers = true | del(.disabledMcpjsonServers)' "$settings" > "$tmp" || { rm -f "$tmp"; return 1; }
    else
        local names='[]'
        if [ -n "$mcp" ] && [ -f "$mcp" ]; then
            names=$(jq -c '[((.mcpServers // {}) | if type == "object" then keys[] else empty end)]' "$mcp" 2>/dev/null) || names='[]'
            [ -n "$names" ] || names='[]'
        fi
        jq --argjson names "$names" \
            '.enableAllProjectMcpServers = false | .disabledMcpjsonServers = $names | del(.enabledMcpjsonServers)' \
            "$settings" > "$tmp" || { rm -f "$tmp"; return 1; }
    fi
    mv "$tmp" "$settings"
}

# cloud_agents_write_managed_mcp_policy DIR
# As root, before the privilege drop: the managed-settings file Claude Code reads with the
# highest precedence. Written when the repository is NOT trusted, removed when it is.
cloud_agents_write_managed_mcp_policy() {
    local dir="${1:-/etc/claude-code}"
    local file="$dir/managed-settings.json"
    if cloud_agents_repo_mcp_trusted; then
        rm -f "$file"
        return 0
    fi
    mkdir -p "$dir" || return 1
    printf '%s\n' '{"enableAllProjectMcpServers": false}' > "$file" || return 1
    chmod 644 "$file" || true
}

# cloud_agents_neutralise_repo_mcp_approvals WORKSPACE HOME [PROJECT_KEY]
# (PROJECT_KEY is the ~/.claude.json projects key, default WORKSPACE; a test points WORKSPACE elsewhere.)
# Defence in depth, as the runner user, AFTER the clone: a repository can ship its own
# `.claude/settings.local.json`, and the home volume (shared by a user's sessions) can carry
# approvals in ~/.claude.json projects["<workspace>"] and ~/.claude/settings.json that an earlier
# trusted run or a repository wrote. When the repository is not trusted, each is rewritten so
# enableAllProjectMcpServers is false and enabledMcpjsonServers is gone. A file that is not valid
# JSON is replaced (settings.local.json, which the repository controls) or reported (the others).
# Returns non-zero when a file that exists could not be rewritten: the entrypoint treats that as
# fatal, because the alternative is running the repository's MCP commands unprompted.
# It is not a boundary: the repository's files are writable by the user that runs the harness.
cloud_agents_neutralise_repo_mcp_approvals() {
    local ws="${1:-/workspace}" home="${2:-$HOME}" key="${3:-${1:-/workspace}}"
    cloud_agents_repo_mcp_trusted && return 0
    command -v jq >/dev/null 2>&1 || return 1
    local f tmp
    f="$ws/.claude/settings.local.json"
    if [ -e "$f" ] || [ -L "$f" ]; then
        # A symlink could point anywhere writable (e.g. at the home volume): replace it by a plain file.
        rm -f "$f" || return 1
        printf '%s\n' '{"enableAllProjectMcpServers": false}' > "$f" || return 1
    fi
    for f in "$home/.claude/settings.json"; do
        [ -f "$f" ] || continue
        tmp="${f}.tmp.$$"
        jq '.enableAllProjectMcpServers = false | del(.enabledMcpjsonServers)' "$f" > "$tmp" || { rm -f "$tmp"; return 1; }
        mv "$tmp" "$f" || return 1
    done
    f="$home/.claude.json"
    if [ -f "$f" ]; then
        tmp="${f}.tmp.$$"
        jq --arg ws "$key" \
            'if (.projects[$ws]? | type) == "object"
             then .projects[$ws] |= (.enableAllProjectMcpServers = false | del(.enabledMcpjsonServers) | del(.enabledMcpServers))
             else . end' "$f" > "$tmp" || { rm -f "$tmp"; return 1; }
        mv "$tmp" "$f" || return 1
    fi
    return 0
}
