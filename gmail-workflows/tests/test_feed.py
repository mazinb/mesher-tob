"""Tests for the feed ranker + seen ledger (flows-learning design).

The feed is a FIXED-SIZE top-N (5, 6 hard cap): a candidate enters only by
displacing a lower-ranked member or filling a free slot; ties never churn;
survivors keep their position. The seen ledger is analytics-only.

Run: python3 -m unittest tests.test_feed -v
"""
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import feed  # noqa: E402


def card(cid, imp):
    return {"id": cid, "importance": imp, "title": "card %s" % cid}


class SeenLedgerTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.old = os.environ.get("GMAIL_WF_DATA_DIR")
        os.environ["GMAIL_WF_DATA_DIR"] = self.tmp.name
        self.addCleanup(self._restore)

    def _restore(self):
        if self.old is None:
            os.environ.pop("GMAIL_WF_DATA_DIR", None)
        else:
            os.environ["GMAIL_WF_DATA_DIR"] = self.old

    def test_seen_counts_views(self):
        e1 = feed.see("card-a", ts="2026-12-18T10:00:00+00:00")
        e2 = feed.see("card-a", ts="2026-12-18T11:00:00+00:00")
        self.assertEqual(e1["view_count"], 1)
        self.assertEqual(e2["view_count"], 2)
        self.assertEqual(e2["first_seen"], "2026-12-18T10:00:00+00:00")
        self.assertEqual(e2["last_seen"], "2026-12-18T11:00:00+00:00")
        doc = feed.load_seen()
        self.assertIn("card-a", doc["seen"])

    def test_ledger_persisted_and_reloaded(self):
        feed.see("x")
        doc = feed.load_seen()
        self.assertEqual(doc["seen"]["x"]["view_count"], 1)

    def test_ledger_is_analytics_only_for_rank(self):
        # rank must not gate on the ledger: a never-seen high card still
        # displaces, a seen low card still falls -- same either way
        cur = [card("a", 0.9), card("b", 0.8)]
        seen = {"seen": {"a": {"view_count": 9}, "b": {"view_count": 0}}}
        f1 = feed.rank([card("c", 0.95)], seen=seen, current=cur)
        f2 = feed.rank([card("c", 0.95)], seen={"seen": {}}, current=cur)
        self.assertEqual([c["id"] for c in f1], ["c", "a", "b"])
        self.assertEqual(f1, f2)


class RankInvariantTest(unittest.TestCase):
    def test_size_cap(self):
        cand = [card("c%d" % i, 0.1 + i / 100) for i in range(12)]
        feed_c = feed.rank(cand)
        self.assertEqual(len(feed_c), feed.MAX_FEED)
        self.assertEqual([c["id"] for c in feed_c],
                         ["c11", "c10", "c9", "c8", "c7"])  # top importance

    def test_hard_cap_even_if_asked(self):
        cand = [card("c%d" % i, 0.5) for i in range(10)]
        self.assertEqual(len(feed.rank(cand, max_items=50)), feed.HARD_MAX)

    def test_free_slot_filled(self):
        cur = [card("a", 0.9)]
        f = feed.rank([card("new", 0.4)], current=cur)
        self.assertEqual([c["id"] for c in f], ["a", "new"])

    def test_displacement_only_by_higher_importance(self):
        cur = [card("a", 0.9), card("b", 0.8), card("c", 0.7),
               card("d", 0.6), card("e", 0.5)]
        # equal importance does NOT displace (no churn on ties)
        f = feed.rank([card("tie", 0.5)], current=cur)
        self.assertEqual([c["id"] for c in f],
                         ["a", "b", "c", "d", "e"])
        # strictly higher displaces exactly one: the lowest-ranked member
        f = feed.rank([card("hot", 0.55)], current=cur)
        self.assertEqual([c["id"] for c in f],
                         ["a", "b", "c", "d", "hot"])
        # a much higher one enters at the top and pushes the tail out
        f = feed.rank([card("top", 0.99)], current=cur)
        self.assertEqual([c["id"] for c in f],
                         ["top", "a", "b", "c", "d"])

    def test_identity_stability(self):
        cur = [card("a", 0.9), card("b", 0.8), card("c", 0.7),
               card("d", 0.6), card("e", 0.5)]
        f1 = feed.rank([card("z", 0.1)], current=cur)  # full feed, z is lower
        f2 = feed.rank([], current=cur)
        self.assertEqual(f1, cur)  # newcomers below the bar: nothing moves
        self.assertEqual(f2, cur)  # and an empty scan leaves it untouched
        # same object identity/position for survivors on displacement
        f3 = feed.rank([card("hot", 0.95)], current=cur)
        self.assertIs(f3[1], cur[0])
        self.assertIs(f3[2], cur[1])

    def test_no_change_when_nothing_new_on_refresh(self):
        # re-ranking the same world twice is byte-stable: no churn, ever
        cur = [card("a", 0.9), card("b", 0.8), card("c", 0.7),
               card("d", 0.6), card("e", 0.5)]
        world = [card("a", 0.9), card("b", 0.8), card("c", 0.7),
                 card("d", 0.6), card("e", 0.5), card("f", 0.4)]
        r1 = feed.rank(world, current=cur)
        r2 = feed.rank(world, current=r1)
        self.assertEqual(r1, r2)
        self.assertEqual([c["id"] for c in r1],
                         [c["id"] for c in cur])

    def test_deterministic_ties_among_newcomers(self):
        f1 = feed.rank([card("x", 0.5), card("y", 0.5)])
        f2 = feed.rank([card("y", 0.5), card("x", 0.5)])
        self.assertEqual([c["id"] for c in f1], ["x", "y"])  # id tiebreak
        self.assertEqual(f1, f2)

    def test_importance_stub_clamps(self):
        self.assertEqual(feed.importance({"importance": 2.0}), 1.0)
        self.assertEqual(feed.importance({"importance": -1}), 0.0)
        self.assertEqual(feed.importance({}), feed.STUB_IMPORTANCE)
        self.assertEqual(feed.importance({"importance": "bad"}),
                         feed.STUB_IMPORTANCE)


class FeedStoreTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.old = os.environ.get("GMAIL_WF_DATA_DIR")
        os.environ["GMAIL_WF_DATA_DIR"] = self.tmp.name
        self.addCleanup(self._restore)

    def _restore(self):
        if self.old is None:
            os.environ.pop("GMAIL_WF_DATA_DIR", None)
        else:
            os.environ["GMAIL_WF_DATA_DIR"] = self.old

    def test_refresh_persists_and_is_stable(self):
        world = [card("a", 0.9), card("b", 0.8), card("c", 0.7),
                 card("d", 0.6), card("e", 0.5), card("f", 0.4)]
        f1 = feed.refresh(world)
        self.assertEqual(len(f1), 5)
        self.assertEqual(feed.load_seen()["seen"], {})  # ledger untouched
        f2 = feed.refresh(world)  # identical world -> identical feed
        self.assertEqual(f1, f2)
        self.assertEqual(feed.load_feed()["feed"], f1)
        # a genuinely more important candidate displaces exactly one
        f3 = feed.refresh([card("hot", 0.95)] + world)
        self.assertEqual([c["id"] for c in f3][:2], ["hot", "a"])
        self.assertEqual(len(f3), 5)


class TimerConfigTest(unittest.TestCase):
    """S1: the 3-minute poll is gone; the timer is hourly (OnCalendar)."""

    UNIT = os.path.expanduser(
        "~/.config/systemd/user/gmail-workflows.timer")

    def test_hourly_oncalendar_no_3min_poll(self):
        if not os.path.exists(self.UNIT):
            self.skipTest("timer unit not present on this machine")
        text = open(self.UNIT).read()
        self.assertIn("OnCalendar=hourly", text)
        self.assertNotIn("OnUnitActiveSec", text)  # 3-min cadence killed
        self.assertNotIn("OnBootSec", text)
        self.assertIn("Persistent=true", text)
        self.assertIn("gmail-workflows.service", text)


if __name__ == "__main__":
    unittest.main()
