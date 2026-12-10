#!/bin/bash
# docker/handoff-push.sh: push the one `rf/<KEY>-<NUM>-<slug>` branch of a hand-off session from its
# workspace to GitHub, at the end of a successful run (docs/rangefinder-handoff.md decision 1,
# docs/runner-credentials.md "Hand-off runs"). Runs ONLY as the `push` inspect mode of a harness
# image (each entrypoint execs it before anything else), in a short-lived container the API starts
# after the run: no agent is running, the workspace is mounted read-only, and the only credential is
# the one-repository push token the API minted for this step.
#
# Inputs (environment, set by the API from CloudAgents.HandoffPush.pushEnvs; the agent chooses none):
#   CLOUD_AGENTS_PUSH_TOKEN   installation token, contents: write + pull_requests: write, one repository
#   CLOUD_AGENTS_PUSH_REPO    owner/name
#   CLOUD_AGENTS_PUSH_BRANCH  the hand-off branch
#   CLOUD_AGENTS_PUSH_BASE    the default branch, to count commits ahead (optional)
#   CLOUD_AGENTS_PUSH_REMOTE_BASE, CLOUD_AGENTS_PUSH_WORKSPACE  test hooks only (defaults https://github.com
#                             and /workspace); the API never sets them and the agent is not running
#
# The workspace belongs to the agent, so nothing in it is trusted: its .git/config, hooks and
# attributes could run code or redirect a push. So git never pushes FROM the agent's repository:
#   1. the token is read into a shell variable and unset from the environment, so no process that
#      touches the agent's files ever sees it;
#   2. a fresh bare repository (no hooks, no template, our own global config, no system config) is
#      made in /tmp, borrows the workspace's objects through `objects/info/alternates`, and fetches
#      the branch (or the checked-out HEAD when the agent renamed the branch) from /workspace;
#   3. the push runs from that clean repository to https://github.com/<repo>.git with the token in
#      the process environment of that one `git push` only, as an http extraheader (never in argv or
#      in a config file), one explicit refspec, no `+`, no --force, no --all, no --mirror.
# Output is only marker lines (docker_manager parses them with CloudAgents.HandoffPush.parsePushLog):
#   CLOUD_AGENTS_PUSH_OK <commit sha> <commits ahead of the default branch | unknown>
#   CLOUD_AGENTS_PUSH_ERR <code>  [then CLOUD_AGENTS_PUSH_DETAIL <one sanitised line>]
# It always exits 0, like the other inspect modes, so the container reads as complete.
set -u
set +x
umask 077

fail() {
    echo "CLOUD_AGENTS_PUSH_ERR $1"
    if [ -n "${2:-}" ]; then
        echo "CLOUD_AGENTS_PUSH_DETAIL $2"
    fi
    exit 0
}

# 1. Take the token out of the environment first thing.
TOKEN="${CLOUD_AGENTS_PUSH_TOKEN:-}"
unset CLOUD_AGENTS_PUSH_TOKEN
REPO="${CLOUD_AGENTS_PUSH_REPO:-}"
BRANCH="${CLOUD_AGENTS_PUSH_BRANCH:-}"
BASE="${CLOUD_AGENTS_PUSH_BASE:-}"
REMOTE_BASE="${CLOUD_AGENTS_PUSH_REMOTE_BASE:-https://github.com}"
WS="${CLOUD_AGENTS_PUSH_WORKSPACE:-/workspace}"

# Validate every input again here (the API validated them; the script does not rely on that).
[ -n "$TOKEN" ] || fail bad_input "no token"
[[ "$REPO" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}$ ]] || fail bad_input "bad repository"
case "$REPO" in */.|*/..|*/.git) fail bad_input "bad repository" ;; esac
[[ "$BRANCH" =~ ^rf/[A-Za-z][A-Za-z0-9]{0,15}-[0-9]{1,9}-[a-z0-9]+(-[a-z0-9]+)*$ ]] || fail bad_input "not a hand-off branch"
[ "${#BRANCH}" -le 100 ] || fail bad_input "branch too long"
if [ -n "$BASE" ]; then
    [[ "$BASE" =~ ^[A-Za-z0-9._/-]{1,100}$ ]] || fail bad_input "bad base branch"
    case "$BASE" in -*|*..*|/*|*/) fail bad_input "bad base branch" ;; esac
fi

[ -e "$WS/.git" ] || fail no_workspace

WORK="$(mktemp -d /tmp/handoff-push.XXXXXX)" || fail bad_input "no scratch directory"
trap 'rm -rf "$WORK"' EXIT

# 2. A clean repository: our own HOME and global config, no system config, no hooks, no prompts.
mkdir -p "$WORK/home"
export HOME="$WORK/home"
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL="$WORK/gitconfig"
export GIT_TERMINAL_PROMPT=0
export GIT_ASKPASS=/bin/false
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_EXEC_PATH GIT_SSH GIT_SSH_COMMAND GIT_PROXY_COMMAND
cat >"$GIT_CONFIG_GLOBAL" <<EOF
[safe]
	directory = $WS
	directory = $WS/.git
[transfer]
	fsckObjects = true
[core]
	hooksPath = /dev/null
[user]
	name = cloud-agents
	email = cloud-agents@localhost
EOF
git init --bare -q --template= "$WORK/push.git" || fail fetch_failed "could not create a scratch repository"
cd "$WORK/push.git" || fail fetch_failed "could not enter the scratch repository"
if [ -d "$WS/.git/objects" ]; then
    # Borrow the agent's objects instead of copying them: a large history is not duplicated.
    echo "$WS/.git/objects" >"$WORK/push.git/objects/info/alternates" 2>/dev/null || true
fi

if ! git fetch -q --no-tags --no-recurse-submodules "$WS" "+refs/heads/$BRANCH:refs/heads/$BRANCH" 2>/dev/null; then
    # The agent may have renamed the branch (the runner's branch policy tells it to): take what is checked out.
    git fetch -q --no-tags --no-recurse-submodules "$WS" "+HEAD:refs/heads/$BRANCH" 2>/dev/null \
        || fail fetch_failed "the workspace has no commits to push"
fi
SHA="$(git rev-parse --verify -q "refs/heads/$BRANCH^{commit}")" || fail no_commits

AHEAD="unknown"
if [ -n "$BASE" ]; then
    if git fetch -q --no-tags --no-recurse-submodules "$WS" "+refs/remotes/origin/$BASE:refs/remotes/origin/$BASE" 2>/dev/null; then
        AHEAD="$(git rev-list --count "refs/remotes/origin/$BASE..refs/heads/$BRANCH" 2>/dev/null || echo unknown)"
        if [ "$AHEAD" = "0" ]; then
            fail no_commits
        fi
    fi
fi

# 3. The push. The token is in the environment of this one command only.
AUTH="$(printf 'x-access-token:%s' "$TOKEN" | base64 | tr -d '\n')"
ERR="$(
    GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0="http.${REMOTE_BASE}/.extraheader" \
    GIT_CONFIG_VALUE_0="Authorization: basic ${AUTH}" \
    git push --porcelain --no-verify --no-recurse-submodules "${REMOTE_BASE}/${REPO}.git" "refs/heads/$BRANCH:refs/heads/$BRANCH" 2>&1 >/dev/null
)"
RC=$?
if [ "$RC" -ne 0 ]; then
    CLEAN="${ERR//$TOKEN/***}"
    CLEAN="${CLEAN//$AUTH/***}"
    CLEAN="$(printf '%s' "$CLEAN" | head -n 1 | tr -cd '[:print:]' | cut -c1-200)"
    case "$ERR" in
        *rejected*|*non-fast-forward*|*"fetch first"*) fail push_rejected "$CLEAN" ;;
        *denied*|*"403"*|*"Permission"*|*"not permitted"*) fail push_denied "$CLEAN" ;;
        *) fail push_failed "$CLEAN" ;;
    esac
fi
echo "CLOUD_AGENTS_PUSH_OK $SHA $AHEAD"
exit 0
