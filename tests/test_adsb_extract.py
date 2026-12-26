# SPDX-License-Identifier: Apache-2.0
#
# tools/adsb-extract, on files written by bin/adsb-writer from synthesized frames,
# and on 978 files built here from synthesized lines.

import contextlib
import io
import os
import struct
import subprocess
import sys
import tempfile
import types
import unittest
from unittest import mock

from _load import ROOT, FakeClock, beast, extract, utc_ns, writer as W

SHORT = bytes([0x5D, 1, 2, 3, 4, 5, 6])


class ExtractTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.archive = self.tmp.name
        self.clock = FakeClock(utc_ns(2026, 10, 4, 12, 3, 17))
        self.real_log = W.log
        W.log = lambda _msg: None

    def tearDown(self):
        W.log = self.real_log
        self.tmp.cleanup()

    def writer(self):
        return W.Writer(self.archive, 0, clock_ns=self.clock,
                        statvfs=lambda _p: types.SimpleNamespace(f_bavail=1, f_frsize=1))

    def paths(self):
        out = []
        for d, _, names in os.walk(self.archive):
            out += [os.path.join(d, n) for n in names]
        return sorted(out)

    def record_minute(self, w, start_ns, ppm=-25.0, counter0=12_000_000):
        """One frame every 0.1 s for 60 s; the counter runs ppm off 12 MHz."""
        for i in range(600):
            t = start_ns + i * 100_000_000
            counter = counter0 + round(i * 0.1 * 12_000_000 * (1 + ppm * 1e-6))
            if w.due(t):
                self.clock.ns = t
                w.rotate()
            w.frame(t, beast(0x32, counter, 30, SHORT))

    def test_torn_tail_stops_at_the_last_complete_record(self):
        w = self.writer()
        w.begin("start test")
        for i in range(10):
            w.frame(self.clock.ns + i, beast(0x32, 100 + i, 1, SHORT))
        w.close_file()
        path = self.paths()[0]
        whole, note = extract.read_pcap(path)
        self.assertIsNone(note)
        torn = path.replace(".beast.pcap", ".beast.pcap.torn")
        with open(path, "rb") as fh:
            data = fh.read()
        for cut in (len(data) - 3, len(data) - 20):
            with open(torn, "wb") as fh:
                fh.write(data[:cut])
            recs, note = extract.read_pcap(torn)
            self.assertTrue(note.startswith("torn"), note)
            self.assertEqual(recs, whole[:len(recs)])
            self.assertEqual(len(recs), len(whole) - 1)
        with open(torn, "wb") as fh:
            fh.write(data + b"\x00" * 64)  # a zeroed tail
        recs, note = extract.read_pcap(torn)
        self.assertEqual(recs, whole)
        self.assertTrue(note.startswith("torn"))

    def test_window_across_a_rotation(self):
        w = self.writer()
        w.begin("start test")
        self.record_minute(w, utc_ns(2026, 10, 4, 12, 9, 30))
        w.finish("SIGTERM")
        self.assertEqual(len(self.paths()), 2)
        out = io.StringIO()
        beast_out = io.BytesIO()
        frames, events = extract.extract(self.archive, utc_ns(2026, 10, 4, 12, 10, 0), 5, out, beast_out)
        self.assertEqual(frames, 101)  # 11:55.0 .. 12:05.0 inclusive, at 10 per second
        rows = out.getvalue().splitlines()
        self.assertEqual(rows[0].split(",")[:3], ["wall_time_utc", "kind", "beast_type"])
        self.assertTrue(rows[1].startswith("2026-10-04T12:09:55.000000000Z,frame,0x32,"))
        items = W.BeastParser().feed(beast_out.getvalue())
        self.assertEqual(len(items), 101)

    def test_check_fits_the_counter(self):
        w = self.writer()
        w.begin("start test")
        self.record_minute(w, utc_ns(2026, 10, 4, 12, 3, 20))
        self.record_minute(w, utc_ns(2026, 10, 4, 12, 4, 30), ppm=-25.0, counter0=5)  # readsb restarted
        w.finish("SIGTERM")
        out = io.StringIO()
        extract.check(self.paths()[0], out)
        text = out.getvalue()
        self.assertIn("segment 1: 600 frames", text)
        self.assertIn("segment 2: 600 frames", text)
        self.assertIn("-25.0 ppm", text)

    def test_check_drops_only_all_zero_keepalives(self):
        w = self.writer()
        w.begin("start test")
        t = utc_ns(2026, 10, 4, 12, 3, 20)
        for i in range(5):  # as seen on the Pi: all-zero 0x31 frames
            w.frame(t + i * 6_000_000_000, beast(0x31, 0, 0, b"\x00\x00"))
        w.frame(t, beast(0x31, 0, 0, b"\x12\x34"))   # counter 0 but data: not a keepalive
        w.frame(t, beast(0x32, 0, 30, SHORT))        # counter 0 on a Mode S frame
        self.record_minute(w, t)
        w.finish("SIGTERM")
        out = io.StringIO()
        extract.check(self.paths()[0], out)
        text = out.getvalue()
        self.assertIn("keepalives (all-zero 0x31), not fitted: 5", text)
        self.assertIn("counter 0, not a keepalive, not fitted: 2", text)
        self.assertIn("segment 1: 600 frames", text)
        self.assertNotIn("segment 2", text)

    def test_check_with_keepalives_only(self):
        w = self.writer()
        w.begin("start test")
        w.frame(self.clock.ns, beast(0x31, 0, 0, b"\x00\x00"))
        w.finish("SIGTERM")
        out = io.StringIO()
        extract.check(self.paths()[0], out)
        text = out.getvalue()
        self.assertIn("keepalives (all-zero 0x31), not fitted: 1", text)
        self.assertNotIn("not a keepalive", text)
        self.assertIn("nothing to fit", text)

    # 9 bytes as stored, but 0x1a 0x1a pairs leave 5 after the type once
    # unescaped: under the counter and signal byte.
    MALFORMED = b"\x1a\x33" + b"\x1a\x1a" * 2 + b"\x00\x00\x00"

    def test_check_skips_a_malformed_frame_without_a_crash(self):
        self.assertGreaterEqual(len(self.MALFORMED), 9)
        w = self.writer()
        w.begin("start test")
        t = utc_ns(2026, 10, 4, 12, 3, 20)
        w.frame(t, self.MALFORMED)
        self.record_minute(w, t)
        w.finish("SIGTERM")
        out = io.StringIO()
        extract.check(self.paths()[0], out)
        text = out.getvalue()
        self.assertIn("(600 frames, 2 events)", text)
        self.assertIn("malformed (under 7 bytes after the type, once unescaped), not fitted: 1", text)
        self.assertIn("segment 1: 600 frames", text)

    def test_extract_skips_a_malformed_frame_without_a_crash(self):
        import contextlib
        w = self.writer()
        w.begin("start test")
        t = utc_ns(2026, 10, 4, 12, 3, 20)
        w.frame(t, beast(0x32, 1000, 30, SHORT))
        w.frame(t + 1, self.MALFORMED)
        w.frame(t + 2, beast(0x32, 1001, 30, SHORT))
        w.finish("SIGTERM")
        out, err, beast_out = io.StringIO(), io.StringIO(), io.BytesIO()
        with contextlib.redirect_stderr(err):
            frames, _events = extract.extract(self.archive, t, 5, out, beast_out)
        self.assertEqual(frames, 2)
        self.assertEqual(len(W.BeastParser().feed(beast_out.getvalue())), 2)
        self.assertIn("; 1 malformed frame(s) skipped", err.getvalue())

    def test_find_files_skips_a_name_that_is_no_real_time(self):
        import contextlib
        day = os.path.join(self.archive, "2026-13-40")
        os.makedirs(day)
        bogus = os.path.join(day, "20261340T250000Z.beast.pcap")
        real = os.path.join(day, "20261004T120000Z.beast.pcap")
        for p in (bogus, real):
            open(p, "wb").close()
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            found = extract.find_files(self.archive)
        self.assertEqual(found, [(utc_ns(2026, 10, 4, 12, 0, 0), real)])
        self.assertIn(f"{bogus}: not a real UTC second in the name; skipped", err.getvalue())

    def test_candidates_include_the_file_before_the_window(self):
        files = [(utc_ns(2026, 10, 4, 12, 0, 0), "a"), (utc_ns(2026, 10, 4, 12, 0, 0), "a.torn"),
                 (utc_ns(2026, 10, 4, 12, 10, 0), "b"), (utc_ns(2026, 10, 4, 12, 20, 0), "c")]
        lo = utc_ns(2026, 10, 4, 12, 5, 0)
        self.assertEqual(extract.candidates(files, lo, lo + 60 * 10**9), ["a", "a.torn"])
        self.assertEqual(extract.candidates(files, lo, utc_ns(2026, 10, 4, 12, 10, 30)), ["a", "a.torn", "b"])

    def test_parse_utc(self):
        self.assertEqual(extract.parse_utc("2026-10-04T12:03:17.5Z"), utc_ns(2026, 10, 4, 12, 3, 17, 500_000_000))
        self.assertEqual(extract.parse_utc("2026-10-04T05:03:17-07:00"), utc_ns(2026, 10, 4, 12, 3, 17))

    # --decode

    def test_crc24_known_answer(self):
        # A published DF17 (The 1090 Megahertz Riddle; AA 4840D6). Its parity
        # field is also the CRC of the first 88 bits, a second check of the same.
        msg = bytes.fromhex("8D4840D6202CC371C32CE0576098")
        self.assertEqual(extract.crc24(msg), 0)
        self.assertEqual(extract.crc24(msg[:11]), 0x576098)
        flipped = bytearray(msg)
        flipped[6] ^= 0x04
        self.assertNotEqual(extract.crc24(bytes(flipped)), 0)

    def decode_file(self, frames, torn=False):
        """One closed file holding these BEAST frames; returns (status, text)."""
        w = self.writer()
        w.begin("start test")
        for i, f in enumerate(frames):
            w.frame(self.clock.ns + i, f)
        w.finish("SIGTERM")
        path = self.paths()[0]
        if torn:
            with open(path, "rb") as fh:
                data = fh.read()
            os.remove(path)
            path = path.replace(".beast.pcap", ".beast.pcap.torn")
            with open(path, "wb") as fh:
                fh.write(data[:-3])
        out = io.StringIO()
        return extract.decode_files([path], out), out.getvalue()

    def test_decode_clean_file(self):
        frames = [beast(0x33, 1000 + i, 40, df17(aa)) for i, aa in enumerate([0x4840D6, 0xA1B2C3, 0x4840D6])]
        frames.append(beast(0x31, 0, 0, b"\x00\x00"))                       # a keepalive
        frames.append(beast(0x32, 2000, 30, SHORT))                          # a short frame
        frames.append(beast(0x33, 2001, 30, bytes([20 << 3]) + bytes(13)))  # DF20: long, not DF17/18
        status, text = self.decode_file(frames)
        self.assertEqual(status, 0, text)
        self.assertIn(": 8 records, 6 BEAST frames, 4 long, DF17/18 3/3 CRC-valid, 2 addresses; complete", text)
        self.assertNotIn("FAILS", text)
        self.assertNotIn("4840d6", text.lower())  # counts only, never an address
        self.assertIn("total: 1 file(s), 0 failing, 0 with no frames; DF17/18 3/3 CRC-valid; 2 distinct addresses", text)

    def test_decode_distinct_across_files(self):
        out = io.StringIO()
        paths = []
        for n, aas in enumerate([(0x4840D6, 0xA1B2C3), (0x4840D6, 0x3C6544)]):
            w = self.writer()
            w.begin("start test")
            for i, aa in enumerate(aas):
                w.frame(self.clock.ns + i, beast(0x33, 1000 + i, 40, df17(aa)))
            w.finish("SIGTERM")
            paths = self.paths()
            self.clock.ns += 600 * 10**9
        self.assertEqual(len(paths), 2)
        self.assertEqual(extract.decode_files(paths, out), 0)
        self.assertIn("DF17/18 4/4 CRC-valid; 3 distinct addresses across the set", out.getvalue())

    def test_decode_one_corrupted_frame_fails(self):
        bad = bytearray(df17(0xA1B2C3))
        bad[7] ^= 0x01
        frames = [beast(0x33, 1000, 40, df17(0x4840D6)), beast(0x33, 1001, 40, bytes(bad))]
        status, text = self.decode_file(frames)
        self.assertEqual(status, 1)
        self.assertIn("DF17/18 1/2 CRC-valid, 1 addresses", text)
        self.assertIn("!! FAILS: 1 CRC-invalid DF17/18 frame(s)", text)

    def test_decode_torn_file_fails(self):
        frames = [beast(0x33, 1000 + i, 40, df17(0x4840D6)) for i in range(5)]
        status, text = self.decode_file(frames, torn=True)
        self.assertEqual(status, 1)
        self.assertIn("!! FAILS: torn: ", text)

    def test_decode_events_only_or_keepalives_only_warns(self):
        # Ruled 2026-10-10: a warning with the events, exit 0, not a failure.
        status, text = self.decode_file([])
        self.assertEqual(status, 0, text)
        self.assertIn("!! no frames: events: start 1, stop 1\n", text)
        self.assertNotIn("FAILS", text)
        self.assertIn("total: 1 file(s), 0 failing, 1 with no frames;", text)
        for p in self.paths():
            os.remove(p)
        status, text = self.decode_file([beast(0x31, 0, 0, b"\x00\x00")] * 3)
        self.assertEqual(status, 0, text)
        self.assertIn("3 BEAST frames, 0 long", text)
        self.assertIn("!! no frames: events: start 1, stop 1; keepalives (all-zero 0x31) 3", text)
        self.assertNotIn("FAILS", text)

    def test_decode_zero_records_fails(self):
        self.decode_file([])
        path = self.paths()[0]
        with open(path, "rb") as fh:
            header = fh.read(24)
        with open(path, "wb") as fh:
            fh.write(header)  # a pcap header and nothing after it: complete, but empty
        out = io.StringIO()
        self.assertEqual(extract.decode_files([path], out), 1)
        self.assertIn(": 0 records,", out.getvalue())
        self.assertIn("!! FAILS: no records", out.getvalue())
        self.assertNotIn("!! no frames", out.getvalue())

    def test_decode_frames_but_no_valid_df1718_fails(self):
        status, text = self.decode_file([beast(0x32, 1000 + i, 30, SHORT) for i in range(4)])
        self.assertEqual(status, 1)
        self.assertIn("4 BEAST frames, 0 long, DF17/18 0/0 CRC-valid", text)
        self.assertIn("!! FAILS: no CRC-valid DF17/18 frames", text)
        self.assertNotIn("!! no frames", text)

    def test_decode_malformed_frame_fails_without_a_crash(self):
        short = self.MALFORMED
        status, text = self.decode_file([beast(0x33, 1000, 40, df17(0x4840D6)), short, b"\x1a"])
        self.assertEqual(status, 1)
        self.assertIn("3 BEAST frames, 1 long, DF17/18 1/1 CRC-valid", text)
        self.assertIn("!! FAILS: 2 malformed frame(s)", text)

    def test_decode_unreadable_file_fails_and_the_rest_go_on(self):
        status, _ = self.decode_file([beast(0x33, 1000, 40, df17(0x4840D6))])
        self.assertEqual(status, 0)
        good = self.paths()[0]
        gone = os.path.join(self.archive, "20261004T130000Z.beast.pcap")
        out = io.StringIO()
        self.assertEqual(extract.decode_files([gone, good], out), 1)
        text = out.getvalue()
        self.assertIn(f"{gone}: unreadable\n  !! FAILS: unreadable: ", text)
        self.assertIn(f"{good}: 3 records, 1 BEAST frames", text)
        self.assertIn("total: 2 file(s), 1 failing, 0 with no frames; DF17/18 1/1 CRC-valid; 1 distinct", text)

    def test_decode_unescapes_before_the_crc(self):
        msg = df17(0x1A2B1A)
        self.assertIn(0x1A, msg)
        raw = beast(0x33, 1000, 40, msg)
        self.assertIn(b"\x1a\x1a", raw[2:])  # escaped as on the wire
        status, text = self.decode_file([raw])
        self.assertEqual(status, 0, text)
        self.assertIn("DF17/18 1/1 CRC-valid, 1 addresses", text)

    # readsb's 978 marker, written out here rather than taken from the tool.
    UAT = 0xFF004D4C4155

    def test_decode_clean_file_reads_no_978(self):
        status, text = self.decode_file([beast(0x33, 1000, 40, df17(0x4840D6))])
        self.assertEqual(status, 0, text)
        self.assertIn("1 addresses; complete; 0 978-marked\n", text)
        self.assertIn("1 distinct addresses across the set; 0 978-marked\n", text)

    def test_decode_978_marked_df18_fails(self):
        uat = df17(0xA1B2C3, first=0x90)
        self.assertEqual(uat[0] >> 3, 18)
        status, text = self.decode_file([beast(0x33, 1000, 40, df17(0x4840D6))] + [beast(0x33, self.UAT, 40, uat)] * 2)
        self.assertEqual(status, 1)
        self.assertIn("DF17/18 3/3 CRC-valid", text)  # the CRC alone would pass it
        self.assertIn("; complete; 2 978-marked\n", text)
        self.assertIn("!! FAILS: 2 978 frame(s) in a 1090 file", text)
        self.assertIn("across the set; 2 978-marked\n", text)

    def test_decode_978_marked_short_frames_fail(self):
        good = beast(0x33, 1000, 40, df17(0x4840D6))
        for typ, data in ((0x31, b"\x12\x34"), (0x31, b"\x00\x00"), (0x32, SHORT)):
            with self.subTest(typ=typ, data=data):
                for p in self.paths():
                    os.remove(p)
                status, text = self.decode_file([good, beast(typ, self.UAT, 0, data)])
                self.assertEqual(status, 1)
                self.assertIn("!! FAILS: 1 978 frame(s) in a 1090 file", text)

    def test_decode_readsbs_other_fixed_counters_are_not_978(self):
        # MLAT, no-forward, and the any-timestamp value.
        others = (0xFF004D4C4154, 0xFF004D4C4160, 0xFFFFFFFFFFFF)
        status, text = self.decode_file([beast(0x33, c, 40, df17(0x4840D6)) for c in others])
        self.assertEqual(status, 0, text)
        self.assertIn("; complete; 0 978-marked\n", text)

    def test_decode_978_marker_is_compared_unescaped(self):
        # The marker holds no 0x1a itself; the signal byte right after it can.
        marked = beast(0x33, self.UAT, 0x1A, df17(0x1A2B1A))
        self.assertIn(bytes.fromhex("FF004D4C41551A1A"), marked)
        status, text = self.decode_file([marked])
        self.assertEqual(status, 1)
        self.assertIn("DF17/18 1/1 CRC-valid", text)
        self.assertIn("!! FAILS: 1 978 frame(s) in a 1090 file", text)
        # The marker's bytes elsewhere in the frame, or a counter one escaped
        # byte away from it, are not the marker.
        for p in self.paths():
            os.remove(p)
        inside = df17(0x4840D6, me=bytes.fromhex("FF004D4C41551A"))
        near = beast(0x33, 0xFF001A4C4155, 40, df17(0x4840D6))
        self.assertIn(bytes.fromhex("FF001A1A4C4155"), near)
        status, text = self.decode_file([beast(0x33, 1000, 40, inside), near])
        self.assertEqual(status, 0, text)
        self.assertIn("; complete; 0 978-marked\n", text)

    def test_decode_and_check_exclude_each_other_and_dir_time(self):
        import contextlib
        for argv in (["--decode", "a", "--check", "b"], ["d", "2026-10-04T12:00:00Z", "--decode", "a"]):
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as cm:
                extract.main(argv)
            self.assertEqual(cm.exception.code, 2, argv)


T0 = utc_ns(2026, 12, 25, 12, 0, 0) // 10**9  # the interval's start, in seconds


def uat_line(aa=0xABC123, ptype=1, chars=68, t=T0 + 60, tail=None):
    """An air line as dump978 writes it: synthetic, zeros after the address."""
    digits = f"{ptype << 3:02x}{aa:06x}".ljust(chars, "0")
    return f"-{digits};".encode() + (f"rs=1;rssi=-12.3;t={t:.3f};".encode() if tail is None else tail)


def ground_line(t=T0 + 60, chars=864):
    return f"+{'3c' * (chars // 2)};rssi=-20.1;t={t:.3f};".encode()


META = b"!fecfix=1;program=dump978-fa;version=v11.1;"
CLOCK = b"clock ref=47505300 name=GPS stratum=1 state=SYNCED ref_age_s=3 bound_ms=0.010"


class UatTest(unittest.TestCase):
    """978 files (linktype 148), written here record by record."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def file(self, payloads, name="20261225T120000Z.uat-air.pcap", linktype=148, cut=0):
        data = struct.pack("<IHHiIII", 0xA1B23C4D, 2, 4, 0, 0, 65535, linktype)
        for p in payloads:
            data += struct.pack("<IIII", T0 + 60, 0, len(p), len(p)) + p
        path = os.path.join(self.tmp.name, name)
        with open(path, "wb") as fh:
            fh.write(data[:len(data) - cut])
        return path

    def judge(self, payloads, **kw):
        out = io.StringIO()
        return extract.decode_files([self.file(payloads, **kw)], out), out.getvalue()

    def assert_fails(self, reason, payloads, **kw):
        status, text = self.judge(payloads, **kw)
        self.assertEqual(status, 1, text)
        self.assertIn(reason, text.split("!! FAILS: ", 1)[-1], text)
        return text

    def assert_passes(self, payloads, **kw):
        status, text = self.judge(payloads, **kw)
        self.assertEqual(status, 0, text)
        self.assertNotIn("FAILS", text)
        return text

    GROUND = "20261225T120000Z.uat-ground.pcap"

    def test_a_clean_air_file(self):
        text = self.assert_passes([
            b"start adsb-writer 0.1.0 stream=uat-air dump978=11.1", CLOCK, META,
            uat_line(0xABC123), uat_line(0xABC123, ptype=0, chars=36), uat_line(0xDEF456, ptype=31),
            uat_line(0xDEF456, tail=f"t={T0}.000;".encode())])  # rs= and rssi= left out at 0
        self.assertIn(": 978 uat-air: 7 records, 4 air lines, 0 ground lines, 1 '!' lines, 2 events, "
                      "2 addresses; complete\n", text)
        self.assertIn("978 total: 1 file(s), 0 failing, 0 with no messages; 4 air and 0 ground lines; "
                      "2 distinct addresses across the set\n", text)
        self.assertNotIn("\ntotal:", text)  # no 1090 totals line for 978 files alone
        self.assertNotIn("abc123", text.lower())
        self.assertNotIn("def456", text.lower())

    def test_a_clean_ground_file(self):
        text = self.assert_passes([b"start x 1 stream=uat-ground", META, ground_line()], name=self.GROUND)
        self.assertIn("978 uat-ground: 3 records, 0 air lines, 1 ground lines", text)

    def test_a_line_of_the_other_stream_fails(self):
        self.assert_fails("'+' line in a uat-air file: 1 (first: record 2)", [uat_line(), ground_line()])
        self.assert_fails("'-' line in a uat-ground file: 1 (first: record 1)", [uat_line()], name=self.GROUND)

    def test_a_wrong_hex_length_fails(self):
        for p in (uat_line(chars=66), uat_line(chars=864), uat_line(chars=37)):
            self.assert_fails("line of a wrong hex length", [p])
        for chars in (68, 862):
            self.assert_fails("line of a wrong hex length", [ground_line(chars=chars)], name=self.GROUND)

    def test_a_payload_type_that_disagrees_with_the_length_fails(self):
        for p in (uat_line(ptype=0, chars=68), uat_line(ptype=1, chars=36)):
            text = self.assert_fails("air line whose payload type disagrees with its length: 1", [p])
            self.assertIn(" 0 addresses;", text)  # not counted from a line that fails

    def test_a_line_not_in_the_form_fails_and_is_not_printed(self):
        good = uat_line()
        for p in (b"-", b"-;", good[:-1], good + b"\n", good + b"\x1b[31m", good.replace(b"abc", b"ABC"),
                  good + b"x=1;", good.replace(b"rs=1", b"rs=-1"), good.replace(b"-12.3", b"nan"),
                  b"-" + b"0" * 5000 + b";t=1.000;", b"!", b"!junk", b"!a=\x1b[31m;", b"!a=" + b"b" * 5000 + b";"):
            with self.subTest(p=p[:80]):
                text = self.assert_fails("line not in dump978's form: 1 (first: record 2)", [good, p])
                self.assertNotIn("\x1b", text)
                self.assertNotIn(p.decode("ascii"), text) if len(p) > 2 else None

    def test_a_record_neither_line_nor_event_fails(self):
        for p in (b"\x1a3abc", b"Start x", b"0123", b"\xff\xfe", b" -00;"):
            self.assert_fails("record neither a line nor an event: 1", [p, uat_line()])

    def test_an_unknown_event_word_is_not_printed(self):
        text = self.assert_passes([b"evil\x1b[31m now", CLOCK])
        self.assertIn("!! no messages: events: clock 1, other 1\n", text)
        self.assertNotIn("\x1b", text)

    def test_t_is_held_to_the_interval_with_10_s_at_each_end(self):
        for t in (T0 - 10, T0, T0 + 600, T0 + 610):
            self.assert_passes([uat_line(t=t)])
        for t in (T0 - 10.001, T0 + 610.001, 1):
            self.assert_fails("t= outside the file's interval: 1 (first: record 1)", [uat_line(t=t)])
        self.assert_fails("line with no t=: 1", [uat_line(tail=b"rssi=-3.0;")])

    def test_the_interval_starts_at_the_second_the_file_was_opened(self):
        name = "20261225T120400Z.1.uat-air.pcap"
        self.assert_passes([uat_line(t=T0 + 240 - 10), uat_line(t=T0 + 600)], name=name)
        self.assert_fails("t= outside", [uat_line(t=T0 + 229)], name=name)

    def test_an_untrusted_clock_turns_a_t_outside_into_a_warning(self):
        far = uat_line(t=T0 - 86400)
        for event in (b"clock ref=0 name= stratum=0 state=UNSYNCED ref_age_s=9",
                      b"clock unavailable reason=timeout"):
            text = self.assert_passes([far, event])
            self.assertIn("!! clock not trusted in this file: t= outside the file's interval: 1", text)
            self.assert_fails("line of a wrong hex length", [uat_line(chars=40), event])  # only t= is excused
        self.assert_fails("t= outside", [far, CLOCK])
        self.assert_fails("t= outside", [far, CLOCK.replace(b"SYNCED", b"HOLDOVER")])

    def test_the_start_event_and_the_name_must_agree(self):
        self.assert_fails("start event whose stream= is not the name's (uat-air): 1",
                          [b"start x 1 stream=uat-ground", uat_line()])
        for start in (b"start x 1 source=y", b"start x 1 stream=beast", b"start x 1 stream=uat-air stream=uat-ground"):
            self.assert_fails("start event with no 978 stream=: 1", [start, uat_line()])

    def test_a_name_that_is_no_978_archive_name_fails(self):
        for name in ("20261225T120000Z.beast.pcap", "x.pcap", "20261225T120000Z.uat-air.pcap.part"):
            text = self.assert_fails("the name is not a 978 archive file's", [uat_line()], name=name)
            self.assertIn("978 stream unknown", text)
        self.assert_fails("not a real UTC second", [uat_line()], name="20261325T120000Z.uat-air.pcap")

    def test_a_978_name_on_another_linktype_fails(self):
        text = self.assert_fails("linktype 147, not 148", [uat_line()], linktype=147)
        self.assertNotIn("abc123", text)

    def test_a_torn_file_is_judged_to_its_last_whole_record(self):
        name = "20261225T120000Z.uat-air.pcap.torn"
        text = self.assert_fails("torn: a record cut short", [uat_line()] * 3, name=name, cut=5)
        self.assertIn("2 records, 2 air lines", text)
        self.assertNotIn("dump978's form", text)
        self.assert_passes([uat_line()], name=name)  # torn by name, whole in content
        self.assert_passes([uat_line()], name="20261225T120000Z.uat-air.pcap.2.torn")

    def test_a_quiet_file_warns(self):
        text = self.assert_passes([CLOCK, META])
        self.assertIn("!! no messages: events: clock 1; '!' lines 1\n", text)
        self.assertIn("978 total: 1 file(s), 0 failing, 1 with no messages;", text)
        self.assertIn("!! no messages: events: none\n", self.assert_passes([]))

    def test_a_file_over_the_size_limit_is_not_parsed(self):
        with mock.patch.object(extract, "MAX_UAT_FILE", 100):
            text = self.assert_fails("too large: over 100 bytes", [uat_line()])
        self.assertIn("0 records", text)

    def test_a_mixed_set_judges_each_by_its_own_rules(self):
        frame = beast(0x33, 1000, 40, df17(0x4840D6))
        b = self.file([b"start test", frame], name="20261225T120000Z.beast.pcap", linktype=147)
        alone = io.StringIO()
        self.assertEqual(extract.decode_files([b], alone), 0)
        self.assertNotIn("978 total", alone.getvalue())
        u = self.file([uat_line()])
        mixed = io.StringIO()
        self.assertEqual(extract.decode_files([u, b], mixed), 0)
        self.assertTrue(mixed.getvalue().startswith(alone.getvalue()))  # the 1090 part, unchanged
        self.assertIn("978 total: 1 file(s), 0 failing", mixed.getvalue())
        self.file([uat_line(chars=40)])  # the 978 file now fails: so does the run
        self.assertEqual(extract.decode_files([u, b], io.StringIO()), 1)

    def test_check_declines_a_978_file(self):
        out = io.StringIO()
        extract.check(self.file([uat_line()]), out)
        self.assertIn("a 978 file (linktype 148)", out.getvalue())
        self.assertNotIn("abc123", out.getvalue())

    # --lines, as the command, since its stdout is what matters

    def lines(self, path):
        r = subprocess.run([sys.executable, "-B", str(ROOT / "tools/adsb-extract"), "--lines", path],
                           capture_output=True, timeout=60)
        return r.returncode, r.stdout, r.stderr.decode()

    def test_lines_writes_them_back_as_sent(self):
        a, b = uat_line(0xABC123), uat_line(0xDEF456)
        path = self.file([b"start x 1 stream=uat-air", META, a, CLOCK, b, a, b"stop reason=SIGTERM"])
        self.assertEqual(self.lines(path), (0, b"\n".join([META, a, b, a, b""]), ""))

    def test_lines_refuses_what_is_not_978(self):
        path = self.file([beast(0x33, 1000, 40, df17(0x4840D6))], linktype=147, name="20261225T120000Z.beast.pcap")
        code, out, err = self.lines(path)
        self.assertEqual((code, out), (1, b""))
        self.assertIn("not a 978 file (linktype 147, not 148)", err)
        code, out, err = self.lines(os.path.join(self.tmp.name, "gone"))
        self.assertEqual((code, out), (1, b""))
        self.assertIn("unreadable", err)

    def test_lines_of_a_torn_file_stop_at_the_last_whole_record(self):
        code, out, err = self.lines(self.file([uat_line()] * 2, cut=5))
        self.assertEqual((code, out), (1, uat_line() + b"\n"))
        self.assertIn("torn: ", err)

    def test_lines_leaves_out_what_would_not_be_one_line(self):
        good = uat_line()
        code, out, err = self.lines(self.file([good + b"\n" + good, good + b"\x1b[31m", b"\x1a3", good]))
        self.assertEqual((code, out), (1, good + b"\n"))
        self.assertIn("3 record(s) left out", err)

    def test_lines_survives_a_reader_that_goes_away(self):
        path = self.file([uat_line()] * 20000)  # past any pipe buffer
        p = subprocess.Popen([sys.executable, "-B", str(ROOT / "tools/adsb-extract"), "--lines", path],
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        p.stdout.read(10)
        p.stdout.close()
        err = p.stderr.read().decode()
        p.stderr.close()
        self.assertEqual(p.wait(timeout=60), 1)
        self.assertIn("closed the pipe", err)
        self.assertNotIn("Traceback", err)

    def test_lines_excludes_the_other_modes(self):
        for argv in (["--lines", "a", "--decode", "b"], ["d", "2026-12-25T12:00:00Z", "--lines", "a"]):
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as cm:
                extract.main(argv)
            self.assertEqual(cm.exception.code, 2, argv)


def df17(aa, me=bytes.fromhex("202CC371C32CE0"), first=0x8D):
    """A DF17 (CA 5) from this address, its parity computed: 14 bytes. first
    is the DF and CA/CF byte: 0x90 makes it a DF18 (CF 0)."""
    head = bytes([first]) + aa.to_bytes(3, "big") + me
    return head + extract.crc24(head).to_bytes(3, "big")


if __name__ == "__main__":
    unittest.main()
