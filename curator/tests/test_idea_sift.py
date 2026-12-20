#!/usr/bin/env python3
"""Tests for the total-sift idea composer (ideas-total-sift S1)."""
import json
import os
import sys
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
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
        self.assertIn("2 proactive", text)


class ParseTest(unittest.TestCase):
    EV = {"asks": [], "done": [], "untried": [], "affinity": [], "top_terms": []}

    def test_parse_tolerant(self):
        raw = ("```json\n[" 
               '{"title":"T1","feature":"bot","body":"b","evidence":"e","action":"a"},'
               '{"title":"T2","feature":"nope","body":"b"},'          # bad feature
               '{"title":"T3","feature":"bot","body":"dup"},'          # dup feature
               '{"title":"","feature":"space"}]'                       # no title
               "\n```")
        cards = idea_sift.parse_cards(raw, self.EV)
        self.assertEqual([c["feature"] for c in cards], ["bot"])
        self.assertEqual(cards[0]["title"], "T1")

    def test_parse_clips_and_fill(self):
        raw = json.dumps([{"title": "x" * 99, "feature": "bot",
                           "body": "y" * 300}])
        (card,) = idea_sift.parse_cards(raw, self.EV)
        self.assertLessEqual(len(card["title"]), idea_sift.CARD_MAX["title"])
        self.assertTrue(card["action"])  # filled from feature

    def test_parse_empty_raises(self):
        with self.assertRaises(ValueError):
            idea_sift.parse_cards("[]", self.EV)


class FallbackTest(unittest.TestCase):
    def test_fallback_cards_well_formed(self):
        ev = {"asks": [{"verb": "check", "score": 2.0, "object": "deploys"}],
              "done": [{"theme": "refactor", "day": "Dec 19", "snip": "s"}],
              "untried": [{"feature": "space", "matched": "", "title": "Space"}],
              "affinity": [{"topic": "meetings", "score": 3.0}],
              "top_terms": []}
        cards = idea_sift.fallback_cards(ev)
        self.assertTrue(1 <= len(cards) <= idea_sift.N_CARDS)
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
        self.assertEqual(c["id"], "sift:bot")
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
        self.assertIn("sift:bot", ids)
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
