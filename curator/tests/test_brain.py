"""Tests for learn S4: the task-prompt compiler (brain.py).

Run: python3 -m pytest tests/test_brain.py -q
"""
import json
import os
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import brain  # noqa: E402
import compact  # noqa: E402
import history  # noqa: E402

NOW = datetime(2026, 12, 18, 12, 0, 0, tzinfo=timezone.utc)


def iso(dt):
    return dt.isoformat(timespec="seconds")


def sig_doc(n=3, score=2.0):
    return {"generated": iso(NOW), "half_life_days": 30.0,
            "entities": {"e%d" % i: {"score": score - i,
                                     "types": {"like": {"n": int(score) - i,
                                                        "w": score - i}}}
                         for i in range(n)}}


class EnvTest(unittest.TestCase):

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


class CompileTest(unittest.TestCase):

    def test_deterministic(self):
        ev = [{"ts": iso(NOW - timedelta(hours=1)), "type": "like",
               "entity": "x"},]
        one = brain.compile_prompt(sig_doc(), ev, NOW)
        two = brain.compile_prompt(dict(sig_doc()), list(reversed(ev)), NOW)
        self.assertEqual(one, two)

    def test_shape_role_learned_recent(self):
        ev = [{"ts": iso(NOW - timedelta(hours=2)), "type": "approve",
               "entity": "flow-9"}]
        text = brain.compile_prompt(sig_doc(2), ev, NOW)
        self.assertIn("## Role", text)
        self.assertIn("## Learned", text)
        self.assertIn("## Recent signals", text)
        self.assertIn("- e0 | score=2.0 (likes 2)", text)
        self.assertIn("approve flow-9", text)
        self.assertLessEqual(len(text), brain.PROMPT_MAX)

    def test_learned_sorted_by_score(self):
        text = brain.compile_prompt(sig_doc(3), [], NOW)
        learned = text.split("## Learned", 1)[1].split("## Recent", 1)[0]
        order = [ln.split(" |")[0][2:] for ln in
                 [l for l in learned.splitlines() if l.startswith("- ")]]
        self.assertEqual(order, ["e0", "e1", "e2"])

    def test_recent_window_and_weight_order(self):
        ev = [
            {"ts": iso(NOW - timedelta(hours=1)), "type": "dismiss", "entity": "d"},
            {"ts": iso(NOW - timedelta(hours=2)), "type": "like", "entity": "a"},
            {"ts": iso(NOW - timedelta(hours=100)), "type": "like", "entity": "old"},
        ]
        text = brain.compile_prompt({}, ev, NOW)
        recent = text.split("## Recent signals", 1)[1]
        self.assertNotIn("old", recent)
        lines = [l for l in recent.splitlines() if l.startswith("- ")]
        self.assertTrue(lines[0].startswith("- %s like a" %
                                            iso(NOW - timedelta(hours=2))))

    def test_size_cap_drops_not_truncates_role(self):
        doc = sig_doc(60, score=40.0)
        ev = [{"ts": iso(NOW - timedelta(minutes=i)), "type": "like",
               "entity": "e%d" % i} for i in range(60)]
        text = brain.compile_prompt(doc, ev, NOW)
        self.assertLessEqual(len(text), brain.PROMPT_MAX)
        self.assertIn(brain.BASE_ROLE.splitlines()[0][:30], text)
        self.assertIn("## Recent signals", text)

    def test_empty_state_still_valid(self):
        text = brain.compile_prompt({}, [], NOW)
        self.assertIn("## Learned", text)
        self.assertIn("(no learned entities yet)", text)


class StoreTest(EnvTest):

    def test_save_load_roundtrip(self):
        rotated = brain.save_prompt("v1")
        self.assertEqual(rotated, 1)
        self.assertEqual(brain.load_prompt(), "v1")

    def test_identical_save_touches_nothing(self):
        brain.save_prompt("v1")
        first = os.path.getmtime(brain.prompt_path())
        self.assertEqual(brain.save_prompt("v1"), 0)
        self.assertEqual(os.path.getmtime(brain.prompt_path()), first)
        self.assertFalse(os.path.exists(brain.prompt_path(1)))

    def test_keep_five_versions(self):
        for i in range(7):
            brain.save_prompt("v%d" % i)
        self.assertEqual(brain.load_prompt(), "v6")
        self.assertEqual(brain.load_prompt(brain.prompt_path(1)), "v5")
        self.assertEqual(brain.load_prompt(brain.prompt_path(4)), "v2")
        self.assertFalse(os.path.exists(brain.prompt_path(5)))
        self.assertEqual(len(brain.versions()), 5)  # current + 4 kept

    def test_prompt_entities_parse(self):
        brain.save_prompt(brain.compile_prompt(sig_doc(2), [], NOW))
        ents = brain.prompt_entities()
        self.assertEqual(ents, {"e0": 2.0, "e1": 1.0})

    def test_regenerate_dry_run_writes_nothing(self):
        text, rotated = brain.regenerate(now_dt=NOW, dry_run=True)
        self.assertEqual(rotated, 0)
        self.assertFalse(os.path.exists(brain.prompt_path()))
        self.assertTrue(text.startswith("# Task prompt"))

    def test_regenerate_uses_live_signals_and_history(self):
        compact._atomic_write_json(compact.signals_path(), sig_doc(1))
        history.log("like", "live-x", actor="mazin",
                    ts=iso(NOW - timedelta(hours=1)))
        text, rotated = brain.regenerate(now_dt=NOW)
        self.assertEqual(rotated, 1)
        self.assertIn("live-x", text)
        self.assertIn("e0", text)


if __name__ == "__main__":
    unittest.main()
