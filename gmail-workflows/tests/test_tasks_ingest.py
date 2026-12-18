"""Tests for learn S8: agent task ingest + muse priors slot.

Run: python3 -m pytest tests/test_tasks_ingest.py -q
"""
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import brain  # noqa: E402
import feed  # noqa: E402
import history  # noqa: E402
import suggest  # noqa: E402
import tasks_ingest  # noqa: E402


class EnvTest(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.old_data = os.environ.get("GMAIL_WF_DATA_DIR")
        self.old_priors = os.environ.get(brain.MUSE_PRIORS_ENV)
        os.environ["GMAIL_WF_DATA_DIR"] = self.tmp.name
        # hermetic priors: point at a nonexistent path unless a test overrides
        os.environ[brain.MUSE_PRIORS_ENV] = os.path.join(self.tmp.name,
                                                         "absent-priors.json")
        self.addCleanup(self._restore)

    def _restore(self):
        for key, old in ((  "GMAIL_WF_DATA_DIR", self.old_data),
                         (brain.MUSE_PRIORS_ENV, self.old_priors)):
            if old is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = old

    def queue(self, req, name="1.json"):
        d = tasks_ingest.requests_dir()
        os.makedirs(d, exist_ok=True)
        path = os.path.join(d, name)
        with open(path, "w") as f:
            json.dump(req, f)
        return path


class IngestTest(EnvTest):

    def test_roundtrip_request_to_history_to_pending(self):
        self.queue({"title": "File the Q4 expense report",
                    "kind": "reminder", "source": "muse",
                    "link": "https://expenses.example/q4"})
        recs = tasks_ingest.process()
        self.assertEqual(len(recs), 1)
        self.assertTrue(recs[0]["ok"])
        tid = recs[0]["id"]
        self.assertEqual(tid, "task:file-the-q4-expense-report")
        # archived to done/
        self.assertFalse(os.path.exists(os.path.join(
            tasks_ingest.requests_dir(), "1.json")))
        self.assertTrue(os.path.exists(os.path.join(
            tasks_ingest.requests_dir(), "done", "1.json")))
        # history: redacted task_create event (kind+source, no title text)
        ev = [e for e in history.events() if e["type"] == "task_create"]
        self.assertEqual(len(ev), 1)
        self.assertEqual(ev[0]["entity"], tid)
        self.assertEqual(ev[0]["meta"]["kind"], "reminder")
        self.assertEqual(ev[0]["meta"]["source"], "muse")
        self.assertNotIn("expense", json.dumps(ev[0]["meta"]))
        # pending queue holds the full task for the next suggest run
        pending = tasks_ingest.pending_tasks()
        self.assertEqual([t["id"] for t in pending], [tid])
        self.assertEqual(pending[0]["kind"], "reminder")
        # the runlog carries the redacted ingestion line
        runs = [r for r in __import__("runlog").entries()
                if r["workflow"] == "task-ingest"]
        self.assertEqual(len(runs), 1)

    def test_kind_unknown_and_missing_coerce_to_doc(self):
        task, err = tasks_ingest.validate(
            {"title": "t", "source": "muse", "kind": "spreadsheet"})
        self.assertIsNone(err)
        self.assertEqual(task["kind"], "doc")
        task, err = tasks_ingest.validate({"title": "t", "source": "muse"})
        self.assertIsNone(err)
        self.assertEqual(task["kind"], "doc")
        self.assertEqual(tasks_ingest.normalize_kind("MEETING"), "meeting")

    def test_validation_errors(self):
        task, err = tasks_ingest.validate({"title": "", "source": "muse"})
        self.assertIsNone(task)
        task, err = tasks_ingest.validate({"title": "no source"})
        self.assertIsNone(task)
        task, err = tasks_ingest.validate(["not", "a", "dict"])
        self.assertIsNone(task)

    def test_unparseable_file_stays_queued(self):
        d = tasks_ingest.requests_dir()
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "bad.json"), "w") as f:
            f.write("{oops")
        recs = tasks_ingest.process()
        self.assertFalse(recs[0]["ok"])
        self.assertTrue(os.path.exists(os.path.join(d, "bad.json")))

    def test_dry_run_touches_nothing(self):
        self.queue({"title": "t", "source": "muse"})
        recs = tasks_ingest.process(dry_run=True)
        self.assertTrue(recs[0]["ok"])
        self.assertTrue(recs[0]["dry_run"])
        self.assertEqual(tasks_ingest.pending_tasks(), [])
        self.assertEqual([e for e in history.events()
                          if e["type"] == "task_create"], [])
        self.assertTrue(os.path.exists(os.path.join(
            tasks_ingest.requests_dir(), "1.json")))

    def test_stats_line_counts_ingested_tasks_redacted(self):
        self.queue({"title": "a task", "source": "muse"})
        tasks_ingest.process()
        line = history.stats_line()
        self.assertIn("task_create=1", line)
        self.assertIn("total=1", line)
        self.assertNotIn("a task", line)   # redacted: counts only


class CandidateTest(EnvTest):

    def test_card_shape_and_source_chip(self):
        card = tasks_ingest.card({"id": "task:x", "title": "Do the thing",
                                  "kind": "goal", "source": "muse",
                                  "ts": "2026-12-19T00:00:00+00:00"})
        self.assertEqual(card["id"], "task:x")
        self.assertEqual(card["kind"], "goal")
        self.assertLessEqual(len(card["title"].split()), 12)
        self.assertLessEqual(len(card["evidence"].split()), 8)
        self.assertEqual(card["meta"]["source"], "task-ingest")
        self.assertEqual(card["meta"]["source_bot"], "muse")
        self.assertEqual(card["meta"]["chip"], "via muse")

    def test_evidence_names_the_source_bot(self):
        card = tasks_ingest.card({"id": "task:x", "title": "t",
                                  "kind": "doc", "source": "cron-bot"})
        self.assertIn("cron-bot", card["evidence"])

    def test_candidate_enters_ranking_once(self):
        self.queue({"title": "Renew passport", "kind": "reminder",
                    "source": "muse"})
        tasks_ingest.process()
        top, _ = suggest.run()
        ids = [c["id"] for c in top]
        self.assertIn("task:renew-passport", ids)
        card = next(c for c in top if c["id"] == "task:renew-passport")
        self.assertGreaterEqual(card["importance"], 0.7)
        self.assertEqual(card["meta"]["source_bot"], "muse")
        # consumed: the pending queue is empty; the card survives only as a
        # stored feed member (identity-stable), never re-proposed as new
        self.assertEqual(tasks_ingest.pending_tasks(), [])
        self.assertEqual(suggest.task_candidates([]), [])
        fed = json.load(open(tasks_ingest.ledger_path()))["tasks"]
        self.assertEqual(fed["task:renew-passport"]["status"], "fed")
        top2, _ = suggest.run()
        self.assertEqual([c["id"] for c in top2], ids)  # stable re-rank

    def test_empty_queue_is_noop(self):
        top, _ = suggest.run()
        self.assertEqual(top, [])
        self.assertEqual(suggest.task_candidates([]), [])


class PriorsTest(EnvTest):

    def prios(self, doc):
        path = os.path.join(self.tmp.name, "priors.json")
        with open(path, "w") as f:
            json.dump(doc, f)
        os.environ[brain.MUSE_PRIORS_ENV] = path
        return path

    def test_absent_file_is_noop(self):
        self.assertEqual(brain.load_priors(), {})
        self.assertIsNone(brain.prior_weight("x@y.com"))

    def test_load_clamps_and_skips_bad_weights(self):
        self.prios({"entities": {"a": {"weight": 1.7}, "b": {"weight": -2},
                                 "c": {"weight": "0.5"}, "d": {"weight": "x"},
                                 "": {"weight": 1.0}}})
        pri = brain.load_priors()
        self.assertEqual(pri, {"a": 1.0, "b": 0.0, "c": 0.5})

    def test_corrupt_file_is_noop(self):
        path = os.path.join(self.tmp.name, "bad.json")
        with open(path, "w") as f:
            f.write("{nope")
        os.environ[brain.MUSE_PRIORS_ENV] = path
        self.assertEqual(brain.load_priors(), {})

    def test_prompt_gains_priors_block_and_stays_deterministic(self):
        from datetime import datetime, timezone
        now = datetime(2026, 12, 19, tzinfo=timezone.utc)
        self.prios({"source": "muse",
                    "entities": {"low@x.com": {"weight": 0.25},
                                 "hot@x.com": {"weight": 0.9}}})
        one = brain.compile_prompt({}, [], now)
        two = brain.compile_prompt({}, [], now)
        self.assertEqual(one, two)
        self.assertIn("## Priors", one)
        self.assertIn("- hot@x.com | prior=0.90", one)
        self.assertIn("- low@x.com | prior=0.25", one)
        # order: weight desc
        self.assertLess(one.index("hot@x.com"), one.index("low@x.com"))

    def test_prompt_without_priors_unchanged_shape(self):
        from datetime import datetime, timezone
        now = datetime(2026, 12, 19, tzinfo=timezone.utc)
        text = brain.compile_prompt({}, [], now)
        self.assertNotIn("## Priors", text)
        self.assertIn("## Recent signals", text)

    def test_prior_boost_in_scoring(self):
        self.prios({"entities": {"hot@x.com": {"weight": 1.0}}})
        base = suggest.mail_candidates(
            [{"id": "1", "subject": "statement", "from": "Hot <hot@x.com>",
              "labels": [], "thread": "1", "date": "2026-12-19T00:00:00+00:00"}],
            events=[], signals_doc={}, priors={})
        boosted = suggest.mail_candidates(
            [{"id": "1", "subject": "statement", "from": "Hot <hot@x.com>",
              "labels": [], "thread": "1", "date": "2026-12-19T00:00:00+00:00"}],
            events=[], signals_doc={})
        self.assertAlmostEqual(boosted[0]["importance"],
                               base[0]["importance"] + suggest.MUSE_PRIOR_BOOST,
                               places=3)

    def test_priors_versioned_with_task_prompt(self):
        from datetime import datetime, timezone
        now = datetime(2026, 12, 19, tzinfo=timezone.utc)
        self.prios({"entities": {"a@b.c": {"weight": 0.5}}})
        text, rotated = brain.regenerate(now_dt=now)
        self.assertEqual(rotated, 1)
        self.assertIn("## Priors", brain.load_prompt())
        # a regenerate without the priors file rotates a priors-free version
        os.environ[brain.MUSE_PRIORS_ENV] = os.path.join(self.tmp.name,
                                                         "absent.json")
        brain.regenerate(now_dt=now)
        self.assertNotIn("## Priors", brain.load_prompt())
        self.assertIn("## Priors", brain.load_prompt(brain.prompt_path(1)))


if __name__ == "__main__":
    unittest.main()
