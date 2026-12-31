#!/usr/bin/env python3
"""Ships the egress proxy's access log to the API (docs/egress-policy.md "Collection").

Reads the log file squid writes into a shared volume and POSTs the lines of verified runs
to the API's collector endpoint. Standard library only.

Delivery is at least once with stable batch names: the byte range of a batch is written to
the state file BEFORE it is sent, and a retry sends the same range under the same name,
which the API applies once. `readThrough` tells the API how far the log has been read, so
it knows when a finished run's lines are all in. If log data is lost (rotated away before
it was read) the next post says `gap`, and runs in that window are reported incomplete.
"""

import datetime
import hashlib
import json
import os
import re
import sys
import time
import urllib.request
import uuid

MAX_BATCH_BYTES = 128 * 1024
MAX_LINE_BYTES = 8 * 1024

FIELD = re.compile(r"(\w+)=(\S*)")
RUN = re.compile(r"r1\.[A-Za-z0-9_-]{1,64}\.(?:-1|[0-9]{1,9})\.[0-9]{10,12}\Z")
THROUGH = re.compile(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{6}Z\Z")
TS = re.compile(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\Z")


def parse_line(line):
    """One log line as the API's record, or None for a line that names no verified run."""
    fields = {}
    # First occurrence wins: the fixed fields precede anything a client chose.
    for key, value in FIELD.findall(line):
        fields.setdefault(key, value)
    run = fields.get("run", "")
    result = fields.get("result", "")
    decision = "deny" if result.startswith("TCP_DENIED") else "allow"
    ts = fields.get("ts", "")
    if not RUN.match(run) or not result or not TS.match(ts):
        return None
    try:
        port = int(fields.get("port", "0"))
        # Both directions: what was sent to the client and what it sent.
        size = int(fields.get("bytes", "0")) + int(fields.get("sent", "0"))
        status = int(fields.get("status", "0"))
    except ValueError:
        port, size, status = 0, 0, 0
    return {
        "run": run,
        "decision": decision,
        "host": fields.get("host", "")[:300],
        # A permitted request that never got through (no such name, refused): counted apart,
        # so made-up names cannot push real destinations out of the record.
        "failed": decision == "allow" and status >= 500,
        "port": port if 0 <= port <= 65535 else 0,
        "bytes": max(0, min(size, 10**15)),
        "ts": ts,
    }


def now_iso(clock=time.time):
    return datetime.datetime.fromtimestamp(clock(), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class Collector:
    def __init__(self, log_path, state_path, send, clock=time.time, revoked_dir=None):
        self.revoked_dir = revoked_dir
        self.log_path = log_path
        self.state_path = state_path
        self.send = send
        self.clock = clock
        self.state = {"inode": None, "offset": 0, "pending": None, "name": "", "head": None, "gap": False}
        try:
            with open(state_path, encoding="utf-8") as f:
                self.state.update(json.load(f))
        except FileNotFoundError:
            pass

    def _save(self):
        tmp = self.state_path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(self.state, f)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, self.state_path)

    def _applied(self):
        """The `through` of the list the proxy is enforcing, "" if it enforces none."""
        if not self.revoked_dir or not os.path.exists(os.path.join(self.revoked_dir, "proxy-enforces")):
            return ""
        try:
            with open(os.path.join(self.revoked_dir, "revoked"), encoding="ascii") as f:
                first = f.readline().split()
        except FileNotFoundError:
            return ""
        return first[2] if len(first) == 3 and first[:2] == ["#", "through"] else ""

    def _revoke(self, reply):
        """Write the API's list for the proxy's helper."""
        refs = (reply or {}).get("revoked")
        through = (reply or {}).get("through")
        if not self.revoked_dir or not os.path.isdir(self.revoked_dir):
            return
        if not isinstance(refs, str) or not isinstance(through, str) or not THROUGH.match(through):
            return
        path = os.path.join(self.revoked_dir, "revoked")
        with open(path + ".tmp", "w", encoding="ascii") as f:
            f.write("# through %s\n" % through)
            f.write("".join(r + "\n" for r in refs.split() if RUN.match(r)))
            f.flush()
            os.fsync(f.fileno())
            os.fchmod(f.fileno(), 0o644)
        os.replace(path + ".tmp", path)

    def _paths(self):
        """Every log file there can be, newest first."""
        return [self.log_path] + ["%s.%d" % (self.log_path, i) for i in range(10)]

    @staticmethod
    def _head(path):
        """A fingerprint of the file's first line: inodes are reused, first lines are not."""
        try:
            with open(path, "rb") as f:
                line = f.readline(MAX_LINE_BYTES)
        except FileNotFoundError:
            return None
        return hashlib.sha256(line).hexdigest() if line.endswith(b"\n") else None

    def _find(self):
        """Where the file being read is now, by inode AND first line."""
        for path in self._paths():
            try:
                if os.stat(path).st_ino != self.state["inode"]:
                    continue
            except FileNotFoundError:
                continue
            if self.state.get("head") in (None, self._head(path)):
                return path
        return None

    def _oldest(self):
        for path in reversed(self._paths()):
            if os.path.exists(path):
                return path
        return None

    def _newer_than(self, path):
        """The file written after `path` (squid renames access.log -> .0 -> .1 ...)."""
        if path == self.log_path:
            return None
        n = int(path.rsplit(".", 1)[1])
        return self.log_path if n == 0 else "%s.%d" % (self.log_path, n - 1)

    def _start(self, path):
        self.state.update(inode=os.stat(path).st_ino, offset=0, pending=None, name="", head=self._head(path))
        self._save()

    def step(self):
        """Send at most one batch. Returns True when there may be more to read now."""
        st = self.state
        path = None if st["inode"] is None else self._find()
        if path is None:
            # Nothing yet, or what was being read is gone: take everything that is left, oldest
            # first. A full rotation slot means older data may already have been dropped.
            path = self._oldest()
            if path is None:
                return False
            if st["inode"] is not None or os.path.exists(self.log_path + ".4"):
                st["gap"] = True
            try:
                self._start(path)
            except FileNotFoundError:
                return False
        elif st.get("head") is None:
            st["head"] = self._head(path)
        read_at = now_iso(lambda: self.clock() - 1)
        with open(path, "rb") as f:
            size = os.fstat(f.fileno()).st_size
            if size < st["offset"]:
                st["offset"], st["pending"], st["gap"] = 0, None, True
            f.seek(st["offset"])
            if st["pending"] is not None:
                data = f.read(st["pending"] - st["offset"])
                # Is there anything complete beyond this batch?
                exhausted = b"\n" not in f.read(MAX_BATCH_BYTES)
            else:
                data = f.read(MAX_BATCH_BYTES)
                exhausted = len(data) < MAX_BATCH_BYTES
                cut = data.rfind(b"\n") + 1
                if cut == 0 and len(data) >= MAX_LINE_BYTES:
                    cut = len(data)  # an impossible line: skip it rather than stall
                    st["gap"] = True
                data = data[:cut]
        end = st["offset"] + len(data)
        newer = self._newer_than(path)
        if not data and newer is not None and exhausted:
            # The rotated file is finished (a trailing half line can never complete).
            if end < size:
                st["gap"] = True
            try:
                self._start(newer)
            except FileNotFoundError:
                return False
            return True
        if data and (st["pending"] is None or not st.get("name")):
            # The name is remembered with the range: a retry is the same batch to the API,
            # and a later file that reuses an inode never is.
            st["pending"], st["name"] = end, str(uuid.uuid4())
            self._save()
        lines = [r for r in (parse_line(x.decode("latin-1")) for x in data.split(b"\n") if x) if r]
        body = {
            "batch": st["name"] if data else str(uuid.uuid4()),
            # Only a read that reached the end of the live log says how current we are.
            "readThrough": read_at if exhausted and newer is None else "",
            "gap": bool(st["gap"]),
            "lines": lines,
            "appliedThrough": self._applied(),
        }
        self._revoke(self.send(body))  # raises on failure: the same batch is retried
        st["offset"], st["pending"], st["name"], st["gap"] = end, None, "", False
        self._save()
        return not exhausted or newer is not None


def http_sender(url, token):
    def send(body):
        request = urllib.request.Request(
            url,
            data=json.dumps(body).encode("utf-8"),
            headers={"Content-Type": "application/json", "Authorization": "Bearer " + token},
            method="POST",
        )
        # No redirects and no proxy: the token goes to the configured API only.
        class NoRedirect(urllib.request.HTTPRedirectHandler):
            def redirect_request(self, *args, **kwargs):
                return None

        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect)
        with opener.open(request, timeout=20) as response:
            if response.status != 200:
                raise RuntimeError("API answered %d" % response.status)
            return json.load(response)

    return send


def main():
    token = os.environ.get("CLOUD_AGENTS_EGRESS_COLLECTOR_TOKEN", "")
    if len(token) < 32:
        print("egress-collector: CLOUD_AGENTS_EGRESS_COLLECTOR_TOKEN is unset or under 32 characters; idle", flush=True)
        while True:
            time.sleep(3600)
    collector = Collector(
        os.environ.get("EGRESS_LOG", "/var/log/egress/access.log"),
        os.environ.get("EGRESS_STATE", "/var/lib/egress-collector/state.json"),
        http_sender(os.environ.get("EGRESS_API_URL", "http://api:8080/api/maintenance/egress-lines"), token),
        revoked_dir=os.environ.get("EGRESS_REVOKED_DIR", "/var/lib/egress-revoked"),
    )
    interval = float(os.environ.get("EGRESS_POLL_SECONDS", "5"))
    delay = interval
    while True:
        try:
            while collector.step():
                pass
            delay = interval
        except Exception as e:  # keep running; the batch is retried
            print("egress-collector: %s: %s" % (type(e).__name__, e), file=sys.stderr, flush=True)
            delay = min(delay * 2, 60)
        time.sleep(delay)


if __name__ == "__main__":
    main()
