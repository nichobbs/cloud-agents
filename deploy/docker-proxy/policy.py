"""Pure policy of the Docker mediating proxy (docs/runner-isolation.md).

Nothing here touches the network or the daemon: it turns a request line into an allowed
route (or a refusal), turns a container-create body into the body the proxy will actually
forward (or a refusal), and parses the operator's configuration strictly. Standard library only.
"""
import ipaddress
import json
import os
import posixpath
import re
import stat

MANAGED_LABEL = "cloud-agents.managed"

HARNESSES = ("claude", "codex", "opencode", "gemini", "antigravity")


class PolicyError(Exception):
    """A refusal. `status` is the HTTP status, `message` is safe to return to the client."""

    def __init__(self, status, message):
        super().__init__(message)
        self.status = status
        self.message = message


class ConfigError(Exception):
    """The operator's configuration does not parse: the proxy must not start."""


# ─── Configuration ───────────────────────────────────────────────────────────
DEFAULTS = {
    "memory": "4g",
    "cpus": "2",
    "pids": "512",
    "images": "claude-code:base,codex:base,opencode:base,gemini:base,antigravity:base",
    "networks": "none",
    "host_ro_dirs": "",
    "host_ro_files": "",
    "log_max_size": "100m",
    "log_max_file": "3",
    "max_containers": "100",
    "readonly_rootfs": "0",
    "cap_add": "CHOWN,DAC_OVERRIDE,FOWNER,SETUID,SETGID",
    "max_create_body_bytes": "4194304",
    "require_label": "1",
}

ENV_NAMES = {
    "memory": "DOCKER_PROXY_MEMORY",
    "cpus": "DOCKER_PROXY_CPUS",
    "pids": "DOCKER_PROXY_PIDS",
    "images": "DOCKER_PROXY_ALLOWED_IMAGES",
    "networks": "DOCKER_PROXY_ALLOWED_NETWORKS",
    "host_ro_dirs": "DOCKER_PROXY_ALLOWED_HOST_RO_DIRS",
    "host_ro_files": "DOCKER_PROXY_ALLOWED_HOST_RO_FILES",
    "log_max_size": "DOCKER_PROXY_LOG_MAX_SIZE",
    "log_max_file": "DOCKER_PROXY_LOG_MAX_FILE",
    "max_containers": "DOCKER_PROXY_MAX_CONTAINERS",
    "readonly_rootfs": "DOCKER_PROXY_READONLY_ROOTFS",
    "cap_add": "DOCKER_PROXY_CAP_ADD",
    "max_create_body_bytes": "DOCKER_PROXY_MAX_CREATE_BODY_BYTES",
    "require_label": "DOCKER_PROXY_REQUIRE_LABEL",
}

KNOWN_CAPS = frozenset(
    "CHOWN DAC_OVERRIDE DAC_READ_SEARCH FOWNER FSETID KILL SETGID SETUID SETPCAP NET_BIND_SERVICE NET_RAW "
    "SYS_CHROOT MKNOD AUDIT_WRITE SETFCAP".split()
)

# Capabilities that must never be granted, whatever the operator writes.
FORBIDDEN_CAPS = frozenset(
    "SYS_ADMIN SYS_PTRACE SYS_MODULE SYS_RAWIO SYS_BOOT SYS_TIME SYS_NICE SYS_RESOURCE NET_ADMIN NET_BROADCAST "
    "IPC_LOCK IPC_OWNER MAC_ADMIN MAC_OVERRIDE AUDIT_CONTROL AUDIT_READ LINUX_IMMUTABLE BLOCK_SUSPEND WAKE_ALARM "
    "SYSLOG PERFMON BPF CHECKPOINT_RESTORE LEASE".split()
)

_MEMORY_RE = re.compile(r"^([1-9][0-9]{0,9})([kmg]?)$")
_CPUS_RE = re.compile(r"^([0-9]{1,2})(\.[0-9]{1,3})?$")
_INT_RE = re.compile(r"^[0-9]{1,9}$")
_IMAGE_RE = re.compile(r"^[a-z0-9][a-z0-9._/-]{0,127}(:[A-Za-z0-9][A-Za-z0-9._-]{0,127})?$")
_NETWORK_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$")
_HOST_PATH_RE = re.compile(r"^[A-Za-z0-9_./+@=-]+$")


def parse_memory(text):
    m = _MEMORY_RE.fullmatch(text)
    if not m:
        raise ConfigError("memory must look like 512m or 4g, got %r" % text)
    unit = {"": 1, "k": 1024, "m": 1024 ** 2, "g": 1024 ** 3}[m.group(2)]
    value = int(m.group(1)) * unit
    if value < 64 * 1024 ** 2 or value > 1024 ** 4:
        raise ConfigError("memory must be between 64m and 1024g, got %r" % text)
    return value


def parse_cpus(text):
    m = _CPUS_RE.fullmatch(text)
    if not m:
        raise ConfigError("cpus must be a positive decimal such as 2 or 1.5, got %r" % text)
    value = float(text)
    if value <= 0 or value > 64:
        raise ConfigError("cpus must be above 0 and at most 64, got %r" % text)
    return int(round(value * 1e9))


def parse_pids(text):
    if not _INT_RE.fullmatch(text):
        raise ConfigError("pids must be an integer, got %r" % text)
    value = int(text)
    if value < 16 or value > 65536:
        raise ConfigError("pids must be between 16 and 65536, got %r" % text)
    return value


def parse_flag(text, name):
    if text == "1":
        return True
    if text == "0":
        return False
    raise ConfigError("%s must be exactly 0 or 1, got %r" % (name, text))


def parse_positive_int(text, name, low, high):
    if not _INT_RE.fullmatch(text):
        raise ConfigError("%s must be an integer, got %r" % (name, text))
    value = int(text)
    if value < low or value > high:
        raise ConfigError("%s must be between %d and %d, got %r" % (name, low, high, text))
    return value


def split_list(text):
    return [item.strip() for item in text.split(",") if item.strip()]


def parse_images(text):
    items = split_list(text)
    if not items:
        raise ConfigError("the image allowlist must not be empty")
    for item in items:
        if not _IMAGE_RE.fullmatch(item):
            raise ConfigError("not a valid image reference: %r" % item)
    return frozenset(items)


def parse_networks(text):
    items = split_list(text)
    allowed = set()
    for item in items:
        if item == "default":
            # The shared default bridge put runners next to every other container on it
            # (#1374). A deployment that still lists it must fail at start, loudly.
            raise ConfigError(
                "the shared 'default' bridge is no longer an allowed runner network: remove "
                "'default' from DOCKER_PROXY_ALLOWED_NETWORKS (got %r) and name the dedicated "
                "full-policy runner network instead (compose: CLOUD_AGENTS_FULL_NETWORK, default "
                "cloud-agents-runner-full). The value usually comes from a leftover .env or "
                "Coolify environment entry: delete the variable to use the compose default. "
                "See docs/runner-isolation.md and deploy/RUNBOOK.md (Upgrading to the Docker proxy, "
                "step 5)" % text
            )
        elif _NETWORK_RE.fullmatch(item):
            if item in ("host", "bridge", "container"):
                raise ConfigError("network %r cannot be allowed" % item)
            allowed.add(item)
        else:
            raise ConfigError("not a valid network name: %r" % item)
    return frozenset(allowed)


_LOG_SIZE_RE = re.compile(r"^[1-9][0-9]{0,3}[kmg]$")


def parse_log_size(text):
    if not _LOG_SIZE_RE.fullmatch(text):
        raise ConfigError("log_max_size must look like 50m or 1g, got %r" % text)
    return text


def parse_host_paths(text):
    paths = []
    for item in split_list(text):
        if not item.startswith("/") or not _HOST_PATH_RE.fullmatch(item):
            raise ConfigError("a host path must be absolute with plain characters, got %r" % item)
        if posixpath.normpath(item) != item or item == "/" or ".." in item.split("/"):
            raise ConfigError("a host path must be normalised and not the root, got %r" % item)
        paths.append(item)
    return tuple(paths)


def parse_caps(text):
    caps = []
    for item in split_list(text):
        name = item.upper()
        if name in FORBIDDEN_CAPS:
            raise ConfigError("capability %s can never be granted" % name)
        if name not in KNOWN_CAPS:
            raise ConfigError("unknown or unsupported capability %r" % item)
        caps.append(name)
    return tuple(sorted(set(caps)))


class Policy:
    """The parsed configuration. Immutable by convention."""

    def __init__(self, values):
        self.memory = parse_memory(values["memory"])
        self.nano_cpus = parse_cpus(values["cpus"])
        self.pids = parse_pids(values["pids"])
        self.images = parse_images(values["images"])
        self.networks = parse_networks(values["networks"])
        self.host_ro_dirs = parse_host_paths(values["host_ro_dirs"])
        self.host_ro_files = parse_host_paths(values["host_ro_files"])
        for f in self.host_ro_files:
            for d in self.host_ro_dirs:
                if f == d or f.startswith(d + "/") or d.startswith(f + "/"):
                    raise ConfigError("the file %r must not be inside, or contain, the directory %r: files cannot be checked for symlinks" % (f, d))
        self.log_max_size = parse_log_size(values["log_max_size"])
        self.log_max_file = str(parse_positive_int(values["log_max_file"], "log_max_file", 1, 20))
        self.max_containers = parse_positive_int(values["max_containers"], "max_containers", 1, 10000)
        self.readonly_rootfs = parse_flag(values["readonly_rootfs"], "readonly_rootfs")
        self.cap_add = parse_caps(values["cap_add"])
        self.max_create_body_bytes = parse_positive_int(
            values["max_create_body_bytes"], "max_create_body_bytes", 1024, 64 * 1024 * 1024
        )
        self.require_label = parse_flag(values["require_label"], "require_label")


def load_policy(policy_path, environ=None):
    """Defaults, then the JSON policy file (if any), then the environment; all strict.
    An unknown key in the file or a non-string value is a configuration error."""
    env = os.environ if environ is None else environ
    values = dict(DEFAULTS)
    if policy_path and os.path.exists(policy_path):
        try:
            with open(policy_path, "r", encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError) as exc:
            raise ConfigError("cannot read the policy file %s: %s" % (policy_path, exc))
        if not isinstance(data, dict):
            raise ConfigError("the policy file must be a JSON object")
        for key, value in data.items():
            if key not in DEFAULTS:
                raise ConfigError("unknown policy key %r" % key)
            if isinstance(value, bool) or not isinstance(value, (str, int, float, list)):
                raise ConfigError("policy value for %r must be a string, a number or a list" % key)
            if isinstance(value, list):
                if not all(isinstance(v, str) for v in value):
                    raise ConfigError("policy list %r must hold strings" % key)
                value = ",".join(value)
            values[key] = str(value)
    for key, name in ENV_NAMES.items():
        if name in env and env[name] != "":
            values[key] = env[name]
    return Policy(values)


# ─── Endpoints ───────────────────────────────────────────────────────────────
_PATH_CHARS = re.compile(r"^[A-Za-z0-9/_.-]+$")
_VERSION_RE = re.compile(r"^/v1\.[0-9]{1,2}(?=/)")
_ID = r"([A-Za-z0-9][A-Za-z0-9_.-]{0,127})"
_VOLUME_WORKSPACE_RE = re.compile(r"^session-[A-Za-z0-9][A-Za-z0-9_.-]{0,190}-workspace$")
_VALUE_RE = re.compile(r"^[A-Za-z0-9_.:-]{1,64}$")

_ROUTES = [
    ("GET", re.compile(r"^/_ping$"), "ping", ()),
    ("HEAD", re.compile(r"^/_ping$"), "ping", ()),
    ("POST", re.compile(r"^/containers/create$"), "create", ()),
    ("POST", re.compile(r"^/containers/" + _ID + r"/start$"), "start", ()),
    ("POST", re.compile(r"^/containers/" + _ID + r"/stop$"), "stop", ("t",)),
    ("POST", re.compile(r"^/containers/" + _ID + r"/wait$"), "wait", ("condition",)),
    ("DELETE", re.compile(r"^/containers/" + _ID + r"$"), "delete", ("force", "v")),
    ("GET", re.compile(r"^/containers/" + _ID + r"/logs$"), "logs", ("stdout", "stderr", "follow", "since", "until", "timestamps", "tail")),
    ("GET", re.compile(r"^/containers/" + _ID + r"/json$"), "inspect", ("size",)),
    ("DELETE", re.compile(r"^/volumes/([A-Za-z0-9][A-Za-z0-9_.-]{0,254})$"), "volume_rm", ()),
]

_BOOL_PARAMS = {"stdout", "stderr", "follow", "timestamps", "force", "v", "size"}
_WAIT_CONDITIONS = {"not-running", "next-exit", "removed"}


class Route:
    def __init__(self, kind, target, query):
        self.kind = kind
        self.target = target  # container id/name or volume name, "" when none
        self.query = query  # an ordered list of (key, value)

    def upstream_path(self):
        """The path to send the daemon, rebuilt from the validated parts (never the raw target)."""
        if self.kind == "ping":
            return "/_ping"
        if self.kind == "create":
            return "/containers/create"
        if self.kind == "volume_rm":
            return "/volumes/" + self.target
        suffix = {"start": "/start", "stop": "/stop", "wait": "/wait", "logs": "/logs", "inspect": "/json", "delete": ""}[self.kind]
        path = "/containers/" + self.target + suffix
        if self.query:
            path += "?" + "&".join("%s=%s" % kv for kv in self.query)
        return path


def _refuse(status, message):
    raise PolicyError(status, message)


def parse_query(raw_query, allowed, kind):
    if raw_query == "":
        return []
    out = []
    seen = set()
    for pair in raw_query.split("&"):
        if "=" not in pair:
            _refuse(403, "malformed query")
        key, value = pair.split("=", 1)
        if key not in allowed:
            _refuse(403, "the query parameter %r is not allowed here" % key)
        if key in seen:
            _refuse(403, "the query parameter %r is repeated" % key)
        seen.add(key)
        if not _VALUE_RE.fullmatch(value):
            _refuse(403, "the value of %r is not allowed" % key)
        if key in _BOOL_PARAMS and value not in ("true", "false", "1", "0"):
            _refuse(403, "%r must be true or false" % key)
        if key == "t":
            if not value.isdigit() or int(value) > 3600:
                _refuse(403, "t must be an integer from 0 to 3600")
        if key == "condition" and value not in _WAIT_CONDITIONS:
            _refuse(403, "that wait condition is not allowed")
        if key in ("since", "until") and not value.replace(".", "", 1).isdigit():
            _refuse(403, "%r must be a number" % key)
        if key == "tail" and not (value == "all" or value.isdigit()):
            _refuse(403, "tail must be a number or all")
        if kind == "delete" and key == "v" and value in ("true", "1"):
            _refuse(403, "removing anonymous volumes is not allowed")
        out.append((key, value))
    return out


def match_endpoint(method, raw_target):
    """The allowed route for a request line, or PolicyError. Default deny."""
    if len(raw_target) > 512:
        _refuse(403, "the request target is too long")
    path, _, raw_query = raw_target.partition("?")
    if not _PATH_CHARS.fullmatch(path):
        _refuse(403, "the request path contains characters that are not allowed")
    if "//" in path or ".." in path:
        _refuse(403, "the request path is not normalised")
    path = _VERSION_RE.sub("", path, count=1)
    for route_method, pattern, kind, allowed in _ROUTES:
        m = pattern.fullmatch(path)
        if not m:
            continue
        if route_method != method:
            continue
        target = m.group(1) if m.groups() else ""
        if kind == "volume_rm" and not _VOLUME_WORKSPACE_RE.fullmatch(target):
            _refuse(403, "only runner workspace volumes may be removed")
        if kind == "create" and raw_query:
            _refuse(403, "container create takes no query")
        return Route(kind, target, parse_query(raw_query, allowed, kind))
    _refuse(403, "this endpoint is not allowed by the proxy")


# ─── Container create ────────────────────────────────────────────────────────
_ALLOWED_TOP = {"Image", "Env", "HostConfig"}
_CLIENT_HOST_KEYS = {"Binds", "NetworkMode", "Dns"}
_POLICY_OWNED = {
    "Privileged", "CapDrop", "CapAdd", "SecurityOpt", "Memory", "MemorySwap", "PidsLimit", "NanoCpus",
    "ReadonlyRootfs", "PidMode", "IpcMode", "UTSMode", "UsernsMode", "CgroupnsMode",
}
_NAMESPACE_KEYS = ("PidMode", "IpcMode", "UTSMode", "UsernsMode", "CgroupnsMode")

_HOME_RE = re.compile(
    r"^(?:user-[A-Za-z0-9][A-Za-z0-9_.-]{0,150}-(%s)-home|(%s)-home-default)$" % ("|".join(HARNESSES), "|".join(HARNESSES))
)
_WORKSPACE_TARGETS = ("/workspace", "/workspace/observed")
_HOST_TARGETS = ("/workspace/.attachments", "/etc/host-ca.pem")


def _no_duplicates(pairs):
    out = {}
    for key, value in pairs:
        if key in out:
            raise PolicyError(400, "duplicate key %r in the request body" % key)
        out[key] = value
    return out


def _check_text(value, what):
    if not isinstance(value, str) or "\x00" in value:
        _refuse(400, "%s must be a string without NUL" % what)


_SESSION_DIR_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,127}")


def check_real_directory(root, name):
    """The root and root/name must be real directories as this process sees them: no symlink in
    either component, and not a file. (A residual window remains between this check and the
    daemon resolving the path: docs/runner-isolation.md.)"""
    for path in (root, root + "/" + name):
        try:
            st = os.lstat(path)
        except OSError:
            _refuse(403, "that host directory does not exist for the proxy")
        if stat.S_ISLNK(st.st_mode):
            _refuse(403, "a symbolic link is not allowed in a host bind path")
        if not stat.S_ISDIR(st.st_mode):
            _refuse(403, "a host bind source must be a directory")


def validate_bind(bind, policy):
    _check_text(bind, "a bind")
    parts = bind.split(":")
    if len(parts) not in (2, 3):
        _refuse(403, "a bind must be source:target[:ro|rw]")
    source, target = parts[0], parts[1]
    mode = parts[2] if len(parts) == 3 else "rw"
    if mode not in ("ro", "rw"):
        _refuse(403, "a bind option other than ro or rw is not allowed")
    if source.startswith("/"):
        if mode != "ro":
            _refuse(403, "a host path may only be bound read-only")
        if (
            not _HOST_PATH_RE.fullmatch(source)
            or posixpath.normpath(source) != source
            or ".." in source.split("/")
        ):
            _refuse(403, "that host path is not allowed")
        if target not in _HOST_TARGETS:
            _refuse(403, "a host path may only be bound to %s" % " or ".join(_HOST_TARGETS))
        if source in policy.host_ro_files:
            if target != "/etc/host-ca.pem":
                _refuse(403, "that file may only be bound to /etc/host-ca.pem")
            return
        # A directory the API itself writes (chat attachments): exactly <root>/<session id>, and
        # the path must be real, as the proxy sees it, all the way down.
        if target != "/workspace/.attachments":
            _refuse(403, "that host path may only be bound to /workspace/.attachments")
        for root in policy.host_ro_dirs:
            if source.startswith(root + "/"):
                name = source[len(root) + 1:]
                if not _SESSION_DIR_RE.fullmatch(name):
                    _refuse(403, "a host directory must be <allowed root>/<session id>")
                check_real_directory(root, name)
                return
        _refuse(403, "that host path is not on the allowlist")
    if _VOLUME_WORKSPACE_RE.fullmatch(source):
        if target not in _WORKSPACE_TARGETS:
            _refuse(403, "a workspace volume may only be bound to /workspace or /workspace/observed")
        if target == "/workspace/observed" and mode != "ro":
            _refuse(403, "the observed workspace must be read-only")
        return
    m = _HOME_RE.fullmatch(source)
    if m:
        harness = m.group(1) or m.group(2)
        if target != "/home/%s-user" % harness:
            _refuse(403, "a home volume may only be bound to its own harness's home")
        return
    _refuse(403, "that volume is not one a runner may mount")


def _network_mode(raw, policy):
    _check_text(raw, "NetworkMode")
    # No special case for "" or "default": the shared default bridge is not a runner network
    # (#1374), so both are refused unless an operator named a network of that exact name.
    if raw and raw in policy.networks:
        return raw
    _refuse(403, "that network mode is not allowed")


def rewrite_create(body, policy):
    """The body to forward for a client's create body, or PolicyError. The result is the
    proxy's own serialisation: the daemon never sees the client's bytes."""
    if len(body) > policy.max_create_body_bytes:
        _refuse(413, "the create body is too large")
    try:
        doc = json.loads(body.decode("utf-8"), object_pairs_hook=_no_duplicates)
    except PolicyError:
        raise
    except (ValueError, UnicodeDecodeError, RecursionError):
        _refuse(400, "the create body is not valid JSON")
    if not isinstance(doc, dict):
        _refuse(400, "the create body must be a JSON object")
    for key in doc:
        if key not in _ALLOWED_TOP:
            _refuse(403, "the field %r is not allowed in a create request" % key)
    image = doc.get("Image")
    _check_text(image, "Image")
    if image not in policy.images:
        _refuse(403, "that image is not on the runner image allowlist")
    env = doc.get("Env", [])
    if not isinstance(env, list) or len(env) > 4000:
        _refuse(400, "Env must be a list of NAME=value strings")
    for entry in env:
        _check_text(entry, "an Env entry")
        if "=" not in entry or entry.startswith("="):
            _refuse(400, "an Env entry must be NAME=value")
    host = doc.get("HostConfig", {})
    if not isinstance(host, dict):
        _refuse(400, "HostConfig must be an object")
    for key in host:
        if key not in _CLIENT_HOST_KEYS and key not in _POLICY_OWNED:
            _refuse(403, "the HostConfig field %r is not allowed" % key)
    # Policy-owned fields: refuse a request that asks for MORE; overwrite the rest.
    if host.get("Privileged") not in (None, False):
        _refuse(403, "a privileged container is not allowed")
    for key in _NAMESPACE_KEYS:
        if host.get(key) not in (None, "", "private"):
            _refuse(403, "%s must be the daemon's private default" % key)
    cap_add = host.get("CapAdd")
    if cap_add not in (None, []):
        if not isinstance(cap_add, list) or not all(isinstance(c, str) for c in cap_add):
            _refuse(400, "CapAdd must be a list of strings")
        extra = [c for c in cap_add if c.upper().replace("CAP_", "", 1) not in policy.cap_add]
        if extra:
            _refuse(403, "the capability %s is not allowed" % extra[0])
    sec = host.get("SecurityOpt")
    if sec not in (None, []):
        if not isinstance(sec, list) or not all(isinstance(s, str) for s in sec):
            _refuse(400, "SecurityOpt must be a list of strings")
        if any(not s.startswith("no-new-privileges") for s in sec):
            _refuse(403, "a security option other than no-new-privileges is not allowed")
    binds = host.get("Binds", [])
    if not isinstance(binds, list) or len(binds) > 16:
        _refuse(400, "Binds must be a short list of strings")
    for bind in binds:
        validate_bind(bind, policy)
    network = _network_mode(host.get("NetworkMode", ""), policy)
    dns = host.get("Dns", [])
    if not isinstance(dns, list) or len(dns) > 8:
        _refuse(400, "Dns must be a short list of IP addresses")
    for entry in dns:
        _check_text(entry, "a Dns entry")
        try:
            ipaddress.ip_address(entry)
        except ValueError:
            _refuse(400, "a Dns entry is not an IP address")
    out_host = {
        "Binds": list(binds),
        "NetworkMode": network,
        "Privileged": False,
        "CapDrop": ["ALL"],
        "CapAdd": list(policy.cap_add),
        "SecurityOpt": ["no-new-privileges:true"],
        "Memory": policy.memory,
        "MemorySwap": policy.memory,
        "PidsLimit": policy.pids,
        "NanoCpus": policy.nano_cpus,
        "ReadonlyRootfs": policy.readonly_rootfs,
        "IpcMode": "private",
        "LogConfig": {"Type": "json-file", "Config": {"max-size": policy.log_max_size, "max-file": policy.log_max_file}},
    }
    if dns:
        out_host["Dns"] = list(dns)
    if policy.readonly_rootfs:
        out_host["Tmpfs"] = {
            "/tmp": "rw,nosuid,size=256m",
            "/run": "rw,nosuid,size=16m",
            # The Claude runner's root prelude writes the managed MCP policy here (docker/repo-mcp-trust.sh).
            "/etc/claude-code": "rw,nosuid,size=1m",
        }
    out = {"Image": image, "Env": list(env), "Labels": {MANAGED_LABEL: "1"}, "HostConfig": out_host}
    return json.dumps(out, separators=(",", ":")).encode("utf-8")
