#!/usr/bin/env python3
"""A fake `POST /api/sessions/{id}/callbacks/github-token` for scripts/test-github-credential-helper.sh.

Usage: fake-github-token-endpoint.py PORT STATE_DIR
Reads STATE_DIR/mode on every request (ok | 409 | 429 | 500 | garbage), appends one line per
request ("<path> <authorization header>") to STATE_DIR/requests, and in `ok` mode answers with
{"token":"renewed-N","expiresAt":"...","expiresAtEpoch":<now+3600>} where N is the request count.
Standard library only.
"""
import http.server
import json
import os
import sys
import time

port = int(sys.argv[1])
state = sys.argv[2]


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        with open(os.path.join(state, "requests"), "a") as f:
            f.write("%s %s\n" % (self.path, self.headers.get("Authorization", "")))
        with open(os.path.join(state, "requests")) as f:
            n = len(f.readlines())
        with open(os.path.join(state, "mode")) as f:
            mode = f.read().strip()
        if mode == "ok":
            exp = int(time.time()) + 3600
            body = json.dumps({"token": "renewed-%d" % n, "expiresAt": "x", "expiresAtEpoch": exp})
            self.send_response(200)
        elif mode == "garbage":
            body = "not json"
            self.send_response(200)
        else:
            body = json.dumps({"error": "refused"})
            self.send_response(int(mode))
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body.encode())


http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
