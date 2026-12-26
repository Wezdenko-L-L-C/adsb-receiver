# SPDX-License-Identifier: Apache-2.0
#
# setup/steps/12-uat-decoder.sh: what each value of dongles.uat makes it do, the udev rule, the two
# units, tar1090's two 978 keys, the removal, and the verify's readings of ss and of what the
# dump978 user may open.
#
# The step itself is not run: it needs root, apt, a build and a stick. The test takes every function
# and path of the step, as written, and runs them under setup/lib.sh with set -euo pipefail; what
# installs or builds is replaced by a line saying it was reached. The paths point into a scratch
# directory, sysfs and /dev/bus/usb included, and "root:root" is the test's own user. systemctl,
# udevadm, chown and id are stubs that write each change they are asked for to one log, in order; ps
# and date are stubs that answer truly unless a test sets otherwise.
# Not covered: whether udev, systemd or tar1090 act as the step expects. Needs bash and python3-yaml.

import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
STEP = ROOT / "setup/steps/12-uat-decoder.sh"
URL = "FILE:///run/skyaware978/aircraft.json"
# The 978 part of tar1090's own file at the pin, as on the stationary rig.
TAR1090 = '''# Time in seconds between snapshots in the track history
INTERVAL=8

# Change to yes to enable UAT/978 display in tar1090
ENABLE_978=no
# If running dump978-fa on another computer, modify the IP-address as appropriate.
# The URL needs to point at where you would normally find the skyaware978 webinterface
URL_978="http://127.0.0.1/skyaware978"

INT_978=1
PF_URL="http://127.0.0.1:30053/ajax/aircraft"
COMPRESS_978=""
'''
STUBS = {
    "systemctl": r'''
case $1 in
  show)
    u=${@: -1}; u=${u%.service}
    case $3 in
      ActiveState) cat "$T/state/$u" 2>/dev/null || echo inactive ;;
      MainPID) cat "$T/pid/$u" 2>/dev/null || echo 0 ;;
      NeedDaemonReload) echo no ;;
    esac ;;
  *)
    echo "systemctl $*" >>"$T/calls"
    u=${2:-}; u=${u%.service}
    case $1 in
      start|restart)
        if [[ -n ${START_FAILS:-} && $u != tar1090 ]]; then exit 1; fi
        echo active >"$T/state/$u" ;;
      stop) echo inactive >"$T/state/$u" ;;
      reenable) echo x >"$T/enabled/$u" ;;
      disable) rm -f "$T/enabled/$u" ;;
    esac ;;
esac''',
    # The two listings the step asks for, from the test's files; none is no socket.
    "ss": 'cat "$T/ss$1" 2>/dev/null || true',
    "udevadm": 'echo "udevadm $*" >>"$T/calls"',
    # Only the hand-back of a node names root alone; the installs' chowns are real.
    "chown": r'''
if [[ $1 == -- && $2 == root ]]; then echo "chown $*" >>"$T/calls"; else exec /usr/bin/chown "$@"; fi''',
    "id": r'''
if [[ ${*: -1} != dump978 ]]; then exec /usr/bin/id "$@"; fi
[[ -e $T/uid ]] || exit 1
case $1 in
  -u) cat "$T/uid" ;;
  -g) echo 990 ;;
  -gn) echo "${FAKE_GROUP:-dump978}" ;;
  -G) echo "${FAKE_GIDS:-990}" ;;
  -nG) echo "dump978 (the test's)" ;;
esac''',
    "getent": '[[ -e $T/uid ]] && echo dump978',
    "useradd": 'echo "useradd $*" >>"$T/calls"; echo 990 >"$T/uid"',
    "usermod": 'echo "usermod $*" >>"$T/calls"',
    # ETIMES: how long a process is said to have run. BEHIND: seconds the clock is behind the files'.
    "ps": 'if [[ -n ${ETIMES:-} ]]; then echo "$ETIMES"; else exec /usr/bin/ps "$@"; fi',
    "date": 'if [[ $* == +%s ]]; then echo $(($(/usr/bin/date +%s) - ${BEHIND:-0})); '
            'else exec /usr/bin/date "$@"; fi',
}


class Harness(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.t = t = pathlib.Path(tmp.name).resolve()
        for d in ("usb", "etc", "work", "bin", "state", "pid", "enabled", "nodes/003", "units", "udev"):
            (t / d).mkdir(parents=True)
        for name, body in STUBS.items():
            p = t / "bin" / name
            p.write_text("#!/usr/bin/env bash\n" + body + "\n")
            p.chmod(0o755)
        self.rule, self.default, self.calls = t / "udev/uat.rules", t / "tar1090", t / "calls"
        self.default.write_text(TAR1090)
        (t / "uid").write_text(f"{os.getuid()}\n")
        src = STEP.read_text()
        funcs = re.findall(r"^[a-z_0-9]+\(\) \{\n.*?^\}\n", src, re.M | re.S)
        consts = re.search(r"^DUMP978_REPO=.*?(?=^WORK=)", src, re.M | re.S)
        self.assertGreater(len(funcs), 30, "the step's functions were not found; update this test")
        looks = re.search(r"^STICK_LOOKS=.*\n(?:STICK_.*\n)+", src, re.M)
        self.assertIsNotNone(looks, "verify_sticks's bounds were not found; update this test")
        self.assertIsNotNone(consts, "the step's constants were not found; update this test")
        me = subprocess.run("echo $(id -un):$(id -gn)", shell=True, capture_output=True,
                            text=True, check=True).stdout.strip()
        self.harness = t / "harness.sh"
        self.harness.write_text(
            "set -euo pipefail\n"
            f"source {ROOT / 'setup/lib.sh'}\n"
            + consts.group(0) + looks.group(0) + "".join(funcs).replace("root:root", me) +
            "CHANGED=0 NODE= NODE_FAULT= NODE_OPEN=0 UAT_SERIAL= UAT_WHY= UAT_DEV= READSB_NODE= FLOW_PROBLEM= STICK_DEVS=() STICK_SERIALS=()\n"
            f"ADSB_ETC={t}/etc ADSB_REPO={t}/none USB_DEVICES={t}/usb USB_NODES={t}/nodes\n"
            f"WORK={t}/work UNIT_DIR={t}/units UDEV_RULE={self.rule} TAR1090_DEFAULT={self.default}\n"
            "trusted_dir() { :; }\n"
            'enable_links() { if [[ -e $T/enabled/${1%.service} ]]; then echo link; fi; }\n'
            'enabled_at_etc() { local u=${1##*/}; [[ -e $T/enabled/${u%.service} ]]; }\n'
            'apt_ensure() { echo "reached apt_ensure"; }\n'
            'build_dump978() { echo "reached build_dump978"; eval "${BUILD:-}"; }\n'
            '"$@"\n')

    def station(self, *dongles):
        (self.t / "etc/station.yml").write_text(
            "station:\n  role: stationary\ndongles:\n  vhf: null\n"
            + "".join(f"  {d}\n" for d in dongles))

    def stick(self, dev, serial, devnum):
        d = self.t / "usb" / dev
        d.mkdir()
        for name, text in (("idVendor", "0bda"), ("idProduct", "2832"), ("serial", serial),
                           ("busnum", "3"), ("devnum", str(devnum))):
            (d / name).write_text(text + "\n")
        node = self.t / f"nodes/003/{devnum:03d}"
        node.write_text("")
        return str(node)

    def both_sticks(self):
        self.station('adsb: "1090"', 'uat: "978"')
        return self.stick("3-1", "1090", 4), self.stick("3-2", "978", 5)

    def bash(self, script, **env):
        e = dict(os.environ, PATH=f"{self.t / 'bin'}:{os.environ['PATH']}", T=str(self.t), **env)
        return subprocess.run(["bash", str(self.harness), "eval", script], env=e,
                              capture_output=True, text=True, timeout=60)

    def ok(self, script, **env):
        r = self.bash(script, **env)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return r

    def install(self, **env):
        """install_step, with the account taken as made: its uid here is the test's own."""
        self.calls.write_text("")
        return self.ok("ensure_uat_user() { :; }; choose_uat; install_step", **env)

    def log(self):
        return self.calls.read_text().splitlines() if self.calls.exists() else []

    def running(self, unit, *env, holds=os.devnull):
        """A real process with that environment, and that file open, stands for the unit's main one."""
        with open(holds) as fh:
            p = subprocess.Popen(["/usr/bin/sleep", "120"], stdin=fh,
                                 env=dict(e.split("=", 1) for e in env))
        self.addCleanup(p.wait)
        self.addCleanup(p.kill)
        while pathlib.Path(f"/proc/{p.pid}/cmdline").read_bytes()[:14] != b"/usr/bin/sleep":
            time.sleep(0.01)
        (self.t / "pid" / unit).write_text(f"{p.pid}\n")
        (self.t / "state" / unit).write_text("active\n")
        return p.pid

    def connected(self, program, pid):
        (self.t / "ss-tnpH").write_text(
            f'ESTAB 0 0 127.0.0.1:5000 127.0.0.1:30978 users:(("{program}",pid={pid},fd=5))\n')


class Choice(Harness):
    def choose(self):
        r = self.ok('choose_uat; echo "[$UAT_SERIAL][$UAT_DEV][$UAT_WHY]"')
        return r, r.stdout.splitlines()[-1]

    def assert_none(self, why, warned=True):
        r, got = self.choose()
        self.assertTrue(got.startswith("[][]["), got)
        self.assertIn(why, got)
        self.assertEqual("WARNING" in r.stderr, warned, r.stderr)

    def test_null_and_absent_are_no_978_and_no_warning(self):
        self.stick("3-2", "978", 5)
        for d in ("uat: null", "uat: ~", "uat:", 'uat: ""', 'adsb: "1090"'):
            with self.subTest(d):
                self.station(d)
                self.assert_none("null or absent", warned=False)

    def test_an_unusable_value_is_warned_and_taken_as_null(self):
        self.stick("3-2", "978", 5)
        for v in ('"97 8"', '"978\\", RUN+=\\"/bin/sh"', "'9*'", '"-978"', '"9.78"', f'"{"9" * 33}"',
                  '"978\\n0"', '"$(id)"', "[978]", "{a: 978}"):
            with self.subTest(v):
                self.station('adsb: "1090"', f"uat: {v}")
                self.assert_none("dongles.uat is")

    def test_the_1090_radios_serial_is_refused(self):
        self.stick("3-1", "1090", 4)
        self.station('adsb: "1090"', "uat: 1090")
        self.assert_none("the same serial, 1090")

    def test_a_serial_readsb_would_match_by_its_start_or_end_is_refused(self):
        self.stick("3-1", "1090", 4)
        for v in ("1090-978", "21090", "10901090"):
            with self.subTest(v):
                self.station('adsb: "1090"', f'uat: "{v}"')
                self.assert_none(f"dongles.uat, {v}, starts or ends with dongles.adsb, 1090")

    def test_no_other_serial_is_taken_for_the_1090_ones_start_or_end(self):
        self.stick("3-2", "978", 5)
        # In its middle, the other way round, a pattern that would match as a glob, and none set.
        for uat, adsb in (("210902", '"1090"'), ("978", '"9781"'), ("978", '"9*"'), ("978", '"?78"'),
                          ("978", '""'), ("978", "null"), ("978", "[978]")):
            with self.subTest(uat=uat, adsb=adsb):
                self.station(f"adsb: {adsb}", f'uat: "{uat}"')
                self.assertTrue(self.choose()[1].startswith(f"[{uat}]["))

    def test_a_serial_on_two_sticks_is_refused(self):
        self.both_sticks()
        self.stick("3-3", "978", 6)
        self.assert_none("2 sticks on USB have the 978 serial 978")

    def test_the_stick_is_found_by_its_whole_serial(self):
        self.both_sticks()
        self.stick("3-3", "9781", 6)
        r, got = self.choose()
        self.assertEqual(got, "[978][3-2][]")
        self.assertNotIn("WARNING", r.stderr)

    def test_the_stick_readsb_has_open_is_refused_whatever_dongles_adsb_says(self):
        node_1090, _ = self.both_sticks()
        self.station('adsb: "978"', 'uat: "1090"')
        self.running("readsb", holds=node_1090)
        self.assert_none("names the stick readsb has open, serial 1090")

    def test_readsb_on_its_own_stick_refuses_nothing(self):
        node_1090, _ = self.both_sticks()
        self.running("readsb", holds=node_1090)
        self.assertEqual(self.choose()[1], "[978][3-2][]")

    def test_a_missing_stick_keeps_the_serial_and_warns(self):
        self.station('adsb: "1090"', 'uat: "978"')
        self.stick("3-1", "1090", 4)
        r, got = self.choose()
        self.assertEqual(got, "[978][][]")
        self.assertIn("THE 978 STICK IS NOT PLUGGED IN", r.stderr)

    def test_the_templates_have_the_key_null_and_pass_step_05(self):
        check = re.search(r"^validate_station\(\) \{\n.*?^\}\n",
                          (ROOT / "setup/steps/05-config.sh").read_text(), re.M | re.S).group(0)
        for role in ("stationary", "portable"):
            text = (ROOT / f"config/station.{role}.example.yml").read_text()
            self.assertEqual(len(re.findall(r"^  uat: null$", text, re.M)), 1, role)
            # As shipped, and as an installed file from before the key.
            for body in (text, text.replace("  uat: null\n", "")):
                f = self.t / "etc/station.yml"
                f.write_text(body)
                self.assert_none("null or absent", warned=False)
                r = subprocess.run(["bash", "-c", check + 'validate_station "$1"', "_", str(f)],
                                   capture_output=True, text=True)
                self.assertEqual((r.returncode, r.stdout), (0, role + "\n"), r.stderr)


class NoUat(Harness):
    def test_a_rig_that_never_had_it_is_left_alone(self):
        self.station('adsb: "1090"', "uat: null")
        self.stick("3-1", "1090", 4)
        (self.t / "uid").unlink()
        self.running("tar1090", "ENABLE_978=no", "URL_978=http://127.0.0.1/skyaware978")
        before = self.default.stat()
        r = self.install()
        self.assertNotIn("reached", r.stdout)
        self.assertEqual(self.log(), [])
        after = self.default.stat()
        self.assertEqual((before.st_ino, before.st_mtime_ns), (after.st_ino, after.st_mtime_ns))
        self.assertEqual(list((self.t / "units").iterdir()), [])
        self.assertIn("no 978 on this rig", self.ok("choose_uat; verify").stdout)

    def test_no_tar1090_file_is_no_failure(self):
        self.station("uat: null")
        self.default.unlink()
        self.install()
        self.assertFalse(self.default.exists())

    def test_removal_stops_the_service_then_the_rule_then_gives_the_node_back(self):
        self.both_sticks()
        self.install()
        self.running("tar1090", "ENABLE_978=yes", f"URL_978={URL}")
        self.station('adsb: "1090"', "uat: null")
        r = self.bash("choose_uat; verify")
        self.assertEqual(r.returncode, 1)
        self.assertIn("is active, and there is no 978", r.stderr)
        self.install()
        log = self.log()
        self.assertEqual(log[:5], [
            "systemctl stop skyaware978.service", "systemctl disable skyaware978.service",
            "systemctl stop dump978-fa.service", "systemctl disable dump978-fa.service",
            "udevadm control --reload"])
        self.assertEqual(sorted(log[5:7]), [f"chown -- root {self.t}/nodes/003/00{n}" for n in (4, 5)])
        self.assertEqual(log[7:], ["systemctl restart tar1090.service"])
        self.assertFalse(self.rule.exists())
        self.assertEqual(self.default.read_text(),
                         TAR1090.replace('"http://127.0.0.1/skyaware978"', URL))

    def test_the_stick_readsb_has_open_is_not_chowned_or_triggered(self):
        node_1090, node_978 = self.both_sticks()     # both nodes are "dump978's": its uid is the test's
        self.install()
        self.running("tar1090", "ENABLE_978=no")
        self.running("readsb", holds=node_1090)
        self.station('adsb: "978"', 'uat: "1090"')
        self.install()
        log = self.log()
        self.assertIn("systemctl stop dump978-fa.service", log)
        self.assertIn(f"chown -- root {node_978}", log)
        self.assertFalse([c for c in log if node_1090 in c or c.startswith("udevadm trigger")], log)
        pathlib.Path(node_978).unlink()
        self.assertIn("no 978 on this rig", self.ok("choose_uat; verify").stdout)

    def foreign_unit(self, where="units"):
        (self.t / where).mkdir(exist_ok=True)
        f = self.t / where / "dump978-fa.service"
        f.write_text("[Unit]\nDescription=a package's\n")
        (self.t / "state/dump978-fa").write_text("active\n")
        (self.t / "enabled/dump978-fa").write_text("x\n")

    def test_a_unit_this_step_did_not_write_is_warned_of_and_left_alone(self):
        self.station("uat: null")
        (self.t / "uid").unlink()
        self.running("tar1090", "ENABLE_978=no")
        for where in ("units", "lib"):
            with self.subTest(where):
                self.foreign_unit(where)
                self.install()
                self.assertEqual(self.log(), [])
                r = self.ok("choose_uat; verify")
                self.assertIn("dump978-fa.service this step did not write (state: active, enabled: yes)",
                              r.stderr)
                self.assertNotIn("skyaware978", r.stderr)
                (self.t / "units/dump978-fa.service").unlink(missing_ok=True)

    def test_a_node_dump978_does_not_own_is_not_touched(self):
        self.both_sticks()
        (self.t / "uid").write_text("1\n")
        self.ok("give_back_nodes ''")
        self.assertEqual(self.log(), [])


class Usable(Harness):
    def trigger(self, dev):
        return f"udevadm trigger --action=change --settle {self.t}/usb/{dev}"

    def test_everything_is_set_up_and_a_second_run_changes_nothing(self):
        self.both_sticks()
        r = self.install()
        self.assertIn("reached apt_ensure", r.stdout)
        self.assertIn("reached build_dump978", r.stdout)
        log = self.log()
        self.assertEqual([c for c in log if c.startswith("udevadm trigger")], [self.trigger("3-2")])
        self.assertIn("systemctl start dump978-fa.service", log)
        self.assertIn("systemctl start skyaware978.service", log)
        self.assertIn("systemctl restart tar1090.service", log)
        self.assertNotIn(f"chown -- root {self.t}/nodes/003/005", log)
        self.running("tar1090", "ENABLE_978=yes", f"URL_978={URL}")
        # The hand-back is a stub, so the 1090 node would stay "dump978's" and be given back again.
        (self.t / "nodes/003/004").unlink()
        self.install()
        self.assertEqual(self.log(), [])

    def test_only_the_978_stick_is_ever_triggered(self):
        self.both_sticks()
        (self.t / "uid").write_text("1\n")   # no node is dump978's yet
        self.install()
        self.install()                       # the rule is unchanged, the node still not its own
        self.assertEqual([c for c in self.log() if c.startswith("udevadm")], [self.trigger("3-2")])

    def test_another_serial_stops_dump978_before_the_rule_changes(self):
        old_1090, old_978 = self.both_sticks()
        self.install()
        self.station('adsb: "978"', 'uat: "1090"')
        self.install()
        log = self.log()
        self.assertEqual(log[:4], ["systemctl stop dump978-fa.service", "udevadm control --reload",
                                   self.trigger("3-1"), f"chown -- root {old_978}"])
        self.assertNotIn(f"chown -- root {old_1090}", log)
        self.assertIn('ATTR{serial}=="1090"', self.rule.read_text())

    def test_a_missing_stick_is_set_up_all_the_same_with_no_trigger(self):
        self.station('adsb: "1090"', 'uat: "978"')
        r = self.install()
        self.assertIn("NOT PLUGGED IN", r.stderr)
        log = self.log()
        self.assertFalse([c for c in log if c.startswith("udevadm trigger")])
        for unit in ("dump978-fa", "skyaware978"):
            self.assertTrue((self.t / "enabled" / unit).exists())
            self.assertIn(f"systemctl start {unit}.service", log)
        self.assertIn('ATTR{serial}=="978"', self.rule.read_text())
        # Waiting between its retries, it is left to them.
        (self.t / "state/dump978-fa").write_text("activating\n")
        self.install()
        self.assertFalse([c for c in self.log() if "dump978-fa" in c])

    def test_a_stick_plugged_in_during_the_build_is_triggered_and_kept(self):
        self.both_sticks()
        away = self.t / "away"
        (self.t / "usb/3-2").rename(away)
        r = self.install(BUILD=f"mv {away} {self.t}/usb/3-2")
        self.assertIn("NOT PLUGGED IN", r.stderr)
        self.assertIn(self.trigger("3-2"), self.log())
        self.assertNotIn(f"chown -- root {self.t}/nodes/003/005", self.log())

    def test_a_service_that_does_not_start_is_a_warning(self):
        self.both_sticks()
        for state in ("inactive", "activating", "failed"):
            with self.subTest(state):
                (self.t / "state/dump978-fa").write_text(state + "\n")
                r = self.install(START_FAILS="1")
                self.assertRegex(r.stderr, r"systemctl (re)?start dump978-fa.service failed")
                self.assertIn("systemctl restart tar1090.service", self.log())

    def test_a_stick_with_no_device_number_is_not_triggered_and_no_failure(self):
        self.both_sticks()
        (self.t / "usb/3-2/devnum").unlink()
        self.assertIn("dropped off USB", self.install().stderr)
        self.assertFalse([c for c in self.log() if c.startswith("udevadm trigger")])

    def test_a_stick_pulled_during_the_build_is_no_failure(self):
        self.both_sticks()
        self.install(BUILD=f"mv {self.t}/usb/3-2 {self.t}/away; rm {self.t}/nodes/003/005")
        self.assertFalse([c for c in self.log() if c.startswith("udevadm trigger")])

    def test_the_978_sticks_new_node_is_not_given_back(self):
        # It comes back under another number between the step's look at it and the hand-back.
        self.both_sticks()
        old = self.stick("3-4", "old", 7)
        self.ok("choose_uat; echo 6 >$T/usb/3-2/devnum; : >$T/nodes/003/006; "
                "give_back_nodes $T/nodes/003/005")
        chowned = [x for x in self.log() if x.startswith("chown")]
        self.assertIn(f"chown -- root {old}", chowned)
        self.assertEqual([x for x in chowned if x.endswith("/006")], [])

    def test_a_stick_readsb_took_during_the_build_is_left_to_it(self):
        _, node_978 = self.both_sticks()
        pid = self.running("other", holds=node_978)
        self.install(BUILD=f"echo {pid} >{self.t}/pid/readsb")
        self.assertFalse([c for c in self.log() if node_978 in c or c.startswith("udevadm trigger")])
        self.assertFalse(self.rule.exists())
        self.assertEqual(list((self.t / "units").iterdir()), [])

    def restarts(self, unit):
        self.calls.write_text("")
        self.ok(f"restart_reason() {{ :; }}; choose_uat; start_or_restart {unit}.service x 0")
        return self.log()

    def test_an_active_dump978_that_does_not_hold_the_stick_is_restarted(self):
        _, node_978 = self.both_sticks()
        self.running("dump978-fa")
        self.assertEqual(self.restarts("dump978-fa"), ["systemctl restart dump978-fa.service"])
        self.running("dump978-fa", holds=node_978)
        self.assertEqual(self.restarts("dump978-fa"), [])

    def test_with_the_stick_out_an_active_dump978_is_left_alone(self):
        self.station('adsb: "1090"', 'uat: "978"')
        self.running("dump978-fa")
        self.assertEqual(self.restarts("dump978-fa"), [])

    def test_an_active_skyaware978_that_is_not_connected_is_restarted(self):
        self.both_sticks()
        pid = self.running("skyaware978")
        self.assertEqual(self.restarts("skyaware978"), ["systemctl restart skyaware978.service"])
        self.connected("skyaware978", pid)
        self.assertEqual(self.restarts("skyaware978"), [])

    def test_a_waiting_dump978_is_started_at_once_when_the_stick_is_in(self):
        self.both_sticks()
        self.install()
        (self.t / "state/dump978-fa").write_text("activating\n")
        self.install()
        self.assertIn("systemctl restart dump978-fa.service", self.log())

    def test_the_udev_rule(self):
        self.both_sticks()
        self.install()
        rules = [line for line in self.rule.read_text().splitlines() if not line.startswith("#")]
        self.assertEqual(rules, [
            'SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="0bda", '
            'ATTR{idProduct}=="2832|2838", ATTR{serial}=="978", OWNER="dump978"'])

    def test_nothing_is_rendered_from_an_unusable_serial(self):
        for f in ("render_udev_rule", "render_units"):
            r = self.bash(f"UAT_SERIAL='9 78'; {f}")
            self.assertEqual(r.returncode, 1)
            self.assertIn("without a usable serial", r.stderr)
        self.assertEqual(list((self.t / "work").iterdir()), [])


class Stale(Harness):
    """A running program judged by its unit file's time, in the install and in the verify."""
    UNITS = {"dump978-fa": "dump978-fa.service", "skyaware978": "skyaware978.service"}
    # No supplementary groups, unless a test says otherwise: the stand-ins have the test user's.
    SCRIPT = ('BIN_DIR=$T/programs; awk() { echo "${GROUPS_READ:-}"; }; sleep() { :; }; as_user() { :; }\n'
              'systemctl() { case $* in *" User "*) echo tar1090 ;; *) command systemctl "$@" ;; esac; }\n')

    def setUp(self):
        super().setUp()
        (self.t / "programs").mkdir()
        for name, unit in self.UNITS.items():
            program = self.t / "programs" / name
            shutil.copy(shutil.which("bash"), program)
            p = subprocess.Popen([program, "-c", "read -r x"], stdin=subprocess.PIPE)
            self.addCleanup(p.stdin.close)
            self.addCleanup(p.wait)
            self.addCleanup(p.kill)
            (self.t / "pid" / name).write_text(f"{p.pid}\n")
            (self.t / "state" / name).write_text("active\n")
        self.restarted()
        for unit in self.UNITS.values():
            self.dated(unit, 5000)

    def dated(self, unit, ago):
        os.utime(self.t / "units" / unit, (time.time() - ago,) * 2)

    def mtime(self, unit):
        return int((self.t / "units" / unit).stat().st_mtime)

    def restarted(self, script="", **env):
        """What install_units restarts. The date stub's clock is BEHIND the files' by that many seconds."""
        self.calls.write_text("")
        self.ok(self.SCRIPT + script + "UAT_SERIAL=978; install_units", **env)
        return [c for c in self.log() if " restart " in c]

    def verified(self, **env):
        return self.bash(self.SCRIPT + "verify_programs", **env)

    def test_a_unit_newer_than_the_process_restarts_it_and_fails_the_verify(self):
        self.assertEqual(self.restarted(ETIMES="1000"), [])
        self.assertEqual(self.verified(ETIMES="1000").returncode, 0)
        for unit in self.UNITS.values():
            with self.subTest(unit):
                self.dated(unit, 500)
                self.assertEqual(self.restarted(ETIMES="1000"), [f"systemctl restart {unit}"])
                r = self.verified(ETIMES="1000")
                self.assertEqual(r.returncode, 1, r.stdout)
                self.assertIn(f"{unit} changed after", r.stderr)
                self.dated(unit, 5000)

    def test_a_unit_dated_ahead_of_the_clock_is_dated_now_and_restarted_once(self):
        for unit in self.UNITS.values():
            with self.subTest(unit):
                self.dated(unit, -3600)
                began = int(time.time())
                self.assertEqual(self.restarted(ETIMES="1000"), [f"systemctl restart {unit}"])
                self.assertIn("systemctl daemon-reload", self.log())
                self.assertTrue(began <= self.mtime(unit) <= time.time(), self.mtime(unit) - began)
                # The process that restart gave, 5 s on.
                later = {"BEHIND": "-5", "ETIMES": "5"}
                self.assertEqual(self.restarted(**later), [])
                self.assertEqual(self.log(), [])
                self.assertEqual(self.verified(**later).returncode, 0)
                self.dated(unit, 5000)

    def test_a_unit_changed_just_before_the_clock_steps_back_is_applied(self):
        for unit in self.UNITS.values():
            with self.subTest(unit):
                (self.t / "units" / unit).write_text("an older unit\n")
                self.dated(unit, 5000)
                step_back = ('systemctl() { if [[ $1 == daemon-reload ]]; then export BEHIND=3600; fi; '
                             'command systemctl "$@"; }\n')
                self.assertEqual(self.restarted(step_back, ETIMES="1000"), [f"systemctl restart {unit}"])
                # Its time is ahead of the clock now, which the verify leaves.
                self.assertEqual(self.verified(BEHIND="3600", ETIMES="1").returncode, 0)
                self.dated(unit, 5000)

    def test_a_time_the_clock_passes_before_the_verify_does_not_fail_it(self):
        for unit in self.UNITS.values():
            with self.subTest(unit):
                self.dated(unit, -30)
                restarted = self.restarted(ETIMES="1000")
                # A minute on: the process that run left.
                r = self.verified(BEHIND="-60", ETIMES="60" if restarted else "1060")
                self.assertEqual((r.returncode, r.stderr), (0, ""))
                self.assertEqual(restarted, [f"systemctl restart {unit}"])
                self.dated(unit, 5000)

    def test_a_unit_dated_this_second_is_not_ahead_and_a_start_in_it_is_not_older(self):
        # The clock is stopped, at the unit's time.
        stopped = 'date() { if [[ $* == +%s ]]; then echo 1800000000; else command date "$@"; fi; }; '
        for unit in self.UNITS.values():
            with self.subTest(unit):
                os.utime(self.t / "units" / unit, (1800000000,) * 2)
                other = next(u for u in self.UNITS.values() if u != unit)
                os.utime(self.t / "units" / other, (1700000000,) * 2)
                self.assertEqual(self.restarted(stopped, ETIMES="1"), [f"systemctl restart {unit}"])
                self.assertEqual(self.restarted(stopped, ETIMES="0"), [])
                self.assertEqual(self.bash(self.SCRIPT + stopped + "verify_programs", ETIMES="0").returncode, 0)
                self.assertEqual(self.mtime(unit), 1800000000)

    def test_the_verify_alone_skips_a_time_ahead_and_leaves_it(self):
        tail = "choose_uat\nif ((VERIFY_ONLY == 0))" + STEP.read_text().split("\nchoose_uat\nif ((VERIFY_ONLY == 0))")[1]
        for unit in self.UNITS.values():
            with self.subTest(unit):
                self.dated(unit, -3600)
                before = (self.t / "units" / unit).stat()
                self.calls.write_text("")
                r = self.bash(self.SCRIPT + "choose_uat() { UAT_SERIAL=978; }; verify() { verify_programs; }\n"
                              "VERIFY_ONLY=1\n" + tail, ETIMES="1000")
                self.assertEqual((r.returncode, r.stderr), (0, ""))
                after = (self.t / "units" / unit).stat()
                self.assertEqual((before.st_ino, before.st_mtime_ns), (after.st_ino, after.st_mtime_ns))
                self.assertEqual(self.log(), [])
                self.dated(unit, 5000)

    def test_a_unit_dated_ahead_of_the_clock_hides_no_other_reason(self):
        self.dated("dump978-fa.service", -3600)
        self.assertIn("supplementary groups", self.verified(GROUPS_READ=" 990 46").stderr)
        (self.t / "programs/dump978-fa").unlink()
        self.assertIn("not the installed", self.verified().stderr)


class Units(Harness):
    def directives(self, name):
        self.ok("UAT_SERIAL=978; render_units")
        return [line for line in (self.t / "work" / name).read_text().splitlines()
                if line and not line.startswith("#")]

    def assert_none_start(self, directives, *prefixes):
        self.assertEqual([d for d in directives if d.startswith(prefixes)], [])

    def test_dump978(self):
        d = self.directives("dump978-fa.service")
        for want in ("ExecStart=/usr/local/bin/dump978-fa --sdr driver=rtlsdr,serial=978 --format CS8 "
                     "--raw-port 127.0.0.1:30978", "User=dump978", "Restart=always", "RestartSteps=5",
                     "RestartMaxDelaySec=2min", "StartLimitIntervalSec=0", "SuccessExitStatus=1",
                     "RestrictAddressFamilies=AF_INET AF_UNIX AF_NETLINK", "DevicePolicy=closed",
                     "DeviceAllow=char-usb_device rw", "LogRateLimitIntervalSec=5min",
                     "LogRateLimitBurst=60"):
            self.assertIn(want, d)
        self.assert_none_start(d, "After=", "SupplementaryGroups=", "PrivateDevices=")

    def test_skyaware978(self):
        d = self.directives("skyaware978.service")
        for want in ("ExecStart=/usr/local/bin/skyaware978 --connect 127.0.0.1:30978 "
                     "--reconnect-interval 30 --json-dir /run/skyaware978", "After=dump978-fa.service", "DynamicUser=yes",
                     "PrivateDevices=yes", "RuntimeDirectory=skyaware978", "RuntimeDirectoryMode=0755",
                     "Restart=always", "RestartSec=15", "RestartSteps=5", "RestartMaxDelaySec=2min",
                     "StartLimitIntervalSec=0", "LogRateLimitIntervalSec=5min", "LogRateLimitBurst=20",
                     "RestrictAddressFamilies=AF_INET AF_UNIX"):
            self.assertIn(want, d)
        self.assert_none_start(d, "BindsTo=", "PartOf=", "RuntimeDirectoryPreserve=")

    def test_both_have_the_sandbox_and_neither_a_memory_cap(self):
        for name in ("dump978-fa.service", "skyaware978.service"):
            d = self.directives(name)
            for want in ("OOMScoreAdjust=500", "NoNewPrivileges=yes", "CapabilityBoundingSet=",
                         "ProtectSystem=strict", "ProtectHome=yes", "PrivateTmp=yes",
                         "ProtectKernelTunables=yes", "ProtectKernelModules=yes", "ProtectKernelLogs=yes",
                         "ProtectControlGroups=yes", "ProtectClock=yes", "RestrictNamespaces=yes",
                         "RestrictRealtime=yes", "RestrictSUIDSGID=yes", "LockPersonality=yes",
                         "MemoryDenyWriteExecute=yes", "SystemCallArchitectures=native",
                         "SystemCallFilter=@system-service", "IPAddressDeny=any",
                         "IPAddressAllow=localhost"):
                self.assertEqual(d.count(want), 1, f"{name}: {want}")
            self.assert_none_start(d, "MemoryMax=")
            self.assertFalse([x for x in d if "--lat" in x or "--lon" in x])


class Tar1090(Harness):
    def set(self, value):
        self.calls.write_text("")
        self.ok(f"set_tar1090 {value}")
        return self.log()

    def test_two_lines_change_and_no_other_byte(self):
        self.set("yes")
        self.assertEqual(self.default.read_text(),
                         TAR1090.replace("ENABLE_978=no", "ENABLE_978=yes")
                         .replace('URL_978="http://127.0.0.1/skyaware978"', f"URL_978={URL}"))

    def test_a_restart_only_when_tar1090_runs_on_other_values(self):
        self.running("tar1090", "ENABLE_978=no", "URL_978=http://127.0.0.1/skyaware978")
        self.assertEqual(self.set("yes"), ["systemctl restart tar1090.service"])
        # A run killed before its restart: the file is right, the process is not.
        self.assertEqual(self.set("yes"), ["systemctl restart tar1090.service"])
        self.running("tar1090", "ENABLE_978=yes", f"URL_978={URL}")
        ino = self.default.stat().st_ino
        self.assertEqual(self.set("yes"), [])
        self.assertEqual(self.default.stat().st_ino, ino)

    def test_missing_keys_are_added_for_yes_and_not_for_no(self):
        for body in ("INTERVAL=8", "INTERVAL=8\n"):
            self.default.write_text(body)
            self.set("no")
            self.assertEqual(self.default.read_text(), body)
            self.set("yes")
            self.assertEqual(self.default.read_text(), f"INTERVAL=8\nENABLE_978=yes\nURL_978={URL}\n")

    def test_a_repeated_key_and_a_comment(self):
        self.default.write_bytes(b"#ENABLE_978=no\nENABLE_978=no\nX=\xff\n ENABLE_978 = no\nURL_978=a\n")
        self.set("yes")
        self.assertEqual(self.default.read_bytes(),
                         b"#ENABLE_978=no\nENABLE_978=yes\nX=\xff\nENABLE_978=yes\nURL_978="
                         + URL.encode() + b"\n")

    def test_the_mode_is_kept(self):
        self.default.chmod(0o640)
        self.set("yes")
        self.assertEqual(self.default.stat().st_mode & 0o777, 0o640)

    def test_yes_with_no_file_fails_and_names_step_10(self):
        self.default.unlink()
        r = self.bash("set_tar1090 yes")
        self.assertEqual(r.returncode, 1)
        self.assertIn("10-decoder.sh", r.stderr)


class User(Harness):
    def test_it_is_made_a_system_user_of_its_own(self):
        (self.t / "uid").unlink()
        self.ok("ensure_uat_user")
        self.assertEqual(len(self.log()), 1)
        self.assertIn("useradd --system --user-group", self.log()[0])

    def test_supplementary_groups_are_taken_away(self):
        (self.t / "uid").write_text("990\n")
        self.ok("ensure_uat_user")
        self.assertEqual(self.log(), [])
        self.ok("ensure_uat_user", FAKE_GIDS="990 46")
        self.assertEqual(self.log(), ["usermod -G  dump978"])

    def test_a_persons_account_or_plugdev_as_primary_is_refused(self):
        (self.t / "uid").write_text("1000\n")
        self.assertIn("not a system user", self.bash("ensure_uat_user").stderr)
        (self.t / "uid").write_text("990\n")
        self.assertIn("plugdev", self.bash("ensure_uat_user", FAKE_GROUP="plugdev").stderr)


class Build(Harness):
    def version(self, first_line):
        d = self.t / "src/debian"
        d.mkdir(parents=True, exist_ok=True)
        (d / "changelog").write_text(first_line + "\n\n  * dump978-fa (9.9) stable; not the first line\n")
        return self.bash(f"DUMP978_SRC={self.t}/src; source_version")

    def test_the_version_comes_from_the_checkout(self):
        r = self.version("dump978-fa (11.1) stable; urgency=medium")
        self.assertEqual((r.returncode, r.stdout), (0, "v11.1\n"))
        for bad in ("dump978-fa ($(id)) stable", "other (11.1) stable", ""):
            self.assertEqual(self.version(bad).returncode, 1, bad)

    def test_the_pin_is_one_line_with_a_full_commit(self):
        lines = [x for x in STEP.read_text().splitlines() if x.startswith("DUMP978_PIN=")]
        self.assertEqual(len(lines), 1)
        self.assertRegex(lines[0], r"^DUMP978_PIN=[0-9a-f]{40} +# v[0-9.]+$")

    def test_a_replaced_program_is_not_current(self):
        self.ok(f"BIN_DIR={self.t}/built DUMP978_STAMP={self.t}/stamp; mkdir $BIN_DIR\n"
                "printf a >$BIN_DIR/dump978-fa; printf b >$BIN_DIR/skyaware978; chmod +x $BIN_DIR/*\n"
                '{ echo "sha $DUMP978_PIN"; echo "recipe $DUMP978_RECIPE"\n'
                '  for b in "${DUMP978_TARGETS[@]}"; do echo "sha256-$b $(sha256_of $BIN_DIR/$b)"; done\n'
                "} >$DUMP978_STAMP\n"
                "dump978_is_current || die 'not current'\n"
                "printf c >$BIN_DIR/skyaware978\n"
                "! dump978_is_current || die 'still current'")


class Verify(Harness):
    def test_the_port_reading(self):
        ss = ("LISTEN 0 4096 127.0.0.1:30978 0.0.0.0:*\nLISTEN 0 5 0.0.0.0:130978 0.0.0.0:*\n"
              "LISTEN 0 5 [::]:80 [::]:*\n")
        self.assertEqual(self.ok(f"listeners_on_uat_port '{ss}'").stdout, "127.0.0.1:30978\n")
        self.assertEqual(self.ok(f"listeners_on_uat_port '{ss}LISTEN 0 5 *:30978 *:*'").stdout,
                         "127.0.0.1:30978\n*:30978\n")

    def test_a_readsb_connection_to_the_port_is_seen(self):
        sky = 'ESTAB 0 0 127.0.0.1:5000 127.0.0.1:30978 users:(("skyaware978",pid=77,fd=5))\n'
        gps = 'ESTAB 0 0 127.0.0.1:5001 127.0.0.1:2947 users:(("readsb",pid=7,fd=5))\n'
        bad = 'ESTAB 0 0 127.0.0.1:5002 127.0.0.1:30978 users:(("{}",pid={},fd=9))\n'
        self.assertEqual(self.ok(f"connections_to_uat_port '{sky}{gps}' readsb 7").stdout, "")
        for name, pid in (("readsb", 8), ("other", 7)):
            self.assertIn("5002", self.ok(
                f"connections_to_uat_port '{sky}{bad.format(name, pid)}' readsb 7").stdout)

    def apart(self, *lines, readsb="7", feed="8", then=None):
        """verify_readsb_apart with these holders of connections to dump978's port, one line each."""
        (self.t / "pid/readsb").write_text(f"{readsb}\n")
        (self.t / "pid/adsb-feed-adsblol").write_text(f"{feed}\n")
        (self.t / "ss-tnpH").write_text("".join(
            f"ESTAB 0 0 127.0.0.1:500{i} 127.0.0.1:30978 users:({users})\n" for i, users in enumerate(lines)))
        # then: the feed's PID once ss has been read.
        ss = f'ss() {{ command ss "$@"; echo {then} >"$T/pid/adsb-feed-adsblol"; }}; ' if then else ""
        return self.bash(ss + "READSB_DEFAULT=/dev/null; verify_readsb_apart")

    def test_the_feeds_readsb_may_read_the_port(self):
        # PIDs above the kernel's limit, so that no real process's command line is read.
        sky, feed = '("skyaware978",pid=5000077,fd=5)', '("readsb",pid=5000008,fd=5)'
        for then in (None, "5000009"):
            with self.subTest(then):
                r = self.apart(sky, feed, readsb="5000007", feed="5000008", then=then)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertIn("the recording readsb has no 978 input", r.stdout)
        # It was restarted as ss looked: the PID after is the one ss saw.
        r = self.apart(feed, readsb="5000007", feed="5000006", then="5000008")
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_the_recorder_is_refused_while_the_feed_reads_the_port(self):
        feed, rec = '("readsb",pid=5000008,fd=5)', '("readsb",pid=5000007,fd=9)'
        renamed, stray = '("other",pid=5000007,fd=9)', '("readsb",pid=5000080,fd=9)'
        for lines, pids in (((feed, rec), {}), ((rec, feed), {}), ((feed, renamed), {}),
                            ((f"{feed},{rec}",), {}), ((feed, stray), {}),
                            # No main process of readsb's, or none of the feed's, is known.
                            ((feed, rec), {"readsb": "0"}), ((feed,), {"feed": "0"}), ((feed,), {"feed": ""}),
                            # One PID given for both is the recorder's.
                            ((rec,), {"feed": "5000007"})):
            with self.subTest(lines=lines, pids=pids):
                r = self.apart(*lines, **{"readsb": "5000007", "feed": "5000008", **pids})
                self.assertEqual(r.returncode, 1, r.stdout)
                self.assertIn("is connected to port 30978", r.stderr)

    def test_a_recorder_started_with_uat_in_is_refused_while_the_feed_reads_the_port(self):
        p = subprocess.Popen(["/usr/bin/python3", "-c", "import time; time.sleep(120)", "uat_in"])
        self.addCleanup(p.wait)
        self.addCleanup(p.kill)
        while b"uat_in" not in pathlib.Path(f"/proc/{p.pid}/cmdline").read_bytes():
            time.sleep(0.01)
        r = self.apart('("readsb",pid=5000008,fd=5)', readsb=str(p.pid), feed="5000008")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("was started with uat_in", r.stderr)

    def test_uat_in_in_readsbs_file_fails(self):
        f = self.t / "readsb"
        f.write_text('NET_OPTIONS="--net-connector 127.0.0.1,30978,uat_in"\n')
        r = self.bash(f"READSB_DEFAULT={f}; verify_readsb_apart")
        self.assertEqual(r.returncode, 1)
        self.assertIn("has uat_in", r.stderr)
        self.assertNotIn("NET_OPTIONS", r.stdout + r.stderr)

    # as_user stands for the kernel's answer: the nodes named in $MAY are open to dump978.
    AS_USER = ('as_user() { shift; case $* in */003/*) for n in $MAY; do '
               'if [[ $* == *"$n"* ]]; then return 0; fi; done; return 1 ;; esac; }\n')

    def sticks(self, may, owner):
        st = (f'stat() {{ case "${{*: -1}}" in *005) echo "{owner}:plugdev 660";; '
              '*) echo "root:plugdev 660";; esac; }\n')
        return self.bash("sleep() { :; }\n" + self.AS_USER + st + "choose_uat; verify_sticks", MAY=may)

    def moving(self, on_sleep, before="", owner="dump978", may="003/005 003/006"):
        """verify_sticks while USB changes: on_sleep runs in place of the wait numbered $waits, and before
        runs between the scan and the check. Node 005 is owned by owner, 006 and up by dump978."""
        st = (f'stat() {{ command stat "$@" >/dev/null || return 1; case "${{*: -1}}" in '
              f'*004) echo "root:plugdev 660";; *005) echo "{owner}:plugdev 660";; '
              '*) echo "dump978:plugdev 660";; esac; }\n')
        # usb <dev> <serial> <devnum>: the stick is in, under that number. out <dev>: it is not.
        usb = ('usb() { mkdir -p "$T/usb/$1"; local k; for k in idVendor:0bda idProduct:2832 '
               'serial:$2 busnum:3 devnum:$3; do echo "${k#*:}" >"$T/usb/$1/${k%%:*}"; done; '
               ': >"$T/nodes/003/00$3"; }\n'
               'out() { rm -f "$T/nodes/003/00$(cat "$T/usb/$1/devnum")"; rm -r "$T/usb/$1"; }\n')
        return self.bash(usb + self.AS_USER + st + f"waits=0; sleep() {{ waits=$((waits + 1)); {on_sleep}; }}\n"
                         f'choose_uat; {before}\nverify_sticks; echo "[$UAT_DEV][$waits]"', MAY=may)

    def test_a_978_stick_that_leaves_is_taken_as_unplugged(self):
        self.both_sticks()
        r = self.moving(":", before="out 3-2")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stdout.splitlines()[-1], "[][3]")   # the fault, then three looks without it
        self.assertNotIn("WARNING", r.stderr)

    def test_a_978_stick_that_comes_back_under_another_number_is_judged_there(self):
        self.both_sticks()
        r = self.moving("usb 3-2 978 6", before="out 3-2")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stdout.splitlines()[-1], "[3-2][1]")
        self.assertIn("nodes/003/006 is dump978", r.stdout)

    def test_an_owner_udev_sets_a_moment_later_is_waited_for(self):
        self.both_sticks()
        r = self.moving('if ((waits == 3)); then stat() { echo "dump978:plugdev 660"; }; fi', owner="root")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stdout.splitlines()[-1], "[3-2][3]")

    def test_another_stick_that_leaves_is_skipped(self):
        self.both_sticks()
        r = self.moving(":", before="out 3-1")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stdout.splitlines()[-1], "[3-2][1]")
        self.assertIn("the stick 3-1 left USB during the check", r.stdout)

    def test_another_stick_that_was_open_and_leaves_is_a_warning_and_no_pass(self):
        self.both_sticks()
        r = self.moving("out 3-1", may="003/004 003/005")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stdout.splitlines()[-1], "[3-2][1]")
        self.assertIn("A STICK LEFT USB", r.stderr)
        self.assertIn("could take the 1090 stick", r.stderr)
        self.assertNotIn("may open no stick but", r.stdout)

    def test_another_stick_that_was_open_and_is_then_refused_passes(self):
        self.both_sticks()
        r = self.moving("MAY=003/005", may="003/004 003/005")
        self.assertEqual((r.returncode, r.stderr), (0, ""), r.stdout)
        self.assertIn("may open no stick but", r.stdout)

    def test_a_978_stick_that_never_settles_warns(self):
        self.both_sticks()
        r = self.moving("if ((waits % 2)); then usb 3-2 978 5; else out 3-2; fi", before="out 3-2", owner="root")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stdout.splitlines()[-1], "[3-2][9]")
        self.assertIn("KEEPS DROPPING OFF USB", r.stderr)

    def test_a_1090_stick_left_open_fails_however_the_978_one_moves(self):
        self.both_sticks()
        r = self.moving("if ((waits % 2)); then usb 3-2 978 5; else out 3-2; fi", before="out 3-2",
                        may="003/004 003/005")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("could take the 1090 stick", r.stderr)

    def test_the_sticks_nodes(self):
        self.both_sticks()
        r = self.sticks("003/005", "dump978")
        self.assertEqual(r.returncode, 0, r.stderr)
        for may, owner, text in (("003/005", "root", "owned by root"),
                                 ("", "dump978", "still may not open it"),
                                 ("003/005 003/004", "dump978", "could take the 1090 stick")):
            with self.subTest(text):
                r = self.sticks(may, owner)
                self.assertEqual(r.returncode, 1, r.stdout)
                self.assertIn(text, r.stderr)

    def test_a_user_no_command_runs_as_is_not_a_refusal(self):
        self.both_sticks()
        r = self.bash("sleep() { echo waited; }; as_user() { return 1; }; choose_uat; verify_sticks")
        self.assertNotIn("waited", r.stdout)
        self.assertEqual(r.returncode, 1)
        self.assertIn("could not run a command as", r.stderr)

    def test_who_holds_a_node(self):
        f = self.t / "nodes/003/009"
        with open(f, "w"):
            self.assertEqual(self.ok(f"node_holders {f}").stdout, f"{os.getpid()} ")
        self.assertEqual(self.ok(f"node_holders {f}").stdout, "")

    def flow(self):
        """verify_flow with no waiting, and the two JSON files taken as advancing."""
        return self.ok("sleep() { :; }; show_journal() { :; }; wait_advancing() { :; }\n"
                       'choose_uat; if verify_flow; then echo flows; else echo "[$FLOW_PROBLEM]"; fi'
                       ).stdout.splitlines()[-1]

    def test_the_flow_is_the_node_the_port_and_a_connected_skyaware978(self):
        _, node_978 = self.both_sticks()
        self.running("dump978-fa")
        (self.t / "ss-ltnH").write_text("LISTEN 0 4096 127.0.0.1:30978 0.0.0.0:*\n")
        got = self.flow()
        self.assertIn("is not the one process holding the 978 stick", got)
        self.assertNotIn("nothing listens", got)
        self.running("dump978-fa", holds=node_978)
        # Its file advances without a connection, so the file is not enough.
        pid = self.running("skyaware978")
        self.assertIn("skyaware978.service is not connected to port 30978", self.flow())
        self.connected("skyaware978", pid)
        self.assertEqual(self.flow(), "flows")

    # The verify as written, but for what needs the build, systemd's own readings or another user.
    # FragmentPath is the unit's file in /etc; the rest of systemctl is the stub's.
    VERIFY = ("sleep() { :; }; show_journal() { :; }; json_now() { cat \"$1\" 2>/dev/null || true; }\n"
              "dump978_is_current() { :; }; stamp_field() { echo v; }; verify_units() { :; }\n"
              "tar1090_current() { :; }; READSB_DEFAULT=/dev/null; ensure_uat_user() { :; }\n"
              "systemctl() { case $* in *FragmentPath*) echo \"$UNIT_DIR/${*: -1}\" ;; "
              "*User*) echo tar1090 ;; *) command systemctl \"$@\" ;; esac; }\n"
              "UAT_JSON_DIR=$T/json TAR1090_RUN=$T/json\n")

    def whole(self, script, owner="dump978", may="003/005"):
        st = (f'stat() {{ case "$*" in "-c %U:%G %a -- "*005) echo "{owner}:plugdev 660";; '
              '"-c %U:%G %a -- "*/nodes/*) echo "root:plugdev 660";; *) command stat "$@";; esac; }\n')
        (self.t / "uid").write_text(f"{os.getuid()}\n")
        # READSB_DEFAULT must be readable and without uat_in: /dev/null is both.
        return self.bash(self.AS_USER + st + self.VERIFY + script, MAY=may, FAKE_GIDS="990")

    def test_a_stick_that_is_in_with_its_service_dead_warns_and_passes(self):
        self.both_sticks()
        r = self.whole("choose_uat; install_step; verify", owner="dump978")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        warned = [x for x in r.stderr.splitlines() if "WARNING" in x]
        self.assertEqual(len(warned), 1, r.stderr)
        for text in ("NOT FLOWING", "is not the one process holding the 978 stick",
                     "nothing listens on port 30978", "skyaware978.service is not connected",
                     "aircraft.json is not advancing", "978.json, is not advancing"):
            self.assertIn(text, warned[0])

    def test_a_wrong_owner_or_an_open_1090_stick_still_fails(self):
        self.both_sticks()
        for owner, may, text in (("root", "003/005", "owned by root"),
                                 ("dump978", "003/005 003/004", "could take the 1090 stick")):
            with self.subTest(text):
                r = self.whole("choose_uat; install_step; verify", owner=owner, may=may)
                self.assertEqual(r.returncode, 1, r.stdout)
                self.assertIn(text, r.stderr)

    def test_with_978_not_flowing_a_port_beyond_loopback_still_fails(self):
        self.both_sticks()
        (self.t / "ss-ltnH").write_text("LISTEN 0 5 0.0.0.0:30978 0.0.0.0:*\n")
        r = self.whole("choose_uat; install_step; verify")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("NOT FLOWING", r.stderr)
        self.assertIn("listens on more than 127.0.0.1", r.stderr)

    def test_the_verify_looks_for_the_stick_itself(self):
        self.both_sticks()
        go, back = (f"mv {self.t}/{a} {self.t}/{b}; " for a, b in (("usb/3-2", "away"), ("away", "usb/3-2")))
        flow = "verify_flow() { echo flow-checked; }; "
        r = self.whole(flow + "choose_uat; install_step; " + go + "verify")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("RECEIVES NOTHING", r.stderr)
        self.assertNotIn("flow-checked", r.stdout)
        r = self.whole(flow + "choose_uat; install_step; " + back + "verify")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("flow-checked", r.stdout)

    def test_the_port_is_open_to_this_machine_alone(self):
        listing = self.t / "ss-ltnH"
        for text, rc in (("", 0), ("LISTEN 0 5 127.0.0.1:30978 0.0.0.0:*\n", 0),
                         ("LISTEN 0 5 0.0.0.0:30978 0.0.0.0:*\n", 1)):
            listing.write_text(text)
            self.assertEqual(self.bash("verify_loopback").returncode, rc, text)

    def test_advancing(self):
        f = self.t / "a.json"
        f.write_text('{"now": 5.0}')
        self.assertEqual(self.bash(f"wait_advancing {f} 2").returncode, 1)
        self.ok(f"(sleep 1.5; echo '{{\"now\": 6.5}}' >{f}) & wait_advancing {f} 10")


if __name__ == "__main__":
    unittest.main()
