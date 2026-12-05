#!/usr/bin/env bash
# Regression test for docker/entrypoint.sh's clone_into_workspace (#1345): a /workspace volume that
# already holds a stray non-git file (a `core` dump from an old image) must still get the repository
# instead of failing with "destination path ... is not an empty directory".
#
# Extracts the REAL function from entrypoint.sh (between its BEGIN/END markers) and runs it against
# temp directories and a local file:// repository, so it needs git only, no Docker.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENTRYPOINT="$REPO_ROOT/docker/entrypoint.sh"
[ -f "$ENTRYPOINT" ] || { echo "test-entrypoint-clone: $ENTRYPOINT not found" >&2; exit 1; }

FUNC="$(sed -n '/^# BEGIN clone_into_workspace$/,/^# END clone_into_workspace$/p' "$ENTRYPOINT")"
[ -n "$FUNC" ] || { echo "FAIL: clone_into_workspace markers not found in entrypoint.sh" >&2; exit 1; }
eval "$FUNC"

fails=0
check() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then echo "ok   $desc"; else echo "FAIL $desc" >&2; fails=$((fails + 1)); fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_CONFIG_SYSTEM=/dev/null
git config --global user.email t@example.com
git config --global user.name t
git config --global init.defaultBranch main

SRC="$WORK/src"
git init -q "$SRC"
echo hello > "$SRC/README.md"
echo tracked > "$SRC/core"
git -C "$SRC" add -A
git -C "$SRC" commit -q -m init
git -C "$SRC" branch work
URL="file://$SRC"

# Case 1: missing destination -> plain clone.
D1="$WORK/d1"
check "missing dir: clone succeeds" clone_into_workspace "$URL" main "$D1"
check "missing dir: README present" test -f "$D1/README.md"

# Case 2: empty destination -> plain clone.
D2="$WORK/d2"; mkdir "$D2"
check "empty dir: clone succeeds" clone_into_workspace "$URL" main "$D2"
check "empty dir: .git present" test -d "$D2/.git"

# Case 3: a stray file and a stray dotfile, no .git -> clone succeeds, strays kept, tree populated.
D3="$WORK/d3"; mkdir "$D3"
echo junk > "$D3/stray.bin"; echo hid > "$D3/.hidden"
check "stray files: clone succeeds" clone_into_workspace "$URL" work "$D3"
check "stray files: .git present" test -d "$D3/.git"
check "stray files: README restored" test -f "$D3/README.md"
check "stray files: requested branch checked out" test "$(git -C "$D3" rev-parse --abbrev-ref HEAD)" = work
check "stray file kept" test "$(cat "$D3/stray.bin")" = junk
check "stray dotfile kept" test "$(cat "$D3/.hidden")" = hid
check "no temp clone dir left" test -z "$(find "$D3" -maxdepth 1 -name '.clone-tmp.*')"
check "only the strays are untracked" test "$(git -C "$D3" status --porcelain | sort | tr '\n' ' ')" = "?? .hidden ?? stray.bin "

# Case 4: a stray file with the same name as a tracked one -> the repository's copy wins.
D4="$WORK/d4"; mkdir "$D4"
echo coredump > "$D4/core"
check "colliding stray: clone succeeds" clone_into_workspace "$URL" main "$D4"
check "colliding stray: tracked content wins" test "$(cat "$D4/core")" = tracked
check "colliding stray: tree clean" test -z "$(git -C "$D4" status --porcelain)"

# Case 5: failed clone (bad branch) -> non-zero, no temp dir or .git left behind.
D5="$WORK/d5"; mkdir "$D5"
echo junk > "$D5/stray.bin"
if clone_into_workspace "$URL" nope "$D5" >/dev/null 2>&1; then
    echo "FAIL bad branch: clone should fail" >&2; fails=$((fails + 1))
else
    echo "ok   bad branch: clone fails"
fi
check "bad branch: no temp dir left" test -z "$(find "$D5" -maxdepth 1 -name '.clone-tmp.*')"
check "bad branch: no .git left" test ! -e "$D5/.git"

# Drift pin: the entrypoint must call the function, not a bare clone into /workspace.
check "entrypoint calls clone_into_workspace" grep -q 'clone_into_workspace "${REPO_URL}" "${BRANCH}" /workspace' "$ENTRYPOINT"
check "entrypoint has no bare clone into /workspace" test -z "$(grep -n 'git clone .* /workspace$' "$ENTRYPOINT")"

if [ "$fails" -ne 0 ]; then echo "test-entrypoint-clone: $fails check(s) failed" >&2; exit 1; fi
echo "test-entrypoint-clone: all checks passed"
