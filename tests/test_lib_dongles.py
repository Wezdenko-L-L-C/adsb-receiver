# SPDX-License-Identifier: Apache-2.0
#
# setup/lib.sh's read_dongles and uat_serial_usable: dongles.uat is read as dongles.adsb is, as the
# text written, and a value is usable only if it fits the fixed pattern that lets it into a udev
# rule. What a step does with an unusable value is that step's, and is not tested here.
#
# lib.sh is sourced as it is, with set -euo pipefail as the steps have it, and ADSB_ETC pointed at a
# scratch station.yml. Needs bash and python3-yaml.

import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent


class Dongles(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.t = pathlib.Path(self.tmp.name)

    def lib(self, *args):
        return subprocess.run(
            ["bash", "-c", f"set -euo pipefail\nsource {ROOT / 'setup/lib.sh'}\n"
             f'ADSB_ETC={self.t} ADSB_REPO={self.t / "none"}\n"$@"', "bash", *args],
            capture_output=True, text=True, timeout=30)

    def read(self, key, *dongles):
        (self.t / "station.yml").write_text(
            "dongles:\n  vhf: null\n" + "".join(f"  {d}\n" for d in dongles))
        return self.lib("read_dongles", key)

    def test_each_key_yields_its_own_value(self):
        both = ('adsb: "1090"', 'uat: "978"')
        for key, want in (("adsb", "1090\n"), ("uat", "978\n")):
            with self.subTest(key):
                r = self.read(key, *both)
                self.assertEqual((r.returncode, r.stdout), (0, want), r.stderr)

    def test_an_unquoted_uat_serial_is_read_as_written(self):
        for v in ("978", "00000978", "00001000"):
            with self.subTest(v):
                self.assertEqual(self.read("uat", f"uat: {v}").stdout, v + "\n")

    def test_null_or_absent_uat_exits_3(self):
        for d in ("uat: null", "uat: ~", "uat:", 'uat: ""', "other: null"):
            with self.subTest(d):
                r = self.read("uat", 'adsb: "1090"', d)
                self.assertEqual((r.returncode, r.stdout), (3, ""), r.stderr)

    def test_a_list_or_mapping_exits_4(self):
        for v in ("[978]", "{a: 978}"):
            with self.subTest(v):
                r = self.read("uat", f"uat: {v}")
                self.assertEqual((r.returncode, r.stdout), (4, ""), r.stderr)

    def test_a_reading_that_does_not_exist_fails(self):
        r = self.read("uta", 'uat: "978"')
        self.assertEqual(r.returncode, 1)
        self.assertIn("no such reading: uta", r.stderr)

    def test_usable(self):
        for v in ("978", "00000978", "UAT-1_b", "a" * 32):
            with self.subTest(v):
                self.assertEqual(self.lib("uat_serial_usable", v).returncode, 0)

    def test_unusable(self):
        for v in ("", "a" * 33, "97.8", "97 8", " 978", "978\n", '978"', "978*", "$HOME", "-978",
                  "_978", "978,", "\u0669\u0667\u0668", "\u00e9"):
            with self.subTest(v):
                self.assertEqual(self.lib("uat_serial_usable", v).returncode, 1)


if __name__ == "__main__":
    unittest.main()
