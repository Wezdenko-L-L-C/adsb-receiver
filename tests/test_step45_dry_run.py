# SPDX-License-Identifier: Apache-2.0
#
# Step 45's verify dry run: dry_run_script run under sh with a stub uploader, the flag that keeps
# systemd from rewriting it, and lib.sh's bounded_dry_run with a stub systemd-run.
#
# As in test_step45_account, each function is taken from the step as written. Needs bash, sh and
# GNU coreutils.

import os
import pathlib
import re
import shlex
import subprocess
import tempfile
import unittest

from test_step45_account import LIB, STEP, function


class Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.t = pathlib.Path(tmp.name)
        for d in ("state", "cache", "beast", "bin"):
            (self.t / d).mkdir()

    def stub(self, name, text):
        p = self.t / "bin" / name
        p.write_text("#!/bin/sh\n" + text)
        p.chmod(0o755)
        return p


class Script(Base):
    def go(self, uploader='echo "arg $1"\n', bound="120", **env):
        script = subprocess.run(["bash", "-c", function(STEP.read_text(), "dry_run_script") + "dry_run_script"],
                                capture_output=True, text=True, check=True).stdout
        full = {"PATH": os.environ["PATH"], "STATE_DIRECTORY": str(self.t / "state"),
                "CACHE_DIRECTORY": str(self.t / "cache"), **env}
        return subprocess.run(["sh", "-c", script, "sh", str(self.stub("uploader", uploader)),
                               str(self.t / "beast"), bound],
                              capture_output=True, text=True, timeout=60,
                              env={k: v for k, v in full.items() if v is not None})

    def test_writable_directories_reach_check_and_leave_no_probe(self):
        r = self.go()
        self.assertEqual((r.returncode, r.stderr), (0, ""))
        self.assertRegex(r.stdout, r"^identity: uid=\d+\([^)]+\)\ngroups: \S")
        for d in ("state", "cache", "beast"):
            self.assertIn(f"writable: {self.t / d}\n", r.stdout)
        self.assertTrue(r.stdout.endswith("arg --check\ncheck: exit 0\n"))
        self.assertEqual(os.listdir(self.t / "state") + os.listdir(self.t / "cache"), [])

    def test_checks_exit_is_the_scripts(self):
        for rc in (1, 2):
            r = self.go(f"exit {rc}\n")
            self.assertEqual(r.returncode, rc)
            self.assertIn(f"\ncheck: exit {rc}\n", r.stdout)

    def test_checks_own_bound_is_124_and_says_check_ended(self):
        r = self.go("exec sleep 30\n", bound="1")
        self.assertEqual(r.returncode, 124)
        self.assertIn("\ncheck: exit 124\n", r.stdout)

    @unittest.skipIf(os.geteuid() == 0, "root writes a 0500 directory")
    def test_an_unwritable_directory_exits_3_before_check(self):
        for d in ("state", "cache", "beast"):
            with self.subTest(d=d):
                (self.t / d).chmod(0o500)
                r = self.go()
                (self.t / d).chmod(0o700)
                self.assertEqual(r.returncode, 3)
                self.assertIn(f"UNWRITABLE: {self.t / d}\n", r.stdout)
                self.assertNotIn("arg --check", r.stdout)

    def test_a_directory_not_set_exits_3(self):
        for name in ("STATE_DIRECTORY", "CACHE_DIRECTORY"):
            with self.subTest(name=name):
                r = self.go(**{name: None})
                self.assertEqual(r.returncode, 3)
                self.assertIn("NOT SET: ", r.stdout)

    def test_beast_absent_is_said_and_check_still_runs(self):
        (self.t / "beast").rmdir()
        r = self.go()
        self.assertEqual(r.returncode, 0)
        self.assertIn(f"\nabsent: {self.t / 'beast'} ", r.stdout)
        self.assertIn("check: exit 0", r.stdout)


class Verify(Base):
    """Check 6 of verify(), from its props line to the end of its case, with a stub systemd-run."""

    def go(self, systemd_run, bound="60"):
        self.stub("systemd-run", f'echo "$*" >"{self.t}/args"\n' + systemd_run)
        src = STEP.read_text()
        start, end = src.index("  local props=() p unprobed"), src.index("  # 7. The last run")
        script = self.t / "run.sh"
        script.write_text(
            "set -euo pipefail\n" f"source {shlex.quote(str(LIB))}\nWORK={shlex.quote(str(self.t))}\n"
            f"UPLOAD_USER=up GROUP_NAME=op UPLOADER=/x/up MP=/mp CHECK_MAX_S=1 DRY_RUN_MAX_S={bound}\n"
            "sandbox_props() { echo User=up; }\n" + function(src, "dry_run_script")
            + "check6() {\n  local out rc uid=7\n" + src[start:end] + "}\ncheck6\n")
        env = dict(os.environ, PATH=f"{self.t}/bin:{os.environ['PATH']}")
        return subprocess.run(["bash", str(script)], capture_output=True, text=True, timeout=60, env=env)

    RAN = "echo 'identity: uid=7(up)'; echo 'groups: up op'\n"

    def test_the_script_is_not_expanded_and_the_unit_is_bounded(self):
        r = self.go(self.RAN + "echo 'check: exit 0'\n")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(r.stdout.endswith("in the unit's sandbox: ready\n"), r.stdout)
        options = (self.t / "args").read_text().split(" -- ")[0].split()
        self.assertIn("--expand-environment=no", options)
        self.assertIn("RuntimeMaxSec=60", options)

    def test_an_absent_archive_passes_and_is_said(self):
        for rc in (0, 2):
            r = self.go(self.RAN + f"echo 'absent: /mp/beast (x)'; echo 'check: exit {rc}'; exit {rc}\n")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("the archive was not probed", r.stdout)

    def test_checks_own_124_passes_with_a_warning(self):
        r = self.go(self.RAN + "sleep 1; echo 'check: exit 124'; exit 124\n", bound="1")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("not ready (exit 124)", r.stderr)

    def test_the_whole_runs_bound_fails_and_says_so(self):
        # 1 is systemd-run's for RuntimeMaxSec=; 124 is timeout's, which must not read as --check's.
        for rc in (1, 124):
            for said in ("", self.RAN):
                with self.subTest(rc=rc, said=said):
                    r = self.go(said + f"sleep 1.1; exit {rc}\n", bound="1")
                    self.assertEqual(r.returncode, 1)
                    self.assertIn("did not finish in 1 s and was stopped", r.stderr)

    def test_a_quick_failure_to_start_is_not_called_a_bound(self):
        r = self.go("echo 'Failed to start'; exit 1\n")
        self.assertEqual(r.returncode, 1)
        self.assertIn("did not run as up", r.stderr)

    def test_the_bounds_are_in_order(self):
        text = STEP.read_text()
        check, whole = (int(re.search(rf"^{n}=(\d+)$", text, re.M).group(1))
                        for n in ("CHECK_MAX_S", "DRY_RUN_MAX_S"))
        self.assertLess(check, whole)


if __name__ == "__main__":
    unittest.main()
