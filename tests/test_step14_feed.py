# SPDX-License-Identifier: Apache-2.0
#
# setup/steps/14-feed-adsblol.sh: feeders.adsblol.enabled, off unless true on either role; what
# turning the feed on, off and on again installs, starts, stops and removes; the feeder UUID made
# once and then kept; the unit's render, which must send no position; the verify in each state; a
# unit or UUID file dated ahead of the clock, which the install dates now, with one restart; and
# which faults only warn (a feed that does not work or is stale, a setting that cannot be used) and
# which fail. And 978: what dongles.uat adds to the unit, when, and that dump978-fa being down is
# never a fault.
#
# The step itself is not run: it needs root and systemd. The test takes every function and constant
# of the step, as written, and runs them under setup/lib.sh with set -euo pipefail. The paths point
# into a scratch directory, and "root:root" is the test's own user. systemctl, ss, systemd-analyze,
# ps, date, stat, touch, chown and chmod are stubs; systemctl keeps the unit's state in files and writes each change it is
# asked for to a log, in order; the others act truly unless a test sets otherwise. Not covered:
# whether systemd, readsb or adsb.lol act as the step expects. Needs bash and python3-yaml.

import os
import pathlib
import re
import subprocess
import tempfile
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
STEP = ROOT / "setup/steps/14-feed-adsblol.sh"
UNIT = "adsb-feed-adsblol.service"
UUID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\n$")
UUID = "0f0e0d0c-0b0a-4908-8706-050403020100"
STUBS = {
    "systemctl": r'''
case $1 in
  show)
    case $3 in
      ActiveState) cat "$T/state" 2>/dev/null || echo inactive ;;
      MainPID) cat "$T/pid" 2>/dev/null || echo 0 ;;
      FragmentPath) echo "$T/units/${@: -1}" ;;
      NeedDaemonReload) echo no ;;
    esac ;;
  *)
    echo "$*" >>"$T/calls"
    if [[ " ${CTL_FAILS:-} " == *" $1 "* ]]; then exit 1; fi
    case $1 in
      start|restart) echo active >"$T/state" ;;
      stop) echo inactive >"$T/state" ;;
      reenable) echo x >"$T/enabled" ;;
      disable) rm -f "$T/enabled" ;;
    esac ;;
esac''',
    # after_ss: what happens to the feed once its connections have been read.
    "ss": '[[ -z ${SS_FAILS:-} ]] || { echo "no netlink"; exit 1; }; cat "$T/ss" 2>/dev/null || true\n'
          'if [[ -e $T/after_ss ]]; then source "$T/after_ss"; fi',
    # ETIMES: how long the feed is said to have run. BEHIND: seconds the clock is behind the files'.
    "ps": 'if [[ -n ${ETIMES:-} ]]; then echo "$ETIMES"; else exec /usr/bin/ps "$@"; fi',
    "date": 'if [[ $* == +%s ]]; then echo $(($(/usr/bin/date +%s) - ${BEHIND:-0})); '
            'else exec /usr/bin/date "$@"; fi',
    "systemd-analyze": "exit 0",
    # A test cannot set a ctime: $T/ctime, if there, is the UUID file's, until something changes it.
    "stat": 'if [[ $2 == %Z && ${@: -1} == */adsblol-uuid && -e $T/ctime ]]; then cat "$T/ctime"; '
            'else exec /usr/bin/stat "$@"; fi',
    **{c: f'if [[ ${{@: -1}} == */adsblol-uuid ]]; then rm -f "$T/ctime"; fi; exec /usr/bin/{c} "$@"'
       for c in ("touch", "chown", "chmod")},
}


class Harness(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.t = t = pathlib.Path(tmp.name).resolve()
        for d in ("etc", "work", "bin", "units", "usb"):
            (t / d).mkdir()
        for name, body in STUBS.items():
            p = t / "bin" / name
            p.write_text("#!/usr/bin/env bash\n" + body + "\n")
            p.chmod(0o755)
        self.uuid, self.unit = t / "etc/adsblol-uuid", t / "units" / UNIT
        src = STEP.read_text()
        funcs = re.findall(r"^[a-z_]+\(\) \{\n.*?^\}\n", src, re.M | re.S)
        self.assertGreater(len(funcs), 10, "the step's functions were not found; update this test")
        consts = re.search(r"^READSB_BIN=.*?(?=^WORK=)", src, re.M | re.S)
        self.assertIsNotNone(consts, "the step's constants were not found; update this test")
        me = subprocess.run("echo $(id -un):$(id -gn)", shell=True, capture_output=True,
                            text=True, check=True).stdout.strip()
        self.harness = t / "harness.sh"
        self.harness.write_text(
            "set -euo pipefail\n"
            f"source {ROOT / 'setup/lib.sh'}\n"
            f"ADSB_ETC={t}/etc ADSB_REPO={t}/none USB_DEVICES={t}/usb USB_NODES={t}/nodes\n"
            + consts.group(0) + "".join(funcs).replace("root:root", me) +
            # sleep(1) stands for readsb: a real process, whose /proc/PID/exe is this.
            f"CHANGED=0 ENABLED=false OFF_WHY= FEED_PROBLEM= WORK={t}/work UNIT_DIR={t}/units\n"
            'READSB_BIN=${FAKE_READSB:-$(readlink -f /usr/bin/sleep)}\n'
            "trusted_dir() { :; }\n"
            "sleep() { :; }\n"
            'enable_links() { if [[ -e $T/enabled ]]; then echo link; fi; }\n'
            'enabled_at_etc() { [[ -e $T/enabled ]]; }\n'
            'eval "$1"\n')

    def station(self, value=None, role="stationary"):
        """value None: the key absent."""
        text = f"station:\n  role: {role}\n"
        if value is not None:
            text += f"feeders:\n  adsblol:\n    enabled: {value}\n"
        (self.t / "etc/station.yml").write_text(text)

    def bash(self, script, **env):
        e = dict(os.environ, PATH=f"{self.t / 'bin'}:{os.environ['PATH']}", T=str(self.t), **env)
        return subprocess.run(["bash", str(self.harness), script], env=e,
                              capture_output=True, text=True, timeout=60)

    def ok(self, script, **env):
        r = self.bash(script, **env)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return r

    def fails(self, script, why, **env):
        r = self.bash(script, **env)
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn(why, r.stderr)

    def warns(self, script, *whys, **env):
        """It passes, with every one of these in its warnings, and never says the feed is running."""
        r = self.ok(script, **env)
        for why in ("WARNING", *whys):
            self.assertIn(why, r.stderr)
        self.assertNotIn("installed and running", r.stdout)
        return r

    def install(self, **env):
        """The step's install half; returns what it asked of systemctl, in order."""
        (self.t / "calls").write_text("")
        self.ok("read_enabled; install_step", **env)
        return (self.t / "calls").read_text().splitlines()

    def running(self):
        """A real process stands for the feed's readsb."""
        p = subprocess.Popen(["/usr/bin/sleep", "120"])
        self.addCleanup(p.wait)
        self.addCleanup(p.kill)
        while pathlib.Path(f"/proc/{p.pid}/cmdline").read_bytes()[:14] != b"/usr/bin/sleep":
            time.sleep(0.01)
        (self.t / "pid").write_text(f"{p.pid}\n")
        return p.pid

    def turn_on(self):
        """The feed on, installed and running since after its files were written."""
        self.station("true")
        self.install()
        for f in (self.uuid, self.unit):
            os.utime(f, (time.time() - 60,) * 2)
        return self.running()

    def sockets(self, pid, *peers):
        (self.t / "ss").write_text("".join(
            f'0 0 127.0.0.1:5000{i} {p} users:(("readsb",pid={pid},fd={i}))\n'
            for i, p in enumerate(peers)))


class Enabled(Harness):
    def enabled(self):
        return self.ok('read_enabled; echo "$ENABLED"').stdout.splitlines()[-1]

    def test_absent_or_null_is_off_on_either_role(self):
        for role in ("stationary", "portable"):
            for value in (None, "null", ""):
                with self.subTest(role=role, value=value):
                    self.station(value, role)
                    self.assertEqual(self.enabled(), "false")

    def test_an_empty_block_or_no_role_is_off(self):
        for text in ("feeders:\n", "feeders:\n  adsblol:\n", "feeders:\n  adsblol: {}\n"):
            with self.subTest(text):
                (self.t / "etc/station.yml").write_text(text)
                self.assertEqual(self.enabled(), "false")

    def test_a_set_key_is_taken_on_either_role(self):
        for role in ("stationary", "portable"):
            for value in ("true", "false"):
                with self.subTest(role=role, value=value):
                    self.station(value, role)
                    self.assertEqual(self.enabled(), value)

    def test_absent_or_null_gives_no_warning(self):
        for text in ("station:\n  role: portable\n", "feeders:\n", "feeders:\n  adsblol:\n",
                     "feeders:\n  adsblol:\n    enabled: null\n", "feeders:\n  opensky: {}\n"):
            with self.subTest(text):
                (self.t / "etc/station.yml").write_text(text)
                self.assertEqual(self.ok("read_enabled").stderr, "")

    def test_a_value_that_is_not_a_bool_warns_and_is_off(self):
        for value, shown in (('"no"', "'no'"), ("yes please", "'yes?please'"), ("1", "'1'"),
                             ("[true]", "'?True?'"), ('""', "'(none)'"), ('"\\ud800"', "'?'"),
                             ("True story", "'True?story'")):
            with self.subTest(value):
                self.station(value)
                r = self.warns('read_enabled; echo "$ENABLED"', f"enabled is {shown}",
                               "enabled: true or enabled: false")
                self.assertEqual(r.stdout.splitlines()[-1], "false")

    def test_a_block_that_is_not_a_block_warns_and_is_off(self):
        for text, why in (("feeders: true\n", "feeders is true, not a block"),
                          ("feeders: {adsblol: true}\n", "feeders.adsblol is true, not a block"),
                          ("feeders: [hunter2]\n", "feeders is a list, not a block"),
                          ("feeders: hunter2\n", "feeders is text, not a block")):
            with self.subTest(text):
                (self.t / "etc/station.yml").write_text(text)
                r = self.warns('read_enabled; echo "$ENABLED"', why, "enabled: true or enabled: false")
                self.assertEqual(r.stdout.splitlines()[-1], "false")
                self.assertNotIn("hunter2", r.stdout + r.stderr)

    def test_a_station_yml_that_does_not_parse_still_fails(self):
        (self.t / "etc/station.yml").write_text("feeders: [\n")
        self.fails("read_enabled", "could not read feeders.adsblol.enabled")

    def test_both_templates_leave_it_off(self):
        for role in ("stationary", "portable"):
            with self.subTest(role):
                text = (ROOT / f"config/station.{role}.example.yml").read_text()
                (self.t / "etc/station.yml").write_text(text)
                r = self.ok('station_get feeders.adsblol.enabled')
                self.assertEqual(r.stdout.strip(), "false")


class OnAndOff(Harness):
    def test_off_and_never_on_installs_nothing_and_verifies(self):
        for value in (None, "false"):
            with self.subTest(value):
                self.station(value)
                # No readsb either: a rig that does not feed needs none.
                self.assertEqual(self.install(FAKE_READSB="/none"), [])
                self.assertFalse(self.unit.exists())
                self.assertFalse(self.uuid.exists())
                self.assertIn("feed is off", self.ok("read_enabled; verify").stdout)

    def test_on_installs_enables_and_starts(self):
        self.station("true")
        self.assertEqual(self.install(), ["daemon-reload", f"reenable {UNIT}", f"start {UNIT}"])
        self.assertTrue(self.unit.exists())
        self.assertRegex(self.uuid.read_text(), UUID_RE)

    def test_on_without_readsb_fails_before_it_writes(self):
        self.station("true")
        self.fails("read_enabled; install_step", "10-decoder", FAKE_READSB="/none")
        self.assertFalse(self.uuid.exists())

    def test_off_after_on_removes_the_unit_and_keeps_the_uuid(self):
        self.turn_on()
        first = self.uuid.read_text()
        self.station("false")
        self.fails("read_enabled; verify", "is active")
        self.assertEqual(self.install(), [f"stop {UNIT}", f"disable {UNIT}", "daemon-reload"])
        self.assertFalse(self.unit.exists())
        self.assertEqual(self.uuid.read_text(), first)
        self.ok("read_enabled; verify")
        self.assertEqual(self.install(), [])
        self.station("true")
        self.install()
        self.assertEqual(self.uuid.read_text(), first)

    def test_a_setting_that_cannot_be_used_removes_the_feed_and_keeps_the_uuid(self):
        for text in ('feeders:\n  adsblol:\n    enabled: "no"\n', "feeders: true\n",
                     "feeders: {adsblol: true}\n"):
            with self.subTest(text):
                self.turn_on()
                first = self.uuid.read_text()
                (self.t / "etc/station.yml").write_text(text)
                self.assertEqual(self.install(), [f"stop {UNIT}", f"disable {UNIT}", "daemon-reload"])
                self.assertFalse(self.unit.exists())
                self.assertEqual(self.uuid.read_text(), first)
                self.assertIn("feed is off", self.warns("read_enabled; verify", "CANNOT BE USED").stdout)

    def test_an_off_feed_that_will_not_stop_still_fails(self):
        self.turn_on()
        self.station('"no"')
        self.assertNotEqual(self.bash("read_enabled; install_step; verify", CTL_FAILS="stop").returncode, 0)

    def test_off_stops_a_feed_that_waits_between_restarts(self):
        self.turn_on()
        (self.t / "state").write_text("activating\n")
        self.station("false")
        self.assertIn(f"stop {UNIT}", self.install())

    def test_verify_off_refuses_each_thing_left(self):
        self.station("false")
        self.unit.write_text("x\n")
        self.fails("read_enabled; verify", "still exists")
        (self.t / "enabled").write_text("x\n")
        self.fails("read_enabled; verify", "still enabled")

    def test_a_second_run_changes_nothing(self):
        self.turn_on()
        self.assertEqual(self.install(), [])

    def test_a_stale_process_is_restarted(self):
        self.turn_on()
        # The feed has run 1000 s. The unit file's mtime is after its start, then before it, which
        # leaves the UUID file, whose ctime is now.
        for f, age in ((self.unit, 500), (self.uuid, 2000)):
            with self.subTest(f.name):
                os.utime(self.unit, (time.time() - age,) * 2)
                r = self.ok("read_enabled; install_step", ETIMES="1000")
                self.assertIn(f"restarting {UNIT}: {f} changed after", r.stdout)
        # Step 10 has put another readsb in place since. The unit's render names it, so it changes too.
        self.assertIn(f"restart {UNIT}", self.install(FAKE_READSB="/usr/bin/env"))

    def test_a_repair_of_the_uuid_files_mode_restarts_the_feed(self):
        self.turn_on()
        self.assertEqual(self.install(), [])
        time.sleep(2.1)    # the times are whole seconds
        mtime = self.uuid.stat().st_mtime
        self.uuid.chmod(0o600)
        self.assertEqual(self.install(), [f"restart {UNIT}"])
        self.assertEqual(self.uuid.stat().st_mode & 0o777, 0o644)
        self.assertEqual(self.uuid.stat().st_mtime, mtime)


class Ahead(Harness):
    """The files' times and the clock. The unit file is judged by its mtime, the UUID file by its ctime."""

    def setUp(self):
        super().setUp()
        self.pid = self.turn_on()
        self.sockets(self.pid, "127.0.0.1:30005")
        self.files = {"unit": self.unit, "uuid": self.uuid}

    def dated(self, name, at):
        if name == "unit":
            os.utime(self.unit, (at,) * 2)
        else:
            (self.t / "ctime").write_text(f"{int(at)}\n")

    def time_of(self, name):
        if name == "uuid" and (self.t / "ctime").exists():
            return int((self.t / "ctime").read_text())
        st = self.files[name].stat()
        return int(st.st_mtime if name == "unit" else st.st_ctime)

    def kept(self):
        """What no re-date may change, of either file."""
        return [(f.read_bytes(), st.st_ino, st.st_uid, st.st_gid, st.st_mode)
                for f in self.files.values() for st in [f.stat()]]

    def test_a_file_dated_ahead_is_dated_now_and_restarts_the_feed_once(self):
        for name, reload in (("unit", ["daemon-reload"]), ("uuid", [])):
            with self.subTest(name):
                began = int(time.time())
                self.dated(name, began + 3600)
                kept = self.kept()
                self.assertEqual(self.install(ETIMES="0"), reload + [f"restart {UNIT}"])
                self.assertTrue(began <= self.time_of(name) <= time.time(), self.time_of(name) - began)
                self.assertEqual(self.kept(), kept)
                # The process that restart gave, 5 s on.
                later = {"BEHIND": "-5", "ETIMES": "5"}
                self.assertEqual(self.install(**later), [])
                r = self.ok("read_enabled; verify", **later)
                self.assertIn("installed and running", r.stdout)
                self.assertEqual(r.stderr, "")

    def test_the_old_time_is_logged(self):
        for name, f in self.files.items():
            with self.subTest(name):
                self.dated(name, 4102444800)
                self.assertIn(f"{f} is dated 2100-01-01T00:00:00Z, ahead of the clock",
                              self.ok("read_enabled; install_step").stdout)

    def test_the_restart_is_a_second_after_the_new_time(self):
        for name, reload in (("unit", ["daemon-reload"]), ("uuid", [])):
            with self.subTest(name):
                self.dated(name, time.time() + 3600)
                (self.t / "calls").write_text("")
                self.ok('sleep() { echo "sleep $1" >>"$T/calls"; }; read_enabled; install_step')
                self.assertEqual((self.t / "calls").read_text().splitlines(),
                                 ["sleep 1"] + reload + [f"restart {UNIT}"])

    def test_a_file_this_run_wrote_restarts_the_feed_whatever_the_times_say(self):
        # ETIMES=0: the feed is never older than a file, as when the clock steps back in between.
        self.assertEqual(self.install(ETIMES="0"), [])
        for name, change, reload in (
                ("unit", lambda: self.unit.write_text("an older unit\n"), ["daemon-reload"]),
                ("a new uuid", lambda: self.uuid.write_text("not one\n"), []),
                ("a repaired uuid", lambda: self.uuid.chmod(0o600), [])):
            with self.subTest(name):
                change()
                self.assertEqual(self.install(ETIMES="0"), reload + [f"restart {UNIT}"])
                self.assertEqual(self.install(ETIMES="0"), [])

    def test_a_restart_that_fails_after_a_re_date_warns_and_is_tried_again(self):
        for name in self.files:
            with self.subTest(name):
                self.dated(name, time.time() + 3600)
                self.warns("read_enabled; install_step; verify", f"systemctl restart {UNIT} failed",
                           CTL_FAILS="restart", ETIMES="1000")
                self.assertEqual(self.install(ETIMES="1000"), [f"restart {UNIT}"])

    def test_a_file_dated_this_second_is_not_ahead_and_a_start_in_it_is_not_older(self):
        # The clock is stopped, at the file's time.
        stopped = ('date() { if [[ $* == +%s ]]; then echo 1800000000; else command date "$@"; fi; }; '
                   'read_enabled; install_step')
        for name in self.files:
            with self.subTest(name):
                for n in self.files:
                    self.dated(n, 1800000000 if n == name else 1700000000)
                self.assertIn(f"{self.files[name]} changed after", self.ok(stopped, ETIMES="1").stdout)
                self.assertIn("not restarted", self.ok(stopped, ETIMES="0").stdout)
                self.assertEqual(self.time_of(name), 1800000000)

    def test_verify_skips_a_file_dated_ahead_and_writes_nothing(self):
        tail = "\nread_enabled\nif [[ $ENABLED == true ]]; then choose_uat; fi\n"
        tail += STEP.read_text().split(tail)[1]
        for name in self.files:
            with self.subTest(name):
                self.dated("unit", time.time() - 5000)
                self.dated("uuid", time.time() - 5000)
                self.dated(name, time.time() + 3600)
                before = [(f.stat().st_mtime_ns, f.stat().st_ctime_ns) for f in self.files.values()]
                kept = self.kept()
                (self.t / "calls").write_text("")
                r = self.ok("VERIFY_ONLY=1\n" + tail, ETIMES="1000")
                self.assertIn("installed and running", r.stdout)
                self.assertEqual(r.stderr, "")
                self.assertEqual((self.t / "calls").read_text(), "")
                self.assertEqual(self.kept(), kept)
                self.assertEqual(before, [(f.stat().st_mtime_ns, f.stat().st_ctime_ns)
                                          for f in self.files.values()])

    def test_a_file_dated_ahead_hides_no_newer_one_from_the_verify(self):
        for ahead, newer in (("unit", "uuid"), ("uuid", "unit")):
            with self.subTest(ahead):
                self.dated(ahead, time.time() + 3600)
                self.dated(newer, time.time() - 500)
                self.warns("read_enabled; verify", f"{self.files[newer]} changed after", ETIMES="1000")


class Uuid(Harness):
    def test_it_is_made_once_then_kept(self):
        self.ok("ensure_uuid")
        first = self.uuid.read_text()
        self.assertRegex(first, UUID_RE)
        self.ok("ensure_uuid")
        self.assertEqual(self.uuid.read_text(), first)

    def test_either_case_is_kept_as_found(self):
        for text in (UUID + "\n", UUID.upper() + "\n", UUID):
            with self.subTest(text):
                self.uuid.write_text(text)
                self.ok("ensure_uuid")
                self.assertEqual(self.uuid.read_text(), text)

    def test_anything_else_is_replaced(self):
        for text in ("", "not-a-uuid\n", f"{UUID}\nmore", f"{UUID}\n{UUID}\n", f" {UUID}\n"):
            with self.subTest(text):
                self.uuid.write_text(text)
                self.assertIn("new station", self.ok("ensure_uuid").stderr)
                self.assertRegex(self.uuid.read_text(), UUID_RE)
                self.assertNotIn(UUID, self.uuid.read_text())


class Verify(Harness):
    def test_the_local_leg_up_passes_with_or_without_adsblol(self):
        pid = self.turn_on()
        self.sockets(pid, "127.0.0.1:30005")
        self.assertIn("not connected to adsb.lol", self.ok("read_enabled; verify").stdout)
        self.sockets(pid, "127.0.0.1:30005", "192.0.2.1:30004")
        self.assertIn("==> connected to adsb.lol", self.ok("read_enabled; verify").stdout)

    def test_a_working_feed_says_so_without_a_warning(self):
        self.sockets(self.turn_on(), "127.0.0.1:30005")
        r = self.ok("read_enabled; install_step; verify")
        self.assertIn("PASS: the adsb.lol feed is installed and running", r.stdout)
        self.assertEqual(r.stderr, "")

    def test_a_start_that_fails_warns(self):
        self.station("true")
        self.warns("read_enabled; install_step; verify", f"systemctl start {UNIT} failed",
                   "HAS A PROBLEM", "is 'inactive', not active", CTL_FAILS="start")

    def test_an_enable_that_fails_warns(self):
        self.sockets(self.turn_on(), "127.0.0.1:30005")
        (self.t / "enabled").unlink()
        self.warns("read_enabled; install_step; verify", f"systemctl reenable {UNIT} failed",
                   "is not enabled", CTL_FAILS="reenable")

    def test_a_restart_that_fails_warns_though_the_old_process_stays(self):
        self.sockets(self.turn_on(), "127.0.0.1:30005")
        self.warns("read_enabled; install_step; verify", f"systemctl restart {UNIT} failed",
                   "changed after", CTL_FAILS="restart", ETIMES="1000")

    def test_a_feed_that_is_not_active_warns(self):
        self.turn_on()
        (self.t / "pid").write_text("0\n")
        for state in ("inactive", "failed", "activating"):
            with self.subTest(state):
                (self.t / "state").write_text(f"{state}\n")
                self.warns("read_enabled; verify", f"is '{state}', not active")

    def test_a_wrong_unit_file_or_uuid_file_still_fails(self):
        self.sockets(self.turn_on(), "127.0.0.1:30005")
        good = self.unit.read_text()
        self.unit.write_text(good + "#\n")
        self.fails("read_enabled; verify", "differs from its render")
        self.unit.unlink()
        self.fails("read_enabled; verify", "is missing or differs")
        self.unit.write_text(good)
        self.uuid.chmod(0o600)
        self.fails("read_enabled; verify", "0644; run this step without")

    def test_a_unit_systemd_analyze_rejects_still_fails(self):
        self.sockets(self.turn_on(), "127.0.0.1:30005")
        (self.t / "bin/systemd-analyze").write_text("#!/usr/bin/env bash\nexit 1\n")
        self.fails("read_enabled; verify", "rejected")

    def test_no_socket_at_all_warns(self):
        self.turn_on()
        self.warns("read_enabled; verify", "has no connection to readsb's BEAST out")

    def test_another_process_connection_is_not_the_feeds(self):
        pid = self.turn_on()
        self.sockets(f"{pid}0", "127.0.0.1:30005")
        self.warns("read_enabled; verify", "has no connection to readsb's BEAST out")

    def test_no_main_process_warns(self):
        self.turn_on()
        (self.t / "pid").write_text("0\n")
        self.warns("read_enabled; verify", "has no connection to readsb's BEAST out")

    def test_an_ss_that_fails_is_named(self):
        self.turn_on()
        self.fails("read_enabled; verify", "no netlink", SS_FAILS="1")

    def test_a_stale_process_warns(self):
        self.sockets(self.turn_on(), "127.0.0.1:30005")
        os.utime(self.unit, (time.time() - 2000,) * 2)
        self.warns("read_enabled; verify", f"{self.uuid} changed after", ETIMES="1000")
        os.utime(self.unit, (time.time() - 500,) * 2)
        self.warns("read_enabled; verify", f"{self.unit} changed after", ETIMES="1000")
        # Step 10 has put another readsb in place since the feed started.
        self.install(FAKE_READSB="/usr/bin/env")
        self.warns("read_enabled; verify", "not the installed /usr/bin/env", FAKE_READSB="/usr/bin/env")

    def test_a_feed_that_stops_or_restarts_during_the_check_warns(self):
        pid = self.turn_on()
        self.sockets(pid, "127.0.0.1:30005")
        for then in ('echo activating >"$T/state"', 'echo 0 >"$T/pid"', 'echo 1 >"$T/pid"'):
            with self.subTest(then):
                (self.t / "state").write_text("active\n")
                (self.t / "pid").write_text(f"{pid}\n")
                (self.t / "after_ss").write_text(then + "\n")
                r = self.warns("read_enabled; verify", "stopped or restarted while it was being checked")
                self.assertNotIn("not the installed", r.stderr)

    def test_a_process_whose_program_cannot_be_read_is_not_called_stale(self):
        pid = self.turn_on()
        self.sockets(pid, "127.0.0.1:30005")
        (self.t / "after_ss").write_text(f"kill -9 {pid}; while [[ -n $(readlink /proc/{pid}/exe) ]]; do :; done\n")
        r = self.warns("read_enabled; verify", "cannot read which program")
        self.assertNotIn("not the installed", r.stderr)


class Render(Harness):
    def test_the_unit_feeds_adsblol_and_sends_no_position(self):
        self.ok("render_service")
        unit = (self.t / "work" / UNIT).read_text()
        execs = [l for l in unit.splitlines() if l.startswith("ExecStart=")]
        self.assertEqual(len(execs), 1)
        ex = execs[0]
        for want in ("--device-type none", "--net-bind-address 127.0.0.1",
                     "--net-connector 127.0.0.1,30005,beast_in",
                     "--net-connector feed.adsb.lol,30004,beast_reduce_plus_out",
                     f"--uuid-file {self.uuid}"):
            self.assertIn(want, ex)
        for banned in ("--lat", "--lon", "gpsd_in", "--device ", "-port"):
            self.assertNotIn(banned, ex)
        self.assertIn("DynamicUser=yes", unit)
        self.assertIn("PrivateDevices=yes", unit)


class Uat(Harness):
    """978 in the feed: dongles.uat, read by lib.sh's choose_uat."""
    CONNECTOR = " --net-connector 127.0.0.1,30978,uat_in"
    MAIN = "\nread_enabled\nif [[ $ENABLED == true ]]; then choose_uat; fi\n"

    def setUp(self):
        super().setUp()
        self.main = "VERIFY_ONLY=0\n" + self.MAIN + STEP.read_text().split(self.MAIN)[1]

    def dongles(self, uat=None, adsb='"1090"', enabled="true"):
        self.station(enabled)
        with open(self.t / "etc/station.yml", "a") as fh:
            fh.write(f"dongles:\n  adsb: {adsb}\n" + (f"  uat: {uat}\n" if uat else ""))

    def stick(self, dev, serial):
        d = self.t / "usb" / dev
        d.mkdir()
        for name, text in (("idVendor", "0bda"), ("idProduct", "2832"), ("serial", serial)):
            (d / name).write_text(text + "\n")

    def run_step(self, **env):
        """The step's own last lines, install and verify; returns the run and what it asked of systemctl."""
        (self.t / "calls").write_text("")
        r = self.ok(self.main, **env)
        return r, (self.t / "calls").read_text().splitlines()

    def rendered(self):
        self.run_step()
        return self.unit.read_text()

    def test_without_978_the_unit_is_the_one_before_978(self):
        self.dongles()
        off = self.rendered()
        sleep = os.path.realpath("/usr/bin/sleep")
        self.assertIn(
            f"\nExecStart={sleep} --device-type none --net --net-bind-address 127.0.0.1 "
            "--net-connector 127.0.0.1,30005,beast_in "
            "--net-connector feed.adsb.lol,30004,beast_reduce_plus_out "
            f"--net-beast-reduce-interval 0.5 --uuid-file {self.uuid} --quiet\n", off)
        self.assertNotIn("30978", off)
        self.assertNotIn("dump978", off)
        for uat in ("null", '""'):
            with self.subTest(uat):
                self.dongles(uat)
                self.assertEqual(self.rendered(), off)

    def test_978_adds_one_connector_and_nothing_else(self):
        self.dongles()
        off = self.rendered()
        self.stick("3-2", "978")
        self.dongles('"978"')
        on = self.rendered()
        self.assertEqual(on.count(self.CONNECTOR), 1)
        self.assertEqual(on.replace(self.CONNECTOR, ""), off)

    def test_the_sandbox_lets_the_feed_reach_loopback(self):
        self.dongles('"978"')
        unit = self.rendered()
        self.assertRegex(unit, r"(?m)^RestrictAddressFamilies=.*\bAF_INET\b")
        for banned in ("IPAddressDeny", "PrivateNetwork", "SocketBindDeny"):
            self.assertNotIn(banned, unit)

    def test_a_serial_that_cannot_be_used_counts_as_off(self):
        self.dongles()
        off = self.rendered()
        for uat in ('"9 78"', '"-978"', "[978]", '"1090"', '"10901"', '"x1090"'):
            with self.subTest(uat):
                self.dongles(uat)
                self.assertEqual(self.rendered(), off)
        self.dongles('"978"')
        self.stick("3-1", "978")
        self.stick("3-2", "978")
        self.assertEqual(self.rendered(), off)

    def test_a_stick_that_is_out_keeps_the_connector_and_restarts_nothing(self):
        self.stick("3-2", "978")
        self.dongles('"978"')
        on = self.rendered()
        self.assertIn(self.CONNECTOR, on)
        self.sockets(self.running(), "127.0.0.1:30005")
        for there in (False, True):
            with self.subTest(there):
                a, b = self.t / "usb/3-2", self.t / "away"
                b.rename(a) if there else a.rename(b)
                self.assertEqual(self.run_step(ETIMES="0")[1], [])
                self.assertEqual(self.unit.read_text(), on)

    def test_turning_978_on_or_off_restarts_a_running_feed_once(self):
        self.dongles()
        self.run_step()
        self.sockets(self.running(), "127.0.0.1:30005")
        for uat, there in (('"978"', True), (None, False)):
            with self.subTest(uat):
                self.dongles(uat)
                self.assertEqual(self.run_step(ETIMES="0")[1], ["daemon-reload", f"restart {UNIT}"])
                self.assertEqual(self.CONNECTOR in self.unit.read_text(), there)
                self.assertEqual(self.run_step(ETIMES="0")[1], [])

    def test_dump978_down_is_a_note_and_the_step_passes(self):
        self.stick("3-2", "978")
        self.dongles('"978"')
        self.run_step()
        pid = self.running()
        self.sockets(pid, "127.0.0.1:30005")
        r = self.run_step(ETIMES="0")[0]
        self.assertIn("not connected to dump978-fa on 127.0.0.1:30978", r.stdout)
        self.assertIn("installed and running", r.stdout)
        self.assertEqual(r.stderr, "")
        self.sockets(pid, "127.0.0.1:30005", "127.0.0.1:30978")
        r = self.run_step(ETIMES="0")[0]
        self.assertIn("==> connected to dump978-fa on 127.0.0.1:30978", r.stdout)
        self.assertEqual(r.stderr, "")

    def test_978_up_does_not_hide_a_1090_leg_that_is_down(self):
        self.stick("3-2", "978")
        self.dongles('"978"')
        self.run_step()
        self.sockets(self.running(), "127.0.0.1:30978")
        self.warns(self.main, "has no connection to readsb's BEAST out", ETIMES="0")

    def test_a_feed_with_a_problem_is_not_said_to_redial_978(self):
        self.stick("3-2", "978")
        self.dongles('"978"')
        self.run_step()
        self.sockets(self.running())
        r = self.run_step(ETIMES="0")[0]
        self.assertIn("==> not connected to dump978-fa on 127.0.0.1:30978\n", r.stdout)
        self.assertNotIn("the 1090 feed does not wait", r.stdout)

    def test_with_the_feed_off_dongles_uat_is_not_judged(self):
        self.dongles('"9 78"', enabled="false")
        r, calls = self.run_step()
        self.assertEqual((r.stderr, calls), ("", []))
        self.assertFalse(self.unit.exists())


if __name__ == "__main__":
    unittest.main()
