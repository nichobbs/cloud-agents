#!/bin/bash
# docker/inject-library.sh — renders a profile's granted skills, subagents,
# and MCP servers into HARNESS's own native config, from base64(JSON) env
# vars CloudAgents.Docker sets (CLOUD_AGENTS_SKILLS_B64 /
# CLOUD_AGENTS_SUBAGENTS_B64 / CLOUD_AGENTS_MCP_SERVERS_B64 — absent when a
# session's profile grants none of that kind). Invoked by every harness's
# entrypoint script, every message: a profile's grants can change between
# messages, and this reconciles the container's config to match — it does
# not just persist a first-run snapshot (same philosophy as entrypoint.sh's
# per-message "cloud-agents" mcp.json entry reconciliation).
#
# Every file/directory this script writes is named "cloud-agents-<name>"
# (skills/subagents) or keyed "cloud-agents-lib-<name>" (MCP servers), and a
# reconcile pass only ever removes/replaces entries under that prefix — never
# a repo-committed skill/agent file or a hand-authored MCP server entry, even
# though this script may share a directory or config file with those.
#
# Usage: inject-library.sh <harness>   # claude | codex | opencode | gemini | antigravity
#
# Best-effort by design: a caller should invoke this with `|| true`-style
# tolerance (see entrypoint*.sh) so a rendering hiccup here never blocks the
# actual prompt run — library grants are an optional capability addition,
# not something the harness invocation depends on.
set -euo pipefail

HARNESS="${1:?inject-library.sh: harness argument required}"

if ! command -v jq >/dev/null 2>&1; then
    echo "inject-library.sh: jq not found, skipping library injection" >&2
    exit 0
fi

cd /workspace

case "$HARNESS" in
    claude)             SKILLS_DIR=".claude/skills";   AGENTS_DIR=".claude/agents"   ;;
    codex)              SKILLS_DIR=".agents/skills";   AGENTS_DIR=".codex/agents"    ;;
    gemini)             SKILLS_DIR=".gemini/skills";   AGENTS_DIR=".gemini/agents"   ;;
    # The genuine Antigravity CLI discovers workspace skills and subagents under
    # .agents/ (docs/org-model-credentials.md 2.11.3), not .gemini/.
    antigravity)        SKILLS_DIR=".agents/skills";   AGENTS_DIR=".agents/agents"   ;;
    opencode)           SKILLS_DIR=".opencode/skills"; AGENTS_DIR=".opencode/agents" ;;
    *)
        echo "inject-library.sh: unknown harness '$HARNESS', skipping" >&2
        exit 0
        ;;
esac

# ── Skills ──────────────────────────────────────────────────────────────────
# SKILL.md (YAML frontmatter + markdown body) is the same format across
# Claude Code, Codex CLI, Gemini CLI, Antigravity CLI, and OpenCode as of
# 2026 — only the discovery directory differs, so one render function covers
# all five.
# Frontmatter scalars are emitted as jq's `@json` (a double-quoted JSON
# string is also a valid YAML flow scalar), so an arbitrary user-authored
# name/description can never break the YAML even if it contains a colon,
# quote, or newline.
render_skills() {
    local dir="$1"
    mkdir -p "$dir"
    find "$dir" -mindepth 1 -maxdepth 1 -name 'cloud-agents-*' -exec rm -rf {} + 2>/dev/null || true
    [ -n "${CLOUD_AGENTS_SKILLS_B64:-}" ] || return 0

    printf '%s' "${CLOUD_AGENTS_SKILLS_B64}" | base64 -d | jq -c '.skills[]' | while IFS= read -r item; do
        local name name_json desc_json item_dir
        name=$(jq -r '.name' <<<"$item")
        name_json=$(jq -r '.name | @json' <<<"$item")
        desc_json=$(jq -r '.description | @json' <<<"$item")
        item_dir="$dir/cloud-agents-$name"
        mkdir -p "$item_dir"
        {
            printf -- '---\n'
            printf 'name: %s\n' "$name_json"
            printf 'description: %s\n' "$desc_json"
            printf -- '---\n'
            jq -r '.body' <<<"$item"
        } > "$item_dir/SKILL.md"
    done
}

# ── Subagents: YAML-frontmatter harnesses (claude, gemini) ─────────────────
# $2 = "no-model": leave the model line out. agy's subagent `model` is one of
# inherit/flash/pro, not a provider model id, so a profile's value is not passed.
render_subagents_yaml_frontmatter() {
    local dir="$1" with_model="${2:-model}"
    mkdir -p "$dir"
    find "$dir" -mindepth 1 -maxdepth 1 -name 'cloud-agents-*.md' -delete 2>/dev/null || true
    [ -n "${CLOUD_AGENTS_SUBAGENTS_B64:-}" ] || return 0

    printf '%s' "${CLOUD_AGENTS_SUBAGENTS_B64}" | base64 -d | jq -c '.subagents[]' | while IFS= read -r item; do
        local name name_json desc_json model file
        name=$(jq -r '.name' <<<"$item")
        name_json=$(jq -r '.name | @json' <<<"$item")
        desc_json=$(jq -r '.description | @json' <<<"$item")
        model=$(jq -r '.model' <<<"$item")
        file="$dir/cloud-agents-$name.md"
        {
            printf -- '---\n'
            printf 'name: %s\n' "$name_json"
            printf 'description: %s\n' "$desc_json"
            if [ -n "$model" ] && [ "$with_model" = model ]; then
                printf 'model: %s\n' "$(jq -r '.model | @json' <<<"$item")"
            fi
            printf -- '---\n'
            jq -r '.systemPrompt' <<<"$item"
        } > "$file"
    done
}

# ── Subagents: OpenCode (mode: subagent; filename is the identifier) ───────
render_subagents_opencode() {
    local dir="$1"
    mkdir -p "$dir"
    find "$dir" -mindepth 1 -maxdepth 1 -name 'cloud-agents-*.md' -delete 2>/dev/null || true
    [ -n "${CLOUD_AGENTS_SUBAGENTS_B64:-}" ] || return 0

    printf '%s' "${CLOUD_AGENTS_SUBAGENTS_B64}" | base64 -d | jq -c '.subagents[]' | while IFS= read -r item; do
        local name desc_json model file
        name=$(jq -r '.name' <<<"$item")
        desc_json=$(jq -r '.description | @json' <<<"$item")
        model=$(jq -r '.model' <<<"$item")
        file="$dir/cloud-agents-$name.md"
        {
            printf -- '---\n'
            printf 'description: %s\n' "$desc_json"
            printf 'mode: subagent\n'
            if [ -n "$model" ]; then
                printf 'model: %s\n' "$(jq -r '.model | @json' <<<"$item")"
            fi
            printf -- '---\n'
            jq -r '.systemPrompt' <<<"$item"
        } > "$file"
    done
}

# ── Subagents: Codex (one TOML file per agent) ──────────────────────────────
render_subagents_codex() {
    local dir="$1"
    mkdir -p "$dir"
    find "$dir" -mindepth 1 -maxdepth 1 -name 'cloud-agents-*.toml' -delete 2>/dev/null || true
    [ -n "${CLOUD_AGENTS_SUBAGENTS_B64:-}" ] || return 0

    printf '%s' "${CLOUD_AGENTS_SUBAGENTS_B64}" | base64 -d | jq -c '.subagents[]' | while IFS= read -r item; do
        local name model file
        name=$(jq -r '.name' <<<"$item")
        model=$(jq -r '.model' <<<"$item")
        file="$dir/cloud-agents-$name.toml"
        {
            printf 'name = %s\n' "$(jq -r '.name | @json' <<<"$item")"
            printf 'description = %s\n' "$(jq -r '.description | @json' <<<"$item")"
            printf 'developer_instructions = %s\n' "$(jq -r '.systemPrompt | @json' <<<"$item")"
            if [ -n "$model" ]; then
                printf 'model = %s\n' "$(jq -r '.model | @json' <<<"$item")"
            fi
        } > "$file"
    done
}

# Expands ${VAR}/$VAR references in a single MCP-server env VALUE against a
# filtered view of this container's environment — so a server (seeded or
# user-authored) can write an env entry like
# "GITHUB_PERSONAL_ACCESS_TOKEN=${GITHUB_TOKEN}" and receive the real
# credential CloudAgents.Docker already injected as a container env var,
# without that secret ever being stored in mcp_server_env (which is
# deliberately literal, non-secret config only — see
# CloudAgents.Db.mcpServerEnvSchemaSql's doc comment). Uses `envsubst`, never
# `eval`: envsubst only replaces $VAR/${VAR} tokens with that variable's
# actual value (or empty, if unset) and never executes command
# substitution/arbitrary shell, so a value can't do anything worse than
# reference an env var by name. Passing envsubst an explicit space-joined
# "$NAME1 $NAME2 ..." list (built fresh per call from `compgen -e`, so it
# always reflects this container's actual credential set, never a stale
# snapshot) restricts it to exactly the vars in scope minus `deny_re` below
# — this script's own base runner vars (docker/entrypoint*.sh's documented
# inputs), every CLOUD_AGENTS_*-prefixed var this same script/entrypoint sets
# for its own machinery (which can be large — e.g. the skills/subagents/
# MCP-servers base64 blobs — or sensitive — the callback token), and core
# shell/loader vars — rather than every var in the process. Without this, a
# literal "$HOME"/"$PATH"/etc (or, worse, a value that happens to collide
# with one of the *_B64 vars) typed into an MCP-server env value would be
# silently rewritten by plain `envsubst`'s "expand everything in scope"
# behavior (#773). This is still not a true allow-list of "known credential
# names" (this script has no such list; credentials are just arbitrary-named
# env vars), so a same-shaped, non-reserved incidental container var could
# still be substituted, but the highest-blast-radius cases (this container's
# own prompt text, internal *_B64 payloads, system/loader paths) can no
# longer leak through a coincidental "$NAME"-shaped literal. Falls back to
# the literal value, unexpanded, if envsubst isn't installed — matching this
# script's existing best-effort/never-crash tolerance for a missing `jq` at
# the top of the file.
expand_env_value() {
    if ! command -v envsubst >/dev/null 2>&1; then
        printf '%s' "$1"
        return 0
    fi
    local deny_re='^(PROMPT|REPO_URL|BRANCH|HARNESS|MODEL|NATIVE_SESSION_ID|SESSION_ID|EXTRA_REPOS|CLOUD_AGENTS_[A-Z0-9_]*|PATH|HOME|USER|SHELL|PWD|IFS|OLDPWD|SHLVL|HOSTNAME|TERM|LANG|LC_ALL|LD_PRELOAD|LD_LIBRARY_PATH|_)$'
    local allow
    allow="$(compgen -e | grep -vE "$deny_re" | sed 's/^/$/' | tr '\n' ' ')"
    printf '%s' "$1" | envsubst "$allow"
}

# Reads a url-transport server's `.headers[]` entries (same NUL-delimited
# read as the stdio env-entries loop below, and for the same reason — a
# header VALUE can legitimately contain a literal newline) and expands each
# through expand_env_value, returning a jq object `{"Name": "expanded
# value", ...}`. Absent/older payloads may have no "headers" key at all (a
# payload built before #768), hence the `// []` default.
mcp_headers_json() {
    local item="$1"
    local headers_json='{}' raw k v
    while IFS= read -r -d '' raw; do
        [ -n "$raw" ] || continue
        k="${raw%%=*}"
        v="$(expand_env_value "${raw#*=}")"
        headers_json=$(jq -c --arg k "$k" --arg v "$v" '. + {($k): $v}' <<<"$headers_json")
    done < <(jq -j '(.headers // [])[] + "\u0000"' <<<"$item")
    printf '%s' "$headers_json"
}

# ── MCP servers: JSON-config harnesses (claude, gemini, opencode) ──────────
# $1 = target JSON config file (created with $2 as its baseline if it does
# not exist yet — an existing file, with any unrelated content, is always
# left in place). $3 = the field holding the server map ("mcpServers" for
# claude/gemini, "mcp" for opencode). $4 = url_style, this harness's shape
# for a url-transport (remote) server entry — see below. Every key this
# script owns is prefixed "cloud-agents-lib-", so the strip-then-merge only
# ever touches its own prior entries.
#
# Builds up servers_json one server (and, for stdio servers, one env entry;
# for url servers, one header entry) at a time in a bash loop rather than a
# single jq expression, specifically so each env/header VALUE can be piped
# through expand_env_value — jq itself can't shell out to envsubst.
#
# url_style picks each harness's own confirmed remote-MCP JSON shape (#768):
#   claude   -> {"type": "http", "url": ..., "headers": {...}}
#   gemini   -> {"httpUrl": ..., "headers": {...}} (no "type" — Gemini CLI
#               selects transport by which of command/url/httpUrl is present)
#   opencode -> {"type": "remote", "url": ..., "headers": {...}}
#   agy      -> {"serverUrl": ..., "headers": {...}} (Streamable HTTP only)
# `headers` is always present (possibly `{}`), matching how stdio's `env` is
# always emitted even when empty.
render_mcp_json() {
    local file="$1" baseline="$2" field="$3" url_style="$4"
    mkdir -p "$(dirname "$file")"
    [ -f "$file" ] || printf '%s' "$baseline" > "$file"

    local servers_json='{}'
    if [ -n "${CLOUD_AGENTS_MCP_SERVERS_B64:-}" ]; then
        while IFS= read -r item; do
            local name transport key entry
            name=$(jq -r '.name' <<<"$item")
            transport=$(jq -r '.transport' <<<"$item")
            key="cloud-agents-lib-$name"
            if [ "$transport" = "stdio" ]; then
                local env_json='{}' raw k v
                # NUL-delimited, not newline-delimited: an env VALUE can
                # legitimately contain a literal newline (isValidMcpEnvEntry
                # only checks length and a non-empty key before "="), which
                # `jq -r '.env[]'` read line-by-line would split into two
                # bogus entries. A bash string can never itself contain a
                # NUL byte, so it's a safe delimiter here.
                while IFS= read -r -d '' raw; do
                    [ -n "$raw" ] || continue
                    k="${raw%%=*}"
                    v="$(expand_env_value "${raw#*=}")"
                    env_json=$(jq -c --arg k "$k" --arg v "$v" '. + {($k): $v}' <<<"$env_json")
                done < <(jq -j '.env[] + "\u0000"' <<<"$item")
                entry=$(jq -c --argjson env "$env_json" '{command: .command, args: .args, env: $env}' <<<"$item")
            else
                local headers_json
                headers_json="$(mcp_headers_json "$item")"
                case "$url_style" in
                    gemini)
                        entry=$(jq -c --argjson headers "$headers_json" '{httpUrl: .url, headers: $headers}' <<<"$item")
                        ;;
                    opencode)
                        entry=$(jq -c --argjson headers "$headers_json" '{type: "remote", url: .url, headers: $headers}' <<<"$item")
                        ;;
                    agy)
                        entry=$(jq -c --argjson headers "$headers_json" '{serverUrl: .url, headers: $headers}' <<<"$item")
                        ;;
                    *)
                        entry=$(jq -c --argjson headers "$headers_json" '{type: "http", url: .url, headers: $headers}' <<<"$item")
                        ;;
                esac
            fi
            servers_json=$(jq -c --arg key "$key" --argjson value "$entry" '. + {($key): $value}' <<<"$servers_json")
        done < <(printf '%s' "${CLOUD_AGENTS_MCP_SERVERS_B64}" | base64 -d | jq -c '.mcpServers[]')
    fi

    local tmp
    tmp=$(mktemp "${file}.XXXXXX")
    jq --argjson servers "$servers_json" \
        ".${field} |= ((. // {} | with_entries(select(.key | startswith(\"cloud-agents-lib-\") | not))) + \$servers)" \
        "$file" > "$tmp"
    mv "$tmp" "$file"
}

# ── MCP servers: Codex (TOML — a marker-delimited block, since jq can't
# merge TOML). Idempotent across repeated runs: the whole block between the
# markers is stripped and re-rendered every time, never hand-merged. ───────
render_mcp_codex() {
    local file=".codex/config.toml"
    local begin="# BEGIN cloud-agents-lib-mcp-servers (managed by cloud-agents; do not edit)"
    local end="# END cloud-agents-lib-mcp-servers"
    mkdir -p .codex
    [ -f "$file" ] || : > "$file"

    local tmp
    tmp=$(mktemp "${file}.XXXXXX")
    awk -v b="$begin" -v e="$end" '
        $0 == b {skip = 1; next}
        $0 == e {skip = 0; next}
        skip != 1 {print}
    ' "$file" > "$tmp"
    mv "$tmp" "$file"

    [ -n "${CLOUD_AGENTS_MCP_SERVERS_B64:-}" ] || return 0

    {
        printf '%s\n' "$begin"
        printf '%s' "${CLOUD_AGENTS_MCP_SERVERS_B64}" | base64 -d | jq -c '.mcpServers[]' | while IFS= read -r item; do
            local name transport
            name=$(jq -r '.name' <<<"$item")
            transport=$(jq -r '.transport' <<<"$item")
            printf '[mcp_servers.cloud-agents-lib-%s]\n' "$name"
            if [ "$transport" = "stdio" ]; then
                printf 'command = %s\n' "$(jq -r '.command | @json' <<<"$item")"
                printf 'args = %s\n' "$(jq -r '[.args[] | @json] | "[" + join(", ") + "]"' <<<"$item")"
                # Same per-entry expand_env_value pass as render_mcp_json — jq
                # can't shell out to envsubst, so this loops in bash instead
                # of building the TOML fragment in one jq expression.
                # NUL-delimited, not newline-delimited — see the matching
                # comment in render_mcp_json for why a newline-delimited read
                # would corrupt a value containing a literal newline.
                local env_pairs=() raw k v
                while IFS= read -r -d '' raw; do
                    [ -n "$raw" ] || continue
                    k="${raw%%=*}"
                    v="$(expand_env_value "${raw#*=}")"
                    env_pairs+=("$(jq -nr --arg k "$k" --arg v "$v" '($k|@json) + " = " + ($v|@json)')")
                done < <(jq -j '.env[] + "\u0000"' <<<"$item")
                if [ "${#env_pairs[@]}" -gt 0 ]; then
                    # "${arr[*]}" joins on IFS's first character only, so
                    # IFS=', ' would actually join with just ",", dropping the
                    # separator space the old jq join(", ") produced.
                    local joined="" pair
                    for pair in "${env_pairs[@]}"; do
                        if [ -z "$joined" ]; then
                            joined="$pair"
                        else
                            joined="$joined, $pair"
                        fi
                    done
                    printf 'env = {%s}\n' "$joined"
                fi
            else
                printf 'url = %s\n' "$(jq -r '.url | @json' <<<"$item")"
                # Codex's config.toml has a confirmed `http_headers` key for
                # a remote server's static request headers (#768) — a map of
                # header name to value, distinct from its `bearer_token_env_var`
                # (which names an env var for Codex to read itself, rather
                # than taking a literal value) and `env_http_headers` (header
                # value pulled from an env var by name). Since a header value
                # here has already been expand_env_value-expanded to its
                # literal value (same as env above), http_headers — the
                # static-value form — is the right one to emit.
                local header_pairs=() raw k v
                while IFS= read -r -d '' raw; do
                    [ -n "$raw" ] || continue
                    k="${raw%%=*}"
                    v="$(expand_env_value "${raw#*=}")"
                    header_pairs+=("$(jq -nr --arg k "$k" --arg v "$v" '($k|@json) + " = " + ($v|@json)')")
                done < <(jq -j '(.headers // [])[] + "\u0000"' <<<"$item")
                if [ "${#header_pairs[@]}" -gt 0 ]; then
                    local hjoined="" hpair
                    for hpair in "${header_pairs[@]}"; do
                        if [ -z "$hjoined" ]; then
                            hjoined="$hpair"
                        else
                            hjoined="$hjoined, $hpair"
                        fi
                    done
                    printf 'http_headers = {%s}\n' "$hjoined"
                fi
            fi
        done
        printf '%s\n' "$end"
    } >> "$file"
}

render_skills "$SKILLS_DIR"

case "$HARNESS" in
    claude)
        render_subagents_yaml_frontmatter "$AGENTS_DIR"
        render_mcp_json ".claude/mcp.json" '{"mcpServers":{}}' "mcpServers" "claude"
        ;;
    gemini)
        render_subagents_yaml_frontmatter "$AGENTS_DIR"
        render_mcp_json ".gemini/settings.json" '{}' "mcpServers" "gemini"
        ;;
    antigravity)
        render_subagents_yaml_frontmatter "$AGENTS_DIR" no-model
        # Global, on the per-user home volume: agy's per-session MCP file would be
        # the repository's own .agents/mcp_config.json, which repo-agy-trust.sh sets
        # aside. Keys are cloud-agents-lib-*, so only this script's entries are ever
        # replaced, but concurrent sessions of one user share the file (residual,
        # docs/org-model-credentials.md 2.11.3).
        render_mcp_json "${HOME}/.gemini/config/mcp_config.json" '{"mcpServers":{}}' "mcpServers" "agy"
        ;;
    opencode)
        render_subagents_opencode "$AGENTS_DIR"
        render_mcp_json "opencode.json" '{}' "mcp" "opencode"
        ;;
    codex)
        render_subagents_codex "$AGENTS_DIR"
        render_mcp_codex
        ;;
esac

# ── Branch policy rules ────────────────────────────────────────────────────
# Platform-level instructions that tell the agent to create a descriptive
# working branch before making changes. Each harness has a different
# discovery mechanism; the content is the same, only the destination differs.
# Codex is the exception: it can't use a rules file without overriding the
# user's AGENTS.md (see entrypoint-codex.sh for the prompt-prefix fallback).
# Shared logic lives in render-branch-policy.sh so tests can exercise it
# directly (#732).
source "$(dirname "${BASH_SOURCE[0]}")/render-branch-policy.sh"
render_branch_policy "$HARNESS" .
render_session_guide "$HARNESS" .
