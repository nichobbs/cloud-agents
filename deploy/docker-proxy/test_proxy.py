"""The proxy end to end against a fake daemon on a unix socket (python3 -m unittest, no Docker)."""
import http.client
import json
import os
import socketserver
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler

import policy as pol
import proxy as prx

RUNNER_ID = "a" * 64
OTHER_ID = "b" * 64


class FakeDaemon(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True

    def __init__(self, path):
        super().__init__(path, FakeHandler)
        self.requests = []
        self.labels = {RUNNER_ID: {"cloud-agents.managed": "1"}, OTHER_ID: {}, "postgres": {"com.docker.compose.service": "postgres"}}
        self.created = []


class FakeHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def address_string(self):
        return "unix"

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def _json(self, status, doc):
        raw = json.dumps(doc).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _chunked(self, parts, delay=0.0):
        self.send_response(200)
        self.send_header("Content-Type", "application/vnd.docker.raw-stream")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        for part in parts:
            self.wfile.write(("%x\r\n" % len(part)).encode() + part + b"\r\n")
            self.wfile.flush()
            time.sleep(delay)
        self.wfile.write(b"0\r\n\r\n")

    def _any(self):
        body = self._body()
        self.server.requests.append((self.command, self.path, body))
        path = self.path.split("?")[0]
        if path == "/_ping":
            raw = b"OK"
            self.send_response(200)
            self.send_header("Content-Length", "2")
            self.send_header("Api-Version", "1.43")
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(raw)
            return
        if path == "/containers/create":
            cid = "c" * 64
            self.server.created.append(json.loads(body))
            self.server.labels[cid] = json.loads(body).get("Labels", {})
            return self._json(201, {"Id": cid, "Warnings": []})
        parts = path.strip("/").split("/")
        if parts[0] == "containers" and len(parts) >= 2:
            cid = parts[1]
            if cid not in self.server.labels:
                return self._json(404, {"message": "No such container: " + cid})
            action = parts[2] if len(parts) > 2 else ""
            if self.command == "GET" and action == "json":
                return self._json(200, {"Id": cid, "Config": {"Labels": self.server.labels[cid]}})
            if action in ("start", "stop"):
                self.send_response(204)
                self.end_headers()
                return
            if action == "wait":
                return self._chunked([b'{"StatusCode":0}\n'], 0.0)
            if action == "logs":
                return self._chunked([b"\x01\x00\x00\x00\x00\x00\x00\x03abc", b"\x01\x00\x00\x00\x00\x00\x00\x03def"], 0.05)
            if self.command == "DELETE":
                self.send_response(204)
                self.end_headers()
                return
        if parts[0] == "volumes" and self.command == "DELETE":
            self.send_response(204)
            self.end_headers()
            return
        self._json(500, {"message": "the fake daemon does not know " + self.path})

    do_GET = do_POST = do_DELETE = do_HEAD = _any


def request(port, method, path, body=None, headers=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    h = dict(headers or {})
    if body is not None:
        h.setdefault("Content-Type", "application/json")
    conn.request(method, path, body=body, headers=h)
    resp = conn.getresponse()
    data = resp.read()
    conn.close()
    return resp.status, data, resp


class ProxyEndToEnd(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.dir = tempfile.mkdtemp()
        cls.sock = os.path.join(cls.dir, "docker.sock")
        cls.daemon = FakeDaemon(cls.sock)
        threading.Thread(target=cls.daemon.serve_forever, daemon=True).start()
        values = dict(pol.DEFAULTS)
        values["host_ro_paths"] = "/var/lib/cloud-agents/attachments"
        values["networks"] = "default,none,cloud-agents-egress"
        cls.server = prx.ProxyServer(("127.0.0.1", 0), pol.Policy(values), ("unix", cls.sock))
        cls.port = cls.server.server_address[1]
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.daemon.shutdown()

    def setUp(self):
        self.daemon.requests.clear()
        self.daemon.created.clear()

    def seen(self):
        return [(m, p.split("?")[0]) for m, p, _ in self.daemon.requests]

    def test_ping(self):
        status, data, resp = request(self.port, "GET", "/v1.40/_ping")
        self.assertEqual((status, data), (200, b"OK"))
        self.assertEqual(resp.getheader("Api-Version"), "1.43")

    def test_create_is_rewritten_before_the_daemon_sees_it(self):
        sent = json.dumps(
            {"Image": "claude-code:base", "Env": ["A=b"], "HostConfig": {"Binds": ["session-s-workspace:/workspace"], "NetworkMode": "none", "Memory": 1 << 50}}
        ).encode()
        status, data, _ = request(self.port, "POST", "/v1.40/containers/create", sent)
        self.assertEqual(status, 201)
        self.assertEqual(json.loads(data)["Id"], "c" * 64)
        got = self.daemon.created[0]
        self.assertEqual(got["HostConfig"]["CapDrop"], ["ALL"])
        self.assertEqual(got["HostConfig"]["Memory"], 4 * 1024 ** 3)
        self.assertEqual(got["HostConfig"]["SecurityOpt"], ["no-new-privileges:true"])
        self.assertEqual(got["Labels"], {"cloud-agents.managed": "1"})

    def test_hostile_create_never_reaches_the_daemon(self):
        for doc in (
            {"Image": "claude-code:base", "HostConfig": {"Privileged": True}},
            {"Image": "claude-code:base", "HostConfig": {"Binds": ["/:/host"]}},
            {"Image": "claude-code:base", "HostConfig": {"NetworkMode": "host"}},
            {"Image": "ubuntu"},
        ):
            status, data, _ = request(self.port, "POST", "/containers/create", json.dumps(doc).encode())
            self.assertEqual(status, 403, doc)
            self.assertIn("message", json.loads(data))
        status, _, _ = request(self.port, "POST", "/containers/create", b'{"Image":"claude-code:base","Image":"x"}')
        self.assertEqual(status, 400)
        self.assertEqual(self.seen(), [])

    def test_a_chunked_create_body_is_read(self):
        sent = json.dumps({"Image": "codex:base", "Env": []}).encode()
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        conn.putrequest("POST", "/containers/create")
        conn.putheader("Transfer-Encoding", "chunked")
        conn.putheader("Content-Type", "application/json")
        conn.endheaders()
        conn.send(("%x\r\n" % len(sent)).encode() + sent + b"\r\n0\r\n\r\n")
        self.assertEqual(conn.getresponse().status, 201)
        conn.close()

    def test_runner_containers_pass_and_others_are_refused(self):
        for method, path, ok in (
            ("POST", "/v1.40/containers/%s/start" % RUNNER_ID, 204),
            ("POST", "/v1.40/containers/%s/stop?t=10" % RUNNER_ID, 204),
            ("DELETE", "/v1.40/containers/%s?force=true" % RUNNER_ID, 204),
            ("GET", "/v1.40/containers/%s/json" % RUNNER_ID, 200),
        ):
            status, _, _ = request(self.port, method, path, None)
            self.assertEqual(status, ok, (method, path))
        self.daemon.requests.clear()
        for cid in (OTHER_ID, "postgres"):
            for method, path in (
                ("POST", "/containers/%s/start" % cid), ("POST", "/containers/%s/stop?t=1" % cid),
                ("DELETE", "/containers/%s?force=true" % cid), ("GET", "/containers/%s/logs?stdout=true" % cid),
                ("POST", "/containers/%s/wait" % cid), ("GET", "/containers/%s/json" % cid),
            ):
                status, _, _ = request(self.port, method, path, None)
                self.assertEqual(status, 403, (method, path))
        # the only thing the daemon saw is the label look-ups, never an action on those containers
        for method, path in self.seen():
            self.assertTrue(method == "GET" and path.endswith("/json"), (method, path))

    def test_an_unknown_container_is_a_404(self):
        status, data, _ = request(self.port, "POST", "/containers/%s/start" % ("d" * 12), None)
        self.assertEqual(status, 404)

    def test_a_container_created_through_the_proxy_is_usable_at_once(self):
        status, data, _ = request(self.port, "POST", "/containers/create", json.dumps({"Image": "codex:base"}).encode())
        cid = json.loads(data)["Id"]
        self.daemon.requests.clear()
        status, _, _ = request(self.port, "POST", "/containers/%s/start" % cid, None)
        self.assertEqual(status, 204)
        self.assertEqual(self.seen(), [("POST", "/containers/%s/start" % cid)], "remembered: no label look-up needed")

    def test_logs_and_wait_are_streamed_through(self):
        status, data, resp = request(self.port, "GET", "/v1.40/containers/%s/logs?stdout=true&stderr=true" % RUNNER_ID)
        self.assertEqual(status, 200)
        self.assertEqual(data, b"\x01\x00\x00\x00\x00\x00\x00\x03abc\x01\x00\x00\x00\x00\x00\x00\x03def")
        self.assertEqual(resp.getheader("Content-Type"), "application/vnd.docker.raw-stream")
        status, data, _ = request(self.port, "POST", "/containers/%s/wait" % RUNNER_ID, None)
        self.assertEqual((status, json.loads(data)["StatusCode"]), (200, 0))

    def test_everything_else_is_refused_and_never_forwarded(self):
        for method, path in (
            ("GET", "/containers/json"), ("GET", "/info"), ("GET", "/version"), ("GET", "/images/json"),
            ("POST", "/containers/%s/exec" % RUNNER_ID), ("POST", "/containers/%s/kill" % RUNNER_ID),
            ("GET", "/containers/%s/archive?path=/" % RUNNER_ID), ("POST", "/networks/create"), ("POST", "/volumes/create"),
            ("DELETE", "/volumes/pg_data"), ("POST", "/containers/..%2f..%2fcreate"), ("GET", "/containers/%s/../json" % RUNNER_ID),
        ):
            status, _, _ = request(self.port, method, path, b"{}" if method == "POST" else None)
            self.assertEqual(status, 403, (method, path))
        self.assertEqual(self.seen(), [])

    def test_connection_upgrades_are_refused(self):
        status, _, _ = request(self.port, "POST", "/containers/%s/start" % RUNNER_ID, None, {"Connection": "Upgrade", "Upgrade": "tcp"})
        self.assertEqual(status, 403)
        self.assertEqual(self.seen(), [])

    def test_a_body_on_a_call_that_takes_none_is_refused(self):
        status, _, _ = request(self.port, "POST", "/containers/%s/start" % RUNNER_ID, b'{"x": "' + b"a" * 2000 + b'"}')
        self.assertIn(status, (403, 413))
        self.assertEqual(self.seen(), [])

    def test_a_small_body_on_a_call_that_takes_none_is_refused_too(self):
        status, _, _ = request(self.port, "POST", "/containers/%s/start" % RUNNER_ID, b'{"a":1}')
        self.assertEqual(status, 403)
        self.assertEqual(self.seen(), [])

    def test_volume_removal_is_limited_to_workspace_volumes(self):
        status, _, _ = request(self.port, "DELETE", "/v1.43/volumes/session-gh-1-abc-workspace", None)
        self.assertEqual(status, 204)

    def test_an_oversized_create_body_is_refused(self):
        big = json.dumps({"Image": "claude-code:base", "Env": ["A=" + "x" * (5 * 1024 * 1024)]}).encode()
        try:
            status, _, _ = request(self.port, "POST", "/containers/create", big)
        except (BrokenPipeError, ConnectionResetError):
            status = 413  # refused before the body was read: the server closed while we were still sending
        self.assertEqual(status, 413)
        self.assertEqual(self.seen(), [])

    def test_a_dead_daemon_is_a_502_not_a_hang(self):
        dead = prx.ProxyServer(("127.0.0.1", 0), pol.Policy(dict(pol.DEFAULTS)), ("unix", os.path.join(self.dir, "missing.sock")))
        threading.Thread(target=dead.serve_forever, daemon=True).start()
        try:
            status, _, _ = request(dead.server_address[1], "GET", "/_ping")
            self.assertEqual(status, 502)
        finally:
            dead.shutdown()


class Startup(unittest.TestCase):
    def test_bad_configuration_refuses_to_start(self):
        with self.assertRaises(pol.ConfigError):
            prx.build_server({"DOCKER_PROXY_MEMORY": "lots", "DOCKER_PROXY_POLICY": "/nonexistent"})
        with self.assertRaises(pol.ConfigError):
            prx.parse_upstream("http://x")
        with self.assertRaises(pol.ConfigError):
            prx.parse_listen("nonsense")

    def test_upstream_forms(self):
        self.assertEqual(prx.parse_upstream("unix:///var/run/docker.sock"), ("unix", "/var/run/docker.sock"))
        self.assertEqual(prx.parse_upstream("tcp://dockerd:2375"), ("tcp", ("dockerd", 2375)))


if __name__ == "__main__":
    unittest.main()
