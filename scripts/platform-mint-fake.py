#!/usr/bin/env python3
"""A fake platform for the real-port checks: POST /ok echoes the Authorization header and the body,
/not_covered and /unavailable answer with the platform's error bodies, /redirect answers 302,
/slow outlives the client's bound, /big exceeds its response cap."""
import http.server
import json
import sys
import time


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, status, body, headers=None):
        data = body if isinstance(body, bytes) else body.encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n).decode()
        if self.path == "/ok":
            self.reply(200, json.dumps({"echoAuth": self.headers.get("Authorization", ""), "echoBody": body}, separators=(",", ":")))
        elif self.path == "/not_covered":
            self.reply(404, '{"error":"not_covered"}')
        elif self.path == "/unavailable":
            self.reply(503, '{"error":"unavailable"}')
        elif self.path == "/redirect":
            self.reply(302, "", {"Location": "http://127.0.0.1:1/elsewhere"})
        elif self.path == "/slow":
            time.sleep(8)
            self.reply(200, "{}")
        elif self.path == "/big":
            self.reply(200, b"x" * 200000)
        else:
            self.reply(404, "")


http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
