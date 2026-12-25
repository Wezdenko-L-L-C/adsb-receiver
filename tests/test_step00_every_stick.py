# SPDX-License-Identifier: Apache-2.0
#
# setup/steps/00-drivers.sh's verify judges every RTL2832U stick on USB, not the first one sysfs
# lists, and warns rather than fails for the 978 one alone; and a sysfs file, or 06-journal's /etc/machine-id, that cannot be read gives the step's own
# message (on bash 5.2, `x=$(<file) || die ...` ends the script before the die).
#
# Neither step is run: they need root and apt. The test takes the functions below, as written, out
# of the steps (each extraction is asserted, so a renamed function fails here rather than testing
# nothing) and runs them under setup/lib.sh, with set -euo pipefail as the steps have it.
# USB_DEVICES, lib.sh's, points at a fake sysfs tree, and BLACKLIST, the step's, at a scratch file.
# stat is a stub that answers for a /dev/bus/usb node from a fixture, and sleep one that returns at
# once. station.yml is absent unless a test writes one. Needs bash and python3-yaml.

import os
import pathlib
import re
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
STEP = ROOT / "setup/steps/00-drivers.sh"
JOURNAL = ROOT / "setup/steps/06-journal.sh"
FUNCS = ("sysfs_str", "judge_stick", "uat_only_serial", "verify")


def function_text(src, name):
    m = re.search(rf"^{name}\(\) \{{\n.*?^\}}\n", src, re.M | re.S)
    return m.group(0) if m else None


class EveryStick(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.t = t = pathlib.Path(self.tmp.name)
        src = STEP.read_text()
        funcs = []
        for name in FUNCS:
            text = function_text(src, name)
            self.assertIsNotNone(text, f"{name} not found in {STEP}; update this test")
            funcs.append(text)
        for d in ("usb", "bin", "nodes", "etc"):
            (t / d).mkdir()
        (t / "blacklist").write_text("blacklist dvb_usb_rtl28xxu\n")
        self.stub("rtl_test", "exit 0")
        self.stub("rtl_eeprom", "exit 0")
        self.stub("sleep", "exit 0")
        # stat -c '%G %a' /dev/bus/usb/BBB/DDD: the fixture nodes/BBB-DDD, or stat's own failure.
        self.stub("stat", 'n=${3#/dev/bus/usb/}\n'
                          f'cat "{t}/nodes/${{n/\\//-}}" 2>/dev/null || {{ echo "no node" >&2; exit 1; }}')
        self.harness = t / "harness.sh"
        self.harness.write_text(
            "set -euo pipefail\n"
            f"source {ROOT / 'setup/lib.sh'}\n"
            + "".join(funcs)
            + f"ADSB_ETC={t / 'etc'} ADSB_REPO={t / 'none'} USB_DEVICES={t / 'usb'}\n"
            f"BLACKLIST={t / 'blacklist'} DVB_MODULE=dvb_usb_rtl28xxu STICK_PROBLEM=\n"
            "dvb_module_loaded() { return 1; }\n"
            "verify\n")

    def stub(self, name, body):
        p = self.t / "bin" / name
        p.write_text("#!/usr/bin/env bash\n" + body + "\n")
        p.chmod(0o755)

    def stick(self, dev, devnum, perm="plugdev 660", serial="1090", product="2832"):
        d = self.t / "usb" / dev
        d.mkdir()
        for name, value in (("idVendor", "0bda"), ("idProduct", product), ("busnum", "1"),
                            ("devnum", str(devnum)), ("serial", serial)):
            (d / name).write_text(value + "\n")
        (self.t / f"nodes/001-{devnum:03d}").write_text(perm + "\n")
        return d

    def verify(self):
        env = dict(os.environ, PATH=f"{self.t / 'bin'}:{os.environ['PATH']}")
        return subprocess.run(["bash", str(self.harness)], env=env, capture_output=True,
                              text=True, timeout=30)

    def assert_fails(self, r, *texts):
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        fail = [l for l in r.stderr.splitlines() if l.startswith("xx  FAIL: ")]
        self.assertEqual(len(fail), 1, r.stderr)
        for t in texts:
            self.assertIn(t, fail[0])
        self.assertNotIn("blacklists dvb_usb_rtl28xxu", r.stdout)
        return fail[0]

    def test_eeprom_strings_print_only_printable_characters(self):
        d = self.stick("1-1", 4, serial="10\x1b[2J90\nok  PASS: forged")
        (d / "manufacturer").write_bytes(b"Real\x07tek \xc3\xa9\n")
        (d / "product").write_text("RTL2838 UHIDIR\n")
        r = self.verify()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("manufacturer: Real?tek ?? | product: RTL2838 UHIDIR | "
                      "serial: 10?[2J90?ok  PASS: forged", r.stdout)
        self.assertNotIn("\x1b", r.stdout)

    def test_no_stick_fails(self):
        self.stick("1-1", 5, product="1234")   # not an RTL2832U
        self.assert_fails(self.verify(), "no RTL-SDR (0bda:2838 or 0bda:2832) on USB")

    def test_one_stick_passes(self):
        self.stick("1-1", 5)
        r = self.verify()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stderr, "")
        self.assertIn("ok  PASS: /dev/bus/usb/001/005 is group plugdev, mode 660", r.stdout)
        self.assertIn("blacklists dvb_usb_rtl28xxu, and the module is not loaded", r.stdout)

    def test_one_bad_stick_fails(self):
        self.stick("1-1", 5, perm="root 600")
        r = self.verify()
        self.assert_fails(r, "/dev/bus/usb/001/005 is 'root 600', not 'plugdev 660'")
        self.assertIn("(5/5)", r.stdout)

    def test_every_good_stick_is_judged_and_passes(self):
        self.stick("1-1", 5, serial="1090")
        self.stick("1-2", 6, serial="978", product="2838")
        self.stick("1-3", 7, serial="other")
        r = self.verify()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stderr, "")
        for n, serial in ((5, "1090"), (6, "978"), (7, "other")):
            self.assertIn(f"PASS: /dev/bus/usb/001/00{n} is group plugdev", r.stdout)
            self.assertIn(f"serial: {serial}\n", r.stdout)

    def test_a_bad_stick_fails_wherever_sysfs_lists_it(self):
        for bad in (5, 6):
            with self.subTest(bad=bad):
                for i, n in enumerate((5, 6), 1):
                    subprocess.run(["rm", "-rf", self.t / f"usb/1-{i}"], check=True)
                    self.stick(f"1-{i}", n, perm="root 600" if n == bad else "plugdev 660")
                r = self.verify()
                self.assert_fails(r, f"/dev/bus/usb/001/00{bad} is 'root 600'")
                self.assertIn(f"PASS: /dev/bus/usb/001/00{11 - bad} is group plugdev", r.stdout)

    def test_two_bad_sticks_are_both_named(self):
        self.stick("1-1", 5, perm="root 600")
        self.stick("1-2", 6, perm="root 644")
        self.assert_fails(self.verify(), "001/005 is 'root 600'", "001/006 is 'root 644'")

    def station(self, text):
        (self.t / "etc/station.yml").write_text(text)

    BOTH = 'dongles:\n  adsb: "1090"\n  uat: "978"\n'

    def test_a_problem_on_the_978_stick_warns_and_passes(self):
        self.station(self.BOTH)
        self.stick("1-1", 5)
        d = self.stick("1-2", 6, serial="978", perm="root 600")
        for text in ("001/006 is 'root 600'", "1-2/devnum vanished"):
            with self.subTest(text):
                r = self.verify()
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                warned = [x for x in r.stderr.splitlines() if "WARNING" in x]
                self.assertEqual(len(warned), 1, r.stderr)
                self.assertIn("THE 978 STICK, serial 978, HAS A PROBLEM", warned[0])
                self.assertIn(text, warned[0])
                self.assertIn("PASS: /dev/bus/usb/001/005 is group plugdev", r.stdout)
            (d / "devnum").unlink(missing_ok=True)

    def test_every_other_sticks_problem_stays_fatal_beside_the_978_one(self):
        self.station(self.BOTH)
        self.stick("1-1", 5, perm="root 600")
        self.stick("1-2", 6, serial="978", perm="root 600")
        self.stick("1-3", 7, serial="9781", perm="root 600")
        fail = self.assert_fails(self.verify(), "001/005 is", "001/007 is")
        self.assertNotIn("001/006", fail)

    def test_two_sticks_with_the_978_serial_stay_fatal(self):
        self.station(self.BOTH)
        self.stick("1-1", 5, serial="978")
        self.stick("1-2", 6, serial="978", perm="root 600")
        self.assert_fails(self.verify(), "001/006 is 'root 600'")

    def test_a_978_serial_that_step_12_refuses_stays_fatal(self):
        for i, uat in enumerate(("21090", "1090-978")):
            with self.subTest(uat):
                self.station(f'dongles:\n  adsb: "1090"\n  uat: "{uat}"\n')
                self.stick(f"1-{i + 1}", 5 + i, serial=uat, perm="root 600")
                self.assert_fails(self.verify(), f"001/{5 + i:03d} is 'root 600'")

    def test_a_station_yml_that_names_no_978_stick_changes_nothing_and_prints_no_error(self):
        # None is no file at all: this step runs before 05-config installs one.
        self.stick("1-1", 5, serial="978", perm="root 600")
        for text in (None, "", "dongles: [", "- a\n", "dongles:\n  uat: null\n",
                     'dongles:\n  uat: "9 78"\n', "dongles:\n  uat: [978]\n",
                     'dongles:\n  adsb: "978"\n  uat: "978"\n'):
            with self.subTest(text):
                if text is not None:
                    self.station(text)
                r = self.verify()
                self.assert_fails(r, "001/005 is 'root 600'")
                self.assertEqual(len(r.stderr.splitlines()), 1, r.stderr)

    def test_a_good_stick_passes_whatever_station_yml_is(self):
        self.stick("1-1", 5)
        for text in ("dongles: [", self.BOTH):
            self.station(text)
            r = self.verify()
            self.assertEqual((r.returncode, r.stderr), (0, ""), r.stdout)

    def test_a_stick_that_vanishes_is_named_and_the_other_judged(self):
        for name in ("busnum", "devnum"):
            with self.subTest(name):
                subprocess.run(["rm", "-rf", self.t / "usb"], check=True)
                (self.t / "usb").mkdir()
                (self.stick("1-1", 5) / name).unlink()
                self.stick("1-2", 6)
                r = self.verify()
                self.assert_fails(r, f"1-1/{name} vanished while reading it")
                self.assertIn("PASS: /dev/bus/usb/001/006 is group plugdev", r.stdout)

    def test_a_device_whose_ids_cannot_be_read_is_skipped(self):
        if os.geteuid() == 0:
            self.skipTest("root reads a file of any mode")
        (self.stick("1-1", 5, perm="root 600") / "idVendor").chmod(0)
        self.stick("1-2", 6)
        r = self.verify()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


class MachineId(unittest.TestCase):
    def machine_id(self, content):
        text = function_text(JOURNAL.read_text(), "machine_id")
        self.assertIsNotNone(text, f"machine_id not found in {JOURNAL}; update this test")
        with tempfile.TemporaryDirectory() as tmp:
            f = pathlib.Path(tmp) / "machine-id"
            if content is not None:
                f.write_text(content)
            self.assertIn("cat /etc/machine-id", text)
            text = text.replace("cat /etc/machine-id", f"cat {f}")
            return subprocess.run(
                ["bash", "-c", f"set -euo pipefail\nsource {ROOT / 'setup/lib.sh'}\n{text}machine_id"],
                capture_output=True, text=True, timeout=30)

    def test_it_is_printed(self):
        r = self.machine_id("0123456789abcdef" * 2 + "\n")
        self.assertEqual((r.returncode, r.stdout), (0, "0123456789abcdef" * 2 + "\n"), r.stderr)

    def test_an_unreadable_file_gives_the_steps_message(self):
        r = self.machine_id(None)
        self.assertEqual(r.returncode, 1)
        self.assertIn("xx  FAIL: cannot read /etc/machine-id", r.stderr)


if __name__ == "__main__":
    unittest.main()
