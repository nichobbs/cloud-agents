"""The proxy end to end against a fake daemon on a unix socket (python3 -m unittest, no Docker)."""
import http.client
import json
import os
import socket
import socketserver
import tempfile
import threading
import time
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler

import policy as pol
import proxy as prx

RUNNER_ID = "a" * 64
OTHER_ID = "b" * 64
PG_ID = "9" * 64


class FakeDaemon(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True

    def __init__(self, path):
        super().__init__(path, FakeHandler)
        self.requests = []
        self.containers = {
            RUNNER_ID: {"labels": {"cloud-agents.managed": "1"}, "name": "runner-a"},
            OTHER_ID: {"labels": {}, "name": "other-b"},
            PG_ID: {"labels": {"com.docker.compose.service": "postgres"}, "name": "postgres"},
        }
        self.created = []
        self.create_delay = 0.0

    def resolve(self, ref):
        if ref in self.containers:
            return ref
        for cid, c in self.containers.items():
            if c["name"] == ref:
                return cid
        matches = [cid for cid in self.containers if cid.startswith(ref)]
        return matches[0] if len(matches) == 1 else None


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
            cid = ("c%d" % len(self.server.containers)).ljust(64, "c")
            doc = json.loads(body)
            time.sleep(self.server.create_delay)
            self.server.created.append(doc)
            self.server.containers[cid] = {"labels": doc.get("Labels", {}), "name": "new-" + cid[:6]}
            return self._json(201, {"Id": cid, "Warnings": []})
        if path == "/containers/json":
            filters = json.loads(urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query).get("filters", ["{}"])[0])
            out = []
            for cid, c in self.server.containers.items():
                if "label" in filters and not all(c["labels"].get(f.split("=")[0]) == f.split("=")[1] for f in filters["label"]):
                    continue
                if "volume" in filters and not set(filters["volume"]) & set(c.get("volumes", [])):
                    continue
                out.append({"Id": cid, "Labels": c["labels"]})
            return self._json(200, out)
        parts = path.strip("/").split("/")
        if parts[0] == "containers" and len(parts) >= 2:
            cid = self.server.resolve(parts[1])
            if cid is None:
                return self._json(404, {"message": "No such container: " + parts[1]})
            action = parts[2] if len(parts) > 2 else ""
            if self.command == "GET" and action == "json":
                return self._json(200, {"Id": cid, "Config": {"Labels": self.server.containers[cid]["labels"]}})
            if action in ("start", "stop"):
                self.send_response(204)
                self.end_headers()
                return
            if action == "wait":
                return self._chunked([b'{"StatusCode":0}\n'], 0.0)
            if action == "logs":
                return self._chunked([b"\x01\x00\x00\x00\x00\x00\x00\x03abc", b"\x01\x00\x00\x00\x00\x00\x00\x03def"], 0.05)
            if self.command == "DELETE":
                del self.server.containers[cid]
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
        values["host_ro_dirs"] = "/var/lib/cloud-agents/attachments"
        values["max_containers"] = "3"
        values["networks"] = "none,cloud-agents-egress,cloud-agents-runner-full"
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
        self.assertTrue(json.loads(data)["Id"].startswith("c"))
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
        sent = json.dumps({"Image": "codex:base", "Env": [], "HostConfig": {"NetworkMode": "none"}}).encode()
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
            ("GET", "/v1.40/containers/%s/json" % RUNNER_ID, 200),
        ):
            status, _, _ = request(self.port, method, path, None)
            self.assertEqual(status, ok, (method, path))
        self.daemon.requests.clear()
        for cid in (OTHER_ID, "postgres", PG_ID[:12], "other-b"):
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

    def test_the_action_goes_to_the_full_id_the_label_was_checked_on(self):
        status, _, _ = request(self.port, "POST", "/containers/%s/start" % RUNNER_ID[:12])
        self.assertEqual(status, 204)
        status, _, _ = request(self.port, "POST", "/containers/runner-a/stop?t=1")
        self.assertEqual(status, 204)
        acted = [p for m, p in self.seen() if m == "POST"]
        self.assertEqual(acted, ["/containers/%s/start" % RUNNER_ID, "/containers/%s/stop" % RUNNER_ID], "never the client's prefix or name")

    def test_an_unknown_container_is_a_404(self):
        status, data, _ = request(self.port, "POST", "/containers/%s/start" % ("d" * 12), None)
        self.assertEqual(status, 404)

    def test_a_prefix_that_once_named_a_runner_does_not_authorise_a_later_unlabelled_container(self):
        # The reviewer's sequence: act on a runner by a short prefix, delete it by its full id, then a new
        # UNLABELLED container appears whose id starts with the same prefix. Nothing is remembered.
        prefix = "e" * 12
        runner = prefix + "1" * 52
        self.daemon.containers[runner] = {"labels": {"cloud-agents.managed": "1"}, "name": "tmp-runner"}
        self.assertEqual(request(self.port, "POST", "/containers/%s/start" % prefix)[0], 204)
        self.assertEqual(request(self.port, "DELETE", "/containers/%s?force=true" % runner)[0], 204)
        self.assertNotIn(runner, self.daemon.containers)
        impostor = prefix + "2" * 52
        self.daemon.containers[impostor] = {"labels": {}, "name": "tmp-other"}
        self.daemon.requests.clear()
        for method, path in (("POST", "/containers/%s/start" % prefix), ("DELETE", "/containers/%s?force=true" % prefix), ("POST", "/containers/%s/stop?t=1" % impostor)):
            self.assertEqual(request(self.port, method, path)[0], 403, (method, path))
        for method, path in self.seen():
            self.assertTrue(method == "GET" and path.endswith("/json"), "only look-ups reached the daemon: %s %s" % (method, path))
        self.assertIn(impostor, self.daemon.containers)
        del self.daemon.containers[impostor]

    def test_a_label_removed_after_a_successful_call_is_noticed_at_once(self):
        cid = "f" * 64
        self.daemon.containers[cid] = {"labels": {"cloud-agents.managed": "1"}, "name": "flip"}
        self.assertEqual(request(self.port, "POST", "/containers/%s/start" % cid)[0], 204)
        self.daemon.containers[cid]["labels"] = {}
        self.assertEqual(request(self.port, "POST", "/containers/%s/start" % cid)[0], 403, "no stale authorisation")
        del self.daemon.containers[cid]

    def test_a_container_created_through_the_proxy_is_usable(self):
        status, data, _ = request(self.port, "POST", "/containers/create", json.dumps({"Image": "codex:base", "HostConfig": {"NetworkMode": "none"}}).encode())
        cid = json.loads(data)["Id"]
        status, _, _ = request(self.port, "POST", "/containers/%s/start" % cid, None)
        self.assertEqual(status, 204)
        self.assertEqual(request(self.port, "DELETE", "/containers/%s?force=true" % cid)[0], 204)

    def test_an_empty_json_object_body_is_tolerated_on_start_stop_wait_only(self):
        for path in ("/containers/%s/start" % RUNNER_ID, "/containers/%s/stop?t=1" % RUNNER_ID, "/containers/%s/wait" % RUNNER_ID):
            self.assertEqual(request(self.port, "POST", path, b"{}")[0] in (200, 204), True, path)
            self.assertEqual(request(self.port, "POST", path, b" {} ")[0] in (200, 204), True, path)
            self.assertEqual(request(self.port, "POST", path, b'{"a":1}')[0], 403, path)
            self.assertEqual(request(self.port, "POST", path, b"[]")[0], 403, path)

    def test_the_runner_container_cap_is_enforced_by_counting_labelled_containers(self):
        created = []
        try:
            for _ in range(4):
                status, data, _ = request(self.port, "POST", "/containers/create", json.dumps({"Image": "codex:base", "HostConfig": {"NetworkMode": "none"}}).encode())
                if status == 201:
                    created.append(json.loads(data)["Id"])
                else:
                    self.assertEqual(status, 429)
                    break
            self.assertLessEqual(len(created) + 1, 3, "the policy cap is 3 labelled containers, one already exists")
        finally:
            for cid in created:
                self.daemon.containers.pop(cid, None)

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

    def test_volume_removal_is_refused_while_an_unmanaged_container_uses_it(self):
        vol = "session-gh-2-abc-workspace"
        self.daemon.containers[PG_ID]["volumes"] = [vol]
        try:
            status, _, _ = request(self.port, "DELETE", "/v1.43/volumes/" + vol, None)
            self.assertEqual(status, 403)
            self.assertNotIn(("DELETE", "/v1.43/volumes/" + vol), self.seen())
            # a managed runner using it (its own) does not block the removal
            self.daemon.containers[PG_ID].pop("volumes")
            self.daemon.containers[RUNNER_ID]["volumes"] = [vol]
            self.assertEqual(request(self.port, "DELETE", "/v1.43/volumes/" + vol, None)[0], 204)
        finally:
            self.daemon.containers[PG_ID].pop("volumes", None)
            self.daemon.containers[RUNNER_ID].pop("volumes", None)

    def test_volume_removal_with_an_unmanaged_user_among_managed_ones_is_refused(self):
        vol = "session-gh-3-abc-workspace"
        self.daemon.containers[RUNNER_ID]["volumes"] = [vol]
        self.daemon.containers[OTHER_ID]["volumes"] = [vol]
        try:
            self.assertEqual(request(self.port, "DELETE", "/volumes/" + vol, None)[0], 403)
        finally:
            self.daemon.containers[RUNNER_ID].pop("volumes", None)
            self.daemon.containers[OTHER_ID].pop("volumes", None)

    def test_concurrent_creates_cannot_exceed_the_container_budget(self):
        path = os.path.join(self.dir, "budget.sock")
        daemon = FakeDaemon(path)
        daemon.create_delay = 0.1  # widens the list-then-create window
        threading.Thread(target=daemon.serve_forever, daemon=True).start()
        values = dict(pol.DEFAULTS)
        values["max_containers"] = "4"
        server = prx.ProxyServer(("127.0.0.1", 0), pol.Policy(values), ("unix", path))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        statuses = []

        def create():
            statuses.append(request(server.server_address[1], "POST", "/containers/create", json.dumps({"Image": "codex:base", "HostConfig": {"NetworkMode": "none"}}).encode())[0])

        try:
            threads = [threading.Thread(target=create) for _ in range(12)]
            for t in threads:
                t.start()
            for t in threads:
                t.join(30)
            managed = [c for c in daemon.containers.values() if c["labels"].get("cloud-agents.managed") == "1"]
            self.assertEqual(len(managed), 4, "cap 4, one already existed, so three creates fit exactly")
            self.assertEqual(statuses.count(201), 3, statuses)
            self.assertEqual(statuses.count(429), 9, statuses)
        finally:
            server.shutdown()
            daemon.shutdown()

    def _client_leaves_during(self, action, started_by):
        """A client that disconnects mid-`action` releases the upstream connection AND its slot:
        with a one-slot server, a fresh request succeeds afterwards (not a 503)."""
        path = os.path.join(self.dir, "leave-%s.sock" % action)
        daemon = FakeDaemon(path)
        daemon.wait_started = threading.Event()
        daemon.wait_closed = threading.Event()
        original = FakeHandler.do_POST, FakeHandler.do_GET

        def hold(handler):
            if handler.path.split("?")[0].endswith("/" + action):
                handler._body()
                handler.send_response(200)
                handler.send_header("Transfer-Encoding", "chunked")
                handler.end_headers()
                handler.wfile.flush()
                handler.server.wait_started.set()
                try:
                    handler.connection.settimeout(10)
                    handler.connection.recv(1)  # b"" once the proxy closes its upstream connection
                except OSError:
                    pass
                handler.server.wait_closed.set()
                return
            FakeHandler._any(handler)

        FakeHandler.do_POST = FakeHandler.do_GET = hold
        threading.Thread(target=daemon.serve_forever, daemon=True).start()
        server = prx.ProxyServer(("127.0.0.1", 0), pol.Policy(dict(pol.DEFAULTS)), ("unix", path), max_connections=1, client_timeout=5)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        port = server.server_address[1]
        try:
            sock = socket.create_connection(("127.0.0.1", port), timeout=5)
            sock.sendall(started_by % RUNNER_ID.encode())
            self.assertTrue(daemon.wait_started.wait(5), "the request reached the daemon")
            busy = socket.create_connection(("127.0.0.1", port), timeout=5)
            self.assertTrue(busy.recv(4096).startswith(b"HTTP/1.1 503"), "the only slot is held while the client is connected")
            busy.close()
            sock.close()
            self.assertTrue(daemon.wait_closed.wait(10), "the proxy closed its upstream connection after the client left")
            deadline = time.time() + 10
            status = None
            while time.time() < deadline:
                status = request(port, "GET", "/_ping")[0]
                if status == 200:
                    break
                time.sleep(0.2)
            self.assertEqual(status, 200, "the connection slot was released")
        finally:
            FakeHandler.do_POST, FakeHandler.do_GET = original
            server.shutdown()
            daemon.shutdown()

    def test_a_client_leaving_during_a_wait_releases_the_upstream_connection_and_the_slot(self):
        self._client_leaves_during("wait", b"POST /containers/%s/wait HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n")

    def test_a_client_leaving_during_logs_releases_the_upstream_connection_and_the_slot(self):
        self._client_leaves_during("logs", b"GET /containers/%s/logs?stdout=true&follow=true HTTP/1.1\r\nHost: x\r\n\r\n")

    def test_an_oversized_create_body_is_refused(self):
        big = json.dumps({"Image": "claude-code:base", "Env": ["A=" + "x" * (5 * 1024 * 1024)]}).encode()
        try:
            status, _, _ = request(self.port, "POST", "/containers/create", big)
        except (BrokenPipeError, ConnectionResetError):
            status = 413  # refused before the body was read: the server closed while we were still sending
        self.assertEqual(status, 413)
        self.assertEqual(self.seen(), [])

    def test_hostile_chunk_sizes_are_refused_without_reading_unbounded(self):
        for size in (b"-1", b"+5", b"0x5", b"5_0", b"5;ext=1", b"", b" 5", b"zz", b"fffffffff", b"5\x00"):
            sock = socket.create_connection(("127.0.0.1", self.port), timeout=5)
            sock.sendall(b"POST /containers/create HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n" + size + b"\r\nhello\r\n0\r\n\r\n")
            data = sock.recv(4096)
            sock.close()
            self.assertTrue(data.startswith(b"HTTP/1.1 400") or data.startswith(b"HTTP/1.1 413"), (size, data[:40]))
        self.assertEqual(self.seen(), [])

    def test_a_chunked_body_over_the_cap_is_refused_cumulatively(self):
        small = pol.Policy(dict(pol.DEFAULTS, max_create_body_bytes="1024"))
        server = prx.ProxyServer(("127.0.0.1", 0), small, ("unix", self.sock))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            sock = socket.create_connection(("127.0.0.1", server.server_address[1]), timeout=5)
            sock.sendall(b"POST /containers/create HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n")
            for _ in range(3):
                sock.sendall(b"200\r\n" + b"a" * 512 + b"\r\n")
            data = sock.recv(4096)
            sock.close()
            self.assertTrue(data.startswith(b"HTTP/1.1 413"), data[:40])
        finally:
            server.shutdown()

    def test_a_slow_client_is_cut_off_by_the_read_timeout(self):
        server = prx.ProxyServer(("127.0.0.1", 0), pol.Policy(dict(pol.DEFAULTS)), ("unix", self.sock), client_timeout=0.5)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            sock = socket.create_connection(("127.0.0.1", server.server_address[1]), timeout=10)
            sock.sendall(b"POST /containers/create HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n{")
            started = time.time()
            data = sock.recv(4096)  # the server gives up and closes: EOF (or an error answer)
            self.assertLess(time.time() - started, 5)
            self.assertNotIn(b"201", data)
            sock.close()
        finally:
            server.shutdown()

    def test_concurrent_connections_are_capped_with_a_503(self):
        server = prx.ProxyServer(("127.0.0.1", 0), pol.Policy(dict(pol.DEFAULTS)), ("unix", self.sock), max_connections=2, client_timeout=5)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        held = []
        try:
            port = server.server_address[1]
            for _ in range(2):
                sock = socket.create_connection(("127.0.0.1", port), timeout=5)
                sock.sendall(b"GET /_ping HTTP/1.1\r\nHost: x\r\n")  # a request that never completes: holds its slot
                held.append(sock)
            time.sleep(0.3)
            third = socket.create_connection(("127.0.0.1", port), timeout=5)
            data = third.recv(4096)
            third.close()
            self.assertTrue(data.startswith(b"HTTP/1.1 503"), data[:40])
            for sock in held:
                sock.close()
            time.sleep(6)  # the held slots time out and are released
            status, _, _ = request(port, "GET", "/_ping")
            self.assertEqual(status, 200, "slots are released")
        finally:
            for sock in held:
                sock.close()
            server.shutdown()

    def test_deeply_nested_create_bodies_are_a_400_and_the_proxy_survives(self):
        deep = b'{"Image":"claude-code:base","Env":' + b"[" * 200000 + b"]" * 200000 + b"}"
        status, _, _ = request(self.port, "POST", "/containers/create", deep)
        self.assertEqual(status, 400)
        self.assertEqual(request(self.port, "GET", "/_ping")[0], 200)

    def test_a_client_that_goes_away_during_a_wait_ends_the_upstream_request(self):
        daemon = self.daemon
        daemon.wait_hold = threading.Event()
        original = FakeHandler._any

        def slow(handler):
            if handler.path.split("?")[0].endswith("/wait") and not getattr(handler.server, "release", False):
                handler._body()
                handler.server.requests.append((handler.command, handler.path, b""))
                handler.send_response(200)
                handler.send_header("Transfer-Encoding", "chunked")
                handler.end_headers()
                handler.wfile.flush()
                handler.server.wait_started.set()
                try:
                    handler.connection.settimeout(10)
                    handler.connection.recv(1)  # returns b"" when the proxy closes its upstream connection
                except OSError:
                    pass
                handler.server.wait_closed.set()
                return
            original(handler)

        daemon.wait_started = threading.Event()
        daemon.wait_closed = threading.Event()
        FakeHandler.do_POST = slow
        try:
            sock = socket.create_connection(("127.0.0.1", self.port), timeout=5)
            sock.sendall(b"POST /containers/%s/wait HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n" % RUNNER_ID.encode())
            self.assertTrue(daemon.wait_started.wait(5), "the wait reached the daemon")
            sock.close()
            self.assertTrue(daemon.wait_closed.wait(10), "the proxy closed its upstream connection after the client left")
        finally:
            FakeHandler.do_POST = original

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

    def test_startup_banner_runs_for_a_real_server(self):
        # main() writes this line before serving; it once read an attribute the policy no
        # longer had, so the proxy died at startup with every other test green.
        values = dict(pol.DEFAULTS)
        values["host_ro_files"] = "/etc/ssl/corp-ca.pem"
        server = prx.ProxyServer(("127.0.0.1", 0), pol.Policy(values), ("unix", "/nonexistent.sock"))
        try:
            line = prx.startup_banner(server)
        finally:
            server.server_close()
        self.assertTrue(line.startswith("docker-proxy: listening on 127.0.0.1:"))
        self.assertIn("host_ro_files=['/etc/ssl/corp-ca.pem']", line)
        self.assertIn("host_ro_dirs=[]", line)
        self.assertTrue(line.endswith("\n"))

    def test_upstream_forms(self):
        self.assertEqual(prx.parse_upstream("unix:///var/run/docker.sock"), ("unix", "/var/run/docker.sock"))
        self.assertEqual(prx.parse_upstream("tcp://dockerd:2375"), ("tcp", ("dockerd", 2375)))


if __name__ == "__main__":
    unittest.main()
