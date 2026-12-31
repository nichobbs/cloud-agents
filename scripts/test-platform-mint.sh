#!/usr/bin/env bash
# Runs the real-port checks of tests/platform_mint_tests.l against a local fake platform
# (scripts/platform-mint-fake.py): the bearer header and JSON body, the status and body of a
# non-2xx, no redirect-follow, the timeout, the response cap and an unreachable address.
set -euo pipefail
cd "$(dirname "$0")/.."
PORT="${PLATFORM_MINT_FAKE_PORT:-18793}"
python3 scripts/platform-mint-fake.py "$PORT" &
FAKE=$!
trap 'kill $FAKE 2>/dev/null || true' EXIT
for _ in $(seq 1 50); do curl -sf "http://127.0.0.1:$PORT/ok" -X POST -o /dev/null && break || sleep 0.2; done
export PLATFORM_MINT_FAKE_URL="http://127.0.0.1:$PORT"
lyric test tests/platform_mint_tests.l
