#!/usr/bin/env python3
"""A stub model provider for scripts/check-model-proxy.sh.

Usage: fake-model-upstream.py PORT CONTROL_PORT EXPECTED_KEY

PORT serves the "provider API": every request is recorded (method, path, EVERY header it received, body length)
and answered by path and behaviour. A behaviour is the query parameter `stub=<behaviour>` (the model proxy under test
forwards only an allowlist of headers, so a test control cannot ride in a header) or, when talking to the stub
directly, the header of the same meaning:
  POST /v1/messages, /v1beta/models/*   200 JSON, or, with `stub=stream:N:D`, N server-sent events D seconds apart
                                         (each flushed at once, so a buffering proxy shows up as one late burst)
  `stub=redirect`                        302 to http://redirect-target.invalid/ (a proxy must not follow it)
  `stub=echo-key`                        200 with the headers it received in the body
  anything else                          404
CONTROL_PORT serves GET /log (JSON list of the recorded requests) and POST /reset. It is on a different port so the
proxy under test cannot reach it, and nothing here holds a real credential: EXPECTED_KEY is a throwaway canary,
and a request without it is answered 401 like a provider would. Standard library only.
"""
import json
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port, control_port, expected_key = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
lock = threading.Lock()
log = []


class Provider(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _record(self, body):
        h = {k.lower(): v for k, v in self.headers.items()}
        with lock:
            log.append({"method": self.command, "path": self.path, "bodyLength": len(body),
                        "headers": h, "at": time.time()})

    def _json(self, status, obj):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _serve(self):
        n = int(self.headers.get("content-length") or 0)
        body = self.rfile.read(n) if n else b""
        self._record(body)
        path = self.path.split("?", 1)[0]
        got = self.headers.get("x-api-key") or self.headers.get("x-goog-api-key") or ""
        if got != expected_key:
            return self._json(401, {"type": "error", "error": {"type": "authentication_error", "message": "stub: bad key"}})
        query = urllib.parse.parse_qs(self.path.split("?", 1)[1]) if "?" in self.path else {}
        control = (query.get("stub") or [""])[0]
        behaviour = control or self.headers.get("x-stub-behaviour", "")
        if behaviour == "redirect":
            self.send_response(302)
            self.send_header("location", "http://redirect-target.invalid/")
            self.send_header("content-length", "0")
            self.end_headers()
            return
        if behaviour == "echo-key":
            return self._json(200, {"received": {k.lower(): v for k, v in self.headers.items()}})
        if not (path == "/v1/messages" or path.startswith("/v1beta/models/") or path == "/v1/models"):
            return self._json(404, {"type": "error", "error": {"type": "not_found_error", "message": "stub: no route"}})
        spec = self.headers.get("x-stub-stream", "") or (behaviour[len("stream:"):] if behaviour.startswith("stream:") else "")
        if spec:
            count, delay = spec.split(":")
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.send_header("cache-control", "no-cache")
            self.send_header("transfer-encoding", "chunked")
            self.end_headers()
            for i in range(int(count)):
                ev = ("event: ping\ndata: " + json.dumps({"n": i}) + "\n\n").encode()
                self.wfile.write(b"%x\r\n%s\r\n" % (len(ev), ev))
                self.wfile.flush()
                time.sleep(float(delay))
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
            return
        return self._json(200, {"id": "msg_stub", "type": "message", "content": [{"type": "text", "text": "STUB-OK"}],
                                "stop_reason": "end_turn"})

    do_GET = do_POST = do_HEAD = do_PUT = do_DELETE = _serve


class Control(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        with lock:
            data = json.dumps(log).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        with lock:
            log.clear()
        self.send_response(204)
        self.end_headers()


threading.Thread(target=ThreadingHTTPServer(("0.0.0.0", control_port), Control).serve_forever, daemon=True).start()
ThreadingHTTPServer(("0.0.0.0", port), Provider).serve_forever()
