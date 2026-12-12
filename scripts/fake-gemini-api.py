#!/usr/bin/env python3
"""A fake Gemini Developer API for the live harness checks (scripts/test-gemini-entrypoint.sh,
scripts/test-antigravity-entrypoint.sh, scripts/test-agy-repo-config.sh).

Usage: fake-gemini-api.py PORT LOGFILE
Listens on 127.0.0.1, appends one JSON line per request ({"method","path","headers","body"}) to
LOGFILE, answers POST /v1beta/models/<model>:streamGenerateContent (server-sent events) and
:generateContent with a one-line reply "STUB-OK", and 404s everything else. No real credential is
ever involved. Standard library only.
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port = int(sys.argv[1])
log = sys.argv[2]
CHUNK = {
    "candidates": [{"content": {"role": "model", "parts": [{"text": "STUB-OK"}]},
                    "finishReason": "STOP", "index": 0}],
    "usageMetadata": {"promptTokenCount": 3, "candidatesTokenCount": 2, "totalTokenCount": 5},
    "modelVersion": "stub",
}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _record(self, body=b""):
        with open(log, "a") as f:
            f.write(json.dumps({"method": self.command, "path": self.path,
                                "headers": {k.lower(): v for k, v in self.headers.items()},
                                "body": body[:2000].decode("utf8", "replace")}) + "\n")

    def do_GET(self):
        self._record()
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length") or 0))
        self._record(body)
        path = self.path.split("?", 1)[0]
        if not path.startswith("/v1beta/models/"):
            self.send_response(404)
            self.end_headers()
            return
        if path.endswith(":streamGenerateContent"):
            data = ("data: " + json.dumps(CHUNK) + "\r\n\r\n").encode()
            ctype = "text/event-stream"
        elif path.endswith(":generateContent"):
            data = json.dumps(CHUNK).encode()
            ctype = "application/json"
        else:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("content-type", ctype)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
