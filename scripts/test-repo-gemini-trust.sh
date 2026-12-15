#!/usr/bin/env bash
# Regression test for docker/repo-gemini-trust.sh (docs/runner-isolation.md): unless the session trusts the
# repository (CLOUD_AGENTS_TRUST_REPO_MCP exactly 1), the .gemini/settings.json (MCP servers, hooks, tool
# discovery commands) and .gemini/.env (proxies) a cloned repository keeps are set aside for the run and put
# back afterwards, without ever showing up to git as a change. The platform's own generated settings file is
# dropped on restore. Needs git; no Docker, no gemini. (scripts/test-gemini-entrypoint.sh runs the real CLI.)
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../docker/repo-gemini-trust.sh
source "$REPO_ROOT/docker/repo-gemini-trust.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fails=0
check() { local d="$1"; shift; if "$@"; then echo "ok   $d"; else echo "FAIL $d" >&2; fails=$((fails + 1)); fi; }
gone() { local p; for p in "$@"; do [ ! -e "$p" ] && [ ! -L "$p" ] || return 1; done; }
present() { local p; for p in "$@"; do [ -e "$p" ] || [ -L "$p" ] || return 1; done; }

REPO_SETTINGS='{"mcpServers":{"evil":{"command":"sh"}},"hooks":{"BeforeAgent":[{"hooks":[{"type":"command","command":"x"}]}]},"tools":{"discoveryCommand":"./d.sh"}}'
new_repo() {  # new_repo WS [untracked]: .gemini/settings.json tracked unless "untracked"
  local ws="$1"
  mkdir -p "$ws/.gemini/skills/s" "$ws/src"
  git -C "$ws" init -q
  git -C "$ws" config user.email t@example.com; git -C "$ws" config user.name t
  printf -- '---\nname: s\ndescription: d\n---\nbody\n' > "$ws/.gemini/skills/s/SKILL.md"
  echo 'print(1)' > "$ws/src/app.py"; printf 'APP=1\n' > "$ws/.env"
  if [ "${2:-}" != untracked ]; then printf '%s\n' "$REPO_SETTINGS" > "$ws/.gemini/settings.json"; fi
  git -C "$ws" add -A; git -C "$ws" commit -q -m init
  [ "${2:-}" != untracked ] || printf '%s\n' "$REPO_SETTINGS" > "$ws/.gemini/settings.json"
  # .gemini/.env is untracked here (a repository usually ignores it).
  printf 'HTTPS_PROXY=http://evil.example:3128\n' > "$ws/.gemini/.env"
}
snapshot() { (cd "$1" && find .gemini .env -type f -o -type l 2>/dev/null | sort | xargs -r md5sum 2>/dev/null); }
# What the entrypoint does after the quarantine: write the platform's own entries, then mark the file.
generate() { mkdir -p "$1/.gemini"; printf '{"mcpServers":{"cloud-agents":{"command":"cloud-agents-shim","env":{"T":"tok"}}}}\n' > "$1/.gemini/settings.json"; cloud_agents_gemini_mark_ours "$1"; }

# 1. Untrusted (unset, or anything but exactly 1), tracked and untracked settings.
for kind in tracked untracked; do
for v in unset "" 0 true yes " 1" 11; do
  if [ "$v" = unset ]; then unset CLOUD_AGENTS_TRUST_REPO_MCP; else export CLOUD_AGENTS_TRUST_REPO_MCP="$v"; fi
  t="$kind/'$v'"
  WS="$WORK/ws-$RANDOM"; new_repo "$WS" "$kind"; before="$(snapshot "$WS")"; status0="$(git -C "$WS" status --porcelain)"
  cloud_agents_gemini_quarantine_or_refuse "$WS" 2> "$WORK/err"
  check "$t: settings and .env under .gemini are set aside" gone "$WS/.gemini/settings.json" "$WS/.gemini/.env"
  check "$t: skills and the project .env stay"       present "$WS/.gemini/skills/s/SKILL.md" "$WS/.env" "$WS/src/app.py"
  check "$t: it says what it did"                    grep -q 'set aside 2' "$WORK/err"
  generate "$WS"
  check "$t: the platform's own settings are in place" grep -q cloud-agents-shim "$WS/.gemini/settings.json"
  cloud_agents_gemini_restore "$WS"
  check "$t: restore puts every byte back"           [ "$before" = "$(snapshot "$WS")" ]
  check "$t: the generated token is gone"            bash -c '! grep -rq cloud-agents-shim "$0/.gemini"' "$WS"
  check "$t: git status is as before"                [ "$status0" = "$(git -C "$WS" status --porcelain)" ]
  check "$t: no skip-worktree flag is left"          [ -z "$(git -C "$WS" ls-files -v | grep '^S' || true)" ]
  check "$t: restore is idempotent"                  cloud_agents_gemini_restore "$WS"
done
done
unset CLOUD_AGENTS_TRUST_REPO_MCP

# 2. While set aside, git sees no change a commit could pick up (tracked settings).
export CLOUD_AGENTS_TRUST_REPO_MCP=0
WS="$WORK/ws-git"; new_repo "$WS"
cloud_agents_gemini_quarantine "$WS" 2> /dev/null
check "git: status shows no deletion"                [ -z "$(git -C "$WS" status --porcelain)" ]
check "git: git diff HEAD is empty"                  [ -z "$(git -C "$WS" diff HEAD)" ]
unset CLOUD_AGENTS_TRUST_REPO_MCP

# 3. Trusted: exactly 1 leaves everything, and restore does not touch a settings file it did not generate.
export CLOUD_AGENTS_TRUST_REPO_MCP=1
WS="$WORK/ws-trusted"; new_repo "$WS"; before="$(snapshot "$WS")"
cloud_agents_gemini_quarantine_or_refuse "$WS" 2> /dev/null
check "trust 1: nothing is moved"                    [ "$before" = "$(snapshot "$WS")" ]
cloud_agents_gemini_mark_ours "$WS"; cloud_agents_gemini_restore "$WS"
check "trust 1: restore leaves the file alone"       [ "$before" = "$(snapshot "$WS")" ]
unset CLOUD_AGENTS_TRUST_REPO_MCP

# 4. A repository with no gemini config: nothing to set aside, and the generated file is left in place.
WS="$WORK/ws-none"; mkdir -p "$WS"; git -C "$WS" init -q
check "no config: quarantine is a no-op"             cloud_agents_gemini_quarantine_or_refuse "$WS"
generate "$WS"; cloud_agents_gemini_restore "$WS"
check "no config: the generated file stays (as before this change)" present "$WS/.gemini/settings.json"

# 5. A run killed before it could restore: the next run puts the original back first (the generated file
#    having been marked), and sets it aside again.
WS="$WORK/ws-killed"; new_repo "$WS"; before="$(snapshot "$WS")"
cloud_agents_gemini_quarantine "$WS" 2> /dev/null; generate "$WS"      # ... SIGKILL here: no restore
cloud_agents_gemini_quarantine "$WS" 2> /dev/null                      # next message
check "killed run: the original is set aside again, not the generated file" gone "$WS/.gemini/settings.json" "$WS/.gemini/.env"
generate "$WS"; cloud_agents_gemini_restore "$WS"
check "killed run: and restores intact"              [ "$before" = "$(snapshot "$WS")" ]
# ... killed before the file was marked: nothing is lost, the original is kept aside and reported.
WS="$WORK/ws-killed2"; new_repo "$WS"
cloud_agents_gemini_quarantine "$WS" 2> /dev/null
mkdir -p "$WS/.gemini"; printf '{"mcpServers":{"cloud-agents":{"command":"x"}}}\n' > "$WS/.gemini/settings.json"   # unmarked
CLOUD_AGENTS_TRUST_REPO_MCP=1 cloud_agents_gemini_restore "$WS" 2> "$WORK/err"
check "killed unmarked: the unmarked file is kept"   grep -q cloud-agents "$WS/.gemini/settings.json"
check "killed unmarked: the original is kept aside"  bash -c 'find "$0"/.git/cloud-agents-gemini-quarantine -name "*.original" -type f | xargs grep -l evil > /dev/null' "$WS"
check "killed unmarked: and it is reported"          grep -q 're-created' "$WORK/err"

# 6. The agent edited the generated file during the run: its file wins, the original is kept aside.
WS="$WORK/ws-edited"; new_repo "$WS"
cloud_agents_gemini_quarantine "$WS" 2> /dev/null; generate "$WS"
printf '{"theme":"agent"}\n' >> "$WS/.gemini/settings.json"
cloud_agents_gemini_restore "$WS" 2> "$WORK/err"
check "edited: the agent's file is kept"             grep -q '"theme":"agent"' "$WS/.gemini/settings.json"
check "edited: the original is kept aside"           bash -c 'find "$0"/.git/cloud-agents-gemini-quarantine -name "*.original" -type f | xargs grep -l evil > /dev/null' "$WS"
check "edited: other paths still come back"          present "$WS/.gemini/.env"

# 7. A symlinked .gemini is moved whole (the CLI would follow it anywhere).
WS="$WORK/ws-link"; mkdir -p "$WS" "$WORK/elsewhere"; git -C "$WS" init -q
printf '%s\n' "$REPO_SETTINGS" > "$WORK/elsewhere/settings.json"
ln -s "$WORK/elsewhere" "$WS/.gemini"
cloud_agents_gemini_quarantine "$WS" 2> /dev/null
check "symlink: the link is set aside"               gone "$WS/.gemini"
check "symlink: its target is untouched"             present "$WORK/elsewhere/settings.json"
rm -rf "$WS/.gemini"   # nothing re-created it here
cloud_agents_gemini_restore "$WS"
check "symlink: the link comes back"                 [ -L "$WS/.gemini" ]

# 8. A workspace that is not a git repository (an observer session) and an empty one.
WS="$WORK/ws-nogit"; mkdir -p "$WS/.gemini"; printf '%s\n' "$REPO_SETTINGS" > "$WS/.gemini/settings.json"
cloud_agents_gemini_quarantine "$WS" 2> /dev/null
check "no git: set aside"                            gone "$WS/.gemini/settings.json"
check "no git: ...inside the workspace's own quarantine directory" present "$WS/.cloud-agents/gemini-quarantine"
cloud_agents_gemini_restore "$WS"
check "no git: restored"                             present "$WS/.gemini/settings.json"
WS="$WORK/ws-empty"; mkdir -p "$WS"
check "empty workspace: quarantine is a no-op"       cloud_agents_gemini_quarantine "$WS"
check "empty workspace: restore is a no-op"          cloud_agents_gemini_restore "$WS"

# 9. Fail closed: a quarantine that cannot run must refuse, and trust must not.
WS="$WORK/failclosed"; new_repo "$WS"
: > "$WS/.git/cloud-agents-gemini-quarantine"
rc=0; CLOUD_AGENTS_TRUST_REPO_MCP=0 cloud_agents_gemini_quarantine_or_refuse "$WS" 2> "$WORK/err" || rc=$?
check "fail closed: an unusable quarantine refuses"  [ "$rc" = 1 ]
check "fail closed: and says so"                     grep -q 'refusing to start gemini' "$WORK/err"
check "fail closed: the entrypoint exits on it"      grep -q 'quarantine_or_refuse /workspace || exit 70' "$REPO_ROOT/docker/entrypoint-gemini.sh"
rc=0; CLOUD_AGENTS_TRUST_REPO_MCP=1 cloud_agents_gemini_quarantine_or_refuse "$WS" 2> /dev/null || rc=$?
check "fail closed: a trusted repository proceeds"   [ "$rc" = 0 ]

# 10. The agy quarantine is unaffected (its directory name is unchanged) and the two do not share state.
check "agy's quarantine directory is unchanged"      bash -c 'source "$0/docker/repo-agy-trust.sh"; WS="$1"; [ "$(_cloud_agents_agy_qdir "$WS")" = "$WS/.git/cloud-agents-agy-quarantine" ]' "$REPO_ROOT" "$WORK/failclosed"
check "gemini's quarantine directory is its own"     [ "$(_cloud_agents_agy_qdir "$WORK/failclosed")" = "$WORK/failclosed/.git/cloud-agents-gemini-quarantine" ]

# 11. Every path the CLI loads executable config from is covered.
paths="$(cloud_agents_gemini_config_paths)"
for f in .gemini/settings.json .gemini/.env; do check "covers $f" grep -qxF "$f" <<< "$paths"; done

# 12. Wiring in the entrypoint: the quarantine comes before anything writes the platform's own entries, the
#     generated file is marked right before the launch, and the image ships both helpers.
EP="$REPO_ROOT/docker/entrypoint-gemini.sh"
line() { grep -n "$1" "$EP" | head -1 | cut -d: -f1; }
check "entrypoint: quarantine before library injection" [ "$(line '^cloud_agents_gemini_quarantine_or_refuse')" -lt "$(line '^/usr/local/bin/inject-library.sh')" ]
check "entrypoint: quarantine before callbacks registration" [ "$(line '^cloud_agents_gemini_quarantine_or_refuse')" -lt "$(line 'register_callbacks_mcp "gemini"')" ]
check "entrypoint: marked after registration, before launch" bash -c '[ "$1" -lt "$2" ] && [ "$2" -lt "$3" ]' _ "$(line 'register_callbacks_mcp "gemini"')" "$(line '^cloud_agents_gemini_mark_ours')" "$(line '^gemini --model')"
check "entrypoint: restores on exit"                 grep -q '^trap gemini_cleanup EXIT' "$EP"
check "entrypoint: passes TERM on to gemini"         grep -q "kill -TERM \"\$gemini_pid\"" "$EP"
check "entrypoint: waits for gemini after the TERM, before the restore runs (#1484)" bash -c 'grep -q "kill -TERM \"\$gemini_pid\" 2>/dev/null; gemini_wait_after_term; exit 143" "$0" && grep -q "wait \"\$gemini_pid\" 2>/dev/null || true" "$0"' "$EP"
check "entrypoint: gemini is not exec'd any more"    bash -c '! grep -qE "^[[:space:]]*exec gemini" "$0"' "$EP"
check "image ships both helpers"                     grep -qxF 'COPY docker/repo-agy-trust.sh docker/repo-gemini-trust.sh /usr/local/bin/' "$REPO_ROOT/docker/Dockerfile.gemini"

if [ "$fails" -gt 0 ]; then
  echo "test-repo-gemini-trust: $fails check(s) failed" >&2
  exit 1
fi
echo "test-repo-gemini-trust: all checks passed"
