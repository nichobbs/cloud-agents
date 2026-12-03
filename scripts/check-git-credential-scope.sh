#!/bin/bash
# Verifies the runner's git credential helper is scoped to github.com (docs/runner-credentials.md D6):
# a helper configured as `credential.https://github.com.helper` is NOT consulted for another host
# that answers 401, while an unscoped `credential.helper` (the old behaviour) is, and a helper
# scoped to the server's own origin is (positive control). Needs only git and python3; no Docker.
set -euo pipefail
work="$(mktemp -d)"
port="${1:-18081}"
trap 'kill "${srv:-0}" 2>/dev/null || true; rm -rf "$work"' EXIT
cat > "$work/srv.py" <<PY
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.headers.get('Authorization'):
            self.send_response(404); self.end_headers(); return
        self.send_response(401); self.send_header('WWW-Authenticate','Basic realm="x"'); self.end_headers()
    log_message = lambda *a: None
http.server.HTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
PY
python3 "$work/srv.py" "$port" & srv=$!
sleep 1
helper='!f() { cat >/dev/null; if [ "$1" = "get" ]; then echo "username=x-access-token"; echo "password=SECRET"; echo CALLED >> '"$work"'/helper.log; fi; }; f'
consulted() { # config key -> yes/no
  rm -f "$work/helper.log"
  home="$(mktemp -d)"
  HOME="$home" GIT_TERMINAL_PROMPT=0 git config --global "$1" "$helper"
  HOME="$home" GIT_TERMINAL_PROMPT=0 git ls-remote "http://127.0.0.1:$port/o/r.git" >/dev/null 2>&1 || true
  [ -f "$work/helper.log" ] && echo yes || echo no
}
unscoped="$(consulted credential.helper)"
scoped="$(consulted credential.https://github.com.helper)"
control="$(consulted "credential.http://127.0.0.1:$port.helper")"
echo "unscoped helper consulted for another host: $unscoped (expected yes: the old leak)"
echo "github.com-scoped helper consulted for another host: $scoped (expected no)"
echo "helper scoped to the host's own origin consulted: $control (expected yes: the scoping is by origin)"
[ "$unscoped" = yes ] && [ "$scoped" = no ] && [ "$control" = yes ] && echo OK || { echo FAILED; exit 1; }
