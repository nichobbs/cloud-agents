"""Unit tests for the pure policy (python3 -m unittest, no Docker)."""
import json
import unittest

import policy as pol


def make_policy(**overrides):
    values = dict(pol.DEFAULTS)
    values["host_ro_paths"] = "/var/lib/cloud-agents/attachments,/etc/ssl/corp-ca.pem"
    values["networks"] = "default,none,cloud-agents-egress"
    values.update(overrides)
    return pol.Policy(values)


P = make_policy()


def body(**kw):
    doc = {"Image": "claude-code:base", "Env": ["PROMPT=hi"], "HostConfig": {"Binds": [], "NetworkMode": "none"}}
    doc.update(kw)
    return json.dumps(doc).encode()


def with_host(**host):
    doc = {"Image": "claude-code:base", "Env": ["PROMPT=hi"], "HostConfig": {"Binds": [], "NetworkMode": "none"}}
    doc["HostConfig"].update(host)
    return json.dumps(doc).encode()


class Endpoints(unittest.TestCase):
    def kind(self, method, target):
        return pol.match_endpoint(method, target).kind

    def test_allowed_calls_of_the_api(self):
        cid = "a" * 64
        cases = [
            ("GET", "/_ping", "ping"),
            ("HEAD", "/_ping", "ping"),
            ("GET", "/v1.40/_ping", "ping"),
            ("POST", "/v1.40/containers/create", "create"),
            ("POST", "/containers/create", "create"),
            ("POST", "/v1.40/containers/%s/start" % cid, "start"),
            ("POST", "/v1.40/containers/%s/stop?t=10" % cid, "stop"),
            ("POST", "/v1.40/containers/%s/stop" % cid, "stop"),
            ("POST", "/v1.40/containers/%s/wait" % cid, "wait"),
            ("POST", "/v1.40/containers/%s/wait?condition=not-running" % cid, "wait"),
            ("DELETE", "/v1.40/containers/%s?force=true" % cid, "delete"),
            ("DELETE", "/v1.40/containers/%s" % cid, "delete"),
            ("GET", "/v1.40/containers/%s/logs?stdout=true&stderr=true" % cid, "logs"),
            ("GET", "/v1.40/containers/%s/json" % cid, "inspect"),
            ("DELETE", "/v1.43/volumes/session-gh-12345-abc-workspace", "volume_rm"),
            ("DELETE", "/volumes/session-abc-workspace", "volume_rm"),
        ]
        for method, target, kind in cases:
            self.assertEqual(self.kind(method, target), kind, (method, target))

    def test_everything_else_is_refused(self):
        cid = "b" * 64
        cases = [
            ("GET", "/containers/json"), ("GET", "/v1.40/containers/json?all=1"), ("GET", "/info"), ("GET", "/version"),
            ("GET", "/images/json"), ("POST", "/images/create?fromImage=evil"), ("POST", "/build"),
            ("POST", "/containers/%s/exec" % cid), ("POST", "/containers/%s/kill" % cid), ("POST", "/containers/%s/attach" % cid),
            ("POST", "/containers/%s/restart" % cid), ("POST", "/containers/%s/update" % cid), ("POST", "/containers/%s/rename" % cid),
            ("GET", "/containers/%s/archive?path=/" % cid), ("PUT", "/containers/%s/archive?path=/" % cid),
            ("GET", "/containers/%s/top" % cid), ("GET", "/containers/%s/stats" % cid), ("GET", "/containers/%s/export" % cid),
            ("POST", "/commit"), ("GET", "/events"), ("GET", "/system/df"), ("POST", "/networks/create"), ("GET", "/networks"),
            ("POST", "/volumes/create"), ("GET", "/volumes"), ("POST", "/swarm/init"), ("GET", "/secrets"), ("GET", "/plugins"),
            ("POST", "/exec/%s/start" % cid), ("POST", "/session"), ("POST", "/auth"),
            # right path, wrong method
            ("GET", "/containers/create"), ("PUT", "/containers/create"), ("GET", "/containers/%s/start" % cid),
            ("POST", "/containers/%s/logs" % cid), ("DELETE", "/containers/%s/json" % cid), ("POST", "/_ping"),
            ("DELETE", "/_ping"), ("PATCH", "/containers/create"), ("OPTIONS", "/containers/create"),
            # a volume that is not a runner workspace, or a forced removal
            ("DELETE", "/volumes/pg_data"), ("DELETE", "/volumes/user-gh-1-claude-home"), ("DELETE", "/volumes/caddy_data"),
            ("DELETE", "/volumes/session-x-workspace?force=true"),
            # wrong API version family
            ("GET", "/v2.0/_ping"), ("GET", "/v1/_ping"), ("GET", "/v1.400/_ping"), ("GET", "/v1.4x/_ping"),
        ]
        for method, target in cases:
            with self.assertRaises(pol.PolicyError, msg=(method, target)) as ctx:
                pol.match_endpoint(method, target)
            self.assertEqual(ctx.exception.status, 403, (method, target))

    def test_path_traversal_and_encoding(self):
        cid = "c" * 12
        cases = [
            "/containers/%s/../create" % cid, "/containers/../containers/create", "/containers//create", "//containers/create",
            "/containers/%2e%2e/create", "/containers/%2fcreate", "/containers/%s/start%%00" % cid, "/containers/%s/start;x" % cid,
            "/containers/%s/start\\" % cid, "/containers/%s/start\n" % cid, "/containers/a b/start", "/containers/create/",
            "/v1.40/../containers/create", "/containers/%s/start/extra" % cid, "/containers/a..b/start", "/containers/..a/start", "/Containers/create", "/containers/create%20",
            "/" + "a" * 600,
        ]
        for target in cases:
            with self.assertRaises(pol.PolicyError, msg=target):
                pol.match_endpoint("POST", target)

    def test_queries_are_strict(self):
        cid = "d" * 12
        cases = [
            ("POST", "/containers/%s/stop?t=-1" % cid), ("POST", "/containers/%s/stop?t=9999" % cid),
            ("POST", "/containers/%s/stop?t=1&t=2" % cid), ("POST", "/containers/%s/stop?signal=SIGKILL" % cid),
            ("POST", "/containers/%s/stop?t" % cid), ("POST", "/containers/create?name=x"),
            ("DELETE", "/containers/%s?v=true" % cid), ("DELETE", "/containers/%s?link=true" % cid),
            ("DELETE", "/containers/%s?force=maybe" % cid), ("GET", "/containers/%s/logs?follow=yes" % cid),
            ("GET", "/containers/%s/logs?tail=-5" % cid), ("POST", "/containers/%s/wait?condition=evil" % cid),
            ("GET", "/containers/%s/logs?stdout=true&stdout=true" % cid), ("POST", "/containers/%s/start?detachKeys=x" % cid),
        ]
        for method, target in cases:
            with self.assertRaises(pol.PolicyError, msg=target):
                pol.match_endpoint(method, target)

    def test_upstream_path_is_rebuilt_not_echoed(self):
        route = pol.match_endpoint("POST", "/v1.40/containers/" + "e" * 12 + "/stop?t=10")
        self.assertEqual(route.upstream_path(), "/containers/" + "e" * 12 + "/stop?t=10")
        route = pol.match_endpoint("DELETE", "/v1.40/containers/" + "e" * 12 + "?force=true")
        self.assertEqual(route.upstream_path(), "/containers/" + "e" * 12 + "?force=true")


class CreateRewrite(unittest.TestCase):
    def rewrite(self, raw, policy=P):
        return json.loads(pol.rewrite_create(raw, policy))

    def refuse(self, raw, status=None, policy=P):
        with self.assertRaises(pol.PolicyError) as ctx:
            pol.rewrite_create(raw, policy)
        if status is not None:
            self.assertEqual(ctx.exception.status, status)
        return ctx.exception.message

    def test_a_runner_like_body_is_rewritten_to_policy(self):
        out = self.rewrite(
            json.dumps(
                {
                    "Image": "codex:base",
                    "Env": ["PROMPT=x", "REPO_URL=https://github.com/o/r"],
                    "HostConfig": {
                        "Binds": [
                            "session-gh-1-abc-workspace:/workspace",
                            "user-gh-1-codex-home:/home/codex-user",
                            "/var/lib/cloud-agents/attachments/s1:/workspace/.attachments:ro",
                            "/etc/ssl/corp-ca.pem:/etc/host-ca.pem:ro",
                        ],
                        "NetworkMode": "cloud-agents-egress",
                        "Dns": ["10.0.0.2"],
                    },
                }
            ).encode()
        )
        h = out["HostConfig"]
        self.assertEqual(h["CapDrop"], ["ALL"])
        self.assertEqual(sorted(h["CapAdd"]), ["CHOWN", "DAC_OVERRIDE", "FOWNER", "SETGID", "SETUID"])
        self.assertEqual(h["SecurityOpt"], ["no-new-privileges:true"])
        self.assertIs(h["Privileged"], False)
        self.assertEqual(h["Memory"], 4 * 1024 ** 3)
        self.assertEqual(h["MemorySwap"], h["Memory"])
        self.assertEqual(h["PidsLimit"], 512)
        self.assertEqual(h["NanoCpus"], 2000000000)
        self.assertIs(h["ReadonlyRootfs"], False)
        self.assertEqual(h["IpcMode"], "private")
        self.assertEqual(h["NetworkMode"], "cloud-agents-egress")
        self.assertEqual(h["Dns"], ["10.0.0.2"])
        self.assertEqual(len(h["Binds"]), 4)
        self.assertEqual(out["Labels"], {"cloud-agents.managed": "1"})
        self.assertEqual(out["Image"], "codex:base")
        self.assertEqual(out["Env"], ["PROMPT=x", "REPO_URL=https://github.com/o/r"])

    def test_missing_limits_are_added_and_client_limits_are_replaced(self):
        out = self.rewrite(with_host(Memory=1 << 50, MemorySwap=-1, PidsLimit=-1, NanoCpus=64 * 10 ** 9, CapDrop=[], ReadonlyRootfs=True))
        h = out["HostConfig"]
        self.assertEqual(h["Memory"], 4 * 1024 ** 3)
        self.assertEqual(h["MemorySwap"], 4 * 1024 ** 3)
        self.assertEqual(h["PidsLimit"], 512)
        self.assertEqual(h["NanoCpus"], 2000000000)
        self.assertEqual(h["CapDrop"], ["ALL"])
        self.assertIs(h["ReadonlyRootfs"], False)

    def test_hostile_bodies_are_refused(self):
        hostile = {
            "privileged": with_host(Privileged=True),
            "host pid": with_host(PidMode="host"),
            "host ipc": with_host(IpcMode="host"),
            "container ipc": with_host(IpcMode="container:abc"),
            "host uts": with_host(UTSMode="host"),
            "host userns": with_host(UsernsMode="host"),
            "host cgroupns": with_host(CgroupnsMode="host"),
            "host network": with_host(NetworkMode="host"),
            "container network": with_host(NetworkMode="container:abc"),
            "bridge by name": with_host(NetworkMode="bridge"),
            "unlisted network": with_host(NetworkMode="other-net"),
            "cap_add sys_admin": with_host(CapAdd=["SYS_ADMIN"]),
            "cap_add all": with_host(CapAdd=["ALL"]),
            "cap_add net_admin": with_host(CapAdd=["CAP_NET_ADMIN"]),
            "seccomp unconfined": with_host(SecurityOpt=["seccomp=unconfined"]),
            "apparmor unconfined": with_host(SecurityOpt=["apparmor=unconfined"]),
            "label disable": with_host(SecurityOpt=["label=disable"]),
            "devices": with_host(Devices=[{"PathOnHost": "/dev/sda", "PathInContainer": "/dev/sda", "CgroupPermissions": "rwm"}]),
            "device cgroup rules": with_host(DeviceCgroupRules=["a *:* rwm"]),
            "mounts": with_host(Mounts=[{"Type": "bind", "Source": "/", "Target": "/host"}]),
            "tmpfs": with_host(Tmpfs={"/x": ""}),
            "volumes from": with_host(VolumesFrom=["db"]),
            "links": with_host(Links=["db:db"]),
            "port bindings": with_host(PortBindings={"22/tcp": [{"HostPort": "22"}]}),
            "publish all": with_host(PublishAllPorts=True),
            "sysctls": with_host(Sysctls={"net.ipv4.ip_forward": "1"}),
            "ulimits": with_host(Ulimits=[{"Name": "nofile", "Soft": 1, "Hard": 1}]),
            "extra hosts": with_host(ExtraHosts=["evil:1.2.3.4"]),
            "group add": with_host(GroupAdd=["docker"]),
            "cgroup parent": with_host(CgroupParent="/system.slice"),
            "runtime": with_host(Runtime="nvidia"),
            "init": with_host(Init=True),
            "restart policy": with_host(RestartPolicy={"Name": "always"}),
            "auto remove": with_host(AutoRemove=True),
            "log config": with_host(LogConfig={"Type": "syslog"}),
            "host bind root": with_host(Binds=["/:/host"]),
            "host bind rw": with_host(Binds=["/var/lib/cloud-agents/attachments/s1:/workspace/.attachments"]),
            "host bind rw explicit": with_host(Binds=["/var/lib/cloud-agents/attachments/s1:/workspace/.attachments:rw"]),
            "host bind unlisted": with_host(Binds=["/etc:/workspace/.attachments:ro"]),
            "host bind docker sock": with_host(Binds=["/var/run/docker.sock:/var/run/docker.sock"]),
            "host bind traversal": with_host(Binds=["/var/lib/cloud-agents/attachments/../../../etc:/workspace/.attachments:ro"]),
            "host bind prefix lookalike": with_host(Binds=["/var/lib/cloud-agents/attachments-evil/x:/workspace/.attachments:ro"]),
            "host bind wrong target": with_host(Binds=["/var/lib/cloud-agents/attachments/s1:/etc/passwd:ro"]),
            "host bind wrong target 2": with_host(Binds=["/etc/ssl/corp-ca.pem:/etc/shadow:ro"]),
            "relative host bind": with_host(Binds=["./x:/workspace:ro"]),
            "volume option z": with_host(Binds=["session-s-workspace:/workspace:z"]),
            "volume option shared": with_host(Binds=["session-s-workspace:/workspace:rw,shared"]),
            "other volume": with_host(Binds=["pg_data:/workspace"]),
            "workspace to root": with_host(Binds=["session-s-workspace:/"]),
            "workspace to etc": with_host(Binds=["session-s-workspace:/etc"]),
            "observed rw": with_host(Binds=["session-s-workspace:/workspace/observed"]),
            "home wrong harness": with_host(Binds=["user-gh-1-claude-home:/home/codex-user"]),
            "home to root": with_host(Binds=["user-gh-1-claude-home:/root"]),
            "default home wrong": with_host(Binds=["claude-home-default:/home/gemini-user"]),
            "bind with newline": with_host(Binds=["session-s-workspace:/workspace\n:ro"]),
            "bind not a string": with_host(Binds=[1]),
            "binds not a list": with_host(Binds="session-s-workspace:/workspace"),
            "too many binds": with_host(Binds=["session-s-workspace:/workspace"] * 20),
            "dns not ip": with_host(Dns=["evil.example"]),
            "dns not list": with_host(Dns="1.1.1.1"),
            "wrong image": body(Image="ubuntu:latest"),
            "image with registry": body(Image="evil.example/claude-code:base"),
            "image digest": body(Image="claude-code@sha256:" + "0" * 64),
            "image latest": body(Image="claude-code:latest"),
            "image missing": json.dumps({"Env": []}).encode(),
            "image not a string": body(Image=["claude-code:base"]),
            "cmd": body(Cmd=["sh", "-c", "evil"]),
            "entrypoint": body(Entrypoint=["sh"]),
            "user root": body(User="root"),
            "working dir": body(WorkingDir="/"),
            "labels": body(Labels={"cloud-agents.managed": "0"}),
            "exposed ports": body(ExposedPorts={"22/tcp": {}}),
            "tty": body(Tty=True),
            "volumes": body(Volumes={"/x": {}}),
            "hostname": body(Hostname="x"),
            "env not list": body(Env="A=b"),
            "env entry not string": body(Env=[1]),
            "env without equals": body(Env=["NOEQUALS"]),
            "env empty name": body(Env=["=x"]),
            "env nul": body(Env=["A=b\u0000c"]),
            "hostconfig not object": body(HostConfig=[]),
            "network mode not string": with_host(NetworkMode=7),
            "not json": b"{",
            "not an object": b"[]",
            "not utf8": b"\xff\xfe",
            "duplicate key": b'{"Image":"claude-code:base","Image":"ubuntu"}',
            "duplicate host key": b'{"Image":"claude-code:base","HostConfig":{"Privileged":true,"Privileged":false}}',
        }
        for name, raw in hostile.items():
            with self.assertRaises(pol.PolicyError, msg=name):
                pol.rewrite_create(raw, P)

    def test_the_forwarded_body_is_the_proxys_own(self):
        # A duplicate-key trick must not reach the daemon: refused above; and what is
        # forwarded never contains a field the client sent that the policy did not write.
        raw = with_host(Binds=["session-s-workspace:/workspace"], Dns=[])
        out = json.loads(pol.rewrite_create(raw, P))
        self.assertEqual(sorted(out), ["Env", "HostConfig", "Image", "Labels"])
        self.assertNotIn("Dns", out["HostConfig"])

    def test_every_allowed_target_and_default_network(self):
        binds = [
            "session-s-workspace:/workspace", "session-s-workspace:/workspace:ro", "session-gh-1-s-workspace:/workspace/observed:ro",
            "user-gh-1-claude-home:/home/claude-user", "user-gh-1-antigravity-home:/home/antigravity-user:ro",
            "claude-home-default:/home/claude-user", "codex-home-default:/home/codex-user", "opencode-home-default:/home/opencode-user",
            "gemini-home-default:/home/gemini-user", "antigravity-home-default:/home/antigravity-user",
        ]
        for network in ("", "none", "default", "cloud-agents-egress"):
            out = self.rewrite(with_host(Binds=binds, NetworkMode=network))
            self.assertEqual(len(out["HostConfig"]["Binds"]), len(binds))
            self.assertEqual(out["HostConfig"]["NetworkMode"], "" if network == "default" else network)

    def test_a_client_cap_add_inside_the_policy_is_accepted_and_replaced(self):
        out = self.rewrite(with_host(CapAdd=["CHOWN", "cap_setuid"], SecurityOpt=["no-new-privileges:true"]))
        self.assertEqual(sorted(out["HostConfig"]["CapAdd"]), ["CHOWN", "DAC_OVERRIDE", "FOWNER", "SETGID", "SETUID"])

    def test_too_large_body(self):
        small = make_policy(max_create_body_bytes="1024")
        big = body(Env=["A=" + "x" * 2000])
        with self.assertRaises(pol.PolicyError) as ctx:
            pol.rewrite_create(big, small)
        self.assertEqual(ctx.exception.status, 413)

    def test_readonly_rootfs_adds_tmpfs(self):
        out = self.rewrite(body(), make_policy(readonly_rootfs="1"))
        self.assertIs(out["HostConfig"]["ReadonlyRootfs"], True)
        self.assertIn("/tmp", out["HostConfig"]["Tmpfs"])

    def test_host_binds_need_a_configured_prefix(self):
        none = make_policy(host_ro_paths="")
        with self.assertRaises(pol.PolicyError):
            pol.rewrite_create(with_host(Binds=["/etc/ssl/corp-ca.pem:/etc/host-ca.pem:ro"]), none)


class Configuration(unittest.TestCase):
    def test_defaults_parse(self):
        p = pol.Policy(dict(pol.DEFAULTS))
        self.assertEqual(p.memory, 4 * 1024 ** 3)
        self.assertEqual(p.pids, 512)
        self.assertEqual(p.nano_cpus, 2000000000)
        self.assertEqual(p.networks, frozenset(["", "none"]))
        self.assertFalse(p.readonly_rootfs)
        self.assertTrue(p.require_label)

    def test_strict_parsing_refuses_garbage(self):
        bad = [
            ("memory", "4gb"), ("memory", "-1"), ("memory", ""), ("memory", "0"), ("memory", "10k"), ("memory", "9999999g"), ("memory", "4 g"),
            ("cpus", "0"), ("cpus", "2.x"), ("cpus", "-1"), ("cpus", "100"), ("cpus", "1e3"), ("cpus", "2.0005"),
            ("pids", "8"), ("pids", "70000"), ("pids", "-5"), ("pids", "5.5"),
            ("images", ""), ("images", "Bad Image"), ("images", "x:"), ("images", "UPPER:tag"),
            ("networks", "host"), ("networks", "container"), ("networks", "bad net"), ("networks", "bridge"),
            ("host_ro_paths", "relative/path"), ("host_ro_paths", "/"), ("host_ro_paths", "/a/../b"), ("host_ro_paths", "/a//b"),
            ("host_ro_paths", "/a b"), ("host_ro_paths", "/a/"),
            ("readonly_rootfs", "true"), ("readonly_rootfs", "yes"), ("readonly_rootfs", "2"),
            ("require_label", "on"), ("cap_add", "SYS_ADMIN"), ("cap_add", "NOPE"), ("cap_add", "net_admin"),
            ("max_create_body_bytes", "10"), ("max_create_body_bytes", "x"),
        ]
        for key, value in bad:
            values = dict(pol.DEFAULTS)
            values[key] = value
            with self.assertRaises(pol.ConfigError, msg=(key, value)):
                pol.Policy(values)

    def test_environment_overrides_the_file(self):
        import os
        import tempfile

        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "policy.json")
            with open(path, "w") as fh:
                json.dump({"memory": "2g", "pids": 300, "networks": ["default", "none", "x-net"]}, fh)
            p = pol.load_policy(path, {})
            self.assertEqual(p.memory, 2 * 1024 ** 3)
            self.assertEqual(p.pids, 300)
            self.assertIn("x-net", p.networks)
            p = pol.load_policy(path, {"DOCKER_PROXY_MEMORY": "8g", "DOCKER_PROXY_PIDS": ""})
            self.assertEqual(p.memory, 8 * 1024 ** 3)
            self.assertEqual(p.pids, 300)
            with self.assertRaises(pol.ConfigError):
                pol.load_policy(path, {"DOCKER_PROXY_PIDS": "lots"})

    def test_policy_file_errors_are_fatal(self):
        import os
        import tempfile

        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "policy.json")
            for content in ('{"nope": 1}', "[]", "not json", '{"memory": true}', '{"memory": {"a": 1}}', '{"images": [1]}'):
                with open(path, "w") as fh:
                    fh.write(content)
                with self.assertRaises(pol.ConfigError, msg=content):
                    pol.load_policy(path, {})
        # a missing file is fine: the defaults apply
        self.assertEqual(pol.load_policy("/nonexistent/policy.json", {}).pids, 512)

    def test_forbidden_capabilities_can_never_be_configured(self):
        for cap in sorted(pol.FORBIDDEN_CAPS):
            with self.assertRaises(pol.ConfigError, msg=cap):
                pol.parse_caps(cap)


if __name__ == "__main__":
    unittest.main()
