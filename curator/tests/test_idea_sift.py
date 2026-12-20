#!/usr/bin/env python3
"""Tests for the total-sift idea composer (ideas-total-sift S1)."""
import json
import os
import sqlite3
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import chat_ideas  # noqa: E402
import feed  # noqa: E402
import idea_sift  # noqa: E402


NOW = 1_800_000_000.0
ROWS = [
    ("s1", "telegram", "user", "check the deploy status please", NOW - 3 * 86400),
    ("s1", "telegram", "assistant", "done, deployed and verified", NOW - 3 * 86400 + 60),
    ("s2", "local", "user", "can you summarize the logs? summary again", NOW - 86400),
    ("s2", "local", "assistant", "all done and shipped", NOW - 86400 + 30),
]


class MineTest(unittest.TestCase):
    def test_mine_finds_asks_done_and_decays(self):
        ev = idea_sift.mine(ROWS, NOW, feedback={"events": []})
        verbs = [a["verb"] for a in ev["asks"]]
        self.assertIn("check", verbs)
        self.assertTrue(any("deploy" in d["theme"] or "done" in d["snip"]
                            for d in ev["done"]))
        self.assertLessEqual(len(ev["done"]), 4)

    def test_affinity_from_feedback_events(self):
        fb = {"events": [
            {"action": "heart", "topic": "meetings", "id": "setup:vexa"},
            {"action": "discuss", "topic": "engineering", "id": "x"}]}
        ev = idea_sift.mine([], NOW, feedback=fb)
        topics = {a["topic"]: a["score"] for a in ev["affinity"]}
        self.assertGreater(topics.get("meetings", 0), topics.get("engineering", 0))

    def test_untried_excludes_interacted(self):
        fb = {"events": [{"action": "heart", "topic": "t", "id": "starter:bot"}]}
        ev = idea_sift.mine(ROWS, NOW, feedback=fb)
        self.assertNotIn("bot", [u["feature"] for u in ev["untried"]])


class PromptTest(unittest.TestCase):
    def test_composer_prompt_has_bans_and_features(self):
        ev = idea_sift.mine(ROWS, NOW, feedback={"events": []})
        text = idea_sift.composer_user_prompt(ev)
        self.assertIn("NEVER status cards", text)
        self.assertIn("scheduled-task", text)
        self.assertIn("No two cards share a feature tag", text)
        self.assertIn("at least 1 proactive", text)
        self.assertIn("between 5 and 10", text)


class ParseTest(unittest.TestCase):
    EV = {"asks": [], "done": [], "untried": [], "affinity": [], "top_terms": []}

    def test_parse_tolerant(self):
        raw = ("```json\n["
               '{"title":"T1","feature":"bot","body":"b","evidence":"e","action":"a"},'
               '{"title":"T2","feature":"nope","body":"b"},'          # bad feature
               '{"title":"T1 again","feature":"bot","body":"dup"},'   # same feature ok now
               '{"title":"T1","feature":"space"}]'                    # dup title slug
               "\n```")
        cards = idea_sift.parse_cards(raw, self.EV)
        self.assertEqual([c["title"] for c in cards], ["T1", "T1 again"])

    def test_parse_clips_and_fill(self):
        raw = json.dumps([{"title": "x" * 99, "feature": "bot",
                           "body": "y" * 300}])
        (card,) = idea_sift.parse_cards(raw, self.EV)
        self.assertLessEqual(len(card["title"]), idea_sift.CARD_MAX["title"])
        self.assertTrue(card["action"])  # filled from feature

    def test_parse_empty_raises(self):
        with self.assertRaises(ValueError):
            idea_sift.parse_cards("[]", self.EV)


class RunLifecycle(unittest.TestCase):
    """Ledger: engaged retires+double-downs, seen-idle rotates, else idle."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        os.makedirs(os.path.join(self.tmp.name, "state"))
        os.makedirs(os.path.join(self.tmp.name, "console"))
        patcher = mock.patch.dict(os.environ,
                                  {"GMAIL_WF_DATA_DIR": self.tmp.name})
        patcher.start()
        self.addCleanup(patcher.stop)

    def _prev_state(self, cards):
        ledger = {"sift:%s" % idea_sift.card_slug(c["title"]):
                  {"cycles": 1, "seen": 0, "engaged": False} for c in cards}
        idea_sift._atomic_write(idea_sift.store_path(), {
            "generated": "2026-12-19T00:00:00+00:00", "mode": "brain",
            "cursor": 100.0, "cards": cards, "ledger": ledger,
            "evidence": {"asks": [], "done": [], "untried": [],
                         "affinity": [], "top_terms": []}})

    def test_idle_when_nothing_changed(self):
        card = {"title": "Watch deploys", "kind": "tactical", "feature": "watcher",
                "body": "b", "evidence": "e", "action": "a"}
        self._prev_state([card])
        calls = []
        with mock.patch.object(idea_sift, "compose",
                               lambda *a, **k: calls.append(1) or []):
            doc = idea_sift.run(now=200.0, rows=[(100.0, "user", "old", "watcher")])
        self.assertFalse(doc["changed"])
        self.assertEqual(doc["mode"], "idle")
        self.assertEqual([c["title"] for c in doc["cards"]], ["Watch deploys"])
        self.assertEqual(doc["ledger"]["sift:watch-deploys"]["cycles"], 2)
        self.assertEqual(calls, [])            # brain call skipped

    def test_engaged_card_retires_and_doubles_down(self):
        card = {"title": "Triage inbox", "kind": "tactical", "feature": "watcher",
                "body": "b", "evidence": "e", "action": "a"}
        self._prev_state([card])
        idea_sift._atomic_write(
            idea_sift.paths.under("console", "feed_feedback.json"),
            {"hearted": [], "deleted": [], "updated": "", "events": [
                {"id": "sift:triage-inbox", "kind": "idea", "topic": "watcher",
                 "action": "action", "ts": "2026-12-19T01:00:00+00:00"}]})
        with mock.patch.object(idea_sift, "compose", lambda *a, **k: []):
            doc = idea_sift.run(now=200.0, rows=[(100.0, "user", "x", "watcher")])
        titles = [c["title"] for c in doc["cards"]]
        self.assertNotIn("Triage inbox", titles)      # retired
        self.assertEqual(doc["evidence"]["double_down"],
                         [{"title": "Triage inbox", "feature": "watcher"}])

    def test_seen_not_engaged_rotates(self):
        card = {"title": "Old idea", "kind": "tactical", "feature": "bot",
                "body": "b", "evidence": "e", "action": "a"}
        self._prev_state([card])
        idea_sift._atomic_write(
            idea_sift.paths.under("console", "feed_feedback.json"),
            {"hearted": [], "deleted": [], "updated": "", "events": [
                {"id": "sift:old-idea", "kind": "idea", "topic": "bot",
                 "action": "seen", "ts": "t"},
                {"id": "sift:old-idea", "kind": "idea", "topic": "bot",
                 "action": "seen", "ts": "t"}]})
        with mock.patch.object(idea_sift, "compose", lambda *a, **k: []):
            doc = idea_sift.run(now=200.0, rows=[(100.0, "user", "x", "bot")])
        self.assertEqual([c["title"] for c in doc["cards"]], [])  # rotated, no new evidence


class FeedbackSeenTest(unittest.TestCase):
    def test_record_feedback_accepts_seen(self):
        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch.dict(os.environ, {"GMAIL_WF_DATA_DIR": tmp}):
            os.makedirs(os.path.join(tmp, "console"))
            feed.record_feedback("sift:x", "seen", "idea", "ideas")
            doc = json.loads((Path(tmp) / "console" / "feed_feedback.json").read_text())
            self.assertEqual(doc["events"][-1]["action"], "seen")


class ChatDeltaTest(unittest.TestCase):
    def test_unchanged_session_not_rescanned(self):
        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / "h.db"
            con = sqlite3.connect(db)
            now = time.time()
            con.executescript("""
                CREATE TABLE sessions(id INTEGER PRIMARY KEY, source TEXT,
                    chat_type TEXT, user_id TEXT, session_key TEXT,
                    started_at REAL, message_count INTEGER);
                CREATE TABLE messages(id INTEGER PRIMARY KEY, session_id INTEGER,
                    role TEXT, content TEXT, timestamp REAL, active INTEGER);
                CREATE TABLE user_profiles(user_id TEXT PRIMARY KEY,
                    telegram_chat_id TEXT, telegram_username TEXT,
                    display_name TEXT);
                INSERT INTO user_profiles VALUES('u1','111','u','User');
                INSERT INTO sessions VALUES(1,'telegram','dm','u1','k1',%f,2);
                INSERT INTO messages VALUES(1,1,'user','check the logs twice please',%f,1);
                INSERT INTO messages VALUES(2,1,'assistant','ok',%f,1);
            """ % (now - 3 * 86400, now - 3 * 86400, now - 3 * 86400 + 60))
            con.commit()
            con.close()
            os.makedirs(os.path.join(tmp, "state"))
            with mock.patch.dict(os.environ, {"GMAIL_WF_DATA_DIR": tmp}):
                first = chat_ideas.run_scan(db_path=str(db), now=now)
                n_first = len(first["candidates"])
                self.assertGreaterEqual(n_first, 1)
                self.assertAlmostEqual(first["session_ts"]["1"], now - 3 * 86400 + 60, places=5)
                # no new messages -> nothing rescanned, pool unchanged
                second = chat_ideas.run_scan(db_path=str(db), now=now)
                self.assertEqual(len(second["candidates"]), n_first)
                self.assertEqual(second["seen"], first["seen"])
                # new message lands -> session becomes dirty again
                con = sqlite3.connect(db)
                con.execute("INSERT INTO messages VALUES(3,1,'user','and deploy the watcher too',%f,1)" % now)
                con.commit()
                con.close()
                third = chat_ideas.run_scan(db_path=str(db), now=now + 1)
                self.assertAlmostEqual(third["session_ts"]["1"], now, places=5)


class FallbackTest(unittest.TestCase):
    def test_fallback_cards_well_formed(self):
        ev = {"asks": [{"verb": "check", "score": 2.0, "object": "deploys"}],
              "done": [{"theme": "refactor", "day": "Dec 19", "snip": "s"}],
              "untried": [{"feature": "space", "matched": "", "title": "Space"}],
              "affinity": [{"topic": "meetings", "score": 3.0}],
              "top_terms": []}
        cards = idea_sift.fallback_cards(ev)
        self.assertTrue(1 <= len(cards) <= idea_sift.CARD_RANGE[1])
        for c in cards:
            self.assertIn(c["feature"], idea_sift.FEATURES)
            self.assertTrue(c["title"] and c["action"])


class FeedCardsTest(unittest.TestCase):
    def test_shape_and_dedupe(self):
        cards = [{"title": "T", "body": "b", "feature": "bot",
                  "evidence": "e", "action": "a"}] * 2
        out = idea_sift.to_feed_cards(cards)
        self.assertEqual(len(out), 1)
        c = out[0]
        self.assertEqual(c["id"], "sift:t")     # identity from the title now
        self.assertEqual(c["icon"], idea_sift.FEATURE_ICON["bot"])
        self.assertEqual(c["kind"], "idea")
        self.assertTrue(c["sift"])
        self.assertLessEqual(c["importance"], 0.84)
        self.assertEqual(c["discuss_prompt"], "a")


class SnapshotIntegration(unittest.TestCase):
    CFG = dict(kind="idea", topic="maintenance", title="t", body="b",
               reason="r", timestamp="2026-12-20T00:00:00+00:00",
               importance=0.5, discuss_prompt="d")

    def _snap(self, sift, tmp):
        cdir = os.path.join(tmp, "console")
        sdir = os.path.join(tmp, "state")
        os.makedirs(cdir, exist_ok=True)
        os.makedirs(sdir, exist_ok=True)
        if sift is not None:
            with open(os.path.join(sdir, "idea_sift.json"), "w") as f:
                json.dump({"cards": [{"title": "Sift card", "body": "b",
                                      "feature": "bot", "evidence": "e",
                                      "action": "do it"}]}, f)
        with open(os.path.join(sdir, "chat_candidates.json"), "w") as f:
            json.dump({"candidates": [dict(self.CFG, id="chat:1:2",
                                           **{"class": "ask"})]}, f)
        doc = feed.build_feed_snapshot(console_dir=cdir, state_dir=sdir)
        items = doc["items"]
        ids = [i["id"] for i in items]
        kinds = [i["kind"] for i in items]
        return ids, kinds

    def test_sift_present_suppresses_chat_cards(self):
        with mock.patch.dict(os.environ, {"GMAIL_WF_DATA_DIR": ""}):
            ids, kinds = self._snap(True, self.tmp)
        self.assertIn("sift:sift-card", ids)   # id = slug of the card title
        self.assertNotIn("chat", kinds)

    def test_no_sift_keeps_chat_cards(self):
        with mock.patch.dict(os.environ, {"GMAIL_WF_DATA_DIR": ""}):
            ids, kinds = self._snap(None, self.tmp)
        self.assertNotIn("sift:bot", ids)
        self.assertIn("chat", kinds)

    def setUp(self):
        import tempfile
        self.tmp = tempfile.mkdtemp(prefix="sift-test-")


if __name__ == "__main__":
    unittest.main()
