"""Live checks of the Docker proxy against a real daemon (docs/runner-isolation.md).

Skipped unless DOCKER_PROXY_LIVE_URL is set. scripts/check-docker-proxy.sh sets it up: the proxy
runs as a container (non-root, read-only, capabilities dropped) in front of the CI runner's
dockerd, and these tests talk to it over HTTP and read the truth back with `docker inspect`.

    DOCKER_PROXY_LIVE_URL        host:port of the proxy
    DOCKER_PROXY_LIVE_IMAGE      the one image its policy allows (a small runner-like test image)
    DOCKER_PROXY_LIVE_RO_DIR     the allowed host directory root; the script creates RO_DIR/s1 (a real directory) and
                                 RO_DIR/evil, a symlink to /, and mounts RO_DIR read-only into the proxy
    DOCKER_PROXY_LIVE_CONTAINER  the proxy's own container name (to assert how it runs)
"""
import http.client
import json
import os
import subprocess
import unittest
import uuid

URL = os.environ.get("DOCKER_PROXY_LIVE_URL", "")
IMAGE = os.environ.get("DOCKER_PROXY_LIVE_IMAGE", "")
RO_DIR = os.environ.get("DOCKER_PROXY_LIVE_RO_DIR", "")
PROXY_CONTAINER = os.environ.get("DOCKER_PROXY_LIVE_CONTAINER", "")
# The two dedicated runner networks the script created and allowed (the compose files' agent_egress and
# runner_full), and a network that exists but is NOT allowed.
FULL_NETWORK = os.environ.get("DOCKER_PROXY_LIVE_FULL_NETWORK", "")
RESTRICTED_NETWORK = os.environ.get("DOCKER_PROXY_LIVE_RESTRICTED_NETWORK", "")

EXPECTED_CAPS = ["CHOWN", "DAC_OVERRIDE", "FOWNER", "SETGID", "SETUID"]


def call(method, path, body=None):
    host, _, port = URL.partition(":")
    conn = http.client.HTTPConnection(host, int(port), timeout=120)
    headers = {}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    conn.request(method, path, body=data, headers=headers)
    resp = conn.getresponse()
    payload = resp.read()
    conn.close()
    return resp.status, payload


def docker(*args, check=True):
    out = subprocess.run(["docker"] + list(args), capture_output=True, text=True)
    if check and out.returncode != 0:
        raise AssertionError("docker %s failed: %s" % (" ".join(args), out.stderr))
    return out


def inspect(cid):
    return json.loads(docker("inspect", cid).stdout)[0]


def container_count():
    return len(docker("ps", "-aq").stdout.split())


def runner_body(volume, **host):
    h = {
        "Binds": [volume + ":/workspace", RO_DIR + "/s1:/workspace/.attachments:ro"],
        "NetworkMode": "none",
        "Dns": [],
    }
    h.update(host)
    return {"Image": IMAGE, "Env": ["PROMPT=hello", "SESSION_ID=ci"], "HostConfig": h}


@unittest.skipUnless(URL and IMAGE and RO_DIR, "DOCKER_PROXY_LIVE_URL, _IMAGE and _RO_DIR are not set")
class Live(unittest.TestCase):
    def setUp(self):
        self.volume = "session-ci-%s-workspace" % uuid.uuid4().hex[:8]
        self.cleanup = []

    def tearDown(self):
        for cid in self.cleanup:
            docker("rm", "-f", cid, check=False)
        docker("volume", "rm", "-f", self.volume, check=False)

    def create(self, **host):
        status, payload = call("POST", "/v1.40/containers/create", runner_body(self.volume, **host))
        self.assertEqual(status, 201, payload)
        cid = json.loads(payload)["Id"]
        self.cleanup.append(cid)
        return cid

    def test_ping_and_version_prefix(self):
        self.assertEqual(call("GET", "/_ping")[0], 200)
        self.assertEqual(call("GET", "/v1.40/_ping")[0], 200)

    def test_a_runner_like_create_comes_out_with_the_isolation_settings(self):
        cid = self.create(Memory=1 << 50, PidsLimit=-1, CapDrop=[])
        info = inspect(cid)
        h = info["HostConfig"]
        self.assertEqual(h["CapDrop"], ["ALL"])
        self.assertEqual(sorted(c.replace("CAP_", "") for c in h["CapAdd"]), EXPECTED_CAPS)
        self.assertEqual(h["SecurityOpt"], ["no-new-privileges:true"])
        self.assertFalse(h["Privileged"])
        self.assertEqual(h["Memory"], 4 * 1024 ** 3)
        self.assertEqual(h["MemorySwap"], 4 * 1024 ** 3)
        self.assertEqual(h["PidsLimit"], 512)
        self.assertEqual(h["NanoCpus"], 2000000000)
        self.assertEqual(h["NetworkMode"], "none")
        self.assertFalse(h["ReadonlyRootfs"])
        self.assertEqual(h["IpcMode"], "private")
        self.assertEqual(info["Config"]["Labels"].get("cloud-agents.managed"), "1")
        self.assertEqual(h["LogConfig"]["Type"], "json-file")
        self.assertEqual(h["LogConfig"]["Config"], {"max-size": "100m", "max-file": "3"})
        self.assertEqual(sorted(m["Destination"] for m in info["Mounts"]), ["/workspace", "/workspace/.attachments"])
        self.assertFalse([m for m in info["Mounts"] if m["Destination"] == "/workspace/.attachments" and m["RW"]])

    def test_start_wait_logs_and_remove_pass_through_and_the_entrypoint_drop_works_under_policy(self):
        cid = self.create()
        self.assertEqual(call("POST", "/v1.40/containers/%s/start" % cid)[0], 204)
        status, payload = call("POST", "/v1.40/containers/%s/wait" % cid)
        self.assertEqual((status, json.loads(payload)["StatusCode"]), (200, 0), payload)
        status, logs = call("GET", "/v1.40/containers/%s/logs?stdout=true&stderr=true" % cid)
        self.assertEqual(status, 200)
        text = logs.decode("utf-8", "replace")
        self.assertIn("uid=1000", text, "the root prelude ran and dropped to the agent user: " + text)
        self.assertIn("capeff=0000000000000000", text, "the agent process holds no capabilities")
        self.assertIn("nonewprivs=1", text, "no-new-privileges is in force")
        self.assertIn(call("POST", "/v1.40/containers/%s/stop?t=1" % cid)[0], (204, 304), "stop of an exited container")
        self.assertEqual(call("DELETE", "/v1.40/containers/%s?force=true" % cid)[0], 204)
        self.assertNotEqual(docker("inspect", cid, check=False).returncode, 0, "the container is gone")
        self.cleanup.remove(cid)

    def test_volume_removal_passes_through_for_a_workspace_volume_and_is_refused_for_others(self):
        # The API deletes a session's workspace volume through the proxy (#1374): a runner create
        # makes the volume; removing it needs the container gone first, then DELETE /volumes/<name>.
        cid = self.create()
        self.assertEqual(docker("volume", "inspect", self.volume, check=False).returncode, 0, "the create made the volume")
        self.assertEqual(call("DELETE", "/v1.40/containers/%s?force=true" % cid)[0], 204)
        self.cleanup.remove(cid)
        self.assertEqual(call("DELETE", "/v1.40/volumes/%s" % self.volume)[0], 204)
        self.assertNotEqual(docker("volume", "inspect", self.volume, check=False).returncode, 0, "the volume is gone")
        # A volume that is not a runner workspace volume is refused and survives.
        other = "ca-live-other-%s" % uuid.uuid4().hex[:8]
        docker("volume", "create", other)
        try:
            self.assertEqual(call("DELETE", "/v1.40/volumes/%s" % other)[0], 403)
            self.assertEqual(docker("volume", "inspect", other, check=False).returncode, 0, "the foreign volume survives")
        finally:
            docker("volume", "rm", "-f", other, check=False)

    def test_hostile_creates_are_refused_and_nothing_is_created(self):
        before = container_count()
        hostile = [
            runner_body(self.volume, Privileged=True),
            runner_body(self.volume, Binds=["/:/host"]),
            runner_body(self.volume, Binds=["/var/run/docker.sock:/var/run/docker.sock"]),
            runner_body(self.volume, Binds=[RO_DIR + "/s1:/workspace/.attachments"]),
            runner_body(self.volume, Binds=[RO_DIR + "/evil:/workspace/.attachments:ro"]),
            runner_body(self.volume, Binds=[RO_DIR + "/evil/etc:/workspace/.attachments:ro"]),
            runner_body(self.volume, Binds=[RO_DIR + ":/workspace/.attachments:ro"]),
            runner_body(self.volume, LogConfig={"Type": "none"}),
            runner_body(self.volume, NetworkMode="host"),
            runner_body(self.volume, PidMode="host"),
            runner_body(self.volume, CapAdd=["SYS_ADMIN"]),
            runner_body(self.volume, SecurityOpt=["seccomp=unconfined"]),
            runner_body(self.volume, Devices=[{"PathOnHost": "/dev/kmsg", "PathInContainer": "/dev/kmsg", "CgroupPermissions": "rwm"}]),
            dict(runner_body(self.volume), Image="busybox:latest"),
            dict(runner_body(self.volume), Cmd=["sh"]),
        ]
        for body in hostile:
            status, payload = call("POST", "/v1.40/containers/create", body)
            self.assertIn(status, (400, 403), (body, payload))
        self.assertEqual(container_count(), before, "no container was created by a refused request")

    def test_the_shared_default_bridge_is_refused_and_the_dedicated_runner_networks_are_accepted(self):
        # #1374: a runner may no longer land on the shared default bridge, by name or by omission.
        before = container_count()
        for mode in ("default", "", "bridge"):
            status, payload = call("POST", "/v1.40/containers/create", runner_body(self.volume, NetworkMode=mode))
            self.assertEqual(status, 403, (mode, payload))
        body = runner_body(self.volume)
        del body["HostConfig"]["NetworkMode"]
        status, payload = call("POST", "/v1.40/containers/create", body)
        self.assertEqual(status, 403, ("NetworkMode omitted", payload))
        self.assertEqual(container_count(), before, "no container was created on the default bridge")
        # The dedicated networks are accepted and the daemon really attaches the runner to them.
        for network in (FULL_NETWORK, RESTRICTED_NETWORK):
            if not network:
                continue
            cid = self.create(NetworkMode=network)
            info = inspect(cid)
            self.assertEqual(info["HostConfig"]["NetworkMode"], network)
            self.assertEqual(list(info["NetworkSettings"]["Networks"]), [network])
        # An existing network the operator did not list is refused.
        status, payload = call("POST", "/v1.40/containers/create", runner_body(self.volume, NetworkMode=PROXY_CONTAINER + "-unlisted"))
        self.assertEqual(status, 403, payload)

    def test_a_real_symlink_planted_in_the_attachments_directory_is_refused(self):
        # RO_DIR/evil is a symlink to / (made by the script as the "API" would). The daemon would follow it.
        before = container_count()
        status, payload = call("POST", "/v1.40/containers/create", runner_body(self.volume, Binds=[RO_DIR + "/evil:/workspace/.attachments:ro"]))
        self.assertEqual(status, 403, payload)
        self.assertIn(b"symbolic link", payload)
        self.assertEqual(container_count(), before)

    def test_a_runner_is_found_by_prefix_but_acted_on_by_its_full_id(self):
        cid = self.create()
        self.assertEqual(call("POST", "/v1.40/containers/%s/start" % cid[:12])[0], 204)
        self.assertEqual(call("POST", "/v1.40/containers/%s/wait" % cid[:12])[0], 200)

    def test_the_rest_of_the_daemon_api_is_unreachable(self):
        for method, path in (
            ("GET", "/containers/json"), ("GET", "/info"), ("GET", "/version"), ("GET", "/images/json"),
            ("POST", "/images/create?fromImage=alpine"), ("POST", "/volumes/create"), ("POST", "/networks/create"),
            ("GET", "/events"), ("POST", "/build"),
        ):
            self.assertEqual(call(method, path)[0], 403, (method, path))

    def test_only_containers_the_proxy_labelled_can_be_acted_on(self):
        name = "ca-unlabelled-%s" % uuid.uuid4().hex[:8]
        cid = docker("create", "--name", name, "--network", "none", IMAGE).stdout.strip()
        self.cleanup.append(cid)
        for method, path in (
            ("POST", "/containers/%s/start" % cid), ("POST", "/containers/%s/stop?t=1" % cid),
            ("DELETE", "/containers/%s?force=true" % cid), ("GET", "/containers/%s/logs?stdout=true" % cid),
            ("GET", "/containers/%s/json" % cid), ("POST", "/containers/%s/wait" % name),
            ("POST", "/containers/%s/start" % cid[:12]), ("DELETE", "/containers/%s?force=true" % cid[:12]),
        ):
            self.assertEqual(call(method, path)[0], 403, (method, path))
        self.assertEqual(inspect(cid)["State"]["Status"], "created", "it was neither started nor removed")
        if PROXY_CONTAINER:
            self.assertEqual(call("DELETE", "/containers/%s?force=true" % PROXY_CONTAINER)[0], 403, "the proxy cannot remove itself")

    def test_workspace_volumes_can_be_removed_and_others_cannot(self):
        docker("volume", "create", self.volume)
        self.assertEqual(call("DELETE", "/v1.43/volumes/%s" % self.volume)[0], 204)
        keep = "ci-keep-%s" % uuid.uuid4().hex[:8]
        docker("volume", "create", keep)
        try:
            self.assertEqual(call("DELETE", "/v1.43/volumes/%s" % keep)[0], 403)
            self.assertEqual(docker("volume", "inspect", keep, check=False).returncode, 0)
        finally:
            docker("volume", "rm", "-f", keep, check=False)

    @unittest.skipUnless(PROXY_CONTAINER, "DOCKER_PROXY_LIVE_CONTAINER is not set")
    def test_the_proxy_itself_runs_unprivileged(self):
        info = inspect(PROXY_CONTAINER)
        self.assertEqual(info["Config"]["User"], "10002:10002")
        self.assertTrue(info["HostConfig"]["ReadonlyRootfs"])
        self.assertEqual(info["HostConfig"]["CapDrop"], ["ALL"])
        self.assertFalse(info["HostConfig"]["Privileged"])


if __name__ == "__main__":
    unittest.main()
