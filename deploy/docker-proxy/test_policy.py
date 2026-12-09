"""Unit tests for the pure policy (python3 -m unittest, no Docker)."""
import json
import unittest

import policy as pol


import os
import tempfile

_TMP = tempfile.mkdtemp()
ATT_ROOT = os.path.join(_TMP, "attachments")
os.makedirs(os.path.join(ATT_ROOT, "s1"))
os.makedirs(os.path.join(ATT_ROOT, "sess-2"))


def make_policy(**overrides):
    values = dict(pol.DEFAULTS)
    values["host_ro_dirs"] = ATT_ROOT
    values["host_ro_files"] = "/etc/ssl/corp-ca.pem"
    values["networks"] = "none,cloud-agents-egress,cloud-agents-runner-full"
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
                            ATT_ROOT + "/s1:/workspace/.attachments:ro",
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
            "the shared default bridge by name": with_host(NetworkMode="default"),
            "the shared default bridge by omission": with_host(NetworkMode=""),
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
            "host bind rw": with_host(Binds=[ATT_ROOT + "/s1:/workspace/.attachments"]),
            "host bind rw explicit": with_host(Binds=[ATT_ROOT + "/s1:/workspace/.attachments:rw"]),
            "host bind unlisted": with_host(Binds=["/etc:/workspace/.attachments:ro"]),
            "host bind docker sock": with_host(Binds=["/var/run/docker.sock:/var/run/docker.sock"]),
            "host bind traversal": with_host(Binds=[ATT_ROOT + "/../../../etc:/workspace/.attachments:ro"]),
            "host bind prefix lookalike": with_host(Binds=[ATT_ROOT + "-evil/s1:/workspace/.attachments:ro"]),
            "host bind wrong target": with_host(Binds=[ATT_ROOT + "/s1:/etc/passwd:ro"]),
            "host bind wrong target 2": with_host(Binds=["/etc/ssl/corp-ca.pem:/etc/shadow:ro"]),
            "attachments root itself": with_host(Binds=[ATT_ROOT + ":/workspace/.attachments:ro"]),
            "attachments free-form depth": with_host(Binds=[ATT_ROOT + "/s1/sub:/workspace/.attachments:ro"]),
            "attachments name with dot": with_host(Binds=[ATT_ROOT + "/s1.x:/workspace/.attachments:ro"]),
            "attachments missing dir": with_host(Binds=[ATT_ROOT + "/nope:/workspace/.attachments:ro"]),
            "attachments dir to ca target": with_host(Binds=[ATT_ROOT + "/s1:/etc/host-ca.pem:ro"]),
            "ca file to attachments target": with_host(Binds=["/etc/ssl/corp-ca.pem:/workspace/.attachments:ro"]),
            "ca lookalike": with_host(Binds=["/etc/ssl/corp-ca.pem.evil:/etc/host-ca.pem:ro"]),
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
        for network in ("none", "cloud-agents-egress", "cloud-agents-runner-full"):
            out = self.rewrite(with_host(Binds=binds, NetworkMode=network))
            self.assertEqual(len(out["HostConfig"]["Binds"]), len(binds))
            self.assertEqual(out["HostConfig"]["NetworkMode"], network)

    def test_a_client_cap_add_inside_the_policy_is_accepted_and_replaced(self):
        out = self.rewrite(with_host(CapAdd=["CHOWN", "cap_setuid"], SecurityOpt=["no-new-privileges:true"]))
        self.assertEqual(sorted(out["HostConfig"]["CapAdd"]), ["CHOWN", "DAC_OVERRIDE", "FOWNER", "SETGID", "SETUID"])

    def test_more_than_eight_dns_entries_are_refused(self):
        with self.assertRaises(pol.PolicyError):
            pol.rewrite_create(with_host(Dns=["10.0.0.%d" % i for i in range(9)]), P)
        self.assertEqual(len(self.rewrite(with_host(Dns=["10.0.0.%d" % i for i in range(8)]))["HostConfig"]["Dns"]), 8)

    def test_the_log_driver_is_forced_with_a_size_cap(self):
        out = self.rewrite(body())
        self.assertEqual(out["HostConfig"]["LogConfig"], {"Type": "json-file", "Config": {"max-size": "100m", "max-file": "3"}})
        out = self.rewrite(body(), make_policy(log_max_size="10m", log_max_file="2"))
        self.assertEqual(out["HostConfig"]["LogConfig"]["Config"], {"max-size": "10m", "max-file": "2"})

    def test_a_client_log_config_is_refused(self):
        with self.assertRaises(pol.PolicyError):
            pol.rewrite_create(with_host(LogConfig={"Type": "none"}), P)

    def test_deeply_nested_json_is_a_refusal_not_a_crash(self):
        deep = b'{"Image":"claude-code:base","Env":' + b"[" * 100000 + b"]" * 100000 + b"}"
        with self.assertRaises(pol.PolicyError) as ctx:
            pol.rewrite_create(deep, P)
        self.assertEqual(ctx.exception.status, 400)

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
        none = make_policy(host_ro_files="", host_ro_dirs="")
        with self.assertRaises(pol.PolicyError):
            pol.rewrite_create(with_host(Binds=["/etc/ssl/corp-ca.pem:/etc/host-ca.pem:ro"]), none)


class HostBinds(unittest.TestCase):
    """The host-path binds are the one place a runner is handed something outside its volumes, so every
    component is checked on the real filesystem the proxy sees (symlinks refused)."""

    def setUp(self):
        self.root = tempfile.mkdtemp()
        self.att = os.path.join(self.root, "attachments")
        os.makedirs(os.path.join(self.att, "s1"))
        os.makedirs(os.path.join(self.root, "secret"))
        open(os.path.join(self.root, "secret", "x"), "w").write("x")
        self.p = make_policy(host_ro_dirs=self.att, host_ro_files="/etc/ssl/corp-ca.pem")

    def bind(self, source, target="/workspace/.attachments", mode="ro"):
        return with_host(Binds=["%s:%s:%s" % (source, target, mode)])

    def test_a_real_session_directory_is_accepted(self):
        out = json.loads(pol.rewrite_create(self.bind(self.att + "/s1"), self.p))
        self.assertEqual(out["HostConfig"]["Binds"], [self.att + "/s1:/workspace/.attachments:ro"])

    def test_a_symlink_as_the_session_directory_is_refused(self):
        os.symlink("/", os.path.join(self.att, "evil-root"))
        os.symlink(os.path.join(self.root, "secret"), os.path.join(self.att, "evil-secret"))
        os.symlink("../secret", os.path.join(self.att, "evil-rel"))
        os.symlink("s1", os.path.join(self.att, "evil-sibling"))
        for name in ("evil-root", "evil-secret", "evil-rel", "evil-sibling"):
            with self.assertRaises(pol.PolicyError, msg=name):
                pol.rewrite_create(self.bind(self.att + "/" + name), self.p)

    def test_a_symlinked_root_is_refused(self):
        link = os.path.join(self.root, "att-link")
        os.symlink(self.att, link)
        p = make_policy(host_ro_dirs=link, host_ro_files="")
        with self.assertRaises(pol.PolicyError):
            pol.rewrite_create(self.bind(link + "/s1"), p)

    def test_a_dangling_symlink_a_file_and_a_missing_name_are_refused(self):
        os.symlink("/nonexistent", os.path.join(self.att, "dangling"))
        open(os.path.join(self.att, "afile"), "w").write("x")
        for name in ("dangling", "afile", "missing"):
            with self.assertRaises(pol.PolicyError, msg=name):
                pol.rewrite_create(self.bind(self.att + "/" + name), self.p)

    def test_a_dotdot_through_a_symlink_never_reaches_the_filesystem_check(self):
        os.symlink(self.root, os.path.join(self.att, "up"))
        for source in (self.att + "/up/secret", self.att + "/up/../secret", self.att + "/s1/../up"):
            with self.assertRaises(pol.PolicyError, msg=source):
                pol.rewrite_create(self.bind(source), self.p)

    def test_the_shape_is_exactly_root_slash_session_id(self):
        for bad in (self.att, self.att + "/", self.att + "/s1/", self.att + "/s1/sub", self.att + "//s1", self.att + "/.s1", self.att + "/s 1"):
            with self.assertRaises(pol.PolicyError, msg=bad):
                pol.rewrite_create(self.bind(bad), self.p)

    def test_a_prefix_lookalike_is_not_inside_the_root(self):
        os.makedirs(self.att + "-evil/s1")
        with self.assertRaises(pol.PolicyError):
            pol.rewrite_create(self.bind(self.att + "-evil/s1"), self.p)

    def test_the_ca_file_is_an_exact_path_and_never_a_directory_root(self):
        out = json.loads(pol.rewrite_create(self.bind("/etc/ssl/corp-ca.pem", "/etc/host-ca.pem"), self.p))
        self.assertEqual(out["HostConfig"]["Binds"], ["/etc/ssl/corp-ca.pem:/etc/host-ca.pem:ro"])
        with self.assertRaises(pol.PolicyError):
            pol.rewrite_create(self.bind("/etc/ssl/corp-ca.pem/x", "/etc/host-ca.pem"), self.p)

    def test_a_ca_file_inside_a_writable_directory_root_is_a_configuration_error(self):
        with self.assertRaises(pol.ConfigError):
            make_policy(host_ro_dirs=self.att, host_ro_files=self.att + "/ca.pem")
        with self.assertRaises(pol.ConfigError):
            make_policy(host_ro_dirs=self.att + "/deeper", host_ro_files=self.att)


class PathCharacters(unittest.TestCase):
    """Defence in depth: the character whitelist, directly (the route patterns would refuse most of these anyway)."""

    def test_the_whitelist_refuses_what_a_path_never_needs(self):
        for ch in "%;\\\n\r\t\x00 :*?'\"<>|$`!&=,~^()[]{}@#+":
            with self.assertRaises(pol.PolicyError, msg=repr(ch)):
                pol.match_endpoint("GET", "/containers/abc" + ch + "def/json")
        self.assertEqual(pol.match_endpoint("GET", "/containers/abc.def_g-h/json").kind, "inspect")


class Configuration(unittest.TestCase):
    def test_defaults_parse(self):
        p = pol.Policy(dict(pol.DEFAULTS))
        self.assertEqual(p.memory, 4 * 1024 ** 3)
        self.assertEqual(p.pids, 512)
        self.assertEqual(p.nano_cpus, 2000000000)
        self.assertEqual(p.networks, frozenset(["none"]))
        self.assertFalse(p.readonly_rootfs)
        self.assertTrue(p.require_label)

    def test_default_bridge_in_the_allowlist_fails_loudly_and_says_what_to_do(self):
        # An upgraded deployment whose env still lists `default` must not start the proxy (#1374).
        values = dict(pol.DEFAULTS)
        values["networks"] = "default,none,cloud-agents-egress"
        with self.assertRaises(pol.ConfigError) as ctx:
            pol.Policy(values)
        self.assertIn("DOCKER_PROXY_ALLOWED_NETWORKS", str(ctx.exception))
        self.assertIn("CLOUD_AGENTS_FULL_NETWORK", str(ctx.exception))
        # It echoes the offending value and says where it usually comes from (#1414).
        self.assertIn("default,none,cloud-agents-egress", str(ctx.exception))
        self.assertIn(".env", str(ctx.exception))
        self.assertIn("RUNBOOK", str(ctx.exception))
        with self.assertRaises(pol.ConfigError):
            pol.load_policy("/nonexistent", {"DOCKER_PROXY_ALLOWED_NETWORKS": "default,none"})

    def test_strict_parsing_refuses_garbage(self):
        bad = [
            ("memory", "4gb"), ("memory", "-1"), ("memory", ""), ("memory", "0"), ("memory", "10k"), ("memory", "9999999g"), ("memory", "4 g"),
            ("cpus", "0"), ("cpus", "2.x"), ("cpus", "-1"), ("cpus", "100"), ("cpus", "1e3"), ("cpus", "2.0005"),
            ("pids", "8"), ("pids", "70000"), ("pids", "-5"), ("pids", "5.5"),
            ("images", ""), ("images", "Bad Image"), ("images", "x:"), ("images", "UPPER:tag"),
            ("networks", "host"), ("networks", "container"), ("networks", "bad net"), ("networks", "bridge"),
            ("networks", "default"), ("networks", "none,default"),
            ("host_ro_dirs", "relative/path"), ("host_ro_dirs", "/"), ("host_ro_dirs", "/a/../b"), ("host_ro_dirs", "/a//b"),
            ("host_ro_dirs", "/a b"), ("host_ro_dirs", "/a/"), ("host_ro_files", "relative"), ("log_max_size", "huge"),
            ("log_max_size", "0m"), ("log_max_file", "0"), ("log_max_file", "99"), ("max_containers", "0"), ("max_containers", "x"),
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
                json.dump({"memory": "2g", "pids": 300, "networks": ["none", "x-net"]}, fh)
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
