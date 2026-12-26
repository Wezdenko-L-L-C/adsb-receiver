# SPDX-License-Identifier: Apache-2.0
#
# Step 75 gives the health sender --uat exactly when step 12 would take dongles.uat from
# station.yml's text: both judge it with setup/lib.sh's helpers, and each serial here goes through
# step 75's own code and through choose_uat. A rig without 978 gets the command line it had before 978.
#
# Neither step is run: they need root. uat_wanted and render_service are taken from step 75 as
# written, and run under setup/lib.sh with set -euo pipefail, with no stick on USB; choose_uat,
# which steps 12 and 42 call, is lib.sh's own. Needs bash and python3-yaml.

import pathlib
import shlex
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
STEP75 = (ROOT / "setup/steps/75-stationary-health.sh").read_text()
CHOOSERS = [(ROOT / "setup/steps" / n).read_text() for n in ("12-uat-decoder.sh", "42-uat-writer.sh")]

# (dongles.uat, dongles.adsb, 978 or not)
CASES = (
    ('"978"', '"1090"', True), ("00000978", '"1090"', True), ('"978"', "null", True),
    ('"978"', "[1]", True), ("UAT-1_b", '"1090"', True),
    ("null", '"1090"', False), ("~", '"1090"', False), ('""', '"1090"', False),
    ("[978]", '"1090"', False), ("{a: 978}", '"1090"', False),
    ('"97 8"', '"1090"', False), ('"97.8"', '"1090"', False), ('"-978"', '"1090"', False),
    ('"' + "a" * 33 + '"', '"1090"', False),
    ('"1090"', '"1090"', False), ('"10901"', '"1090"', False), ('"91090"', '"1090"', False),
    ("$(id)", '"1090"', False),
)


def function(text, name):
    start = text.find(f"\n{name}() {{\n")
    end = text.find("\n}\n", start)
    if start < 0 or end < 0:
        raise AssertionError(f"{name} not found; update this test")
    return text[start + 1:end + 3]


def between(text, first, last):
    start = text.index(first)
    return text[start:text.index(last, start) + len(last)]


class Step75Uat(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.t = pathlib.Path(self.tmp.name)

    def bash(self, body):
        script = self.t / "run.sh"
        script.write_text(f"set -euo pipefail\nsource {shlex.quote(str(ROOT / 'setup/lib.sh'))}\n"
                          f"ADSB_ETC={shlex.quote(str(self.t))} ADSB_REPO=/nonexistent\n" + body)
        r = subprocess.run(["bash", str(script)], capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout

    def station(self, uat, adsb):
        (self.t / "station.yml").write_text(f"dongles:\n  adsb: {adsb}\n  uat: {uat}\n")

    def exec_start(self):
        out = self.bash(
            between(STEP75, "uat_wanted() {\n", "UAT_ARGS=(--uat); fi\n")
            + f"WORK={shlex.quote(str(self.t))} HEALTH=/h MIN_FREE_GB=20 COARSE=false HEALTH_USER=u\n"
            "OPERATOR_GROUP=o JOURNAL_GROUP=j SECRETS=/s\n"
            + function(STEP75, "sandbox_props") + function(STEP75, "render_service")
            + 'render_service\ncat "$WORK/service"\n')
        return [x for x in out.splitlines() if x.startswith("ExecStart=")]

    def step12_takes_it(self):
        out = self.bash(
            "UAT_SERIAL= UAT_WHY= UAT_DEV= READSB_NODE=\n"
            "scan_sticks() { STICK_SERIALS=() STICK_DEVS=(); }\n"
            "find_uat_stick() { :; }\nleave_readsbs_stick() { :; }\n"
            'choose_uat >/dev/null 2>&1\nprintf "%s\\n" "${UAT_SERIAL:+yes}"\n')
        return out == "yes\n"

    def test_the_two_steps_agree_on_every_serial(self):
        for uat, adsb, want in CASES:
            with self.subTest(uat=uat, adsb=adsb):
                self.station(uat, adsb)
                self.assertEqual(self.step12_takes_it(), want)
                self.assertEqual(self.exec_start(), [
                    "ExecStart=/h --min-free-gb 20 --coarse-is-normal false" + (" --uat" if want else "")])

    def test_steps_12_and_42_decide_with_libs_choose_uat(self):
        for text in CHOOSERS:
            self.assertIn("\nchoose_uat\n", text)
            self.assertNotIn("\nchoose_uat() {", text)

    def test_no_dongles_at_all_is_no_978(self):
        (self.t / "station.yml").write_text("station:\n  role: stationary\n")
        self.assertEqual(self.exec_start(), ["ExecStart=/h --min-free-gb 20 --coarse-is-normal false"])

    def test_the_verifys_dry_run_gets_the_same_arguments(self):
        verify = function(STEP75, "verify")
        self.assertIn('--coarse-is-normal "$COARSE" "${UAT_ARGS[@]}" ||', verify)


if __name__ == "__main__":
    unittest.main()
