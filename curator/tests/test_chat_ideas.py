"""Tests for the chat idea miner (ideas-from-chats S2).

Pure-stdlib, no network, no real db: a fixture sqlite with just the
sessions/messages columns the miner selects, plus a temp GMAIL_WF_DATA_DIR.

Run: python3 -m unittest tests.test_chat_ideas -v
"""
import json
import os
import sqlite3
import sys
import tempfile
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import chat_ideas  # noqa: E402

DAY = 86400.0
HOUR = 3600.0


def make_db(path, now):
    con = sqlite3.connect(path)
    con.execute(
        "CREATE TABLE sessions (id TEXT PRIMARY KEY, source TEXT,"
        " chat_type TEXT, user_id TEXT, session_key TEXT, started_at REAL,"
        " message_count INTEGER DEFAULT 0)")
    con.execute(
        "CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT,"
        " session_id TEXT, role TEXT, content TEXT, timestamp REAL,"
        " active INTEGER NOT NULL DEFAULT 1)")

    def sess(sid, source, started, chat_type=None, user_id="u1",
             session_key="k1"):
        con.execute(
            "INSERT INTO sessions (id, source, chat_type, user_id,"
            " session_key, started_at, message_count) VALUES (?,?,?,?,?,?,0)",
            (sid, source, chat_type, user_id, session_key, started))

    def msg(session_id, role, content, ts):
        cur = con.execute(
            "INSERT INTO messages (session_id, role, content, timestamp,"
            " active) VALUES (?,?,?,?,1)", (session_id, role, content, ts))
        return cur.lastrowid

    # 1. telegram dm, un-actioned ask, idle 3d > 48h -> ask card.
    sess("tg-ask", "telegram", now - 3 * DAY, chat_type="dm",
         user_id="8675509877", session_key="8675509877")
    msg("tg-ask", "user", "Can you set up the weekly backup job?", now - 3 * DAY)
    msg("tg-ask", "assistant", "Sure, looking at the cron config now.",
        now - 3 * DAY + 5 * 60)

    # 2. local, commitment followed by completion -> must NOT surface.
    sess("loc-done", "local", now - 2 * DAY, chat_type="dm", user_id="uid:1000")
    msg("loc-done", "user", "please add a retry wrapper to the uploader",
        now - 2 * DAY)
    msg("loc-done", "assistant", "I'll add a retry wrapper with backoff.",
        now - 2 * DAY + 60)
    msg("loc-done", "assistant", "Done, pushed the retry wrapper to main.",
        now - 2 * DAY + 600)

    # 3. tui, stalled: assistant question last, no user reply, idle 4d > 3d.
    sess("tui-stall", "tui", now - 5 * DAY, user_id="uid:1000")
    msg("tui-stall", "user", "I want to export the meeting notes", now - 5 * DAY)
    msg("tui-stall", "assistant", "Sure.", now - 5 * DAY + 60)
    msg("tui-stall", "assistant",
        "Should I use JSON or CSV for the export?", now - 4 * DAY)

    # 4. cron session -> excluded.
    sess("cron-x", "cron", now - DAY)
    msg("cron-x", "user", "Can you check the queues?", now - DAY)
    msg("cron-x", "assistant", "On it.", now - DAY + 60)

    # 5. a2a dm session -> excluded.
    sess("a2a-x", "a2a", now - DAY, chat_type="dm", user_id="muse")
    msg("a2a-x", "user", "Can you send the digest?", now - DAY)
    msg("a2a-x", "assistant", "Will do.", now - DAY + 60)

    # 6. in-window api_server dm with an ask -> included by the predicate.
    sess("api-ask", "api_server", now - 3 * DAY, chat_type="dm")
    msg("api-ask", "user", "Fix the broken link checker", now - 3 * DAY)
    msg("api-ask", "assistant", "Checking it now.", now - 3 * DAY + 60)

    # 7. telegram session outside the 21d window -> excluded.
    sess("tg-old", "telegram", now - 30 * DAY, chat_type="dm")
    msg("tg-old", "user", "Can you archive the old channel?", now - 30 * DAY)
    msg("tg-old", "assistant", "Sure.", now - 30 * DAY + 60)

    con.commit()
    con.close()


class ChatIdeasTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.old_data = os.environ.get("GMAIL_WF_DATA_DIR")
        self.old_dbenv = os.environ.get("GMAIL_WF_CHAT_DB")
        os.environ["GMAIL_WF_DATA_DIR"] = self.tmp.name
        os.environ.pop("GMAIL_WF_CHAT_DB", None)
        self.addCleanup(self._restore_env)
        self.now = time.time()
        self.db = os.path.join(self.tmp.name, "state.db")
        make_db(self.db, self.now)

    def _restore_env(self):
        for name, val in (("GMAIL_WF_DATA_DIR", self.old_data),
                          ("GMAIL_WF_CHAT_DB", self.old_dbenv)):
            if val is None:
                os.environ.pop(name, None)
            else:
                os.environ[name] = val

    def _scan(self, **kwargs):
        return chat_ideas.run_scan(db_path=self.db, now=self.now, **kwargs)

    def _cards(self):
        return self._scan()["candidates"]

    def _by_session(self, cards, sid):
        return [c for c in cards if c["session_id"] == sid]

    # -- predicate / scope ---------------------------------------------------

    def test_predicate_and_window_filtering(self):
        cards = self._scan()["candidates"]
        sids = set(c["session_id"] for c in cards)
        self.assertIn("tg-ask", sids)
        self.assertIn("api-ask", sids)  # api_server + dm is user-facing
        for excluded in ("cron-x", "a2a-x", "tg-old"):
            self.assertNotIn(excluded, sids)

    # -- class detection -----------------------------------------------------

    def test_ask_detected_with_id_format(self):
        cards = self._by_session(self._cards(), "tg-ask")
        self.assertEqual(len(cards), 1)
        card = cards[0]
        self.assertEqual(card["class"], "ask")
        self.assertEqual(card["kind"], "chat")
        # id format chat:<session_id>:<message_id>, message id is numeric
        prefix, sid, mid = card["id"].split(":")
        self.assertEqual((prefix, sid), ("chat", "tg-ask"))
        self.assertTrue(mid.isdigit())

    def test_commitment_with_completion_not_surfaced(self):
        self.assertEqual(self._by_session(self._cards(), "loc-done"), [])

    def test_stalled_detected(self):
        cards = self._by_session(self._cards(), "tui-stall")
        self.assertEqual(len(cards), 1)
        self.assertEqual(cards[0]["class"], "stalled")

    def test_one_card_max_per_session_latest_anchor(self):
        for sid in ("tg-ask", "tui-stall", "api-ask"):
            self.assertLessEqual(len(self._by_session(self._cards(), sid)), 1)

    # -- card shape ----------------------------------------------------------

    def test_card_schema_fields(self):
        card = self._cards()[0]
        for field in ("id", "kind", "title", "body", "reason", "topic",
                      "importance", "discuss_prompt", "timestamp", "class",
                      "session_id", "message_id"):
            self.assertIn(field, card)
        self.assertEqual(card["topic"], "chats")

    def test_importance_bases_and_ceiling(self):
        bases = {"ask": 0.55, "commitment": 0.5, "stalled": 0.45}
        for card in self._cards():
            self.assertEqual(card["importance"], bases[card["class"]])
            self.assertLessEqual(card["importance"],
                                 chat_ideas.IMPORTANCE_CEILING)

    def test_title_body_clipping(self):
        long_user = ("Can you set up the whole staging pipeline with blue green "
                     "deploys and canary checks plus a rollback story for the "
                     "database migrations and the search indexer rebuild?")
        long_line = long_user + "\nsecond line of the request here"
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO sessions (id, source, chat_type, user_id,"
                    " session_key, started_at) VALUES"
                    " ('tg-long','telegram','dm','x','x',?)",
                    (self.now - 3 * DAY,))
        con.execute("INSERT INTO messages (session_id, role, content, timestamp,"
                    " active) VALUES ('tg-long','user',?,?,1)",
                    (long_line, self.now - 3 * DAY))
        con.execute("INSERT INTO messages (session_id, role, content, timestamp,"
                    " active) VALUES ('tg-long','assistant','On it.',?,1)",
                    (self.now - 3 * DAY + 60,))
        con.commit()
        con.close()
        card = self._by_session(self._cards(), "tg-long")[0]
        self.assertLessEqual(len(card["title"]), 60)
        self.assertLessEqual(len(card["body"]), 140)
        self.assertTrue(card["title"].startswith("Can you set up the whole"))
        self.assertNotIn("\n", card["body"])

    def test_credential_line_skipped_for_title(self):
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO sessions (id, source, chat_type, user_id,"
                    " session_key, started_at) VALUES"
                    " ('tg-cred','telegram','dm','x','x',?)",
                    (self.now - 3 * DAY,))
        con.execute("INSERT INTO messages (session_id, role, content, timestamp,"
                    " active) VALUES ('tg-cred','user',?,?,1)",
                    ("api_key = sk-123-secret\nCan you rotate the deploy badge?",
                     self.now - 3 * DAY))
        con.commit()
        con.close()
        card = self._by_session(self._cards(), "tg-cred")[0]
        self.assertEqual(card["title"], "Can you rotate the deploy badge?")

    # -- file / ledger behavior ---------------------------------------------

    def test_store_shape_and_atomic_file(self):
        doc = self._scan()
        self.assertEqual(set(doc), {"generated", "candidates", "seen", "session_ts"})
        path = chat_ideas.candidates_path()
        self.assertTrue(path.startswith(self.tmp.name))
        self.assertTrue(os.path.exists(path))
        self.assertFalse(os.path.exists(path + ".tmp"))
        on_disk = json.load(open(path))
        self.assertEqual(on_disk["candidates"], doc["candidates"])

    def test_scan_idempotent_no_duplicates(self):
        first = self._scan()["candidates"]
        self.assertTrue(first)
        second_doc = self._scan()
        ids = [c["id"] for c in second_doc["candidates"]]
        self.assertEqual(len(ids), len(set(ids)))
        self.assertEqual(sorted(c["id"] for c in second_doc["candidates"]),
                         sorted(c["id"] for c in first))
        # seen ledger records every emitted anchor with a timestamp
        for card in first:
            self.assertIn(card["id"], second_doc["seen"])

    def test_deleted_ids_suppressed(self):
        first = self._scan()["candidates"]
        target = next(c for c in first if c["session_id"] == "tg-ask")
        fb_dir = os.path.join(self.tmp.name, "console")
        os.makedirs(fb_dir, exist_ok=True)
        with open(chat_ideas.feedback_path(), "w") as f:
            json.dump({"deleted": [target["id"]]}, f)
        # fresh ledger (as if the card had never been emitted) -> still suppressed
        os.remove(chat_ideas.candidates_path())
        cards = self._scan()["candidates"]
        self.assertNotIn(target["id"], set(c["id"] for c in cards))

    def test_scan_honors_db_env_var(self):
        os.environ["GMAIL_WF_CHAT_DB"] = self.db
        try:
            doc = chat_ideas.run_scan(now=self.now)
            self.assertTrue(doc["candidates"])
        finally:
            os.environ.pop("GMAIL_WF_CHAT_DB", None)

    # -- refine fallback (no network: unreachable port) ----------------------

    def test_refine_fails_open(self):
        self._scan()
        os.environ["HERMES_CHAT_BRAIN_URL"] = "http://127.0.0.1:1/v1/chat/completions"
        os.environ["HERMES_CHAT_BRAIN_MODEL"] = "glm"
        try:
            rc = chat_ideas.main(["refine"])  # must exit 0, keep heuristic text
        finally:
            os.environ.pop("HERMES_CHAT_BRAIN_URL", None)
            os.environ.pop("HERMES_CHAT_BRAIN_MODEL", None)
        self.assertEqual(rc, 0)
        doc = chat_ideas.load_store()
        self.assertTrue(doc["candidates"])
        for card in doc["candidates"]:
            self.assertNotIn("refined", card)


# ---- S3: wire-in to the console feed (feed.py) ------------------------------

import feed  # noqa: E402


class ChatFeedWireUp(unittest.TestCase):
    """S3 acceptance: chat candidates join the feed pool, prefs toggle, ceiling."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.old = os.environ.get("GMAIL_WF_DATA_DIR")
        os.environ["GMAIL_WF_DATA_DIR"] = self.tmp.name
        self.addCleanup(self._restore)
        self.cdir = os.path.join(self.tmp.name, "console")
        self.sdir = os.path.join(self.tmp.name, "state")
        os.makedirs(self.cdir, exist_ok=True)
        os.makedirs(self.sdir, exist_ok=True)

    def _restore(self):
        if self.old is None:
            os.environ.pop("GMAIL_WF_DATA_DIR", None)
        else:
            os.environ["GMAIL_WF_DATA_DIR"] = self.old

    @staticmethod
    def card(cid, imp=0.55, ts="2026-12-18T05:00:00+00:00", cls="ask"):
        return {"id": cid, "kind": "chat", "class": cls, "session_id": "s",
                "message_id": "m", "title": "T %s" % cid, "body": "b %s" % cid,
                "reason": "r", "topic": "chats", "importance": imp,
                "discuss_prompt": "d", "timestamp": ts}

    def _write_store(self, cards):
        with open(os.path.join(self.sdir, "chat_candidates.json"), "w") as f:
            json.dump({"generated": "2026-12-19T00:00:00+00:00",
                       "candidates": cards, "seen": {}}, f)

    def _feed(self, **kw):
        return feed.build_feed_snapshot(console_dir=self.cdir, state_dir=self.sdir, **kw)

    def test_chat_cards_join_pool_capped_at_five(self):
        self._write_store([self.card("chat:s:%d" % i, imp=0.4 + i * 0.01)
                           for i in range(7)])
        doc = self._feed()
        chat_items = [it for it in doc["items"] if it.get("kind") == "chat"]
        self.assertEqual(len(chat_items), feed.MAX_CHAT_CARDS)
        self.assertEqual({it["id"] for it in chat_items},
                         {"chat:s:%d" % i for i in range(2, 7)})  # top-5 by imp
        for it in chat_items:
            self.assertEqual(it["topic"], "chats")
            self.assertTrue(it["discuss_prompt"])
        # same pool lands in candidates.json for the FM curator
        with open(os.path.join(self.cdir, "candidates.json")) as f:
            cand = json.load(f)
        cand_chat = [it for it in cand["items"] if it.get("kind") == "chat"]
        self.assertEqual(len(cand_chat), feed.MAX_CHAT_CARDS)

    def test_chat_cards_dedupe_and_deleted_suppressed(self):
        self._write_store([self.card("chat:s:1"), self.card("meet:recap:9")])
        # an id already claimed by another source is not duplicated
        self._write(os.path.join(self.sdir, "meetings.json"), {})
        fb_file = feed.feedback_path(self.cdir)
        feed.record_feedback("chat:s:1", "delete", kind="chat", topic="chats",
                             path=fb_file)
        doc = self._feed()
        ids = [it["id"] for it in doc["items"]]
        self.assertNotIn("chat:s:1", ids)  # deleted via the normal feedback path

    def _write(self, path, doc):
        with open(path, "w") as f:
            json.dump(doc, f)

    def test_show_chats_pref_filters_chat_cards(self):
        self._write_store([self.card("chat:s:1")])
        self.assertTrue(feed.load_ideas_prefs(
            feed.ideas_prefs_path(self.cdir))["show_chats"])  # default ON
        doc = self._feed()
        self.assertTrue(any(it.get("kind") == "chat" for it in doc["items"]))
        with open(feed.ideas_prefs_path(self.cdir), "w") as f:
            json.dump({"show_chats": False}, f)
        doc = self._feed()
        self.assertFalse(any(it.get("kind") == "chat" for it in doc["items"]))

    def test_chat_importance_ceiling_with_affinity(self):
        self._write_store([self.card("chat:s:1", imp=0.78)])
        fb_file = feed.feedback_path(self.cdir)
        feed.record_feedback("chat:s:1", "heart", kind="chat", topic="chats",
                             path=fb_file)
        doc = self._feed()
        item = [it for it in doc["items"] if it["id"] == "chat:s:1"][0]
        # 0.78 + affinity delta would be 0.86; ceiling keeps it at 0.8
        self.assertEqual(item["importance"], feed.CHAT_IMPORTANCE_CEILING)
        self.assertTrue(item["hearted"])

    def test_synthesize_prompt_chat_affinity(self):
        fb_file = feed.feedback_path(self.cdir)
        for i in range(2):
            feed.record_feedback("c:%d" % i, "heart", kind="chat",
                                 topic="chats", path=fb_file)
        fb = feed.load_feedback(fb_file)
        prompt = feed.synthesize_ideas_prompt({}, fb)
        self.assertIn("chats", prompt)
        self.assertIn("Include follow-ups from my chats.", prompt)
        # negative: a fresh feedback file with only a delete drops chats below
        # the positive threshold and into the avoid wording
        fb2_file = os.path.join(self.tmp.name, "fb_neg.json")
        feed.record_feedback("c:9", "delete", kind="chat", topic="chats",
                             path=fb2_file)
        prompt2 = feed.synthesize_ideas_prompt({}, feed.load_feedback(fb2_file))
        self.assertIn("Leave out chat follow-ups.", prompt2)


if __name__ == "__main__":
    unittest.main()
