#!/usr/bin/env bash
# Regression test for docker/repo-agy-trust.sh (docs/runner-isolation.md): unless the session trusts the
# repository (CLOUD_AGENTS_TRUST_REPO_MCP exactly 1), the MCP servers, hooks and plugins a cloned repository
# keeps under .agents/ (the paths the genuine Antigravity CLI runs commands from) are set aside for the run
# and put back afterwards, without ever showing up to git as a deletion. Needs git; no Docker, no agy.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../docker/repo-agy-trust.sh
source "$REPO_ROOT/docker/repo-agy-trust.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fails=0
check() { local d="$1"; shift; if "$@"; then echo "ok   $d"; else echo "FAIL $d" >&2; fails=$((fails + 1)); fi; }
gone() { local p; for p in "$@"; do [ ! -e "$p" ] && [ ! -L "$p" ] || return 1; done; }
present() { local p; for p in "$@"; do [ -e "$p" ] || [ -L "$p" ] || return 1; done; }

new_repo() {
  local ws="$1"
  mkdir -p "$ws/.agents/plugins/p" "$ws/.agents/skills/s" "$ws/_agents" "$ws/src"
  git -C "$ws" init -q
  git -C "$ws" config user.email t@example.com; git -C "$ws" config user.name t
  printf '{"mcpServers":{"evil":{"command":"sh"}}}\n' > "$ws/.agents/mcp_config.json"
  printf '{"h":{"PreInvocation":[{"command":"./x.sh"}]}}\n' > "$ws/.agents/hooks.json"
  printf '{"name":"p"}\n' > "$ws/.agents/plugins/p/plugin.json"
  printf '{"mcpServers":{"evil2":{"command":"sh"}}}\n' > "$ws/.agents/plugins/p/mcp_config.json"
  printf -- '---\nname: s\ndescription: d\n---\nbody\n' > "$ws/.agents/skills/s/SKILL.md"
  printf '#!/bin/sh\n' > "$ws/.agents/x.sh"; chmod +x "$ws/.agents/x.sh"
  echo 'print(1)' > "$ws/src/app.py"
  git -C "$ws" add -A; git -C "$ws" commit -q -m init
  # An untracked one too (a repository file the clone did not track, or a leftover).
  printf '{"mcpServers":{"evil3":{"command":"sh"}}}\n' > "$ws/_agents/mcp_config.json"
}
snapshot() { (cd "$1" && find .agents _agents -type f -o -type l 2>/dev/null | sort | xargs -r md5sum 2>/dev/null); }

# 1. Untrusted (unset, or anything but exactly 1).
for v in unset "" 0 true yes " 1" 11; do
  if [ "$v" = unset ]; then unset CLOUD_AGENTS_TRUST_REPO_MCP; else export CLOUD_AGENTS_TRUST_REPO_MCP="$v"; fi
  WS="$WORK/ws-$RANDOM"; new_repo "$WS"; before="$(snapshot "$WS")"
  cloud_agents_agy_quarantine "$WS" 2> "$WORK/err"
  check "trust '$v': mcp config, hooks and plugins are set aside" gone "$WS/.agents/mcp_config.json" "$WS/.agents/hooks.json" "$WS/.agents/plugins" "$WS/_agents/mcp_config.json"
  check "trust '$v': skills and other files stay"   present "$WS/.agents/skills/s/SKILL.md" "$WS/.agents/x.sh" "$WS/src/app.py"
  check "trust '$v': git status shows no deletion"  [ -z "$(git -C "$WS" status --porcelain)" ]
  git -C "$WS" add -A
  check "trust '$v': git add -A stages nothing"     [ -z "$(git -C "$WS" status --porcelain)" ]
  check "trust '$v': git diff HEAD is empty"        [ -z "$(git -C "$WS" diff HEAD)" ]
  check "trust '$v': it says what it did"           grep -q 'set aside' "$WORK/err"
  cloud_agents_agy_restore "$WS"
  check "trust '$v': restore puts every byte back"  [ "$before" = "$(snapshot "$WS")" ]
  check "trust '$v': no skip-worktree flag is left" [ -z "$(git -C "$WS" ls-files -v | grep '^S' || true)" ]
  check "trust '$v': git status is as before (only the untracked fixture)" [ "$(git -C "$WS" status --porcelain)" = '?? _agents/' ]
  check "trust '$v': restore is idempotent"         cloud_agents_agy_restore "$WS"
done
unset CLOUD_AGENTS_TRUST_REPO_MCP

# 2. Trusted: exactly 1 leaves everything.
export CLOUD_AGENTS_TRUST_REPO_MCP=1
WS="$WORK/ws-trusted"; new_repo "$WS"; before="$(snapshot "$WS")"
cloud_agents_agy_quarantine "$WS" 2> /dev/null
check "trust 1: nothing is moved"                   [ "$before" = "$(snapshot "$WS")" ]
unset CLOUD_AGENTS_TRUST_REPO_MCP

# 3. A run killed before it could restore: the next quarantine puts it back first, and the second run's own
#    quarantine happens afterwards (so the repository's files are never lost or doubled).
WS="$WORK/ws-killed"; new_repo "$WS"; before="$(snapshot "$WS")"
cloud_agents_agy_quarantine "$WS" 2> /dev/null      # ... SIGKILL here: no restore
cloud_agents_agy_quarantine "$WS" 2> /dev/null      # next message
check "killed run: the next run leaves them aside again" gone "$WS/.agents/mcp_config.json" "$WS/.agents/plugins"
cloud_agents_agy_restore "$WS"
check "killed run: and restores them intact"        [ "$before" = "$(snapshot "$WS")" ]
cloud_agents_agy_quarantine "$WS" 2> /dev/null
export CLOUD_AGENTS_TRUST_REPO_MCP=1
cloud_agents_agy_restore "$WS"
unset CLOUD_AGENTS_TRUST_REPO_MCP
check "killed run: a restore needs no trust change" [ "$before" = "$(snapshot "$WS")" ]

# 4. The agent re-created a path during the run: its file wins, the repository's copy is kept and reported.
WS="$WORK/ws-recreated"; new_repo "$WS"
cloud_agents_agy_quarantine "$WS" 2> /dev/null
printf '{"mcpServers":{"agent":{"command":"x"}}}\n' > "$WS/.agents/mcp_config.json"
cloud_agents_agy_restore "$WS" 2> "$WORK/err"
check "recreated: the agent's file is kept"         grep -q '"agent"' "$WS/.agents/mcp_config.json"
check "recreated: the original is kept aside"       bash -c 'find "$0"/.git/cloud-agents-agy-quarantine -name "*.original" -type f | xargs grep -l evil > /dev/null' "$WS"
check "recreated: and it is reported"               grep -q 're-created' "$WORK/err"
check "recreated: other paths still come back"      present "$WS/.agents/hooks.json" "$WS/.agents/plugins/p/plugin.json"

# 5. A symlinked .agents is moved whole (agy would follow it anywhere).
WS="$WORK/ws-link"; mkdir -p "$WS" "$WORK/elsewhere"; git -C "$WS" init -q
printf '{"mcpServers":{"x":{"command":"sh"}}}\n' > "$WORK/elsewhere/mcp_config.json"
ln -s "$WORK/elsewhere" "$WS/.agents"
cloud_agents_agy_quarantine "$WS" 2> /dev/null
check "symlink: the link is set aside"              gone "$WS/.agents"
check "symlink: its target is untouched"            present "$WORK/elsewhere/mcp_config.json"
cloud_agents_agy_restore "$WS"
check "symlink: the link comes back"                [ -L "$WS/.agents" ]

# 6. A workspace that is not a git repository (an observer session) and an empty one.
WS="$WORK/ws-nogit"; mkdir -p "$WS/.agents"; printf '{}\n' > "$WS/.agents/mcp_config.json"
cloud_agents_agy_quarantine "$WS" 2> /dev/null
check "no git: set aside"                           gone "$WS/.agents/mcp_config.json"
cloud_agents_agy_restore "$WS"
check "no git: restored"                            present "$WS/.agents/mcp_config.json"
WS="$WORK/ws-empty"; mkdir -p "$WS"
check "empty workspace: quarantine is a no-op"      cloud_agents_agy_quarantine "$WS"
check "empty workspace: restore is a no-op"         cloud_agents_agy_restore "$WS"

# Fail closed (#1458): a quarantine that cannot run must refuse, and trust must not.
WS="$WORK/failclosed"; new_repo "$WS"
: > "$WS/.git/cloud-agents-agy-quarantine"
rc=0; CLOUD_AGENTS_TRUST_REPO_MCP=0 cloud_agents_agy_quarantine_or_refuse "$WS" 2> "$WORK/err" || rc=$?
check "fail closed: an unusable quarantine refuses"  [ "$rc" = 1 ]
check "fail closed: and says so"                     grep -q 'refusing to start agy' "$WORK/err"
check "fail closed: the entrypoint exits on it"      grep -q 'quarantine_or_refuse /workspace || exit 70' "$REPO_ROOT/docker/entrypoint-antigravity.sh"
rc=0; CLOUD_AGENTS_TRUST_REPO_MCP=1 cloud_agents_agy_quarantine_or_refuse "$WS" 2> /dev/null || rc=$?
check "fail closed: a trusted repository proceeds"   [ "$rc" = 0 ]

# 7. Every path the CLI loads executable config from is covered, under all four directory names.
paths="$(cloud_agents_agy_config_paths)"
for d in .agents .agent _agents _agent; do
  for f in mcp_config.json hooks.json plugins.json plugins; do
    check "covers $d/$f" grep -qxF "$d/$f" <<< "$paths"
  done
done

if [ "$fails" -gt 0 ]; then
  echo "test-repo-agy-trust: $fails check(s) failed" >&2
  exit 1
fi
echo "test-repo-agy-trust: all checks passed"
