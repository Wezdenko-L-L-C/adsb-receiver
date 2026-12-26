# SPDX-License-Identifier: Apache-2.0
#
# Every step's install_if_changed, and setup/lib.sh's stage_beside and trusted_dir under it (ruled
# 2026-11-30 22:10): the temporary file a step installs through is mktemp's, beside the
# destination, and only in a directory that root alone can write, up to /.
#
# The steps themselves are not run: they need root. The test takes each step's install_if_changed
# as written (from "install_if_changed() {" to the next line that is "}"; a missing one fails here
# rather than testing nothing) and runs it under setup/lib.sh with set -euo pipefail, as the test
# user, into a scratch directory. That directory is the test user's, so trusted_dir would refuse it:
# for the install runs, trusted_dir is replaced by a stub that records the directory it was asked
# about. trusted_dir itself is run for real against /usr/bin, /tmp and the scratch directory.
# Needs bash and GNU coreutils.

import os
import pathlib
import re
import shlex
import stat
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
STEPS = ROOT / "setup/steps"
LIB = ROOT / "setup/lib.sh"
# The copies that install by a temporary file and a rename: every one, since #51 I61.
STAGED = {"05-config", "10-decoder", "12-uat-decoder", "14-feed-adsblol", "15-stationary-position",
          "20-portable-clock", "20-stationary-clock", "30-archive-drive", "40-archive-writer", "42-uat-writer", "45-uploader",
          "50-updater", "58-maintenance-window", "60-portable-pull", "70-window-opener",
          "75-stationary-health", "80-portable-slate"}
NAME = re.compile(r"^\.f\.conf\.adsb-new\.[A-Za-z0-9]{10}~$")


def helper(step):
    src = (STEPS / f"{step}.sh").read_text()
    start = src.find("install_if_changed() {\n")
    end = src.find("\n}\n", start)
    if start < 0 or end < 0:
        raise AssertionError(f"install_if_changed not found in {step}; update this test")
    return src[start:end + 3]


class Harness(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.t = pathlib.Path(self.tmp.name)
        self.owner = f"{_out('id', '-un')}:{_out('id', '-gn')}"

    def tearDown(self):
        self.tmp.cleanup()

    def bash(self, body, stub_trust=True):
        script = self.t / "run.sh"
        stub = (f'trusted_dir() {{ printf "%s\\n" "$1" >>{shlex.quote(str(self.t / "trusted"))}; }}\n'
                if stub_trust else "")
        script.write_text("set -euo pipefail\n" f"source {shlex.quote(str(LIB))}\n" + stub + body)
        return subprocess.run(["bash", str(script)], capture_output=True, text=True, timeout=60)


def _out(*cmd):
    return subprocess.run(cmd, capture_output=True, text=True, check=True).stdout.strip()


class EveryCopy(Harness):
    def test_the_copies_are_the_ones_listed(self):
        found = {p.stem for p in STEPS.glob("*.sh") if "install_if_changed() {" in p.read_text()}
        self.assertEqual(found, STAGED, "a copy was added or removed; list it here")

    def test_every_staged_copy_uses_stage_beside_and_no_fixed_name(self):
        for step in sorted(STAGED):
            body = helper(step)
            self.assertIn('stage_beside "$dst"', body, step)
            self.assertNotIn(".adsb-new~", body, step)
            self.assertNotIn("install -D", body, step)

    def test_every_staged_copy_installs_by_rename_and_leaves_no_temporary_file(self):
        for step in sorted(STAGED):
            with self.subTest(step=step):
                d = self.t / step
                d.mkdir()
                src = self.t / f"{step}.src"
                src.write_text(f"content of {step}\n")
                dst = d / "f.conf"
                (d / ".f.conf.adsb-new~").write_text("left by a killed run")
                (d / ".f.conf.adsb-new.AbCdEfGhIj~").write_text("left by a killed run")
                (self.t / "trusted").unlink(missing_ok=True)
                call = (helper(step) + "CHANGED=0\n"
                        f"install_if_changed {shlex.quote(str(src))} {shlex.quote(str(dst))} 0640 "
                        f"{shlex.quote(self.owner)}\necho \"CHANGED=$CHANGED\"\n")
                r = self.bash(call)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertIn("CHANGED=1", r.stdout)
                self.assertIn(f"{dst} changed; installed by rename", r.stdout)
                self.assertEqual(dst.read_text(), f"content of {step}\n")
                self.assertEqual(stat.S_IMODE(dst.stat().st_mode), 0o640)
                self.assertEqual(sorted(p.name for p in d.iterdir()), ["f.conf"])
                self.assertEqual((self.t / "trusted").read_text(), f"{d}\n")
                r = self.bash(call)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertIn("CHANGED=0", r.stdout)
                self.assertIn(f"{dst} is unchanged", r.stdout)


class StageBeside(Harness):
    def test_name_is_unpredictable_exclusive_and_private(self):
        d = self.t / "d"
        d.mkdir()
        # The second call removes the first's file, as it removes one left by a killed run, so each
        # is read (stat: mode and name) before the next call.
        one = f'stage_beside {shlex.quote(str(d / "f.conf"))}; stat -c "%a %n" -- "$STAGED"\n'
        r = self.bash(one + one)
        self.assertEqual(r.returncode, 0, r.stderr)
        got = [line.split(" ", 1) for line in r.stdout.splitlines() if not line.startswith(("+", "==>"))]
        self.assertEqual(len(got), 2, r.stdout)
        self.assertNotEqual(got[0][1], got[1][1])
        for mode, name in got:
            p = pathlib.Path(name)
            self.assertEqual(p.parent, d)
            self.assertRegex(p.name, NAME)
            self.assertEqual(mode, "600")
        self.assertEqual([p.name for p in d.iterdir()], [pathlib.Path(got[1][1]).name])

    def test_an_untrusted_directory_is_refused_and_nothing_is_staged(self):
        d = self.t / "d"
        d.mkdir()
        r = self.bash(f"stage_beside {shlex.quote(str(d / 'f.conf'))}\n", stub_trust=False)
        self.assertEqual(r.returncode, 1)
        self.assertIn("refusing to stage a file under", r.stderr)
        self.assertEqual(list(d.iterdir()), [])

    def test_a_relative_path_is_refused(self):
        r = self.bash("stage_beside f.conf\n")
        self.assertEqual(r.returncode, 1)
        self.assertIn("absolute", r.stderr)


class TrustedDir(Harness):
    def test_a_root_owned_chain_passes(self):
        if os.stat("/usr/bin").st_uid != 0 or os.stat("/usr").st_uid != 0:
            self.skipTest("/usr/bin is not root's here")
        r = self.bash("trusted_dir /usr/bin\n", stub_trust=False)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_a_directory_not_roots_is_refused_with_its_owner_and_mode(self):
        if os.geteuid() == 0:
            self.skipTest("run as root, the scratch directory is root's")
        r = self.bash(f"trusted_dir {shlex.quote(str(self.t))}\n", stub_trust=False)
        self.assertEqual(r.returncode, 1)
        mode = format(stat.S_IMODE(self.t.stat().st_mode), "o")
        self.assertIn(f"refusing to stage a file under {self.t} ({self.owner}, mode {mode})", r.stderr)

    def test_a_world_writable_directory_is_refused_even_if_roots(self):
        st = os.stat("/tmp")
        if st.st_uid != 0 or not st.st_mode & 0o002:
            self.skipTest("/tmp is not root's and world-writable here")
        r = self.bash("trusted_dir /tmp\n", stub_trust=False)
        self.assertEqual(r.returncode, 1)
        self.assertIn(f"refusing to stage a file under /tmp (", r.stderr)
        self.assertIn(f"mode {format(stat.S_IMODE(st.st_mode), 'o')})", r.stderr)

    def test_the_directory_holding_a_symlink_is_checked_too(self):
        if os.geteuid() == 0 or os.stat("/usr/bin").st_uid != 0:
            self.skipTest("needs a non-root user and a root-owned /usr/bin")
        link = self.t / "link"
        link.symlink_to("/usr/bin")
        r = self.bash(f"trusted_dir {shlex.quote(str(link))}\n", stub_trust=False)
        self.assertEqual(r.returncode, 1)
        self.assertIn(f"refusing to stage a file under {self.t} (", r.stderr)


if __name__ == "__main__":
    unittest.main()
