"""Tests for learn S5: feed suggester, learned actions, bot-choice learning.

Run: python3 -m pytest tests/test_suggest.py -q
"""
import json
import os
import sys
import tempfile
import threading
import unittest
import unittest.mock
import http.server
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import feed  # noqa: E402
import history  # noqa: E402
import suggest  # noqa: E402

NOW = datetime(2026, 12, 18, 12, 0, 0, tzinfo=timezone.utc)


def iso(dt):
    return dt.isoformat(timespec="seconds")


class EnvTest(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.old = os.environ.get("GMAIL_WF_DATA_DIR")
        os.environ["GMAIL_WF_DATA_DIR"] = self.tmp.name
        self.addCleanup(self._restore)
        os.makedirs(os.path.join(self.tmp.name, "snapshots"))
        os.makedirs(os.path.join(self.tmp.name, "state"))

    def _restore(self):
        if self.old is None:
            os.environ.pop("GMAIL_WF_DATA_DIR", None)
        else:
            os.environ["GMAIL_WF_DATA_DIR"] = self.old

    def snapshot(self, msgs, name="primary-2026-12-18-1200.json"):
        path = os.path.join(self.tmp.name, "snapshots", name)
        with open(path, "w") as f:
            json.dump({"mailbox": "mazin.biviji1@gmail.com",
                       "messages": msgs}, f)
        return path


def msg(mid, subject, sender, labels=(), thread=None):
    return {"id": mid, "subject": subject, "from": sender,
            "labels": list(labels), "thread": thread or mid,
            "date": iso(NOW)}


class MailCandidatesTest(EnvTest):

    def test_action_worthy_filter_and_ids(self):
        msgs = [msg("m1", "Statement of account for December",
                    "SBI <enq@camsonline.com>"),
                msg("m2", "Weekly digest", "news@letters.example")]
        cards = suggest.mail_candidates(msgs, events=[], signals_doc={})
        self.assertEqual([c["id"] for c in cards], ["mail:m1"])

    def test_important_label_counts(self):
        cards = suggest.mail_candidates(
            [msg("m1", "Totally neutral subject", "a@x.com",
                 labels=["IMPORTANT"])], events=[], signals_doc={})
        self.assertEqual(len(cards), 1)
        self.assertGreaterEqual(cards[0]["importance"], 0.4)

    def test_sender_history_weights_and_evidence(self):
        events = [{"ts": iso(NOW), "type": "approve", "entity": "sbi@x.com"},
                  {"ts": iso(NOW), "type": "like", "entity": "sbi@x.com"},
                  {"ts": iso(NOW), "type": "approve", "entity": "sbi@x.com"}]
        cards = suggest.mail_candidates(
            [msg("m1", "statement march", "SBI <SBI@X.COM>")],
            events=events, signals_doc={})
        self.assertIn("3 approvals", cards[0]["evidence"])
        plain = suggest.mail_candidates(
            [msg("m1", "statement march", "new@x.com")],
            events=[], signals_doc={})
        self.assertGreater(cards[0]["importance"], plain[0]["importance"])

    def test_thread_buzz_boost(self):
        solo = suggest.mail_candidates(
            [msg("a", "invoice due", "b@x.com")], events=[], signals_doc={})
        buzz = suggest.mail_candidates(
            [msg("a", "invoice due", "b@x.com", thread="t1"),
             msg("b", "Re: invoice due", "c@x.com", thread="t1")],
            events=[], signals_doc={})
        self.assertGreater(buzz[0]["importance"], solo[0]["importance"])

    def test_signal_and_prompt_boost(self):
        sig = {"entities": {"liked@x.com": {"score": 1.0},
                            "ditched@x.com": {"score": -1.0}}}
        cards = suggest.mail_candidates(
            [msg("1", "statement a", "Liked <liked@x.com>"),
             msg("2", "statement b", "Ditched <ditched@x.com>")],
            events=[], signals_doc=sig)
        by = {c["meta"]["sender"]: c["importance"] for c in cards}
        self.assertGreater(by["liked@x.com"], by["ditched@x.com"])
        boosted = suggest.mail_candidates(
            [msg("3", "statement c", "p@x.com")], events=[],
            signals_doc={}, prompt_ents={"p@x.com": 1.0})
        self.assertAlmostEqual(boosted[0]["importance"], 0.40, places=3)

    def test_card_word_caps(self):
        cards = suggest.mail_candidates(
            [msg("m1", "statement " + " ".join(["word"] * 30), "x@y.com")],
            events=[], signals_doc={})
        self.assertEqual(len(cards), 1)
        self.assertLessEqual(len(cards[0]["title"].split()), 12)
        self.assertLessEqual(len(cards[0]["evidence"].split()), 8)

    def test_no_snapshot_no_cards(self):
        self.assertEqual(suggest.mail_candidates([], events=[],
                                                 signals_doc={}), [])


class MeetingCandidatesTest(EnvTest):

    def setUp(self):
        super().setUp()
        self.meetings = {"m1": {"title": "Vendor sync", "start": None,
                                "attendees": ["a@x.com"], "status": "draft"},
                         "m2": {"title": "Board review",
                                "start": iso(NOW + timedelta(hours=6)),
                                "attendees": [], "notes": "ask about Q1"},
                         "m3": {"title": "Kickoff",
                                "start": iso(NOW - timedelta(days=2)),
                                "status": "approved",
                                "source_msg_id": "msg9"},
                         "m4": {"title": "No link meet",
                                "start": iso(NOW + timedelta(minutes=30)),
                                "location": "phone only"}}

    def test_prep_future_with_notes(self):
        cards = {c["id"]: c for c in
                 suggest.meeting_candidates_core(self.meetings, {}, NOW)}
        prep = cards["meet:prep:m2"]
        self.assertIn("Prep", prep["title"])
        self.assertEqual(prep["meta"]["notes"], True)
        self.assertIn("notes attached", prep["evidence"])

    def test_recap_past_counts_actions(self):
        acted = {"m3": [{"type": "meeting_action"}]}
        cards = {c["id"]: c for c in
                 suggest.meeting_candidates_core(self.meetings, acted, NOW)}
        recap = cards["meet:recap:m3"]
        self.assertEqual(recap["meta"]["actions"], 1)
        self.assertLess(recap["importance"], 0.8)

    def test_draft_without_start(self):
        cards = {c["id"]: c for c in
                 suggest.meeting_candidates_core(self.meetings, {}, NOW)}
        self.assertEqual(cards["meet:draft:m1"]["importance"], 0.4)

    def test_state_wrapper_uses_history(self):
        history.log("meeting_action", "m3", actor="mazin", ts=iso(NOW))
        cards = suggest.meeting_candidates({"meetings": self.meetings},
                                           now=NOW)
        ids = {c["id"] for c in cards}
        self.assertIn("meet:recap:m3", ids)


class VexaTest(EnvTest):

    def test_window_and_meet_link(self):
        meetings = {"soon": {"title": "Sync", "start": iso(NOW + timedelta(minutes=45)),
                             "location": "https://meet.google.com/abc-defg-hij"},
                    "later": {"title": "Later", "start": iso(NOW + timedelta(hours=5)),
                              "location": "https://meet.google.com/x"},
                    "nolink": {"title": "NoLink", "start": iso(NOW + timedelta(minutes=30)),
                               "location": "in person"}}
        cards = suggest.vexa_candidates(meetings, now=NOW)
        self.assertEqual([c["id"] for c in cards], ["meet:record:soon"])
        self.assertEqual(cards[0]["kind"], "record")
        self.assertTrue(cards[0]["title"].startswith("Record & follow up:"))
        self.assertTrue(cards[0]["meta"]["steps"])     # S3: the offered steps ride the card
        self.assertIn("records call", cards[0]["evidence"])
        self.assertEqual(cards[0]["meta"]["link"],
                         "https://meet.google.com/abc-defg-hij")

    def test_dispatch_posts_to_gateway(self):
        seen = {}

        class H(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                seen["path"] = self.path
                seen["key"] = self.headers.get("X-API-Key")
                body = self.rfile.read(int(self.headers["Content-Length"]))
                seen["body"] = json.loads(body)
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"{}")

            def log_message(self, *a):
                pass

        srv = http.server.HTTPServer(("127.0.0.1", 0), H)
        port = srv.server_address[1]
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        self.addCleanup(srv.shutdown)
        res = suggest.vexa_dispatch("https://meet.google.com/abc-defg-hij",
                                    "m1", gateway="http://127.0.0.1:%d" % port,
                                    key="k")
        self.assertTrue(res["ok"])
        self.assertEqual(res["native_id"], "abc-defg-hij")
        self.assertEqual(seen["body"]["bot_name"], "Hermes")
        self.assertEqual(seen["body"]["platform"], "google_meet")

    def test_dispatch_best_effort_on_dead_gateway(self):
        res = suggest.vexa_dispatch("https://meet.google.com/abc-defg-hij",
                                    "m1", gateway="http://127.0.0.1:1",
                                    key="k", timeout=2)
        self.assertFalse(res["ok"])
        self.assertIn("error", res)

    def test_dispatch_without_key(self):
        res = suggest.vexa_dispatch("https://meet.google.com/abc", "m1", key="")
        self.assertFalse(res["ok"])


class BotChoiceTest(EnvTest):

    def test_default_until_pattern(self):
        self.assertEqual(suggest.choose_bot("mail", events=[]), "hermes")
        for _ in range(2):
            suggest.learn_bot_choice("mail", "nova", path=None)
        self.assertEqual(suggest.choose_bot("mail"), "hermes")  # 2 < 3

    def test_majority_flips_auto_selection(self):
        for _ in range(3):
            suggest.learn_bot_choice("reply", "nova")
        suggest.learn_bot_choice("reply", "hermes")
        self.assertEqual(suggest.choose_bot("reply"), "nova")

    def test_split_keeps_default(self):
        for bot in ("nova", "nova", "hermes", "hermes"):
            suggest.learn_bot_choice("notify", bot)
        self.assertEqual(suggest.choose_bot("notify"), "hermes")

    def test_choice_events_recorded(self):
        rec = suggest.learn_bot_choice("record", "hermes")
        self.assertEqual(rec["type"], "bot_choice")
        self.assertEqual(rec["meta"]["bot"], "hermes")
        self.assertEqual(history.events()[-1]["type"], "bot_choice")


class FeedPersistTest(EnvTest):

    def cards(self):
        return [
            {"id": "a", "kind": "mail", "title": "A", "evidence": "e",
             "importance": 0.9, "bot": "hermes", "meta": {}},
            {"id": "b", "kind": "meeting", "title": "B", "evidence": "e",
             "importance": 0.5, "bot": "hermes", "meta": {}},
        ]

    def test_persist_and_emit(self):
        top = suggest.rank_into_feed(self.cards())
        self.assertEqual([c["id"] for c in top], ["a", "b"])
        with open(os.path.join(self.tmp.name, "state", "feed.json")) as f:
            stored = json.load(f)
        self.assertEqual([c["id"] for c in stored["feed"]], ["a", "b"])
        evs = [e for e in history.events() if e["type"] == "feed"]
        self.assertEqual(len(evs), 1)
        self.assertEqual(evs[0]["meta"]["added"], ["a", "b"])
        self.assertEqual(evs[0]["meta"]["dropped"], [])

    def test_id_stable_rerun_no_event(self):
        suggest.rank_into_feed(self.cards())
        suggest.rank_into_feed(self.cards())  # identical -> no churn
        self.assertEqual(
            len([e for e in history.events() if e["type"] == "feed"]), 1)

    def test_displacement_only(self):
        suggest.rank_into_feed(self.cards())
        newcomer = {"id": "c", "kind": "mail", "title": "C", "evidence": "e",
                    "importance": 0.7, "bot": "hermes", "meta": {}}
        top = suggest.rank_into_feed(self.cards() + [newcomer])
        self.assertEqual([c["id"] for c in top], ["a", "c", "b"])
        evs = [e for e in history.events() if e["type"] == "feed"]
        self.assertEqual(evs[-1]["meta"]["added"], ["c"])
        self.assertEqual(evs[-1]["meta"]["dropped"], [])


class DedupeTest(EnvTest):
    """S6: near-duplicate collapse (thread+sender+kind == one card)."""

    def test_same_thread_sender_kind_collapses(self):
        msgs = [msg("m1", "amazon.com: Sign-in", "Amazon <a@x.com>",
                    thread="t1"),
                msg("m2", "Re: amazon.com: Sign-in", "Amazon <a@x.com>",
                    thread="t1"),
                msg("m3", "amazon.com: Sign-in", "amazon <A@x.com>",
                    thread="t1")]
        cards = suggest.mail_candidates(msgs, events=[], signals_doc={})
        self.assertEqual([c["id"] for c in cards], ["mail:m3"])  # newest wins
        self.assertEqual(cards[0]["meta"]["similar"], 3)
        self.assertEqual(cards[0]["meta"]["thread"], "t1")
        self.assertEqual(cards[0]["evidence"], "thread has 3 new messages")

    def test_group_importance_takes_strongest_label(self):
        plain = msg("old", "statement a", "s@x.com", thread="t1")
        hot = msg("new", "Re: statement a", "s@x.com", thread="t1",
                  labels=["IMPORTANT"])
        hot["date"] = iso(NOW + timedelta(minutes=1))  # strictly newest
        cards = suggest.mail_candidates([plain, hot], events=[],
                                        signals_doc={})
        self.assertEqual([c["id"] for c in cards], ["mail:new"])
        self.assertGreaterEqual(cards[0]["importance"], 0.4)

    def test_different_threads_stay_separate(self):
        msgs = [msg("a", "sign-in alert", "a@x.com", thread="t1"),
                msg("b", "sign-in alert", "a@x.com", thread="t2")]
        cards = suggest.mail_candidates(msgs, events=[], signals_doc={})
        self.assertEqual([c["id"] for c in cards], ["mail:a", "mail:b"])
        for c in cards:
            self.assertNotIn("similar", c["meta"])

    def test_same_thread_different_kinds_stay_separate(self):
        msgs = [msg("a", "invoice due", "b@x.com", thread="t1"),
                msg("c", "statement enclosed", "b@x.com", thread="t1")]
        cards = suggest.mail_candidates(msgs, events=[], signals_doc={})
        self.assertEqual({c["id"] for c in cards}, {"mail:a", "mail:c"})

    def test_rank_supersedes_stored_lookalikes(self):
        dup = lambda cid: {"id": cid, "kind": "mail", "title": "Sign-in",
                           "evidence": "e", "importance": 0.55,
                           "bot": "hermes",
                           "meta": {"sender": "a@x.com", "thread": "t1"}}
        feed.save_feed([dup("mail:o1"), dup("mail:o2"), dup("mail:o3")])
        collapsed = dup("mail:o3")          # newest of the group, re-proposed
        newcomer = {"id": "z", "kind": "mail", "title": "Z", "evidence": "e",
                    "importance": 0.7, "bot": "hermes", "meta": {}}
        top = suggest.rank_into_feed([collapsed, newcomer])
        self.assertEqual([c["id"] for c in top], ["z", "mail:o3"])
        groups = [suggest.card_group(c) for c in top]
        self.assertEqual(groups.count(("mail", "a@x.com", "t1")), 1)
        evs = [e for e in history.events() if e["type"] == "feed"]
        self.assertEqual(evs[-1]["meta"]["dropped"], ["mail:o1", "mail:o2"])

    def test_legacy_cards_without_thread_supersede_by_title(self):
        legacy = {"id": "mail:o1", "kind": "mail", "title": "amazon.com: Sign-in",
                  "evidence": "e", "importance": 0.55, "bot": "hermes",
                  "meta": {"sender": "a@x.com"}}       # pre-S6: no thread
        newest = dict(legacy, id="mail:o2", meta={"sender": "a@x.com",
                                                  "thread": "t1"})
        feed.save_feed([legacy])
        top = suggest.rank_into_feed([newest])
        self.assertEqual([c["id"] for c in top], ["mail:o2"])  # o1 superseded
        evs = [e for e in history.events() if e["type"] == "feed"]
        self.assertEqual(evs[-1]["meta"]["dropped"], ["mail:o1"])

    def test_cards_without_thread_never_supersede(self):
        card = {"id": "a", "kind": "meeting", "title": "A", "evidence": "e",
                "importance": 0.9, "bot": "hermes", "meta": {}}
        suggest.rank_into_feed([card])
        top = suggest.rank_into_feed([dict(card, importance=0.5)])
        self.assertEqual([c["id"] for c in top], ["a"])


class RunEndToEnd(EnvTest):

    def test_dry_run_writes_nothing(self):
        self.snapshot([msg("m1", "statement march", "sbi@x.com")])
        top, dispatched = suggest.run(dry_run=True, now=NOW)
        self.assertTrue(top)
        self.assertEqual(dispatched, [])
        self.assertFalse(os.path.exists(
            os.path.join(self.tmp.name, "state", "feed.json")))
        self.assertEqual(history.events(), [])

    def test_full_run_persists_and_is_idempotent(self):
        self.snapshot([msg("m1", "invoice overdue", "billing@x.com")])
        state = {"meetings": {"m2": {"title": "Sync",
                                     "start": iso(NOW + timedelta(minutes=30)),
                                     "location": "https://meet.google.com/a-b-c",
                                     "attendees": []}}}
        with unittest.mock.patch.object(
                suggest, "vexa_key", lambda: "test-key"), \
             unittest.mock.patch.object(
                suggest, "vexa_dispatch",
                lambda link, mid, **kw: {"ok": True, "native_id": "a-b-c"}):
            top1, disp = suggest.run(now=NOW, meetings_state=state)
        self.assertEqual(disp, [{"ok": True, "native_id": "a-b-c",
                                 "meeting_id": "m2"}])
        with unittest.mock.patch.object(suggest, "vexa_key", lambda: "t"), \
             unittest.mock.patch.object(
                suggest, "vexa_dispatch",
                lambda link, mid, **kw: {"ok": True, "native_id": "a-b-c"}):
            top2, _ = suggest.run(now=NOW, meetings_state=state)
        self.assertEqual([c["id"] for c in top1], [c["id"] for c in top2])
        types = {e["type"] for e in history.events()}
        self.assertIn("feed", types)
        self.assertIn("run", types)  # the vexa dispatch, on the record


if __name__ == "__main__":
    unittest.main()
