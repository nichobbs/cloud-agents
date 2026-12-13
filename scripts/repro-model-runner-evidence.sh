#!/usr/bin/env bash
# Re-checks the findings marked "run" in docs/org-model-credentials.md section 2.11.3 (how the model proxy points
# the genuine Antigravity CLI `agy` and the Gemini CLI at its base URL), so they do not rest on a throwaway
# environment. Like scripts/repro-compiler-bug.sh it reports what it OBSERVES against the expectation the design
# records, and exits non-zero when a finding no longer holds (a new CLI release changed behaviour).
#
# Offline: the model API is scripts/fake-gemini-api.py on 127.0.0.1, the key is a dummy, and every home is a
# throwaway directory. No Docker, no real credential, no traffic beyond 127.0.0.1 (an HTTPS proxy that refuses
# every CONNECT stands in for "what else does the CLI try to reach").
#
#   AGY_BIN=/path/to/agy      the genuine Antigravity CLI (the antigravity:base image has /usr/local/bin/agy;
#                             docker/install-harness-cli.sh antigravity installs the pinned one). Rows 6, 7, 8, 9,
#                             10, 11, 12 and 13 of the agy table. The version must equal docker/antigravity-cli.pin.
#   GEMINI_BIN=/path/to/gemini the Gemini CLI (npm @google/gemini-cli; docs name the version it was checked on).
#                             The "Gemini CLI re-checked" findings.
#   Either or both; with neither the script says so and exits 0 (so CI without the binaries is not red).
#   KEEP=1                    keep the scratch directory and print its path.
#
# Run: AGY_BIN=$(command -v agy) GEMINI_BIN=$(command -v gemini) ./scripts/repro-model-runner-evidence.sh
# Each line is "ok|FAIL  <doc row>: <finding>" followed, on FAIL, by what was observed.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -z "${AGY_BIN:-}" ] && [ -z "${GEMINI_BIN:-}" ]; then
  echo "repro-model-runner-evidence: neither AGY_BIN nor GEMINI_BIN set, nothing to check" >&2; exit 0
fi
for t in jq python3 git; do command -v "$t" >/dev/null 2>&1 || { echo "repro-model-runner-evidence: $t required" >&2; exit 1; }; done

# A throwaway tree under the user's own home: the Gemini CLI refuses a system settings file below a group- or
# world-writable directory such as /tmp, and a path under $HOME keeps every check independent of that.
WORK="$(mktemp -d -p "${HOME:-/root}" .repro-model-runner.XXXXXX)"; chmod 755 "$WORK"
pids=""
cleanup() {
  [ -z "$pids" ] || kill $pids 2>/dev/null || true
  if [ -n "${KEEP:-}" ]; then echo "kept: $WORK" >&2; else rm -rf "$WORK"; fi
}
trap cleanup EXIT

fails=0; n=0
# finding "row: statement" COMMAND...: runs COMMAND; on failure prints the observation file when there is one.
finding() { local d="$1"; shift; n=$((n + 1)); if "$@"; then echo "ok   $d"; else echo "FAIL $d" >&2; [ ! -s "$WORK/observed" ] || sed 's/^/       observed: /' "$WORK/observed" >&2; fails=$((fails + 1)); fi; }
observe() { printf '%s\n' "$*" > "$WORK/observed"; }

port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
API="$WORK/api.log"
P_API="$(port)"; P_PROXY="$(port)"
python3 -I "$REPO_ROOT/scripts/fake-gemini-api.py" "$P_API" "$API" & pids="$!"
cat > "$WORK/refuse-connect.py" <<'PY'
# An HTTPS proxy that refuses every CONNECT and records the destination.
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(16)
while True:
    c, _ = s.accept()
    try:
        line = c.recv(4096).split(b"\r\n")[0].decode("latin1").split()
        open(sys.argv[2], "a").write((line[1] if len(line) > 1 else "?") + "\n")
        c.sendall(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
    finally:
        c.close()
PY
CONNECTS="$WORK/connects.log"
python3 -I "$WORK/refuse-connect.py" "$P_PROXY" "$CONNECTS" & pids="$pids $!"
sleep 1
BASE="http://127.0.0.1:$P_API"
reset() { : > "$API"; : > "$CONNECTS"; : > "$WORK/observed"; }
reqs() { jq -r 'select(.method == "POST") | .path' "$API" 2>/dev/null; }

# ---------------------------------------------------------------------------------------------------------------
if [ -n "${AGY_BIN:-}" ]; then
  echo "== agy: $("$AGY_BIN" --version 2>&1 | head -1)"
  AH="$WORK/agy-home"; AWS="$WORK/agy-ws"; mkdir -p "$AH" "$AWS"
  agy() {  # agy [VAR=value ...] -- ARGS...: throwaway home, loopback exempt from any proxy, updater off
    local envs=(); while [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
    ( cd "$AWS"; env -i PATH="/usr/bin:/bin" HOME="$AH" NO_PROXY=127.0.0.1 no_proxy=127.0.0.1 AGY_CLI_DISABLE_AUTO_UPDATE=true "${envs[@]}" timeout "${AGY_TIMEOUT:-60}" "$AGY_BIN" "$@" ) > "$WORK/out" 2> "$WORK/err"
  }
  KEY_ENV=(GEMINI_API_KEY=run-token "GOOGLE_GEMINI_BASE_URL=$BASE")
  SET='{"modelProvider":"gemini"}'
  pinv="$(awk '$1 == "version" {print $2; exit}' "$REPO_ROOT/docker/antigravity-cli.pin")"

  v_matches_pin() { local v; v="$("$AGY_BIN" --version 2>&1 | head -1)"; observe "agy --version: $v; docker/antigravity-cli.pin: $pinv"; [ "$v" = "$pinv" ]; }
  finding "row 1: agy reports the pinned version" v_matches_pin

  yolo_rejected() { agy GEMINI_API_KEY=k -- --yolo --print hi; local rc=$?; observe "rc=$rc: $(head -1 "$WORK/err")"; [ "$rc" -ne 0 ] && grep -q 'flags provided but not defined: -yolo' "$WORK/err"; }
  finding "row 6: --yolo does not exist" yolo_rejected
  has_flags() { local h f; h="$("$AGY_BIN" --help 2>&1)"; for f in --model --dangerously-skip-permissions --print --output-format --conversation --settings --prompt; do grep -q -- "$f" <<< "$h" || { observe "missing in --help: $f"; return 1; }; done; }
  finding "row 6: the headless flags the entrypoint uses are in --help" has_flags

  reset
  bad_model() { agy "${KEY_ENV[@]}" -- --settings "$SET" --model gemini-2.5-pro --print hi; observe "$(head -1 "$WORK/err")"; grep -q 'not recognized as a known model' "$WORK/err"; }
  finding "row 7: gemini-2.5-pro is rejected as a model" bad_model
  reset
  default_model() { agy "${KEY_ENV[@]}" -- --settings "$SET" --dangerously-skip-permissions --output-format json --print hi; observe "paths: $(reqs | tr '\n' ' ')"; reqs | grep -q 'models/gemini-3.1-pro-preview:streamGenerateContent'; }
  finding "row 7: with no --model the first request names gemini-3.1-pro-preview" default_model
  reset
  suffix_model() { agy "${KEY_ENV[@]}" -- --settings "$SET" --model gemini-4-neon-high --dangerously-skip-permissions --output-format json --print hi; observe "paths: $(reqs | tr '\n' ' ')"; reqs | grep -q 'models/gemini-4-neon:streamGenerateContent'; }
  finding "row 7: the -high suffix is stripped before the request" suffix_model

  # Row 12: the request shape, on the run just made.
  one_request() { observe "requests: $(jq -c '[.method,.path]' "$API" | tr '\n' ' ')"; [ "$(jq -s 'length' "$API")" = 1 ] && reqs | grep -q '^/v1beta/models/.*:streamGenerateContent?alt=sse$'; }
  finding "row 12: one streamGenerateContent POST per turn on /v1beta, nothing else" one_request
  hdr() { observe "headers: $(jq -c '.headers | {"x-goog-api-key", authorization, "user-agent"}' "$API" | head -1)"; jq -e '.headers["x-goog-api-key"] == "run-token" and (.headers | has("authorization") | not) and (.headers["user-agent"] | test("google-genai-sdk"))' "$API" > /dev/null; }
  finding "row 12: the token is in x-goog-api-key, there is no Authorization header" hdr
  plain_http() { observe "$(jq -r .status "$WORK/out" 2>&1)"; [ "$(jq -r .status "$WORK/out")" = SUCCESS ] && grep -q STUB-OK "$WORK/out"; }
  finding "row 12: a plain http:// base URL works and the reply is parsed (status SUCCESS)" plain_http

  # Rows 8 and 9: conversation id and output shapes.
  reset
  conv_id() { agy "${KEY_ENV[@]}" -- --settings "$SET" --dangerously-skip-permissions --output-format json --print "first"; CONV="$(jq -r .conversation_id "$WORK/out")"; observe "conversation_id: $CONV"; [[ "$CONV" =~ ^[0-9a-f-]{36}$ ]]; }
  finding "row 8: agy returns its own conversation_id in the json output" conv_id
  resumed() { agy "${KEY_ENV[@]}" -- --settings "$SET" --dangerously-skip-permissions --output-format json --conversation "$CONV" --print "second"; observe "num_turns: $(jq -r .num_turns "$WORK/out" 2>&1) conversation_id: $(jq -r .conversation_id "$WORK/out" 2>&1)"; [ "$(jq -r .num_turns "$WORK/out")" = 2 ] && [ "$(jq -r .conversation_id "$WORK/out")" = "$CONV" ]; }
  finding "row 8: --conversation resumes it and carries the earlier turn (num_turns 2)" resumed
  unknown_id() { agy "${KEY_ENV[@]}" -- --settings "$SET" --conversation 11111111-2222-3333-4444-555555555555 --print hi; observe "$(head -1 "$WORK/err")"; grep -q 'not found' "$WORK/err"; }
  finding "row 8: an id agy did not create is refused" unknown_id
  stream_shape() {
    agy "${KEY_ENV[@]}" -- --settings "$SET" --dangerously-skip-permissions --output-format stream-json --print hi
    observe "events: $(jq -r '.event' "$WORK/out" 2>&1 | tr '\n' ' ')"
    jq -e -s '(map(.event) | index("init")) != null and (map(.event) | index("result")) != null
              and (map(select(.event == "step_update") | .step_update.text_delta // empty) | any(. == "STUB-OK\n"))
              and (map(select(.event == "result")) | .[0].result.response == "STUB-OK\n")' "$WORK/out" > /dev/null
  }
  finding "row 9: stream-json is init, step_update (text_delta) and result events, not Claude's shape" stream_shape
  not_claude() { ! jq -e -s 'any(.[]; .type == "assistant" or .type == "system")' "$WORK/out" > /dev/null; }
  finding "row 9: ...no Claude-style \"type\":\"assistant\"/\"system\" events" not_claude

  # Row 10: MCP listing.
  mkdir -p "$AH/.gemini/config" "$AWS/.agents"
  echo '{"mcpServers":{"global-one":{"command":"true"}}}' > "$AH/.gemini/config/mcp_config.json"
  echo '{"mcpServers":{"workspace-one":{"command":"true"}}}' > "$AWS/.agents/mcp_config.json"
  mcp_list() { agy -- mcp list; observe "$(tr '\n' ' ' < "$WORK/out" | cut -c1-200)"; grep -q global-one "$WORK/out" && ! grep -q workspace-one "$WORK/out"; }
  finding "row 10: 'agy mcp list' shows the global mcp_config.json entry and not the workspace one" mcp_list
  rm -rf "$AWS/.agents"

  # Row 11: auth modes.
  google_key_only() { agy GOOGLE_API_KEY=k "GOOGLE_GEMINI_BASE_URL=$BASE" -- --settings "$SET" --print hi; observe "$(head -c 200 "$WORK/err")"; grep -q 'GEMINI_API_KEY environment variable is not set' "$WORK/err"; }
  finding "row 11: GOOGLE_API_KEY alone is refused ('GEMINI_API_KEY ... is not set')" google_key_only
  reset
  no_provider() { AGY_TIMEOUT=12 agy "${KEY_ENV[@]}" -- --model gemini-3.1-pro --print hi; local rc=$?; observe "rc=$rc requests=$(jq -s length "$API")"; [ "$rc" -ne 0 ] && [ ! -s "$API" ]; }
  finding "row 11: a key but no modelProvider does not run (no model request; rc non-zero or timed out)" no_provider

  # Row 13: the only other destination.
  reset
  other_hosts() {
    agy "${KEY_ENV[@]}" "HTTPS_PROXY=http://127.0.0.1:$P_PROXY" "https_proxy=http://127.0.0.1:$P_PROXY" -- --settings "$SET" --dangerously-skip-permissions --output-format json --print hi
    observe "status=$(jq -r .status "$WORK/out" 2>&1) connects: $(sort -u "$CONNECTS" | tr '\n' ' ')"
    [ "$(jq -r .status "$WORK/out")" = SUCCESS ] && [ -s "$CONNECTS" ] && [ -z "$(sort -u "$CONNECTS" | grep -vx 'play.googleapis.com:443')" ]
  }
  finding "row 13: with the base URL overridden the only other host tried is play.googleapis.com:443, and the run still succeeds" other_hosts
fi

# ---------------------------------------------------------------------------------------------------------------
if [ -n "${GEMINI_BIN:-}" ]; then
  echo "== gemini: $("$GEMINI_BIN" --version 2>&1 | head -1)"
  GH="$WORK/gem-home"; GWS="$WORK/gem-ws"; mkdir -p "$GH/.gemini" "$GWS"; chmod 755 "$GH" "$GH/.gemini"; git -C "$GWS" init -q
  gem() {  # gem [VAR=value ...] -- ARGS...
    local envs=(); while [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
    ( cd "$GWS"; env -i PATH="$PATH" HOME="$GH" NO_PROXY=127.0.0.1 no_proxy=127.0.0.1 "${envs[@]}" timeout "${GEMINI_TIMEOUT:-60}" "$GEMINI_BIN" "$@" ) > "$WORK/out" 2> "$WORK/err"
  }
  GEM_ENV=(GEMINI_API_KEY=run-token "GOOGLE_GEMINI_BASE_URL=$BASE")
  ARGS=(--model gemini-2.5-pro --yolo --output-format json --prompt hi)
  PIN='{"security":{"auth":{"selectedType":"gemini-api-key"}}}'
  rm -f "$GH/.gemini/settings.json"

  reset
  invalid_auth() { GEMINI_TIMEOUT=40 gem GEMINI_CLI_TRUST_WORKSPACE=true "${GEM_ENV[@]}" -- "${ARGS[@]}"; local rc=$?; observe "rc=$rc $(grep -a -m1 'Invalid auth' "$WORK/out" "$WORK/err" | head -1)"; [ "$rc" = 41 ] && grep -aq 'Invalid auth method selected' "$WORK/out" "$WORK/err"; }
  finding "Gemini: only GOOGLE_GEMINI_BASE_URL + GEMINI_API_KEY exits 41 'Invalid auth method selected'" invalid_auth
  printf '%s\n' "$PIN" > "$GH/.gemini/settings.json"
  reset
  untrusted() { GEMINI_TIMEOUT=40 gem "${GEM_ENV[@]}" -- "${ARGS[@]}"; local rc=$?; observe "rc=$rc $(grep -a -m1 'trusted' "$WORK/err" | head -c 200)"; [ "$rc" != 0 ] && grep -aq 'not running in a trusted directory' "$WORK/err"; }
  finding "Gemini: a headless run in an untrusted folder is refused (and --yolo downgraded)" untrusted
  downgraded() { grep -aq 'Approval mode overridden to "default"' "$WORK/err"; }
  finding "Gemini: ...the approval mode is overridden to default" downgraded
  reset
  pinned() { GEMINI_TIMEOUT=40 gem GEMINI_CLI_TRUST_WORKSPACE=true "${GEM_ENV[@]}" -- "${ARGS[@]}"; local rc=$?; observe "rc=$rc paths=$(reqs | tr '\n' ' ')"; [ "$rc" = 0 ] && grep -aq STUB-OK "$WORK/out" && reqs | grep -qx '/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse'; }
  finding "Gemini: with selectedType gemini-api-key and GEMINI_CLI_TRUST_WORKSPACE=true the run works" pinned
  key_hdr() { observe "$(jq -c '.headers | {"x-goog-api-key", authorization}' "$API" | head -1)"; jq -e 'select(.path | test("streamGenerateContent")) | .headers["x-goog-api-key"] == "run-token"' "$API" > /dev/null; }
  finding "Gemini: ...the token goes to the base URL in x-goog-api-key" key_hdr
  reset
  gem_other_hosts() {
    GEMINI_TIMEOUT=40 gem GEMINI_CLI_TRUST_WORKSPACE=true "${GEM_ENV[@]}" "HTTPS_PROXY=http://127.0.0.1:$P_PROXY" "https_proxy=http://127.0.0.1:$P_PROXY" -- "${ARGS[@]}"; local rc=$?
    observe "rc=$rc connects: $(sort -u "$CONNECTS" | tr '\n' ' ')"
    [ "$rc" = 0 ] && grep -qx 'play.googleapis.com:443' "$CONNECTS"
  }
  finding "Gemini: the same play.googleapis.com:443 attempt appears, and the run succeeds without it" gem_other_hosts
fi

echo
if [ "$fails" -gt 0 ]; then
  echo "repro-model-runner-evidence: $fails of $n finding(s) no longer hold; section 2.11.3 needs a second look" >&2
  exit 1
fi
echo "repro-model-runner-evidence: all $n findings reproduced"
