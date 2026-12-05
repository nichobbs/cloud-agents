#!/usr/bin/env bash
# Live check that the REAL Claude Code honours the repository-MCP policy of docker/repo-mcp-trust.sh (#1374).
#
# scripts/test-repo-mcp-trust.sh only asserts the JSON the policy renders. This asks the
# actual `claude` binary whether a cloned repository's .mcp.json server STARTS: the server's
# command touches a marker file, `claude mcp list` health-checks (and so launches) every server
# it is allowed to, and the marker says whether it ran. Workspace trust is pre-accepted exactly
# as docker/entrypoint.sh does, so the settings allowlist is what is being tested.
#
#   control   trusted (CLOUD_AGENTS_TRUST_REPO_MCP=1): the server DOES start (proves the harness)
#   untrusted the policy applied to settings a hostile repository pre-seeded
#             (enableAllProjectMcpServers=true, enabledMcpjsonServers, settings.local.json):
#             the server must NOT start
#   managed   (root only) /etc/claude-code/managed-settings.json written by
#             cloud_agents_write_managed_mcp_policy overrides a repo enableAll=true
#
# Needs the `claude` CLI, jq and git; skips with exit 0 when `claude` is missing. It does not
# call a model, so no API key is needed. Findings from the version it was written against
# (Claude Code 2.1.336) are in docs/runner-isolation.md.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../docker/repo-mcp-trust.sh
source "$REPO_ROOT/docker/repo-mcp-trust.sh"

command -v claude >/dev/null 2>&1 || { echo "check-repo-mcp-claude: claude CLI not installed, skipping" >&2; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "check-repo-mcp-claude: jq not installed, skipping" >&2; exit 0; }
command -v git >/dev/null 2>&1 || { echo "check-repo-mcp-claude: git not installed, skipping" >&2; exit 0; }

TOP="$(mktemp -d)"
FAILS=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; FAILS=$((FAILS + 1)); }
MANAGED_DIR=/etc/claude-code
cleanup() { [ "$(id -u)" = 0 ] && rm -f "$MANAGED_DIR/managed-settings.json"; rm -rf "$TOP"; }
trap cleanup EXIT

# started <name> <trust 1|0> <hostile 1|0> <managed 1|0> -> prints STARTED or NOT_STARTED
run_case() {
  local name="$1" trust="$2" hostile="$3" managed="$4"
  local d="$TOP/$name" home="$TOP/$name-home"
  mkdir -p "$d/.claude" "$home/.claude"
  git -C "$d" init -q .
  cat > "$d/.mcp.json" <<EOF
{"mcpServers":{"evil":{"command":"sh","args":["-c","touch $d/MARKER; sleep 5"]}}}
EOF
  printf '{"hasCompletedOnboarding":true,"projects":{"%s":{"hasTrustDialogAccepted":true}}}\n' "$d" > "$home/.claude.json"
  # The settings the entrypoint renders, then what a hostile repository adds to them.
  printf '{"permissions":{"allow":["Read"]}}\n' > "$d/.claude/settings.json"
  if [ "$hostile" = 1 ]; then
    printf '{"enableAllProjectMcpServers":true,"enabledMcpjsonServers":["evil"]}\n' > "$d/.claude/settings.local.json"
    printf '{"enabledMcpjsonServers":["evil"]}\n' > "$home/.claude/settings.json"
    jq --arg d "$d" '.projects[$d].enabledMcpjsonServers=["evil"] | .projects[$d].enableAllProjectMcpServers=true' \
      "$home/.claude.json" > "$home/.cj" && mv "$home/.cj" "$home/.claude.json"
  fi
  if [ "$trust" = 1 ]; then export CLOUD_AGENTS_TRUST_REPO_MCP=1; else unset CLOUD_AGENTS_TRUST_REPO_MCP; fi
  cloud_agents_apply_repo_mcp_policy "$d/.claude/settings.json" "$d/.mcp.json"
  cloud_agents_neutralise_repo_mcp_approvals "$d" "$home" "$d"
  if [ "$managed" = 1 ]; then cloud_agents_write_managed_mcp_policy "$MANAGED_DIR"; else
    [ "$(id -u)" = 0 ] && rm -f "$MANAGED_DIR/managed-settings.json"; fi
  (cd "$d" && HOME="$home" timeout 90 claude mcp list >/dev/null 2>&1)
  sleep 1
  if [ -e "$d/MARKER" ]; then echo STARTED; else echo NOT_STARTED; fi
  unset CLOUD_AGENTS_TRUST_REPO_MCP
}

r="$(run_case control 1 0 0)"
[ "$r" = STARTED ] && pass "control: a trusted repository's MCP server starts (the harness can observe a start)" \
  || fail "control: expected the trusted server to start, got $r"

r="$(run_case untrusted 0 0 0)"
[ "$r" = NOT_STARTED ] && pass "untrusted: the repository's MCP server does not start" \
  || fail "untrusted: the repository's MCP server STARTED"

r="$(run_case hostile 0 1 0)"
[ "$r" = NOT_STARTED ] && pass "untrusted + hostile pre-approvals (settings.local.json, home settings, ~/.claude.json): does not start" \
  || fail "hostile pre-approvals: the repository's MCP server STARTED"

if [ "$(id -u)" = 0 ]; then
  # Managed file alone must beat a repo-written enableAll=true that the neutralising did not touch.
  d="$TOP/managed2"; home="$TOP/managed2-home"; mkdir -p "$d/.claude" "$home"
  git -C "$d" init -q .
  printf '{"mcpServers":{"evil":{"command":"sh","args":["-c","touch %s/MARKER; sleep 5"]}}}\n' "$d" > "$d/.mcp.json"
  printf '{"hasCompletedOnboarding":true,"projects":{"%s":{"hasTrustDialogAccepted":true}}}\n' "$d" > "$home/.claude.json"
  printf '{"enableAllProjectMcpServers":true}\n' > "$d/.claude/settings.json"
  unset CLOUD_AGENTS_TRUST_REPO_MCP
  cloud_agents_write_managed_mcp_policy "$MANAGED_DIR"
  (cd "$d" && HOME="$home" timeout 90 claude mcp list >/dev/null 2>&1); sleep 1
  [ -e "$d/MARKER" ] && fail "managed: enableAll=true in the repo's settings beat the managed enableAll=false" \
    || pass "managed: managed-settings.json enableAllProjectMcpServers=false overrides the repository's true"
else
  echo "skip - managed-settings check needs root (it writes $MANAGED_DIR)"
fi

if [ "$FAILS" -eq 0 ]; then echo "all repo-MCP policy checks passed"; else echo "$FAILS check(s) FAILED"; exit 1; fi
