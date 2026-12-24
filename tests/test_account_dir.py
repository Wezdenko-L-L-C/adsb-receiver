# SPDX-License-Identifier: Apache-2.0
#
# setup/lib.sh's repair_account_dir, dynamic_link and stop_for_repair (#51 G2, G3, H2, H4): the
# helpers steps 45 and 75 use for a unit's StateDirectory= or CacheDirectory= after the move off
# DynamicUser=. A DynamicUser= run's symlink, resolving to exactly private/<name>, is migrated: the
# link removed, the directory moved into place, handed to the account, 0700. A dangling symlink or
# one to anything else fails, naming the path. When there is work, the timer and then the service
# are stopped first; with none, systemctl is never called. If the move fails, the link is put back.
# A migration cut short between the link's removal and the move is resumed by the next run; with
# both directories there, nothing is merged or removed. refuse_unmigrated and warn_private_left are
# what the steps' verify says of those states, changing nothing.
# What the steps do with the stopped timer after is test_step_timer_restart's.
#
# Run as the test user, with the account set to that user and the group to its primary group
# (whatever that is called), in a scratch tree; systemctl is a stub on PATH that logs its
# arguments and reports every unit loaded and inactive. A wrong mode stands in for a wrong owner,
# which only root could make: both take the same branch. Needs bash and GNU coreutils.

import os
import pathlib
import re
import shlex
import shutil
import stat
import subprocess
import tempfile
import unittest
import unittest.mock

ROOT = pathlib.Path(__file__).resolve().parent.parent
LIB = ROOT / "setup/lib.sh"


def _out(*cmd):
    return subprocess.run(cmd, capture_output=True, text=True, check=True).stdout.strip()


USER = _out("id", "-un")
GROUP = _out("id", "-gn")

STUB = """#!/bin/sh
echo "$*" >>"$SYSTEMCTL_LOG"
case "$*" in
  *LoadState*) echo loaded ;;
  *ActiveState*) echo inactive ;;
esac
"""


class RepairAccountDir(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.t = pathlib.Path(self.tmp.name)
        (self.t / "lib/private").mkdir(parents=True)
        self.d = self.t / "lib/adsb-x"
        self.priv = self.t / "lib/private/adsb-x"
        self.bin = self.t / "bin"
        self.bin.mkdir()
        (self.bin / "systemctl").write_text(STUB)
        (self.bin / "systemctl").chmod(0o755)
        self.log = self.t / "systemctl.log"

    def tearDown(self):
        self.tmp.cleanup()

    def repair(self):
        return self.lib(f"repair_account_dir {shlex.quote(str(self.d))} {shlex.quote(USER)} "
                        f"{shlex.quote(GROUP)} adsb-x.timer adsb-x.service\n")

    def lib(self, body):
        script = self.t / "run.sh"
        script.write_text("set -euo pipefail\n" f"source {shlex.quote(str(LIB))}\n" + body)
        env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}", SYSTEMCTL_LOG=str(self.log))
        return subprocess.run(["bash", str(script)], capture_output=True, text=True, timeout=60, env=env)

    def calls(self):
        return self.log.read_text().splitlines() if self.log.exists() else []

    def stops(self):
        return [c for c in self.calls() if c.startswith("stop ")]

    def test_private_of(self):
        script = f"source {shlex.quote(str(LIB))}\nprivate_of /var/lib/adsb-x; private_of /var/cache/adsb-x\n"
        r = subprocess.run(["bash", "-c", script], capture_output=True, text=True, timeout=60)
        self.assertEqual(r.stdout.split(), ["/var/lib/private/adsb-x", "/var/cache/private/adsb-x"])

    def test_a_dynamic_user_symlink_is_migrated_after_the_units_stop(self):
        self.priv.mkdir(mode=0o755)
        self.priv.chmod(0o755)
        (self.priv / "state.json").write_text("{}")
        (self.priv / "link").symlink_to("/etc/hostname")
        self.d.symlink_to("private/adsb-x")
        r = self.repair()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(self.d.is_symlink())
        self.assertTrue(self.d.is_dir())
        self.assertFalse(self.priv.exists())
        self.assertEqual(stat.S_IMODE(self.d.stat().st_mode), 0o700)
        self.assertEqual((self.d / "state.json").read_text(), "{}")
        self.assertTrue((self.d / "link").is_symlink())
        self.assertIn("chown -R -h -P", r.stdout)
        self.assertIn("moved into place", r.stdout)
        self.assertEqual(self.stops(), ["stop adsb-x.timer", "stop adsb-x.service"])

    def test_an_absolute_symlink_to_the_private_directory_is_migrated(self):
        self.priv.mkdir()
        self.d.symlink_to(self.priv)
        r = self.repair()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(self.d.is_dir() and not self.d.is_symlink())

    def test_a_dangling_symlink_fails_and_is_left(self):
        self.d.symlink_to("private/adsb-x")
        r = self.repair()
        self.assertEqual(r.returncode, 1)
        self.assertIn(str(self.d), r.stderr)
        self.assertIn("does not exist", r.stderr)
        self.assertIn(f"rm {self.d}", r.stderr)
        self.assertTrue(self.d.is_symlink())
        self.assertEqual(self.calls(), [])

    def test_a_symlink_to_anything_else_fails_and_is_left(self):
        for target in ("elsewhere", "private"):
            with self.subTest(target=target):
                (self.t / "lib" / target).mkdir(exist_ok=True)
                self.d.symlink_to(self.t / "lib" / target)
                r = self.repair()
                self.assertEqual(r.returncode, 1)
                self.assertIn("not to the directory", r.stderr)
                self.assertIn(str(self.d), r.stderr)
                self.assertTrue(self.d.is_symlink())
                self.d.unlink()
        self.assertEqual(self.calls(), [])

    def test_a_symlink_to_a_private_file_fails(self):
        self.priv.write_text("")
        self.d.symlink_to("private/adsb-x")
        r = self.repair()
        self.assertEqual(r.returncode, 1)
        self.assertIn("not to the directory", r.stderr)

    def test_a_wrong_directory_with_contents_is_handed_over_after_the_units_stop(self):
        self.d.mkdir()
        self.d.chmod(0o755)
        (self.d / "state.json").write_text("{}")
        r = self.repair()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(stat.S_IMODE(self.d.stat().st_mode), 0o700)
        self.assertIn("handed to", r.stdout)
        self.assertEqual(self.stops(), ["stop adsb-x.timer", "stop adsb-x.service"])

    def test_an_empty_wrong_directory_is_removed(self):
        self.d.mkdir()
        self.d.chmod(0o755)
        r = self.repair()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(self.d.exists())
        self.assertIn("removed", r.stdout)

    def test_with_no_work_nothing_is_stopped_or_said(self):
        r = self.repair()  # absent
        self.assertEqual((r.returncode, r.stdout), (0, ""))
        self.d.mkdir()
        self.d.chmod(0o700)
        (self.d / "state.json").write_text("{}")
        r = self.repair()
        self.assertEqual((r.returncode, r.stdout), (0, ""), r.stderr)
        self.assertEqual(self.calls(), [])

    def test_a_service_that_does_not_stop_fails_the_repair(self):
        (self.bin / "systemctl").write_text(STUB.replace("echo inactive", "echo activating"))
        (self.bin / "sleep").write_text("#!/bin/sh\n")
        (self.bin / "sleep").chmod(0o755)
        self.d.mkdir()
        self.d.chmod(0o755)
        r = self.repair()
        self.assertEqual(r.returncode, 1)
        self.assertIn("still 'activating'", r.stderr)
        self.assertTrue(self.d.exists())  # untouched

    def migration(self):
        self.priv.mkdir()
        (self.priv / "state.json").write_text("{}")
        self.d.symlink_to("private/adsb-x")

    def stub(self, name, text):
        (self.bin / name).write_text("#!/bin/sh\n" + text)
        (self.bin / name).chmod(0o755)

    def test_a_failed_move_puts_the_symlink_back_and_the_next_run_migrates(self):
        self.migration()
        self.stub("mv", "exit 1\n")
        r = self.repair()
        self.assertEqual(r.returncode, 1)
        self.assertIn("the symlink", r.stderr)
        self.assertIn("is put back", r.stderr)
        self.assertEqual(os.readlink(self.d), "private/adsb-x")
        self.assertEqual((self.d / "state.json").read_text(), "{}")  # still where the unit looks
        (self.bin / "mv").unlink()
        r = self.repair()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(self.d.is_symlink())
        self.assertEqual((self.d / "state.json").read_text(), "{}")

    def test_a_failed_move_whose_link_cannot_be_put_back_says_what_to_do(self):
        self.migration()
        self.stub("mv", "exit 1\n")
        self.stub("ln", "exit 1\n")
        r = self.repair()
        self.assertEqual(r.returncode, 1)
        self.assertIn("the symlink " + str(self.d) + " is gone", r.stderr)
        self.assertIn(f"mv -T {self.priv} {self.d}", r.stderr)
        self.assertEqual((self.priv / "state.json").read_text(), "{}")

    def cut_short(self):
        self.priv.mkdir()
        self.priv.chmod(0o755)
        (self.priv / "state.json").write_text("{}")

    def verify(self):
        d = shlex.quote(str(self.d))
        return self.lib(f"refuse_unmigrated {d} {shlex.quote(USER)}\nwarn_private_left {d}\n")

    def test_a_migration_killed_before_its_move_is_resumed_by_the_next_run(self):
        self.migration()
        self.stub("mv", "kill -9 $PPID\n")
        r = self.repair()
        self.assertEqual(r.returncode, -9)
        self.assertFalse(os.path.lexists(self.d))
        (self.bin / "mv").unlink()
        self.log.unlink()
        r = self.repair()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(self.d.is_dir() and not self.d.is_symlink())
        self.assertFalse(self.priv.exists())
        self.assertEqual(stat.S_IMODE(self.d.stat().st_mode), 0o700)
        self.assertEqual((self.d / "state.json").read_text(), "{}")
        self.assertIn("chown -R -h -P", r.stdout)
        self.assertIn("cut short: moved into place", r.stdout)
        self.assertEqual(self.stops(), ["stop adsb-x.timer", "stop adsb-x.service"])

    def test_a_resumed_move_that_fails_leaves_the_symlink_for_the_next_run(self):
        self.cut_short()
        self.stub("mv", "exit 1\n")
        r = self.repair()
        self.assertEqual(r.returncode, 1)
        self.assertEqual(os.readlink(self.d), "private/adsb-x")
        self.assertEqual((self.d / "state.json").read_text(), "{}")
        (self.bin / "mv").unlink()
        self.assertEqual(self.repair().returncode, 0)
        self.assertEqual((self.d / "state.json").read_text(), "{}")

    def test_a_resume_is_judged_again_after_the_stop(self):
        self.cut_short()
        (self.bin / "systemctl").write_text(STUB + f'case "$1" in stop) mkdir -p "{self.d}" ;; esac\n')
        r = self.repair()
        self.assertEqual(r.returncode, 1)
        self.assertIn("changed before", r.stderr)
        self.assertEqual((self.priv / "state.json").read_text(), "{}")

    def test_a_private_symlink_or_file_is_not_a_migration_cut_short(self):
        (self.t / "elsewhere").mkdir()
        self.priv.symlink_to(self.t / "elsewhere")
        r = self.repair()
        self.assertEqual((r.returncode, r.stdout), (0, ""), r.stderr)
        self.priv.unlink()
        self.priv.write_text("")
        r = self.repair()
        self.assertEqual((r.returncode, r.stdout), (0, ""), r.stderr)
        self.assertFalse(os.path.lexists(self.d))

    def test_with_both_directories_there_neither_is_merged_or_removed(self):
        self.cut_short()
        self.d.mkdir()
        self.d.chmod(0o700)
        r = self.repair()  # the account's already: no work
        self.assertEqual((r.returncode, r.stdout), (0, ""), r.stderr)
        self.d.chmod(0o755)  # empty and wrong: handed over, not removed
        r = self.repair()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(stat.S_IMODE(self.d.stat().st_mode), 0o700)
        self.assertEqual(list(self.d.iterdir()), [])
        self.assertEqual((self.priv / "state.json").read_text(), "{}")

    def test_verify_refuses_a_migration_cut_short_and_changes_nothing(self):
        self.cut_short()
        r = self.verify()
        self.assertEqual(r.returncode, 1)
        self.assertIn("was cut short", r.stderr)
        self.assertIn(f"Do not remove {self.priv}", r.stderr)
        self.assertIn("without --verify", r.stderr)
        self.assertFalse(os.path.lexists(self.d))
        self.assertEqual((self.priv / "state.json").read_text(), "{}")
        self.assertEqual(stat.S_IMODE(self.priv.stat().st_mode), 0o755)
        self.assertEqual(self.calls(), [])

    def test_verify_with_both_there_says_to_look_before_removing(self):
        self.cut_short()
        self.d.mkdir()
        r = self.verify()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn(f"{self.priv} exists beside {self.d}", r.stderr)
        self.assertIn("Look at what it holds", r.stderr)
        self.assertNotIn("unused", r.stderr)
        self.assertTrue((self.priv / "state.json").exists())

    def test_verify_says_nothing_with_no_private_directory(self):
        for make in (lambda: None, self.d.mkdir):
            make()
            r = self.verify()
            self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "", ""))

    def test_both_steps_verify_refuse_before_their_dry_run(self):
        # The dry run's StateDirectory= would make <dir>, empty, beside the data.
        for step, call in (("45-uploader.sh", 'verify_dir "$CACHE_DIR"'),
                           ("75-stationary-health.sh", 'refuse_unmigrated "$STATE_DIR"')):
            with self.subTest(step=step):
                text = (ROOT / "setup/steps" / step).read_text()
                verify = text[text.index("\nverify() {\n"):]
                self.assertLess(verify.index(call), verify.index('bounded_dry_run "'))

    def test_every_ownership_search_ignores_a_file_that_vanishes(self):
        # Right after the path: before the tests, or GNU find warns, and the steps read its stderr.
        found = 0
        for f in ("lib.sh", "steps/45-uploader.sh", "steps/75-stationary-health.sh"):
            for line in (ROOT / "setup" / f).read_text().splitlines():
                if re.search(r"\$\(find .*-quit", line):
                    found += 1
                    self.assertRegex(line, r'\$\(find "\$\w+" -ignore_readdir_race ', f)
        self.assertEqual(found, 4)

    def test_a_vanished_file_is_no_failure_and_the_flag_says_nothing(self):
        # A find that fails as GNU find does on a vanished file, unless told to ignore it.
        self.d.mkdir()
        self.d.chmod(0o700)
        (self.d / "state.json").write_text("{}")
        self.stub("find", 'case " $* " in *" -ignore_readdir_race "*) exec "$REAL_FIND" "$@" ;; esac\n'
                          'echo "find: x: No such file or directory" >&2; exit 1\n')
        with unittest.mock.patch.dict(os.environ, REAL_FIND=shutil.which("find")):
            r = self.repair()
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "", ""))

    @unittest.skipIf(os.geteuid() == 0, "root reads every directory")
    def test_a_search_that_is_refused_still_fails(self):
        self.d.mkdir()
        self.d.chmod(0o700)
        (self.d / "sub").mkdir()
        (self.d / "sub").chmod(0)
        try:
            r = self.repair()
        finally:
            (self.d / "sub").chmod(0o700)
        self.assertEqual(r.returncode, 1)
        self.assertIn("could not search", r.stderr)
        self.assertEqual(self.calls(), [])

    def test_the_path_is_judged_again_after_the_stop(self):
        # A run between the first look and the stop changed the path: nothing is touched.
        (self.t / "elsewhere").mkdir()
        relink = f'case "$1" in stop) rm "{self.d}"; ln -s "{self.t}/elsewhere" "{self.d}" ;; esac\n'
        self.migration()
        (self.bin / "systemctl").write_text(STUB + relink)
        r = self.repair()
        self.assertEqual(r.returncode, 1)
        self.assertIn("not to the directory", r.stderr)
        self.assertTrue(self.d.is_symlink())
        self.d.unlink()
        self.d.mkdir()
        self.d.chmod(0o755)
        (self.bin / "systemctl").write_text(STUB + relink.replace("rm ", "[ -L " f'"{self.d}"' " ] || rmdir ").replace("ln -s", "ln -sfn"))
        r = self.repair()
        self.assertEqual(r.returncode, 1)
        self.assertIn("became a symlink", r.stderr)


if __name__ == "__main__":
    unittest.main()
