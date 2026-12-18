"""Tests for the hidden history log + compaction (plan: flows-learning S2).

Run: python3 -m unittest tests.test_history -v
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
import runlog  # noqa: E402


class EnvTest(unittest.TestCase):
    """Isolate GMAIL_WF_DATA_DIR: history/compact resolve paths per call."""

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

    def test_append_and_read_back(self):
        rec = history.log("approve", "flow-1", actor="mazin",
                          meta={"how": "added", "via": "console"})
        self.assertEqual(rec["type"], "approve")
        self.assertEqual(rec["entity"], "flow-1")
        self.assertEqual(rec["actor"], "mazin")
        evs = history.events()
        self.assertEqual(len(evs), 1)
        self.assertEqual(evs[0]["meta"]["via"], "console")
        self.assertTrue(evs[0]["ts"].endswith("+00:00"))

    def test_append_only_and_fsync_safe(self):
        for i in range(3):
            history.log("run", "m%d" % i, actor="engine")
        with open(history.log_path()) as f:
            lines = f.readlines()
        self.assertEqual(len(lines), 3)  # pure appends, no rewrite
        for ln in lines:
            json.loads(ln)  # every line complete (fsync before return)

    def test_validation(self):
        with self.assertRaises(ValueError):
            history.log("nonsense", "x")
        with self.assertRaises(ValueError):
            history.log("like", "x", actor="robot")
        with self.assertRaises(ValueError):
            history.log("like", "")

    def test_emit_never_raises(self):
        self.assertIsNone(
            history.emit("approve", "x", actor="nope"))  # bad actor -> None

    def test_torn_last_line_tolerated(self):
        history.log("like", "a")
        with open(history.log_path(), "a") as f:
            f.write('{"ts":"2026-12-18T00:00:00+00:00","type":"lik')  # crash
        evs = history.events()
        self.assertEqual([e["entity"] for e in evs], ["a"])

    def test_stats_line_redacted(self):
        history.log("like", "secret-flow-id", actor="mazin")
        history.log("like", "another-entity", actor="engine")
        history.log("run", "m1", actor="engine")
        line = history.stats_line()
        self.assertIn("total=3", line)
        self.assertIn("like=2", line)
        self.assertIn("run=1", line)
        self.assertNotIn("secret-flow-id", line)  # counts only, no content
        self.assertNotIn("another-entity", line)

    def test_stats_log_writes_runlog_record(self):
        old_log, old_html = runlog.LOG_FILE, runlog.HTML_FILE
        self.addCleanup(lambda: (setattr(runlog, "LOG_FILE", old_log),
                                 setattr(runlog, "HTML_FILE", old_html)))
        runlog.LOG_FILE = os.path.join(self.tmp.name, "runs.jsonl")
        runlog.HTML_FILE = os.path.join(self.tmp.name, "runs.html")
        history.log("dismiss", "s1", actor="mazin")
        line = history.stats_log()
        rec = runlog.entries()[-1]
        self.assertEqual(rec["workflow"], "history")
        self.assertEqual(rec["trigger_message_ids"], [])
        self.assertEqual(rec["actions"], ["history-stats"])
        self.assertEqual(rec["outcome"], line)
        self.assertNotIn("s1", json.dumps(rec))  # redacted: counts only


class CompactTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.old = os.environ.get("GMAIL_WF_DATA_DIR")
        os.environ["GMAIL_WF_DATA_DIR"] = self.tmp.name
        self.addCleanup(self._restore)
        self.hpath = history.log_path()
        self.cpath = compact.counts_path()

    def _restore(self):
        if self.old is None:
            os.environ.pop("GMAIL_WF_DATA_DIR", None)
        else:
            os.environ["GMAIL_WF_DATA_DIR"] = self.old

    @staticmethod
    def _ts(days_ago, hour=12):
        dt = datetime.now(timezone.utc) - timedelta(days=days_ago)
        return dt.replace(hour=hour, minute=0, second=0, microsecond=0) \
                 .isoformat(timespec="seconds")

    def _write(self, events):
        os.makedirs(os.path.dirname(self.hpath), exist_ok=True)
        with open(self.hpath, "w") as f:
            for e in events:
                f.write(json.dumps(e) + "\n")

    def test_fold_math(self):
        old = self._ts(40)
        recent = self._ts(1)
        self._write([
            {"ts": old, "type": "like", "entity": "f1", "actor": "mazin"},
            {"ts": old, "type": "like", "entity": "f1", "actor": "mazin"},
            {"ts": old, "type": "approve", "entity": "f2", "actor": "mazin"},
            {"ts": recent, "type": "run", "entity": "m1", "actor": "engine"},
        ])
        res = compact.compact(now_dt=datetime.now(timezone.utc))
        self.assertEqual(res["compacted"], 3)
        self.assertEqual(res["kept"], 1)
        doc = json.load(open(self.cpath))
        month = self._ts(40)[:7]
        self.assertEqual(doc[month]["f1"]["like"], 2)   # per-entity per-type
        self.assertEqual(doc[month]["f2"]["approve"], 1)
        kept = history.events()
        self.assertEqual([e["entity"] for e in kept], ["m1"])  # recent kept

    def test_month_boundary(self):
        # 40d back may span two months: fold keys by the event's own month
        self._write([{"ts": self._ts(40), "type": "like", "entity": "x",
                      "actor": "mazin"}])
        compact.compact(now_dt=datetime.now(timezone.utc))
        doc = json.load(open(self.cpath))
        self.assertEqual(sum(sum(e.values()) for m in doc.values()
                             for e in m.values()), 1)

    def test_merges_with_existing_counts(self):
        month = self._ts(40)[:7]
        os.makedirs(os.path.dirname(self.cpath), exist_ok=True)
        with open(self.cpath, "w") as f:
            json.dump({month: {"old-entity": {"delete": 7}}}, f)
        self._write([{"ts": self._ts(40), "type": "like", "entity": "f1",
                      "actor": "mazin"}])
        compact.compact(now_dt=datetime.now(timezone.utc))
        doc = json.load(open(self.cpath))
        self.assertEqual(doc[month]["old-entity"]["delete"], 7)  # preserved
        self.assertEqual(doc[month]["f1"]["like"], 1)

    def test_atomic_nothing_lost_on_rerun(self):
        self._write([{"ts": self._ts(40), "type": "like", "entity": "f1",
                      "actor": "mazin"},
                     {"ts": self._ts(2), "type": "run", "entity": "m",
                      "actor": "engine"}])
        r1 = compact.compact(now_dt=datetime.now(timezone.utc))
        self.assertEqual(r1["compacted"], 1)
        # second run is a no-op: already folded events are never re-counted
        r2 = compact.compact(now_dt=datetime.now(timezone.utc))
        self.assertEqual(r2["compacted"], 0)
        doc = json.load(open(self.cpath))
        total = sum(n for m in doc.values() for e in m.values() for n in
                    e.values())
        self.assertEqual(total, 1)
        # jsonl still valid JSONL after the in-place rewrite
        for ln in open(self.hpath):
            json.loads(ln)

    def test_unparseable_ts_kept(self):
        self._write([{"ts": "not-a-date", "type": "like", "entity": "x",
                      "actor": "mazin"}])
        res = compact.compact(now_dt=datetime.now(timezone.utc))
        self.assertEqual(res["compacted"], 0)
        self.assertEqual(len(history.events()), 1)

    def test_dry_run_writes_nothing(self):
        self._write([{"ts": self._ts(40), "type": "like", "entity": "f",
                      "actor": "mazin"}])
        compact.compact(now_dt=datetime.now(timezone.utc), dry_run=True)
        self.assertFalse(os.path.exists(self.cpath))
        self.assertEqual(len(history.events()), 1)

    def test_boundary_day_stays_recent(self):
        self._write([
            {"ts": self._ts(29), "type": "like", "entity": "keep",
             "actor": "mazin"},
            {"ts": self._ts(31), "type": "like", "entity": "fold",
             "actor": "mazin"},
        ])
        res = compact.compact(now_dt=datetime.now(timezone.utc))
        self.assertEqual(res["compacted"], 1)
        self.assertEqual([e["entity"] for e in history.events()], ["keep"])


if __name__ == "__main__":
    unittest.main()
