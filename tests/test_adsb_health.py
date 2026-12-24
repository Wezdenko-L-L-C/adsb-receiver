# SPDX-License-Identifier: Apache-2.0
#
# bin/adsb-health's state machine (step()), its journal and URL readers, and one whole run with the
# inputs and the network stubbed, checking that no URL reaches a log line or the state. Nothing
# here touches systemd, the journal or the network.

import datetime
import io
import json
import os
import re
import tempfile
import time
import unittest
import urllib.error
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

from _load import ROOT, load

H = load("bin/adsb-health", "adsb_health")
GIB = 1 << 30
T0 = datetime.datetime(2026, 11, 25, 5, 0, tzinfo=datetime.timezone.utc).timestamp()  # 05:00 "local"
SHA = "a" * 40
SHA2 = "b" * 40
# Fake URLs, assembled at run time on purpose: the commit guard refuses any whole webhook or
# hc-ping URL in the tree (it cannot tell a fake from a real one), and the sender accepts only
# that exact shape. The owner's ruling, 2026-11-25 12:11 (docs/RULINGS.md). Never paste a real URL.
DISCORD = "https://discord.com/api/webhooks/" + "123456789012" + "/" + "T" * 60
PING = "https://hc-ping.com/" + "-".join(["12345678", "1234", "1234", "1234", "123456789abc"])


def cfg(**kw):
    c = {"min_free_gb": 100.0, "coarse_is_normal": False, "localtime": time.gmtime}
    c.update(kw)
    return c


def iso(t):
    return datetime.datetime.fromtimestamp(t, datetime.timezone.utc).isoformat()


def obs(now, **kw):
    o = {
        "host": "rig", "writer": {"state": "recording", "updated_at": iso(now), "clock": {"state": "SYNCED"}},
        "writer_active": "active", "window_busy": False,
        "status": {"result": "applied", "applied_rev": SHA, "gate": "passed"},
        "disk": {"mounted": True, "free": 500 * GIB}, "boot_id": "boot-1", "boot_time": now - 1000,
        "prev_clean": None, "events": [],
    }
    o.update(kw)
    return o


class Rig:
    """A state and a clock; tick() runs one 5-minute step and applies its commits when ok."""

    def __init__(self, c=None, **kw):
        self.c = c or cfg()
        self.now = T0
        self.state = H.new_state()
        self.lines = self.tick(fresh=True, **kw)

    def tick(self, ok=True, fresh=False, dt=300, **kw):
        if not fresh:
            self.now += dt
        o = obs(self.now, **kw)
        lines, commits, self.raw, self.open = H.step(self.state, o, self.now, self.c, fresh)
        if ok:
            for f in commits:
                f()
        return lines


def us(t):
    """A journal __REALTIME_TIMESTAMP (µs) for time t."""
    return int(t * 1_000_000)


def has(lines, text):
    return any(text in l for l in lines)


def down(now):
    return {"writer": {"state": "waiting", "updated_at": iso(now)}}


class StateMachine(unittest.TestCase):
    def test_first_run_posts_one_line_and_no_storm(self):
        r = Rig(writer=None)
        self.assertEqual(len(r.lines), 1)
        self.assertIn("Health sender started, running aaaaaaaaaaaa; 1 open: writer not recording", r.lines[0])
        self.assertTrue(r.state["levels"]["writer_down"]["announced"])
        self.assertEqual(r.tick(writer=None), [])

    def test_enter_after_two_runs_and_clear_after_two_ok(self):
        r = Rig()
        self.assertEqual(r.tick(**down(r.now + 300)), [])
        lines = r.tick(**down(r.now + 300))
        self.assertTrue(has(lines, "ALERT: writer not recording"))
        self.assertEqual(r.tick(**down(r.now + 300)), [])
        self.assertEqual(r.tick(), [])
        lines = r.tick()
        self.assertTrue(has(lines, "Back to normal: writer not recording, lasted 0 h 20 min"))
        self.assertEqual(r.tick(), [])

    def test_window_suppresses_writer_judgment(self):
        r = Rig()
        for _ in range(4):
            self.assertEqual(r.tick(window_busy=True, **down(r.now + 300)), [])
        self.assertIsNone(r.raw["writer_down"])

    def test_stale_writer_json_is_down(self):
        r = Rig()
        stale = {"writer": {"state": "recording", "updated_at": iso(T0 - 3600)}}
        r.tick(**stale)
        self.assertTrue(has(r.tick(**stale), "ALERT: writer not recording"))

    def test_disk_hysteresis(self):
        r = Rig()
        low = {"disk": {"mounted": True, "free": 49 * GIB}}       # threshold 50 GiB (half of 100)
        r.tick(**low)
        self.assertTrue(has(r.tick(**low), "ALERT: archive disk low (49.0 GiB free)"))
        mid = {"disk": {"mounted": True, "free": 52 * GIB}}       # above 50, below 55: still open
        for _ in range(3):
            self.assertEqual(r.tick(**mid), [])
        self.assertTrue(r.state["levels"]["disk_low"]["open"])
        hi = {"disk": {"mounted": True, "free": 56 * GIB}}
        r.tick(**hi)
        self.assertTrue(has(r.tick(**hi), "Back to normal: archive disk low"))

    def test_unmounted_archive_alerts_and_holds_disk(self):
        r = Rig()
        um = {"disk": {"mounted": False, "free": None}}
        r.tick(**um)
        lines = r.tick(**um)
        self.assertTrue(has(lines, "ALERT: archive not mounted"))
        self.assertIsNone(r.raw["disk_low"])

    def test_flapping_goes_quiet_until_daily(self):
        r = Rig()
        alerts = 0
        for i in range(3):
            r.tick(**down(r.now + 300))
            lines = r.tick(**down(r.now + 300))
            alerts += has(lines, "ALERT: writer not recording")
            if i < 2:
                r.tick()
                self.assertTrue(has(r.tick(), "Back to normal"))
        self.assertEqual(alerts, 2)
        self.assertTrue(has(lines, "FLAPPING: writer not recording"))
        r.tick()
        self.assertEqual(r.tick(), [])  # closed while flapping: no back-to-normal
        self.assertFalse(H.ping_fails(r.state, r.now))

    def test_held_nights_counter(self):
        r = Rig()
        n1 = T0 - 1800  # 04:30
        # A boot firing the evening before, the 04:30 run, then two starts by hand: one night.
        r.tick(events=[(us(n1 - 5.5 * 3600), "opener", "gate-held"), (us(n1), "opener", "gate-held")])
        r.tick(events=[(us(n1 + 600), "opener", "gate-held"), (us(n1 + 1200), "opener", "backoff")])
        self.assertEqual(r.state["held"], 1)
        r.tick(events=[(us(n1 + 86400), "opener", "opened-unchanged"), (us(n1 + 86400 + 60), "opener", "backoff")])
        self.assertEqual(r.state["held"], 2)
        r.tick(events=[(us(n1 + 2 * 86400), "opener", "rewind-refused")])
        lines = r.tick()
        self.assertTrue(has(lines, "ALERT: update held 3 nights in a row"))
        self.assertTrue(has(lines, "ALERT: update refused as a rewind"))
        r.tick(events=[(us(n1 + 3 * 86400), "opener", "not-pending")])
        self.assertEqual(r.state["held"], 0)
        self.assertTrue(has(r.tick(), "Back to normal: update held 3 nights"))

    def test_rewind_and_clock_flags_survive_decisions_that_say_nothing(self):
        r = Rig()
        r.tick(events=[(us(T0), "opener", "clock-not-ready"), (us(T0 + 1), "update", "rewind")])
        lines = r.tick()
        self.assertTrue(has(lines, "ALERT: update refused as a rewind"))
        self.assertTrue(has(lines, "ALERT: nightly update declined: clock not ready"))
        for w in sorted(H.SILENT):
            self.assertEqual(r.tick(events=[(us(r.now), "opener", w)]), [], w)
        self.assertTrue(r.state["journal"]["rewind"])
        self.assertTrue(r.state["journal"]["clock_not_ready"])
        r.tick(events=[(us(r.now), "opener", "not-pending")])
        lines = r.tick()
        self.assertTrue(has(lines, "Back to normal: update refused as a rewind"))
        self.assertTrue(has(lines, "Back to normal: nightly update declined"))

    def test_fetch_failed_changes_no_count_and_no_flag(self):
        # --check's exit 12: whether anything waits is unknown, so the night is neither held nor
        # settled, and the rewind and clock flags stand (ruled 2026-11-30 22:10).
        self.assertIn("fetch-failed", H.SILENT)
        self.assertIn("fetch-failed", H.KNOWN)
        self.assertNotIn("fetch-failed", H.HELD | H.RESET)
        r = Rig()
        n1 = T0 + 4 * 3600
        r.tick(events=[(us(n1), "opener", "gate-held")])
        r.tick(events=[(us(n1 + 86400), "opener", "backoff"), (us(n1 + 86401), "opener", "clock-not-ready"),
                       (us(n1 + 86402), "update", "rewind")])
        self.assertEqual(r.state["held"], 2)
        for k in range(2, 5):
            r.tick(events=[(us(n1 + k * 86400), "opener", "fetch-failed")])
        self.assertEqual(r.state["held"], 2)
        self.assertTrue(r.state["journal"]["rewind"])
        self.assertTrue(r.state["journal"]["clock_not_ready"])
        r.tick(events=[(us(n1 + 5 * 86400), "opener", "gate-held")])
        self.assertEqual(r.state["held"], 3)

    def test_fetch_failed_three_nights_alerts_and_a_fetching_night_clears(self):
        # Ruled 2026-11-30 22:25: counted once a night like held nights, an alert at 3, /fail while
        # it is open, and cleared by any night that fetches.
        r = Rig()
        n1 = T0 + 4 * 3600
        r.tick(events=[(us(n1), "opener", "fetch-failed"), (us(n1 + 600), "opener", "fetch-failed")])
        self.assertEqual(r.state["fetch_failed"], 1)
        r.tick(events=[(us(n1 + 86400), "opener", "fetch-failed")])
        self.assertEqual(r.state["fetch_failed"], 2)
        self.assertFalse(H.ping_fails(r.state, r.now))
        r.tick(events=[(us(n1 + 2 * 86400), "opener", "fetch-failed")])
        lines = r.tick()
        self.assertTrue(has(lines, "ALERT: update fetch failed 3 nights in a row"))
        self.assertFalse(has(lines, "update held"))
        self.assertTrue(H.ping_fails(r.state, r.now))
        r.tick(events=[(us(n1 + 3 * 86400), "opener", "opened-applied")])
        self.assertEqual(r.state["fetch_failed"], 0)
        self.assertTrue(has(r.tick(), "Back to normal: update fetch failed 3 nights"))
        self.assertFalse(H.ping_fails(r.state, r.now))

    def test_a_night_that_fetched_is_never_a_fetch_failed_night_whatever_the_order(self):
        # Ruled 2026-11-30 22:25: "counted once per night like held nights, cleared by any night
        # that fetches". A night with a FETCHED word and a fetch-failed counts as fetched, in
        # either order, and with the fetch-failed on both sides of it.
        n1 = T0 + 4 * 3600
        for order in (("fetch-failed", "gate-held"), ("gate-held", "fetch-failed"),
                      ("fetch-failed", "gate-held", "fetch-failed")):
            with self.subTest(order=order):
                r = Rig()
                r.state["fetch_failed"], r.state["fetch_failed_night"] = 2, "2000-01-01"
                r.tick(events=[(us(n1 + 600 * k), "opener", w) for k, w in enumerate(order)])
                self.assertEqual(r.state["fetch_failed"], 0)
                # The next night's failure is the first of a new run, not a continuation.
                r.tick(events=[(us(n1 + 86400), "opener", "fetch-failed")])
                self.assertEqual(r.state["fetch_failed"], 1)

    def test_a_fetched_line_in_a_later_tick_still_clears_its_night(self):
        # The two lines of one night read by two runs: a fetch-failed at 04:30, then a start by
        # hand that fetched. The night is a fetched one, and a later fetch-failed of it is not
        # counted.
        r = Rig()
        n1 = T0 + 4 * 3600
        r.tick(events=[(us(n1), "opener", "fetch-failed")])
        self.assertEqual(r.state["fetch_failed"], 1)
        r.tick(events=[(us(n1 + 600), "opener", "not-pending")])
        self.assertEqual(r.state["fetch_failed"], 0)
        r.tick(events=[(us(n1 + 1200), "opener", "fetch-failed")])
        self.assertEqual(r.state["fetch_failed"], 0)

    def test_only_words_decided_after_the_fetch_end_the_fetch_failed_run(self):
        self.assertNotIn("fetch-failed", H.FETCHED)
        self.assertLessEqual(H.FETCHED, H.KNOWN)
        # run-would-fail can be decided before --check's fetch; error and the words before --check
        # say nothing of a fetch.
        for w in ("run-would-fail", "error", "interrupted", "window-active", "update-running", "lock-held"):
            self.assertNotIn(w, H.FETCHED, w)
        n1 = T0 + 4 * 3600
        for w in sorted(H.KNOWN - H.FETCHED - {"fetch-failed"}):
            r = Rig()
            r.tick(events=[(us(n1), "opener", "fetch-failed"), (us(n1 + 86400), "opener", "fetch-failed")])
            r.tick(events=[(us(n1 + 86400 + 60), "opener", w)])
            self.assertEqual(r.state["fetch_failed"], 2, w)
        for w in sorted(H.FETCHED):
            r = Rig()
            r.tick(events=[(us(n1), "opener", "fetch-failed"), (us(n1 + 86400), "opener", "fetch-failed")])
            r.tick(events=[(us(n1 + 86400 + 60), "opener", w)])
            self.assertEqual(r.state["fetch_failed"], 0, w)

    def test_fetch_failed_is_read_from_the_opener_line(self):
        msg = "<4>ADSB-HOME-UPDATE fetch-failed: not pending: the fetch failed (no network?), so x"
        self.assertEqual(H.classify({"_SYSTEMD_UNIT": H.OPENER_UNIT, "MESSAGE": msg}),
                         ("opener", "fetch-failed"))

    def test_incomplete_first_build_is_a_failure(self):
        r = Rig()
        inc = {"status": {"result": "incomplete", "candidate_rev": SHA2, "finished_at": iso(T0)}}
        r.tick(**inc)
        self.assertTrue(has(r.tick(**inc), "ALERT: update rolled back or failed (incomplete bbbbbbbbbbbb at <t:"))

    def test_clock_not_ready_is_a_level_cleared_by_a_later_decision(self):
        r = Rig()
        r.tick(events=[(1, "opener", "clock-not-ready")])
        self.assertTrue(has(r.tick(), "ALERT: nightly update declined: clock not ready"))
        r.tick(events=[(2, "opener", "opened-applied")])
        self.assertTrue(has(r.tick(), "Back to normal: nightly update declined"))

    def test_update_skipped_rewind_line_sets_rewind(self):
        r = Rig()
        r.tick(events=[(1, "update", "rewind")])
        self.assertTrue(has(r.tick(), "ALERT: update refused as a rewind"))

    def clock(self, now, word):
        return {"writer": {"state": "recording", "updated_at": iso(now), "clock": {"state": word}}}

    def test_holdover_two_hours_and_missing_reading_holds(self):
        r = Rig()
        r.tick(**self.clock(r.now + 300, "HOLDOVER"))
        start = r.now
        while r.now + 300 < start + 2 * 3600:
            self.assertFalse(has(r.tick(**self.clock(r.now + 300, "HOLDOVER")), "ALERT"))
        r.tick(**self.clock(r.now + 300, "unavailable"))   # missing: neither resets nor judges
        self.assertIsNone(r.raw["clock_holdover"])
        self.assertEqual(r.state["clock"]["since"], start)
        r.tick(**self.clock(r.now + 300, "HOLDOVER"))
        self.assertTrue(r.raw["clock_holdover"])
        self.assertTrue(has(r.tick(**self.clock(r.now + 300, "HOLDOVER")), "ALERT: clock HOLDOVER over 2 h"))
        r.tick(**self.clock(r.now + 300, "SYNCED"))
        self.assertTrue(has(r.tick(**self.clock(r.now + 300, "SYNCED")), "Back to normal: clock HOLDOVER"))

    def test_holdover_after_a_long_gap_starts_over(self):
        r = Rig()
        r.tick(**self.clock(r.now + 300, "HOLDOVER"))
        first = r.now
        r.now += 3 * 3600  # the writer stopped for 3 h: no fresh reading
        r.tick(**self.clock(r.now + 300, "HOLDOVER"))
        self.assertGreater(r.state["clock"]["since"], first)
        self.assertFalse(r.raw["clock_holdover"])
        self.assertFalse(has(r.tick(**self.clock(r.now + 300, "HOLDOVER")), "ALERT"))

    def test_coarse_alerts_after_two_hours_unless_normal(self):
        for normal in (False, True):
            r = Rig(cfg(coarse_is_normal=normal))
            seen = []
            for _ in range(28):  # 2 h 20 min
                seen += r.tick(**self.clock(r.now + 300, "COARSE"))
            self.assertEqual(has(seen, "ALERT: clock COARSE over 2 h"), not normal)
            self.assertFalse(r.raw["clock_coarse"] and normal)

    def test_coarse_exemption_shown_daily(self):
        r = Rig(cfg(coarse_is_normal=True))
        r.now = T0 + 2 * 3600 - 300
        lines = r.tick(**self.clock(T0 + 2 * 3600, "COARSE"))
        self.assertTrue(has(lines, "Daily status, running aaaaaaaaaaaa: all clear; clock COARSE (expected on this rig)"))

    def test_reboot_clean_and_unclean_once_per_boot(self):
        for clean, text in ((True, "clean shutdown"), (False, "unclean: power loss or watchdog"),
                            (None, "is not known")):
            r = Rig()
            lines = r.tick(ok=False, boot_id="boot-2", prev_clean=clean)
            self.assertTrue(has(lines, "Rebooted at <t:"))
            self.assertTrue(has(lines, text))
            self.assertTrue(has(r.tick(boot_id="boot-2", prev_clean=clean), text))  # retried after the failure
            self.assertEqual(r.tick(boot_id="boot-2"), [])

    def test_daily_post_at_seven_and_skipped_once_the_date_rolls(self):
        r = Rig()
        r.now = T0 + 2 * 3600 - 600            # 06:50
        self.assertEqual(r.tick(), [])        # 06:55
        self.assertEqual(r.tick(dt=240), [])  # 06:59
        lines = r.tick(ok=False, dt=60)       # 07:00, Discord refuses
        self.assertTrue(has(lines, "Daily status, running aaaaaaaaaaaa: all clear"))
        self.assertTrue(has(r.tick(), "Daily status"))  # 07:05 sent
        self.assertEqual(r.tick(), [])
        # The next day: refused all day from 07:00, then the date rolls: never sent late.
        r.now = T0 + 86400 + 2 * 3600 - 300
        self.assertTrue(has(r.tick(ok=False), "Daily status"))
        r.now = T0 + 2 * 86400 - 5 * 3600 + 60  # 00:01 the day after
        self.assertEqual(r.tick(), [])
        self.assertEqual(r.state["daily_date"], "2026-11-25")
        r.now = T0 + 2 * 86400 + 2 * 3600 - 300
        self.assertTrue(has(r.tick(), "Daily status"))
        self.assertEqual(r.state["daily_date"], "2026-11-27")

    def test_daily_lists_open_alerts(self):
        r = Rig(writer=None)
        r.now = T0 + 2 * 3600 - 300
        self.assertTrue(has(r.tick(writer=None), "1 open: writer not recording"))

    def test_network_failure_leaves_announced_unchanged(self):
        r = Rig()
        r.tick(**down(r.now + 300))
        self.assertTrue(has(r.tick(ok=False, **down(r.now + 300)), "ALERT"))
        self.assertFalse(r.state["levels"]["writer_down"]["announced"])
        self.assertTrue(has(r.tick(**down(r.now + 300)), "ALERT"))
        self.assertTrue(r.state["levels"]["writer_down"]["announced"])

    def test_rise_and_clear_while_offline(self):
        r = Rig()
        r.tick(ok=False, **down(r.now + 300))
        r.tick(ok=False, **down(r.now + 300))
        r.tick(ok=False)
        r.tick(ok=False)
        lines = r.tick()
        self.assertTrue(has(lines, "Was alerting: writer not recording from <t:"))
        self.assertFalse(has(lines, "ALERT"))
        self.assertEqual(r.tick(), [])

    def test_rollback_then_applied(self):
        r = Rig()
        rb = {"status": {"result": "rolled_back", "applied_rev": SHA, "candidate_rev": SHA2,
                         "finished_at": iso(T0), "rollback": {"result": "failed"}}}
        r.tick(**rb)
        lines = r.tick(**rb)
        self.assertTrue(has(lines, "ALERT: update rolled back or failed (rolled_back bbbbbbbbbbbb at <t:"))
        self.assertTrue(has(lines, "THE ROLLBACK ITSELF FAILED"))
        ok = {"status": {"result": "running", "applied_rev": SHA}}
        self.assertEqual(r.tick(**ok), [])  # running: no change
        new = {"status": {"result": "applied", "applied_rev": SHA2}}
        lines = r.tick(**new)
        self.assertTrue(has(lines, "Update applied: now running bbbbbbbbbbbb"))
        self.assertTrue(has(r.tick(**new), "Back to normal: update rolled back"))

    def test_ping_fails_while_open_and_after_an_hour_of_discord_refusals(self):
        r = Rig()
        self.assertFalse(H.ping_fails(r.state, r.now))
        r.state["discord_fail_since"] = r.now - 3599
        self.assertFalse(H.ping_fails(r.state, r.now))
        r.state["discord_fail_since"] = r.now - 3600
        self.assertTrue(H.ping_fails(r.state, r.now))


class Readers(unittest.TestCase):
    def test_classify_trusts_only_the_unit_field_and_known_words(self):
        c = H.classify
        self.assertEqual(c({"_SYSTEMD_UNIT": H.OPENER_UNIT, "MESSAGE": "ADSB-HOME-UPDATE backoff: x"}), ("opener", "backoff"))
        self.assertIsNone(c({"_SYSTEMD_UNIT": "evil.service", "MESSAGE": "ADSB-HOME-UPDATE gate-held: x"}))
        self.assertIsNone(c({"_SYSTEMD_UNIT": H.OPENER_UNIT, "MESSAGE": "ADSB-HOME-UPDATE pwned: x"}))
        self.assertIsNone(c({"_SYSTEMD_UNIT": H.OPENER_UNIT, "MESSAGE": [65, 66]}))
        self.assertEqual(c({"_SYSTEMD_UNIT": H.UPDATE_UNIT, "MESSAGE": "ADSB-UPDATE-SKIPPED rewind: x"}), ("update", "rewind"))

    def test_boot_ended_clean(self):
        tail = [{"MESSAGE_ID": "x"}]
        self.assertTrue(H.boot_ended_clean([{"_PID": "1", "MESSAGE_ID": H.UNIT_STARTED, "UNIT": "shutdown.target"}] + tail))
        self.assertTrue(H.boot_ended_clean(tail + [{"MESSAGE_ID": H.JOURNAL_STOP, "_TRANSPORT": "driver"}]))
        self.assertFalse(H.boot_ended_clean(tail + [{"MESSAGE_ID": H.JOURNAL_STOP, "_TRANSPORT": "journal"}]))
        self.assertFalse(H.boot_ended_clean([{"_PID": "42", "MESSAGE_ID": H.UNIT_STARTED, "UNIT": "shutdown.target"}] + tail))
        self.assertIsNone(H.prev_boot_clean("not-a-boot-id"))

    def test_url_shapes_are_pinned(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "s")
            with open(p, "w") as f:
                f.write(f"DISCORD_WEBHOOK_URL={DISCORD}\nHEALTHCHECKS_PING_URL=https://evil.example/{PING[20:]}\n")
            dc, pg, notes = H.read_urls(p)
            self.assertEqual(dc, DISCORD)
            self.assertIsNone(pg)
            self.assertEqual(notes, {"DISCORD_WEBHOOK_URL": "configured", "HEALTHCHECKS_PING_URL": "MALFORMED"})
            self.assertEqual(H.read_urls(os.path.join(d, "missing"))[2]["DISCORD_WEBHOOK_URL"], "UNCONFIGURED")

    def test_a_state_from_before_the_fetch_count_loads_with_its_counts_kept(self):
        # A rig upgraded across I62 has a schema-1 state.json without the fetch-failed keys: it is
        # not a first run, its held count and open alerts stand, and the new keys start at nothing.
        r = Rig()
        r.state["held"], r.state["held_night"] = 2, "2026-11-24"
        r.state["levels"]["writer_down"].update({"open": True, "announced": True, "since": T0})
        old = {k: v for k, v in r.state.items() if k not in H.ADDED_KEYS}
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "state.json")
            with open(p, "w") as f:
                json.dump(old, f)
            s, fresh = H.load_state(p)
        self.assertFalse(fresh)
        self.assertEqual(s["held"], 2)
        self.assertEqual(s["held_night"], "2026-11-24")
        self.assertTrue(s["levels"]["writer_down"]["open"])
        self.assertEqual(s["fetch_failed"], 0)
        self.assertIsNone(s["fetch_failed_night"])
        r.state = s  # step() runs on it as a continuing state, not a first run
        self.assertFalse(has(r.tick(), "Health sender started"))

    def test_content_is_capped(self):
        s = H.content("rig", ["x" * 3000])
        self.assertLess(len(s), 2000)


class FakeResp:
    def __init__(self, code):
        self.status = code

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False

    def read(self, n):
        return b""


class WholeRun(unittest.TestCase):
    """run() with gather, the journal and the network stubbed: no URL in any output or the state."""

    def setUp(self):
        self.d = tempfile.TemporaryDirectory()
        self.addCleanup(self.d.cleanup)
        self.secrets = os.path.join(self.d.name, "health.secrets")
        with open(self.secrets, "w") as f:
            f.write(f"DISCORD_WEBHOOK_URL={DISCORD}\nHEALTHCHECKS_PING_URL={PING}\n")
        self.state = os.path.join(self.d.name, "state.json")
        self.sent = []

    def go(self, behavior, *extra, journal="ok", events_ok=True, systemctl="ok",
           identity=("uid=990(adsb-health)", True), privileges=("NoNewPrivs 1, CapEff 0", True),
           euid=990, observed=None):
        observed = {"writer": None} if observed is None else observed
        sent = self.sent
        self.events_ok = []

        class Opener:
            def open(self, req, timeout):
                sent.append((req.full_url, req.data))
                return behavior(req)

        args = ["--state", self.state, *extra]
        out = io.StringIO()
        with mock.patch.object(H, "secrets_file", return_value=self.secrets), \
             mock.patch.object(H, "gather", side_effect=lambda now: obs(now, **observed)), \
             mock.patch.object(H.os, "geteuid", return_value=euid), \
             mock.patch.object(H, "journal_events", return_value=([], "c", 0, events_ok)), \
             mock.patch.object(H, "journal_verdict", side_effect=lambda ok: self.events_ok.append(ok) or journal), \
             mock.patch.object(H, "systemctl_verdict", return_value=systemctl), \
             mock.patch.object(H, "identity_verdict", return_value=identity), \
             mock.patch.object(H, "privileges_verdict", return_value=privileges), \
             mock.patch.object(H, "WRITER_JSON", os.path.join(self.d.name, "no-writer", "writer.json")), \
             mock.patch.object(H, "_opener", return_value=Opener()), \
             mock.patch.dict(os.environ, {"INVOCATION_ID": "x"}), redirect_stdout(out):
            rc = H.main(args)
        return rc, out.getvalue()

    def assert_no_url(self, text):
        for secret in (DISCORD, PING, DISCORD.rsplit("/", 1)[1], PING.rsplit("/", 1)[1]):
            self.assertNotIn(secret, text)

    def test_errors_never_carry_the_url(self):
        def boom(req):
            raise urllib.error.URLError(f"cannot reach {req.full_url}")
        rc, out = self.go(boom)
        self.assertEqual(rc, 0)
        self.assertIn("discord: URLError", out)
        self.assert_no_url(out)
        with open(self.state) as f:
            self.assert_no_url(f.read())

        def http(req):
            raise urllib.error.HTTPError(req.full_url, 404, f"gone {req.full_url}", {}, None)
        rc, out = self.go(http)
        self.assertIn("discord: HTTP 404", out)
        self.assert_no_url(out)

    def test_a_successful_run_posts_once_pings_fail_and_saves(self):
        rc, out = self.go(lambda req: FakeResp(204))
        self.assertEqual(rc, 0)
        self.assert_no_url(out)
        urls = [u for u, _ in self.sent]
        self.assertEqual(urls, [DISCORD, PING + "/fail"])  # one post, and /fail: an alert is open
        body = json.loads(self.sent[0][1])
        self.assertEqual(body["allowed_mentions"], {"parse": []})
        self.assertIn("Health sender started", body["content"])
        with open(self.state) as f:
            st = json.load(f)
        self.assertFalse(st["start_pending"])
        self.assertEqual(os.stat(self.state).st_mode & 0o777, 0o600)

    def test_a_state_that_cannot_be_saved_posts_nothing_and_pings_fail(self):
        rc, _ = self.go(lambda req: FakeResp(204), observed={})
        self.assertEqual([u for u, _ in self.sent], [DISCORD, PING])  # all clear: the plain ping
        self.sent.clear()
        self.state = os.path.join(self.d.name, "no-such-dir", "state.json")
        rc, out = self.go(lambda req: FakeResp(204), observed={})
        self.assertEqual(rc, 0)
        self.assertEqual([u for u, _ in self.sent], [PING + "/fail"])  # no post: it would repeat
        self.assertIn("state not saved (FileNotFoundError): nothing posted", out)

    def test_refusals_stop_counting_once_no_post_is_tried(self):
        for discord, lines, said in ((DISCORD, [], "nothing to post"), (None, ["x"], "not sent (no webhook)")):
            st = H.new_state()
            st["discord_fail_since"] = T0 - 7200
            self.assertEqual(H.deliver(self.state, st, discord, "rig", lines, [], T0), (said, True))
            self.assertIsNone(st["discord_fail_since"])
            self.assertFalse(H.ping_fails(st, T0))

    def test_a_plain_run_as_root_is_refused(self):
        err = io.StringIO()
        with redirect_stderr(err):
            rc, _ = self.go(lambda req: FakeResp(204), euid=0)
        self.assertEqual(rc, 2)
        self.assertIn("a plain run as root is refused", err.getvalue())
        self.assertEqual(self.sent, [])
        self.assertFalse(os.path.exists(self.state))
        rc, _ = self.go(lambda req: FakeResp(204), "--dry-run", euid=0)
        self.assertEqual(rc, 0)

    def test_unit_timeout_covers_a_runs_bounded_calls(self):
        text = (ROOT / "setup/steps/75-stationary-health.sh").read_text()
        m = re.search(r"^TimeoutStartSec=(\d+)s$", text, re.M)
        self.assertIsNotNone(m)
        self.assertGreater(int(m.group(1)), H.RUN_BOUND_S)
        self.assertLess(int(m.group(1)), 300)  # the timer's period

    def test_dry_run_sends_nothing_and_writes_nothing(self):
        rc, out = self.go(lambda req: FakeResp(204), "--dry-run")
        self.assertEqual(rc, 0)
        self.assertEqual(self.sent, [])
        self.assertFalse(os.path.exists(self.state))
        self.assertIn("url DISCORD_WEBHOOK_URL: configured", out)
        self.assertIn("condition writer_down: not judged (from this run alone: would alert)\n", out)
        self.assertEqual(out.count("\ncondition "), out.count(": not judged ("))
        self.assertNotIn("ALERTING", out)
        self.assertIn("input health.secrets: ok", out)
        self.assertIn("input writer.json: absent", out)  # never written yet: printed, not failed
        self.assertIn("input status.json: ok", out)
        self.assertIn("input journal: ok", out)
        self.assertIn("the dry run opens no state", out)
        self.assertNotIn("held nights:", out)
        self.assertIn("state directory: not probed", out)  # not under the unit: no STATE_DIRECTORY
        self.assert_no_url(out)

    def test_dry_run_exits_3_when_the_state_directory_is_unwritable(self):
        with mock.patch.object(H, "state_dir_verdict", return_value=("UNWRITABLE (x)", False)):
            rc, out = self.go(lambda req: FakeResp(204), "--dry-run")
        self.assertEqual(rc, 3)
        self.assertIn("state directory: UNWRITABLE (x)\n", out)
        self.assertIn("dry run: 1 check(s) failed", out)
        self.assertEqual(self.sent, [])

    def test_dry_run_exits_3_when_an_input_is_unreadable(self):
        rc, out = self.go(lambda req: FakeResp(204), "--dry-run",
                          journal="UNREADABLE (no entry of this boot visible: the system journal is not readable)")
        self.assertEqual(rc, H.DRY_RUN_UNREADABLE)
        self.assertEqual(rc, 3)
        self.assertIn("input journal: UNREADABLE", out)
        self.assertEqual(self.sent, [])

    def test_dry_run_prints_identity_and_privileges(self):
        rc, out = self.go(lambda req: FakeResp(204), "--dry-run")
        self.assertEqual(rc, 0)
        self.assertIn("identity: uid=990(adsb-health)\n", out)
        self.assertIn("privileges: NoNewPrivs 1, CapEff 0\n", out)
        self.assertIn("input systemctl: ok\n", out)

    def test_dry_run_exits_3_on_identity_privileges_or_systemctl(self):
        for kw, line in (
                ({"identity": ("UNLISTED (uid 64535 has no passwd entry)", False)},
                 "identity: UNLISTED (uid 64535 has no passwd entry)"),
                ({"privileges": ("NOT CONFINED (NoNewPrivs 0, CapEff 0)", False)},
                 "privileges: NOT CONFINED (NoNewPrivs 0, CapEff 0)"),
                ({"systemctl": "UNREADABLE (systemctl show adsb-writer.service exited 1: x)"},
                 "input systemctl: UNREADABLE (systemctl show adsb-writer.service exited 1: x)")):
            with self.subTest(line=line):
                rc, out = self.go(lambda req: FakeResp(204), "--dry-run", **kw)
                self.assertEqual(rc, 3)
                self.assertIn(line + "\n", out)
                self.assertIn("dry run: 1 check(s) failed", out)
        self.assertEqual(self.sent, [])

    def test_dry_run_passes_journalctls_failure_on(self):
        self.go(lambda req: FakeResp(204), "--dry-run", events_ok=False)
        self.assertEqual(self.events_ok, [False])

    def test_a_timer_run_exits_0_whatever_it_could_read(self):
        rc, _ = self.go(lambda req: FakeResp(204), journal="UNREADABLE (journalctl failed)", events_ok=False)
        self.assertEqual(rc, 0)
        self.assertEqual(self.events_ok, [])  # the input check is the dry run's alone

    def test_redirects_refused_and_proxies_ignored(self):
        self.assertIsNone(H._NoRedirect().redirect_request(None, None, 302, "", {}, "https://x"))
        with mock.patch.dict(os.environ, {"https_proxy": "http://proxy.invalid:1", "HTTPS_PROXY": "http://proxy.invalid:1"}):
            op = H._opener()
        proxies = [h for h in op.handlers if isinstance(h, H.urllib.request.ProxyHandler)]
        # The empty ProxyHandler handles no scheme, so none is installed, and it displaces the
        # default one that would read the proxy variables.
        self.assertEqual(proxies, [])


class DryRunInputs(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.TemporaryDirectory()
        self.addCleanup(self.d.cleanup)

    def test_file_verdict(self):
        f = os.path.join(self.d.name, "status.json")
        with open(f, "w") as fh:
            fh.write("{not json")
        self.assertEqual(H.file_verdict(f, {"a": 1}), "ok")
        self.assertEqual(H.file_verdict(os.path.join(self.d.name, "none", "x.json"), None), "absent")
        self.assertTrue(H.file_verdict(f, H.read_json(f)).startswith("UNREADABLE"))  # unparseable
        self.assertTrue(H.file_verdict(self.d.name, H.read_json(self.d.name)).startswith("UNREADABLE"))  # a directory
        link = os.path.join(self.d.name, "link.json")
        os.symlink(f, link)
        self.assertTrue(H.file_verdict(link, H.read_json(link)).startswith("UNREADABLE"))  # never followed

    def test_file_verdict_permission(self):
        if os.geteuid() == 0:
            self.skipTest("root reads a 0000 directory")
        locked = os.path.join(self.d.name, "locked")
        os.mkdir(locked, 0o000)
        self.addCleanup(os.chmod, locked, 0o700)
        p = os.path.join(locked, "writer.json")
        self.assertEqual(H.file_verdict(p, H.read_json(p)), "UNREADABLE (PermissionError)")

    def test_journal_events_reports_journalctl_failure(self):
        with mock.patch.object(H, "run_cmd", return_value=(1, "")):
            events, _, _, ok = H.journal_events(None, None, T0)
        self.assertEqual((events, ok), ([], False))
        with mock.patch.object(H, "run_cmd", return_value=(0, "")):
            self.assertTrue(H.journal_events(None, None, T0)[3])

    def test_journal_verdict_needs_an_entry_of_this_boot(self):
        self.assertTrue(H.journal_verdict(False).startswith("UNREADABLE"))
        with mock.patch.object(H, "run_cmd", return_value=(0, "")):
            self.assertIn("not readable", H.journal_verdict(True))
        with mock.patch.object(H, "run_cmd", return_value=(1, "")):
            self.assertIn("journalctl failed", H.journal_verdict(True))
        with mock.patch.object(H, "run_cmd", return_value=(0, '{"MESSAGE": "x"}\n')):
            self.assertEqual(H.journal_verdict(True), "ok")


class DryRunChecks(unittest.TestCase):
    """--dry-run's identity, systemctl and privileges verdicts (the Pi's DynamicUser fault, 2026-11-30)."""

    def test_identity_listed_and_unlisted(self):
        entry = mock.Mock(pw_name="adsb-health")
        with mock.patch.object(H.os, "getuid", return_value=990), \
             mock.patch.object(H.pwd, "getpwuid", return_value=entry):
            self.assertEqual(H.identity_verdict(), ("uid=990(adsb-health)", True))
        with mock.patch.object(H.os, "getuid", return_value=64535), \
             mock.patch.object(H.pwd, "getpwuid", side_effect=KeyError(64535)):
            self.assertEqual(H.identity_verdict(), ("UNLISTED (uid 64535 has no passwd entry)", False))

    def test_unit_unreadable_carries_stderr(self):
        err = "Failed to get properties: Transport endpoint is not connected"
        with mock.patch.object(H, "run_cmd_err", return_value=(1, "", err)):
            self.assertEqual(H.unit_verdict("adsb-writer.service"),
                             f"UNREADABLE (systemctl show adsb-writer.service exited 1: {err})")
        with mock.patch.object(H, "run_cmd_err", return_value=(None, "", "FileNotFoundError")):
            self.assertIn("could not run: FileNotFoundError", H.unit_verdict("adsb-writer.service"))

    def test_timer_run_unit_failure_reaches_stderr(self):
        err = "Failed to get properties: Access denied"
        for ret, want, state in (((1, "", err), f"systemctl show adsb-writer.service exited 1: {err}", None),
                                 ((None, "", "FileNotFoundError"), "could not run: FileNotFoundError", None),
                                 ((0, "\n", ""), "printed no state", "")):
            buf = io.StringIO()
            with mock.patch.object(H, "run_cmd_err", return_value=ret), redirect_stderr(buf):
                self.assertEqual(H.active_state("adsb-writer.service"), state)
            self.assertIn(want, buf.getvalue())
        buf = io.StringIO()
        with mock.patch.object(H, "run_cmd_err", return_value=(0, "active\n", "")), redirect_stderr(buf):
            self.assertEqual(H.active_state("adsb-writer.service"), "active")
        self.assertEqual(buf.getvalue(), "")

    def test_unit_empty_output_and_unknown_word(self):
        with mock.patch.object(H, "run_cmd_err", return_value=(0, "\n", "")):
            self.assertIn("printed no state", H.unit_verdict("adsb-update.service"))
        with mock.patch.object(H, "run_cmd_err", return_value=(0, "bogus\n", "")):
            self.assertEqual(H.unit_verdict("adsb-update.service"),
                             "UNREADABLE (systemctl show adsb-update.service printed an unknown state: bogus)")
        for w in ("active", "inactive", "activating", "deactivating", "failed", "reloading",
                  "maintenance", "refreshing"):
            with mock.patch.object(H, "run_cmd_err", return_value=(0, w + "\n", "")):
                self.assertEqual(H.unit_verdict("adsb-update.service"), "ok")

    def test_systemctl_verdict_judges_every_unit_gather_asks_for(self):
        asked = []
        # "inactive", so gather's any() asks every window unit rather than stopping at the first.
        with mock.patch.object(H, "active_state", side_effect=lambda u: asked.append(u) or "inactive"), \
             mock.patch.object(H, "read_json", return_value=None):
            H.gather(T0)
        self.assertEqual(set(asked), set(H.STATE_UNITS))
        judged = []

        def fake(argv):
            judged.append(argv[-1])
            return (1, "", "boom") if argv[-1] == H.UPDATE_UNIT else (0, "active\n", "")
        with mock.patch.object(H, "run_cmd_err", side_effect=fake):
            v = H.systemctl_verdict()
        self.assertEqual(judged, list(H.STATE_UNITS))
        self.assertEqual(v, f"UNREADABLE (systemctl show {H.UPDATE_UNIT} exited 1: boom)")
        with mock.patch.object(H, "run_cmd_err", return_value=(1, "", "x")):
            self.assertIn(f"(and {len(H.STATE_UNITS) - 1} more unit(s))", H.systemctl_verdict())
        with mock.patch.object(H, "run_cmd_err", return_value=(0, "inactive\n", "")):
            self.assertEqual(H.systemctl_verdict(), "ok")

    def test_first_line_is_bounded_and_printable(self):
        self.assertEqual(H.first_line(b"\n  first\x1b[31m line \nsecond\n"), "first?[31m line")
        self.assertEqual(len(H.first_line(b"x" * 5000)), H.ERR_LINE_MAX)
        self.assertEqual(H.first_line(b""), "")

    def test_privileges(self):
        def status(nnp, cap):
            return f"Name:\tadsb-health\nCapEff:\t{cap}\nNoNewPrivs:\t{nnp}\n".encode()
        self.assertEqual(H.privileges_verdict(status(1, "0000000000000000")), ("NoNewPrivs 1, CapEff 0", True))
        self.assertEqual(H.privileges_verdict(status(0, "0000000000000000")),
                         ("NOT CONFINED (NoNewPrivs 0, CapEff 0)", False))
        self.assertEqual(H.privileges_verdict(status(1, "000001ffffffffff")),
                         ("NOT CONFINED (NoNewPrivs 1, CapEff 000001ffffffffff)", False))
        self.assertFalse(H.privileges_verdict(b"Name:\tx\n")[1])
        self.assertFalse(H.privileges_verdict(status(1, "zz"))[1])
        with mock.patch.object(H, "read_bytes", return_value=None):
            self.assertEqual(H.privileges_verdict(), ("UNREADABLE (/proc/self/status)", False))


class StateDirProbe(unittest.TestCase):
    """--dry-run's write probe of the state directory (step 75's verify, H3)."""

    def setUp(self):
        self.d = tempfile.TemporaryDirectory()
        self.addCleanup(self.d.cleanup)
        self.state = os.path.join(self.d.name, "state.json")

    def test_by_hand_the_directory_is_not_probed(self):
        line, ok = H.state_dir_verdict(self.state, under_unit=False)
        self.assertTrue(ok)
        self.assertTrue(line.startswith("not probed"))
        self.assertEqual(os.listdir(self.d.name), [])

    def test_under_the_unit_a_writable_directory_passes_and_is_left_as_it_was(self):
        with open(self.state, "w") as f:
            f.write("{}")
        line, ok = H.state_dir_verdict(self.state, under_unit=True)
        self.assertTrue(ok, line)
        self.assertTrue(line.startswith("writable"))
        self.assertEqual(os.listdir(self.d.name), ["state.json"])
        with open(self.state) as f:
            self.assertEqual(f.read(), "{}")

    def test_under_the_unit_an_unwritable_directory_fails(self):
        if os.geteuid() == 0:
            self.skipTest("root writes a 0500 directory")
        os.chmod(self.d.name, 0o500)
        self.addCleanup(os.chmod, self.d.name, 0o700)
        line, ok = H.state_dir_verdict(self.state, under_unit=True)
        self.assertFalse(ok)
        self.assertTrue(line.startswith("UNWRITABLE"), line)

    def test_the_environment_decides_by_default(self):
        with mock.patch.dict(os.environ, {"STATE_DIRECTORY": self.d.name}):
            self.assertTrue(H.state_dir_verdict(self.state)[0].startswith("writable"))
        env = {k: v for k, v in os.environ.items() if k != "STATE_DIRECTORY"}
        with mock.patch.dict(os.environ, env, clear=True):
            self.assertTrue(H.state_dir_verdict(self.state)[0].startswith("not probed"))


if __name__ == "__main__":
    unittest.main()
