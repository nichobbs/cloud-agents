#!/bin/bash
# github-credential-helper — git's credential helper for github.com inside a runner container
# (docs/runner-credentials.md "Renewal"). The entrypoints register it as
#   credential.https://github.com.helper = /usr/local/bin/github-credential-helper
# and git calls it as `github-credential-helper get|store|erase` with key=value lines on stdin.
#
# A run's GitHub App installation token lives about an hour, so a long run would otherwise get a
# 401 from GitHub. On `get` this helper:
#   1. uses a renewed token cached by an earlier call, while it is valid for longer than a safety
#      margin (CLOUD_AGENTS_GITHUB_TOKEN_RENEW_MARGIN_SECONDS, default 300);
#   2. else uses the token in the environment (GITHUB_TOKEN) while ITS expiry
#      (CLOUD_AGENTS_GITHUB_TOKEN_EXPIRES_AT_EPOCH, set by the API for an App token only) is
#      further away than the margin;
#   3. else asks the API for a new one: POST $CLOUD_AGENTS_API_URL/api/sessions/$SESSION_ID/
#      callbacks/github-token, authenticated by CLOUD_AGENTS_CALLBACK_TOKEN, and caches the answer;
#   4. on ANY failure to renew, falls back to GITHUB_TOKEN, so a run is never worse off than
#      before renewal existed (git then reports GitHub's 401, and `erase` says why).
# A run whose repository credential is the vault GITHUB_TOKEN (no App) has no expiry variable, so
# the helper never calls the API for it; an API that answers 409 "not renewable" is remembered for
# the rest of the run.
#
# Privilege: this runs as claude-user (the agent's own uid), which already holds GITHUB_TOKEN and
# CLOUD_AGENTS_CALLBACK_TOKEN in its environment, so nothing readable here widens what the agent
# can read. The cache lives in a private (mode 0700) directory on tmpfs (/dev/shm, else /tmp) of
# the container, never in the persistent home volume or the workspace, holds the token in a mode
# 0600 file owned by the running user, and dies with the container. The callback token is given
# to curl on stdin, not on its command line. No token is ever written to stderr.
#
# Test seam (never needed in production): CLOUD_AGENTS_TOKEN_CACHE_DIR is the ONLY cache parent tried.
set -u

op="${1:-}"
# git writes the request (protocol, host, ...) on stdin; nothing in it changes the answer.
cat >/dev/null 2>&1 || true

margin="${CLOUD_AGENTS_GITHUB_TOKEN_RENEW_MARGIN_SECONDS:-300}"
case "$margin" in '' | *[!0-9]*) margin=300 ;; esac

is_num() { case "${1:-}" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac; }

# The renewal is configured only for an App token run: the API sets the expiry for it alone.
renewal_configured() {
    is_num "${CLOUD_AGENTS_GITHUB_TOKEN_EXPIRES_AT_EPOCH:-}" &&
        [ -n "${CLOUD_AGENTS_CALLBACK_TOKEN:-}" ] &&
        [ -n "${CLOUD_AGENTS_API_URL:-}" ] &&
        [ -n "${SESSION_ID:-}" ]
}

cache_dir=""
setup_cache_dir() {
    local parent uid dir
    uid="$(id -u)"
    local parents=(/dev/shm /tmp)
    [ -z "${CLOUD_AGENTS_TOKEN_CACHE_DIR:-}" ] || parents=("$CLOUD_AGENTS_TOKEN_CACHE_DIR")
    for parent in "${parents[@]}"; do
        [ -n "$parent" ] && [ -d "$parent" ] && [ -w "$parent" ] || continue
        dir="$parent/.cloud-agents-github-token-$uid"
        # umask 077 so the directory is born 0700; refuse anything not ours or not private (a
        # pre-planted directory or a symlink), rather than write a token into it.
        (umask 077 && mkdir -p "$dir") 2>/dev/null || continue
        [ -d "$dir" ] && [ ! -L "$dir" ] && [ -O "$dir" ] || continue
        [ "$(stat -c '%a' "$dir" 2>/dev/null)" = "700" ] || chmod 700 "$dir" 2>/dev/null || continue
        cache_dir="$dir"
        return 0
    done
    return 1
}

emit() {
    printf 'username=x-access-token\npassword=%s\n' "$1"
}

# Answer from the environment token and stop: the pre-renewal behaviour, and the fallback of
# every failure below.
fallback() {
    emit "${GITHUB_TOKEN:-}"
    exit 0
}

# Cache file: line 1 = expiry (epoch seconds), line 2 = token. Prints the token when valid.
cached_token() {
    local f="$cache_dir/token" exp tok now
    [ -f "$f" ] || return 1
    { IFS= read -r exp && IFS= read -r tok; } <"$f" 2>/dev/null || return 1
    is_num "$exp" && [ -n "$tok" ] || return 1
    now="$(date +%s)"
    [ $((exp - margin)) -gt "$now" ] || return 1
    printf '%s' "$tok"
}

renew() {
    local body="$cache_dir/reply.$$" code now exp tok tmp
    now="$(date +%s)"
    command -v jq >/dev/null 2>&1 || return 1
    command -v curl >/dev/null 2>&1 || return 1
    code="$(printf 'header = "Authorization: Bearer %s"\n' "$CLOUD_AGENTS_CALLBACK_TOKEN" |
        curl -sS -K - -X POST --connect-timeout 5 --max-time 20 -o "$body" -w '%{http_code}' \
            "${CLOUD_AGENTS_API_URL%/}/api/sessions/${SESSION_ID}/callbacks/github-token" 2>/dev/null)" || code=000
    case "$code" in
        200)
            tok="$(jq -r '.token // empty' "$body" 2>/dev/null)"
            exp="$(jq -r '.expiresAtEpoch // empty' "$body" 2>/dev/null)"
            rm -f "$body"
            if [ -n "$tok" ] && is_num "$exp" && [ "$exp" -gt "$now" ]; then
                tmp="$cache_dir/token.$$"
                (umask 077 && printf '%s\n%s\n' "$exp" "$tok" >"$tmp") 2>/dev/null &&
                    mv -f "$tmp" "$cache_dir/token" 2>/dev/null
                rm -f "$tmp" "$cache_dir/retry-after"
                printf '%s' "$tok"
                return 0
            fi
            echo "cloud-agents: the GitHub token renewal answer was unusable; using the run's original token" >&2
            ;;
        409)
            rm -f "$body"
            : >"$cache_dir/no-renewal"
            echo "cloud-agents: the API says this run's GitHub token cannot be renewed; using the run's original token" >&2
            return 1
            ;;
        429)
            rm -f "$body"
            echo $((now + 30)) >"$cache_dir/retry-after"
            return 1
            ;;
        *)
            rm -f "$body"
            echo $((now + 30)) >"$cache_dir/retry-after"
            echo "cloud-agents: GitHub token renewal failed (HTTP $code); using the run's original token" >&2
            ;;
    esac
    return 1
}

case "$op" in
    get)
        renewal_configured || fallback
        setup_cache_dir || fallback
        now="$(date +%s)"
        if tok="$(cached_token)"; then
            emit "$tok"
            exit 0
        fi
        # The environment token while it is still comfortably valid (no call to the API at all).
        if [ $((CLOUD_AGENTS_GITHUB_TOKEN_EXPIRES_AT_EPOCH - margin)) -gt "$now" ] && [ ! -f "$cache_dir/token" ]; then
            fallback
        fi
        [ -f "$cache_dir/no-renewal" ] && fallback
        if [ -f "$cache_dir/retry-after" ]; then
            retry_at="$(cat "$cache_dir/retry-after" 2>/dev/null)"
            is_num "$retry_at" && [ "$retry_at" -gt "$now" ] && fallback
        fi
        # One renewal at a time in this container (parallel git processes), then re-check the cache:
        # whoever waited finds the token the winner stored.
        if command -v flock >/dev/null 2>&1; then
            exec 9>"$cache_dir/lock" 2>/dev/null && flock -w 25 9 2>/dev/null || true
            if tok="$(cached_token)"; then
                emit "$tok"
                exit 0
            fi
        fi
        if tok="$(renew)"; then
            emit "$tok"
            exit 0
        fi
        fallback
        ;;
    erase)
        # GitHub rejected what we gave it. Forget a cached renewed token so the next `get` asks again.
        if renewal_configured && setup_cache_dir; then
            rm -f "$cache_dir/token"
            echo "cloud-agents: GitHub rejected the token of this run; the cached renewed token was discarded and the next git operation requests a fresh one (docs/runner-credentials.md)." >&2
        else
            echo "cloud-agents: GitHub rejected the token of this run. A GitHub App run token lasts about an hour and is not renewed, so a long run fails with 401 here; start a new message to get a fresh one (docs/runner-credentials.md)." >&2
        fi
        ;;
    *) ;;
esac
exit 0
