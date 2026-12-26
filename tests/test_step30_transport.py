# SPDX-License-Identifier: Apache-2.0
#
# setup/steps/30-archive-drive.sh's transport check: a USB archive must be on a 480 Mb/s link, an
# NVMe one must be a partition of a PCIe NVMe disk (A5 of #33, PLAN §9h), and anything else fails.
# Also format_help's NVMe warning, the installed mount unit's text, and the weekly trim's drop-in on
# fstrim.service: installed for an NVMe archive, absent (and removed) for a USB one. And the repair of
# the drive's top directory, and verify's check of it.
#
# The step itself is not run: it needs root, systemd and a real drive. The test takes the functions,
# as written, out of the step (a renamed one fails here rather than testing nothing) and runs them
# under setup/lib.sh, with set -euo pipefail as the step has it. SYSFS, a plain variable in the step,
# points at a temporary tree with sysfs's shape: real directories under devices/, and class/block/
# links to them. The NVMe tree's shape was read from an x86 machine's PCIe NVMe, not from a Pi 5; the
# others are written from the kernel's usual layout. lsusb and lsblk are stubs. For the trim, UNIT_DIR
# is a temporary directory and systemctl a stub whose loaded fstrim.service changes only on
# daemon-reload; its output's shape was read from systemd 259. stat and chown are stubbed because
# the test is not root, and so is lib.sh's trusted_dir, which would refuse a temporary directory that
# is the test user's (test_install_if_changed.py runs it for real). Nothing here runs a real fstrim. Needs bash.

import hashlib
import os
import pathlib
import re
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
STEP = ROOT / "setup/steps/30-archive-drive.sh"
FUNCS = ("usb_device_above", "check_transport", "check_nvme_partition", "format_help", "render_units",
         "install_if_changed", "render_trim", "trim_loaded", "archive_on_nvme", "install_trim", "check_trim",
         "install_drive_dirs", "check_top_dir")
DISTRO = "/sbin/fstrim --listed-in /etc/fstab:/proc/self/mountinfo --verbose --quiet-unsupported"
# is-enabled and is-active read files; show prints the distro's entry, then the drop-in as it was at
# the last daemon-reload.
SYSTEMCTL = r"""#!/usr/bin/env bash
T=@T@
D=$T/units/fstrim.service.d/adsb-receiver.conf
echo "$*" >>"$T/calls"
case "$*" in
  daemon-reload) rm -f "$T/loaded"; [[ ! -f $D ]] || cp "$D" "$T/loaded" ;;
  "show fstrim.service -p ExecStart")
    [[ -f $T/no-distro ]] || echo "ExecStart={ path=/sbin/fstrim ; argv[]=@DISTRO@ ; ignore_errors=no ; pid=0 }"
    [[ ! -f $T/loaded ]] || sed -n "s|^ExecStart=-/bin/sh -c '\(.*\)'$|ExecStart={ path=/bin/sh ; argv[]=/bin/sh -c \1 ; ignore_errors=yes ; pid=0 }|p" "$T/loaded" ;;
  "is-enabled --quiet fstrim.timer") [[ -f $T/enabled ]] ;;
  "is-active --quiet fstrim.timer") [[ -f $T/active ]] ;;
  "is-enabled fstrim.timer") if [[ -f $T/enabled ]]; then echo enabled; else echo disabled; exit 1; fi ;;
  "is-active fstrim.timer") if [[ -f $T/active ]]; then echo active; else echo inactive; exit 3; fi ;;
  "enable fstrim.timer") touch "$T/enabled" ;;
  "start fstrim.timer") touch "$T/active" ;;
  *) echo "unexpected systemctl $*" >&2; exit 99 ;;
esac
"""
USB = "devices/platform/scb/fd500000.pcie/pci0000:00/0000:00:00.0/0000:01:00.0/usb1/1-1/1-1.3"
SCSI = "1-1.3:1.0/host0/target0:0:0/0:0:0:0/block"
NVME = "devices/platform/axi/1000110000.pcie/pci0001:00/0001:00:00.0/0001:01:00.0/nvme/nvme0"
# The mount unit as every rig already has it. A changed byte, comments included, makes a mounted
# rig ask for a reboot; change this only when that is meant.
UNIT_SHA256 = "7faa1b4caf5e610d78c94fe1525b571dbd5c2a84d84f458ace160af262ad89de"


def function_text(src, name):
    m = re.search(rf"^{name}\(\) \{{\n.*?^\}}\n", src, re.M | re.S)
    return m.group(0) if m else None


class Step30(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.t = pathlib.Path(self.tmp.name).resolve()
        src = STEP.read_text()
        self.body = ""
        for name in FUNCS:
            text = function_text(src, name)
            self.assertIsNotNone(text, f"{name} not found in {STEP}; update this test")
            self.body += text
        verify = function_text(src, "verify")
        self.assertIn('\n  check_transport "$kname"\n', verify, "verify no longer checks the transport")
        self.assertIn("\nSYSFS=/sys\n", src)
        self.sys = self.t / "sys"
        (self.sys / "class/block").mkdir(parents=True)
        stubs = self.t / "bin"
        stubs.mkdir()
        for name in ("lsusb", "lsblk"):
            (stubs / name).write_text(f"#!/usr/bin/env bash\necho '{name} stub'\n")
            (stubs / name).chmod(0o755)
        self.assertIn("\n  check_trim\n", verify, "verify no longer checks the trim")
        self.assertRegex(verify, r'(?s)\n  "\$PREFLIGHT" \|\| rc=\$\?\n.*\n  check_top_dir "\$rc"\n',
                         "verify no longer checks the top directory after the preflight")
        self.assertIn("\n  install_trim\n", function_text(src, "install_step"))
        self.trim_vars = "".join(re.search(rf"^{v}=.*\n", src, re.M).group(0) for v in ("TRIM_DROPIN", "TRIM_SH"))
        self.dropin = self.t / "units/fstrim.service.d/adsb-receiver.conf"
        for name, text in (
            ("systemctl", SYSTEMCTL.replace("@T@", str(self.t)).replace("@DISTRO@", DISTRO)),
            ("stat", "#!/usr/bin/env bash\necho 'root:root 644'\n"),
            ("chown", "#!/usr/bin/env bash\n"),
        ):
            (stubs / name).write_text(text)
            (stubs / name).chmod(0o755)
        self.timer(True)
        self.env = dict(os.environ, PATH=f"{stubs}:{os.environ['PATH']}")

    def tearDown(self):
        self.tmp.cleanup()

    def timer(self, on):
        for name in ("enabled", "active"):
            if on:
                (self.t / name).touch()
            else:
                (self.t / name).unlink(missing_ok=True)

    def trim(self, call, dev):
        """Run a trim function; return its result and the systemctl calls that change something."""
        calls = self.t / "calls"
        calls.unlink(missing_ok=True)
        r = self.run_fn(call, dev)
        lines = calls.read_text().splitlines() if calls.exists() else []
        return r, [c for c in lines if not c.startswith(("show ", "is-"))]

    def block(self, path, partition=None):
        """A block device's sysfs directory, and its class/block link."""
        d = self.sys / path
        d.mkdir(parents=True, exist_ok=True)
        if partition:
            (d / "partition").write_text(f"{partition}\n")
        (self.sys / "class/block" / d.name).symlink_to(d)

    def usb(self, speed, disk="sda", part="sda1"):
        self.block(f"{USB}/{SCSI}/{disk}")
        self.block(f"{USB}/{SCSI}/{disk}/{part}", 1)
        (self.sys / USB / "speed").write_text(f"{speed}\n")
        (self.sys / USB / "busnum").write_text("1\n")

    def nvme(self, transport="pcie"):
        self.block(f"{NVME}/nvme0n1")
        self.block(f"{NVME}/nvme0n1/nvme0n1p3", 3)
        if transport:
            (self.sys / NVME / "transport").write_text(f"{transport}\n")

    def run_fn(self, call, dev="/dev/none"):
        script = self.t / "run.sh"
        script.write_text(
            "set -euo pipefail\n"
            f'source "{ROOT}/setup/lib.sh"\n'
            "trusted_dir() { :; }\n"
            f"SYSFS={self.sys} DEV={dev} LABEL=adsb-archive WORK={self.t}\n"
            "MP=/var/lib/adsb-receiver/archive BY_LABEL=/dev/disk/by-label/adsb-archive\n"
            "FSCK_UNIT='systemd-fsck@dev-disk-by\\x2dlabel-adsb\\x2darchive.service'\n"
            f"UNIT_DIR={self.t}/units CHANGED=0 ADSB_REBOOT_FLAG={self.t}/reboot\n"
            + self.trim_vars + self.body + call + "\n")
        r = subprocess.run(["bash", str(script)], env=self.env, capture_output=True, text=True, timeout=60)
        self.out = r.stdout + r.stderr
        return r

    def check(self, kname):
        return self.run_fn(f"check_transport {kname}", f"/dev/{kname}")

    def assert_dies(self, kname, *texts):
        r = self.check(kname)
        self.assertEqual(r.returncode, 1, self.out)
        self.assertNotIn("PASS", self.out)
        for text in texts:
            self.assertIn(text, r.stderr)

    # --- the drive's top directory --------------------------------------------------------

    def test_a_top_directory_is_made_roots_alone_to_write_and_open_to_all_first(self):
        chmod = "chmod go-w,a+rx"
        for top, wanted in (("root:root 755", []), ("root:root 2755", []), ("root:root 700", [chmod]),
                            ("root:root 750", [chmod]), ("root:root 2770", [chmod]), ("root:root 711", [chmod]),
                            ("someone:root 755", ["chown root:root"]), ("root:users 755", ["chown root:root"]),
                            ("root:root 775", [chmod]), ("root:root 757", [chmod]),
                            ("someone:users 1777", ["chown root:root", chmod])):
            with self.subTest(top=top):
                mp = self.t / "archive"
                owner, mode = top.split()
                # Every change is printed, not made; beast/ and spool/ are as they should be.
                r = self.run_fn(
                    f"MP={mp} USER_NAME=w GROUP_NAME=g; mkdir -p {mp}/beast {mp}/spool\n"
                    "mountpoint() { :; }; run() { echo \"RAN $*\"; }\n"
                    f"stat() {{ local o=w:g m=2770; if [[ $3 == {mp} ]]; then o={owner} m={mode}; fi\n"
                    "  case $2 in %U:%G) echo $o ;; %a) echo $m ;; *) echo $o $m ;; esac; }\n"
                    "install_drive_dirs")
                self.assertEqual(r.returncode, 0, self.out)
                self.assertEqual([line for line in r.stdout.splitlines() if line.startswith("RAN ")],
                                 [f"RAN {w} {mp}" for w in wanted])

    def test_the_top_directorys_mode_after_the_repair(self):
        mp = self.t / "archive"
        mp.mkdir()
        for before, after in ((0o700, 0o755), (0o750, 0o755), (0o2770, 0o2755), (0o777, 0o755), (0o755, 0o755)):
            with self.subTest(before=oct(before)):
                mp.chmod(before)
                # The chmod is made, the chown is not; the directory's mode is the real one.
                r = self.run_fn(
                    f"MP={mp} USER_NAME=w GROUP_NAME=g; mkdir -p {mp}/beast {mp}/spool\n"
                    "mountpoint() { :; }; run() { [[ $1 == chown ]] || \"$@\"; }\n"
                    f"stat() {{ local o=w:g m=2770; if [[ $3 == {mp} ]]; then o=root:root m=$(command -p stat -c %a {mp}); fi\n"
                    "  case $2 in %U:%G) echo $o ;; %a) echo $m ;; *) echo $o $m ;; esac; }\n"
                    "install_drive_dirs")
                self.assertEqual(r.returncode, 0, self.out)
                self.assertEqual(mp.stat().st_mode & 0o7777, after)

    def test_verify_fails_on_a_wrong_top_directory_unless_the_preflight_was_not_ready(self):
        for top, good in (("root:root 755", True), ("root:root 2755", True), ("root:root 700", False),
                          ("root:root 2770", False), ("root:root 750", False), ("root:root 775", False),
                          ("root:root 757", False), ("someone:root 755", False), ("root:users 755", False), ("", False)):
            for rc in (0, 2):
                with self.subTest(top=top, rc=rc):
                    r = self.run_fn(f"stat() {{ [[ -n '{top}' ]] && echo '{top}'; }}\ncheck_top_dir {rc}")
                    self.assertEqual(r.returncode, 0 if good or rc == 2 else 1, self.out)
                    self.assertEqual("PASS" in self.out, good, self.out)
                    self.assertEqual("WARNING" in self.out, not good and rc == 2, self.out)

    # --- USB ------------------------------------------------------------------------------

    def test_usb_at_480_passes_as_before(self):
        self.usb(480)
        r = self.check("sda1")
        self.assertEqual(r.returncode, 0, self.out)
        self.assertIn("the drive is on a 480 Mb/s (USB 2) link", r.stdout)
        self.assertIn("lsusb stub", r.stdout)
        self.assertNotIn("NVMe", self.out)

    def test_usb_at_5000_fails_as_before(self):
        self.usb(5000)
        self.assert_dies("sda1", "the drive's USB link is 5000 Mb/s, not 480: move it to a black USB 2 port (PLAN §9m)")

    def test_usb_wins_over_an_nvme_name(self):
        # A USB-to-NVMe bridge normally shows as sdX, the case above. Even under an nvme name, a
        # USB ancestor means the USB rule.
        self.usb(10000, "nvme0n1", "nvme0n1p3")
        self.assert_dies("nvme0n1p3", "the drive's USB link is 10000 Mb/s, not 480")

    def test_a_usb_archive_on_a_rig_with_an_nvme_is_still_judged_as_usb(self):
        self.nvme()
        self.usb(5000)
        self.assert_dies("sda1", "not 480")

    # --- NVMe -----------------------------------------------------------------------------

    def test_a_pcie_nvme_partition_passes(self):
        self.nvme()
        r = self.check("nvme0n1p3")
        self.assertEqual(r.returncode, 0, self.out)
        self.assertIn("the archive is partition 3 of the NVMe disk /dev/nvme0n1, on PCIe", r.stdout)
        self.assertNotIn("480", self.out)

    def test_a_whole_nvme_disk_fails(self):
        self.nvme()
        self.assert_dies("nvme0n1", "not a partition of an NVMe disk")

    def test_an_nvme_over_a_network_fails(self):
        self.nvme("tcp")
        self.assert_dies("nvme0n1p3", "reads transport 'tcp', not pcie")

    def test_an_unreadable_transport_fails(self):
        self.nvme(None)
        self.assert_dies("nvme0n1p3", "reads transport 'unreadable', not pcie")

    def test_an_nvme_name_missing_from_sysfs_fails(self):
        self.assert_dies("nvme0n1p3", "not a partition of an NVMe disk")

    # --- anything else --------------------------------------------------------------------

    def test_sd_sata_loop_and_device_mapper_fail(self):
        self.nvme()
        for path, part in (
            ("devices/platform/axi/1000fff000.mmc/mmc_host/mmc0/mmc0:0001/block/mmcblk0/mmcblk0p3", 3),
            ("devices/pci0000:00/0000:00:17.0/ata1/host0/target0:0:0/0:0:0:0/block/sdb/sdb1", 1),
            ("devices/virtual/block/loop0", None),
            ("devices/virtual/block/dm-0", None),
        ):
            with self.subTest(path=path):
                self.block(path, part)
                self.assert_dies(path.rsplit("/", 1)[1], "is not on USB", "is not an NVMe partition")

    # --- the guidance and the unit --------------------------------------------------------

    def test_format_help_warns_about_the_system_s_partitions_only_where_there_is_an_nvme(self):
        r = self.run_fn("format_help reason")
        self.assertEqual(r.returncode, 1)
        self.assertIn("sudo mkfs.ext4 -L adsb-archive -m 0 /dev/sdX1", r.stderr)
        self.assertNotIn("NVMe", r.stderr)
        self.nvme()
        r = self.run_fn("format_help reason")
        self.assertEqual(r.returncode, 1)
        self.assertIn("This rig has an NVMe drive", r.stderr)
        self.assertIn("lsblk -o NAME,SIZE,LABEL,MOUNTPOINTS", r.stderr)
        self.assertLess(r.stderr.index("This rig has an NVMe drive"), r.stderr.index("sudo mkfs.ext4"),
                        "the NVMe warning must come before the format commands")
        self.assertIn("no ext4 filesystem labeled adsb-archive", r.stderr)

    def test_the_mount_unit_is_the_one_rigs_already_have(self):
        r = self.run_fn("render_units")
        self.assertEqual(r.returncode, 0, self.out)
        self.assertEqual(hashlib.sha256((self.t / "mount").read_bytes()).hexdigest(), UNIT_SHA256,
                         "the rendered mount unit changed; every mounted rig would ask for a reboot")

    # --- the weekly trim ------------------------------------------------------------------

    def test_nvme_installs_the_trim_and_verify_sees_it_loaded(self):
        self.nvme()
        r, changed = self.trim("install_trim; check_trim", "/dev/nvme0n1p3")
        self.assertEqual(r.returncode, 0, self.out)
        self.assertEqual(changed, ["daemon-reload"])
        self.assertIn("its service also trims /var/lib/adsb-receiver/archive", r.stdout)
        lines = [ln for ln in self.dropin.read_text().splitlines() if ln.startswith("ExecStart")]
        self.assertEqual(len(lines), 1, "an empty ExecStart= would drop the distro's own command")
        self.assertFalse((self.t / "reboot").exists())
        # Again: nothing changes, nothing reloads.
        r, changed = self.trim("install_trim", "/dev/nvme0n1p3")
        self.assertEqual((r.returncode, changed), (0, []), self.out)

    def test_a_drop_in_never_loaded_fails_verify_and_the_next_run_loads_it(self):
        self.nvme()
        self.trim("install_trim", "/dev/nvme0n1p3")
        (self.t / "loaded").unlink()
        r, _ = self.trim("check_trim", "/dev/nvme0n1p3")
        self.assertEqual(r.returncode, 1, self.out)
        self.assertIn("has loaded does not trim", r.stderr)
        r, changed = self.trim("install_trim; check_trim", "/dev/nvme0n1p3")
        self.assertEqual((r.returncode, changed), (0, ["daemon-reload"]), self.out)

    def test_verify_fails_on_nvme_without_the_drop_in(self):
        self.nvme()
        r, changed = self.trim("check_trim", "/dev/nvme0n1p3")
        self.assertEqual((r.returncode, changed), (1, []), self.out)
        self.assertIn("has loaded does not trim", r.stderr)
        self.assertNotIn("PASS", self.out)

    def test_verify_fails_when_the_distro_s_command_is_gone(self):
        self.nvme()
        self.trim("install_trim", "/dev/nvme0n1p3")
        (self.t / "no-distro").touch()
        r, _ = self.trim("check_trim", "/dev/nvme0n1p3")
        self.assertEqual(r.returncode, 1, self.out)
        self.assertIn("not the distro's own", r.stderr)

    def test_the_timer_off_fails_verify_and_install_turns_it_on(self):
        self.nvme()
        self.trim("install_trim", "/dev/nvme0n1p3")
        for name in ("enabled", "active"):
            with self.subTest(name=name):
                self.timer(True)
                (self.t / name).unlink()
                r, _ = self.trim("check_trim", "/dev/nvme0n1p3")
                self.assertEqual(r.returncode, 1, self.out)
                self.assertIn(f"fstrim.timer is not {name}", r.stderr)
        self.timer(False)
        r, changed = self.trim("install_trim; check_trim", "/dev/nvme0n1p3")
        self.assertEqual((r.returncode, changed), (0, ["enable fstrim.timer", "start fstrim.timer"]), self.out)

    def test_usb_installs_nothing_and_says_nothing(self):
        self.nvme()
        self.usb(480)
        self.timer(False)
        r, changed = self.trim("install_trim; check_trim", "/dev/sda1")
        self.assertEqual((r.returncode, self.out, changed), (0, "", []))
        self.assertFalse(self.dropin.parent.exists())
        self.assertFalse((self.t / "reboot").exists())

    def test_a_usb_bridge_under_an_nvme_name_gets_no_trim(self):
        self.usb(480, "nvme0n1", "nvme0n1p3")
        r, changed = self.trim("install_trim; check_trim", "/dev/nvme0n1p3")
        self.assertEqual((r.returncode, self.out, changed), (0, "", []))

    def test_a_move_to_usb_removes_the_trim(self):
        self.nvme()
        self.usb(480)
        self.trim("install_trim", "/dev/nvme0n1p3")
        self.assertTrue(self.dropin.exists())
        r, _ = self.trim("check_trim", "/dev/sda1")
        self.assertEqual(r.returncode, 1, self.out)
        r, changed = self.trim("install_trim; check_trim", "/dev/sda1")
        self.assertEqual((r.returncode, changed), (0, ["daemon-reload"]), self.out)
        self.assertFalse(self.dropin.parent.exists())
        self.assertFalse((self.t / "loaded").exists())

    def test_the_trim_command_leaves_an_unmounted_archive_alone(self):
        self.nvme()
        self.trim("install_trim", "/dev/nvme0n1p3")
        cmd = re.search(r"^ExecStart=-/bin/sh -c '(.*)'$", self.dropin.read_text(), re.M).group(1)
        self.assertEqual((cmd.count("/usr/bin/mountpoint"), cmd.count("/sbin/fstrim")), (1, 1))
        for name in ("mountpoint", "fstrim"):
            stub = self.t / name
            stub.write_text(f'#!/bin/sh\necho "{name} $*" >>{self.t}/ran\nexit ${{{name}_rc:-0}}\n')
            stub.chmod(0o755)
        cmd = cmd.replace("/usr/bin/mountpoint", f"{self.t}/mountpoint").replace("/sbin/fstrim", f"{self.t}/fstrim")
        probe = "mountpoint -q /var/lib/adsb-receiver/archive"
        for rc, want in (("32", [probe]),
                         ("0", [probe, "fstrim --verbose --quiet-unsupported /var/lib/adsb-receiver/archive"])):
            with self.subTest(mountpoint_rc=rc):
                (self.t / "ran").unlink(missing_ok=True)
                r = subprocess.run(["/bin/sh", "-c", cmd], env=dict(os.environ, mountpoint_rc=rc))
                self.assertEqual(r.returncode, 0)
                self.assertEqual((self.t / "ran").read_text().splitlines(), want)


if __name__ == "__main__":
    unittest.main()
