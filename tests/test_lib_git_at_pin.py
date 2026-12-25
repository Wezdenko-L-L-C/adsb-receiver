# SPDX-License-Identifier: Apache-2.0
#
# setup/lib.sh's git_at_pin: a checkout that an earlier run left half made, by a kill or a power cut,
# is brought to the pin by the next run, and nothing beside it is touched. A fetch that fails leaves
# the repository that was there.
#
# lib.sh is sourced as it is, with set -euo pipefail as the steps have it. The repository fetched
# from is a scratch one on this disk, so no network is used. Needs bash and git.

import os
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent


class GitAtPin(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.t = pathlib.Path(tmp.name).resolve()
        self.env = dict(os.environ, GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_SYSTEM="/dev/null")
        self.up, self.src = self.t / "up", self.t / "area/src"
        self.git("init", "-q", str(self.up))
        self.pins = [self.commit("one"), self.commit("two")]

    def git(self, *args):
        return subprocess.run(["git", *args], env=self.env, check=True, capture_output=True,
                              text=True).stdout.strip()

    def commit(self, text):
        (self.up / "file").write_text(text)
        self.git("-C", str(self.up), "add", "file")
        self.git("-C", str(self.up), "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                 "-c", "commit.gpgsign=false", "commit", "-qm", text)
        return self.git("-C", str(self.up), "rev-parse", "HEAD")

    def run_it(self, n=1):
        return subprocess.run(
            ["bash", "-c", f"set -euo pipefail\nsource {ROOT / 'setup/lib.sh'}\ngit_at_pin \"$@\"", "_",
             f"file://{self.up}", self.pins[n], str(self.src)],
            env=self.env, capture_output=True, text=True, timeout=60)

    def at_pin(self, n=1):
        r = self.run_it(n)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.git("-C", str(self.src), "rev-parse", "HEAD"), self.pins[n])
        self.assertEqual((self.src / "file").read_text(), ("one", "two")[n])
        return r.stdout

    def test_a_first_run_and_a_new_pin_remove_nothing(self):
        self.assertNotIn("+ rm", self.at_pin(0))
        self.assertNotIn("+ rm", self.at_pin(1))

    def test_a_run_killed_before_the_remote_was_added(self):
        self.git("init", "-q", str(self.src))
        self.at_pin()

    def test_a_checkout_cut_short(self):
        self.git("init", "-q", str(self.src))
        (self.src / "file").write_text("hal")
        self.at_pin()

    def test_an_init_cut_short(self):
        # Inside another repository, as a git that looked upward would find that one.
        self.git("init", "-q", str(self.src.parent))
        for head in (None, ""):
            with self.subTest(head):
                self.git("init", "-q", str(self.src))
                (self.src / ".git/HEAD").unlink()
                if head is not None:
                    (self.src / ".git/HEAD").write_text(head)
                self.assertIn("not a whole repository", self.at_pin())
        self.assertEqual(self.git("-C", str(self.src.parent), "remote"), "")

    def test_stale_locks_are_removed_and_only_its_own(self):
        self.at_pin(0)
        beside = self.src.parent / "index.lock"
        beside.write_text("")
        for name in ("shallow.lock", "index.lock", "config.lock", "HEAD.lock"):
            (self.src / ".git" / name).write_text("")
        self.at_pin(1)
        self.assertEqual(list((self.src / ".git").rglob("*.lock")), [])
        self.assertTrue(beside.exists())

    RETRY = "trying once more with a new repository"

    def assert_whole(self):
        self.git("-C", str(self.src), "fsck", "--full")
        self.assertEqual(self.git("-C", str(self.src), "status", "--porcelain"), "")
        self.assertFalse((self.src / ".git-fresh").exists())

    def test_a_truncated_index(self):
        for size in (0, 20):
            for n in (0, 1):
                with self.subTest(size=size, pin=n):
                    self.at_pin(0)
                    os.truncate(self.src / ".git/index", size)
                    out = self.at_pin(n)
                    if size:
                        self.assertIn(self.RETRY, out)
                    self.assert_whole()

    def test_truncated_objects(self):
        self.at_pin(0)
        # As loose objects, the form a small fetch leaves; a cut can empty every one.
        objects = [p for p in (self.src / ".git/objects").rglob("*") if p.is_file()]
        self.assertTrue(objects)
        for p in objects:
            p.chmod(0o644)
            os.truncate(p, 0)
        # Another pin has objects of its own. git 2.53 meets the emptied ones only on the way back;
        # 2.56 fails the first fetch over them. Which one is git's affair: there must be one repair.
        there = self.at_pin(1)
        self.assertEqual(self.git("-C", str(self.src), "rev-parse", "HEAD"), self.pins[1])
        back = self.at_pin(0)
        self.assertEqual((there + back).count(self.RETRY), 1, there + back)
        self.assert_whole()

    def test_truncated_objects_of_the_same_pin(self):
        self.at_pin(0)
        for p in (self.src / ".git/objects").rglob("*"):
            if p.is_file():
                p.chmod(0o644)
                os.truncate(p, 0)
        self.assertIn(self.RETRY, self.at_pin(0))
        self.assert_whole()

    def test_a_fetch_that_fails_keeps_the_old_repository_and_says_so(self):
        self.at_pin(0)
        self.up.rename(self.t / "away")
        r = self.run_it(1)
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn(self.RETRY, r.stdout)
        fail = [x for x in r.stderr.splitlines() if x.startswith("xx  FAIL: ")]
        self.assertEqual(len(fail), 1, r.stderr)
        self.assertIn(f"could not fetch {self.pins[1]}", fail[0])
        self.assertIn("Is the network up?", fail[0])
        self.assertEqual(self.git("-C", str(self.src), "rev-parse", "HEAD"), self.pins[0])
        self.assertEqual((self.src / "file").read_text(), "one")
        (self.t / "away").rename(self.up)
        self.at_pin(1)
        self.assert_whole()

    def test_a_checkout_that_fails_twice_ends_the_step(self):
        real = subprocess.run(["bash", "-c", "command -v git"], capture_output=True, text=True).stdout.strip()
        stub = self.t / "bin/git"
        stub.parent.mkdir()
        stub.write_text(f'#!/usr/bin/env bash\n[[ " $* " != *" checkout "* ]] || exit 1\nexec {real} "$@"\n')
        stub.chmod(0o755)
        self.env["PATH"] = f"{stub.parent}:{self.env['PATH']}"
        r = self.run_it()
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertEqual(r.stdout.count(" checkout "), 2)
        self.assertIn("xx  FAIL: could not check out", r.stderr)


if __name__ == "__main__":
    unittest.main()
