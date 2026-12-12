#!/usr/bin/env python3
"""A contract stub of `model-auth` for scripts/check-model-proxy.sh (offline mode).

Usage: fake-model-auth.py PORT FRONT_SECRET UPSTREAM_KEY

Answers Caddy's forward_auth subrequest the way `CloudAgents.ModelAuth` does (docs/org-model-credentials.md section
2.11): GET /authorize with the front secret, the provider, the original headers and X-Forwarded-Uri. It is NOT the
policy (that is the Lyric code, tested against Postgres); it exists so the Caddy file's own behaviour (header
renaming, refusals passed through, streaming, Host pinning) can be checked without a database. The token's meaning is
its text after `mrt_`: `valid`, `revoked`, `expired`, `overcap`, `midrun` (accepted three times, then revoked);
anything else is unknown (401). The key goes back in X-Model-Upstream-Key with Cache-Control: no-store.
Standard library only.
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port, front_secret, upstream_key = int(sys.argv[1]), sys.argv[2], sys.argv[3]
seen = {}
BAD_HEADERS = ("api-key", "cookie", "proxy-authorization", "upgrade", "x-http-method-override", "x-real-ip")
ALLOWED_PATHS = {"anthropic": ("/v1/messages", "/v1/models"), "google": ("/v1beta/models/",)}


def body_for(provider, status, message):
    if provider == "google":
        return {"error": {"code": status, "message": message, "status": "PERMISSION_DENIED"}}
    return {"type": "error", "error": {"type": "permission_error", "message": message}}


class Auth(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _refuse(self, provider, status, message, after=0):
        data = json.dumps(body_for(provider, status, message)).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.send_header("cache-control", "no-store")
        self.send_header("x-should-retry", "false")
        if after:
            self.send_header("retry-after", str(after))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/healthz":
            self.send_response(200)
            self.send_header("content-length", "2")
            self.end_headers()
            self.wfile.write(b"ok")
            return
        provider = self.headers.get("x-model-provider", "")
        if self.headers.get("x-front-secret", "") != front_secret:
            return self._refuse(provider, 403, "front secret")
        path = self.headers.get("x-forwarded-uri", "").split("?", 1)[0]
        if not any(path == p or (p.endswith("/") and path.startswith(p)) for p in ALLOWED_PATHS.get(provider, ())):
            return self._refuse(provider, 403, "this path is not available through the model proxy")
        present = {k.lower() for k in self.headers.keys()}
        if provider == "anthropic" and "x-api-key" in present:
            return self._refuse(provider, 403, "this request is not allowed through the model proxy")
        other = ("x-goog-api-key",) if provider == "anthropic" else ("x-api-key", "authorization")
        for name in BAD_HEADERS + other:
            if name in present:
                return self._refuse(provider, 403, "this request is not allowed through the model proxy")
        cred = "authorization" if provider == "anthropic" else "x-goog-api-key"
        raw = self.headers.get(cred, "")
        token = raw[len("Bearer "):] if provider == "anthropic" and raw.startswith("Bearer ") else raw
        state = token[4:] if token.startswith("mrt_") else ""
        if state == "midrun":
            seen[token] = seen.get(token, 0) + 1
            state = "valid" if seen[token] <= 3 else "revoked"
        if state in ("revoked", "expired"):
            return self._refuse(provider, 403, "the run this model proxy token belongs to is over", after=3600)
        if state == "overcap":
            return self._refuse(provider, 429, "this run has used its share of the organisation's model access", after=3600)
        if state != "valid":
            return self._refuse(provider, 401, "the model proxy token is missing, unknown, revoked or expired")
        self.send_response(200)
        self.send_header("x-model-upstream-key", upstream_key)
        self.send_header("cache-control", "no-store")
        self.send_header("content-length", "0")
        self.end_headers()


ThreadingHTTPServer(("0.0.0.0", port), Auth).serve_forever()
