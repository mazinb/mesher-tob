"""Tests for the meeting-recorder link (plan: meeting-recorder S2). Run:
    pytest tests/test_recorder.py -q
The gateway/LLM HTTP is a fake _send; everything else runs against tmp dirs.
"""
import json
import os
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import engine  # noqa: E402
import runlog  # noqa: E402
import meeting  # noqa: E402
import recorder  # noqa: E402
from engine import run_flow  # noqa: E402

NOW = datetime(2026, 12, 19, 10, 0, 0, tzinfo=timezone.utc)


def iso(dt):
    return dt.strftime("%Y-%m-%dT%H:%M:%S+00:00")


def flow(**kw):
    f = {"id": "meet-flow", "name": "Meet recorder",
         "watch_mailbox": "active", "reply_mailbox": "agent",
         "match": {"subject": ["sync"], "from": [], "participant": []},
         "steps": [{"type": "record"}]}
    f.update(kw)
    return engine.normalize(engine.validate_flow(f))


def msg(**kw):
    base = {"id": "m1", "from": "peer@example.com", "subject": "sync",
            "preview": "", "participants": []}
    base.update(kw)
    return base


def meeting_row(start=None, end=None, code="abc-defg-hij", **kw):
    m = {"title": "Weekly sync", "status": "approved",
         "start": iso(start or NOW + timedelta(seconds=30)),
         "end": iso(end) if end else None,
         "attendees": ["peer@example.com"],
         "location": "https://meet.google.com/%s" % code,
         "source_msg_id": "m1", "score": 3, "reasons": ["x"]}
    m.update(kw)
    return m


class RecorderTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.tmp = tmp
        self.addCleanup(tmp.cleanup)
        self.state = os.path.join(self.tmp.name, "state")
        os.makedirs(self.state, exist_ok=True)
        self.meetings_path = os.path.join(self.state, "meetings.json")
        self.seen_path = os.path.join(self.state, "recorder_seen.json")
        recorder.MEETINGS_STATE = self.meetings_path
        recorder.SEEN_FILE = self.seen_path
        meeting.DEFAULT_STATE = self.meetings_path
        runlog.LOG_FILE = os.path.join(self.state, "runs.jsonl")
        runlog.HTML_FILE = os.path.join(self.state, "runs.html")
        self.calls = []

    # ------------------------------------------------------------ fakes

    def fake_send(self, doc_by_url=None, status_by_url=None):
        """A _send double: longest matching URL pattern wins."""
        calls = self.calls
        docs = dict(doc_by_url or {})
        stats = dict(status_by_url or {})

        def send(method, url, headers, body=None):
            calls.append((method, url, dict(headers),
                          json.loads(body) if body else None))
            for pattern in sorted(set(docs) | set(stats), key=len, reverse=True):
                if pattern in url:
                    status = stats.get(pattern, 200)
                    return status, json.dumps(docs.get(pattern, {})).encode()
            return 200, b"{}"

        return send

    def put_meeting(self, mid="m1", m=None):
        state = {"meetings": {mid: m or meeting_row()}, "next_id": 2}
        meeting.save_state(self.meetings_path, state)
        return state

    def seen(self):
        return recorder.load_seen(self.seen_path)

    def arm(self, mid="m1", **kw):
        seen = {"meetings": {mid: {"armed": dict(
            {"flow": "meet-flow", "bot_name": "Hermes Recorder",
             "platform": "google_meet"}, **kw)}}}
        recorder.save_seen(seen, self.seen_path)

    # -------------------------------------------------- engine step type

    def test_record_step_validates_and_normalizes(self):
        f = flow()
        self.assertEqual(f["steps"][0]["bot_name"], "Hermes Recorder")
        self.assertEqual(f["steps"][0]["platform"], "google_meet")
        bad = dict(f["steps"][0], bot_name="  ")
        with self.assertRaises(engine.FlowError):
            engine.validate_step(bad, "t", set())
        bad_lead = dict(f["steps"][0], lead_s="soon")
        with self.assertRaises(engine.FlowError):
            engine.validate_step(bad_lead, "t", set())
        ok_lead = engine.validate_step(dict(f["steps"][0], lead_s=30), "t", set())
        self.assertEqual(ok_lead, "record")

    def test_record_step_arms_meeting_for_the_message(self):
        self.put_meeting()
        actions, status, _ = run_flow(flow(), msg(), [], {"runs": {}})
        self.assertEqual(status, "done")
        st = self.seen()["meetings"]["m1"]
        self.assertEqual(st["armed"]["platform"], "google_meet")
        self.assertTrue(any("recorder armed" in a for a in actions))

    def test_record_step_arms_by_source_msg_id(self):
        self.put_meeting("mx", meeting_row(source_msg_id="m1"))
        run_flow(flow(), msg(), [], {"runs": {}})
        self.assertIn("mx", self.seen()["meetings"])

    def test_record_step_without_meeting_or_link_skips(self):
        run_flow(flow(), msg(), [], {"runs": {}})
        self.assertEqual(self.seen()["meetings"], {})
        self.put_meeting(m=meeting_row(location="https://zoom.us/j/1"))
        actions, _, _ = run_flow(flow(), msg(id="m1"), [], {"runs": {}})
        self.assertTrue(any("no meet link" in a for a in actions))

    def test_record_step_dry_run_writes_nothing(self):
        self.put_meeting()
        run_flow(flow(), msg(), [], {"runs": {}}, dry_run=True)
        self.assertEqual(self.seen()["meetings"], {})

    # ------------------------------------------------------- scheduler

    def test_poll_requests_bot_once_inside_the_window(self):
        self.put_meeting()
        self.arm()
        send = self.fake_send({"/bots": {"id": 9}})
        req, tr, live = recorder.poll(now_dt=NOW, _send=send, key="k",
                                      meetings_path=self.meetings_path,
                                      seen_path=self.seen_path, log=False)
        self.assertEqual((req, tr, live), (1, 0, 0))
        posts = [c for c in self.calls if c[0] == "POST"]
        self.assertEqual(len(posts), 1)
        method, url, headers, body = posts[0]
        self.assertTrue(url.endswith("/bots"))
        self.assertEqual(headers.get("X-API-Key"), "k")
        self.assertEqual(body, {"platform": "google_meet",
                                "native_meeting_id": "abc-defg-hij",
                                "bot_name": "Hermes Recorder"})
        self.assertIn("requested", self.seen()["meetings"]["m1"])
        # idempotence: the second pass must not POST again
        recorder.poll(now_dt=NOW + timedelta(seconds=60), _send=send, key="k",
                      meetings_path=self.meetings_path,
                      seen_path=self.seen_path, log=False)
        self.assertEqual(len([c for c in self.calls if c[0] == "POST"]), 1)

    def test_poll_outside_window_and_unarmed_are_noops(self):
        self.put_meeting(m=meeting_row(start=NOW + timedelta(hours=5)))
        self.arm()
        recorder.poll(now_dt=NOW, _send=self.fake_send(), key="k",
                      meetings_path=self.meetings_path,
                      seen_path=self.seen_path, log=False)
        self.assertEqual(self.calls, [])
        self.put_meeting("m2", meeting_row())  # armed nowhere
        recorder.poll(now_dt=NOW, _send=self.fake_send(), key="k",
                      meetings_path=self.meetings_path,
                      seen_path=self.seen_path, log=False)
        self.assertNotIn("requested", self.seen()["meetings"].get("m2", {}))

    def test_poll_without_key_blocks_with_a_note(self):
        self.put_meeting()
        self.arm()
        req, _, _ = recorder.poll(now_dt=NOW, _send=self.fake_send(), key=None,
                                  meetings_path=self.meetings_path,
                                  seen_path=self.seen_path, log=True)
        self.assertEqual(req, 0)
        self.assertEqual(self.calls, [])
        rows = runlog.entries()
        self.assertTrue(any("request-blocked" in a
                            for r in rows for a in r["actions"]))

    def test_failed_request_retries_next_pass(self):
        self.put_meeting()
        self.arm()
        recorder.poll(now_dt=NOW, _send=self.fake_send({}, {"/bots": 500}), key="k",
                      meetings_path=self.meetings_path,
                      seen_path=self.seen_path, log=False)
        self.assertNotIn("requested", self.seen()["meetings"]["m1"])
        recorder.poll(now_dt=NOW + timedelta(seconds=5),
                      _send=self.fake_send({"/bots": {"id": 9}}), key="k",
                      meetings_path=self.meetings_path,
                      seen_path=self.seen_path, log=False)
        self.assertIn("requested", self.seen()["meetings"]["m1"])

    def test_409_adopts_the_already_running_bot(self):
        # 409 = a bot is already up for this meeting (app Record toggle, a
        # previous engine life).  The engine must adopt it, not retry forever:
        # no duplicate bot, and the live/finalize legs keep this meeting.
        self.put_meeting()
        self.arm()
        running = {"running": [{"platform": "google_meet",
                                "native_meeting_id": "abc-defg-hij",
                                "status": "active",
                                "data": {"meet_respawn": {"spawn": {
                                    "bot_name": "Mazin's bot"}}}}]}
        send = self.fake_send({"/bots/status": running}, {"/bots": 409})
        recorder.poll(now_dt=NOW, _send=send, key="k",
                      meetings_path=self.meetings_path,
                      seen_path=self.seen_path, log=False)
        st = self.seen()["meetings"]["m1"]
        self.assertIn("requested", st)
        self.assertTrue(st["request"].get("adopted"))
        self.assertEqual(st["request"]["bot_name"], "Mazin's bot")
        self.assertEqual(len([c for c in self.calls if c[0] == "POST"]), 1)
        # idempotence: the next pass adopts nothing and POSTs nothing
        recorder.poll(now_dt=NOW + timedelta(seconds=30), _send=send, key="k",
                      meetings_path=self.meetings_path,
                      seen_path=self.seen_path, log=False)
        self.assertEqual(len([c for c in self.calls if c[0] == "POST"]), 1)

    def test_suggestion_fires_once_model_known_even_on_a_quiet_pass(self):
        # model discovery can land on a pass with no new segments; the live
        # suggestion must still fire before the call ends (S5 lesson).
        os.environ["VEXA_AGENT_LLM_MODEL"] = "test-model"
        self.addCleanup(os.environ.pop, "VEXA_AGENT_LLM_MODEL", None)
        doc = {"choices": [{"message": {"content": " Who owns the rollout? "}}]}
        send = self._live([{"speaker": "a", "text": "t0", "start": 1},
                           {"speaker": "b", "text": "t1", "start": 2}],
                          llm_doc=doc)
        seen = self.seen()
        seen["meetings"]["m1"]["live_count"] = 2  # every segment already seen
        recorder.save_seen(seen, self.seen_path)
        recorder.poll(now_dt=NOW, _send=send, key="k",
                      meetings_path=self.meetings_path,
                      seen_path=self.seen_path, log=True)
        rows = runlog.entries()
        sugg = [a for r in rows for a in r["actions"] if a.startswith("suggestion m1")]
        self.assertEqual(len(sugg), 1)
        self.assertEqual(sugg[0], "suggestion m1: Who owns the rollout?")
        self.assertEqual(self.seen()["meetings"]["m1"]["suggested_at"], 2)

    def test_poll_dry_run_sends_nothing_and_writes_nothing(self):
        self.put_meeting()
        self.arm()
        rows = recorder.poll(now_dt=NOW, dry_run=True, _send=self.fake_send(),
                             key="k", meetings_path=self.meetings_path,
                             seen_path=self.seen_path, log=False)
        self.assertEqual(self.calls, [])
        self.assertNotIn("requested", self.seen()["meetings"]["m1"])
        self.assertEqual(runlog.entries(), [])

    # ------------------------------------------------------ transcript

    def _requested(self, requested_at=None):
        self.put_meeting(m=meeting_row(start=NOW - timedelta(minutes=30),
                                       end=NOW - timedelta(minutes=5)))
        self.arm()
        seen = self.seen()
        seen["meetings"]["m1"]["requested"] = iso(requested_at or NOW - timedelta(minutes=28))
        recorder.save_seen(seen, self.seen_path)

    def test_transcript_filed_into_meeting_record_after_end(self):
        self._requested()
        segs = {"segments": [{"speaker": "spk-0", "text": " agenda ok ", "start": 1.0},
                             {"speaker": "peer", "text": "ship it", "start": 2.5},
                            "junk"]}
        send = self.fake_send({"/bots/status": {"running": []},
                               "/transcripts": segs})
        _, tr, _ = recorder.poll(now_dt=NOW, _send=send, key="k",
                                 meetings_path=self.meetings_path,
                                 seen_path=self.seen_path, log=True)
        self.assertEqual(tr, 1)
        st = self.seen()["meetings"]["m1"]
        self.assertEqual(st["segments"], 2)
        self.assertIn("transcripted", st)
        rec = meeting.load_state(self.meetings_path)["meetings"]["m1"]["recording"]
        self.assertEqual(rec["segment_count"], 2)
        self.assertEqual(rec["segments"][0],
                         {"speaker": "spk-0", "text": "agenda ok", "start": 1.0})
        self.assertEqual(rec["source"], "vexa")
        rows = [r for r in runlog.entries() if r["workflow"] == "recorder"]
        self.assertTrue(any(a.startswith("transcript-filed m1 segments=2")
                            for r in rows for a in r["actions"]))
        # the app's trail tie: the runlog row names the meeting id
        row = [r for r in rows if any(a.startswith("transcript-filed") for a in r["actions"])][0]
        self.assertTrue("m1" in row["trigger_message_ids"]
                        or any("m1" in a for a in row["actions"]))
        # once: the next pass refetches nothing
        n = len(self.calls)
        recorder.poll(now_dt=NOW, _send=send, key="k",
                      meetings_path=self.meetings_path,
                      seen_path=self.seen_path, log=False)
        self.assertEqual(len(self.calls), n)

    def test_transcript_404_closes_the_meeting_empty(self):
        self._requested()
        send = self.fake_send({"/bots/status": {"running": []}})
        # no /transcripts entry in the table -> the double answers 200 {}; force 404:
        def send404(method, url, headers, body=None):
            if "/transcripts/" in url:
                return 404, b'{"detail":"none"}'
            return send(method, url, headers, body)
        _, tr, _ = recorder.poll(now_dt=NOW, _send=send404, key="k",
                                 meetings_path=self.meetings_path,
                                 seen_path=self.seen_path, log=False)
        self.assertEqual(tr, 1)
        rec = meeting.load_state(self.meetings_path)["meetings"]["m1"]["recording"]
        self.assertEqual(rec["segments"], [])

    def test_transcript_error_retries(self):
        self._requested()
        def flaky(method, url, headers, body=None):
            if "/transcripts/" in url:
                return 500, b"boom"
            return 200, json.dumps({"running": []}).encode()
        _, tr, _ = recorder.poll(now_dt=NOW, _send=flaky, key="k",
                                 meetings_path=self.meetings_path,
                                 seen_path=self.seen_path, log=False)
        self.assertEqual(tr, 0)
        self.assertNotIn("transcripted", self.seen()["meetings"]["m1"])

    def test_bot_gone_from_running_finalizes_early(self):
        # meeting still nominally in the future-window, but the bot left
        # `running` more than GONE_GRACE_S after the request
        self.put_meeting(m=meeting_row(start=NOW + timedelta(minutes=10),
                                       end=NOW + timedelta(minutes=70)))
        self.arm()
        seen = self.seen()
        seen["meetings"]["m1"]["requested"] = iso(NOW - timedelta(seconds=200))
        recorder.save_seen(seen, self.seen_path)
        send = self.fake_send({"/bots/status": {"running": []},
                               "/transcripts": {"segments": []}})
        _, tr, _ = recorder.poll(now_dt=NOW, _send=send, key="k",
                                 meetings_path=self.meetings_path,
                                 seen_path=self.seen_path, log=False)
        self.assertEqual(tr, 1)

    # ------------------------------------------------------------ live

    def _live(self, segments, status="active", llm_doc=None):
        self._requested()
        table = {"/bots/status": {"running": [
            {"native_meeting_id": "abc-defg-hij", "normalized_status": status}]},
            "/transcripts": {"segments": segments}}
        if llm_doc:
            table["/chat/completions"] = llm_doc
        return self.fake_send(table)

    def test_live_pass_logs_delta_rows_the_app_trail_renders(self):
        send = self._live([{"speaker": "spk-3", "text": "numbers look fine", "start": 12}])
        _, _, live = recorder.poll(now_dt=NOW, _send=send, key="k",
                                   meetings_path=self.meetings_path,
                                   seen_path=self.seen_path, log=True)
        self.assertEqual(live, 1)
        rows = [r for r in runlog.entries() if r["workflow"] == "recorder"
                and any(a.startswith("live ") for a in r["actions"])]
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["trigger_message_ids"], ["m1"])
        self.assertIn("live m1 3: numbers look fine", rows[0]["actions"])
        self.assertEqual(1, self.seen()["meetings"]["m1"]["live_count"])
        # delta only: the same segments again produce no second row
        recorder.poll(now_dt=NOW, _send=send, key="k",
                      meetings_path=self.meetings_path,
                      seen_path=self.seen_path, log=True)
        rows2 = [r for r in runlog.entries() if r["workflow"] == "recorder"
                 and any(a.startswith("live ") for a in r["actions"])]
        self.assertEqual(len(rows2), 1)

    def test_live_joining_counts_as_live(self):
        send = self._live([], status="joining")
        _, _, live = recorder.poll(now_dt=NOW, _send=send, key="k",
                                   meetings_path=self.meetings_path,
                                   seen_path=self.seen_path, log=False)
        transcript_calls = [c for c in self.calls if "/transcripts/" in c[1]]
        self.assertEqual((live, len(transcript_calls)), (0, 1))

    def test_suggestion_via_llm_and_ready_note_without(self):
        # configured: model env set, completion returns a question
        os.environ["VEXA_AGENT_LLM_MODEL"] = "test-model"
        self.addCleanup(os.environ.pop, "VEXA_AGENT_LLM_MODEL", None)
        doc = {"choices": [{"message": {"content": " Who owns the rollout? "}}]}
        send = self._live([{"speaker": "a", "text": "t%d" % i, "start": i}
                           for i in range(5)], llm_doc=doc)
        recorder.poll(now_dt=NOW, _send=send, key="k",
                      meetings_path=self.meetings_path,
                      seen_path=self.seen_path, log=True)
        rows = runlog.entries()
        sugg = [a for r in rows for a in r["actions"] if a.startswith("suggestion m1")]
        self.assertEqual(len(sugg), 1)
        self.assertEqual(sugg[0], "suggestion m1: Who owns the rollout?")
        st = self.seen()["meetings"]["m1"]
        self.assertEqual(st["suggested_at"], 5)

        # unconfigured: unreachable LLM url -> one ready-for-follow-up row
        os.environ["VEXA_AGENT_LLM_URL"] = "http://127.0.0.1:1/v1"
        os.environ.pop("VEXA_AGENT_LLM_MODEL", None)
        seen = self.seen()
        seen.pop("llm_model", None)
        recorder.save_seen(seen, self.seen_path)
        st = self.seen()["meetings"]["m1"]
        st["live_count"] = 0
        st["suggested_at"] = 0
        recorder.save_seen(self.seen(), self.seen_path)
        send2 = self._live([{"speaker": "a", "text": "t%d" % i, "start": i}
                            for i in range(5)])
        recorder.poll(now_dt=NOW, _send=send2, key="k",
                      meetings_path=self.meetings_path,
                      seen_path=self.seen_path, log=True)
        ready = [a for r in runlog.entries() for a in r["actions"]
                 if a.startswith("ready-for-follow-up m1")]
        self.assertEqual(len(ready), 1)
        self.assertIn("llm unconfigured", ready[0])

    def test_suggestion_quiet_when_llm_says_ready(self):
        os.environ["VEXA_AGENT_LLM_MODEL"] = "test-model"
        self.addCleanup(os.environ.pop, "VEXA_AGENT_LLM_MODEL", None)
        doc = {"choices": [{"message": {"content": "READY"}}]}
        send = self._live([{"speaker": "a", "text": "t%d" % i, "start": i}
                           for i in range(4)], llm_doc=doc)
        recorder.poll(now_dt=NOW, _send=send, key="k",
                      meetings_path=self.meetings_path,
                      seen_path=self.seen_path, log=False)
        self.assertNotIn("suggested_at", self.seen()["meetings"]["m1"])
        self.assertFalse([a for r in runlog.entries() for a in r["actions"]
                          if a.startswith("suggestion ")])

    # --------------------------------------------------------- secrets

    def test_secret_roundtrip_through_the_vault_store(self):
        import attach
        where = attach.store_password(recorder.KEY_SECRET, "sekret-value")
        self.assertEqual(where, "vault")
        self.assertEqual(recorder.secret(recorder.KEY_SECRET), "sekret-value")
        self.assertEqual(recorder.secret("nope-not-there"), None)

    def test_render_line_matches_the_app_renderer(self):
        self.assertEqual(recorder.render_line({"speaker": "spk-2", "text": "hi"}),
                         "2: hi")
        self.assertEqual(recorder.render_line({"speaker": "", "text": "hi"}),
                         "Unknown: hi")

    def test_meet_code_extraction_matches_the_app_regex(self):
        f = recorder.meet_code
        self.assertEqual(f("https://meet.google.com/abc-defg-hij?pli=1"), "abc-defg-hij")
        self.assertEqual(f("join at meet.google.com/xyz-1234-pqr"), "xyz-1234-pqr")
        self.assertEqual(f("https://zoom.us/j/123"), None)
        self.assertEqual(f(None), None)


if __name__ == "__main__":
    unittest.main()
