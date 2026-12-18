"""Unit tests for the mailbox gate (v3 flows). Run:
    python3 -m unittest tests.test_mailboxes -v
"""
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import mailboxes  # noqa: E402

SNAP = {
    "connector": "gmail",
    "accounts": [
        {"label": "gmail_stower-bito", "active": True,
         "address": "biviji@example.com"},
        {"label": "gmail_adays-doline", "active": False},
    ],
    "agent_mailbox": {"address": "agent@example.com", "source": "test"},
}

FLOWS_OK = [
    {"name": "f-label", "watch_mailbox": "GMAIL_ADAYS-DOLINE",
     "reply_mailbox": "agent"},
    {"name": "f-addr", "watch_mailbox": "biviji@example.com",
     "reply_mailbox": "active"},
    {"name": "f-alias", "watch_mailbox": "active",
     "reply_mailbox": "BIVIJI@EXAMPLE.COM"},
]
FLOWS_BAD = [{"name": "f-missing", "watch_mailbox": "nobody@nowhere.test",
              "reply_mailbox": "agent"}]
FLOWS_NOBOX = [{"name": "f-nobox"}]
FLOWS_NOREPLY = [{"name": "f-noreply", "watch_mailbox": "active"}]
FLOWS_BAD_REPLY = [{"name": "f-badreply", "watch_mailbox": "active",
                    "reply_mailbox": "ghost@nowhere.test"}]


def _gate(snap, flows):
    rep = mailboxes.run_gate(snap, flows)
    return rep, {r["flow"]: r["status"] for r in rep["flows"]}


class GateTest(unittest.TestCase):
    def test_reports_every_account_and_active(self):
        rep, _ = _gate(SNAP, FLOWS_OK)
        self.assertEqual(len(rep["accounts"]), 2)
        self.assertEqual(rep["active"], "gmail_stower-bito")
        self.assertEqual(rep["agent_mailbox"]["address"], "agent@example.com")

    def test_resolve_by_label_address_alias_case_insensitive(self):
        _, by_name = _gate(SNAP, FLOWS_OK)
        self.assertEqual(by_name["f-label"], "ok")
        self.assertEqual(by_name["f-addr"], "ok")
        self.assertEqual(by_name["f-alias"], "ok")

    def test_unresolved_mailbox_fails_gate(self):
        rep, by_name = _gate(SNAP, FLOWS_BAD)
        self.assertEqual(by_name["f-missing"], "unresolved")
        self.assertFalse(rep["ok"])

    def test_missing_watch_mailbox_fails_gate(self):
        rep, by_name = _gate(SNAP, FLOWS_NOBOX)
        self.assertEqual(by_name["f-nobox"], "unresolved")
        self.assertFalse(rep["ok"])

    def test_missing_reply_mailbox_fails_gate(self):
        rep, by_name = _gate(SNAP, FLOWS_NOREPLY)
        self.assertEqual(by_name["f-noreply"], "unresolved")
        self.assertFalse(rep["ok"])

    def test_unresolved_reply_mailbox_fails_gate(self):
        rep, by_name = _gate(SNAP, FLOWS_BAD_REPLY)
        self.assertEqual(by_name["f-badreply"], "unresolved")
        self.assertFalse(rep["ok"])

    def test_agent_alias_resolves_to_agent_mailbox(self):
        rep, _ = _gate(SNAP, FLOWS_OK)
        row = [r for r in rep["flows"] if r["flow"] == "f-label"][0]
        self.assertEqual(row["status"], "ok")
        self.assertIn("agent@example.com", row["detail"])

    def test_agent_alias_without_agent_mailbox_fails(self):
        snap = {"accounts": SNAP["accounts"]}
        rep, by_name = _gate(snap, [{"name": "x", "watch_mailbox": "active",
                                     "reply_mailbox": "agent"}])
        self.assertEqual(by_name["x"], "unresolved")

    def test_no_active_account_fails_gate(self):
        snap = {"accounts": [{"label": "a"}, {"label": "b", "active": True},
                             {"label": "c", "active": True}]}
        rep, _ = _gate(snap, FLOWS_OK)
        self.assertFalse(rep["ok"])
        self.assertTrue(any("active" in p for p in rep["problems"]))

    def test_empty_accounts_fails_gate(self):
        rep, _ = _gate({"accounts": []}, FLOWS_OK)
        self.assertFalse(rep["ok"])

    def test_cli_exit_codes(self):
        with tempfile.TemporaryDirectory() as d:
            for name, obj in (("s.json", SNAP),
                              ("f.json", {"flows": FLOWS_OK}),
                              ("bad.json", {"flows": FLOWS_BAD})):
                with open(os.path.join(d, name), "w") as f:
                    json.dump(obj, f)
            from mailboxes import main
            old = sys.argv
            sys.argv = ["mailboxes.py", "gate", "--accounts", d + "/s.json",
                        "--flows", d + "/f.json", "--json"]
            try:
                self.assertEqual(main(), 0)
                sys.argv = ["mailboxes.py", "gate", "--accounts", d + "/s.json",
                            "--flows", d + "/bad.json"]
                self.assertEqual(main(), 1)
            finally:
                sys.argv = old


if __name__ == "__main__":
    unittest.main()
