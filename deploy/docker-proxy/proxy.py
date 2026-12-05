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
import re
import select
import socket
import sys
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import policy as pol

RELAYED_HEADERS = ("Content-Type", "Api-Version", "Docker-Experimental", "Ostype")
MAX_CONNECTIONS = 64
CLIENT_TIMEOUT_SECONDS = 30
_CHUNK_SIZE_RE = re.compile(rb"[0-9a-fA-F]{1,8}")
_FULL_ID_RE = re.compile(r"[0-9a-f]{64}")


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

    def __init__(self, address, policy, upstream, max_connections=MAX_CONNECTIONS, client_timeout=CLIENT_TIMEOUT_SECONDS):
        super().__init__(address, Handler)
        self.policy = policy
        self.upstream = upstream
        self.client_timeout = client_timeout
        self._slots = threading.BoundedSemaphore(max_connections)
        # Serialises the container-budget check with the create it guards, so concurrent creates
        # cannot all pass the check before any of them is counted.
        self.create_lock = threading.Lock()

    def connect_upstream(self, timeout=None):
        kind, where = self.upstream
        if kind == "unix":
            return UnixHTTPConnection(where, timeout=timeout)
        return http.client.HTTPConnection(where[0], where[1], timeout=timeout)

    # A bounded number of concurrent connections: each costs a thread (and a PID of the proxy's own
    # pids limit). Beyond the bound the answer is a bare 503 written without starting a thread.
    def process_request(self, request, client_address):
        if not self._slots.acquire(blocking=False):
            try:
                request.sendall(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            except OSError:
                pass
            self.shutdown_request(request)
            return
        super().process_request(request, client_address)

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self._slots.release()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "docker-proxy"
    sys_version = ""
    timeout = CLIENT_TIMEOUT_SECONDS

    def setup(self):
        self.timeout = self.server.client_timeout
        super().setup()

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
                line = self.rfile.readline(32)
                size_text = line.rstrip(b"\r\n")
                # Only a plain hex size: no sign, no 0x, no underscore, no chunk extension.
                if not line.endswith(b"\n") or not _CHUNK_SIZE_RE.fullmatch(size_text):
                    raise pol.PolicyError(400, "malformed chunked body")
                size = int(size_text, 16)
                if size == 0:
                    while True:
                        trailer = self.rfile.readline(64)
                        if trailer in (b"\r\n", b"\n", b""):
                            break
                    return data
                if len(data) + size > limit:
                    raise pol.PolicyError(413, "the request body is too large")
                chunk = self.rfile.read(size)
                if len(chunk) != size:
                    raise pol.PolicyError(400, "malformed chunked body")
                data += chunk
                if self.rfile.readline(4) not in (b"\r\n", b"\n"):
                    raise pol.PolicyError(400, "malformed chunked body")
        length = self.headers.get("Content-Length")
        if length is None:
            return b""
        if not length.isdigit() or len(length) > 12:
            raise pol.PolicyError(400, "malformed Content-Length")
        if int(length) > limit:
            raise pol.PolicyError(413, "the request body is too large")
        data = self.rfile.read(int(length))
        if len(data) != int(length):
            raise pol.PolicyError(400, "the request body ended early")
        return data

    # ── the one handler ─────────────────────────────────────────────────────
    def _handle(self):
        try:
            self._dispatch()
        except pol.PolicyError as exc:
            self._reply(exc.status, exc.message)
        except (BrokenPipeError, ConnectionResetError, TimeoutError, http.client.HTTPException):
            # The client went away, timed out, or the watchdog closed the upstream connection.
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
            with self.server.create_lock:
                self._check_container_budget()
                self._forward(route, forward_body)
            return
        extra = self._read_body(1024)
        # A client library may send an empty JSON object on these (and nothing else is accepted).
        if extra and not (route.kind in ("start", "stop", "wait") and extra.strip() == b"{}"):
            raise pol.PolicyError(403, "this request takes no body")
        if route.kind == "volume_rm":
            self._authorize_volume(route.target)
        if route.kind not in ("ping", "volume_rm"):
            if policy.require_label:
                route.target = self._authorize_container(route.target)
        self._forward(route, None)

    # ── container identity ─────────────────────────────────────────────────
    def _inspect(self, ref):
        conn = self.server.connect_upstream(timeout=30)
        try:
            conn.request("GET", "/containers/%s/json" % ref, headers={"Host": "docker"})
            resp = conn.getresponse()
            data = resp.read(4 * 1024 * 1024)
            return resp.status, data
        finally:
            conn.close()

    def _authorize_container(self, ref):
        """The FULL id of the labelled container the client's string names, or a refusal. Asked of
        the daemon on every call (no cache: nothing to go stale, and a local socket round trip is
        cheap next to a docker run), and the action then goes to that full id, never to the
        client's string, so a name or prefix cannot resolve differently at the action."""
        status, data = self._inspect(ref)
        if status == 404:
            raise pol.PolicyError(404, "no such container")
        if status != 200:
            raise pol.PolicyError(502, "the Docker daemon could not describe that container")
        try:
            doc = json.loads(data.decode("utf-8"))
        except (ValueError, RecursionError):
            raise pol.PolicyError(502, "the Docker daemon sent an unreadable answer")
        full = doc.get("Id") if isinstance(doc, dict) else None
        labels = (doc.get("Config") or {}).get("Labels") or {}
        if not isinstance(full, str) or not _FULL_ID_RE.fullmatch(full):
            raise pol.PolicyError(502, "the Docker daemon sent an unreadable answer")
        if labels.get(pol.MANAGED_LABEL) != "1":
            raise pol.PolicyError(403, "that container is not a Cloud Agents runner")
        return full

    def _authorize_volume(self, name):
        """Refuse to remove a workspace volume that any container NOT labelled as this proxy's runner
        mounts (a compromised API cannot use the proxy to delete another workload's volume). The
        proxy does not create volumes (a bind auto-creates them), so a volume itself carries no
        label; the container list, filtered by volume, is the only ownership signal. A volume no
        container references is allowed: that is the normal state after the API removes its runner.
        Residual (docs/runner-isolation.md): a managed runner of ANOTHER session is not told apart."""
        conn = self.server.connect_upstream(timeout=30)
        try:
            query = urllib.parse.urlencode({"all": "1", "filters": json.dumps({"volume": [name]}, separators=(",", ":"))})
            conn.request("GET", "/containers/json?" + query, headers={"Host": "docker"})
            resp = conn.getresponse()
            data = resp.read(8 * 1024 * 1024)
            if resp.status != 200:
                raise pol.PolicyError(502, "the Docker daemon could not list its containers")
        finally:
            conn.close()
        try:
            users = json.loads(data.decode("utf-8"))
            unmanaged = [c for c in users if (c.get("Labels") or {}).get(pol.MANAGED_LABEL) != "1"]
        except (ValueError, RecursionError, TypeError, AttributeError):
            raise pol.PolicyError(502, "the Docker daemon sent an unreadable answer")
        if unmanaged:
            raise pol.PolicyError(403, "that volume is used by a container that is not a Cloud Agents runner")

    def _check_container_budget(self):
        """Refuse a create when this proxy's labelled containers already number the policy's cap."""
        cap = self.server.policy.max_containers
        conn = self.server.connect_upstream(timeout=30)
        try:
            query = urllib.parse.urlencode({"all": "1", "filters": json.dumps({"label": [pol.MANAGED_LABEL + "=1"]}, separators=(",", ":"))})
            conn.request("GET", "/containers/json?" + query, headers={"Host": "docker"})
            resp = conn.getresponse()
            data = resp.read(8 * 1024 * 1024)
            if resp.status != 200:
                raise pol.PolicyError(502, "the Docker daemon could not list its containers")
        finally:
            conn.close()
        try:
            count = len(json.loads(data.decode("utf-8")))
        except (ValueError, RecursionError, TypeError):
            raise pol.PolicyError(502, "the Docker daemon sent an unreadable answer")
        if count >= cap:
            raise pol.PolicyError(429, "too many runner containers (the proxy's limit is %d)" % cap)

    # ── forwarding ──────────────────────────────────────────────────────────
    def _watch_client(self, conn, stop):
        """While an upstream answer is awaited (a wait can take hours), notice the client going away
        (an orderly close or a reset) and shut the upstream connection, which ends the blocked read."""
        sock = self.connection
        while not stop.is_set():
            gone = False
            try:
                readable, _, _ = select.select([sock], [], [], 2.0)
                if readable:
                    try:
                        gone = sock.recv(1, socket.MSG_PEEK) == b""
                    except OSError:
                        gone = True
                    if not gone:
                        stop.wait(1.0)
            except (OSError, ValueError):
                gone = True
            if gone:
                if conn.sock is not None:
                    try:
                        conn.sock.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass
                return

    def _forward(self, route, body):
        # No timeout: wait is a long poll. A watchdog ends the relay when the client disconnects.
        conn = self.server.connect_upstream(timeout=None)
        stop = threading.Event()
        watcher = None
        try:
            headers = {"Host": "docker"}
            if body is not None:
                headers["Content-Type"] = "application/json"
                headers["Content-Length"] = str(len(body))
            elif self.command in ("POST", "PUT"):
                headers["Content-Length"] = "0"
            conn.request(self.command, route.upstream_path(), body=body, headers=headers)
            if route.kind in ("wait", "logs"):
                watcher = threading.Thread(target=self._watch_client, args=(conn, stop), daemon=True)
                watcher.start()
            resp = conn.getresponse()
            if route.kind == "create":
                payload = resp.read(1024 * 1024)
                self._send_buffered(resp, payload)
                return
            self._relay(resp)
        finally:
            stop.set()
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


def startup_banner(server):
    """The one-line startup summary. A function (not inline in main) so a test can
    run it: it once named a policy attribute that no longer existed and the proxy
    crashed at startup before serving a single request."""
    p = server.policy
    return (
        "docker-proxy: listening on %s:%d; memory=%d pids=%d nano_cpus=%d images=%s networks=%s "
        "host_ro_dirs=%s host_ro_files=%s readonly_rootfs=%s caps=%s\n"
        % (server.server_address[0], server.server_address[1], p.memory, p.pids, p.nano_cpus,
           sorted(p.images), sorted(p.networks), list(p.host_ro_dirs), list(p.host_ro_files),
           p.readonly_rootfs, list(p.cap_add))
    )


def main():
    try:
        server = build_server()
    except pol.ConfigError as exc:
        sys.stderr.write("docker-proxy: configuration error: %s\n" % exc)
        sys.exit(2)
    sys.stderr.write(startup_banner(server))
    sys.stderr.flush()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
