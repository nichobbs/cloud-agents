import os
import tempfile
import unittest

import collector

RUN = "r1.11111111-1111-1111-1111-111111111111.3.1900000000"


def line(host, run=RUN, result="TCP_TUNNEL"):
    return "ts=2026-12-26T10:00:00Z run=%s host=%s port=443 result=%s bytes=7\n" % (run, host, result)


class CollectorTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.log = os.path.join(self.dir.name, "access.log")
        self.state = os.path.join(self.dir.name, "state.json")
        self.sent = []
        self.fail = False

    def tearDown(self):
        self.dir.cleanup()

    def send(self, body):
        if self.fail:
            raise RuntimeError("down")
        self.sent.append(body)

    def make(self):
        return collector.Collector(self.log, self.state, self.send, clock=lambda: 1800000001)

    def write(self, text, path=None):
        with open(path or self.log, "a") as f:
            f.write(text)

    def drain(self, c):
        while c.step():
            pass

    def hosts(self):
        return [r["host"] for b in self.sent for r in b["lines"]]

    def test_revoked_credentials_are_written_and_confirmed_only_if_the_proxy_reads_them(self):
        revoked = os.path.join(self.dir.name, "revoked-dir")
        os.mkdir(revoked)

        def send(body):
            self.sent.append(body)
            return {"ok": True, "through": "2026-12-26T10:00:00.000000Z", "revoked": RUN + " junk"}

        self.write(line("a.com"))
        c = collector.Collector(self.log, self.state, send, clock=lambda: 1800000001, revoked_dir=revoked)
        c.step()
        with open(os.path.join(revoked, "revoked")) as f:
            self.assertEqual(f.read(), "# through 2026-12-26T10:00:00.000000Z\n" + RUN + "\n")
        c.step()
        self.assertEqual(self.sent[-1]["appliedThrough"], "", "no marker: the proxy may not read it")
        open(os.path.join(revoked, "proxy-enforces"), "w").close()
        c.step()
        self.assertEqual(self.sent[-1]["appliedThrough"], "2026-12-26T10:00:00.000000Z")

    def test_only_verified_runs_are_sent_and_partial_lines_wait(self):
        self.write(line("a.com") + line("b.com", run="-") + "ts=junk\n" + line("c.com")[:20])
        c = self.make()
        self.drain(c)
        self.assertEqual(self.hosts(), ["a.com"])
        self.write(line("c.com")[20:])
        self.drain(c)
        self.assertEqual(self.hosts(), ["a.com", "c.com"])

    def test_a_field_injected_later_in_a_line_does_not_override(self):
        self.write(line("a.com").replace("bytes=7", "bytes=7 run=r1.other.1.1900000000 host=evil.com"))
        self.drain(self.make())
        self.assertEqual(self.sent[0]["lines"][0]["run"], RUN)
        self.assertEqual(self.hosts(), ["a.com"])

    def test_the_decision_comes_from_the_result_code(self):
        self.write(line("a.com") + line("b.com", result="TCP_DENIED") + line("c.com", result="TCP_MISS"))
        self.drain(self.make())
        self.assertEqual([r["decision"] for r in self.sent[0]["lines"]], ["allow", "deny", "allow"])

    def test_retry_after_restart_resends_the_same_batch(self):
        self.write(line("a.com"))
        self.fail = True
        with self.assertRaises(RuntimeError):
            self.make().step()
        self.write(line("b.com"))
        self.fail = False
        c = self.make()
        self.drain(c)
        self.assertEqual([r["host"] for r in self.sent[0]["lines"]], ["a.com"])
        self.assertEqual(self.hosts(), ["a.com", "b.com"])
        self.assertNotEqual(self.sent[0]["batch"], self.sent[1]["batch"])

    def test_a_retried_batch_keeps_its_name(self):
        self.write(line("a.com"))
        names = []

        def failing(body):
            names.append(body["batch"])
            raise RuntimeError("down")

        for _ in range(2):
            with self.assertRaises(RuntimeError):
                collector.Collector(self.log, self.state, failing, clock=lambda: 1800000001).step()
        self.drain(self.make())
        self.assertEqual(names[0], names[1])
        self.assertEqual(self.sent[0]["batch"], names[0])

    def test_rotation_finishes_the_old_file_first(self):
        self.write(line("a.com"))
        c = self.make()
        self.drain(c)
        self.write(line("b.com"))
        os.rename(self.log, self.log + ".0")
        self.write(line("c.com"))
        self.drain(c)
        self.assertEqual(self.hosts(), ["a.com", "b.com", "c.com"])
        self.assertFalse(any(b["gap"] for b in self.sent))

    def test_lost_log_data_is_reported_as_a_gap(self):
        self.write(line("a.com"))
        c = self.make()
        self.drain(c)
        os.rename(self.log, os.path.join(self.dir.name, "gone"))
        self.write(line("b.com"))
        os.remove(os.path.join(self.dir.name, "gone"))
        self.drain(c)
        self.assertTrue(any(b["gap"] for b in self.sent))

    def test_a_reused_inode_is_not_mistaken_for_the_file_being_read(self):
        self.write(line("a.com"))
        c = self.make()
        self.drain(c)
        # Same inode, different file: rewritten in place.
        with open(self.log, "r+") as f:
            f.truncate(0)
            f.write(line("b.com") + line("c.com") + line("d.com"))
        self.drain(c)
        self.assertEqual(self.hosts(), ["a.com", "b.com", "c.com", "d.com"])
        self.assertTrue(any(b["gap"] for b in self.sent))

    def test_a_fresh_start_reads_the_rotated_files_oldest_first(self):
        self.write(line("a.com"), self.log + ".1")
        self.write(line("b.com"), self.log + ".0")
        self.write(line("c.com"))
        self.drain(self.make())
        self.assertEqual(self.hosts(), ["a.com", "b.com", "c.com"])

    def test_failed_permitted_requests_are_marked(self):
        self.write(line("a.com").replace("bytes=7", "bytes=7 status=503 sent=3"))
        self.drain(self.make())
        self.assertEqual((self.sent[0]["lines"][0]["failed"], self.sent[0]["lines"][0]["bytes"]), (True, 10))

    def test_heartbeat_carries_read_through_only_at_the_end(self):
        self.write("".join(line("h%d.com" % i) for i in range(3000)))
        c = self.make()
        self.assertTrue(c.step())
        self.assertEqual(self.sent[0]["readThrough"], "")
        self.drain(c)
        self.assertEqual(self.sent[-1]["readThrough"], "2027-01-15T08:00:00Z")
        self.assertEqual(len(self.hosts()), 3000)
        c.step()
        self.assertEqual(self.sent[-1]["lines"], [])


if __name__ == "__main__":
    unittest.main()
