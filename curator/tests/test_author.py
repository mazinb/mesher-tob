"""Tests for author.py (plan: gmail-flows-v3 S4): preview purity + arm merge."""
import json
import os
import shutil
import tempfile
import unittest

import author
import engine
import people

SNAP = {"messages": [
    {"id": "a", "from": "no-reply@google.com", "subject": "Finish setting up",
     "date": "2026-12-15T03:51:36.000Z", "preview": "setup", "body": ""},
    {"id": "b", "from": "mazin.biviji1@gmail.com", "subject": "Re: gmailer test",
     "date": "2026-12-15T04:30:23.000Z", "preview": "round-trip OK", "body": ""},
    {"id": "c", "from": "x@y.z", "subject": "random newsletter",
     "date": "2026-12-15T05:00:00.000Z", "preview": "hi", "body": ""},
]}

FLOW = {"name": "Google setup", "watch_mailbox": "active", "reply_mailbox": "agent",
        "match": {"subject": ["setting up"], "from": [], "participant": []},
        "steps": [{"type": "notify"}]}


class TestPreview(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.people = os.path.join(self.dir, "people.json")

    def tearDown(self):
        shutil.rmtree(self.dir)

    def _write(self, obj, name="cand.json"):
        p = os.path.join(self.dir, name)
        with open(p, "w") as f:
            json.dump(obj, f)
        return p

    def test_preview_matches_and_reports_keys(self):
        hits = author.preview_matches(author.load_candidate(self._write(FLOW)), SNAP)
        self.assertEqual([h["id"] for h in hits], ["a"])
        self.assertEqual(hits[0]["matched_by"], ["subject"])

    def test_preview_pure_no_state(self):
        before = json.dumps(SNAP, sort_keys=True)
        author.preview_matches(author.load_candidate(self._write(FLOW)), SNAP,
                               people.load_state(self.people))
        self.assertEqual(before, json.dumps(SNAP, sort_keys=True))  # unchanged
        self.assertFalse(os.path.exists(self.people))  # no cache written
        self.assertEqual(engine.load_engine_state(os.path.join(self.dir, "e.json")),
                         {"runs": {}})  # no engine runs

    def test_load_candidate_rejects_multi_and_bad(self):
        with self.assertRaises(engine.FlowError):
            author.load_candidate(self._write({"flows": [FLOW, FLOW]}))
        with self.assertRaises(engine.FlowError):
            author.load_candidate(self._write({"name": "x"}))  # no match/steps

    def test_arm_add_replace_collision(self):
        flows = os.path.join(self.dir, "flows.json")
        with open(flows, "w") as f:
            json.dump({"version": 3, "flows": []}, f)
        cand = author.load_candidate(self._write(FLOW, "c1.json"))
        fid, how = author.arm(cand, flows)
        self.assertEqual((fid, how), ("google-setup", "added"))
        with self.assertRaises(engine.FlowError):  # duplicate id refused
            author.arm(author.load_candidate(self._write(FLOW, "c2.json")), flows)
        fid, how = author.arm(author.load_candidate(self._write(FLOW, "c3.json")),
                              flows, replace=True)
        self.assertEqual(how, "replaced")
        self.assertEqual(len(engine.load_flows(flows)), 1)  # still valid, still 1


if __name__ == "__main__":
    unittest.main()
