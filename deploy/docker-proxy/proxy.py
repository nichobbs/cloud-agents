#!/usr/bin/env python3
"""A mediating proxy between the Cloud Agents API and the Docker daemon
(docs/runner-isolation.md). Default deny: it forwards only the few calls the API makes,
rewrites every container-create body to the isolation policy, and acts only on containers
it labelled itself. Standard library only.

    DOCKER_PROXY_UPSTREAM  unix:///var/run/docker.sock (default) or tcp://host:port
    DOCKER_PROXY_LISTEN    0.0.0.0:2375 (default)
    DOCKER_PROXY_POLICY    /etc/docker-proxy/policy.json (default; optional)
    DOCKER_PROXY_*         the policy overrides in policy.py
"""
import http.client
import json
import os
import socket
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import policy as pol

RELAYED_HEADERS = ("Content-Type", "Api-Version", "Docker-Experimental", "Ostype")
LABEL_CACHE_MAX = 5000


class UnixHTTPConnection(http.client.HTTPConnection):
    def __init__(self, path, timeout=None):
        super().__init__("docker", timeout=timeout)
        self._path = path

    def connect(self):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        if self.timeout is not None:
            sock.settimeout(self.timeout)
        sock.connect(self._path)
        self.sock = sock


def parse_upstream(text):
    """('unix', path) or ('tcp', (host, port)); anything else is a configuration error."""
    if text.startswith("unix://"):
        path = text[len("unix://"):]
        if not path.startswith("/"):
            raise pol.ConfigError("DOCKER_PROXY_UPSTREAM unix path must be absolute")
        return ("unix", path)
    if text.startswith("tcp://"):
        host, _, port = text[len("tcp://"):].rpartition(":")
        if not host or not port.isdigit():
            raise pol.ConfigError("DOCKER_PROXY_UPSTREAM tcp address must be host:port")
        return ("tcp", (host, int(port)))
    raise pol.ConfigError("DOCKER_PROXY_UPSTREAM must start with unix:// or tcp://")


def parse_listen(text):
    host, _, port = text.rpartition(":")
    if not host or not port.isdigit() or not (0 <= int(port) <= 65535):
        raise pol.ConfigError("DOCKER_PROXY_LISTEN must be host:port")
    return host, int(port)


class ProxyServer(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 64

    def __init__(self, address, policy, upstream):
        super().__init__(address, Handler)
        self.policy = policy
        self.upstream = upstream
        self._managed = set()
        self._lock = threading.Lock()

    def connect_upstream(self, timeout=None):
        kind, where = self.upstream
        if kind == "unix":
            return UnixHTTPConnection(where, timeout=timeout)
        return http.client.HTTPConnection(where[0], where[1], timeout=timeout)

    def remember_managed(self, cid):
        with self._lock:
            if len(self._managed) >= LABEL_CACHE_MAX:
                self._managed.clear()
            self._managed.add(cid)

    def is_known_managed(self, cid):
        with self._lock:
            return cid in self._managed

    def forget(self, cid):
        with self._lock:
            self._managed.discard(cid)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "docker-proxy"
    sys_version = ""

    # ── plumbing ────────────────────────────────────────────────────────────
    def log_message(self, fmt, *args):  # access log: method, path, status; never a body
        pass

    def _log(self, status):
        sys.stderr.write("%s %s -> %s\n" % (self.command, self.path.split("?", 1)[0], status))
        sys.stderr.flush()

    def _reply(self, status, message):
        body = json.dumps({"message": message}).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)
        self.close_connection = True
        self._log(status)

    def _read_body(self, limit):
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            data = b""
            while True:
                line = self.rfile.readline(64)
                try:
                    size = int(line.split(b";")[0].strip() or b"0", 16)
                except ValueError:
                    raise pol.PolicyError(400, "malformed chunked body")
                if size == 0:
                    while self.rfile.readline(64) not in (b"\r\n", b"\n", b""):
                        pass
                    return data
                if len(data) + size > limit:
                    raise pol.PolicyError(413, "the request body is too large")
                data += self.rfile.read(size)
                self.rfile.readline(4)
        length = self.headers.get("Content-Length")
        if length is None:
            return b""
        if not length.isdigit():
            raise pol.PolicyError(400, "malformed Content-Length")
        if int(length) > limit:
            raise pol.PolicyError(413, "the request body is too large")
        return self.rfile.read(int(length))

    # ── the one handler ─────────────────────────────────────────────────────
    def _handle(self):
        try:
            self._dispatch()
        except pol.PolicyError as exc:
            self._reply(exc.status, exc.message)
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True
        except OSError as exc:
            self._reply(502, "the Docker daemon could not be reached")
            sys.stderr.write("upstream error: %s\n" % exc.__class__.__name__)

    do_GET = do_POST = do_DELETE = do_HEAD = do_PUT = do_PATCH = do_OPTIONS = _handle

    def _dispatch(self):
        policy = self.server.policy
        conn_header = self.headers.get("Connection", "").lower()
        if self.headers.get("Upgrade") or "upgrade" in conn_header:
            raise pol.PolicyError(403, "connection upgrades are not supported")
        route = pol.match_endpoint(self.command, self.path)
        if route.kind == "create":
            body = self._read_body(policy.max_create_body_bytes)
            forward_body = pol.rewrite_create(body, policy)
            self._forward(route, forward_body, remember_created=True)
            return
        extra = self._read_body(1024)
        if extra:
            raise pol.PolicyError(403, "this request takes no body")
        if route.kind not in ("ping", "volume_rm"):
            self._authorize_container(route.target)
        self._forward(route, None)

    # ── container identity ─────────────────────────────────────────────────
    def _authorize_container(self, cid):
        if not self.server.policy.require_label:
            return
        if self.server.is_known_managed(cid):
            return
        conn = self.server.connect_upstream(timeout=30)
        try:
            conn.request("GET", "/containers/%s/json" % cid, headers={"Host": "docker"})
            resp = conn.getresponse()
            data = resp.read(4 * 1024 * 1024)
            if resp.status == 404:
                raise pol.PolicyError(404, "no such container")
            if resp.status != 200:
                raise pol.PolicyError(502, "the Docker daemon could not describe that container")
        finally:
            conn.close()
        try:
            labels = json.loads(data.decode("utf-8")).get("Config", {}).get("Labels") or {}
        except ValueError:
            raise pol.PolicyError(502, "the Docker daemon sent an unreadable answer")
        if labels.get(pol.MANAGED_LABEL) != "1":
            raise pol.PolicyError(403, "that container is not a Cloud Agents runner")
        self.server.remember_managed(cid)

    # ── forwarding ──────────────────────────────────────────────────────────
    def _forward(self, route, body, remember_created=False):
        # No timeout: wait is a long poll. The client closing ends the relay.
        conn = self.server.connect_upstream(timeout=None)
        try:
            headers = {"Host": "docker"}
            if body is not None:
                headers["Content-Type"] = "application/json"
                headers["Content-Length"] = str(len(body))
            elif self.command in ("POST", "PUT"):
                headers["Content-Length"] = "0"
            conn.request(self.command, route.upstream_path(), body=body, headers=headers)
            resp = conn.getresponse()
            created_id = None
            if remember_created:
                payload = resp.read(1024 * 1024)
                if resp.status == 201:
                    try:
                        created_id = json.loads(payload.decode("utf-8")).get("Id")
                    except ValueError:
                        created_id = None
                self._send_buffered(resp, payload)
                if created_id:
                    self.server.remember_managed(created_id)
                return
            if route.kind == "delete" and resp.status in (204, 404):
                self.server.forget(route.target)
            self._relay(resp)
        finally:
            conn.close()

    def _send_head(self, resp, length):
        self.send_response(resp.status)
        for name in RELAYED_HEADERS:
            value = resp.getheader(name)
            if value:
                self.send_header(name, value)
        if length is None:
            self.send_header("Transfer-Encoding", "chunked")
        else:
            self.send_header("Content-Length", str(length))
        self.end_headers()

    def _send_buffered(self, resp, payload):
        self._send_head(resp, len(payload))
        if self.command != "HEAD":
            self.wfile.write(payload)
        self._log(resp.status)

    def _relay(self, resp):
        no_body = self.command == "HEAD" or resp.status in (204, 304)
        length = resp.getheader("Content-Length")
        if no_body:
            self._send_head(resp, 0 if resp.status != 304 else 0)
            self._log(resp.status)
            return
        if length is not None and length.isdigit():
            self._send_head(resp, int(length))
            remaining = int(length)
            while remaining > 0:
                chunk = resp.read(min(65536, remaining))
                if not chunk:
                    break
                self.wfile.write(chunk)
                remaining -= len(chunk)
            self.wfile.flush()
            self._log(resp.status)
            return
        self._send_head(resp, None)
        while True:
            chunk = resp.read1(65536) if hasattr(resp, "read1") else resp.read(65536)
            if not chunk:
                break
            self.wfile.write(("%x\r\n" % len(chunk)).encode("ascii") + chunk + b"\r\n")
            self.wfile.flush()
        self.wfile.write(b"0\r\n\r\n")
        self.wfile.flush()
        self._log(resp.status)


def build_server(environ=None):
    env = os.environ if environ is None else environ
    policy_path = env.get("DOCKER_PROXY_POLICY", "/etc/docker-proxy/policy.json")
    policy = pol.load_policy(policy_path, env)
    upstream = parse_upstream(env.get("DOCKER_PROXY_UPSTREAM", "unix:///var/run/docker.sock"))
    host, port = parse_listen(env.get("DOCKER_PROXY_LISTEN", "0.0.0.0:2375"))
    return ProxyServer((host, port), policy, upstream)


def main():
    try:
        server = build_server()
    except pol.ConfigError as exc:
        sys.stderr.write("docker-proxy: configuration error: %s\n" % exc)
        sys.exit(2)
    p = server.policy
    sys.stderr.write(
        "docker-proxy: listening on %s:%d; memory=%d pids=%d nano_cpus=%d images=%s networks=%s host_ro_paths=%s readonly_rootfs=%s caps=%s\n"
        % (server.server_address[0], server.server_address[1], p.memory, p.pids, p.nano_cpus, sorted(p.images),
           sorted(p.networks), list(p.host_ro_paths), p.readonly_rootfs, list(p.cap_add))
    )
    sys.stderr.flush()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
