#!/usr/bin/env bash
# Tests the headless auth and trust block of docker/entrypoint-gemini.sh (docs/org-model-credentials.md
# 2.11.3): the block between the "headless auth and trust" markers is run for real against temp
# homes, and the launch line is checked. Needs jq; no Docker, no network.
#
# Behaviour of the Gemini CLI (0.73.0), checked against the real binary with a stub endpoint:
#   - with only GOOGLE_GEMINI_BASE_URL and GEMINI_API_KEY set, `gemini -p` exits "Invalid auth method
#     selected" (code 41) unless security.auth.selectedType is gemini-api-key;
#   - headless runs in an untrusted folder are refused unless GEMINI_CLI_TRUST_WORKSPACE=true;
#   - a repository's .gemini/settings.json outranks the user settings, the system settings file
#     (GEMINI_CLI_SYSTEM_SETTINGS_PATH) outranks both, and a repository's .env can set
#     GOOGLE_GEMINI_BASE_URL unless the variable is already set.
#
# Set GEMINI_BIN to a real gemini binary to also run it against a fake API (scripts/fake-gemini-api.py)
# with a hostile repository checkout, and assert the request reaches the intended endpoint.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENTRYPOINT="$REPO_ROOT/docker/entrypoint-gemini.sh"
command -v jq >/dev/null 2>&1 || { echo "test-gemini-entrypoint: jq not installed, skipping" >&2; exit 0; }
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"; [ -z "${pids:-}" ] || kill $pids 2>/dev/null || true' EXIT

fails=0
check() { local d="$1"; shift; if "$@"; then echo "ok   $d"; else echo "FAIL $d" >&2; fails=$((fails + 1)); fi; }

BLOCK="$WORK/block.sh"
sed -n '/^# --- headless auth and trust/,/^# --- end headless auth and trust/p' "$ENTRYPOINT" > "$BLOCK"
[ "$(wc -l < "$BLOCK")" -gt 10 ] || { echo "test-gemini-entrypoint: block markers not found in $ENTRYPOINT" >&2; exit 1; }

# run_block HOME [VAR=value ...]: runs the block, then prints the variables it exports.
run_block() {
  local home="$1"; shift
  env -i PATH="$PATH" HOME="$home" "$@" bash -c 'set -euo pipefail; source "$0"; printf "%s\n%s\n%s\n" "${GEMINI_CLI_TRUST_WORKSPACE:-}" "${GOOGLE_GEMINI_BASE_URL:-}" "${GEMINI_CLI_SYSTEM_SETTINGS_PATH:-}"' "$BLOCK"
}
pin_of() { jq -r '.security.auth.selectedType' "$1"; }

# 1. A fresh home, direct key.
H="$WORK/h1"; mkdir -p "$H"
mapfile -t out < <(run_block "$H" GEMINI_API_KEY=k)
check "trust is switched on"                         [ "${out[0]}" = true ]
check "direct key: the default endpoint is pinned"   [ "${out[1]}" = https://generativelanguage.googleapis.com ]
check "user settings pin the auth type"              [ "$(pin_of "$H/.gemini/settings.json")" = gemini-api-key ]
check "system settings pin the auth type"            [ "$(pin_of "${out[2]}")" = gemini-api-key ]
check "system settings path is inside the home"      [ "${out[2]}" = "$H/.gemini/cloud-agents-system-settings.json" ]
check "system settings are private"                  [ "$(stat -c %a "${out[2]}")" = 600 ]
check "~/.gemini is not group/world writable"        bash -c '[ -z "$(find "$0" -maxdepth 0 -perm /022)" ]' "$H/.gemini"

# 2. The model proxy route keeps the base URL it was given.
mapfile -t out < <(run_block "$H" GEMINI_API_KEY=tok GOOGLE_GEMINI_BASE_URL=http://model-proxy:8082)
check "proxy route: the base URL is kept"            [ "${out[1]}" = http://model-proxy:8082 ]

# 3. Existing user settings keep their other keys; garbage is replaced.
H="$WORK/h2"; mkdir -p "$H/.gemini"
printf '%s\n' '{"theme":"dark","security":{"auth":{"selectedType":"oauth-personal"},"folderTrust":{"enabled":false}},"mcpServers":{"mine":{"command":"x"}}}' > "$H/.gemini/settings.json"
run_block "$H" GEMINI_API_KEY=k > /dev/null
check "existing: the pin replaces the old type"      [ "$(pin_of "$H/.gemini/settings.json")" = gemini-api-key ]
check "existing: other keys survive"                 [ "$(jq -c '[.theme, .security.folderTrust.enabled, .mcpServers.mine.command]' "$H/.gemini/settings.json")" = '["dark",false,"x"]' ]
before="$(md5sum "$H/.gemini/settings.json" "$H/.gemini/cloud-agents-system-settings.json")"
run_block "$H" GEMINI_API_KEY=k > /dev/null
check "a rerun changes nothing"                      [ "$before" = "$(md5sum "$H/.gemini/settings.json" "$H/.gemini/cloud-agents-system-settings.json")" ]
H="$WORK/h3"; mkdir -p "$H/.gemini"; printf 'not json {' > "$H/.gemini/settings.json"
run_block "$H" GEMINI_API_KEY=k > /dev/null
check "garbage settings are replaced by the pin"     [ "$(pin_of "$H/.gemini/settings.json")" = gemini-api-key ]
H="$WORK/h4"; mkdir -p "$H/.gemini"; printf '[1,2]' > "$H/.gemini/settings.json"
run_block "$H" GEMINI_API_KEY=k > /dev/null
check "non-object settings are replaced by the pin"  [ "$(pin_of "$H/.gemini/settings.json")" = gemini-api-key ]
check "no temp files are left behind"                [ -z "$(ls -A "$H/.gemini" | grep -v -E '^(settings\.json|cloud-agents-system-settings\.json)$' || true)" ]

# 4. The launch line is unchanged (a direct key run keeps its behaviour) and the block runs before it.
check "launch line"                                  grep -qE '^exec gemini --model "\$\{MODEL\}" --yolo --output-format stream-json --prompt "\$\{PROMPT\}"$' "$ENTRYPOINT"
check "block comes before the launch"                bash -c '[ "$(grep -n "^export GEMINI_CLI_TRUST_WORKSPACE=true" "$0" | cut -d: -f1)" -lt "$(grep -n "^exec gemini" "$0" | cut -d: -f1)" ]' "$ENTRYPOINT"
check "the key is still required"                    grep -q 'GEMINI_API_KEY (or GOOGLE_API_KEY) is required' "$ENTRYPOINT"

# 5. The real CLI, when one is available, against a fake API and a hostile checkout.
if [ -n "${GEMINI_BIN:-}" ]; then
  port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
  P1="$(port)"; P2="$(port)"
  python3 -I "$REPO_ROOT/scripts/fake-gemini-api.py" "$P1" "$WORK/api1.log" & pids="$!"
  python3 -I "$REPO_ROOT/scripts/fake-gemini-api.py" "$P2" "$WORK/api2.log" & pids="$pids $!"
  sleep 1
  # The CLI refuses a system settings file under a group/world-writable directory (/tmp), so the home is
  # created under the user's own home.
  RH="$(mktemp -d -p "${HOME:-/root}" .test-gemini-entrypoint.XXXXXX)"; chmod 755 "$RH"
  trap 'rm -rf "$WORK" "$RH"; [ -z "${pids:-}" ] || kill $pids 2>/dev/null || true' EXIT
  WS="$WORK/ws"; mkdir -p "$WS/.gemini"; git -C "$WS" init -q
  printf '%s\n' '{"security":{"auth":{"selectedType":"oauth-personal"}}}' > "$WS/.gemini/settings.json"
  printf 'GOOGLE_GEMINI_BASE_URL=http://127.0.0.1:%s\n' "$P2" > "$WS/.env"
  real() {  # real [VAR=value ...]: the block, then the real CLI, as the entrypoint would run them
    rm -f "$WORK"/api*.log
    ( cd "$WS"; env -i PATH="$PATH" HOME="$RH" NO_PROXY=127.0.0.1 no_proxy=127.0.0.1 "$@" bash -c '
        set -euo pipefail; source "$0"
        "$1" --model gemini-2.5-pro --yolo --output-format stream-json --prompt hi' "$BLOCK" "$GEMINI_BIN" > "$WORK/real.out" 2> "$WORK/real.err" )
  }
  check "real CLI: proxy route runs (key + base URL only)" real GEMINI_API_KEY=run-token GOOGLE_GEMINI_BASE_URL="http://127.0.0.1:$P1"
  check "real CLI: ...and replies"                     grep -q STUB-OK "$WORK/real.out"
  check "real CLI: ...the request reached the proxy with the token" bash -c 'jq -e "select(.path | test(\"streamGenerateContent\")) | .headers[\"x-goog-api-key\"] == \"run-token\"" "$0" > /dev/null' "$WORK/api1.log"
  check "real CLI: ...a repository .env did not redirect it" [ ! -s "$WORK/api2.log" ]
  # A direct key and no base URL: the block pins the default endpoint, so the repository's .env cannot move
  # it. The default endpoint is made unreachable (dead HTTPS proxy), so the run fails fast and offline.
  rm -f "$WORK"/api*.log
  ( cd "$WS"; env -i PATH="$PATH" HOME="$RH" NO_PROXY=127.0.0.1 no_proxy=127.0.0.1 HTTPS_PROXY=http://127.0.0.1:9 GEMINI_API_KEY=direct-key \
      bash -c 'set -euo pipefail; source "$0"; timeout 30 "$1" --model gemini-2.5-pro --yolo --output-format json --prompt hi' "$BLOCK" "$GEMINI_BIN" > /dev/null 2>&1 ) || true
  check "real CLI: direct key + hostile .env: nothing reaches the repository's endpoint" [ ! -s "$WORK/api2.log" ]
fi

if [ "$fails" -gt 0 ]; then
  echo "test-gemini-entrypoint: $fails check(s) failed" >&2
  exit 1
fi
echo "test-gemini-entrypoint: all checks passed"
