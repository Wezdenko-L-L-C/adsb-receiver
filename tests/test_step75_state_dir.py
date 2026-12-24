# SPDX-License-Identifier: Apache-2.0
#
# Step 75's repair_state_dir (#50, #51 I4, H2), lib.sh's repair_account_dir: a real
# /var/lib/adsb-health that is not the account's, 0700, all through, is removed when empty and
# otherwise handed to the account; a right one and an absent one are left alone; a DynamicUser=
# run's symlink is migrated, and any other symlink fails.
#
# The step is not run: it needs root. The test takes repair_state_dir as written (from
# "repair_state_dir() {" to the next line that is "}") and runs it under setup/lib.sh with
# set -euo pipefail, as the test user, with HEALTH_USER set to that user, HEALTH_GROUP to its
# primary group (whatever that is called, so every case runs), and STATE_DIR to a scratch
# directory. A wrong mode stands in for a wrong owner, which only root could make: both
# take the same branch. Needs bash and GNU coreutils.

import pathlib
import shlex
import stat
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
LIB = ROOT / "setup/lib.sh"


def helper():
    src = (ROOT / "setup/steps/75-stationary-health.sh").read_text()
    start = src.find("repair_state_dir() {\n")
    end = src.find("\n}\n", start)
    if start < 0 or end < 0:
        raise AssertionError("repair_state_dir not found in step 75; update this test")
    return src[start:end + 3]


def _out(*cmd):
    return subprocess.run(cmd, capture_output=True, text=True, check=True).stdout.strip()


class RepairStateDir(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.t = pathlib.Path(self.tmp.name)
        self.d = self.t / "adsb-health"
        self.user = _out("id", "-un")
        self.group = _out("id", "-gn")

    def tearDown(self):
        self.tmp.cleanup()

    def run_it(self):
        script = self.t / "run.sh"
        script.write_text("set -euo pipefail\n" f"source {shlex.quote(str(LIB))}\n"
                          f"HEALTH_USER={shlex.quote(self.user)}\n"
                          f"HEALTH_GROUP={shlex.quote(self.group)}\n"
                          f"STATE_DIR={shlex.quote(str(self.d))}\n"
                          "TIMER='' SERVICE=''\n"  # stop_for_repair stops nothing (test_account_dir)
                          + helper() + "repair_state_dir\n")
        return subprocess.run(["bash", str(script)], capture_output=True, text=True, timeout=60)

    def test_an_empty_wrong_directory_is_removed(self):
        self.d.mkdir(mode=0o755)
        self.d.chmod(0o755)
        r = self.run_it()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(self.d.exists())
        self.assertIn("removed", r.stdout)

    def test_a_wrong_directory_with_contents_is_handed_over_and_kept(self):
        self.d.mkdir()
        self.d.chmod(0o755)
        (self.d / "state.json").write_text("{}")
        (self.d / "link").symlink_to("/etc/hostname")
        r = self.run_it()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(stat.S_IMODE(self.d.stat().st_mode), 0o700)
        self.assertEqual((self.d / "state.json").read_text(), "{}")
        self.assertIn("chown -R -h -P", r.stdout)

    def test_a_right_directory_and_an_absent_one_are_left_alone(self):
        r = self.run_it()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout, "")
        self.d.mkdir()
        self.d.chmod(0o700)
        (self.d / "state.json").write_text("{}")
        r = self.run_it()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout, "")

    def test_a_dynamic_user_symlink_is_migrated_and_any_other_symlink_fails(self):
        priv = self.t / "private" / "adsb-health"
        priv.mkdir(parents=True, mode=0o755)
        (priv / "state.json").write_text("{}")
        self.d.symlink_to(self.t / "private")  # not private/adsb-health: left, and the step fails
        r = self.run_it()
        self.assertEqual(r.returncode, 1)
        self.assertIn("not to the directory", r.stderr)
        self.assertTrue(self.d.is_symlink())
        self.d.unlink()
        self.d.symlink_to("private/adsb-health")
        r = self.run_it()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(self.d.is_symlink())
        self.assertFalse(priv.exists())
        self.assertEqual(stat.S_IMODE(self.d.stat().st_mode), 0o700)
        self.assertEqual((self.d / "state.json").read_text(), "{}")


if __name__ == "__main__":
    unittest.main()
