# SPDX-License-Identifier: Apache-2.0
#
# setup/steps/06-journal.sh's decision to restart journald under update.sh, by the drop-in's time
# against how long journald has run: a drop-in dated ahead of the clock is given the time now and
# journald is restarted once; a run by hand and the verify leave the drop-in's time alone.
#
# The step itself is not run: it needs root and systemd. The test takes the step's functions, as
# written, and runs them under setup/lib.sh with set -euo pipefail as the step has it. The paths
# point into a scratch directory, and "root:root" is the test's own user. systemctl, ps
# and journalctl are stubs: a restart records the time as journald's start, and ps answers how long
# ago that is. journald is taken
# to have a file open under /var, except where a test says otherwise. Not covered: the flush, the
# stream checks and the verify's read-back from disk. Needs bash.

import os
import pathlib
import re
import subprocess
import tempfile
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
STEP = ROOT / "setup/steps/06-journal.sh"
RESTART = "restart systemd-journald.service"

STUBS = {
    "systemctl": '''
case $1 in
  restart) echo "$*" >>"$T/calls"; date +%s >"$T/start" ;;
  is-active) exit 3 ;;
  show) echo 1 ;;
esac''',
    "ps": 'echo "   $(($(date +%s) - $(cat "$T/start")))"',
    "journalctl": ":",
}


class Restart(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.t = t = pathlib.Path(tmp.name).resolve()
        for d in ("bin", "work", "conf", "journal"):
            (t / d).mkdir()
            (t / d).chmod(0o755)
        for name, body in STUBS.items():
            p = t / "bin" / name
            p.write_text("#!/usr/bin/env bash\n" + body + "\n")
            p.chmod(0o755)
        src = STEP.read_text()
        funcs = re.findall(r"^[a-z_0-9]+\(\) \{\n.*?^\}\n", src, re.M | re.S)
        self.assertGreater(len(funcs), 10, "the step's functions were not found; update this test")
        me = subprocess.run("echo $(id -un):$(id -gn)", shell=True, capture_output=True,
                            text=True, check=True).stdout.strip()
        self.dropin, self.calls = t / "conf/60-test.conf", t / "calls"
        self.harness = t / "harness.sh"
        self.harness.write_text(
            "set -euo pipefail\n"
            f"source {ROOT / 'setup/lib.sh'}\n"
            + "".join(funcs).replace("root:root", me)
            + f"DROPIN_DIR={t}/conf DROPIN={self.dropin} JOURNAL_DIR={t}/journal WORK={t}/work\n"
            "STORAGE=persistent MAX_USE=200M MID=mid JOURNALD=systemd-journald.service FLUSH_BOUND=30\n"
            "STREAM_UNITS=() CHANGED=0 FD_BEFORE='?'\n"
            "declare -A BEFORE=()\n"
            "trusted_dir() { :; }\n"
            'sleep() { echo "sleep $*" >>"$T/calls"; command sleep "$@"; }\n'
            "tmpfiles() { :; }\n"
            "check_streams() { :; }\n"
            'read_cat_config() { : >"$WORK/cat-config"; }\n'
            'configured() { if [[ $1 == Storage ]]; then echo persistent; else echo 200M; fi; }\n'
            'journald_on_var() { [[ -z ${NOT_ON_VAR:-} ]]; }\n'
            '"$@"\n')
        (t / "start").write_text("1\n")
        self.assertEqual(self.installed(), [RESTART])
        self.started(-1000)
        self.dated(-5000)

    def bash(self, *args, **env):
        e = dict(os.environ, PATH=f"{self.t / 'bin'}:{os.environ['PATH']}", T=str(self.t), **env)
        e.setdefault("ADSB_UPDATE_RUN", "test")
        r = subprocess.run(["bash", str(self.harness), *args], env=e, capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return r

    def installed(self, **env):
        """The restarts of one install."""
        self.calls.write_text("")
        r = self.bash("install_step", **env)
        self.said, self.warned = r.stdout, r.stderr
        return [c for c in self.calls.read_text().splitlines() if c == RESTART]

    def started(self, offset):
        """offset: by the time now. What the clock said at the start is nowhere in it."""
        (self.t / "start").write_text(f"{int(time.time()) + offset}\n")

    def dated(self, offset):
        t = int(time.time()) + offset
        os.utime(self.dropin, (t, t))
        return t

    def test_a_drop_in_newer_than_journald_restarts_it_once(self):
        self.assertEqual(self.installed(), [])
        t = self.dated(-500)
        self.assertEqual(self.installed(), [RESTART])
        self.assertEqual(self.dropin.stat().st_mtime, t)
        self.assertEqual(self.installed(), [])

    def test_a_drop_in_dated_ahead_is_given_the_time_now_and_restarts_journald_once(self):
        self.dated(3600)
        before = int(time.time())
        self.assertEqual(self.installed(), [RESTART])
        self.assertIn("is dated ahead of the clock", self.said)
        # The restart is in a later second than the new time.
        self.assertEqual(self.calls.read_text().splitlines(), ["sleep 1", RESTART])
        self.assertGreaterEqual(self.dropin.stat().st_mtime, before)
        self.assertLessEqual(self.dropin.stat().st_mtime, time.time())
        self.assertEqual(self.installed(), [])
        self.assertEqual(self.installed(), [])

    def test_a_start_with_the_clock_ahead_does_not_hide_a_drop_in_not_loaded(self):
        # systemd's record of the start is what the clock said then: here, 2 h ahead of now.
        p = self.t / "bin/busctl"
        p.write_text("#!/usr/bin/env bash\necho t $(($(date +%s) + 7200))000000\n")
        p.chmod(0o755)
        # Left by a run that died before its restart, with the clock right again.
        self.dated(-500)
        self.assertEqual(self.installed(), [RESTART])
        self.assertEqual(self.installed(), [])
        # Dated ahead too, and first run by hand.
        self.started(-1000)
        self.dated(3600)
        self.assertEqual(self.installed(ADSB_UPDATE_RUN=""), [])
        self.assertEqual(self.installed(), [RESTART])
        self.assertEqual(self.installed(), [])

    def test_how_long_it_has_run_unread_restarts_journald(self):
        (self.t / "bin/ps").write_text("#!/usr/bin/env bash\nexit 1\n")
        self.assertEqual(self.installed(), [RESTART])
        self.assertIn("treated as older than the drop-in", self.said)

    def test_a_drop_in_this_run_changed_restarts_journald_whatever_its_time(self):
        # journald is said to have started just now, so not before the new file's time.
        self.dropin.write_text("old\n")
        (self.t / "bin/ps").write_text("#!/usr/bin/env bash\necho 0\n")
        self.assertEqual(self.installed(), [RESTART])
        self.assertEqual(self.installed(), [])

    def test_by_hand_nothing_restarts_and_the_next_update_does_once(self):
        t = self.dated(3600)
        for _ in range(2):
            self.assertEqual(self.installed(ADSB_UPDATE_RUN=""), [])
            self.assertIn("journald has not loaded it yet", self.warned)
            self.assertEqual(self.dropin.stat().st_mtime, t)
        self.assertEqual(self.installed(), [RESTART])
        self.assertEqual(self.installed(), [])

    def test_the_verify_leaves_the_time_alone(self):
        # By hand and not on /var, where the verify stops before the disk checks.
        t = self.dated(3600)
        self.calls.write_text("")
        self.bash("verify", ADSB_UPDATE_RUN="", NOT_ON_VAR="1")
        self.assertEqual(self.dropin.stat().st_mtime, t)
        self.assertEqual(self.calls.read_text().splitlines(), [])


if __name__ == "__main__":
    unittest.main()
