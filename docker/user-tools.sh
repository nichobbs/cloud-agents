# docker/user-tools.sh — sourced (never executed) by every harness entrypoint
# once it runs as the harness user. Two things:
#
# 1. cloud_agents_user_tools_env: lets the agent install tools without root.
#    `npm i -g`, `pip install`, `uv tool install` and `go install` all land in
#    ~/.local (bin in ~/.local/bin), and ~/.cargo/bin is picked up for a
#    user-space rustup. $HOME is a volume shared by every session of this user
#    on this harness (CloudAgents.Db home volume naming), so an install made in
#    one session is there in the next. The directories are APPENDED to PATH:
#    the image's own binaries (git, the harness CLI, node, python) always win,
#    so neither a user install nor a CLI's self-updater can shadow them.
#
# 2. cloud_agents_run_setup_script: runs the profile's setup script
#    (CLOUD_AGENTS_SETUP_SCRIPT_B64, set by src/docker_manager.l from the
#    profile's setupScript) once per distinct script content. Its results
#    persist on the same home volume, so re-running it on every message would
#    only cost time; editing the script runs it again. A failed run leaves no
#    success marker and is retried once CLOUD_AGENTS_SETUP_RETRY_SECS (default
#    3600) have passed, so a broken script does not add its timeout to every
#    message. Runs hold a lock on the home volume, so two sessions starting
#    together do not install the same things at once. Never fails the
#    entrypoint: the prompt runs either way, and the agent can read the log.
#
# No `apt`: the harness user has no root. System packages need a custom image.
# See docs/tool-installs.md.

cloud_agents_user_tools_env() {
    local home="${HOME:-}"
    [ -n "$home" ] || return 0
    mkdir -p "$home/.local/bin" 2>/dev/null || true

    export NPM_CONFIG_PREFIX="$home/.local"
    # Debian marks the system Python as externally managed (PEP 668), which
    # makes a plain `pip install` refuse. Outside a virtualenv pip then falls
    # back to a --user install because site-packages is not writable; inside
    # one this setting has no effect. (PIP_USER is deliberately not set: it
    # breaks `pip install` inside a virtualenv.)
    export PIP_BREAK_SYSTEM_PACKAGES=1
    export UV_TOOL_BIN_DIR="$home/.local/bin"
    export GOBIN="$home/.local/bin"

    local dir
    for dir in "$home/.local/bin" "${CARGO_HOME:-$home/.cargo}/bin"; do
        case ":$PATH:" in
            *":$dir:"*) ;;
            *) PATH="$PATH:$dir" ;;
        esac
    done
    export PATH
}

# $1: log label (e.g. "entrypoint-codex"). $2: directory to run in (default
# /workspace).
#
# The work happens in a subshell so that nothing in it can abort the calling
# entrypoint under `set -e`: not a failed write on a full or read-only home
# volume, and not a failed `exec 9>` redirection, which would otherwise exit a
# non-interactive shell outright. Nothing in the body needs to reach the
# caller's environment.
cloud_agents_run_setup_script() {
    ( _cloud_agents_setup_script_body "$@" ) ||
        echo "${1:-entrypoint}: WARNING: setup script step failed unexpectedly; continuing without it" >&2
    # Up to ~96 KiB that nothing needs once it has run: do not let the harness and every process it starts
    # inherit it (#1306).
    unset CLOUD_AGENTS_SETUP_SCRIPT_B64
    return 0
}

_cloud_agents_setup_script_body() {
    local label="${1:-entrypoint}" workdir="${2:-/workspace}"
    [ -n "${CLOUD_AGENTS_SETUP_SCRIPT_B64:-}" ] || return 0

    local dir="$HOME/.cache/cloud-agents/setup"
    mkdir -p "$dir" || { echo "$label: setup script skipped: cannot create $dir" >&2; return 0; }

    local tmp="$dir/incoming.$$"
    if ! printf '%s' "$CLOUD_AGENTS_SETUP_SCRIPT_B64" | base64 -d > "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        echo "$label: setup script skipped: CLOUD_AGENTS_SETUP_SCRIPT_B64 is not valid base64" >&2
        return 0
    fi
    local hash
    hash="$(sha256sum < "$tmp" | cut -c1-16)"
    mv -f "$tmp" "$dir/$hash.sh"

    if [ -f "$dir/$hash.done" ]; then
        echo "$label: setup script $hash already ran on this home volume" >&2
        return 0
    fi

    local timeout_secs="${CLOUD_AGENTS_SETUP_TIMEOUT:-600}"
    # Another session of this user on this harness may be running the same
    # script on the shared home volume. Wait briefly for it, then re-check: its
    # success makes this run unnecessary. Past CLOUD_AGENTS_SETUP_LOCK_WAIT
    # (default 120s) carry on without it rather than delay the session by up
    # to two script timeouts; the agent can install anything still missing.
    if ! exec 9> "$dir/lock"; then
        echo "$label: setup script $hash skipped: cannot open $dir/lock" >&2
        return 0
    fi
    if ! flock -w "${CLOUD_AGENTS_SETUP_LOCK_WAIT:-120}" 9; then
        exec 9>&-
        echo "$label: setup script $hash skipped: another session is still running it ($dir/lock)" >&2
        return 0
    fi
    if [ -f "$dir/$hash.done" ]; then
        exec 9>&-
        echo "$label: setup script $hash already ran on this home volume" >&2
        return 0
    fi

    local now last_fail
    now="$(date +%s)"
    last_fail="$(cat "$dir/$hash.failed" 2>/dev/null || true)"
    # A corrupt marker (partial write, full disk) must not break the
    # arithmetic below, which would abort the entrypoint under `set -e`.
    case "$last_fail" in
        ''|*[!0-9]*) last_fail=0 ;;
    esac
    if [ $((now - last_fail)) -lt "${CLOUD_AGENTS_SETUP_RETRY_SECS:-3600}" ]; then
        exec 9>&-
        echo "$label: setup script $hash failed recently; not retrying yet (see $dir/last-failure)" >&2
        return 0
    fi

    echo "$label: running setup script $hash (log: $dir/$hash.log)" >&2
    local rc=0
    ( cd "$workdir" 2>/dev/null || cd "$HOME"
      timeout --kill-after=10 "$timeout_secs" bash "$dir/$hash.sh"
    ) > "$dir/$hash.log" 2>&1 < /dev/null 9>&- || rc=$?

    if [ "$rc" -eq 0 ]; then
        date -u +%Y-%m-%dT%H:%M:%SZ > "$dir/$hash.done"
        rm -f "$dir/last-failure" "$dir/$hash.failed"
        echo "$label: setup script $hash finished" >&2
    else
        echo "$now" > "$dir/$hash.failed"
        printf 'setup script %s exited %s; log: %s\n' "$hash" "$rc" "$dir/$hash.log" > "$dir/last-failure"
        echo "$label: WARNING: setup script $hash exited $rc; continuing. Last lines of $dir/$hash.log:" >&2
        tail -n 20 "$dir/$hash.log" >&2 || true
    fi
    exec 9>&-
    return 0
}

# ─── Start-up and install timing (evidence for warm-start work) ──────────────
#
# Two cheap measurements, both logged in the established `label: message`
# stderr style so they land in the container log:
#
# 1. cloud_agents_phase LABEL NAME: seconds since the container started (the
#    age of PID 1 from its start tick; the entrypoint keeps it across its
#    `runuser` re-exec) and
#    since the previous phase, e.g. `entrypoint: phase=repo_ready since_start=9s
#    since_prev=8s`. Compare repo_ready (clone), tools_ready (setup script) and
#    agent_start to see how much of a start is the platform's own.
#
# 2. Install timing: cloud_agents_install_timing_env puts a directory of thin
#    wrappers (npm, pnpm, yarn, pip, uv, mvn, gradle, dotnet, cargo, ...) AHEAD
#    of the image's binaries. A wrapper runs the real tool unchanged (same
#    arguments, stdin, exit status) and, only for an install-like subcommand,
#    appends one line to /workspace/.claude/timing.log. The agent's installs
#    happen inside the run, after the entrypoint has exec'd the harness, so
#    this is the only place they can be seen. cloud_agents_timing_report prints
#    the lines the PREVIOUS message added (the log is session-scoped; each
#    message is a fresh container), so the numbers reach the container log
#    without anything writing into the harness's output mid-stream.
#
# Never fails the caller. CLOUD_AGENTS_TIMING=0 turns both off.

_cloud_agents_now_ms() {
    local ns
    ns="$(date +%s%N 2>/dev/null || true)"
    case "$ns" in
        ''|*[!0-9]*) echo $(( $(date +%s) * 1000 )) ;;
        *) echo $(( ns / 1000000 )) ;;
    esac
}

# Seconds since process $1 started, from its start tick in /proc/PID/stat and
# the system uptime (the mtime of /proc/PID is when the inode was first read,
# not when the process began). Prints nothing when it cannot tell.
_cloud_agents_process_age() {
    local pid="${1:-1}" stat rest ticks hz up
    stat="$(cat "/proc/$pid/stat" 2>/dev/null)" || return 0
    # The command name is parenthesised and may hold spaces: drop through the
    # last ")" so the remaining fields count from 3 (state).
    rest="${stat##*) }"
    ticks="$(printf '%s' "$rest" | awk '{print $20}')"
    hz="$(getconf CLK_TCK 2>/dev/null || echo 100)"
    up="$(awk '{print int($1)}' /proc/uptime 2>/dev/null)"
    case "$ticks$hz$up" in ''|*[!0-9]*) return 0 ;; esac
    [ "$hz" -gt 0 ] || return 0
    echo $((up - ticks / hz))
}

cloud_agents_phase() {
    [ "${CLOUD_AGENTS_TIMING:-1}" = "0" ] && return 0
    local label="${1:-entrypoint}" name="${2:-phase}" now age start since_start since_prev
    now="$(date +%s)"
    # PID 1 is the container's first process (the entrypoint keeps it across
    # its runuser re-exec). CLOUD_AGENTS_PHASE_PID exists for the tests.
    age="$(_cloud_agents_process_age "${CLOUD_AGENTS_PHASE_PID:-1}")"
    case "$age" in
        ''|*[!0-9]*) start="${CLOUD_AGENTS_PHASE_FIRST:-$now}" ;;
        *) start=$((now - age)) ;;
    esac
    CLOUD_AGENTS_PHASE_FIRST="${CLOUD_AGENTS_PHASE_FIRST:-$now}"
    since_start=$((now - start))
    since_prev=$((now - ${CLOUD_AGENTS_PHASE_PREV:-$start}))
    CLOUD_AGENTS_PHASE_PREV="$now"
    echo "$label: phase=$name since_start=${since_start}s since_prev=${since_prev}s" >&2 || true
    return 0
}

_cloud_agents_timing_log() {
    if [ -d /workspace/.claude ]; then
        echo /workspace/.claude/timing.log
    else
        echo "${HOME:-/tmp}/.cache/cloud-agents/timing.log"
    fi
}

# Writes the wrapper directory and puts it first on PATH.
cloud_agents_install_timing_env() {
    [ "${CLOUD_AGENTS_TIMING:-1}" = "0" ] && return 0
    local home="${HOME:-}"
    [ -n "$home" ] || return 0
    local dir="$home/.cache/cloud-agents/shims"
    mkdir -p "$dir" 2>/dev/null || return 0
    # One generic wrapper; the tool is the name it is called by. Written
    # every start so an image update replaces an old copy.
    local tmp="$dir/.wrapper.$$"
    cat > "$tmp" <<'WRAPPER' 2>/dev/null || { rm -f "$tmp"; return 0; }
#!/bin/bash
tool="$(basename "$0")"
self="$(cd "$(dirname "$0")" && pwd)"
stripped=""
IFS=: read -r -a parts <<< "$PATH"
for p in "${parts[@]}"; do
    [ "$p" = "$self" ] || stripped="${stripped:+$stripped:}$p"
done
real="$(PATH="$stripped" command -v "$tool" 2>/dev/null || true)"
if [ -z "$real" ]; then
    echo "$tool: command not found" >&2
    exit 127
fi
sub="${1:-}"
timed=0
case "$tool" in
    npm|pnpm|yarn|bun) case "$sub" in install|i|ci|add|update|up|dedupe|rebuild) timed=1 ;; esac ;;
    pip|pip3|uv|poetry|pipenv) case "$sub" in install|sync|add|lock|update) timed=1 ;; esac ;;
    mvn|mvnw|gradle|gradlew) timed=1 ;;
    dotnet|nuget) case "$sub" in restore|build|add|publish) timed=1 ;; esac ;;
    cargo) case "$sub" in fetch|build|check|add|update) timed=1 ;; esac ;;
    go) case "$sub" in mod|get|build|install) timed=1 ;; esac ;;
    bundle|composer|gem) case "$sub" in install|update|add|require) timed=1 ;; esac ;;
esac
if [ "$timed" = 0 ]; then
    exec "$real" "$@"
fi
ns="$(date +%s%N 2>/dev/null || true)"
case "$ns" in ''|*[!0-9]*) t0=$(( $(date +%s) * 1000 )) ;; *) t0=$(( ns / 1000000 )) ;; esac
# Run the tool in the background so a TERM/INT/HUP sent to this wrapper (a
# cancel, a freeze, a timeout) reaches it instead of orphaning it. Stdin is
# passed on explicitly: without it a background job reads /dev/null.
"$real" "$@" <&0 &
child=$!
trap 'kill -TERM "$child" 2>/dev/null' TERM INT HUP
rc=0
wait "$child" || rc=$?
# A trapped signal makes the first wait return early; wait for the real exit.
if kill -0 "$child" 2>/dev/null; then
    rc=0
    wait "$child" || rc=$?
fi
trap - TERM INT HUP
ns="$(date +%s%N 2>/dev/null || true)"
case "$ns" in ''|*[!0-9]*) t1=$(( $(date +%s) * 1000 )) ;; *) t1=$(( ns / 1000000 )) ;; esac
if [ -d /workspace/.claude ]; then
    log=/workspace/.claude/timing.log
else
    log="${HOME:-/tmp}/.cache/cloud-agents/timing.log"
    mkdir -p "$(dirname "$log")" 2>/dev/null || true
fi
# Names and a duration only: never the arguments, which can carry tokens.
printf 'install tool=%s sub=%s dur_ms=%s rc=%s dir=%s\n' \
    "$tool" "${sub:-none}" $((t1 - t0)) "$rc" "$(basename "$PWD")" >> "$log" 2>/dev/null || true
# Bound the log: past 2000 lines keep the newest 1000 (best effort; a racing
# writer can lose a line, which is fine for statistics).
n="$(wc -l < "$log" 2>/dev/null || echo 0)"
case "$n" in ''|*[!0-9]*) n=0 ;; esac
if [ "$n" -gt 2000 ]; then
    if tail -n 1000 "$log" > "$log.$$" 2>/dev/null && mv -f "$log.$$" "$log" 2>/dev/null; then
        # Keep the report's position pointing at the same line: the first
        # n-1000 lines are gone, so it moves back by that much (not below 0).
        mark="$(cat "$log.reported" 2>/dev/null || echo 0)"
        case "$mark" in ''|*[!0-9]*) mark=0 ;; esac
        mark=$((mark - (n - 1000)))
        [ "$mark" -ge 0 ] || mark=0
        echo "$mark" > "$log.reported" 2>/dev/null || true
    else
        rm -f "$log.$$"
    fi
fi
exit "$rc"
WRAPPER
    chmod 755 "$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
    mv -f "$tmp" "$dir/.wrapper" 2>/dev/null || { rm -f "$tmp"; return 0; }
    local tool
    for tool in npm pnpm yarn bun pip pip3 uv poetry pipenv mvn mvnw gradle gradlew \
                dotnet nuget cargo go bundle composer gem; do
        ln -sf .wrapper "$dir/$tool" 2>/dev/null || true
    done
    case ":$PATH:" in
        *":$dir:"*) ;;
        *) PATH="$dir:$PATH" ;;
    esac
    export PATH
    return 0
}

# Prints the install lines logged since the last report, with a total.
cloud_agents_timing_report() {
    [ "${CLOUD_AGENTS_TIMING:-1}" = "0" ] && return 0
    local label="${1:-entrypoint}" log mark seen total lines
    log="$(_cloud_agents_timing_log)"
    [ -f "$log" ] || return 0
    mark="$log.reported"
    seen="$(cat "$mark" 2>/dev/null || true)"
    case "$seen" in ''|*[!0-9]*) seen=0 ;; esac
    total="$(wc -l < "$log" 2>/dev/null || echo 0)"
    case "$total" in ''|*[!0-9]*) total=0 ;; esac
    # The log is trimmed when it grows large: a mark past the end means lines
    # were dropped, so start again from the top.
    [ "$seen" -le "$total" ] || seen=0
    [ "$total" -gt "$seen" ] || return 0
    lines="$(tail -n +$((seen + 1)) "$log" | head -n 50)"
    printf '%s\n' "$lines" | while IFS= read -r line; do
        echo "$label: previous run: $line" >&2
    done
    printf '%s\n' "$lines" | awk -v l="$label" '
        { for (i = 1; i <= NF; i++) if ($i ~ /^dur_ms=/) { split($i, a, "="); sum += a[2]; n++ } }
        END { if (n > 0) printf "%s: previous run: installs=%d total_dur_ms=%d\n", l, n, sum }' >&2 || true
    if [ $((total - seen)) -gt 50 ]; then
        echo "$label: previous run: $((total - seen - 50)) more install lines not shown (see $log)" >&2
    fi
    echo "$total" > "$mark" 2>/dev/null || true
    return 0
}
