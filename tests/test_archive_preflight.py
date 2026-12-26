# SPDX-License-Identifier: Apache-2.0
#
# bin/archive-preflight, run for real on stubbed tools: which directories each --stream touches,
# whose .part it renames, and the lock every run shares.
#
# The script needs root and a mounted drive. The test runs a copy whose root check, paths, group
# and lock wait are replaced (each replacement is asserted, so a reworded line fails here), with
# stubs on PATH for blkid, findmnt, getent, runuser, systemd-run, stat, chown and systemctl. find, flock, the /proc scan
# and what the script does in Python are the real ones; the stubs of python3, chmod and mv run the
# real one, after a test's hook if there is one.

import fcntl
import grp
import os
import pathlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
GROUP = grp.getgrgid(os.getgid()).gr_name

# A test's swap.sh changes the tree once, after a tool has read it and before the tool acts on what
# it read: for chmod and mv, which are given a path, before they run; for on_tree's walk, right after
# the lstat of the entry named in swap-at, in the walk whose number is there too.
SWAP = 'if [[ -e $FAKE/swap.sh ]]; then s=$(<"$FAKE/swap.sh"); rm "$FAKE/swap.sh"; bash -c "$s"; fi\n'
SWAP_PY = """
import os
def hook(real=os.stat, fake=os.environ["FAKE"]):
    at, walk = open(fake + "/swap-at").read().split()
    seen = []
    def lstat(name, **k):
        st = real(name, **k)
        if "dir_fd" in k and name == at:
            seen.append(name)
            if len(seen) == int(walk):
                commands = open(fake + "/swap.sh").read()
                os.unlink(fake + "/swap.sh")
                os.system(commands)
        return st
    return lstat
os.stat = hook()
"""

# For runuser and systemd-run: the options, up to --, are logged, one a line; the command runs as the
# test's user, in no sandbox. A test's probe-hook.py goes in front of the program the probe gets on its
# stdin; a no-start has systemd-run fail as it does when it cannot start the unit.
RUN_PROBE = ('while [[ $1 != -- ]]; do echo "$1"; shift; done >>"$FAKE/${0##*/}.log"; shift\n'
             'if [[ -e $FAKE/probe-before ]]; then . "$FAKE/probe-before"; fi\n'
             'if [[ -e $FAKE/probe-hook.py ]]; then cat "$FAKE/probe-hook.py" - | "$@"; else exec "$@"; fi')

STUBS = {
    "chmod": SWAP + f'exec {shutil.which("chmod")} "$@"',
    "mv": SWAP + f'exec {shutil.which("mv")} "$@"',
    # -I - <what>: on_tree's program, on stdin.
    "python3": f'if [[ $* == "-I - "[rt]* && -e $FAKE/swap.sh ]]; then cat "$FAKE/swap.py" - | {sys.executable} "$@"\n'
               f'else exec {sys.executable} "$@"; fi',
    "blkid": 'case " $* " in *" TYPE "*) echo ext4 ;; *) echo /dev/sdz1 ;; esac',
    "findmnt": 'case " $* " in *" -nr "*) echo "/dev/sdz1 ext4 rw,noatime" ;; *) echo "(stub)" ;; esac',
    "getent": "exit 0",
    "runuser": RUN_PROBE,
    "systemd-run": 'if [[ -e $FAKE/no-start ]]; then . "$FAKE/no-start"; fi\n' + RUN_PROBE,
    # A test's at-chown.sh changes the top directory as its owner could, just before it is root's.
    "chown": 'if [[ -e $FAKE/no-chown ]]; then exit 1; fi\n'
             'if [[ -e $FAKE/at-chown.sh ]]; then . "$FAKE/at-chown.sh"; fi; echo "$*" >>"$FAKE/chown.log"',
    # The archive's top directory: root's, or top-owner's; its mode is the real one.
    "stat": 'o=0:0; if [[ -e $FAKE/top-owner ]]; then o=$(<"$FAKE/top-owner"); fi\n'
            f'[[ $# == 4 && $1 == -c && $3 == -- && $4 == "$FAKE/archive" ]] && {shutil.which("stat")} -c "${{2/\\%u:%g/$o}}" -- "$4"',
    # show -p ActiveState --value <unit>
    "systemctl": 'cat "$FAKE/state-${*: -1}" 2>/dev/null || echo inactive',
}
AIR_UNIT = "adsb-uat-writer@air.service"
GROUND_UNIT = "adsb-uat-writer@ground.service"
STREAM_DIRS = {"beast": ("beast", "spool"), "uat-air": ("uat-air",), "uat-ground": ("uat-ground",)}


class PreflightTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = pathlib.Path(tmp.name).resolve()
        self.mp = self.dir / "archive"
        self.mp.mkdir()
        self.mp.chmod(0o755)
        self.lock = self.dir / "preflight.lock"
        stubs = self.dir / "stubs"
        stubs.mkdir()
        for name, body in STUBS.items():
            (stubs / name).write_text("#!/usr/bin/env bash\n" + body + "\n")
            (stubs / name).chmod(0o755)
        (self.dir / "swap.py").write_text(SWAP_PY)
        (self.dir / "station.yml").write_text("archive:\n  label: adsb-archive\n  min_free_gb: 0\n")
        text = (ROOT / "bin/archive-preflight").read_text()
        for old, new in (
                ("((EUID == 0)) || cantrun", "true || cantrun"),
                ("STATION=/etc/adsb-receiver/station.yml", f"STATION={self.dir}/station.yml"),
                ("MP=/var/lib/adsb-receiver/archive\n", f"MP={self.mp}\n"),
                ("GROUP_NAME=adsb-operator\n", f"GROUP_NAME={GROUP}\n"),
                ("LOCK=/run/adsb-archive-preflight.lock\n", f"LOCK={self.lock}\n"),
                ("LOCK_WAIT_S=30 ", "LOCK_WAIT_S=1 ")):
            self.assertEqual(text.count(old), 1, old)
            text = text.replace(old, new)
        self.script = self.dir / "archive-preflight"
        self.script.write_text(text)
        self.env = dict(os.environ, FAKE=str(self.dir), PATH=f"{stubs}:{os.environ['PATH']}")

    def run_it(self, *args, rc=0):
        r = subprocess.run(["bash", str(self.script), *args], env=self.env, text=True, timeout=60,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.assertEqual(r.returncode, rc, r.stdout)
        return r.stdout

    def part(self, d, name="20261004T120000Z"):
        day = self.mp / d / "2026-10-04"
        day.mkdir(parents=True, exist_ok=True)
        p = day / f"{name}.{d}.pcap.part"
        p.write_bytes(b"x")
        p.chmod(0o600)  # the group cannot read it: something for the repair to find
        return p

    def torn(self, p):
        return p.with_name(p.name[:-len(".part")] + ".torn")

    def tree(self, *dirs):
        """Every path under dirs, with its mode and mtime."""
        out = {}
        for d in dirs:
            for p in [self.mp / d, *(self.mp / d).rglob("*")]:
                st = p.lstat()
                out[str(p)] = (st.st_mode, st.st_mtime_ns)
        return out

    def test_each_stream_creates_only_its_own_directories_and_probes_as_its_writer_runs(self):
        # 1090's probe is runuser's alone. 978's is systemd-run's alone (its options: the next test).
        for args, dirs, user in (
                ((), ("beast", "spool"), "adsb-receiver"),
                (("--stream", "beast"), (), "adsb-receiver"),
                (("--stream", "uat-air"), ("uat-air",), "adsb-uat"),
                (("--stream", "uat-ground"), ("uat-ground",), "adsb-uat")):
            before = set(os.listdir(self.mp))
            for log in ("chown.log", "runuser.log", "systemd-run.log"):
                (self.dir / log).unlink(missing_ok=True)
            out = self.run_it(*args)
            self.assertIn("probe: ok", out)
            self.assertEqual(set(os.listdir(self.mp)) - before, set(dirs))
            if dirs:
                self.assertEqual((self.dir / "chown.log").read_text().splitlines(),
                                 [f"{user}:{GROUP} {self.mp}/{d}" for d in dirs])
            sandboxed = user == "adsb-uat"
            self.assertEqual((self.dir / "systemd-run.log").exists(), sandboxed)
            self.assertEqual((self.dir / "runuser.log").exists(), not sandboxed)
            if not sandboxed:
                self.assertEqual((self.dir / "runuser.log").read_text(), "-u\nadsb-receiver\n")
            for d in dirs:
                self.assertEqual((self.mp / d).stat().st_mode & 0o7777, 0o2770)

    def test_a_978_probe_has_its_writers_sandbox(self):
        step = (ROOT / "setup/steps/42-uat-writer.sh").read_text()
        sandbox = re.search(r"^sandbox\(\) \{\n.*?^\}\n", step, re.M | re.S)[0]
        for stream in ("uat-air", "uat-ground"):
            own = f"{self.mp}/{stream}"
            unit = subprocess.run(["bash", "-c", f"GROUP_NAME={GROUP}\n{sandbox}sandbox '{own}'"],
                                  text=True, check=True, stdout=subprocess.PIPE).stdout
            wanted = [line for line in unit.splitlines() if not line.startswith("#")]
            self.assertGreater(len(wanted), 15)
            wanted += ["User=adsb-uat", "Group=adsb-uat", f"SupplementaryGroups={GROUP}", "UMask=0007",
                       "OOMScoreAdjust=500", "RestrictAddressFamilies=AF_UNIX", "IPAddressDeny=any",
                       "RuntimeMaxSec=30", "TimeoutStopSec=5"]
            self.run_it("--stream", stream)
            log = self.dir / "systemd-run.log"
            args = log.read_text().splitlines()
            log.unlink()
            props = [value for flag, value in zip(args, args[1:]) if flag == "-p"]
            self.assertEqual(sorted(props), sorted(wanted))
            rest = [a for a in args if a != "-p" and a not in props and not a.startswith("--description=")]
            self.assertEqual(sorted(rest), ["--collect", "--pipe", "--quiet", "--wait"])

    def test_a_sandbox_that_does_not_start_is_the_check_failing_not_the_drive(self):
        # What it prints must not be taken for the probe's own word on the drive.
        for says, code in (("Failed to connect to system scope bus", 1), ("No space left on device", 1), ("", 226)):
            (self.dir / "no-start").write_text(f'echo "{says}" >&2; exit {code}\n')
            out = self.run_it("--stream", "uat-air", rc=1)
            self.assertIn(says, out)
            self.assertIn(f"CHECK FAILED TO RUN: the probe's sandbox did not start, so the drive was not tried (systemd-run exited {code};", out)
            self.assertNotIn("NOT READY", out)
            self.assertNotIn("FULL", out)
        self.assertIn("probe: ok", self.run_it())    # 1090 does not ask for it

    def test_a_978_probe_stopped_at_its_bound_is_not_ready(self):
        # As systemd-run ends for RuntimeMaxSec=: 1, and no word from the probe but its first.
        (self.dir / "no-start").write_text('echo "probe: started" >&2; exit 1\n')
        self.assertIn("NOT READY: the probe failed", self.run_it("--stream", "uat-air", rc=2))

    def test_only_a_978_run_needs_systemd_run(self):
        # A PATH with every tool of the script but that one.
        tools = self.dir / "tools"
        tools.mkdir()
        for t in ("bash", "env", "cat", "date", "df", "awk", "find", "flock", "grep", "mkdir", "realpath",
                  "rm", "stat", "tail"):
            (tools / t).symlink_to(shutil.which(t))
        (self.dir / "stubs" / "systemd-run").unlink()
        self.env["PATH"] = f"{self.dir}/stubs:{tools}"
        self.assertIn("systemd-run is not installed", self.run_it("--stream", "uat-air", rc=1))
        self.assertIn("READY", self.run_it())

    def test_each_stream_repairs_only_its_own(self):
        for stream, own in STREAM_DIRS.items():
            parts = {d: self.part(d) for dirs in STREAM_DIRS.values() for d in dirs}
            others = [d for d in parts if d not in own]
            before = self.tree(*others)
            self.run_it("--stream", stream)
            self.assertEqual(self.tree(*others), before, stream)
            for d in own:
                self.assertFalse(parts[d].exists())
                self.assertEqual(self.torn(parts[d]).stat().st_mode & 0o060, 0o060)
                self.torn(parts[d]).unlink()

    def test_only_the_streams_own_unit_being_active_spares_a_part(self):
        air = self.part("uat-air")
        (self.dir / f"state-{AIR_UNIT}").write_text("active\n")
        self.assertIn(f"{AIR_UNIT} is active", self.run_it("--stream", "uat-air"))
        self.assertTrue(air.exists())

        (self.dir / f"state-{AIR_UNIT}").write_text("activating\n")
        (self.dir / f"state-{GROUND_UNIT}").write_text("active\n")
        (self.dir / "state-adsb-writer.service").write_text("active\n")
        self.run_it("--stream", "uat-air")
        self.assertFalse(air.exists())
        self.assertTrue(self.torn(air).exists())

    def test_a_part_a_process_holds_open_is_spared(self):
        live, dead = self.part("uat-ground"), self.part("uat-ground", "20261004T121000Z")
        with open(live, "ab"):
            self.run_it("--stream", "uat-ground")
        self.assertTrue(live.exists())
        self.assertTrue(self.torn(dead).exists())

    def test_a_link_in_the_directorys_place_is_not_ready(self):
        elsewhere = self.dir / "elsewhere"
        elsewhere.mkdir()
        (self.mp / "uat-air").symlink_to(elsewhere)
        self.assertIn("symbolic link", self.run_it("--stream", "uat-air", rc=2))
        self.assertEqual(os.listdir(elsewhere), [])
        self.run_it()  # and the 1090 run does not mind

    def test_bad_arguments_cannot_run(self):
        for args in (("--stream",), ("--stream", "uat"), ("--stream", ""), ("uat-air",),
                     ("--stream", "uat-air", "x")):
            self.run_it(*args, rc=1)
        self.assertEqual(os.listdir(self.mp), [])

    def test_a_held_lock_stops_a_978_run_and_never_a_1090_one(self):
        with open(self.lock, "w") as fh:
            fcntl.flock(fh, fcntl.LOCK_EX)
            self.assertIn("could not take", self.run_it("--stream", "uat-air", rc=1))
            self.assertEqual(os.listdir(self.mp), [])
            out = self.run_it()
            self.assertIn("Carrying on without it", out)
            self.assertIn("READY", out)

    def test_a_run_waits_for_the_lock(self):
        with open(self.lock, "w") as fh:
            fcntl.flock(fh, fcntl.LOCK_EX)
            t = threading.Timer(0.4, fcntl.flock, (fh, fcntl.LOCK_UN))
            t.start()
            self.assertIn("READY", self.run_it("--stream", "uat-ground"))
            t.join()

    def test_the_lock_file_is_the_owners_alone(self):
        self.run_it()
        self.assertEqual(self.lock.stat().st_mode & 0o777, 0o600)

    def test_a_lock_that_cannot_be_opened_does_not_stop_a_1090_run(self):
        self.lock.mkdir()
        self.assertIn("Carrying on without it", self.run_it())
        self.run_it("--stream", "uat-air", rc=1)

    # --- the drive's top directory ---

    def test_a_top_directory_is_made_roots_alone_to_write_and_open_to_all_to_enter(self):
        fix = "fix chown root:root: {0} (was 1000:1000)\n", "fix chmod go-w,a+rx: {0} (was {1:o})\n"
        for args in ((), ("--stream", "uat-air")):
            for owner, mode, after, said in (
                    ("0:0", 0o755, 0o755, ()), ("1000:1000", 0o755, 0o755, fix[:1]),
                    ("0:0", 0o700, 0o755, fix[1:]), ("0:0", 0o750, 0o755, fix[1:]),
                    ("0:0", 0o2770, 0o2755, fix[1:]), ("0:0", 0o711, 0o755, fix[1:]),
                    ("0:0", 0o754, 0o755, fix[1:]), ("1000:1000", 0o700, 0o755, fix),
                    ("0:0", 0o775, 0o755, fix[1:]), ("0:0", 0o757, 0o755, fix[1:]),
                    ("1000:1000", 0o1777, 0o1755, fix)):
                with self.subTest(args=args, owner=owner, mode=oct(mode)):
                    self.run_it(*args)    # makes the directories, so that chown.log holds only this repair
                    log = self.dir / "chown.log"
                    log.unlink(missing_ok=True)
                    (self.dir / "top-owner").write_text(owner)
                    self.mp.chmod(mode)
                    out = self.run_it(*args)
                    self.assertEqual(stat.S_IMODE(self.mp.stat().st_mode), after)
                    self.assertEqual(log.read_text() if log.exists() else "",
                                     "" if owner == "0:0" else f"0:0 -- {self.mp}\n")
                    lines = [line.format(self.mp, mode) for line in said]
                    self.assertEqual([line for line in out.splitlines(True) if line.startswith("fix ")], lines)
                    self.assertIn("READY: ", out)
                    (self.dir / "top-owner").unlink()

    def test_a_mode_changed_just_before_the_chown_is_repaired(self):
        (self.dir / "top-owner").write_text("1000:1000")
        for mode in (0o777, 0o700):
            with self.subTest(mode=oct(mode)):
                self.mp.chmod(0o755)
                (self.dir / "at-chown.sh").write_text(
                    f'if [[ $* == "0:0 -- $FAKE/archive" ]]; then {shutil.which("chmod")} {mode:o} "$FAKE/archive"; fi\n')
                out = self.run_it()
                self.assertEqual(stat.S_IMODE(self.mp.stat().st_mode), 0o755)
                self.assertIn(f"fix chmod go-w,a+rx: {self.mp} (was {mode:o})\n", out)

    def test_the_top_directory_is_repaired_before_anything_is_made_in_it(self):
        self.mp.chmod(0o777)
        out = self.run_it()
        self.assertLess(out.index("fix chmod go-w,a+rx"), out.index("fix created"))

    def test_a_top_directory_that_cannot_be_repaired_is_not_ready(self):
        (self.dir / "top-owner").write_text("1000:1000")
        (self.dir / "no-chown").write_text("")
        self.assertIn("NOT READY: ", self.run_it(rc=2))
        (self.dir / "top-owner").unlink()
        self.mp.chmod(0o777)
        (self.dir / "stubs" / "chmod").write_text("#!/usr/bin/env bash\nexit 1\n")
        self.assertIn("NOT READY: ", self.run_it(rc=2))
        self.assertEqual(os.listdir(self.mp), [])

    # --- the probe's file ---

    PROBE = ".archive-preflight-probe."

    def victim(self):
        """A finished 1090 recording, for a planted link to point at."""
        (self.mp / "beast").mkdir()
        (self.mp / "uat-air").mkdir()
        v = self.mp / "beast" / "20261004T120000Z.beast"
        v.write_bytes(b"1090")
        return v

    def probes(self, d="uat-air"):
        return [n for n in os.listdir(self.mp / d) if n.startswith(self.PROBE)]

    def test_a_link_planted_at_the_probes_name_is_not_written_through(self):
        # Planted at the last moment, at the very name: the worst case, a name that was guessed.
        v = self.victim()
        (self.dir / "probe-before").write_text(
            f'for a; do case $a in */{self.PROBE}*.part) ln -s "{v}" "$a" ;; esac; done\n')
        out = self.run_it("--stream", "uat-air", rc=2)
        self.assertIn("NOT READY: the probe failed", out)
        self.assertEqual(v.read_bytes(), b"1090")
        self.assertEqual(self.probes(), [])

    def test_the_probes_name_is_not_the_same_twice_and_holds_the_pid(self):
        names = set()
        for _ in range(2):
            m = re.search(r"delete \S+/(\.archive-preflight-probe\.[0-9]+\.[0-9a-f]{16}\.part) as", self.run_it())
            self.assertIsNotNone(m)
            names.add(m[1].split(".")[3])
        self.assertEqual(len(names), 2)
        self.assertEqual(self.probes("beast"), [])

    def test_stale_probe_entries_are_deleted_but_no_directory_and_no_live_runs_file(self):
        v = self.victim()
        d = self.mp / "uat-air"
        live, dead = os.getpid(), 2 ** 22 + 1    # over the kernel's highest PID
        gone = [f"{dead}.part", f"{dead}.00ff.part", "x.part", f"{live}.link.part", f"{live}.00ff.part"]
        (d / (self.PROBE + gone[0])).write_text("old style")
        (d / (self.PROBE + gone[1])).write_text("new style")
        os.mkfifo(d / (self.PROBE + gone[2]))
        (d / (self.PROBE + gone[3])).symlink_to(v)
        (d / (self.PROBE + gone[4])).symlink_to(v)    # a live PID does not spare a link
        kept = [f"{live}.part", f"{live}.00aa.part", f"{dead}.dir.part"]
        (d / (self.PROBE + kept[0])).write_text("")
        (d / (self.PROBE + kept[1])).write_text("")
        (d / (self.PROBE + kept[2])).mkdir()
        out = self.run_it("--stream", "uat-air")
        self.assertEqual(sorted(self.probes()), sorted(self.PROBE + k for k in kept))
        self.assertEqual(out.count("fix deleted a stale probe file: "), len(gone))
        self.assertEqual(v.read_bytes(), b"1090")

    def test_a_full_drive_does_not_refuse_and_any_other_failure_does(self):
        for call in ("open", "write", "fsync"):
            for code, rc in (("ENOSPC", 0), ("EIO", 2)):
                # The error's own text is not English, as under another locale.
                (self.dir / "probe-hook.py").write_text(
                    "import errno, os\n"
                    f"real = os.{call}\n"
                    "def fail(*a, **k):\n"
                    "    if 'dir_fd' not in k and real is os_open: return real(*a, **k)\n"
                    f"    raise OSError(errno.{code}, 'kein Platz')\n"
                    f"os_open = os.open\nos.{call} = fail\n")
                for stream in ("beast", "uat-air"):
                    out = self.run_it("--stream", stream, rc=rc)
                    self.assertEqual("The archive drive is FULL" in out, rc == 0, out)
                    self.assertEqual("NOT READY: the probe failed" in out, rc == 2, out)
                    self.assertEqual(self.probes(stream), [], (stream, call, code))

    # --- root's work inside the directories ---

    def outside(self):
        """A directory outside the archive with the names a swapped one had, and its state."""
        out = self.dir / "outside"
        (out / "sub").mkdir(parents=True)
        (out / "a.part").write_bytes(b"theirs")
        (out / "a.part").chmod(0o600)
        (out / "sub").chmod(0o700)
        return out, lambda: [(p.name, p.lstat().st_mode) for p in sorted(out.rglob("*"))]

    def swap(self, at):
        """uat-air/day, with an a.part and a sub/, is swapped for a link to outside/ in the middle."""
        out, state = self.outside()
        day = self.mp / "uat-air" / "day"
        (day / "sub").mkdir(parents=True)
        (day / "a.part").write_bytes(b"x")
        (self.dir / "swap-at").write_text(at)
        (self.dir / "swap.sh").write_text(f'mv "{day}" "{self.dir}/moved"\nln -s "{out}" "{day}"\n')
        return day, state

    def test_a_directory_swapped_for_a_link_is_not_repaired_through(self):
        # In the walk that repairs that entry: the second is for files, the third for directories.
        for at, name, mode in (("day 2", "a.part", 0o600), ("a.part 2", "a.part", 0o600), ("sub 3", "sub", 0o700)):
            with self.subTest(at=at, name=name):
                day, state = self.swap(at)
                (day / name).chmod(mode)
                before = state()
                self.run_it("--stream", "uat-air")
                self.assertFalse((self.dir / "swap.sh").exists(), "the hook did not run")
                self.assertTrue(day.is_symlink())
                self.assertEqual(state(), before)
                day.unlink()
                shutil.rmtree(self.dir / "moved")
                shutil.rmtree(self.dir / "outside")

    def test_a_directory_swapped_for_a_link_has_no_part_renamed_through_it(self):
        day, state = self.swap("a.part 1")
        for p, mode in ((day / "a.part", 0o660), (day / "sub", 0o770), (day, 0o770), (day.parent, 0o770)):
            p.chmod(mode)    # nothing to repair, so the old script's first hook is mv
        # Skip the repair passes: the hook is for the rename's walk.
        stub = self.dir / "stubs" / "python3"
        stub.write_text(stub.read_text().replace('"-I - "[rt]*', '"-I - "t*'))
        before = state()
        self.run_it("--stream", "uat-air")
        self.assertFalse((self.dir / "swap.sh").exists(), "the hook did not run")
        self.assertEqual(state(), before)

    def test_a_link_in_the_tree_is_neither_followed_nor_changed(self):
        _, state = self.outside()
        before = state()
        (self.mp / "uat-air").mkdir()
        for name, to in (("day", "outside"), ("f.part", "outside/a.part")):
            (self.mp / "uat-air" / name).symlink_to(self.dir / to)
        out = self.run_it("--stream", "uat-air")
        self.assertEqual(state(), before)
        self.assertNotIn("/day", out)
        self.assertTrue((self.mp / "uat-air" / "f.part").is_symlink())

    def test_each_repair_is_made_and_reported(self):
        air = self.mp / "uat-air"
        day = air / "day"
        day.mkdir(parents=True)
        odd = os.fsencode(day) + b"/new\nline\xff.pcap"
        for p, mode in ((os.fsencode(day / "f.pcap"), 0o4600), (odd, 0o600)):
            with open(p, "wb"):
                pass
            os.chmod(p, mode)
        os.mkfifo(day / "fifo", 0o600)    # opened the plain way, it would block
        os.chmod(day / "fifo", 0o1600)
        os.chmod(day, 0o3700)
        os.chmod(air, 0o2770)
        r = subprocess.run(["bash", str(self.script), "--stream", "uat-air"], env=self.env, timeout=60,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.assertEqual(r.returncode, 0, r.stdout)
        d = os.fsencode(day)
        for line in (b"fix chmod g+rw: " + d + b"/f.pcap", b"fix chmod g+rw: " + odd,
                     b"fix chmod g+rwx: " + d, b"fix chmod -t: " + d, b"fix chmod -t: " + d + b"/fifo"):
            self.assertIn(line + b"\n", r.stdout)
        self.assertEqual(r.stdout.count(b"\nfix "), 5, r.stdout)
        self.assertEqual([stat.S_IMODE(os.lstat(p).st_mode) for p in (day / "f.pcap", odd, day, day / "fifo")],
                         [0o4660, 0o660, 0o2770, 0o600])

    @unittest.skipUnless(len(set(os.getgroups()) - {os.getgid()}) and os.getuid(), "needs a second group")
    def test_a_wrong_group_is_repaired_on_all_but_links(self):
        other = next(g for g in os.getgroups() if g != os.getgid())
        day = self.mp / "uat-air" / "day"
        day.mkdir(parents=True)
        (day / "f").write_bytes(b"")
        os.mkfifo(day / "fifo")
        (day / "link").symlink_to("f")
        for p in (day / "f", day / "fifo", day / "link", day):
            os.chown(p, -1, other, follow_symlinks=False)
        day.chmod(0o2770)
        out = self.run_it("--stream", "uat-air")
        for p in (day / "f", day / "fifo", day):
            self.assertIn(f"fix chgrp {GROUP}: {p}\n", out)
            self.assertEqual(p.lstat().st_gid, os.getgid())
        self.assertEqual((day / "link").lstat().st_gid, other)
        self.assertEqual(stat.S_IMODE(day.stat().st_mode), 0o2770)    # the setgid bit outlives it

    @unittest.skipUnless(os.getuid(), "root may do anything")
    def test_an_entry_that_cannot_be_repaired_stops_nothing(self):
        # A directory that cannot be opened until the third walk has repaired its mode.
        shut, after = self.mp / "uat-air" / "shut", self.mp / "uat-air" / "z"
        shut.mkdir(parents=True)
        after.write_bytes(b"")
        after.chmod(0o600)
        shut.chmod(0)
        self.addCleanup(shut.chmod, 0o700)
        out = self.run_it("--stream", "uat-air")
        self.assertIn(f"{shut}: Permission denied", out)
        self.assertIn(f"fix chmod g+rwx: {shut}\n", out)
        self.assertIn(f"fix chmod g+rw: {after}\n", out)
        self.assertIn("READY", out)

    def test_a_tree_too_deep_is_left_and_stops_nothing(self):
        d = self.mp / "uat-air" / "/".join("d" * 70)
        d.mkdir(parents=True)
        out = self.run_it("--stream", "uat-air")
        self.assertIn("is too deep", out)
        self.assertIn("READY", out)

    def test_a_torn_part_never_replaces_anything(self):
        p = self.part("uat-air")
        base = p.name[:-len(".part")]
        self.torn(p).write_bytes(b"first")
        (p.parent / f"{base}.1.torn").symlink_to("nowhere")
        out = self.run_it("--stream", "uat-air")
        self.assertIn(f"fix torn: {p} -> {p.parent}/{base}.2.torn\n", out)
        self.assertIn("torn .part files renamed: 1\n", out)
        self.assertEqual(self.torn(p).read_bytes(), b"first")
        self.assertEqual((p.parent / f"{base}.2.torn").read_bytes(), b"x")
        self.assertFalse(p.exists())


if __name__ == "__main__":
    unittest.main()
