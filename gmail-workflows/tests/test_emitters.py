"""Emitter coverage: the real user/engine paths write history events
(plan: flows-learning S2). Run: python3 -m unittest tests.test_emitters -v
"""
import json
import os
import sys
import tempfile
import unittest
from types import SimpleNamespace

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import author  # noqa: E402
import capture  # noqa: E402
import console  # noqa: E402
import engine  # noqa: E402
import history  # noqa: E402
import meeting  # noqa: E402
import rules_email  # noqa: E402
import runlog  # noqa: E402

VALID_FLOW = {
    "id": "f1", "name": "n", "watch_mailbox": "a", "reply_mailbox": "agent",
    "match": {"from": ["x"]}, "steps": [{"type": "notify", "text": "hi"}],
    "enabled": True,
}


class EnvTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.old = os.environ.get("GMAIL_WF_DATA_DIR")
        os.environ["GMAIL_WF_DATA_DIR"] = self.tmp.name
        self.addCleanup(self._restore)
        # runlog writes: keep them in the sandbox too
        self.old_log, self.old_html = runlog.LOG_FILE, runlog.HTML_FILE
        self.addCleanup(lambda: (setattr(runlog, "LOG_FILE", self.old_log),
                                 setattr(runlog, "HTML_FILE",
                                         self.old_html)))
        runlog.LOG_FILE = os.path.join(self.tmp.name, "runs.jsonl")
        runlog.HTML_FILE = os.path.join(self.tmp.name, "runs.html")

    def _restore(self):
        if self.old is None:
            os.environ.pop("GMAIL_WF_DATA_DIR", None)
        else:
            os.environ["GMAIL_WF_DATA_DIR"] = self.old

    def events(self):
        return [(e["type"], e["entity"], e["actor"]) for e in history.events()]


class AuthorApproveTest(EnvTest):
    def test_arm_emits_approve_mazin(self):
        path = os.path.join(self.tmp.name, "flows.json")
        with open(path, "w") as f:
            json.dump({"flows": []}, f)
        fid, how = author.arm(dict(VALID_FLOW), path)
        self.assertEqual((fid, how), ("f1", "added"))
        self.assertIn(("approve", "f1", "mazin"), self.events())
        ev = history.events()[0]
        self.assertEqual(ev["meta"]["via"], "console")  # default channel

    def test_reply_approval_marks_via(self):
        path = os.path.join(self.tmp.name, "flows.json")
        with open(path, "w") as f:
            json.dump({"flows": []}, f)
        author.arm(dict(VALID_FLOW), path, via="reply")
        self.assertEqual(history.events()[0]["meta"]["via"], "reply")


class ConsoleEventsTest(EnvTest):
    def _flows_file(self):
        path = os.path.join(self.tmp.name, "flows.json")
        with open(path, "w") as f:
            json.dump({"flows": [dict(VALID_FLOW)]}, f)
        return path

    def test_update_emits_edit(self):
        ok, detail = console.apply_request(
            {"action": "update", "flow": "f1", "patch": {"name": "n2"}},
            flows_path=self._flows_file())
        self.assertTrue(ok, detail)
        self.assertIn(("edit", "f1", "mazin"), self.events())

    def test_toggle_emits_edit(self):
        ok, detail = console.apply_request(
            {"action": "toggle", "flow": "f1", "enabled": False},
            flows_path=self._flows_file())
        self.assertTrue(ok, detail)
        ev = [e for e in history.events() if e["type"] == "edit"][0]
        self.assertEqual(ev["meta"], {"field": "enabled", "enabled": False})

    def test_reject_emits_dismiss(self):
        pend = os.path.join(self.tmp.name, "rules_pending.json")
        rules_email.save_pending({"pending": {"s1": {"flow": VALID_FLOW}}},
                                 pend)
        ok, detail = console.apply_request({"action": "reject", "slug": "s1"},
                                           pending_path=pend)
        self.assertTrue(ok, detail)
        self.assertIn(("dismiss", "s1", "mazin"), self.events())

    def test_dismiss_capture_emits_dismiss(self):
        cap = os.path.join(self.tmp.name, "capture_pending.json")
        old = capture.PENDING_FILE
        self.addCleanup(setattr, capture, "PENDING_FILE", old)
        capture.PENDING_FILE = cap
        capture.save_pending({"pending": {"mid1": {"secret": "s"}}}, cap)
        ok, detail = console.apply_request({"action": "dismiss-capture",
                                            "id": "mid1"})
        self.assertTrue(ok, detail)
        self.assertIn(("dismiss", "mid1", "mazin"), self.events())

    def test_approve_goes_through_arm(self):
        pend = os.path.join(self.tmp.name, "rules_pending.json")
        rules_email.save_pending({"pending": {"s1": {"flow": dict(
            VALID_FLOW, id="f2")}}}, pend)
        ok, detail = console.apply_request({"action": "approve", "slug": "s1"},
                                           flows_path=self._flows_file(),
                                           pending_path=pend)
        self.assertTrue(ok, detail)
        self.assertIn(("approve", "f2", "mazin"), self.events())


class EngineRunEventTest(EnvTest):
    def setUp(self):
        super().setUp()
        engine.NOTIFY_LOG = os.path.join(self.tmp.name, "notify.jsonl")
        engine.BOT_QUEUE_DIR = os.path.join(self.tmp.name, "botq")

    def test_done_run_emits_run_engine(self):
        flow = dict(VALID_FLOW)
        actions, status, _ = engine.run_flow(
            engine.normalize(engine.validate_flow(flow)),
            {"id": "m1", "from": "x", "subject": "s"}, [], {"runs": {}},
            os.path.join(self.tmp.name, "engine.json"))
        self.assertEqual(status, "done")
        ev = [e for e in history.events() if e["type"] == "run"][0]
        self.assertEqual(ev["entity"], "f1")
        self.assertEqual(ev["actor"], "engine")
        self.assertEqual(ev["meta"], {"msg_id": "m1", "status": "done"})

    def test_error_run_emits_error_status(self):
        flow = engine.normalize(engine.validate_flow(dict(VALID_FLOW)))
        old = dict(engine.HANDLERS)
        self.addCleanup(lambda: engine.HANDLERS.update(old))
        def boom(flow, step, ctx):
            raise RuntimeError("kaboom")
        engine.HANDLERS["notify"] = boom
        _, status, _ = engine.run_flow(
            flow, {"id": "m1", "from": "x", "subject": "s"}, [], {"runs": {}},
            os.path.join(self.tmp.name, "engine.json"))
        self.assertEqual(status, "error")
        ev = [e for e in history.events() if e["type"] == "run"][0]
        self.assertEqual(ev["meta"]["status"], "error")

    def test_dry_run_emits_nothing(self):
        flow = engine.normalize(engine.validate_flow(dict(VALID_FLOW)))
        engine.run_flow(flow, {"id": "m1", "from": "x", "subject": "s"}, [],
                        {"runs": {}}, os.path.join(self.tmp.name, "e.json"),
                        dry_run=True)
        self.assertEqual(self.events(), [])


class MeetingActionTest(EnvTest):
    def test_approve_emits_meeting_action(self):
        spath = os.path.join(self.tmp.name, "meetings.json")
        with open(spath, "w") as f:
            json.dump({"meetings": {"m9": {
                "title": "Sync", "status": "draft",
                "start": "2026-12-20T10:00:00+00:00",
                "attendees": ["a@example.com"]}}}, f)
        args = SimpleNamespace(id="m9", start=None, end=None, note=None,
                               state=spath)
        meeting.cmd_approve(args)
        self.assertIn(("meeting_action", "m9", "mazin"), self.events())
        ev = [e for e in history.events() if e["type"] == "meeting_action"][0]
        self.assertEqual(ev["meta"]["action"], "approve")


if __name__ == "__main__":
    unittest.main()
