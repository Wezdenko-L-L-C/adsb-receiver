# SPDX-License-Identifier: Apache-2.0
#
# bin/adsb-writer --stream uat-air|uat-ground (PLAN, "978 UAT", "The archive"). Every line here is
# made up. The BEAST stream's own tests are test_adsb_writer.py. The pcap is read by hand, not by
# tools/adsb-extract, so these tests do not wait on its linktype 148.

import contextlib
import io
import json
import os
import pathlib
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
import types
import unittest

from _load import FakeClock, utc_ns, writer as W

ROOT = pathlib.Path(__file__).resolve().parent.parent
AIR = b"-00112233445566778899aabbccddeeff0011;rs=1;rssi=-20.5;t=1.000;"
GROUND = b"+0011223344;rs=0;rssi=-9.1;t=1.100;"
BANG = b"!fecfix=1;program=dump978-fa;version=v11.1;"
MAX = W.UAT_LINE_MAX


def read_pcap(path):
    """(linktype, [(ts_ns, payload)])."""
    with open(path, "rb") as fh:
        data = fh.read()
    magic, _, _, _, _, _, linktype = struct.unpack("<IHHiIII", data[:24])
    assert magic == W.PCAP_MAGIC_NS
    out = []
    i = 24
    while i < len(data):
        sec, nsec, n, _ = struct.unpack("<IIII", data[i:i + 16])
        out.append((sec * 1_000_000_000 + nsec, data[i + 16:i + 16 + n]))
        i += 16 + n
    return linktype, out


class UatParserTest(unittest.TestCase):
    def test_each_stream_keeps_its_kind_and_the_bang_line(self):
        data = b"\n".join([BANG, AIR, GROUND, AIR]) + b"\n"
        self.assertEqual(W.UatParser(b"-").feed(data), [("frame", BANG), ("frame", AIR), ("frame", AIR)])
        self.assertEqual(W.UatParser(b"+").feed(data), [("frame", BANG), ("frame", GROUND)])

    def test_a_line_split_at_every_boundary(self):
        data = AIR + b"\n" + GROUND + b"\n"
        for cut in range(len(data) + 1):
            p = W.UatParser(b"-")
            self.assertEqual(p.feed(data[:cut]) + p.feed(data[cut:]), [("frame", AIR)], cut)
            self.assertEqual(p.flush(), (0, []))

    def test_only_the_newline_is_removed(self):
        self.assertEqual(W.UatParser(b"-").feed(b"-ab \r\n"), [("frame", b"-ab \r")])

    def test_bad_lines_are_resyncs(self):
        for bad, reason in ((b"", "empty"), (b"-\xff", "non-ascii"), (b"x1", "type=0x78"),
                            (b"-" + b"a" * MAX, "too-long")):
            p = W.UatParser(b"-")
            self.assertEqual(p.feed(bad + b"\n"), [])
            self.assertEqual(p.feed(AIR + b"\n"), [("resync", len(bad) + 1, reason), ("frame", AIR)])

    def test_a_line_of_exactly_the_limit_is_kept(self):
        line = b"-" + b"a" * (MAX - 1)
        self.assertEqual(W.UatParser(b"-").feed(line + b"\n"), [("frame", line)])

    def test_a_run_of_bad_lines_is_one_event(self):
        p = W.UatParser(b"-")
        self.assertEqual(p.feed(b"x\n" * 10_000), [])
        self.assertEqual(p.feed(GROUND + b"\n"), [("resync", 20_000, "type=0x78")])

    def test_an_endless_line_holds_no_memory_and_makes_one_event(self):
        p = W.UatParser(b"-")
        n = 0
        for _ in range(200):
            self.assertEqual(p.feed(b"-" * 65536), [])
            self.assertLessEqual(len(p.buf), MAX)
            n += 65536
        self.assertEqual(p.flush(), (0, [("resync", n, "too-long")]))
        self.assertEqual(p.feed(AIR + b"\n"), [("frame", AIR)])  # the next connection starts clean

    def test_a_long_line_in_small_pieces_is_bounded(self):
        p = W.UatParser(b"-")
        for _ in range(3 * MAX):
            p.feed(b"-")
            self.assertLessEqual(len(p.buf), MAX)
        self.assertEqual(p.feed(b"\n" + AIR + b"\n"), [("resync", 3 * MAX + 1, "too-long"), ("frame", AIR)])


class UatWriterTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.archive = os.path.join(self.tmp.name, "uat")
        os.mkdir(self.archive)
        self.status = os.path.join(self.tmp.name, "writer.json")
        self.clock = FakeClock(utc_ns(2026, 10, 4, 12, 3, 17))
        real = W.log
        W.log = lambda _msg: None
        self.addCleanup(setattr, W, "log", real)

    def make(self, stream="uat-air", min_free=0, statvfs=None):
        return W.Writer(self.archive, min_free, status_path=self.status, clock_ns=self.clock,
                        statvfs=statvfs or (lambda _p: types.SimpleNamespace(f_bavail=1, f_frsize=4096)),
                        source="test", stream=W.STREAMS[stream])

    def files(self):
        return sorted(str(p.relative_to(self.archive)) for p in pathlib.Path(self.archive).rglob("*")
                      if p.is_file())

    def read_status(self):
        with open(self.status) as fh:
            return json.load(fh)

    def test_names_and_linktype(self):
        for stream in ("uat-air", "uat-ground"):
            w = self.make(stream)
            w.begin("start test")
            self.assertTrue(w.part.endswith(f"/2026-10-04/20261004T120317Z.{stream}.pcap.part"))
            w.finish("SIGTERM")
            path = os.path.join(self.archive, "2026-10-04", f"20261004T120317Z.{stream}.pcap")
            self.assertEqual(read_pcap(path)[0], 148)

    def test_a_taken_name_gets_a_number(self):
        for _ in range(2):
            w = self.make()
            w.begin("start test")
            w.finish("SIGTERM")
        self.assertEqual(self.files(), ["2026-10-04/20261004T120317Z.1.uat-air.pcap",
                                        "2026-10-04/20261004T120317Z.uat-air.pcap"])

    def test_the_total_survives_rotation_and_leaves_out_the_bang_line(self):
        w = self.make()
        w.begin("start test")
        for line in (BANG, AIR, AIR):
            w.frame(self.clock.ns, line)
        self.clock.ns = utc_ns(2026, 10, 4, 12, 10, 0)
        self.assertTrue(w.due(self.clock.ns))
        w.rotate()
        self.assertEqual((w.status["frames_in_file"], w.status["message_lines_total"]), (0, 2))
        w.frame(self.clock.ns, AIR)
        w.write_status()
        s = self.read_status()
        self.assertEqual((s["stream"], s["frames_in_file"], s["message_lines_total"]), ("uat-air", 1, 3))
        self.assertIn("started_at", s)
        self.assertEqual(s["pid"], os.getpid())
        w.finish("SIGTERM")

    def test_the_beast_status_has_no_new_key(self):
        w = self.make("beast")
        self.assertNotIn("stream", w.status)
        self.assertNotIn("message_lines_total", w.status)

    def test_expiry_deletes_only_this_streams_closed_files(self):
        day = os.path.join(self.archive, "2026-10-03")
        os.mkdir(day)
        mine = ["20261003T000000Z.uat-air.pcap", "20261003T001000Z.1.uat-air.pcap",
                "20261003T002000Z.uat-air.pcap.torn", "20261003T003000Z.uat-air.pcap.1.torn"]
        others = ["20261003T000000Z.beast.pcap", "20261003T000000Z.uat-ground.pcap",
                  "20261003T004000Z.uat-air.pcap.part"]
        for name in mine + others:
            with open(os.path.join(day, name), "wb") as fh:
                fh.write(b"x" * 8192)

        def statvfs(_p):
            left = sum(os.path.exists(os.path.join(day, n)) for n in mine)
            return types.SimpleNamespace(f_bavail=len(mine) - left, f_frsize=4096)

        w = self.make(min_free=len(mine) * 4096, statvfs=statvfs)
        w.expire()
        self.assertEqual(sorted(os.listdir(day)), sorted(others))

    def test_dump978_version_from_the_stamp(self):
        path = os.path.join(self.tmp.name, "stamp")
        self.assertEqual(W.dump978_version(path), "unknown")
        for text, want in (("sha abc\nrecipe VERSION=<x> a b\nversion v11.1\nbuilt x\n", "v11.1"),
                           ("version v11 .1\n", "unknown"), ("", "unknown")):
            with open(path, "w") as fh:
                fh.write(text)
            self.assertEqual(W.dump978_version(path), want)


class UatProcessTest(unittest.TestCase):
    """The program itself, on a stand-in for dump978's raw port."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.archive = os.path.join(self.tmp.name, "uat-ground")
        os.mkdir(self.archive)
        self.status = os.path.join(self.tmp.name, "writer.json")
        self.lock = os.path.join(self.tmp.name, "writer.lock")
        self.srv = socket.create_server(("127.0.0.1", 0))
        self.addCleanup(self.srv.close)

    def argv(self):
        return [sys.executable, str(ROOT / "bin/adsb-writer"), "--stream", "uat-ground",
                "--source", f"127.0.0.1:{self.srv.getsockname()[1]}", "--archive", self.archive,
                "--status", self.status, "--lock", self.lock, "--min-free-gb", "0", "--no-position"]

    def start(self):
        p = subprocess.Popen(self.argv(), stderr=subprocess.DEVNULL)

        def end():
            if p.poll() is None:
                p.kill()
            p.wait()
        self.addCleanup(end)
        return p

    def wait_for(self, key, want):
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            with contextlib.suppress(OSError, ValueError):
                with open(self.status) as fh:
                    if json.load(fh).get(key) == want:
                        return
            time.sleep(0.05)
        self.fail(f"{key} never became {want!r}")

    def test_records_a_disconnect_and_a_clean_stop_and_locks_a_second_one_out(self):
        self.srv.settimeout(15)
        p = self.start()
        conn, _ = self.srv.accept()
        self.wait_for("connected", True)

        second = subprocess.run(self.argv(), stderr=subprocess.PIPE, text=True, timeout=30)
        self.assertEqual(second.returncode, 1)
        self.assertIn("cannot take the lock", second.stderr)

        conn.sendall(b"\n".join([BANG, AIR, GROUND, b"junk", GROUND]) + b"\n+cut")
        conn.close()
        self.wait_for("connected", False)
        self.wait_for("message_lines_total", 2)
        p.send_signal(signal.SIGTERM)
        self.assertEqual(p.wait(15), 0)

        # One file, or two if the run crossed a 10-minute boundary.
        records = []
        for path in sorted(pathlib.Path(self.archive).rglob("*.uat-ground.pcap")):
            linktype, recs = read_pcap(path)
            self.assertEqual(linktype, 148)
            records += [r for _, r in recs]
        self.assertEqual(list(pathlib.Path(self.archive).rglob("*.part")), [])
        self.assertRegex(records[0].decode(), r"^start adsb-writer .* stream=uat-ground dump978=\S+$")
        self.assertEqual(records[-1], b"stop reason=SIGTERM")
        self.assertEqual([r for r in records if r[:1] in b"-+!"], [BANG, GROUND, GROUND])
        self.assertIn(b"resync 5 type=0x6a", records)
        self.assertIn(b"disconnected reason=eof discarded=4", records)


class ExpireOnlyTest(unittest.TestCase):
    """--expire-only, on a drive of 100 blocks, where every file of the stream's holds one."""

    MINE = ["2026-10-01/20261001T000000Z.uat-air.pcap", "2026-10-01/20261001T001000Z.uat-air.pcap.torn",
            "2026-10-02/20261002T000000Z.1.uat-air.pcap", "2026-10-03/20261003T000000Z.uat-air.pcap"]
    OTHERS = ["2026-10-01/20261001T000000Z.beast.pcap", "2026-10-01/20261001T000000Z.uat-ground.pcap",
              "2026-10-02/20261002T001000Z.uat-air.pcap.part", "2026-10-03/notes.txt"]

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.archive = pathlib.Path(self.tmp.name, "uat-air")
        for name in self.MINE + self.OTHERS:
            p = self.archive / name
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_bytes(b"x" * 8192)
        self.lock = os.path.join(self.tmp.name, "writer.lock")
        self.status = os.path.join(self.tmp.name, "writer.json")
        self.logged = []
        real, W.log = W.log, self.logged.append
        self.addCleanup(setattr, W, "log", real)

    def statvfs(self, _p):
        """10 blocks free with all of the stream's files there, and one more for each one gone."""
        left = sum((self.archive / n).exists() for n in self.MINE)
        return types.SimpleNamespace(f_bavail=10 + len(self.MINE) - left, f_blocks=100, f_frsize=W.GIB)

    def left(self):
        return sorted(str(p.relative_to(self.archive)) for p in self.archive.rglob("*") if p.is_file())

    def expire(self, blocks, statvfs=None):
        a = types.SimpleNamespace(archive=str(self.archive), min_free_gb=blocks)
        return W.expire_only(a, W.STREAMS["uat-air"], statvfs=statvfs or self.statvfs)

    def main(self, *argv):
        return W.main(["--stream", "uat-air", "--expire-only", "--archive", str(self.archive),
                       "--status", self.status, "--lock", self.lock, *argv])

    def test_at_or_above_the_threshold_nothing_goes(self):
        for blocks in (0, 9, 10):
            self.assertEqual(self.expire(blocks), 0)
        self.assertEqual(self.left(), sorted(self.MINE + self.OTHERS))

    def test_below_it_the_oldest_go_until_it_is_met(self):
        self.assertEqual(self.expire(12), 0)
        self.assertEqual(self.left(), sorted(self.MINE[2:] + self.OTHERS))
        self.assertIn("expired 2 files", self.logged[-1])

    def test_out_of_reach_every_one_goes_and_nothing_else(self):
        self.assertEqual(self.expire(50), 0)
        self.assertEqual(self.left(), sorted(self.OTHERS))
        self.assertIn("under the threshold", self.logged[-1])
        self.assertEqual(self.expire(50), 0)  # and with none left

    def test_an_emptied_date_directory_goes(self):
        (self.archive / self.OTHERS[3]).unlink()
        self.assertEqual(self.expire(50), 0)
        self.assertFalse((self.archive / "2026-10-03").exists())

    def test_a_threshold_of_the_whole_drive_or_more_deletes_nothing(self):
        for blocks in (100, 101):
            self.assertEqual(self.expire(blocks), 1)
            self.assertIn("NOTHING WAS DELETED", self.logged[-1])
        self.assertEqual(self.left(), sorted(self.MINE + self.OTHERS))
        self.assertEqual(self.expire(99), 0)
        self.assertEqual(self.left(), sorted(self.OTHERS))

    def test_a_drive_that_goes_is_an_error_and_not_a_traceback(self):
        def gone(_p):
            raise OSError(5, "Input/output error")
        self.assertEqual(self.expire(50, statvfs=gone), 1)
        self.assertEqual(self.left(), sorted(self.MINE + self.OTHERS))

    def test_the_writer_itself_still_deletes_all_it_needs_or_nothing(self):
        w = W.Writer(str(self.archive), 50 * W.GIB, statvfs=self.statvfs, stream=W.STREAMS["uat-air"])
        with self.assertRaises(W.OutOfSpace):
            w.expire()
        self.assertEqual(self.left(), sorted(self.MINE + self.OTHERS))

    def test_with_the_lock_held_nothing_goes_and_it_is_no_failure(self):
        fd = W.take_lock(self.lock)
        self.addCleanup(os.close, fd)
        saved, W.expire_only = W.expire_only, lambda *_a: self.fail("expired without the lock")
        self.addCleanup(setattr, W, "expire_only", saved)
        self.assertEqual(self.main("--min-free-gb", "50"), 0)

    def test_a_lock_that_cannot_be_opened_is_a_failure(self):
        self.assertEqual(self.main("--min-free-gb", "0", "--lock", self.tmp.name + "/none/lock"), 1)

    def test_the_program_deletes_and_leaves_no_file_of_its_own(self):
        """The program itself, on the real drive: a threshold between what is free and its size."""
        st = os.statvfs(self.archive)
        want = (st.f_bavail + st.f_blocks) * st.f_frsize / 2 / W.GIB
        r = subprocess.run([sys.executable, str(ROOT / "bin/adsb-writer"), "--stream", "uat-air",
                            "--expire-only", "--archive", str(self.archive), "--status", self.status,
                            "--lock", self.lock, "--min-free-gb", str(want)],
                           stderr=subprocess.PIPE, text=True, timeout=30)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.left(), sorted(self.OTHERS))
        self.assertEqual(sorted(os.listdir(self.tmp.name)), ["uat-air", "writer.lock"])

    def test_beast_is_refused(self):
        for argv in ([], ["--stream", "beast"]):
            with contextlib.redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit):
                W.main(["--min-free-gb", "10", "--expire-only", *argv])
            self.assertIn("--expire-only is for a 978 stream", err.getvalue())


class OptionsTest(unittest.TestCase):
    def settled(self, *argv):
        """The options main() hands to record()."""
        seen = []
        saved = W.record, W.take_lock, W.os.path.isdir
        W.record = lambda a, stream: seen.append((a, stream)) or 0
        W.take_lock = lambda path: seen.append(path) or os.open(os.devnull, os.O_RDONLY)
        W.os.path.isdir = lambda _p: True
        try:
            self.assertEqual(W.main(["--min-free-gb", "10", *argv]), 0)
        finally:
            W.record, W.take_lock, W.os.path.isdir = saved
        a, stream = seen[-1]
        return a.source, a.archive, a.status, stream.name, seen[:-1]

    def test_defaults_follow_the_stream(self):
        base = "/var/lib/adsb-receiver/"
        beast = (("127.0.0.1", 30005), base + "archive/beast", base + "writer/writer.json", "beast", [])
        self.assertEqual(self.settled(), beast)
        self.assertEqual(self.settled("--stream", "beast"), beast)
        for s in ("uat-air", "uat-ground"):
            self.assertEqual(self.settled("--stream", s),
                             (("127.0.0.1", 30978), f"{base}archive/{s}", f"{base}{s}-writer/writer.json",
                              s, [f"{base}{s}-writer/writer.lock"]))

    def test_beast_takes_no_lock_option(self):
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            W.main(["--min-free-gb", "10", "--lock", "/nonexistent/x"])

    def test_the_lock_never_follows_a_link(self):
        real, W.log = W.log, lambda _msg: None
        try:
            with tempfile.TemporaryDirectory() as d:
                target = os.path.join(d, "target")
                os.symlink(target, os.path.join(d, "writer.lock"))
                self.assertIsNone(W.take_lock(os.path.join(d, "writer.lock")))
                self.assertFalse(os.path.exists(target))
        finally:
            W.log = real


if __name__ == "__main__":
    unittest.main()
