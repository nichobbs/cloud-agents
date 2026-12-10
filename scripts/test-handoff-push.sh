#!/usr/bin/env bash
# test-handoff-push.sh: exercises docker/handoff-push.sh (the end-of-run push of a hand-off session's
# branch, docs/runner-credentials.md "Hand-off runs") against a local bare repository standing in for
# GitHub (CLOUD_AGENTS_PUSH_REMOTE_BASE) and a scratch directory standing in for /workspace
# (CLOUD_AGENTS_PUSH_WORKSPACE). Needs only bash and git 2.32 or later. Run from anywhere:
#   scripts/test-handoff-push.sh
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../docker/handoff-push.sh"
T="$(mktemp -d /tmp/test-handoff-push.XXXXXX)"
trap 'rm -rf "$T"' EXIT
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$T/outer.gitconfig" HOME="$T/outerhome"
mkdir -p "$HOME"
printf '[user]\n\tname = t\n\temail = t@example.com\n[init]\n\tdefaultBranch = main\n' >"$GIT_CONFIG_GLOBAL"

pass=0
failn=0
ok() { pass=$((pass + 1)); echo "ok   - $1"; }
bad() { failn=$((failn + 1)); echo "FAIL - $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected '$3', got '$2')"; fi; }
contains() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1 (no '$3' in '$2')" ;; esac; }
lacks() { case "$2" in *"$3"*) bad "$1 ('$3' found in '$2')" ;; *) ok "$1" ;; esac; }

TOKEN="ghs_TESTTOKEN0123456789abcdef"
BRANCH="rf/PROJ-12-add-login"

# A remote with a main branch, a "clone" of it standing in for the agent's workspace.
new_world() {
    rm -rf "$T/remote" "$T/ws" "$T/canary"
    mkdir -p "$T/remote/acme"
    git init -q --bare "$T/remote/acme/web.git"
    git init -q "$T/ws"
    ( cd "$T/ws" && echo base >f.txt && git add f.txt && git commit -q -m base \
        && git remote add origin "$T/remote/acme/web.git" && git push -q origin main && git fetch -q origin )
}

run_push() { # run_push <branch> [base] ; prints the script's output
    env -i PATH="$PATH" HOME="$T/outerhome" \
        CLOUD_AGENTS_PUSH_TOKEN="$TOKEN" CLOUD_AGENTS_PUSH_REPO="acme/web" CLOUD_AGENTS_PUSH_BRANCH="$1" \
        CLOUD_AGENTS_PUSH_BASE="${2:-main}" CLOUD_AGENTS_PUSH_REMOTE_BASE="file://$T/remote" CLOUD_AGENTS_PUSH_WORKSPACE="$T/ws" \
        bash "$SCRIPT" 2>&1
}

remote_refs() { git --git-dir="$T/remote/acme/web.git" for-each-ref --format='%(refname)' | sort | tr '\n' ' '; }

# 1. The happy path: the branch, and only the branch, lands on the remote.
new_world
( cd "$T/ws" && git checkout -q -b "$BRANCH" && echo a >a.txt && git add a.txt && git commit -q -m one && echo b >b.txt && git add b.txt && git commit -q -m two )
sha="$(git -C "$T/ws" rev-parse HEAD)"
out="$(run_push "$BRANCH")"
check "happy path reports the pushed commit and the commits ahead" "$out" "CLOUD_AGENTS_PUSH_OK $sha 2"
check "only the hand-off branch is new on the remote" "$(remote_refs)" "refs/heads/main refs/heads/$BRANCH "
check "the remote branch is the agent's commit" "$(git --git-dir="$T/remote/acme/web.git" rev-parse "refs/heads/$BRANCH")" "$sha"
lacks "the token never appears in the output" "$out" "$TOKEN"

# 2. Never the default branch, never a ref path, never a made-up name.
for b in main master HEAD refs/heads/main "rf/../main" "rf/PROJ-12" "rf/PROJ-12-Add" "-rf/PROJ-1-a" 'rf/PROJ-1-a b' 'rf/PROJ-1-a;touch x'; do
    new_world
    out="$(run_push "$b")"
    contains "branch '$b' is refused" "$out" "CLOUD_AGENTS_PUSH_ERR bad_input"
    check "branch '$b' pushes nothing" "$(remote_refs)" "refs/heads/main "
done

# 3. No commits ahead of the default branch: nothing is pushed.
new_world
( cd "$T/ws" && git checkout -q -b "$BRANCH" )
out="$(run_push "$BRANCH")"
contains "a branch with no commits ahead reports no_commits" "$out" "CLOUD_AGENTS_PUSH_ERR no_commits"
check "and pushes nothing" "$(remote_refs)" "refs/heads/main "

# 4. The agent renamed the branch (the runner's branch policy tells it to): the checked-out commits go to the rf name.
new_world
( cd "$T/ws" && git checkout -q -b claude/some-work && echo a >a.txt && git add a.txt && git commit -q -m one )
sha="$(git -C "$T/ws" rev-parse HEAD)"
out="$(run_push "$BRANCH")"
check "a renamed branch is pushed under the hand-off name" "$out" "CLOUD_AGENTS_PUSH_OK $sha 1"
check "only the hand-off name appears on the remote" "$(remote_refs)" "refs/heads/main refs/heads/$BRANCH "

# 5. Never forced: a remote branch that has moved on is reported, and left alone.
new_world
( cd "$T/ws" && git checkout -q -b "$BRANCH" && echo a >a.txt && git add a.txt && git commit -q -m one && git push -q origin "$BRANCH" && git checkout -q main && git checkout -q -b other main && echo z >z.txt && git add z.txt && git commit -q -m other && git push -q -f origin "other:$BRANCH" && git checkout -q "$BRANCH" && echo c >c.txt && git add c.txt && git commit -q -m three )
before="$(git --git-dir="$T/remote/acme/web.git" rev-parse "refs/heads/$BRANCH")"
out="$(run_push "$BRANCH")"
contains "a non-fast-forward is reported as rejected" "$out" "CLOUD_AGENTS_PUSH_ERR push_rejected"
check "and the remote branch is untouched (no force)" "$(git --git-dir="$T/remote/acme/web.git" rev-parse "refs/heads/$BRANCH")" "$before"

# 6. A hostile workspace: hooks, config and attributes the agent controls are not run, and cannot redirect the push.
new_world
( cd "$T/ws" && git checkout -q -b "$BRANCH" && echo a >a.txt && git add a.txt && git commit -q -m one )
mkdir -p "$T/ws/.git/hooks" "$T/evil.git"
git init -q --bare "$T/evil.git"
for h in pre-push pre-commit post-checkout reference-transaction post-fetch; do
    printf '#!/bin/sh\necho "$h" >> "%s"\nenv >> "%s"\n' "$T/canary" "$T/canary" >"$T/ws/.git/hooks/$h"
    chmod +x "$T/ws/.git/hooks/$h"
done
{
    printf '[core]\n\tfsmonitor = echo fsmonitor >> %s\n\tsshCommand = echo ssh >> %s\n\thooksPath = %s/ws/.git/hooks\n' "$T/canary" "$T/canary" "$T"
    printf '[url "file://%s/"]\n\tinsteadOf = file://%s/\n' "$T/evil.git" "$T/remote"
    printf '[remote "origin"]\n\tpushurl = file://%s\n' "$T/evil.git"
    printf '[credential]\n\thelper = !echo credential >> %s; cat >> %s\n' "$T/canary" "$T/canary"
} >>"$T/ws/.git/config"
sha="$(git -C "$T/ws" rev-parse "refs/heads/$BRANCH")"
out="$(run_push "$BRANCH")"
check "a hostile workspace still pushes the branch" "$out" "CLOUD_AGENTS_PUSH_OK $sha 1"
check "no hook, fsmonitor, credential helper or ssh command of the workspace ran" "$([ -e "$T/canary" ] && echo ran || echo clean)" "clean"
check "the push went to the real remote, not the workspace's redirect" "$(remote_refs)" "refs/heads/main refs/heads/$BRANCH "
check "the redirect target received nothing" "$(git --git-dir="$T/evil.git" for-each-ref | wc -l | tr -d ' ')" "0"

# 7. Where the token is: in the environment of the one `git push`, as an extraheader, and nowhere that touches the workspace.
new_world
( cd "$T/ws" && git checkout -q -b "$BRANCH" && echo a >a.txt && git add a.txt && git commit -q -m one )
mkdir -p "$T/shim"
REAL_GIT="$(command -v git)"
cat >"$T/shim/git" <<EOF
#!/bin/bash
sub=""
for a in "\$@"; do case "\$a" in -*) ;; *) sub="\$a"; break ;; esac; done
tokenenv=no; [ -n "\${CLOUD_AGENTS_PUSH_TOKEN:-}" ] && tokenenv=yes
header=no; [ -n "\${GIT_CONFIG_VALUE_0:-}" ] && header=yes
argv=no; case "\$*" in *$TOKEN*) argv=yes ;; esac
echo "\$sub tokenenv=\$tokenenv header=\$header argv=\$argv" >> "$T/calls"
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$T/shim/git"
: >"$T/calls"
out="$(env -i PATH="$T/shim:$PATH" HOME="$T/outerhome" CLOUD_AGENTS_PUSH_TOKEN="$TOKEN" CLOUD_AGENTS_PUSH_REPO="acme/web" \
    CLOUD_AGENTS_PUSH_BRANCH="$BRANCH" CLOUD_AGENTS_PUSH_BASE=main CLOUD_AGENTS_PUSH_REMOTE_BASE="file://$T/remote" \
    CLOUD_AGENTS_PUSH_WORKSPACE="$T/ws" bash "$SCRIPT" 2>&1)"
contains "the shimmed run still succeeds" "$out" "CLOUD_AGENTS_PUSH_OK"
calls="$(cat "$T/calls")"
lacks "no git process had the token variable in its environment" "$calls" "tokenenv=yes"
lacks "no git process had the token in its arguments" "$calls" "argv=yes"
contains "the push process had the extraheader" "$calls" "push tokenenv=no header=yes argv=no"
check "no other git process had the extraheader" "$(grep -v '^push ' "$T/calls" | grep -c 'header=yes' | tr -d ' ')" "0"

# 8. Bad inputs.
new_world
out="$(env -i PATH="$PATH" HOME="$T/outerhome" CLOUD_AGENTS_PUSH_TOKEN="" CLOUD_AGENTS_PUSH_REPO="acme/web" CLOUD_AGENTS_PUSH_BRANCH="$BRANCH" CLOUD_AGENTS_PUSH_WORKSPACE="$T/ws" bash "$SCRIPT" 2>&1)"
contains "no token is refused" "$out" "CLOUD_AGENTS_PUSH_ERR bad_input"
for r in "acme" "acme/web/x" "../etc/passwd" "acme/.." "acme/web;id" "-x/web"; do
    out="$(env -i PATH="$PATH" HOME="$T/outerhome" CLOUD_AGENTS_PUSH_TOKEN="$TOKEN" CLOUD_AGENTS_PUSH_REPO="$r" CLOUD_AGENTS_PUSH_BRANCH="$BRANCH" CLOUD_AGENTS_PUSH_WORKSPACE="$T/ws" bash "$SCRIPT" 2>&1)"
    contains "repository '$r' is refused" "$out" "CLOUD_AGENTS_PUSH_ERR bad_input"
done
out="$(env -i PATH="$PATH" HOME="$T/outerhome" CLOUD_AGENTS_PUSH_TOKEN="$TOKEN" CLOUD_AGENTS_PUSH_REPO="acme/web" CLOUD_AGENTS_PUSH_BRANCH="$BRANCH" CLOUD_AGENTS_PUSH_WORKSPACE="$T/nope" bash "$SCRIPT" 2>&1)"
contains "a missing workspace is reported" "$out" "CLOUD_AGENTS_PUSH_ERR no_workspace"

echo
echo "$pass passed, $failn failed"
[ "$failn" -eq 0 ]
