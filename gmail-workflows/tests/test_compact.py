"""Tests for learn S3: recency decay, polarity aggregates, hard cap, flush.

Run: python3 -m pytest tests/test_compact.py -q
"""
import json
import os
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import compact  # noqa: E402
import history  # noqa: E402

NOW = datetime(2026, 12, 18, 12, 0, 0, tzinfo=timezone.utc)


def iso(dt):
    return dt.isoformat(timespec="seconds")


class EnvTest(unittest.TestCase):
    """Isolate GMAIL_WF_DATA_DIR: compact resolves paths per call."""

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


class DecayPolarityTest(unittest.TestCase):

    def test_recency_decay_newer_weighs_more(self):
        fresh = compact.signals(
            [{"ts": iso(NOW - timedelta(hours=1)), "type": "like",
              "entity": "a"}], {}, NOW)
        old = compact.signals(
            [{"ts": iso(NOW - timedelta(days=60)), "type": "like",
              "entity": "a"}], {}, NOW)
        self.assertGreater(fresh["entities"]["a"]["score"],
                           old["entities"]["a"]["score"])
        # exactly half weight at one half-life
        half = compact.signals(
            [{"ts": iso(NOW - timedelta(days=30)), "type": "like",
              "entity": "a"}], {}, NOW)
        self.assertAlmostEqual(half["entities"]["a"]["score"], 0.5, places=5)

    def test_polarity_more_and_less(self):
        doc = compact.signals(
            [{"ts": iso(NOW), "type": "like", "entity": "liked"},
             {"ts": iso(NOW), "type": "approve", "entity": "approved"},
             {"ts": iso(NOW), "type": "dismiss", "entity": "dismissed"},
             {"ts": iso(NOW), "type": "delete", "entity": "deleted"}], {}, NOW)
        e = {k: v["score"] for k, v in doc["entities"].items()}
        self.assertGreater(e["liked"], 0)
        self.assertGreater(e["approved"], 0)
        self.assertLess(e["dismissed"], 0)
        self.assertLess(e["deleted"], 0)
        self.assertEqual(e["liked"], 1.0)
        self.assertEqual(e["dismissed"], -1.0)

    def test_unknown_type_neutral_but_counted(self):
        doc = compact.signals(
            [{"ts": iso(NOW), "type": "run", "entity": "x"}], {}, NOW)
        cell = doc["entities"]["x"]["types"]["run"]
        self.assertEqual(cell["n"], 1)
        self.assertAlmostEqual(cell["w"], 0.1)

    def test_folded_months_decay_and_count(self):
        counts = {"2026-10": {"sender@x": {"like": 2}},
                  "2026-12": {"sender@x": {"like": 1}}}
        doc = compact.signals([], counts, NOW)
        cell = doc["entities"]["sender@x"]["types"]["like"]
        self.assertEqual(cell["n"], 3)
        # 2 events 2 months back (0.5**1 each) + 1 this month (1.0)
        self.assertAlmostEqual(cell["w"], 2 * 0.5 + 1.0)

    def test_deterministic(self):
        ev = [{"ts": iso(NOW - timedelta(days=i)), "type": "like",
               "entity": "e%d" % (i % 3)} for i in range(10)]
        counts = {"2026-11": {"a": {"like": 1, "dismiss": 2}}}
        one = compact.signals(ev, counts, NOW)
        two = compact.signals(list(reversed(ev)), dict(counts), NOW)
        self.assertEqual(one, two)


class CapTest(unittest.TestCase):

    def test_signal_cap_keeps_best_scores(self):
        old = compact.MAX_ENTITIES
        compact.MAX_ENTITIES = 5
        try:
            ev = [{"ts": iso(NOW), "type": "like", "entity": "e%d" % i}
                  for i in range(8)]
            ev[0]["type"] = "dismiss"  # lowest score, pruned first
            doc = compact.signals(ev, {}, NOW)
            self.assertEqual(len(doc["entities"]), 5)
            self.assertNotIn("e0", doc["entities"])  # dismissed < plain likes? e0 dismissed -1
        finally:
            compact.MAX_ENTITIES = old

    def test_cap_counts_prunes_lowest_total(self):
        doc = {"2026-10": {"keep-me": {"like": 9}}}
        for i in range(5):
            doc["2026-10"]["e%d" % i] = {"like": 1}
        capped = compact._cap_counts(doc, max_entities=3)
        entities = set(capped["2026-10"])
        self.assertEqual(len(entities), 3)
        self.assertIn("keep-me", entities)

    def test_cap_counts_noop_under_limit(self):
        doc = {"2026-10": {"a": {"like": 1}}}
        self.assertEqual(compact._cap_counts(doc, max_entities=10), doc)


class FlushTest(EnvTest):

    def test_hourly_flush_writes_signals_atomically(self):
        history.log("like", "flow-1", actor="mazin", ts=iso(NOW))
        history.log("dismiss", "flow-2", actor="mazin", ts=iso(NOW))
        res = compact.compact(now_dt=NOW)
        self.assertEqual(res["compacted"], 0)
        # flush is a separate explicit step, exactly like run_once does it
        doc = compact.signals(history.events(), compact._load_counts(), NOW)
        compact._atomic_write_json(compact.signals_path(), doc)
        with open(compact.signals_path()) as f:
            stored = json.load(f)
        self.assertEqual(stored["entities"]["flow-1"]["score"], 1.0)
        self.assertEqual(stored["entities"]["flow-2"]["score"], -1.0)
        # atomic writer leaves no temp files behind
        self.assertEqual(sorted(os.listdir(os.path.dirname(compact.signals_path()))),
                         ["history.jsonl", "signals.json"])

    def test_main_dry_run_writes_nothing(self):
        history.log("like", "flow-1", actor="mazin", ts=iso(NOW))
        argv = sys.argv
        sys.argv = ["compact.py", "--dry-run", "--json"]
        try:
            compact.main()
        finally:
            sys.argv = argv
        self.assertFalse(os.path.exists(compact.signals_path()))

    def test_main_flushes_without_fold(self):
        history.log("like", "flow-1", actor="mazin", ts=iso(NOW))
        argv = sys.argv
        sys.argv = ["compact.py", "--json"]
        try:
            compact.main()
        finally:
            sys.argv = argv
        with open(compact.signals_path()) as f:
            doc = json.load(f)
        self.assertIn("flow-1", doc["entities"])


if __name__ == "__main__":
    unittest.main()
