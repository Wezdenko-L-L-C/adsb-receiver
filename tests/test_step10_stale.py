# SPDX-License-Identifier: Apache-2.0
#
# setup/steps/10-decoder.sh's judging of the running readsb by its files' times: the unit, the
# drop-in and the defaults. A file dated ahead of the clock is given the time now and readsb is
# restarted once; the verify changes nothing on disk and skips such a file.
#
# The step itself is not run: it needs root, apt, a readsb build and a stick. The test takes the
# functions below and the verify's own block, as written, out of the step (each extraction is
# asserted) and runs them under setup/lib.sh, with set -euo pipefail as the step has it. The paths
# point into a scratch directory, and "root:root" is the test's own user. A copy of bash stands for
# readsb: the stub systemctl starts a new one on a restart, so file times and ps are compared for
# real. ps and date are stubs that answer truly unless a test sets otherwise. Not covered: the plugdev
# and stick checks (test_step10_stick_by_serial.py has the stick's). Needs bash.

import os
import pathlib
import re
import shutil
import signal
import subprocess
import tempfile
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
STEP = ROOT / "setup/steps/10-decoder.sh"
FUNCS = ("install_if_changed", "readsb_restart_reason", "install_readsb_service")
FILES = ("unit", "dropin", "defaults")
RESTART = "systemctl restart readsb"
RELOAD = "systemctl daemon-reload"

STUBS = {
    "systemctl": r'''
case $* in
  *MainPID*) cat "$T/pid" ;;
  *ActiveState*) echo active ;;
  *FragmentPath*) echo "$T/etc/unit" ;;
  *NeedDaemonReload*) echo no ;;    # also after a re-date: the time systemd loaded can be later
  "restart readsb")
    echo "systemctl $*" >>"$T/calls"
    if [[ -s $T/pid ]]; then kill "$(cat "$T/pid")"; fi
    "$T/readsb" -c 'read -r x' <>"$T/fifo" >/dev/null 2>&1 &
    echo $! >"$T/pid"
    for ((i = 0; i < 200; i++)); do
      [[ $(readlink "/proc/$!/exe") == "$T/readsb" ]] && break
      sleep 0.01
    done ;;
  show*|is-active*) ;;
  *) echo "systemctl $*" >>"$T/calls" ;;
esac''',
    # ETIMES: how long readsb is said to have run. LATER: seconds the clock is ahead of the files'.
    "ps": 'if [[ -n ${ETIMES:-} ]]; then echo "$ETIMES"; else exec /usr/bin/ps "$@"; fi',
    "date": 'if [[ $* == +%s ]]; then echo $((${NOW:-$(/usr/bin/date +%s)} + ${LATER:-0})); '
            'else exec /usr/bin/date "$@"; fi',
}


class Stale(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.t = t = pathlib.Path(tmp.name).resolve()
        for d in ("bin", "work", "etc", "etc/readsb.service.d"):
            (t / d).mkdir()
            (t / d).chmod(0o755)
        for name, body in STUBS.items():
            p = t / "bin" / name
            p.write_text("#!/usr/bin/env bash\n" + body + "\n")
            p.chmod(0o755)
        self.calls = t / "calls"
        self.files = {"unit": t / "etc/unit", "dropin": t / "etc/readsb.service.d/dropin",
                      "defaults": t / "etc/defaults"}
        src = STEP.read_text()
        funcs = []
        # redate_if_ahead is not asserted, so that the tests below, not this, fail without it.
        for name in FUNCS + ("redate_if_ahead",):
            m = re.search(rf"^{name}\(\) \{{\n.*?^\}}\n", src, re.M | re.S)
            if name in FUNCS:
                self.assertIsNotNone(m, f"{name} not found in {STEP}; update this test")
            funcs.append(m.group(0) if m else "")
        block = re.search(r"^  if systemctl is-active --quiet readsb; then\n    reason=.*?^  fi\n", src, re.M | re.S)
        self.assertIsNotNone(block, "the verify's block was not found; update this test")
        me = subprocess.run("echo $(id -un):$(id -gn)", shell=True, capture_output=True,
                            text=True, check=True).stdout.strip()
        self.harness = t / "harness.sh"
        self.harness.write_text(
            "set -euo pipefail\n"
            f"source {ROOT / 'setup/lib.sh'}\n"
            + "".join(funcs).replace("root:root", me)
            + "verify_running() {\n  local reason\n" + block.group(0) + "}\n"
            f"CHANGED=0 REDATED=0 WORK={t}/work READSB_BIN={t}/readsb\n"
            f"UNIT_FILE={self.files['unit']} DROPIN={self.files['dropin']} DEFAULTS={self.files['defaults']}\n"
            "trusted_dir() { :; }\n"
            'sleep() { echo "sleep $*" >>"$T/calls"; command sleep "$@"; }\n'
            "enabled_at_etc() { :; }\n"
            "installed_device() { :; }\n"
            "getent() { echo plugdev:x:46:; }\n"
            'awk() { echo " 46"; }\n'
            'render_readsb() { cp "$T"/render/* "$WORK"; }\n'
            '"$@"\n')
        (t / "render").mkdir()
        for name in FILES:
            self.render(name, "first")
        os.mkfifo(t / "fifo")
        shutil.copy(shutil.which("bash"), t / "readsb")
        (t / "pid").write_text("")
        self.addCleanup(self.stop)
        subprocess.run(["bash", str(t / "bin/systemctl"), "restart", "readsb"], check=True, env=self.env())
        self.installed()
        for name in FILES:
            self.dated(name, -5000)

    def stop(self):
        pid = (self.t / "pid").read_text()
        if pid:
            os.kill(int(pid), signal.SIGKILL)

    def env(self, **env):
        return dict(os.environ, PATH=f"{self.t / 'bin'}:{os.environ['PATH']}", T=str(self.t), **env)

    def render(self, name, text):
        rendered = {"unit": "readsb.service", "dropin": "readsb.dropin", "defaults": "readsb.default"}
        (self.t / "render" / rendered[name]).write_text(f"{name} {text}\n")

    def dated(self, name, offset):
        t = int(time.time()) + offset
        os.utime(self.files[name], (t, t))
        return t

    def mtime(self, name):
        return self.files[name].stat().st_mtime

    def bash(self, script, **env):
        return subprocess.run(["bash", str(self.harness), "eval", script], env=self.env(**env),
                              capture_output=True, text=True, timeout=60)

    def installed(self, **env):
        """The restarts of one install."""
        self.calls.write_text("")
        r = self.bash("install_readsb_service", **env)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.said = r.stdout
        return [c for c in self.calls.read_text().splitlines() if c == RESTART]

    def verified(self, **env):
        self.calls.write_text("")
        r = self.bash("verify_running", **env)
        self.assertEqual(self.calls.read_text(), "")
        return r

    def assert_verified(self, **env):
        r = self.verified(**env)
        self.assertEqual((r.returncode, r.stderr), (0, ""), r.stdout)

    def test_a_file_newer_than_readsb_restarts_it_and_fails_the_verify(self):
        self.assertEqual(self.installed(ETIMES="1000"), [])
        self.assert_verified(ETIMES="1000")
        for name in FILES:
            with self.subTest(name):
                t = self.dated(name, -500)
                r = self.verified(ETIMES="1000")
                self.assertEqual(r.returncode, 1, r.stdout)
                self.assertIn(f"{self.files[name]} changed after readsb", r.stderr)
                self.assertEqual(self.installed(ETIMES="1000"), [RESTART])
                self.assertEqual(self.mtime(name), t)
                self.assertEqual(self.installed(ETIMES="100"), [])
                self.dated(name, -5000)

    def test_a_file_dated_ahead_is_given_the_time_now_and_restarts_readsb_once(self):
        for name in FILES:
            with self.subTest(name):
                self.dated(name, 3600)
                before = int(time.time())
                self.assertEqual(self.installed(), [RESTART])
                self.assertIn(f"{self.files[name]} is dated ahead of the clock", self.said)
                self.assertGreaterEqual(self.mtime(name), before)
                self.assertLessEqual(self.mtime(name), time.time())
                # At once, by the real ps: the restart does not read as before the new time.
                self.assert_verified()
                self.assertEqual(self.installed(), [])
                self.assert_verified()
                self.dated(name, -5000)

    def test_a_file_dated_ahead_restarts_readsb_a_second_after_it_and_a_unit_is_reloaded_first(self):
        # ETIMES=0: readsb is never older than the new time, so the re-date alone is the reason.
        # systemd answers that it needs no reload.
        for name in FILES:
            with self.subTest(name):
                self.dated(name, 3600)
                self.assertEqual(self.installed(ETIMES="0"), [RESTART])
                self.assertIn("restarting readsb: its unit, drop-in or defaults was dated ahead", self.said)
                reload = [] if name == "defaults" else [RELOAD]
                self.assertEqual(self.calls.read_text().splitlines(), ["sleep 1"] + reload + [RESTART])
                self.dated(name, -5000)
        self.assertEqual(self.installed(ETIMES="0"), [])
        self.assertEqual(self.calls.read_text(), "")

    def test_the_verify_skips_a_file_dated_ahead_and_leaves_its_time(self):
        for name in FILES:
            with self.subTest(name):
                t = self.dated(name, 3600)
                self.assert_verified(ETIMES="1000")
                self.assertEqual(self.mtime(name), t)
                self.dated(name, -5000)

    def test_a_file_dated_ahead_does_not_hide_a_newer_one_from_the_verify(self):
        self.dated("unit", 3600)
        self.dated("defaults", -500)
        self.assertIn(f"{self.files['defaults']} changed after", self.verified(ETIMES="1000").stderr)

    def test_a_time_the_clock_passes_before_the_verify_fails_it_and_the_next_install_restarts_once(self):
        # The clock stepped back after the install, so the file's time was ahead, then was passed.
        self.dated("dropin", 3600)
        later = {"LATER": "7200"}
        r = self.verified(ETIMES="7000", **later)
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn(f"{self.files['dropin']} changed after", r.stderr)
        self.assertEqual(self.installed(ETIMES="7000", **later), [RESTART])
        self.assertEqual(self.installed(ETIMES="100", **later), [])
        self.assert_verified(ETIMES="100", **later)

    def test_a_file_dated_now_is_not_ahead(self):
        now = self.dated("unit", 0)
        # A readsb started in that second is not older; one started before it is.
        self.assertEqual(self.installed(NOW=str(now), ETIMES="0"), [])
        self.assertNotIn("dated ahead", self.said)
        self.assertEqual(self.installed(NOW=str(now), ETIMES="1"), [RESTART])
        self.assertEqual(self.mtime("unit"), now)

    def test_a_file_this_run_changed_restarts_readsb_whatever_its_time(self):
        for name in FILES:
            # The new file's time is ahead of the clock; then, before readsb's start.
            for case, env in (("ahead", {"LATER": "-3600", "ETIMES": "1000"}),
                              ("before the start", {"LATER": "3600", "ETIMES": "10"})):
                with self.subTest(name, case=case):
                    self.render(name, case)
                    self.assertEqual(self.installed(**env), [RESTART])
                    for f in FILES:
                        self.dated(f, -9000)
                    self.assertEqual(self.installed(ETIMES="100"), [])


if __name__ == "__main__":
    unittest.main()
