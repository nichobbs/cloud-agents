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
