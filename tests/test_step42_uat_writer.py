# SPDX-License-Identifier: Apache-2.0
#
# setup/steps/42-uat-writer.sh: what each value of dongles.uat makes it do, the unit and its two
# drop-ins, the expiry's units and what the verify says of its last runs, when an instance is started,
# restarted or left, and the verify's readings of a running writer, of one that is not recording, and
# of the 1090 writer.
#
# The step itself is not run: it needs root and systemd. The test takes everything between its
# parse_args and its last lines, as written, and runs it under setup/lib.sh with set -euo pipefail.
# The paths point into a scratch directory, the account and its group are the test's own, and
# systemctl, nsenter, setpriv, ss, blkid and findmnt are stubs, as are ps and date, which answer truly
# unless a test sets otherwise. Where a running writer is read, it is
# the real bin/adsb-writer. Not covered: systemd's sandbox, the mount namespace, and the preflights under '+'.
# Needs bash, python3-yaml, and 3 GiB free where the scratch directory is.

import json
import os
import pathlib
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
STEP = ROOT / "setup/steps/42-uat-writer.sh"
AIR, GROUND = "adsb-uat-writer@air.service", "adsb-uat-writer@ground.service"
EXPIRE, TIMER = "adsb-uat-expire@.service", "adsb-uat-expire@.timer"
E_GROUND, E_AIR = "adsb-uat-expire@ground.service", "adsb-uat-expire@air.service"
T_GROUND, T_AIR = "adsb-uat-expire@ground.timer", "adsb-uat-expire@air.timer"
RUNS = [f"systemctl start {u}" for u in (E_GROUND, E_AIR)]    # what each install ends with, 978 off
STUBS = {
    # show answers from $T/prop/<unit>.<property>; every other verb is logged.
    "systemctl": r'''
if [[ $1 == show ]]; then cat "$T/prop/${@: -1}.$3" 2>/dev/null || true; exit 0; fi
echo "systemctl $*" >>"$T/calls"
u=${@: -1}
case " $* " in
  *" start adsb-uat-expire@"*.service\ )    # $T/run/<unit>: what a run of it does; by default, ends well
    echo 5 >"$T/prop/$u.ConditionTimestampMonotonic"
    echo inactive >"$T/prop/$u.ActiveState"
    echo yes >"$T/prop/$u.ConditionResult"
    echo success >"$T/prop/$u.Result"
    if [[ -e $T/run/$u ]]; then source "$T/run/$u"; fi ;;
  *" start "*.timer\ )
    echo active >"$T/prop/$u.ActiveState"
    echo "Fri 2027-01-01 00:03:00 UTC" >"$T/prop/$u.NextElapseUSecRealtime" ;;
  *" start "*|*" restart "*) echo active >"$T/prop/$u.ActiveState" ;;
  *" stop "*) echo inactive >"$T/prop/$u.ActiveState" ;;
  *" reenable "*) echo x >"$T/enabled/$u" ;;
  *" disable "*) rm -f "$T/enabled/$u" ;;
esac''',
    "ss": 'cat "$T/ss" 2>/dev/null || true',
    # $PREFLIGHT: what the 1090 unit's archive-preflight logged, asked for by its name and a time.
    "journalctl": '''
if [[ " $* " == *" -u adsb-writer.service -t archive --since @"[0-9]* ]]; then echo "${PREFLIGHT-}"
else echo "(the journal)"; echo "xx  NOT READY: the clock"; fi''',
    # The archive drive, in and mounted unless the test says otherwise.
    "blkid": 'printf "%b" "${DEVS-/dev/sdz1}"',
    "findmnt": 'echo "${MOUNT-/dev/sdz1 rw,noatime}"',
    # What they change needs root; the command they are given runs as the test's user.
    "nsenter": 'while [[ $1 != -- ]]; do shift; done; shift; exec "$@"',
    "setpriv": r'''
if [[ " $* " == *" -- "* ]]; then while [[ $1 != -- ]]; do shift; done; shift; exec "$@"; fi
while [[ $1 != test ]]; do shift; done; exec "$@"''',
    # ETIMES: how long a process is said to have run. BEHIND: seconds the clock is behind the files'.
    "ps": 'if [[ -n ${ETIMES:-} ]]; then echo "$ETIMES"; else exec /usr/bin/ps "$@"; fi',
    "date": 'if [[ $* == +%s ]]; then echo $(($(/usr/bin/date +%s) - ${BEHIND:-0})); '
            'else exec /usr/bin/date "$@"; fi',
}


def out(*cmd):
    return subprocess.run(cmd, capture_output=True, text=True, check=True).stdout.strip()


USER, GROUP = out("id", "-un"), out("id", "-gn")
# The scratch rig has none of the other steps' programs, which need compares. Its own tests call it.
NO_NEED = "need() { :; }; "


class Harness(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.t = t = pathlib.Path(tmp.name).resolve()
        for d in ("usb", "etc", "bin", "prop", "enabled", "units", "nodes", "run", "lib/archive"):
            (t / d).mkdir(parents=True)
        for name, body in STUBS.items():
            self.program(t / "bin" / name, body)
        self.program(t / "clock", 'echo clock; exit "${CLOCK_RC:-0}"')
        self.program(t / "archive", 'echo "archive $*"; exit "${ARCHIVE_RC:-0}"')
        self.calls = t / "calls"
        src = STEP.read_text()
        a, b = src.index("\nUAT_USER=adsb-uat\n"), src.index("\nnote_1090\nchoose_uat\n")
        self.harness = t / "harness.sh"
        self.harness.write_text(
            f"set -euo pipefail\nsource {ROOT / 'setup/lib.sh'}\nADSB_STATE_DIR={t}/lib\n"
            + src[a:b].replace("root:root", f"{USER}:{GROUP}") + "\n"
            f"UAT_USER={USER} GROUP_NAME={GROUP} UNIT_DIR={t}/units ADSB_ETC={t}/etc ADSB_REPO={t}/none\n"
            f"USB_DEVICES={t}/usb USB_NODES={t}/nodes WRITER={ROOT}/bin/adsb-writer\n"
            f"CLOCK_PREFLIGHT={t}/clock ARCHIVE_PREFLIGHT={t}/archive\n"
            "EXPIRE_WAIT_S=1 RETRY_WAIT_S=1 START_WAIT_S=1 CONNECT_WAIT_S=2 REFUSED_S=2 MIN_FREE_GB=0 MOUNT_UNIT='a\\x2db.mount'\n"
            "trusted_dir() { :; }\n"
            'enable_links() { if [[ -e $T/enabled/$1 ]]; then f=$1; [[ $f != *@* ]] || f=${f%@*}@.${f##*.}; echo "$1 -> $UNIT_DIR/$f"; fi; }\n'
            'eval "$1"\n')

    @staticmethod
    def program(path, body):
        path.write_text("#!/usr/bin/env bash\n" + body + "\n")
        path.chmod(0o755)

    def station(self, uat, adsb='"1090"'):
        (self.t / "etc/station.yml").write_text(
            f"station:\n  role: portable\ndongles:\n  adsb: {adsb}\n  uat: {uat}\n"
            "archive:\n  label: adsb-archive\n  min_free_gb: 20\n")

    def stick(self, dev, serial, devnum):
        d = self.t / "usb" / dev
        d.mkdir()
        for name, text in (("idVendor", "0bda"), ("idProduct", "2832"), ("serial", serial),
                           ("busnum", "3"), ("devnum", str(devnum))):
            (d / name).write_text(text + "\n")

    def prop(self, unit, **props):
        for k, v in props.items():
            (self.t / "prop" / f"{unit}.{k}").write_text(f"{v}\n")

    def bash(self, script, **env):
        e = dict(os.environ, PATH=f"{self.t / 'bin'}:{os.environ['PATH']}", T=str(self.t), **env)
        return subprocess.run(["bash", str(self.harness), script], env=e,
                              capture_output=True, text=True, timeout=60)

    def ok(self, script, **env):
        r = self.bash(script, **env)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return r

    def fails(self, said, script, **env):
        r = self.bash(script, **env)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn(said, r.stderr)
        return r

    def install(self):
        self.calls.write_text("")
        r = self.ok(NO_NEED + "ensure_account() { :; }; choose_uat; install_step")
        return r, self.calls.read_text().splitlines()


class Install(Harness):
    def test_no_978_installs_nothing_and_needs_nothing(self):
        self.stick("3-1", "1090", 4)
        # Null, unusable, the 1090 radio's, and one that starts with the 1090 radio's.
        for uat in ("null", '""', '"9 78"', '"1090"', '"1090-978"'):
            with self.subTest(uat):
                self.station(uat)
                r, calls = self.install()
                self.assertEqual(calls, [])
                self.assertIn("no 978 on this rig", r.stdout)
                self.assertEqual(list((self.t / "units").iterdir()), [])
                self.assertEqual([p.name for p in (self.t / "lib").iterdir()], ["archive"])
                self.assertIn("neither 978 writer runs", self.ok("choose_uat; verify").stdout)

    def test_the_steps_needs_are_asked_only_with_978(self):
        tail = STEP.read_text().split("\nnote_1090\nchoose_uat\n")[1]
        self.assertTrue(tail.startswith("if [[ -n $UAT_SERIAL ]]; then need; fi\n"), tail)

    def test_a_usable_serial_installs_and_starts_both_even_with_the_stick_out(self):
        self.station('"978"')
        r, calls = self.install()
        self.assertIn("THE 978 STICK IS NOT PLUGGED IN", r.stderr)
        self.assertEqual(calls, [
            "systemctl daemon-reload",
            f"systemctl reenable {AIR}", f"systemctl --no-block start {AIR}",
            f"systemctl reenable {GROUND}", f"systemctl --no-block start {GROUND}"])
        for i in ("air", "ground"):
            self.assertEqual((self.t / f"lib/uat-{i}-writer").stat().st_mode & 0o7777, 0o2750)
        # Nothing but its own units, ever: the 1090 writer's is not among the calls.
        self.assertFalse([c for c in calls if "adsb-writer.service" in c])

    def test_a_second_run_changes_nothing(self):
        self.station('"978"')
        self.install()
        self.assertEqual(self.install()[1], [])

    def test_taking_978_away_stops_and_disables_both(self):
        self.station('"978"')
        self.install()
        self.station("null")
        self.fails("is active, and there is no 978", "choose_uat; verify")
        _, calls = self.install()
        self.assertEqual(calls, [f"systemctl {v} {u}" for u in (AIR, GROUND) for v in ("stop", "disable")]
                         + TIMERS_ON + RUNS)
        self.ok(QUIET + "choose_uat; verify")

    def test_a_missing_or_stale_program_does_not_keep_the_writers_running(self):
        stopped = [f"systemctl {v} {u}" for u in (AIR, GROUND) for v in ("stop", "disable")]
        for stale in (False, True):
            with self.subTest(stale=stale):
                self.station('"978"')
                self.install()
                self.station("null")
                self.calls.write_text("")
                if stale:
                    (self.t / "none/bin").mkdir(parents=True)
                    self.program(self.t / "none/bin/adsb-writer", "newer")
                self.fails("40-archive-writer.sh first", "ensure_account() { :; }; choose_uat; install_step")
                self.assertEqual(self.calls.read_text().splitlines(), stopped)
                # The verify judges the writers before it asks for the programs, too.
                r = self.fails("40-archive-writer.sh first", "choose_uat; verify")
                self.assertIn("neither 978 writer runs", r.stdout)

    def test_a_new_threshold_restarts_both(self):
        self.station('"978"')
        self.install()
        self.calls.write_text("")
        self.ok("ensure_account() { :; }; MIN_FREE_GB=9; choose_uat; install_step")
        self.assertEqual(self.calls.read_text().splitlines(), [
            "systemctl daemon-reload"] + [f"systemctl --no-block restart {u}" for u in (AIR, GROUND)])

    def test_a_writer_waiting_between_retries_is_restarted(self):
        self.station('"978"')
        self.install()
        self.prop(AIR, ActiveState="activating", SubState="auto-restart")
        self.assertEqual(self.install()[1], [f"systemctl --no-block restart {AIR}"])

    def test_a_state_directory_that_is_a_link_is_refused(self):
        self.station('"978"')
        (self.t / "elsewhere").mkdir()
        (self.t / "lib/uat-air-writer").symlink_to(self.t / "elsewhere")
        self.fails("is a symbolic link", "ensure_account() { :; }; choose_uat; install_step")

    def test_an_older_program_of_another_step_is_refused(self):
        self.station('"978"')
        for name in ("adsb-writer", "archive-preflight"):
            (self.t / "none/bin").mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / "bin" / name, self.t / "none/bin" / name)
        script = "for t in systemd-escape; do :; done; need"
        self.fails("30-archive-drive.sh first", script)
        self.program(self.t / "none/bin/adsb-writer", "newer")
        self.fails("40-archive-writer.sh first", script)


TIMERS_ON = ["systemctl daemon-reload"] + [f"systemctl {v} {t}" for t in (T_GROUND, T_AIR) for v in ("reenable", "start")]

# verify_expiry's account check needs the real account, and systemd-analyze is Expiry's own test's.
QUIET = NO_NEED + "account_problem() { :; }; verify_units() { :; }; "


class Stale(Harness):
    """A running writer judged by the times of its program, its unit and its drop-in."""
    # What else the verify asks of a writer passes; other tests ask it.
    SCRIPT = ("WRITER=$T/program; runs_as_set() { :; }; ensure_account() { :; }; need() { :; }; choose_uat\n"
              + "".join(f"{f}() {{ :; }}\n" for f in (
                  "account_problem", "verify_units", "verify_expiry_off", "verify_state_dir", "wait_recording",
                  "verify_process", "verify_file", "verify_reach", "verify_connected", "verify_account_refused",
                  "verify_1090_untouched")))

    def setUp(self):
        super().setUp()
        self.station('"978"')
        self.stick("3-2", "978", 5)
        (self.t / "program").touch()
        self.ok(self.SCRIPT + "install_step")
        for u in (AIR, GROUND):
            self.prop(u, MainPID=os.getpid(), SubState="running", FragmentPath=self.t / "units/adsb-uat-writer@.service")
        both = [AIR, GROUND]
        self.files = {self.t / "program": both, self.t / "units/adsb-uat-writer@.service": both,
                      self.t / f"units/{AIR}.d/10-min-free.conf": [AIR],
                      self.t / f"units/{GROUND}.d/10-min-free.conf": [GROUND]}
        for f in self.files:
            self.dated(f, 5000)

    def dated(self, f, ago):
        os.utime(f, (time.time() - ago,) * 2)

    def restarted(self, script="", **env):
        self.calls.write_text("")
        self.ok(self.SCRIPT + script + "install_step", **env)
        return self.calls.read_text().splitlines()

    def verified(self, script="", **env):
        """The verify's warnings: it passes in every case here."""
        return self.ok(self.SCRIPT + script + "verify", **env).stderr

    def test_a_file_newer_than_the_process_restarts_it_and_the_verify_warns(self):
        self.assertEqual(self.restarted(ETIMES="1000"), [])
        self.assertEqual(self.verified(ETIMES="1000"), "")
        for f, units in self.files.items():
            with self.subTest(f.name):
                self.dated(f, 500)
                self.assertEqual(self.restarted(ETIMES="1000"), [f"systemctl --no-block restart {u}" for u in units])
                said = self.verified(ETIMES="1000")
                for u in units:
                    self.assertIn(f"{u} may be on an older version: {f} changed after", said)
                self.dated(f, 5000)

    def applied(self, f, units):
        """The calls of an install that changed or re-dated f; the program is no unit to reload."""
        return (["systemctl daemon-reload"] if f.name != "program" else []) + [
            f"systemctl --no-block restart {u}" for u in units]

    def test_a_file_dated_ahead_of_the_clock_is_dated_now_and_its_writers_restarted_once(self):
        # The program's case is step 40 installing it with the clock ahead, and the clock then set right.
        for f, units in self.files.items():
            with self.subTest(f.name):
                self.dated(f, -3600)
                began = int(time.time())
                self.assertEqual(self.restarted(ETIMES="1000"), self.applied(f, units))
                self.assertTrue(began <= int(f.stat().st_mtime) <= time.time(), f.stat().st_mtime - began)
                # The processes that restart gave, 5 s on.
                later = {"BEHIND": "-5", "ETIMES": "5"}
                self.assertEqual(self.restarted(**later), [])
                self.assertEqual(self.verified(**later), "")
                self.dated(f, 5000)

    def test_a_file_dated_ahead_restarts_its_writers_whatever_their_start(self):
        # ETIMES=0: no process is older than the new time, so the re-date alone is the reason.
        for f, units in self.files.items():
            with self.subTest(f.name):
                self.dated(f, -3600)
                self.assertEqual(self.restarted(ETIMES="0"), self.applied(f, units))
                self.dated(f, 5000)

    def test_a_unit_changed_just_before_the_clock_steps_back_is_applied(self):
        step_back = ('systemctl() { if [[ $1 == daemon-reload ]]; then export BEHIND=3600; fi; '
                     'command systemctl "$@"; }\n')
        for f, units in self.files.items():
            if f.name == "program":
                continue
            with self.subTest(f.name):
                f.write_text("an older one\n")
                self.dated(f, 5000)
                self.assertEqual(self.restarted(step_back, ETIMES="1000"), self.applied(f, units))
                self.dated(f, 5000)

    def test_a_file_dated_this_second_is_not_ahead_and_a_start_in_it_is_not_older(self):
        # The clock is stopped, at the file's time.
        stopped = 'date() { if [[ $* == +%s ]]; then echo 1800000000; else command date "$@"; fi; }\n'
        for f, units in self.files.items():
            with self.subTest(f.name):
                for other in self.files:
                    os.utime(other, (1700000000,) * 2)
                os.utime(f, (1800000000,) * 2)
                self.assertEqual(self.restarted(stopped, ETIMES="1"), [f"systemctl --no-block restart {u}" for u in units])
                self.assertEqual(self.restarted(stopped, ETIMES="0"), [])
                self.assertEqual(self.verified(stopped, ETIMES="0"), "")
                self.assertEqual(f.stat().st_mtime, 1800000000)

    def test_the_verify_alone_skips_a_time_ahead_and_leaves_it(self):
        tail = "\nnote_1090\nchoose_uat\n" + STEP.read_text().split("\nnote_1090\nchoose_uat\n")[1]
        for f in self.files:
            with self.subTest(f.name):
                self.dated(f, -3600)
                before = f.stat()
                self.calls.write_text("")
                r = self.ok(self.SCRIPT + "VERIFY_ONLY=1" + tail, ETIMES="1000")
                self.assertEqual(r.stderr, "")
                after = f.stat()
                self.assertEqual((before.st_ino, before.st_mtime_ns), (after.st_ino, after.st_mtime_ns))
                self.assertEqual(self.calls.read_text(), "")
                self.dated(f, 5000)

    def test_a_file_dated_ahead_of_the_clock_does_not_hide_a_newer_one(self):
        self.dated(self.t / "program", -3600)
        self.dated(self.t / "units/adsb-uat-writer@.service", 500)
        self.assertIn("adsb-uat-writer@.service changed after", self.verified(ETIMES="1000"))


class Expiry(Harness):
    """978 off on a rig that has recorded it, and on again."""

    def off(self):
        """One state directory is enough, whatever is on the drive, or with no drive."""
        self.station("null")
        (self.t / "lib/uat-air-writer").mkdir()
        return self.install()[1]

    def lines(self, name="service"):
        self.ok(f"trap - EXIT; WORK={self.t}; MIN_FREE_GB=20; render_expire")
        return [ln for ln in (self.t / f"expire.{name}").read_text().splitlines() if ln and ln[0] != "#"]

    def test_a_state_directory_enables_the_timers_and_a_second_run_changes_nothing(self):
        self.assertEqual(self.off(), TIMERS_ON + RUNS)
        self.assertEqual(sorted(str(p.relative_to(self.t / "units")) for p in (self.t / "units").rglob("*.*") if p.is_file()),
                         [EXPIRE, TIMER, f"{E_AIR}.d/10-instance.conf", f"{E_GROUND}.d/10-instance.conf"])
        for i in ("air", "ground"):  # the units' ReadWritePaths= need both
            self.assertEqual((self.t / f"lib/uat-{i}-writer").stat().st_mode & 0o7777, 0o2750)
        self.assertEqual(self.install()[1], RUNS)
        out = self.ok(QUIET + "choose_uat; verify").stdout
        for t, e in ((T_GROUND, E_GROUND), (T_AIR, E_AIR)):
            self.assertIn(f"{t} is enabled and active", out)
            self.assertIn(f"{e} ended well at its last run", out)

    def test_a_new_threshold_is_read_and_the_timers_left(self):
        self.off()
        self.calls.write_text("")
        self.ok(NO_NEED + "ensure_account() { :; }; MIN_FREE_GB=9; choose_uat; install_step")
        self.assertEqual(self.calls.read_text().splitlines(), ["systemctl daemon-reload"] + RUNS)
        self.assertIn("MIN_FREE_GB=13\n", (self.t / "units" / f"{E_GROUND}.d/10-instance.conf").read_text())

    def test_978_back_on_stops_it_before_a_writer_starts(self):
        self.off()
        for u in (E_AIR, E_GROUND):
            self.prop(u, ActiveState="activating")
        self.station('"978"')
        self.fails("978 is on, so its writers expire their own", "choose_uat; verify")
        _, calls = self.install()
        self.assertEqual(calls, [
            "systemctl daemon-reload",
            f"systemctl stop {T_AIR}", f"systemctl disable {T_AIR}",
            f"systemctl stop {T_GROUND}", f"systemctl disable {T_GROUND}",
            f"systemctl stop {E_AIR}", f"systemctl stop {E_GROUND}",
            f"systemctl reenable {AIR}", f"systemctl --no-block start {AIR}",
            f"systemctl reenable {GROUND}", f"systemctl --no-block start {GROUND}"])
        self.ok("verify_expiry_off x")

    def test_the_verify_sees_a_timer_that_is_not_as_installed(self):
        self.off()
        verify = QUIET + "choose_uat; verify"
        for t, e in ((T_GROUND, E_GROUND), (T_AIR, E_AIR)):
            with self.subTest(t):
                self.prop(t, ActiveState="inactive")
                self.fails(f"{t} is inactive, not active", verify)
                self.prop(t, ActiveState="active")
                (self.t / "enabled" / t).unlink()
                self.fails(f"{t} is not enabled", verify)
                (self.t / "enabled" / t).write_text("x")
                self.prop(e, NeedDaemonReload="yes")
                self.fails("has not read the current", verify)
                self.prop(e, NeedDaemonReload="no")
        (self.t / "units" / f"{E_AIR}.d/10-instance.conf").write_text("other")
        self.fails("differs from its render", verify)

    def test_a_timer_with_no_next_elapse_fails(self):
        self.off()
        verify = QUIET + "sleep() { :; }; choose_uat; verify"
        for none in ("", "0", "infinity"):
            self.prop(T_AIR, NextElapseUSecRealtime=none, SubState="waiting")
            self.fails(f"{T_AIR} has no next elapse", verify)
        self.prop(T_AIR, SubState="running")    # its service runs: systemd arms it again afterwards
        self.ok(verify)

    def test_a_state_directory_that_is_gone_or_not_the_accounts_fails(self):
        self.off()
        verify = QUIET + "choose_uat; verify"
        d = self.t / "lib/uat-ground-writer"
        d.chmod(0o2700)
        self.fails("uat-ground-writer is", verify)
        shutil.rmtree(d)
        self.fails("uat-ground-writer is missing", verify)
        self.assertEqual(self.install()[1], RUNS)    # and an install makes it right
        self.ok(verify)

    def run_does(self, unit, body):
        (self.t / "run" / unit).write_text(body)

    def test_a_failed_ground_run_warns_and_air_still_runs(self):
        self.station("null")
        (self.t / "lib/uat-air-writer").mkdir()
        self.run_does(E_GROUND, 'echo failed >"$T/prop/$u.ActiveState"; echo exit-code >"$T/prop/$u.Result"; exit 1')
        r, calls = self.install()
        self.assertEqual(calls[-2:], RUNS)
        self.assertIn(f"{E_GROUND} did not run to a good end (systemctl exit 1)", r.stderr)
        r = self.ok(QUIET + "choose_uat; verify")
        self.assertIn(f"{E_GROUND} FAILED at its last run (Result=exit-code)", r.stderr)
        self.assertIn(f"{E_AIR} ended well", r.stdout)

    def test_a_long_first_run_is_not_waited_for(self):
        self.station("null")
        (self.t / "lib/uat-air-writer").mkdir()
        self.run_does(E_GROUND, 'echo activating >"$T/prop/$u.ActiveState"; exec sleep 30')
        began = time.monotonic()
        r, calls = self.install()
        self.assertLess(time.monotonic() - began, 15)
        self.assertEqual(calls[-2:], RUNS)
        self.assertIn(f"{E_GROUND} had not ended after 1 s", r.stderr)
        self.assertIn(f"{E_GROUND} is running now", self.ok(QUIET + "choose_uat; verify").stdout)

    def test_a_skip_that_is_no_fault_is_told_from_one_that_is(self):
        self.off()
        verify = QUIET + "choose_uat; verify"
        self.prop(E_AIR, ConditionResult="no")
        for env, said in (({"MOUNT": ""}, "no drive is mounted at"), ({}, "is not there, or is empty")):
            r = self.ok(verify, **env)
            self.assertIn(said, r.stdout)
            self.assertNotIn(E_AIR, r.stderr)
        self.prop(E_AIR, Result="exec-condition")
        self.assertIn(f"{E_AIR} SKIPPED A RUN", self.ok(verify).stderr)
        self.prop(E_AIR, ConditionTimestampMonotonic="0")
        r = self.ok(verify)
        self.assertIn(f"{E_AIR} has not been started since the rig booted", r.stdout)
        self.assertNotIn(E_AIR, r.stderr)

    def test_timers_with_no_state_directory_are_seen_and_stopped(self):
        self.off()
        for i in ("air", "ground"):
            shutil.rmtree(self.t / f"lib/uat-{i}-writer")
        self.fails("this rig has never recorded 978", "choose_uat; verify")
        self.assertEqual(self.install()[1], [f"systemctl {v} {t}" for t in (T_AIR, T_GROUND) for v in ("stop", "disable")])
        self.ok("choose_uat; verify")

    def test_the_service(self):
        got = self.lines()
        lib, preflight, writer = f"{self.t}/lib", f"{self.t}/archive", f"{ROOT}/bin/adsb-writer"
        # One stream's, by %i alone: neither instance has a line about the other's directory or program run.
        self.assertEqual([ln for ln in got if ln.startswith(("Condition", "Exec", "ReadWrite"))], [
            f"ConditionPathIsMountPoint={lib}/archive",
            f"ConditionDirectoryNotEmpty={lib}/archive/uat-%i",
            f"ExecCondition=+/usr/bin/grep -qF -e --stream {preflight}",
            f"ExecCondition=+/usr/bin/grep -qF -e --expire-only {writer}",
            f"ExecStartPre=+{preflight} --stream uat-%i",
            f"ExecStart={writer} --stream uat-%i --expire-only --min-free-gb ${{MIN_FREE_GB}}",
            f"ReadWritePaths=-{lib}/archive/uat-%i {lib}/uat-%i-writer"])
        for line in ("Type=oneshot", "TimeoutStartSec=4min", f"User={USER}", f"SupplementaryGroups={GROUP}",
                     "NoNewPrivileges=yes", "ProtectSystem=strict", "IPAddressDeny=any",
                     "RestrictAddressFamilies=AF_UNIX"):
            self.assertIn(line, got)
        text = "\n".join(got)
        self.assertNotRegex(text, r"beast|IPAddressAllow|recording\.lock|uat-(air|ground)")
        self.assertNotRegex(text, r"(?m)^(PrivateDevices|ProtectClock|DevicePolicy|DeviceAllow)=")
        self.assertNotRegex(text, r"(?m)^(Wants|Requires|BindsTo|PartOf|Conflicts|Restart)=")
        self.assertEqual(self.lines("ground"), ["[Service]", "Environment=MIN_FREE_GB=24"])
        self.assertEqual(self.lines("air"), ["[Unit]", f"After={E_GROUND}", "[Service]", "Environment=MIN_FREE_GB=22"])
        self.assertEqual([ln for ln in self.lines("timer") if ln.startswith("On")], ["OnCalendar=*:3/10"])

    def test_an_older_program_skips_the_run(self):
        """systemd skips a unit whose ExecCondition= exits 1 to 254, and fails it at 255."""
        checks = [ln.split("=+", 1)[1].split() for ln in self.lines() if ln.startswith("ExecCondition=")]
        for argv, name in zip(checks, ("archive-preflight", "adsb-writer"), strict=True):
            old = self.t / "old"
            old.write_text("#!/bin/sh\nexit 0\n")
            for path, rc in ((ROOT / "bin" / name, 0), (old, 1), (self.t / "gone", 2)):
                with self.subTest(name, path=path.name):
                    r = subprocess.run(argv[:-1] + [str(path)], stderr=subprocess.DEVNULL)
                    self.assertEqual(r.returncode, rc)

    def test_systemd_accepts_them(self):
        if not shutil.which("systemd-analyze"):
            self.skipTest("no systemd-analyze")
        self.lines()
        files = [str(shutil.copy(self.t / f"expire.{u.split('.')[1]}", self.t / "units" / u))
                 for u in (EXPIRE, TIMER)]
        for i, u in (("ground", E_GROUND), ("air", E_AIR)):
            (self.t / "units" / f"{u}.d").mkdir()
            shutil.copy(self.t / f"expire.{i}", self.t / "units" / f"{u}.d/10-instance.conf")
        # The templates, then each instance with its drop-in.
        for args in (files, [str(self.t / "units" / E_GROUND)], [str(self.t / "units" / E_AIR)]):
            r = subprocess.run(["systemd-analyze", "verify", "--recursive-errors=no", *args],
                               capture_output=True, text=True)
            if "Failed to" in r.stderr and "manager" in r.stderr:
                self.skipTest(r.stderr)
            self.assertEqual((r.returncode, r.stdout + r.stderr), (0, ""))


class Account(Harness):
    def problem(self, pw, groups="adsb-uat", lock="L"):
        self.program(self.t / "bin/getent",
                     f'case $1 in passwd) echo "{pw}" ;; group) echo "$2:x:990:" ;; esac')
        self.program(self.t / "bin/id", f'echo "{groups}"')
        self.program(self.t / "bin/passwd", f'echo "adsb-uat {lock} x"')
        return self.ok("UAT_USER=adsb-uat; account_problem").stdout.strip()

    def test_only_the_account_this_step_makes_passes(self):
        good = "adsb-uat:x:990:990::/nonexistent:/usr/sbin/nologin"
        self.assertEqual(self.problem(good), "")
        for pw, said in ((good.replace(":990:990", ":1000:990"), "not a system UID"),
                         (good.replace(":990:990", ":0:990"), "not a system UID"),
                         (good.replace(":990:990", ":990:100"), "primary group"),
                         (good.replace("/nonexistent", "/home/x"), "home"),
                         (good.replace("/usr/sbin/nologin", "/bin/sh"), "shell")):
            with self.subTest(said):
                self.assertIn(said, self.problem(pw))
        self.assertIn("own group alone", self.problem(good, groups="adsb-uat adsb-operator"))
        self.assertIn("not locked", self.problem(good, lock="P"))

    def test_the_window_sudoers_rule_excludes_it_and_parses(self):
        src = (ROOT / "setup/steps/60-portable-pull.sh").read_text()
        names = "".join(re.findall(r"^(?:GROUP_NAME|SERVICE_USER|UAT_USER|WINDOW|NEW_WINDOW|SYSTEMCTL)=.*\n", src, re.M))
        render = re.search(r"^render_sudoers\(\) \{\n.*?^\}\n", src, re.M | re.S).group(0)
        subprocess.run(["bash", "-c", names + render + f"WORK={self.t}; render_sudoers"], check=True)
        rule = self.t / "sudoers"
        self.assertIn("\n%adsb-operator,!adsb-receiver,!adsb-uat ALL=(root) NOPASSWD: ", rule.read_text())
        visudo = shutil.which("visudo") or "/usr/sbin/visudo"
        if os.path.exists(visudo):
            r = subprocess.run([visudo, "-cf", str(rule)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


class Unit(Harness):
    def lines(self):
        self.ok(f"trap - EXIT; WORK={self.t}; render_unit; MIN_FREE_GB=20; render_dropin air; render_dropin ground")
        return [ln for ln in (self.t / "unit").read_text().splitlines() if ln and ln[0] != "#"]

    def test_the_unit(self):
        got = self.lines()
        lib = f"{self.t}/lib"
        for line in (f"User={USER}", f"SupplementaryGroups={GROUP}", "NoNewPrivileges=yes",
                     "CapabilityBoundingSet=", "ProtectSystem=strict", "Restart=on-failure", "RestartSec=30s",
                     f"ReadWritePaths=-{lib}/archive/uat-%i {lib}/uat-%i-writer", "StartLimitIntervalSec=0",
                     "IPAddressDeny=any", "IPAddressAllow=localhost", "Wants=a\\x2db.mount",
                     f"ExecStart={ROOT}/bin/adsb-writer --stream uat-%i --min-free-gb ${{MIN_FREE_GB}}"):
            self.assertIn(line, got)
        self.assertEqual([ln for ln in got if ln.startswith("ExecStartPre=")], [
            f"ExecStartPre=/usr/bin/grep -qF -e --stream {self.t}/archive",
            f"ExecStartPre=+{self.t}/clock", f"ExecStartPre=+{self.t}/archive --stream uat-%i"])
        text = "\n".join(got)
        self.assertNotIn("recording.lock", text)
        # Each would close the cgroup to the block devices the '+' preflight reads.
        self.assertNotRegex(text, r"(?m)^(PrivateDevices|ProtectClock|DevicePolicy|DeviceAllow)=")
        self.assertNotRegex(text, r"(?m)^(Requires|BindsTo|PartOf|Conflicts)=")

    def test_the_first_check_tells_this_preflight_from_one_before_978(self):
        for text, rc in (((ROOT / "bin/archive-preflight").read_text(), 0), ("#!/bin/sh\nexit 0\n", 1)):
            (self.t / "p").write_text(text)
            self.assertEqual(subprocess.run(["grep", "-qF", "-e", "--stream", str(self.t / "p")]).returncode, rc)

    def test_the_thresholds_are_over_the_1090_one(self):
        self.lines()
        self.assertIn("\nEnvironment=MIN_FREE_GB=22\n", (self.t / "dropin.air").read_text())
        self.assertIn("\nEnvironment=MIN_FREE_GB=24\n", (self.t / "dropin.ground").read_text())
        self.assertEqual(self.ok("MIN_FREE_GB=1234567.5; threshold air").stdout, "1234569.5\n")

    def test_systemd_accepts_it(self):
        if not shutil.which("systemd-analyze"):
            self.skipTest("no systemd-analyze")
        (self.t / "clock").write_text("#!/bin/sh\n")
        self.lines()
        f = self.t / "units/adsb-uat-writer@.service"
        shutil.copy(self.t / "unit", f)
        r = subprocess.run(["systemd-analyze", "verify", "--recursive-errors=no", str(f)],
                           capture_output=True, text=True)
        if "Failed to" in r.stderr and "manager" in r.stderr:
            self.skipTest(r.stderr)
        self.assertEqual((r.returncode, r.stdout + r.stderr), (0, ""))


class Running(Harness):
    """The verify's readings, on the real writer recording a made-up dump978."""

    def setUp(self):
        super().setUp()
        self.lib = self.t / "lib"
        for d in ("archive/uat-air", "archive/uat-ground", "archive/beast", "archive/spool", "writer",
                  "uat-air-writer", "uat-ground-writer"):
            (self.lib / d).mkdir(parents=True, exist_ok=True)
        # What is not the air instance's is not writable, as ProtectSystem=strict makes it on a rig.
        for d in ("archive", "archive/uat-ground", "archive/beast", "archive/spool", "writer", "uat-ground-writer"):
            (self.lib / d).chmod(0o555)
            self.addCleanup((self.lib / d).chmod, 0o755)

    def writer(self, port, *last):
        d = self.lib / "uat-air-writer"
        p = subprocess.Popen(
            [sys.executable, str(ROOT / "bin/adsb-writer"), "--archive", str(self.lib / "archive/uat-air"),
             "--status", str(d / "writer.json"), "--lock", str(d / "writer.lock"), "--no-position",
             "--source", f"127.0.0.1:{port}", *(last or ("--stream", "uat-air", "--min-free-gb", "2"))],
            stderr=subprocess.DEVNULL)
        self.addCleanup(p.wait)
        self.addCleanup(p.kill)
        self.prop(AIR, MainPID=p.pid, SubState="running", ActiveState="active")
        for _ in range(100):
            if (d / "writer.json").exists() and list((self.lib / "archive/uat-air").glob("*/*.part")):
                break
            time.sleep(0.05)
        return p.pid

    def listen(self):
        s = socket.create_server(("127.0.0.1", 0))
        self.addCleanup(s.close)
        return s.getsockname()[1]

    def test_a_recording_writer_is_read(self):
        self.writer(self.listen())
        r = self.ok("UAT_SERIAL=978 UAT_DEV=3-2; W_GROUPS=1; wait_recording air 5; verify_file air;"
                    " verify_reach air; verify_connected air; runs_as_set air $W_PID; restart_reason air")
        for said in ("linktype 148", "may write its own two directories", "is connected to port"):
            self.assertIn(said, r.stdout)

    def test_a_1090_file_is_not_taken_for_a_978_one(self):
        self.writer(self.listen(), "--stream", "uat-air", "--min-free-gb", "2")
        self.fails("not a nanosecond pcap with linktype 148",
                   'wait_recording air 5; LINKTYPE_HEX="93 00 00 00"; verify_file air')

    def test_a_writer_that_could_write_beast_fails(self):
        self.writer(self.listen())
        (self.lib / "archive/beast").chmod(0o755)
        self.fails("may write something other than exactly", "wait_recording air 5; verify_reach air")

    def test_a_question_that_cannot_be_asked_is_not_a_refusal(self):
        self.program(self.t / "bin/nsenter", "echo no such process >&2; exit 1")
        self.fails("could not ask what", "W_PID=1; verify_reach air")

    def test_other_settings_are_seen_on_the_command_line(self):
        self.writer(self.listen(), "--stream", "uat-air", "--min-free-gb", "1")
        self.assertIn("does not have --stream uat-air --min-free-gb 2", self.ok("restart_reason air").stdout)

    def test_a_program_replaced_since_the_start_is_seen(self):
        self.writer(self.listen())
        newer = self.t / "newer"
        newer.write_text("")
        os.utime(newer, (time.time() - 500,) * 2)
        self.assertIn(f"{newer} changed after", self.ok(f"WRITER={newer}; restart_reason air", ETIMES="1000").stdout)

    def test_no_dump978_is_a_warning(self):
        s = socket.create_server(("127.0.0.1", 0))
        port = s.getsockname()[1]
        s.close()
        self.writer(port)
        for dev, said in (("", "is not plugged in"), ("3-2", "with the stick in")):
            r = self.ok(f"UAT_SERIAL=978 UAT_DEV={dev}; verify_connected air")
            self.assertIn("RECORDS NO 978", r.stderr)
            self.assertIn(said, r.stderr)

    def test_an_open_port_the_writer_does_not_reach_fails(self):
        s = socket.create_server(("127.0.0.1", 0))
        port = s.getsockname()[1]
        s.close()
        self.writer(port)
        (self.t / "ss").write_text("LISTEN 0 128 127.0.0.1:30978 0.0.0.0:*\n")
        self.fails("has not connected to it", "UAT_SERIAL=978 UAT_DEV=3-2; verify_connected air")

    def test_a_link_in_place_of_the_status_is_not_followed(self):
        (self.t / "other.json").write_text('{"pid": 1, "state": "recording", "connected": true}')
        f = self.lib / "uat-air-writer/writer.json"
        f.symlink_to(self.t / "other.json")
        self.assertEqual(self.ok('read_status air; echo "[$J_PID$J_STATE]"').stdout, "[]\n")
        f.unlink()
        f.write_text('{"pid": 7, "state": "a b\\u001b[2J", "connected": true}')
        self.assertEqual(self.ok('read_status air; echo "[$J_PID $J_STATE $J_CONNECTED]"').stdout,
                         "[7 a?b??2J True]\n")


class NotRecording(Harness):
    def test_a_drive_out_or_a_clock_not_set_warns_and_passes(self):
        for env in ({"CLOCK_RC": "2"}, {"ARCHIVE_RC": "2"}):
            with self.subTest(env):
                r = self.ok("why_not_recording air", **env)
                self.assertIn("IS NOT RECORDING", r.stderr)

    def test_a_preflight_that_cannot_run_fails(self):
        self.fails("could not run its check", "why_not_recording air", ARCHIVE_RC="1")

    def refused(self, **kw):
        d = self.t / "lib/uat-air-writer"
        d.mkdir(exist_ok=True)
        (d / "writer.json").write_text(json.dumps({"pid": 1, "state": "refused", **kw}))

    @staticmethod
    def ago(s):
        return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - s))

    def test_a_drive_too_full_warns_and_passes(self):
        for s in (0, 100):
            self.refused(updated_at=self.ago(s))
            self.assertIn("free space is under its threshold", self.ok("why_not_recording air").stderr)

    def test_an_old_refusal_does_not_excuse_a_later_fault(self):
        # Old, dated ahead, or with no usable time.
        for kw in ({"updated_at": self.ago(200)}, {"updated_at": self.ago(-600)}, {"updated_at": None},
                   {"updated_at": "soon"}, {}):
            with self.subTest(kw):
                self.refused(**kw)
                self.fails("is not recording, and both its preflights pass", "why_not_recording air")

    def test_ready_and_not_recording_fails(self):
        self.prop(AIR, ActiveState="activating", SubState="auto-restart", MainPID=0)
        self.fails("is not recording, and both its preflights pass", "why_not_recording air")


class Process(Harness):
    def judge(self, uid=None, groups=None, nnp=1):
        uid = os.getuid() if uid is None else uid
        gid = os.getgid()
        (self.t / "status").write_text(
            f"Name:\tpython3\nUid:\t{uid}\t{uid}\t{uid}\t{uid}\n"
            f"Groups:\t{gid if groups is None else groups} \nNoNewPrivs:\t{nnp}\n")
        self.program(self.t / "bin/cat", f'exec /usr/bin/cat "{self.t}/status"')
        return "W_PID=1; runs_as_set() { :; }; verify_process air; echo \"[$W_GROUPS]\""

    def test_the_account_its_groups_and_no_new_privileges(self):
        self.assertIn(f"[{os.getgid()}]", self.ok(self.judge()).stdout)
        self.fails("does not run as", self.judge(uid=0))
        self.fails("does not have the group", self.judge(groups=""))
        self.fails("has the group 99999", self.judge(groups=f"{os.getgid()} 99999"))
        self.fails("can gain privileges", self.judge(nnp=0))


class Writer1090(Harness):
    U = "adsb-writer.service"

    def judge(self, change, serial="978"):
        self.station(serial)
        self.prop(self.U, ActiveState="active", SubState="running", InvocationID="aa")
        return f"UAT_SERIAL={serial}; note_1090; {change} verify_1090_untouched"

    def changes(self):
        """A new run of it, and a run that has failed and waits for its retry."""
        return (f'echo bb >"$T/prop/{self.U}.InvocationID";',
                f'echo activating >"$T/prop/{self.U}.ActiveState";')

    def test_the_same_run_passes_and_another_fails(self):
        self.assertIn("still in the run", self.ok(self.judge("")).stdout)
        for change in self.changes():
            self.fails("was restarted, or has failed", self.judge(change))

    def test_with_the_drive_out_it_is_a_warning(self):
        for said, env in (("no device is labeled adsb-archive", {"DEVS": ""}),
                          ("more than one device", {"DEVS": "/dev/sdz1\\n/dev/sdy1"}),
                          ("nothing is mounted at", {"MOUNT": ""}),
                          ("is mounted from /dev/sdy1", {"MOUNT": "/dev/sdy1 rw"}),
                          ("is mounted read-only", {"MOUNT": "/dev/sdz1 ro,noatime"})):
            for change in self.changes():
                with self.subTest(said, change=change):
                    r = self.ok(self.judge(change), **env)
                    self.assertIn("the archive drive is out or not usable: ", r.stderr)
                    self.assertIn(said, r.stderr)

    def test_with_the_drive_mounted_and_refused_by_the_1090_preflight_it_is_a_warning(self):
        said = "the probe failed as adsb-receiver in beast"
        for change in self.changes():
            r = self.ok(self.judge(change), PREFLIGHT=f"==> probe\nxx  NOT READY: {said}")
            self.assertIn(f"not usable: {said}", r.stderr)
            # What it logs when it is ready, or could not take 978's lock, excuses nothing.
            for line in ("==> READY: /dev/sdz1", "xx  CHECK FAILED TO RUN: could not take the lock"):
                self.fails("was restarted, or has failed", self.judge(change), PREFLIGHT=line)

    def test_without_978_it_is_a_warning(self):
        for change in self.changes():
            r = self.ok(self.judge(change, serial=""))
            self.assertIn("there is no 978 on this rig to have caused it", r.stderr)

    def test_the_1090_preflight_is_not_run(self):
        # It renames .part files, and the 1090 writer may be starting again.
        for env in ({}, {"DEVS": ""}):
            self.assertNotRegex(self.bash(self.judge(self.changes()[1]), **env).stdout, r"(?m)^archive ")

    def test_a_maintenance_window_is_a_warning(self):
        r = self.ok(self.judge(f'echo inactive >"$T/prop/{self.U}.ActiveState";'))
        self.assertIn("HAS BEEN STOPPED", r.stderr)

    def test_one_not_running_before_is_not_judged(self):
        self.assertIn("was not running", self.ok("note_1090; verify_1090_untouched").stdout)


if __name__ == "__main__":
    unittest.main()
