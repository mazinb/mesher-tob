"""Tests for the meeting-recorder template / adopt / offer (plan: meeting-recorder S3). Run:
    pytest tests/test_recorder_template.py -q
Everything is pure or tmp-dir based; the live data dir is never touched.
"""
import copy
import json
import os
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import engine  # noqa: E402
import meeting  # noqa: E402
import recorder  # noqa: E402
from engine import run_flow  # noqa: E402

NOW = datetime(2026, 12, 19, 10, 0, 0, tzinfo=timezone.utc)


def iso(dt):
    return dt.strftime("%Y-%m-%dT%H:%M:%S+00:00")


def meeting_row(**kw):
    m = {"title": "Weekly sync", "status": "approved",
         "start": iso(NOW + timedelta(minutes=45)),
         "end": iso(NOW + timedelta(minutes=105)),
         "attendees": ["peer@example.com"],
         "location": "https://meet.google.com/abc-defg-hij",
         "source_msg_id": "m1", "score": 3, "reasons": ["x"]}
    m.update(kw)
    return m


def msg(**kw):
    base = {"id": "m1", "from": "peer@example.com", "subject": "Weekly sync",
            "preview": "", "participants": []}
    base.update(kw)
    return base


class TemplateTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.tmp = tmp
        self.addCleanup(tmp.cleanup)
        self.state = os.path.join(self.tmp.name, "state")
        os.makedirs(self.state, exist_ok=True)
        os.environ["GMAIL_WF_DATA_DIR"] = self.tmp.name
        self.addCleanup(os.environ.pop, "GMAIL_WF_DATA_DIR", None)
        self.meetings_path = os.path.join(self.state, "meetings.json")
        self.seen_path = os.path.join(self.state, "recorder_seen.json")
        recorder.MEETINGS_STATE = self.meetings_path
        recorder.SEEN_FILE = self.seen_path
        meeting.DEFAULT_STATE = self.meetings_path
        self.flows_path = os.path.join(self.tmp.name, "flows.json")
        with open(self.flows_path, "w") as f:
            json.dump({"version": 3, "flows": []}, f)
        self.put_meeting()

    def put_meeting(self, mid="m1", m=None):
        meeting.save_state(self.meetings_path,
                           {"meetings": {mid: m or meeting_row()}, "next_id": 2})

    def seen(self):
        return recorder.load_seen(self.seen_path)

    def flows(self):
        with open(self.flows_path) as f:
            return json.load(f)["flows"]

    # ------------------------------------------------------ template

    def test_template_validates_against_the_engine_schema(self):
        with open(recorder.TEMPLATE_PATH) as f:
            raw = json.load(f)
        engine.validate_flow(copy.deepcopy(raw))  # raises on any violation
        flow = recorder.load_template()
        self.assertEqual(engine.normalize(copy.deepcopy(flow))["steps"][0]["type"],
                         "record")
        types = [s["type"] for s in flow["steps"]]
        self.assertEqual(types, ["record", "notify"])

    # --------------------------------------------------------- offer

    def test_offer_card_carries_the_template_steps(self):
        card = recorder.offer_card("m1", meeting_row(), now=NOW)
        self.assertEqual(card["id"], "meet:record:m1")
        self.assertEqual(card["kind"], "record")
        self.assertTrue(card["title"].startswith("Record & follow up:"))
        steps = card["meta"]["steps"]
        self.assertEqual(len(steps), 2)
        self.assertTrue(steps[0].startswith("record:"))
        self.assertIn("follow-up", steps[1])
        self.assertIn("records call", card["evidence"])
        self.assertIn("follow-up", card["evidence"])
        self.assertEqual(card["meta"]["flow"], "meeting-recorder-m1")

    def test_offer_overrides_show_in_the_card(self):
        card = recorder.offer_card("m1", meeting_row(), skip=("notify",), now=NOW)
        self.assertEqual(len(card["meta"]["steps"]), 1)
        self.assertTrue(card["meta"]["steps"][0].startswith("record:"))

    def test_suggest_vexa_card_is_the_offer_card(self):
        import suggest
        cards = suggest.vexa_candidates({"m1": meeting_row()}, now=NOW)
        self.assertEqual(len(cards), 1)
        self.assertTrue(cards[0]["title"].startswith("Record & follow up:"))
        self.assertEqual(cards[0]["meta"]["steps"],
                         recorder.offer_card("m1", meeting_row(), now=NOW)
                         ["meta"]["steps"])

    # ---------------------------------------------------------- adopt

    def test_adopt_merges_once_and_is_idempotent(self):
        flow, info = recorder.adopt("m1", self.flows_path)
        self.assertEqual(info["how"], "added")
        flow2, info2 = recorder.adopt("m1", self.flows_path)
        self.assertEqual(info2["how"], "replaced")
        flows = self.flows()
        self.assertEqual(len(flows), 1)  # re-adopt updated, never duplicated
        self.assertEqual(flows[0]["id"], "meeting-recorder-m1")
        self.assertEqual([s["type"] for s in flows[0]["steps"]],
                         ["record", "notify"])
        self.assertEqual(flows[0]["steps"][0]["meeting_id"], "m1")
        armed = self.seen()["meetings"]["m1"]["armed"]
        self.assertEqual(armed["flow"], "meeting-recorder-m1")
        self.assertEqual(armed["platform"], "google_meet")
        self.assertEqual(info["steps"], info2["steps"])

    def test_adopt_dry_run_writes_nothing(self):
        before = open(self.flows_path).read()
        flow, info = recorder.adopt("m1", self.flows_path, dry_run=True)
        self.assertTrue(info["dry-run"])
        self.assertEqual(open(self.flows_path).read(), before)
        self.assertEqual(self.seen()["meetings"], {})
        # the instantiated flow is still a runnable engine flow
        _, status, _ = run_flow(flow, msg(), [], {"runs": {}}, dry_run=True)
        self.assertEqual(status, "done")

    def test_adopt_step_overrides(self):
        recorder.adopt("m1", self.flows_path, skip=("notify",))
        self.assertEqual([s["type"] for s in self.flows()[0]["steps"]],
                         ["record"])
        recorder.adopt("m1", self.flows_path, keep=("record",))
        self.assertEqual([s["type"] for s in self.flows()[0]["steps"]],
                         ["record"])
        recorder.adopt("m1", self.flows_path, subject=["sync", "weekly"])
        self.assertEqual(self.flows()[0]["match"]["subject"], ["sync", "weekly"])
        with self.assertRaises(engine.FlowError):
            recorder.instantiated("m1", meeting_row(), skip=("record", "notify"))

    def test_adopt_unknown_meeting_fails(self):
        with self.assertRaises(SystemExit):
            recorder.adopt("nope", self.flows_path)

    def test_record_step_honours_the_pinned_meeting(self):
        self.put_meeting("mx", meeting_row(source_msg_id="other"))
        flow = {"id": "pin", "name": "Pinned", "watch_mailbox": "active",
                "reply_mailbox": "agent",
                "match": {"subject": ["x"], "from": [], "participant": []},
                "steps": [{"type": "record", "meeting_id": "mx"}]}
        flow = engine.normalize(engine.validate_flow(flow))
        actions, status, _ = run_flow(flow, msg(id="m1"), [], {"runs": {}},
                                      state_path=os.path.join(self.state,
                                                              "engine.json"))
        self.assertEqual(status, "done")
        self.assertIn("mx", self.seen()["meetings"])
        self.assertEqual(self.seen()["meetings"]["mx"]["armed"]["flow"], "pin")

    def test_record_meeting_id_validated(self):
        bad = {"type": "record", "meeting_id": "  "}
        with self.assertRaises(engine.FlowError):
            engine.validate_step(bad, "t", set())


if __name__ == "__main__":
    unittest.main()
