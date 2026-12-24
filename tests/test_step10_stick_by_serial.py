# SPDX-License-Identifier: Apache-2.0
#
# setup/steps/10-decoder.sh's choice of the 1090 stick: readsb's --device is the stick's serial,
# from station.yml's dongles.adsb, checked against the sticks in sysfs before anything is
# installed; the verify checks that choice against the sticks in, and reads in readsb's journal that
# the stick opened is the one selected; and a full run restarts a readsb that opened another.
#
# The step itself is not run: it needs root, apt, a readsb build and a stick. The test takes the
# functions below, as written, out of the step (each extraction is asserted, so a renamed function
# fails here rather than testing nothing) and runs them under setup/lib.sh, with set -euo pipefail
# as the step has it. USB_DEVICES and DEFAULTS, the step's own path variables, point at a fake
# sysfs tree and a scratch file; ADSB_ETC, lib.sh's, at a scratch station.yml. systemctl and
# journalctl are stubs that print fixtures. Needs bash and python3-yaml.

import os
import pathlib
import re
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
STEP = ROOT / "setup/steps/10-decoder.sh"
FUNCS = ("printable", "scan_sticks", "sticks_text", "count_serial", "read_dongles",
         "read_adsb_serial", "installed_device", "choose_readsb_device", "render_readsb",
         "readsb_start_journal", "opened_line", "opened_serial", "readsb_restart_reason",
         "install_step", "sdr_on_usb", "without_position", "die_not_streaming",
         "check_selection", "check_opened_serial", "check_tuner")
OPEN = "rtlsdr: using device #{}: Generic RTL2832U (Realtek, RTL2832U, SN {})\n"
TUNER = "Found Rafael Micro R820T tuner\n"


def function_text(src, name):
    m = re.search(rf"^{name}\(\) \{{\n.*?^\}}\n", src, re.M | re.S)
    return m.group(0) if m else None


class Harness(unittest.TestCase):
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
        for d in ("usb", "etc", "work", "bin"):
            (t / d).mkdir()
        self.defaults = t / "readsb.default"
        self.stub("systemctl", "echo inv1")
        self.stub("journalctl", 'printf "%s" "${FAKE_JOURNAL:-}"; exit "${FAKE_JOURNAL_RC:-0}"')
        self.harness = t / "harness.sh"
        self.harness.write_text(
            "set -euo pipefail\n"
            f"source {ROOT / 'setup/lib.sh'}\n"
            + "".join(funcs)
            + f"ADSB_ETC={t / 'etc'} ADSB_REPO={t / 'none'}\n"
            f"USB_DEVICES={t / 'usb'} DEFAULTS={self.defaults} WORK={t / 'work'}\n"
            "READSB_DEVICE= ADSB_SERIAL= ADSB_INVALID= STICK_DEVS=() STICK_SERIALS=()\n"
            "BUILD_PKGS=() WEB_PKGS=() VERIFY_PKGS=()\n"
            "refuse_apt_readsb() { :; }\n"
            "for f in apt_ensure ensure_readsb_user build_readsb install_readsb_service \\\n"
            "         install_tar1090 close_tar1090_otherport; do\n"
            '  eval "$f() { echo \\"reached $f\\"; }"\n'
            "done\n"
            '"$@"\n')
        self.station('adsb: "1090"')

    def stub(self, name, body):
        p = self.t / "bin" / name
        p.write_text("#!/usr/bin/env bash\n" + body + "\n")
        p.chmod(0o755)

    def station(self, *dongles):
        (self.t / "etc/station.yml").write_text(
            "dongles:\n  vhf: null\n" + "".join(f"  {d}\n" for d in dongles))

    def stick(self, dev, serial, product="2832", vendor="0bda"):
        d = self.t / "usb" / dev
        d.mkdir()
        (d / "idVendor").write_text(vendor + "\n")
        (d / "idProduct").write_text(product + "\n")
        if serial is not None:
            (d / "serial").write_text(serial + "\n")

    def installed(self, device):
        self.defaults.write_text(
            f'# --device 7 in a comment\nRECEIVER_OPTIONS="--device {device} --device-type rtlsdr"\n')

    def run_bash(self, *args, **env):
        e = dict(os.environ, PATH=f"{self.t / 'bin'}:{os.environ['PATH']}", **env)
        return subprocess.run(["bash", str(self.harness), *args], env=e, capture_output=True,
                              text=True, timeout=30)


class Choice(Harness):
    def choose(self):
        return self.run_bash("eval", "choose_readsb_device; render_readsb")

    def assert_device(self, want):
        r = self.choose()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        lines = [l for l in (self.t / "work/readsb.default").read_text().splitlines()
                 if l.startswith("RECEIVER_OPTIONS=")]
        self.assertEqual(lines, [f'RECEIVER_OPTIONS="--device {want} --device-type rtlsdr '
                                 '--gain auto --ppm 0"'])
        return r

    def assert_refused(self, *texts):
        r = self.choose()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("xx  FAIL: ", r.stderr)
        for t in texts:
            self.assertIn(t, r.stderr)
        self.assertFalse((self.t / "work/readsb.default").exists())
        return r

    # 1. Exactly one match.
    def test_the_stick_with_the_serial_is_chosen_beside_another(self):
        self.stick("1-1", "978")
        self.stick("1-2", "1090")
        self.stick("1-3", "1090", product="1234")   # not an RTL2832U
        self.assert_device("1090")

    def test_a_lone_match_is_chosen_by_serial(self):
        self.stick("1-1", "1090", product="2838")
        self.assert_device("1090")

    # 2. Two sticks with the serial.
    def test_two_sticks_with_the_serial_fail_and_name_the_fix(self):
        self.stick("1-1", "1090")
        self.stick("1-2", "1090")
        self.assert_refused("2 sticks on USB have the serial 1090", "rtl_eeprom",
                            "one stick plugged in at a time")

    # 3. A lone stick with another serial.
    def test_a_lone_stick_with_another_serial_is_device_0_with_a_note(self):
        self.stick("1-1", "00000001")
        r = self.assert_device("0")
        self.assertIn("has the serial 00000001, not dongles.adsb's (1090)", r.stdout)

    def test_a_lone_stick_with_no_serial_is_device_0(self):
        self.stick("1-1", None)
        self.assertIn("has the serial (none)", self.assert_device("0").stdout)

    def test_a_null_or_absent_key_and_a_lone_stick_is_device_0(self):
        self.stick("1-1", "1090")
        for d in ("adsb: null", "adsb: Null", "adsb: NULL", "adsb: ~", "adsb:", 'adsb: ""',
                  "other: null"):
            with self.subTest(d):
                self.station(d)
                r = self.assert_device("0")
                self.assertIn("(none configured)", r.stdout)
                self.assertNotIn("not used", r.stderr)

    def test_a_lone_stick_that_is_another_radios_fails(self):
        self.stick("1-1", "978")
        for d in ('uat: "978"', "uat: 978", 'later_radio: "978"'):
            with self.subTest(d):
                self.station('adsb: "1090"', d)
                self.assert_refused("the serial 978", "dongles." + d.split(":")[0])

    def test_another_radios_unquoted_serial_is_read_as_written(self):
        for i, serial in enumerate(("00000001", "00001000")):
            with self.subTest(serial):
                self.stick(f"1-{i}", serial)
                self.station('adsb: "1090"', f"uat: {serial}")
                self.assert_refused(f"the serial {serial}", "dongles.uat")
                subprocess.run(["rm", "-r", self.t / f"usb/1-{i}"], check=True)

    # 4. No match among several.
    def test_no_match_among_two_fails_and_lists_them(self):
        self.stick("1-1", "978")
        self.stick("1-2", "00000001")
        self.assert_refused("1-1 serial 978", "1-2 serial 00000001", "dongles.adsb: 1090")

    def test_a_null_key_with_two_sticks_fails(self):
        self.station("adsb: null")
        self.stick("1-1", "978")
        self.stick("1-2", "1090")
        self.assert_refused("(none configured)")

    def test_a_serial_that_only_ends_or_begins_with_it_is_no_match(self):
        # readsb itself would open either for --device 1090.
        for near in ("21090", "10902"):
            with self.subTest(near):
                self.stick("1-1", near)
                self.assert_device("0")
                (self.t / "work/readsb.default").unlink()
                self.stick("1-2", "978")
                self.assert_refused(f"serial {near}", "serial 978")
                subprocess.run(["rm", "-r", self.t / "usb/1-1", self.t / "usb/1-2"], check=True)

    # 5. No stick.
    def test_no_stick_keeps_or_renders(self):
        for was, dongle, want in ((None, 'adsb: "1090"', "1090"), (None, "adsb: null", "0"),
                                  ("0", 'adsb: "1090"', "0"), ("1090", 'adsb: "1090"', "1090"),
                                  ("978", 'adsb: "1090"', "1090"), ("978", "adsb: null", "0")):
            with self.subTest(was=was, dongle=dongle):
                self.defaults.unlink(missing_ok=True)
                if was is not None:
                    self.installed(was)
                self.station(dongle)
                r = self.assert_device(want)
                self.assertIn("no RTL-SDR on USB", r.stderr)
                self.assertIn("Re-run this step", r.stderr)

    # 6. The configured value.
    def test_valid_serials(self):
        for i, s in enumerate(("1090", "978", "00000001", "00", "ADSB-1.a_b", "123456789")):
            with self.subTest(s):
                self.station(f'adsb: "{s}"')
                self.stick(f"1-{i}", s)
                self.assert_device(s)

    def test_an_unquoted_serial_is_read_as_written(self):
        self.stick("1-1", "978")
        for i, v in enumerate(("1090", "00000001", "00001000")):
            with self.subTest(v):
                self.station(f"adsb: {v}")
                self.stick(f"1-2{i}", v)
                self.assertNotIn("not used", self.assert_device(v).stderr)

    # 4294967296 is 2^32, which readsb's cast to int makes 0.
    INDEX_LIKE = ('"0"', "0", '"1"', '"12"', '"4294967296"')
    UNSAFE = ('"1090 --net"', "'1090\"'", '"$HOME"', '"-1"', '"+1"', '" 1"', '"1090\\nX=1"',
              '"' + "a" * 33 + '"', "[1090]", "{a: 1090}", '"\\e[31m"')

    def assert_unusable(self, r, value):
        self.assertIn("orrect", r.stderr)
        self.assertIn("so it is not used", r.stderr)
        self.assertIn("device index" if value in self.INDEX_LIKE else "dongles.adsb is ",
                      r.stderr)
        self.assertNotIn("\x1b", r.stdout + r.stderr)

    def test_an_unusable_value_and_a_lone_stick_is_device_0(self):
        self.stick("1-1", "00000001")
        for v in self.INDEX_LIKE + self.UNSAFE:
            with self.subTest(v):
                self.station(f"adsb: {v}")
                r = self.assert_device("0")
                self.assert_unusable(r, v)
                self.assertIn("NOTE: the only stick", r.stdout)

    def test_an_unusable_value_and_another_radios_lone_stick_fails(self):
        self.stick("1-1", "978")
        self.station('adsb: "1"', 'uat: "978"')
        self.assert_refused("dongles.uat", "1, not usable as a serial")

    def test_an_unusable_value_and_no_stick_is_device_0(self):
        for v in self.INDEX_LIKE + self.UNSAFE:
            for was in (None, "0", "1090"):
                with self.subTest(v, was=was):
                    self.defaults.unlink(missing_ok=True)
                    if was is not None:
                        self.installed(was)
                    self.station(f"adsb: {v}")
                    self.assert_unusable(self.assert_device("0"), v)

    def test_an_unusable_value_and_two_sticks_fails_and_names_it(self):
        self.stick("1-1", "1")
        self.stick("1-2", "1090")
        for v, named in (('"1"', "1"), ('"1090 --net"', "1090?--net"),
                         ("[1090]", "(a list or mapping)")):
            with self.subTest(v):
                self.station(f"adsb: {v}")
                self.assert_refused(f"dongles.adsb: {named}, not usable as a serial",
                                    "more than one is plugged in")

    def test_a_hostile_stick_serial_is_neither_run_nor_printed_raw(self):
        self.stick("1-1", "$(touch " + str(self.t / "ran") + ")")
        self.stick("1-2", "\x1b[31m`id`")
        r = self.assert_refused("serial ??31m?id?")
        self.assertNotIn("\x1b", r.stdout + r.stderr)
        self.assertFalse((self.t / "ran").exists())

    def test_no_station_yml_fails(self):
        (self.t / "etc/station.yml").unlink()
        self.assert_refused("no station.yml", "could not read dongles.adsb")

    # 7. The order.
    def test_a_refusal_comes_before_anything_is_installed(self):
        self.stick("1-1", "1090")
        r = self.run_bash("install_step")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("reached apt_ensure", r.stdout)
        self.assertIn("reached install_readsb_service", r.stdout)
        self.stick("1-2", "1090")
        r = self.run_bash("install_step")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertNotIn("reached", r.stdout)


class Verify(Harness):
    # 8. Neither reads station.yml: --verify alone judges the installed file.
    def check(self, device, journal):
        (self.t / "etc/station.yml").unlink(missing_ok=True)
        self.installed(device)
        return self.run_bash("eval", "check_selection; check_tuner inv1", FAKE_JOURNAL=journal)

    def test_the_verify_runs_both_checks(self):
        body = function_text(STEP.read_text(), "verify")
        self.assertIn('\n  check_selection\n  check_tuner "$inv0"\n', body)

    def assert_check_fails(self, device, *texts):
        # With the journal's line, and without it.
        for journal in (OPEN.format(0, "1090") + TUNER, ""):
            with self.subTest(journal):
                r = self.check(device, journal)
                self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
                for t in texts + ("run this step without --verify",):
                    self.assertIn(t, r.stderr)

    def test_device_0_with_two_sticks_fails(self):
        self.stick("1-1", "1090")
        self.stick("1-2", "978")
        self.assert_check_fails("0", "must be chosen by its serial", "1-2 serial 978")

    def test_a_selected_serial_on_two_sticks_fails(self):
        self.stick("1-1", "1090")
        self.stick("1-2", "1090")
        self.assert_check_fails("1090", "2 sticks on USB have the serial 1090", "rtl_eeprom")

    def test_a_selected_serial_beside_another_stick_passes(self):
        self.stick("1-1", "1090")
        self.stick("1-2", "978")
        r = self.check("1090", OPEN.format(0, "1090") + TUNER)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_the_selected_serial_passes_at_any_index(self):
        for i in (0, 1, 12):
            with self.subTest(i):
                r = self.check("1090", OPEN.format(i, "1090") + TUNER)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertIn("ok  PASS: readsb opened the stick", r.stdout)
                self.assertIn("serial 1090", r.stdout)
                self.assertIn("EEPROM manufacturer: Realtek | product: RTL2832U", r.stdout)

    def test_another_serial_fails(self):
        for sn in ("978", "21090", "10902", "", "\x1b1090"):
            with self.subTest(sn):
                r = self.check("1090", OPEN.format(0, sn) + TUNER)
                self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
                self.assertIn("not 1090, which", r.stderr)
                self.assertNotIn("\x1b", r.stdout + r.stderr)

    def test_the_last_open_in_the_journal_is_judged(self):
        r = self.check("1090", OPEN.format(0, "978") + OPEN.format(1, "1090") + TUNER)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_a_missing_line_warns(self):
        for journal in ("", TUNER):
            with self.subTest(journal):
                r = self.check("1090", journal)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertIn("which stick readsb opened is not checked", r.stderr)

    def test_device_0_logs_the_serial_opened(self):
        self.stick("1-1", "00000001")
        r = self.check("0", OPEN.format(0, "00000001") + TUNER)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("readsb opened the stick with the serial 00000001", r.stdout)

    def test_not_streaming_names_a_missing_serial(self):
        self.installed("1090")
        self.stick("1-1", "978")
        r = self.run_bash("die_not_streaming", "no data")
        self.assertEqual(r.returncode, 1)
        self.assertIn("No stick on USB has the serial 1090", r.stderr)
        self.stick("1-2", "1090")
        r = self.run_bash("die_not_streaming", "no data")
        self.assertEqual(r.returncode, 1)
        self.assertIn("The stick is on USB", r.stderr)


class RestartReason(Harness):
    # 9. The running readsb is this test's own process, with every other cause of a restart
    # stubbed away, so the stick's serial is the only one left.
    def reason(self, device, journal, **env):
        self.stub("systemctl", f'case "$*" in *MainPID*) echo {os.getpid()} ;; *) echo inv1 ;; esac')
        self.stub("getent", "echo plugdev:x:4242:")
        self.stub("awk", 'echo " 4242"')
        self.installed(device)
        os.utime(self.defaults, (0, 0))
        exe = os.readlink("/proc/self/exe")
        r = self.run_bash(
            "eval", f"READSB_BIN='{exe}' UNIT_FILE=/none/unit DROPIN=/none/dropin; "
            "reason=$(readsb_restart_reason); printf '<%s>' \"$reason\"",
            FAKE_JOURNAL=journal, **env)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return r.stdout

    def test_another_serial_is_a_reason(self):
        for sn, shown in (("21090", "21090"), ("978", "978"), ("\x1b[31m", "??31m")):
            with self.subTest(sn):
                out = self.reason("1090", OPEN.format(0, sn) + TUNER)
                self.assertIn(f"opened the stick with the serial {shown}, not 1090", out)
                self.assertEqual(out.count("\n"), 0)

    def test_no_reason(self):
        for what, device, journal, env in (
                ("match", "1090", OPEN.format(1, "1090") + TUNER, {}),
                ("last open matches", "1090", OPEN.format(0, "978") + OPEN.format(1, "1090"), {}),
                ("device 0", "0", OPEN.format(0, "978") + TUNER, {}),
                ("no line", "1090", TUNER, {}),
                ("empty journal", "1090", "", {}),
                ("unreadable journal", "1090", OPEN.format(0, "978"), {"FAKE_JOURNAL_RC": "1"})):
            with self.subTest(what):
                self.assertEqual(self.reason(device, journal, **env), "<>")


if __name__ == "__main__":
    unittest.main()
