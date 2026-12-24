# SPDX-License-Identifier: Apache-2.0
#
# Steps 45 and 75 around lib.sh's stop_for_repair: a repair stops the unit's timer, and the step
# leaves it running again whether it finishes (its install starts it) or dies (its EXIT trap does,
# restart_stopped_timer), with the step's own exit status. A timer that was not active before, or
# that station.yml disables, is not started by the trap.
#
# The steps are not run: they need root. Each one's EXIT trap line and its repair and install_step
# functions are taken as written and run under setup/lib.sh with set -euo pipefail, as the test
# user, on a scratch directory whose wrong mode is the repair's work. The rest of the step
# (account, package, key, file installs) is stubbed, and systemctl is a stub on PATH that keeps
# each unit's state in files. Needs bash and GNU coreutils.

import os
import pathlib
import re
import shlex
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
LIB = ROOT / "setup/lib.sh"

# $U/<fact>.<unit> is a file: active, notloaded, stopfails, startfails, enabled.
SYSTEMCTL = """#!/bin/sh
echo "$*" >>"$U/log"
for u; do :; done
case "$*" in
  "show -p LoadState"*) if [ -e "$U/notloaded.$u" ]; then echo not-found; else echo loaded; fi ;;
  "show -p ActiveState"*) if [ -e "$U/active.$u" ]; then echo active; else echo inactive; fi ;;
  show*) echo no ;;
  "stop "*) [ ! -e "$U/stopfails.$u" ] || exit 1; rm -f "$U/active.$u" ;;
  "start "*|"restart "*) [ ! -e "$U/startfails.$u" ] || exit 1; : >"$U/active.$u" ;;
  is-active*) [ -e "$U/active.$u" ] ;;
  is-enabled*) if [ -e "$U/enabled.$u" ]; then echo enabled; else echo disabled; exit 1; fi ;;
  "enable "*) : >"$U/enabled.$u" ;;
  "disable "*) rm -f "$U/enabled.$u" ;;
esac
"""

STUBS = """
USER_=$(id -un) GROUP_=$(id -gn)
SRC=$T/run.sh UNIT_DIR=$T/units CHANGED=0
UPLOADER=$T/prog HEALTH=$T/prog CONF=$T/conf PKGS=(x)
UPLOAD_USER=$USER_ UPLOAD_GROUP=$GROUP_ HEALTH_USER=$USER_ HEALTH_GROUP=$GROUP_
STATE_DIR=$T/lib/x CACHE_DIR=$T/cache/x
maybe_die() { echo "at $1"; [[ ${DIE_AT:-} != "$1" ]] || exit "${DIE_RC:-1}"; }
read_block() { ENABLED=$WANT; }
check_cred() { maybe_die cred; }
ensure_account() { maybe_die account; }
ensure_secrets() { maybe_die secrets; }
apt_ensure() { maybe_die apt; }
render_service() { :; }
render_timer() { :; }
need_reload() { return 1; }
install_if_changed() { maybe_die "${2##*/}"; }
"""


def function(src, name):
    start = src.find(f"\n{name}() {{\n")
    end = src.find("\n}\n", start)
    if start < 0 or end < 0:
        raise AssertionError(f"{name} not found; update this test")
    return src[start:end + 3]


class TimerRestart:
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.t = pathlib.Path(tmp.name)
        for d in ("bin", "u", "units", "lib/x", "cache", "work"):
            (self.t / d).mkdir(parents=True)
        self.d = self.t / "lib/x"
        (self.d / "state.json").write_text("{}")
        self.d.chmod(0o755)  # the repair's work
        (self.t / "bin/systemctl").write_text(SYSTEMCTL)
        (self.t / "bin/systemctl").chmod(0o755)
        self.fact("active", self.TIMER)
        self.fact("enabled", self.TIMER)

    def fact(self, what, unit):
        (self.t / "u" / f"{what}.{unit}").touch()

    def is_(self, what, unit=None):
        return (self.t / "u" / f"{what}.{unit or self.TIMER}").exists()

    def calls(self, verb):
        log = self.t / "u/log"
        return [c for c in log.read_text().splitlines() if c.startswith(verb + " ")] if log.exists() else []

    def step(self, die_at="", die_rc=1, want="true"):
        src = (ROOT / "setup/steps" / self.STEP).read_text()
        traps = re.findall(r"^trap '[^']*' EXIT$", src, re.M)
        self.assertEqual(len(traps), 1)
        script = self.t / "run.sh"
        script.write_text(
            "set -euo pipefail\n" f"source {shlex.quote(str(LIB))}\nT={shlex.quote(str(self.t))}\n"
            f"TIMER={self.TIMER} SERVICE={self.SERVICE} WANT={want}\nWORK=$T/work\n{traps[0]}\n"
            + STUBS + function(src, self.REPAIR) + function(src, "install_step") + "install_step\n")
        env = dict(os.environ, PATH=f"{self.t}/bin:{os.environ['PATH']}", U=str(self.t / "u"),
                   DIE_AT=die_at, DIE_RC=str(die_rc))
        r = subprocess.run(["bash", str(script)], capture_output=True, text=True, timeout=60, env=env)
        self.assertFalse((self.t / "work").exists(), "the trap no longer removes $WORK")
        return r

    def test_a_run_that_finishes_starts_the_timer_once(self):
        r = self.step()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.calls("stop"), [f"stop {self.TIMER}", f"stop {self.SERVICE}"])
        self.assertEqual(self.calls("start"), [f"start {self.TIMER}"])
        self.assertTrue(self.is_("active"))
        self.assertEqual(r.stderr, "")

    def test_a_death_after_the_repair_starts_the_timer_and_keeps_the_exit_status(self):
        for at in ("prog", self.SERVICE, self.TIMER):
            with self.subTest(at=at):
                self.d.chmod(0o755)
                (self.t / "work").mkdir(exist_ok=True)
                (self.t / "u/log").unlink(missing_ok=True)
                r = self.step(die_at=at, die_rc=100)
                self.assertEqual(r.returncode, 100)
                self.assertEqual(self.calls("start"), [f"start {self.TIMER}"])
                self.assertTrue(self.is_("active"))
                self.assertIn("is started again", r.stderr)

    def test_what_can_refuse_comes_before_the_stop(self):
        for at in self.BEFORE:
            with self.subTest(at=at):
                (self.t / "work").mkdir(exist_ok=True)
                r = self.step(die_at=at)
                self.assertEqual(r.returncode, 1)
                self.assertIn(f"at {at}\n", r.stdout)
                self.assertEqual(self.calls("stop") + self.calls("start"), [])

    def test_a_timer_not_active_before_is_not_started_by_the_trap(self):
        (self.t / "u" / f"active.{self.TIMER}").unlink()
        self.assertEqual(self.step(die_at="prog").returncode, 1)
        self.assertEqual(self.calls("start"), [])

    def test_a_failing_stop_leaves_the_directory_and_the_timer_running(self):
        for unit in (self.TIMER, self.SERVICE):
            with self.subTest(unit=unit):
                (self.t / "work").mkdir(exist_ok=True)
                self.fact("stopfails", unit)
                r = self.step()
                self.assertEqual(r.returncode, 1)
                self.assertIn(f"could not stop {unit}", r.stderr)
                self.assertEqual(self.d.stat().st_mode & 0o777, 0o755)
                self.assertTrue(self.is_("active"))
                (self.t / "u" / f"stopfails.{unit}").unlink()

    def test_units_not_loaded_are_not_stopped(self):
        for unit in (self.TIMER, self.SERVICE):
            self.fact("notloaded", unit)
        (self.t / "u" / f"active.{self.TIMER}").unlink()
        r = self.step()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.calls("stop"), [])
        self.assertEqual(self.d.stat().st_mode & 0o777, 0o700)
        self.assertTrue(self.is_("active"))  # the install's own start

    def test_a_restart_that_fails_is_said_and_keeps_the_exit_status(self):
        self.fact("startfails", self.TIMER)
        r = self.step(die_at="prog", die_rc=7)
        self.assertEqual(r.returncode, 7)
        self.assertIn(f"systemctl start {self.TIMER}", r.stderr)


class Step45(TimerRestart, unittest.TestCase):
    STEP, REPAIR = "45-uploader.sh", "repair_dir"
    TIMER, SERVICE = "adsb-uploader.timer", "adsb-uploader.service"
    BEFORE = ("cred", "account", "apt")

    def test_a_disabled_uploaders_timer_is_never_started(self):
        for at in ("prog", ""):
            with self.subTest(die_at=at):
                self.d.chmod(0o755)
                (self.t / "work").mkdir(exist_ok=True)
                self.fact("active", self.TIMER)
                self.step(die_at=at, want="false")
                self.assertEqual(self.calls("start"), [])
                self.assertFalse(self.is_("active"))


class Step75(TimerRestart, unittest.TestCase):
    STEP, REPAIR = "75-stationary-health.sh", "repair_state_dir"
    TIMER, SERVICE = "adsb-health.timer", "adsb-health.service"
    BEFORE = ("account", "secrets")


if __name__ == "__main__":
    unittest.main()
