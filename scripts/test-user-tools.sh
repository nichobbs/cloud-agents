#!/usr/bin/env bash
# Tests docker/user-tools.sh: the user-space install environment and the
# profile setup script runner (run once per script content, retried after a
# failure, never failing the caller). Sources the real file under a temp HOME;
# no Docker, no network.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="$REPO_ROOT/docker/user-tools.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fails=0
check() {
  local desc="$1"; shift
  if "$@"; then echo "ok   $desc"; else echo "FAIL $desc" >&2; fails=$((fails + 1)); fi
}

# Each case runs in a fresh bash under `set -euo pipefail`, like the
# entrypoints, with its own HOME and workspace. --norc and stdin from
# /dev/null matter: a non-interactive bash whose stdin is a socket reads the
# system bashrc (Debian's SSH_SOURCE_BASHRC), which on some hosts prepends to
# PATH and made the PATH checks flaky.
run_case() {
  local home="$1"; shift
  mkdir -p "$home" "$WORK/ws"
  env -i PATH="/usr/local/bin:/usr/bin:/bin" HOME="$home" "$@" \
    bash --norc --noprofile -c 'set -euo pipefail; source "$0"; cloud_agents_user_tools_env; cloud_agents_run_setup_script test "$WS"; echo "PATH=$PATH"; echo "NPM_CONFIG_PREFIX=${NPM_CONFIG_PREFIX:-}"; echo "PIP_BREAK_SYSTEM_PACKAGES=${PIP_BREAK_SYSTEM_PACKAGES:-}"; echo "PIP_USER=${PIP_USER:-}"; echo "GOBIN=${GOBIN:-}"; echo "UV_TOOL_BIN_DIR=${UV_TOOL_BIN_DIR:-}"' \
    "$HELPER" 2>&1 < /dev/null
}
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }

# 1. Environment, no setup script.
H="$WORK/home1"
out="$(run_case "$H" WS="$WORK/ws")"
check "env: ~/.local/bin created"               [ -d "$H/.local/bin" ]
check "env: ~/.local/bin appended to PATH"      grep -qx "PATH=/usr/local/bin:/usr/bin:/bin:$H/.local/bin:$H/.cargo/bin" <<< "$out"
# If this ever fails, show what case 1 printed (an empty capture points at the
# command substitution itself failing, e.g. fork errors on a loaded machine).
if ! grep -qx "PATH=/usr/local/bin:/usr/bin:/bin:$H/.local/bin:$H/.cargo/bin" <<< "$out"; then
  printf 'case 1 output was:\n%s\n' "$out" >&2
fi
check "env: npm global prefix is ~/.local"      grep -qx "NPM_CONFIG_PREFIX=$H/.local" <<< "$out"
check "env: pip may fall back to --user"        grep -qx "PIP_BREAK_SYSTEM_PACKAGES=1" <<< "$out"
check "env: PIP_USER left unset (venv-safe)"    grep -qx "PIP_USER=" <<< "$out"
check "env: go install targets ~/.local/bin"    grep -qx "GOBIN=$H/.local/bin" <<< "$out"
check "env: uv tools target ~/.local/bin"       grep -qx "UV_TOOL_BIN_DIR=$H/.local/bin" <<< "$out"
check "env: no setup cache without a script"    [ ! -d "$H/.cache/cloud-agents/setup" ]

# 2. An image binary is not shadowed by a user install of the same name.
mkdir -p "$H/.local/bin"
printf '#!/bin/sh\necho shadow\n' > "$H/.local/bin/ls"; chmod +x "$H/.local/bin/ls"
shadow="$(env -i PATH=/usr/bin:/bin HOME="$H" bash --norc --noprofile -c 'source "$0"; cloud_agents_user_tools_env; command -v ls' "$HELPER" < /dev/null)"
check "env: image binary wins over ~/.local/bin" [ "$shadow" != "$H/.local/bin/ls" ]
printf '#!/bin/sh\necho user-tool\n' > "$H/.local/bin/my-tool"; chmod +x "$H/.local/bin/my-tool"
user_tool="$(env -i PATH=/usr/bin:/bin HOME="$H" bash --norc --noprofile -c 'source "$0"; cloud_agents_user_tools_env; my-tool' "$HELPER" < /dev/null)"
check "env: user-installed tool is on PATH"     [ "$user_tool" = user-tool ]

# 3. Setup script runs once, in the workspace, with the user env in place.
H="$WORK/home2"
script='echo ran >> "$HOME/runs"; pwd > "$HOME/cwd"; echo "$NPM_CONFIG_PREFIX" > "$HOME/prefix"'
out="$(run_case "$H" WS="$WORK/ws" CLOUD_AGENTS_SETUP_SCRIPT_B64="$(b64 "$script")")"
check "setup: ran"                              [ "$(cat "$H/runs")" = ran ]
check "setup: ran in the workspace"             [ "$(cat "$H/cwd")" = "$WORK/ws" ]
check "setup: saw the user-tools env"           [ "$(cat "$H/prefix")" = "$H/.local" ]
check "setup: marker written"                   bash --norc --noprofile -c "ls '$H/.cache/cloud-agents/setup/'*.done >/dev/null"
run_case "$H" WS="$WORK/ws" CLOUD_AGENTS_SETUP_SCRIPT_B64="$(b64 "$script")" > "$WORK/out2"
check "setup: same script not rerun"            [ "$(wc -l < "$H/runs")" -eq 1 ]
check "setup: says it already ran"              grep -q "already ran" "$WORK/out2"
run_case "$H" WS="$WORK/ws" CLOUD_AGENTS_SETUP_SCRIPT_B64="$(b64 "$script # edited")" > /dev/null
check "setup: edited script runs again"         [ "$(wc -l < "$H/runs")" -eq 2 ]

# 3b. The script variable is gone from the caller's environment once it has run (#1306).
left="$(env -i PATH=/usr/bin:/bin HOME="$WORK/home-unset" CLOUD_AGENTS_SETUP_SCRIPT_B64="$(b64 'true')" \
    bash --norc --noprofile -c 'source "$0"; cloud_agents_run_setup_script t "$1" 2>/dev/null; env | grep -c "^CLOUD_AGENTS_SETUP_SCRIPT_B64=" || true' "$HELPER" "$WORK/ws" < /dev/null)"
check "setup: variable unset after the run"     [ "$left" = 0 ]

# 4. A failing script warns, leaves no marker and is retried; caller succeeds.
H="$WORK/home3"
script='echo attempt >> "$HOME/attempts"; echo "boom detail"; exit 7'
rc=0; out="$(run_case "$H" WS="$WORK/ws" CLOUD_AGENTS_SETUP_SCRIPT_B64="$(b64 "$script")")" || rc=$?
check "fail: caller still exits 0"              [ "$rc" -eq 0 ]
check "fail: warning names the exit code"       grep -q "exited 7" <<< "$out"
check "fail: log tail is shown"                 grep -q "boom detail" <<< "$out"
check "fail: last-failure written"              [ -f "$H/.cache/cloud-agents/setup/last-failure" ]
check "fail: no marker"                         bash --norc --noprofile -c "! ls '$H/.cache/cloud-agents/setup/'*.done >/dev/null 2>&1"
run_case "$H" WS="$WORK/ws" CLOUD_AGENTS_SETUP_SCRIPT_B64="$(b64 "$script")" > "$WORK/out-backoff"
check "fail: not retried within the backoff"    [ "$(wc -l < "$H/attempts")" -eq 1 ]
check "fail: says it is backing off"            grep -q "failed recently" "$WORK/out-backoff"
run_case "$H" WS="$WORK/ws" CLOUD_AGENTS_SETUP_RETRY_SECS=0 CLOUD_AGENTS_SETUP_SCRIPT_B64="$(b64 "$script")" > /dev/null
check "fail: retried once the backoff passed"   [ "$(wc -l < "$H/attempts")" -eq 2 ]
fixed='echo attempt >> "$HOME/attempts"'
run_case "$H" WS="$WORK/ws" CLOUD_AGENTS_SETUP_SCRIPT_B64="$(b64 "$fixed")" > /dev/null
check "fail: success clears last-failure"       [ ! -f "$H/.cache/cloud-agents/setup/last-failure" ]

# 4b. A corrupt failure marker is ignored rather than breaking the caller.
H="$WORK/home-corrupt"
script='echo ran >> "$HOME/runs"; exit 1'
mkdir -p "$H/.cache/cloud-agents/setup"
hash="$(printf '%s' "$script" | sha256sum | cut -c1-16)"
printf 'garbage\n' > "$H/.cache/cloud-agents/setup/$hash.failed"
rc=0; run_case "$H" WS="$WORK/ws" CLOUD_AGENTS_SETUP_SCRIPT_B64="$(b64 "$script")" > "$WORK/out-corrupt" || rc=$?
check "corrupt marker: caller exits 0"         [ "$rc" -eq 0 ]
check "corrupt marker: script still ran"       [ "$(cat "$H/runs")" = ran ]
check "corrupt marker: caller printed its env" grep -q "^NPM_CONFIG_PREFIX=" "$WORK/out-corrupt"

# 4c. Failures inside the runner itself (here an unwritable lock path, as on a
# full or read-only home volume) never abort the caller.
H="$WORK/home-broken"
mkdir -p "$H/.cache/cloud-agents/setup/lock"
rc=0; run_case "$H" WS="$WORK/ws" CLOUD_AGENTS_SETUP_SCRIPT_B64="$(b64 'true')" > "$WORK/out-broken" || rc=$?
check "broken home: caller exits 0"            [ "$rc" -eq 0 ]
check "broken home: caller printed its env"    grep -q "^NPM_CONFIG_PREFIX=" "$WORK/out-broken"
check "broken home: says why it skipped"      grep -q "cannot open .*/lock" "$WORK/out-broken"

# 5. A script that runs too long is stopped and treated as a failure.
H="$WORK/home4"
rc=0; out="$(run_case "$H" WS="$WORK/ws" CLOUD_AGENTS_SETUP_TIMEOUT=1 CLOUD_AGENTS_SETUP_SCRIPT_B64="$(b64 'sleep 30')")" || rc=$?
check "timeout: caller exits 0"                 [ "$rc" -eq 0 ]
check "timeout: reported as exit 124"           grep -q "exited 124" <<< "$out"

# 5b. Two sessions starting together run the script once, not concurrently.
H="$WORK/home-lock"
script='echo start >> "$HOME/trace"; sleep 2; echo end >> "$HOME/trace"'
run_case "$H" WS="$WORK/ws" CLOUD_AGENTS_SETUP_SCRIPT_B64="$(b64 "$script")" > "$WORK/lock-a" &
pid_a=$!
sleep 0.5
run_case "$H" WS="$WORK/ws" CLOUD_AGENTS_SETUP_SCRIPT_B64="$(b64 "$script")" > "$WORK/lock-b"
wait "$pid_a"
check "lock: script ran exactly once"           [ "$(tr '\n' ' ' < "$H/trace")" = "start end " ]
check "lock: second session saw it had run"     grep -q "already ran" "$WORK/lock-b"
H="$WORK/home-lock2"
script='sleep 4; echo done >> "$HOME/trace"'
run_case "$H" WS="$WORK/ws" CLOUD_AGENTS_SETUP_SCRIPT_B64="$(b64 "$script")" > /dev/null &
pid_a=$!
sleep 0.5
run_case "$H" WS="$WORK/ws" CLOUD_AGENTS_SETUP_LOCK_WAIT=1 CLOUD_AGENTS_SETUP_SCRIPT_B64="$(b64 "$script")" > "$WORK/lock-c"
check "lock: gives up waiting after LOCK_WAIT"  grep -q "still running it" "$WORK/lock-c"
wait "$pid_a"

# 6. Invalid base64 is skipped without failing.
H="$WORK/home5"
rc=0; out="$(run_case "$H" WS="$WORK/ws" CLOUD_AGENTS_SETUP_SCRIPT_B64='%%%not base64%%%')" || rc=$?
check "bad b64: caller exits 0"                 [ "$rc" -eq 0 ]
check "bad b64: skipped with a message"         grep -q "not valid base64" <<< "$out"

# 7. Every entrypoint sources the helper and runs both steps.
for f in entrypoint.sh entrypoint-codex.sh entrypoint-gemini.sh entrypoint-opencode.sh entrypoint-antigravity.sh; do
  check "wired: $f sources user-tools.sh"       grep -qx 'source /usr/local/bin/user-tools.sh' "$REPO_ROOT/docker/$f"
  check "wired: $f sets the env"                grep -qx 'cloud_agents_user_tools_env' "$REPO_ROOT/docker/$f"
  check "wired: $f runs the setup script"       grep -q '^cloud_agents_run_setup_script "' "$REPO_ROOT/docker/$f"
done
for f in Dockerfile Dockerfile.codex Dockerfile.gemini Dockerfile.opencode Dockerfile.antigravity; do
  check "image: $f ships user-tools.sh"         grep -qx 'COPY docker/user-tools.sh /usr/local/bin/user-tools.sh' "$REPO_ROOT/docker/$f"
done

# 8. Timing: install wrappers and the previous-run report.
H="$WORK/home-timing"; BIN="$WORK/fakebin"; mkdir -p "$H" "$BIN"
printf '#!/bin/sh\necho "fake-npm $*"; exit "${FAKE_RC:-0}"\n' > "$BIN/npm"; chmod +x "$BIN/npm"
tcase() { env -i PATH="$BIN:/usr/bin:/bin" HOME="$H" "$@" bash --norc --noprofile -c "$SCRIPT" "$HELPER" 2>&1 < /dev/null; }
SCRIPT='set -euo pipefail; source "$0"; cloud_agents_install_timing_env; npm install secret-token-arg; rc=0; FAKE_RC=3 npm ci || rc=$?; echo "rc=$rc"; npm run build; command -v npm'
out="$(tcase)"
check "timing: wrapper runs the real tool"       grep -q "fake-npm install secret-token-arg" <<< "$out"
check "timing: wrapper keeps the exit status"    grep -qx "rc=3" <<< "$out"
check "timing: wrapper is first on PATH"         grep -qx "$H/.cache/cloud-agents/shims/npm" <<< "$out"
LOG="$H/.cache/cloud-agents/timing.log"
check "timing: two installs logged"              [ "$(wc -l < "$LOG")" -eq 2 ]
check "timing: non-install not logged"           [ "$(grep -c "sub=run" "$LOG")" -eq 0 ]
check "timing: log has tool, sub, rc"            grep -q "^install tool=npm sub=ci dur_ms=[0-9]* rc=3 " "$LOG"
check "timing: arguments are never logged"       [ "$(grep -c "secret-token-arg" "$LOG")" -eq 0 ]
rep="$(env -i PATH="$BIN:/usr/bin:/bin" HOME="$H" bash --norc --noprofile -c 'source "$0"; cloud_agents_timing_report t; cloud_agents_timing_report t' "$HELPER" 2>&1 < /dev/null)"
check "timing: report lists each install"        [ "$(grep -c 'previous run: install tool=' <<< "$rep")" -eq 2 ]
check "timing: report totals"                    grep -q "previous run: installs=2 total_dur_ms=" <<< "$rep"
check "timing: report prints each line once"     [ "$(grep -c 'previous run: installs=' <<< "$rep")" -eq 1 ]
ph="$(env -i PATH="/usr/bin:/bin" HOME="$H" bash --norc --noprofile -c 'source "$0"; cloud_agents_phase t a; cloud_agents_phase t b' "$HELPER" 2>&1 < /dev/null)"
check "timing: phases report start and delta"    [ "$(grep -c '^t: phase=[ab] since_start=[0-9]*s since_prev=[0-9]*s$' <<< "$ph")" -eq 2 ]
H2="$WORK/home-timing-off"; mkdir -p "$H2"
off="$(env -i PATH="$BIN:/usr/bin:/bin" HOME="$H2" CLOUD_AGENTS_TIMING=0 bash --norc --noprofile -c 'source "$0"; cloud_agents_install_timing_env; cloud_agents_phase t a; command -v npm' "$HELPER" 2>&1 < /dev/null)"
check "timing: CLOUD_AGENTS_TIMING=0 installs nothing" [ "$off" = "$BIN/npm" ]
# 9. since_start is the process's age, not an inode time (#1506).
sleep 60 & old=$!
sleep 3
age="$(env -i PATH="/usr/bin:/bin" HOME="$H" CLOUD_AGENTS_PHASE_PID="$old" bash --norc --noprofile -c 'source "$0"; cloud_agents_phase t a' "$HELPER" 2>&1 < /dev/null | sed -n 's/.*since_start=\([0-9]*\)s.*/\1/p')"
kill "$old" 2>/dev/null || true
check "timing: since_start is the process age"   [ -n "$age" ] && [ "$age" -ge 3 ] && [ "$age" -le 8 ]

# 10. The wrapper forwards stdin and signals, and its log is bounded (#1507, #1508).
H3="$WORK/home-timing3"; BIN3="$WORK/fakebin3"; mkdir -p "$H3" "$BIN3"
printf '#!/bin/sh\ncat\n' > "$BIN3/npm"; chmod +x "$BIN3/npm"
got="$(printf 'piped-input\n' | env -i PATH="$BIN3:/usr/bin:/bin" HOME="$H3" bash --norc --noprofile -c 'source "$0"; cloud_agents_install_timing_env; npm install' "$HELPER" 2>&1)"
check "wrapper: stdin reaches the real tool"     [ "$got" = "piped-input" ]
printf '#!/bin/sh\necho $$ > "$PIDFILE"\nexec sleep 60\n' > "$BIN3/npm"; chmod +x "$BIN3/npm"
env -i PATH="$BIN3:/usr/bin:/bin" HOME="$H3" PIDFILE="$WORK/npm.pid" "$H3/.cache/cloud-agents/shims/npm" install < /dev/null > /dev/null 2>&1 &
wpid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$WORK/npm.pid" ] && break; sleep 0.3; done
kill -TERM "$wpid" 2>/dev/null || true
sleep 1
real="$(cat "$WORK/npm.pid" 2>/dev/null || echo 0)"
if kill -0 "$real" 2>/dev/null; then alive=1; else alive=0; fi
kill "$real" 2>/dev/null || true; wait "$wpid" 2>/dev/null || true
check "wrapper: TERM reaches the real tool"      [ "$alive" -eq 0 ]
LOG3="$H3/.cache/cloud-agents/timing.log"
check "wrapper: interrupted run still logged"    grep -q "tool=npm sub=install" "$LOG3"
for i in $(seq 1 2100); do echo "install tool=npm sub=ci dur_ms=1 rc=0 dir=x" >> "$LOG3"; done
echo $(( $(wc -l < "$LOG3") - 50 )) > "$LOG3.reported"   # 50 unreported, 51 once the wrapper logs its own run
printf '#!/bin/sh\nexit 0\n' > "$BIN3/npm"
env -i PATH="$BIN3:/usr/bin:/bin" HOME="$H3" bash --norc --noprofile -c 'source "$0"; cloud_agents_install_timing_env; npm install' "$HELPER" < /dev/null > /dev/null 2>&1
check "log: bounded after growth"                [ "$(wc -l < "$LOG3")" -le 1100 ]
check "log: report position follows the trim"    [ "$(cat "$LOG3.reported")" -le "$(wc -l < "$LOG3")" ]
rep2="$(env -i PATH="/usr/bin:/bin" HOME="$H3" bash --norc --noprofile -c 'source "$0"; cloud_agents_timing_report t' "$HELPER" 2>&1 < /dev/null)"
check "report: says when lines were not shown"   grep -q "1 more install lines not shown" <<< "$rep2"
check "report: shows only the unreported lines"  [ "$(grep -c 'previous run: install tool=' <<< "$rep2")" -eq 50 ]
echo 99999 > "$LOG3.reported"
rep3="$(env -i PATH="/usr/bin:/bin" HOME="$H3" bash --norc --noprofile -c 'source "$0"; cloud_agents_timing_report t' "$HELPER" 2>&1 < /dev/null)"
check "report: recovers when the log shrank"     grep -q "previous run: install tool=" <<< "$rep3"

for f in entrypoint.sh entrypoint-codex.sh entrypoint-gemini.sh entrypoint-opencode.sh entrypoint-antigravity.sh; do
  check "wired: $f installs the timing env"      grep -qx 'cloud_agents_install_timing_env' "$REPO_ROOT/docker/$f"
  check "wired: $f reports phases"               grep -q '^cloud_agents_phase ".*" tools_ready$' "$REPO_ROOT/docker/$f"
done

if [ "$fails" -gt 0 ]; then
  echo "test-user-tools: $fails check(s) failed" >&2
  exit 1
fi
echo "test-user-tools: all checks passed"
