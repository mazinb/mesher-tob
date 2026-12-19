"""Tests for the bot dispatcher (plan: gmail-flows-v3 S5). Run:
    python3 -m unittest tests.test_bot -v
"""
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import engine  # noqa: E402
import runlog  # noqa: E402
import bot  # noqa: E402
from engine import run_flow  # noqa: E402


def flow(**kw):
    f = {"id": "sbi-statement", "name": "SBI statement",
         "watch_mailbox": "active", "reply_mailbox": "agent",
         "match": {"subject": ["statement"], "from": [], "participant": []},
         "steps": [{"type": "bot", "agent": "ledger-bot"}]}
    f.update(kw)
    return engine.normalize(engine.validate_flow(f))


def msg(**kw):
    base = {"id": "m1", "from": "noone@example.com", "subject": "hello",
            "preview": "", "participants": []}
    base.update(kw)
    return base


def ok_post(url, headers, payload_bytes):
    body = json.loads(payload_bytes)
    return 200, {"ok": True, "title": body.get("title")}


def err_post(status=500, resp=None):
    def post(url, headers, payload_bytes):
        return status, resp or {"error": "boom"}
    return post


class BotTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.queue = os.path.join(self.tmp.name, "bot_queue")
        engine.NOTIFY_LOG = os.path.join(self.tmp.name, "notify.jsonl")
        engine.BOT_QUEUE_DIR = self.queue
        bot.QUEUE_DIR = self.queue
        runlog.LOG_FILE = os.path.join(self.tmp.name, "runs.jsonl")
        runlog.HTML_FILE = os.path.join(self.tmp.name, "runs.html")
        self.posts = []

        def recording_post(url, headers, payload_bytes):
            self.posts.append((url, dict(headers), json.loads(payload_bytes)))
            return 200, {"ok": True,
                         "title": self.posts[-1][2].get("title")}

        self.recording_post = recording_post

    def _queue_one(self, **kw):
        run_flow(flow(**kw), msg(), [], {"runs": {}})
        queued = [n for n in os.listdir(self.queue) if n.endswith(".json")]
        self.assertEqual(len(queued), 1)
        return os.path.join(self.queue, queued[0])

    def test_compose_keys_title_by_run_and_carries_context(self):
        path = self._queue_one()
        with open(path) as f:
            payload = json.load(f)
        payload["payload_file"] = path
        title, body = bot.compose(payload)
        self.assertEqual(title, "gmail-flow sbi-statement run sbi-statement:m1")
        self.assertIn("noone@example.com", body)
        self.assertIn("hello", body)
        self.assertIn(path, body)

    def test_dispatch_posts_note_with_agent_and_token(self):
        orig_token = bot.token
        bot.token = lambda *a, **k: "sek"  # noqa: F841 - value never printed
        try:
            path = self._queue_one()
            with open(path) as f:
                payload = json.load(f)
            payload["payload_file"] = path
            ok, detail = bot.dispatch(payload, _post=self.recording_post)
        finally:
            bot.token = orig_token
        self.assertTrue(ok)
        self.assertIn("sbi-statement:m1", detail)
        url, headers, body = self.posts[-1]
        self.assertTrue(url.endswith("/api/note"))
        self.assertEqual(headers["X-Token"], "sek")
        self.assertEqual(body["to_agent"], "ledger-bot")
        self.assertEqual(body["project"], "gmail-flows")
        self.assertIn("sbi-statement:m1", body["title"])

    def test_dispatch_without_token_fails_cleanly(self):
        orig_token = bot.token
        bot.token = lambda *a, **k: ""
        try:
            ok, detail = bot.dispatch({"agent": "x", "flow": "f", "run": "r"},
                                      _post=self.recording_post)
        finally:
            bot.token = orig_token
        self.assertFalse(ok)
        self.assertIn("token", detail)
        self.assertEqual(self.posts, [])

    def test_run_once_moves_sent_and_logs(self):
        path = self._queue_one()
        sent, failed, skipped = bot.run_once(_post=self.recording_post)
        self.assertEqual((sent, failed, skipped), (1, 0, 0))
        self.assertFalse(os.path.exists(path))
        self.assertTrue(os.path.exists(
            os.path.join(self.queue, "sent", os.path.basename(path))))
        rows = runlog.entries()
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["workflow"], "sbi-statement")
        self.assertEqual(rows[0]["trigger_message_ids"], ["m1"])
        self.assertTrue(rows[0]["actions"][0].startswith("bot: message_agent ledger-bot ok"))
        self.assertEqual(rows[0]["outcome"], "bot dispatched to ledger-bot")

    def test_failed_dispatch_stays_queued_and_logs_error(self):
        path = self._queue_one()
        sent, failed, skipped = bot.run_once(_post=err_post())
        self.assertEqual((sent, failed, skipped), (0, 1, 0))
        self.assertTrue(os.path.exists(path))  # still queued for next run
        rows = runlog.entries()
        self.assertEqual(len(rows), 1)
        self.assertIn("FAILED", rows[0]["actions"][0])
        self.assertEqual(rows[0]["outcome"], "bot dispatch failed")

    def test_rerun_after_success_is_noop(self):
        self._queue_one()
        bot.run_once(_post=self.recording_post)
        sent, failed, skipped = bot.run_once(_post=self.recording_post)
        self.assertEqual((sent, failed, skipped), (0, 0, 0))
        self.assertEqual(len(self.posts), 1)  # exactly one delivery ever

    def test_dry_run_changes_nothing(self):
        path = self._queue_one()
        sent, failed, skipped = bot.run_once(dry_run=True)
        self.assertEqual((sent, failed, skipped), (0, 0, 1))
        self.assertTrue(os.path.exists(path))
        self.assertEqual(self.posts, [])
        self.assertEqual(runlog.entries(), [])

    def test_missing_queue_dir_is_empty_noop(self):
        bot.QUEUE_DIR = os.path.join(self.tmp.name, "nope")
        try:
            self.assertEqual(bot.run_once(_post=self.recording_post), (0, 0, 0))
        finally:
            bot.QUEUE_DIR = self.queue


if __name__ == "__main__":
    unittest.main()
