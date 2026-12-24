# SPDX-License-Identifier: Apache-2.0
#
# Step 45's move off DynamicUser= (#51 I6): the unit runs as the account adsb-uploader, and the
# step's repair_dir and verify_dir judge its two directories in the three states its header names
# (absent; a DynamicUser= run's symlink into the private/ parent; the account's, 0700, everything
# in it the account's).
#
# The step itself is not run: it needs root. As in test_install_if_changed, each function is taken
# from the step as written (from "<name>() {" to the next line that is "}") and run under
# setup/lib.sh with set -euo pipefail, as the test user, on a scratch tree. UPLOAD_USER is set to
# the test user and UPLOAD_GROUP to its primary group, whatever that is called, so a directory the
# test makes is "the account's" and every case runs. Needs bash and GNU coreutils and findutils.

import os
import pathlib
import shlex
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
STEP = ROOT / "setup/steps/45-uploader.sh"
LIB = ROOT / "setup/lib.sh"
FUNCS = ("repair_dir", "verify_dir")


def _out(*cmd):
    return subprocess.run(cmd, capture_output=True, text=True, check=True).stdout.strip()


USER = _out("id", "-un")
GROUP = _out("id", "-gn")


def function(src, name):
    start = src.find(f"{name}() {{\n")
    end = src.find("\n}\n", start)
    if start < 0 or end < 0:
        raise AssertionError(f"{name} not found in {STEP.name}; update this test")
    return src[start:end + 3]


class Step45(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        # resolve(): verify_dir compares readlink -f's answer to the path it was given.
        self.t = pathlib.Path(self.tmp.name).resolve()
        (self.t / "lib/private").mkdir(parents=True)
        self.d = self.t / "lib/adsb-uploader"
        self.priv = self.t / "lib/private/adsb-uploader"

    def tearDown(self):
        self.tmp.cleanup()

    def bash(self, body):
        src = STEP.read_text()
        script = self.t / "run.sh"
        script.write_text("set -euo pipefail\n" f"source {shlex.quote(str(LIB))}\n"
                          f"UPLOAD_USER={shlex.quote(USER)}\n"
                          f"UPLOAD_GROUP={shlex.quote(GROUP)}\n"
                          "TIMER='' SERVICE=''\n"  # stop_for_repair stops nothing (test_account_dir)
                          + "".join(function(src, n) for n in FUNCS) + body)
        return subprocess.run(["bash", str(script)], capture_output=True, text=True, timeout=60)

    def verify(self):
        return self.bash(f"verify_dir {shlex.quote(str(self.d))}\n")

    def repair(self):
        return self.bash(f"repair_dir {shlex.quote(str(self.d))}\n")

    def test_the_unit_runs_as_the_account_not_a_dynamic_user(self):
        src = STEP.read_text()
        render = function(src, "render_service")
        self.assertIn("\n$(sandbox_props)\n", render)
        render = function(src, "sandbox_props")  # the unit's and the verify dry run's, one list
        self.assertNotIn("DynamicUser", render)
        for line in ("User=$UPLOAD_USER", "Group=$UPLOAD_USER", "RemoveIPC=yes",
                     "RestrictSUIDSGID=yes", "StateDirectoryMode=0700", "CacheDirectoryMode=0700",
                     "SupplementaryGroups=$GROUP_NAME", "NoNewPrivileges=yes"):
            self.assertIn(f"\n{line}\n", render, line)

    def test_private_of(self):
        r = self.bash('private_of /var/lib/adsb-uploader; private_of /var/cache/adsb-uploader\n')
        self.assertEqual(r.stdout.split(), ["/var/lib/private/adsb-uploader",
                                            "/var/cache/private/adsb-uploader"])

    def test_absent_passes_and_repair_leaves_it(self):
        self.assertEqual(self.repair().returncode, 0)
        r = self.verify()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("does not exist yet", r.stdout)
        self.assertFalse(self.d.exists())

    def test_a_symlink_into_private_fails_verify_and_repair_migrates_it(self):
        self.priv.mkdir(mode=0o755)
        (self.priv / "state.json").write_text("{}")
        self.d.symlink_to("private/adsb-uploader")
        r = self.verify()
        self.assertEqual(r.returncode, 1)
        self.assertIn("still the symlink", r.stderr)
        self.assertIn("without --verify", r.stderr)
        r = self.repair()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(self.d.is_symlink())
        self.assertFalse(self.priv.exists())
        self.assertEqual((self.d / "state.json").read_text(), "{}")
        r = self.verify()
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_a_symlink_elsewhere_or_dangling_fails_verify_and_repair(self):
        (self.t / "elsewhere").mkdir()
        for target, said in ((self.t / "elsewhere", "not to the directory"),
                             (self.t / "lib/private/adsb-uploader", "does not exist")):
            with self.subTest(said=said):
                self.d.symlink_to(target)
                for r in (self.verify(), self.repair()):
                    self.assertEqual(r.returncode, 1)
                    self.assertIn(said, r.stderr)
                    self.assertIn(str(self.d), r.stderr)
                self.assertTrue(self.d.is_symlink())
                self.d.unlink()

    def test_a_file_in_its_place_fails(self):
        self.d.write_text("")
        r = self.verify()
        self.assertEqual(r.returncode, 1)
        self.assertIn("not a directory", r.stderr)

    def test_the_accounts_0700_directory_passes(self):
        self.d.mkdir(mode=0o700)
        (self.d / "state.json").write_text("{}")
        r = self.verify()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("WARNING", r.stderr)

    def test_a_leftover_private_directory_is_warned(self):
        self.d.mkdir(mode=0o700)
        self.priv.mkdir()
        r = self.verify()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("leftover", r.stderr)

    def test_a_wrong_mode_with_contents_fails_verify_and_is_repaired(self):
        self.d.mkdir()
        os.chmod(self.d, 0o755)
        (self.d / "failures.json").write_text("{}")
        r = self.verify()
        self.assertEqual(r.returncode, 1)
        self.assertIn("not " + USER, r.stderr)
        r = self.repair()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("handed to", r.stdout)
        self.assertEqual(self.d.stat().st_mode & 0o777, 0o700)
        self.assertTrue((self.d / "failures.json").exists())
        self.assertEqual(self.verify().returncode, 0)

    def test_an_empty_wrong_mode_directory_is_removed(self):
        self.d.mkdir()
        os.chmod(self.d, 0o755)
        r = self.repair()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("removed", r.stdout)
        self.assertFalse(self.d.exists())


if __name__ == "__main__":
    unittest.main()
