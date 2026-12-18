"""Tests for people.py -- meeting-person resolution (plan gmail-workflows-v2 S4)."""
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import people  # noqa: E402
import engine  # noqa: E402
import trigger  # noqa: E402


def tmpstate():
    fd, path = tempfile.mkstemp(suffix=".json")
    os.close(fd)
    os.unlink(path)
    return path


class LearnCache(unittest.TestCase):
    def test_learn_named_addr(self):
        doc = people.load_state(tmpstate())
        self.assertTrue(people.learn_named_addrs("Zoro <zoro@ex.com>, b@c.io", doc))
        self.assertEqual(doc["people"]["zoro"], ["zoro@ex.com"])
        # emails without names learn nothing (no name key)
        n = len(doc["people"])
        people.learn_named_addrs("plain@ex.com", doc)
        self.assertEqual(len(doc["people"]), n)

    def test_learn_ics_both_orders(self):
        doc = people.load_state(tmpstate())
        ics = ("ATTENDEE;CN=\"Mazin Biviji\":mailto:mazin@example.com\r\n"
               "ORGANIZER;SENT-BY=x:mailto:org@ex.com;CN=Org Person\r\n")
        people.learn_ics(ics, doc)
        self.assertEqual(doc["people"]["mazin biviji"], ["mazin@example.com"])
        self.assertEqual(doc["people"]["org person"], ["org@ex.com"])

    def test_learn_normalises(self):
        doc = people.load_state(tmpstate())
        people.learn(doc, "  Ada   Lovelace ", "Ada@Example.COM ")
        self.assertEqual(doc["people"]["ada lovelace"], ["ada@example.com"])
        self.assertFalse(people.learn(doc, "x", "not-an-email"))
        self.assertFalse(people.learn(doc, "", "a@b.co"))

    def test_persist_roundtrip(self):
        path = tmpstate()
        doc = people.load_state(path)
        people.learn(doc, "Zoro", "z@ex.com")
        people.save_state(path, doc)
        again = people.load_state(path)
        self.assertEqual(again["people"]["zoro"], ["z@ex.com"])
        self.assertIn("updated", again)


class ResolveAndParticipants(unittest.TestCase):
    def test_resolve_exact_and_substring(self):
        doc = {"people": {"mazin biviji": ["m@x.io"], "mazin junior": ["j@x.io"]}}
        self.assertEqual(people.resolve("Mazin Biviji", doc), ["m@x.io"])
        # ambiguous substring -> union, deterministic (sorted by name key)
        self.assertEqual(people.resolve("mazin", doc), ["m@x.io", "j@x.io"])
        self.assertEqual(people.resolve("nobody", doc), [])

    def test_participants_headers_ics_cache(self):
        doc = {"people": {"zoro": ["zoro@ex.com"]}}
        msg = {
            "id": "m1",
            "from": "Bot <bot@ex.com>",
            "to": "zoro, Mazin Biviji <m@x.io>",
            "cc": "cc@ex.com",
            "body": "ATTENDEE;CN=\"Ada\":mailto:ada@ex.com\n",
        }
        got = people.participants(msg, doc)
        for want in ("bot@ex.com", "m@x.io", "cc@ex.com", "ada@ex.com",
                     "zoro@ex.com"):
            self.assertIn(want, got)

    def test_bare_names_never_invent(self):
        doc = {"people": {}}
        msg = {"id": "m2", "to": "Some Stranger"}
        self.assertEqual(people.scan_snapshot({"messages": [msg]}, doc)[0]["m2"], [])
        self.assertEqual(doc["people"], {})


class TriggerIntegration(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        engine.NOTIFY_LOG = os.path.join(tmp.name, "notify.jsonl")
        self.engine_path = os.path.join(tmp.name, "engine.json")

    @staticmethod
    def _flow(token):
        return engine.normalize(engine.validate_flow({
            "id": "p", "name": "P", "watch_mailbox": "active",
            "reply_mailbox": "agent",
            "match": {"subject": [], "from": [], "participant": [token]},
            "steps": [{"type": "notify"}]}))

    def test_scan_resolves_participant_rule(self):
        msgs = [{"id": "m1", "from": "a@ex.com", "subject": "hello",
                 "to": "Mazin Biviji <mazin@example.com>"}]
        pdoc = {"people": {}}
        state, estate = {"seen": {}}, {"runs": {}}
        runs, _ = trigger.scan({"messages": msgs}, {}, [self._flow("mazin")],
                               state, estate, pdoc=pdoc,
                               engine_path=self.engine_path)
        self.assertEqual(len(runs), 1)
        self.assertEqual(runs[0]["flow_id"], "p")
        # cache learned the named addr during scan
        self.assertEqual(pdoc["people"]["mazin biviji"], ["mazin@example.com"])

    def test_scan_no_participants_no_match(self):
        msgs = [{"id": "m1", "from": "a@ex.com", "subject": "hello"}]
        runs, _ = trigger.scan({"messages": msgs}, {}, [self._flow("zz")],
                               {"seen": {}}, {"runs": {}}, pdoc={"people": {}},
                               engine_path=self.engine_path)
        self.assertEqual(runs, [])

    def test_expand_participants_resolves_names(self):
        rule = {"id": "p", "name": "P", "match": {"subject_contains": [],
                                                  "from": [], "participant": ["zoro"]}}
        doc = {"people": {"zoro": ["z@ex.io"]}}
        # no participants context: name token swaps to its resolutions
        exp = people.expand_participants(rule, doc)
        self.assertEqual(exp["match"]["participant"], ["z@ex.io"])
        # original untouched
        self.assertEqual(rule["match"]["participant"], ["zoro"])
        # direct substring hit on the message participants keeps the token
        exp2 = people.expand_participants(rule, doc, participants=["zoro@x.io"])
        self.assertEqual(exp2["match"]["participant"], ["zoro"])
        # unknown name kept as-is (rule stays unmatched, not widened)
        exp3 = people.expand_participants(rule, {"people": {}}, participants=["a@b.io"])
        self.assertEqual(exp3["match"]["participant"], ["zoro"])

    def test_scan_name_token_matches_resolved(self):
        msgs = [{"id": "m9", "from": "a@ex.com", "subject": "hello", "to": "Zoro"}]
        pdoc = {"people": {"zoro": ["zoro@ex.io"]}}
        runs, _ = trigger.scan({"messages": msgs}, {}, [self._flow("zoro")],
                               {"seen": {}}, {"runs": {}}, pdoc=pdoc,
                               engine_path=self.engine_path)
        self.assertEqual([r["flow_id"] for r in runs], ["p"])


class Cli(unittest.TestCase):
    def test_add_and_show(self):
        path = tmpstate()
        doc = people.load_state(path)
        people.learn(doc, "Zoro", "z@ex.com")
        people.save_state(path, doc)
        out = people.load_state(path)
        self.assertEqual(out["people"]["zoro"], ["z@ex.com"])
        self.assertIsInstance(json.dumps(out["people"]), str)


if __name__ == "__main__":
    unittest.main()
