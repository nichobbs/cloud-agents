#!/usr/bin/env bash
# Regression test for docker/render-branch-policy.sh (the branch-policy
# rendering logic extracted from inject-library.sh, #732). Exercises the
# REAL function against temp workspaces.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="$REPO_ROOT/docker/render-branch-policy.sh"
[ -f "$HELPER" ] || { echo "test-branch-policy-inject: $HELPER not found" >&2; exit 1; }

# Source the helper to get render_branch_policy in scope
source "$HELPER"

# Use the source file directly when not inside a built container
BRANCH_POLICY_SRC="${BRANCH_POLICY_SRC:-/etc/cloud-agents/branch-policy-rules.md}"
if [ ! -f "$BRANCH_POLICY_SRC" ]; then
    BRANCH_POLICY_SRC="$REPO_ROOT/docker/branch-policy-rules.md"
    [ -f "$BRANCH_POLICY_SRC" ] || { echo "test-branch-policy-inject: branch-policy-rules.md not found" >&2; exit 1; }
fi
export BRANCH_POLICY_SRC

SESSION_GUIDE_SRC="${SESSION_GUIDE_SRC:-/etc/cloud-agents/session-tools-guide.md}"
if [ ! -f "$SESSION_GUIDE_SRC" ]; then
    SESSION_GUIDE_SRC="$REPO_ROOT/docker/session-tools-guide.md"
    [ -f "$SESSION_GUIDE_SRC" ] || { echo "test-branch-policy-inject: session-tools-guide.md not found" >&2; exit 1; }
fi
export SESSION_GUIDE_SRC

fails=0
check() {
  local desc="$1"; shift
  if "$@"; then echo "ok   $desc"; else echo "FAIL $desc" >&2; fails=$((fails + 1)); fi
}

# ── Claude: should write .claude/rules/branch-policy.md ──────────────────────
WS="$(mktemp -d)"
mkdir -p "$WS/.claude"
render_branch_policy "claude" "$WS"
check "claude: branch-policy.md created"  test -f "$WS/.claude/rules/branch-policy.md"
check "claude: content matches source"    diff -q "$BRANCH_POLICY_SRC" "$WS/.claude/rules/branch-policy.md" >/dev/null 2>&1
rm -rf "$WS"

# ── OpenCode: should write .cloud-agents/branch-policy.md + update opencode.json ──
WS="$(mktemp -d)"
cat > "$WS/opencode.json" <<'EOF'
{"instructions": ["AGENTS.md"]}
EOF
render_branch_policy "opencode" "$WS"
check "opencode: branch-policy.md created"    test -f "$WS/.cloud-agents/branch-policy.md"
check "opencode: content matches source"      diff -q "$BRANCH_POLICY_SRC" "$WS/.cloud-agents/branch-policy.md" >/dev/null 2>&1
check "opencode: opencode.json updated"       grep -q "branch-policy.md" "$WS/opencode.json"
rm -rf "$WS"

# ── Gemini: should write GEMINI.md when absent ───────────────────────────────
WS="$(mktemp -d)"
render_branch_policy "gemini" "$WS"
check "gemini: GEMINI.md created"         test -f "$WS/GEMINI.md"
check "gemini: content matches source"    diff -q "$BRANCH_POLICY_SRC" "$WS/GEMINI.md" >/dev/null 2>&1
rm -rf "$WS"

# ── Gemini: should NOT clobber existing GEMINI.md ────────────────────────────
WS="$(mktemp -d)"
echo "# My custom GEMINI.md" > "$WS/GEMINI.md"
ORIGINAL=$(cat "$WS/GEMINI.md")
render_branch_policy "gemini" "$WS"
NEW=$(cat "$WS/GEMINI.md")
check "gemini: existing GEMINI.md preserved"  bash -c "[ \"$ORIGINAL\" = \"$NEW\" ]"
rm -rf "$WS"

# ── Codex: should NOT write any branch-policy file ───────────────────────────
WS="$(mktemp -d)"
mkdir -p "$WS/.claude"
render_branch_policy "codex" "$WS"
check "codex: no .claude/rules/branch-policy.md"  bash -c "[ ! -f '$WS/.claude/rules/branch-policy.md' ]"
check "codex: no .cloud-agents/branch-policy.md"   bash -c "[ ! -f '$WS/.cloud-agents/branch-policy.md' ]"
check "codex: no GEMINI.md"                        bash -c "[ ! -f '$WS/GEMINI.md' ]"
rm -rf "$WS"

# ── Session guide: claude gets a second rules file ───────────────────────────
WS="$(mktemp -d)"
render_session_guide "claude" "$WS"
check "guide/claude: session-tools.md created"  test -f "$WS/.claude/rules/session-tools.md"
check "guide/claude: content matches source"    diff -q "$SESSION_GUIDE_SRC" "$WS/.claude/rules/session-tools.md" >/dev/null 2>&1
rm -rf "$WS"

# ── Session guide: opencode gets a file + instructions entry ─────────────────
WS="$(mktemp -d)"
cat > "$WS/opencode.json" <<'EOF'
{"instructions": ["AGENTS.md"]}
EOF
render_branch_policy "opencode" "$WS"
render_session_guide "opencode" "$WS"
check "guide/opencode: session-tools.md created"    test -f "$WS/.cloud-agents/session-tools.md"
check "guide/opencode: opencode.json lists it"      grep -q "session-tools.md" "$WS/opencode.json"
check "guide/opencode: branch policy entry intact"  grep -q "branch-policy.md" "$WS/opencode.json"
rm -rf "$WS"

# ── Session guide: gemini appends to OUR GEMINI.md, once, never a user's ─────
WS="$(mktemp -d)"
render_branch_policy "gemini" "$WS"
render_session_guide "gemini" "$WS"
check "guide/gemini: appended to our GEMINI.md"  grep -q "^# Session Visibility" "$WS/GEMINI.md"
BEFORE=$(wc -c < "$WS/GEMINI.md")
render_session_guide "gemini" "$WS"
AFTER=$(wc -c < "$WS/GEMINI.md")
check "guide/gemini: second render is a no-op"   bash -c "[ \"$BEFORE\" -eq \"$AFTER\" ]"
rm -rf "$WS"

WS="$(mktemp -d)"
echo "# My custom GEMINI.md" > "$WS/GEMINI.md"
render_session_guide "gemini" "$WS"
check "guide/gemini: user GEMINI.md untouched"   bash -c "! grep -q 'Session Visibility' '$WS/GEMINI.md'"
rm -rf "$WS"

# ── Session guide: codex writes nothing (prompt prefix instead) ──────────────
WS="$(mktemp -d)"
render_session_guide "codex" "$WS"
check "guide/codex: no files written"  bash -c "[ -z \"\$(ls -A '$WS')\" ]"
rm -rf "$WS"

# ── Hand-off runs get the hand-off variant: stay on the branch, never push (#1440) ─
HANDOFF_SRC="${BRANCH_POLICY_HANDOFF_SRC:-/etc/cloud-agents/branch-policy-handoff.md}"
if [ ! -f "$HANDOFF_SRC" ]; then
    HANDOFF_SRC="$REPO_ROOT/docker/branch-policy-handoff.md"
    [ -f "$HANDOFF_SRC" ] || { echo "test-branch-policy-inject: branch-policy-handoff.md not found" >&2; exit 1; }
fi
export BRANCH_POLICY_HANDOFF_SRC="$HANDOFF_SRC"

WS="$(mktemp -d)"
CLOUD_AGENTS_HANDOFF=1 render_branch_policy "claude" "$WS"
check "handoff/claude: the hand-off variant is rendered"   cmp -s "$HANDOFF_SRC" "$WS/.claude/rules/branch-policy.md"
check "handoff/claude: it does not tell the agent to push" bash -c "! grep -q 'git push -u' '$WS/.claude/rules/branch-policy.md'"
check "handoff/claude: it does not tell it to rename"      bash -c "! grep -q 'git branch -m' '$WS/.claude/rules/branch-policy.md'"
check "handoff/claude: it says not to push"                grep -q 'Do NOT run `git push`' "$WS/.claude/rules/branch-policy.md"
rm -rf "$WS"

WS="$(mktemp -d)"
CLOUD_AGENTS_HANDOFF=0 render_branch_policy "claude" "$WS"
check "handoff: only exactly 1 selects the variant"        cmp -s "$BRANCH_POLICY_SRC" "$WS/.claude/rules/branch-policy.md"
rm -rf "$WS"

WS="$(mktemp -d)"
render_branch_policy "claude" "$WS"
check "handoff: an ordinary run keeps the usual policy"    cmp -s "$BRANCH_POLICY_SRC" "$WS/.claude/rules/branch-policy.md"
rm -rf "$WS"

WS="$(mktemp -d)"
CLOUD_AGENTS_HANDOFF=1 BRANCH_POLICY_HANDOFF_SRC=/nonexistent/handoff.md render_branch_policy "claude" "$WS"
check "handoff: a missing variant falls back to the usual" cmp -s "$BRANCH_POLICY_SRC" "$WS/.claude/rules/branch-policy.md"
rm -rf "$WS"

WS="$(mktemp -d)"
CLOUD_AGENTS_HANDOFF=1 render_branch_policy "gemini" "$WS"
render_session_guide "gemini" "$WS"
check "handoff/gemini: the variant is GEMINI.md"           grep -q "^# Branch Policy (hand-off run)" "$WS/GEMINI.md"
check "handoff/gemini: the session guide still appends"    grep -q "^# Session Visibility" "$WS/GEMINI.md"
rm -rf "$WS"

if [ "$fails" -ne 0 ]; then
  echo "==> test-branch-policy-inject: ${fails} check(s) failed" >&2
  exit 1
fi
echo "==> test-branch-policy-inject: all checks passed"
