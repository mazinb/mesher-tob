"""Tests for the v3 flow engine (plan: gmail-flows-v3 S2). Run:
    python3 -m unittest tests.test_engine -v
"""
import json
import os
import shutil
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import engine  # noqa: E402
import attach  # noqa: E402
from engine import matches, validate_flow, FlowError, run_flow  # noqa: E402

SBI = {
    "id": "sbi-statement",
    "name": "SBI statement",
    "watch_mailbox": "active",
    "reply_mailbox": "agent",
    "match": {"subject": ["statement"], "from": ["sbi"], "participant": []},
    "steps": [
        {"type": "attachment"},
        {"type": "unlock", "secret": "sbi"},
        {"type": "save"},
        {"type": "notify", "text": "SBI: {subject}"},
    ],
}


def flow(**kw):
    f = json.loads(json.dumps(SBI))
    f.update(kw)
    return engine.normalize(engine.validate_flow(f))


def msg(**kw):
    base = {"id": "m1", "from": "noone@example.com", "subject": "hello",
            "preview": "", "participants": []}
    base.update(kw)
    return base


def att(name="stmt.pdf"):
    # minimal well-formed PDF as b64: handlers can consume it without fixtures
    return {"name": name, "type": "application/pdf",
            "b64": "JVBERi0xLjQKJSVFT0YK"}


class MatchTest(unittest.TestCase):
    def test_and_across_keys_subject_only_is_not_enough(self):
        # SBI specifies both subject and from: subject alone must not match
        self.assertFalse(matches(SBI, msg(subject="Your statement"), atts=[att()]))

    def test_and_across_keys_from_only_is_not_enough(self):
        m = msg(**{"from": "alerts@sbi.co.in", "subject": "x"})
        self.assertFalse(matches(SBI, m, atts=[att()]))

    def test_and_across_keys_both_hit(self):
        m = msg(**{"from": "alerts@sbi.co.in", "subject": "Your statement"})
        self.assertTrue(matches(SBI, m, atts=[att()]))

    def test_single_key_flow_still_matches_on_that_key(self):
        f = {"name": "n", "match": {"subject": ["statement"], "from": []}}
        self.assertTrue(matches(f, msg(subject="Your statement")))
        f = {"name": "n", "match": {"from": ["sbi"], "subject": []}}
        self.assertTrue(matches(f, msg(**{"from": "alerts@sbi.co.in"})))

    def test_gmailer_roundtrip_does_not_match_forwarded_sbi(self):
        g = {"name": "Gmailer roundtrip",
             "match": {"subject": ["gmailer"], "from": ["mazin.biviji1"], "participant": []}}
        m = msg(**{"from": "mazin.biviji1@gmail.com",
                   "subject": "Fwd: Statement of Account for Folio No. XXXXX177 in SBI Mutual Fund"})
        self.assertFalse(matches(g, m))
        e = {"name": "e2e-ping-v4",
             "match": {"from": ["mazin.biviji1"], "participant": [], "subject": ["e2e-ping-v4"]}}
        self.assertFalse(matches(e, m))
        self.assertTrue(matches(e, msg(**{"from": "mazin.biviji1@gmail.com",
                                          "subject": "e2e-ping-v4 trigger check"})))

    def test_or_within_key(self):
        # tokens within one key are alternatives (sbi OR state bank)
        f = {"name": "n", "match": {"from": ["sbi", "state bank"]}}
        self.assertTrue(matches(f, msg(**{"from": "state bank sbi co"})))
        self.assertTrue(matches(f, msg(**{"from": "sbi co"})))
        self.assertTrue(matches(f, msg(**{"from": "State Bank of India <x@y>"})))
        self.assertFalse(matches(f, msg(**{"from": "hdfc co"})))

    def test_sbi_flow_matches_forwarded_sbimf_view(self):
        f = {"name": "SBI statement",
             "match": {"subject": ["statement"], "from": ["sbi", "state bank"], "participant": []}}
        view = msg(**{"from": "**SBI Mutual Fund** <enq_sbimf@camsonline.com>",
                      "subject": "Statement of Account for Folio No. XXXXX177 in SBI Mutual Fund"})
        self.assertTrue(matches(f, view))
        outer = msg(**{"from": "mazin.biviji1@gmail.com",
                       "subject": "Fwd: Statement of Account for Folio No. XXXXX177 in SBI Mutual Fund"})
        self.assertFalse(matches(f, outer))

    def test_no_key_hit_means_no_match(self):
        self.assertFalse(matches(SBI, msg(subject="hello"), atts=[]))

    def test_participant_match(self):
        f = {"name": "n", "match": {"participant": ["mazin@example.com"]}}
        yes = msg(**{"participants": ["Mazin <mazin@example.com>"]})
        self.assertTrue(matches(f, yes))
        self.assertFalse(matches(f, msg(**{"participants": ["other@example.com"]})))
        self.assertFalse(matches(f, msg(**{"participants": []})))

    def test_case_insensitive_and_pure(self):
        m = msg(**{"from": "SBI@example.com", "subject": "STATEMENT"})
        self.assertTrue(matches(SBI, m, atts=[att()]))
        self.assertEqual(m["subject"], "STATEMENT")  # matcher never mutates


class ValidateTest(unittest.TestCase):
    def test_requires_a_match_key(self):
        with self.assertRaises(FlowError):
            validate_flow({"name": "n", "watch_mailbox": "a", "reply_mailbox": "agent", "match": {},
                           "steps": [{"type": "notify"}]})

    def test_requires_name(self):
        with self.assertRaises(FlowError):
            validate_flow({"watch_mailbox": "a", "reply_mailbox": "agent",
                           "match": {"from": ["x"]},
                           "steps": [{"type": "notify"}]})

    def test_requires_watch_mailbox(self):
        with self.assertRaises(FlowError):
            validate_flow({"name": "n", "match": {"from": ["x"]},
                           "steps": [{"type": "notify"}]})

    def test_requires_reply_mailbox(self):
        with self.assertRaises(FlowError):
            validate_flow({"name": "n", "watch_mailbox": "a",
                           "match": {"from": ["x"]},
                           "steps": [{"type": "notify"}]})

    def test_unknown_match_key(self):
        with self.assertRaises(FlowError):
            validate_flow({"name": "n", "watch_mailbox": "a", "reply_mailbox": "agent",
                           "match": {"bogus": ["x"]}, "steps": [{"type": "notify"}]})

    def test_empty_or_unknown_steps(self):
        base = {"name": "n", "watch_mailbox": "a", "reply_mailbox": "agent", "match": {"from": ["x"]}}
        with self.assertRaises(FlowError):
            validate_flow(dict(base, steps=[]))
        with self.assertRaises(FlowError):
            validate_flow(dict(base, steps=[{"type": "dance"}]))

    def test_unlock_needs_secret_and_upstream(self):
        base = {"name": "n", "watch_mailbox": "a", "reply_mailbox": "agent", "match": {"from": ["x"]}}
        with self.assertRaises(FlowError):
            validate_flow(dict(base, steps=[{"type": "unlock"}]))
        with self.assertRaises(FlowError):
            validate_flow(dict(base, steps=[{"type": "notify"},
                                            {"type": "unlock", "secret": "s"}]))

    def test_save_needs_upstream_and_relative_dir(self):
        base = {"name": "n", "watch_mailbox": "a", "reply_mailbox": "agent", "match": {"from": ["x"]}}
        with self.assertRaises(FlowError):
            validate_flow(dict(base, steps=[{"type": "save"}]))
        with self.assertRaises(FlowError):
            validate_flow(dict(base, steps=[{"type": "attachment"},
                                            {"type": "save", "dir": "/abs"}]))
        with self.assertRaises(FlowError):
            validate_flow(dict(base, steps=[{"type": "attachment"},
                                            {"type": "save", "dir": "../x"}]))

    def test_bot_needs_agent(self):
        with self.assertRaises(FlowError):
            validate_flow({"name": "n", "watch_mailbox": "a", "reply_mailbox": "agent",
                           "match": {"from": ["x"]}, "steps": [{"type": "bot"}]})


class RunIdempotenceTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        engine.NOTIFY_LOG = os.path.join(self.tmp.name, "notify.jsonl")
        engine.BOT_QUEUE_DIR = os.path.join(self.tmp.name, "bot_queue")
        # isolate the secret store / unlock dedupe too
        attach.SECRETS_FILE = os.path.join(self.tmp.name, "secrets.json")
        attach.KEY_FILE = os.path.join(self.tmp.name, "secrets.key")
        attach.RESULTS_DIR = os.path.join(self.tmp.name, "results")
        attach.DERIVED_FILE = os.path.join(self.tmp.name, "derived.json")
        attach.secret_set("sbi", "pw-test")
        self.state = {"runs": {}}
        self.path = os.path.join(self.tmp.name, "engine.json")

    def test_done_run_skips_entirely(self):
        f = flow()
        a1, s1, _ = run_flow(f, msg(), [att()], self.state, self.path)
        self.assertEqual(s1, "done")
        n1 = len(self.state["runs"]["sbi-statement:m1"]["steps_done"])
        a2, s2, _ = run_flow(f, msg(), [att()], self.state, self.path)
        self.assertEqual(s2, "already-done")
        self.assertEqual(a2, [])
        self.assertEqual(
            len(self.state["runs"]["sbi-statement:m1"]["steps_done"]), n1)

    def test_resume_skips_completed_steps(self):
        f = flow()
        # simulate a crash after step 0: state says only step 0 done
        self.state["runs"]["sbi-statement:m1"] = {"steps_done": [0],
                                                  "flow": f["id"]}
        actions, status, _ = run_flow(f, msg(), [att()], self.state, self.path)
        self.assertEqual(status, "done")
        self.assertTrue(any("resumed past" in a for a in actions))
        self.assertEqual(len(self.state["runs"]["sbi-statement:m1"]["steps_done"]), 4)

    def test_notify_and_bot_writes(self):
        f = flow(steps=[{"type": "notify", "text": "{name}: {subject}"},
                        {"type": "bot", "agent": "ledger"}])
        actions, status, _ = run_flow(f, msg(subject="stmt jan"), [], self.state, self.path)
        self.assertEqual(status, "done")
        with open(engine.NOTIFY_LOG) as fh:
            rec = json.loads(fh.readlines()[-1])
        self.assertEqual(rec["text"], "SBI statement: stmt jan")
        self.assertEqual(rec["flow"], "sbi-statement")
        queued = os.listdir(engine.BOT_QUEUE_DIR)
        self.assertEqual(len(queued), 1)
        with open(os.path.join(engine.BOT_QUEUE_DIR, queued[0])) as fh:
            payload = json.load(fh)
        self.assertEqual(payload["agent"], "ledger")
        self.assertEqual(payload["run"], "sbi-statement:m1")

    def test_state_file_is_valid_json_after_run(self):
        run_flow(flow(), msg(), [att()], self.state, self.path)
        with open(self.path) as fh:
            doc = json.load(fh)
        self.assertIn("sbi-statement:m1", doc["runs"])
        self.assertEqual(doc["runs"]["sbi-statement:m1"]["status"], "done")


class MigrateTest(unittest.TestCase):
    def test_sbi_rule_maps_to_full_pipeline(self):
        v2 = {"name": "SBI", "match": {"subject_contains": ["statement"],
                                       "from": ["sbi"], "participant": []},
              "has_attachment": True, "secret": "sbi", "mailbox": "gmail_x"}
        f = engine.validate_flow(engine.migrate_v2(v2))
        engine.normalize(f)
        self.assertEqual([s["type"] for s in f["steps"]],
                         ["attachment", "unlock", "save", "notify"])
        self.assertEqual(f["watch_mailbox"], "gmail_x")
        self.assertEqual(f["match"]["subject"], ["statement"])

    def test_plain_rule_maps_to_notify_only(self):
        v2 = {"name": "p", "match": {"subject_contains": ["hi"], "from": [],
                                     "participant": []}}
        f = engine.normalize(engine.validate_flow(engine.migrate_v2(v2)))
        self.assertEqual([s["type"] for s in f["steps"]], ["notify"])
        self.assertEqual(f["watch_mailbox"], "active")


class RepoFlowsTest(unittest.TestCase):
    def test_repo_flows_json_is_v3_and_valid(self):
        import paths
        path = paths.FLOWS_FILE  # runtime config lives in the data dir
        if not os.path.exists(path):  # fresh checkout: no live config yet
            self.skipTest("no flows.json in the data dir yet")
        loaded = engine.load_flows(path)
        self.assertTrue(any(f["id"] == "sbi-statement" for f in loaded))
        for f in loaded:
            self.assertTrue(f["watch_mailbox"])
            self.assertTrue(f["steps"])


class SaveDirTest(unittest.TestCase):
    def test_results_rel_confines_to_results(self):
        self.assertEqual(engine._results_rel("results/sbi"), "results/sbi")
        self.assertEqual(engine._results_rel("sbi"), "results/sbi")
        self.assertEqual(engine._results_rel("a/b"), os.path.join("results", "a", "b"))
        self.assertEqual(engine._results_rel("/abs/x"), "results/abs/x")
        self.assertEqual(engine._results_rel("results"), "results")

    def test_validate_rejects_absolute_and_dotdot(self):
        base = {"name": "n", "watch_mailbox": "a", "reply_mailbox": "agent",
                "match": {"subject": ["x"]},
                "steps": [{"type": "attachment"}, {"type": "save"}]}
        for bad in ("/tmp/x", "../x", "a/../b"):
            with self.assertRaises(engine.FlowError):
                engine.validate_flow({**json.loads(json.dumps(base)),
                                      "steps": [{"type": "attachment"},
                                                {"type": "save", "dir": bad}]})

    def test_normalize_prefixes_results_and_save_lands_there(self):
        f = engine.normalize(engine.validate_flow({
            "id": "save-t", "name": "save t", "watch_mailbox": "a",
            "reply_mailbox": "agent", "match": {"subject": ["s"]},
            "steps": [{"type": "attachment"}, {"type": "save", "dir": "rept"},
                      {"type": "notify", "text": "x"}]}))
        self.assertEqual(f["steps"][1]["dir"], "results/rept")
        tmp = tempfile.mkdtemp()
        old_data, old_results = engine.DATA_DIR, engine.RESULTS_DIR
        engine.DATA_DIR = tmp
        engine.RESULTS_DIR = os.path.join(tmp, "results")
        try:
            res = engine.step_save(f, f["steps"][1],
                                   {"attachments": [{"name": "a.pdf",
                                                     "b64": "agA="}],
                                    "msg_id": "m1"})
            self.assertEqual(res["status"], "ok")
            self.assertTrue(res["files"][0].startswith("results/rept/"))
            self.assertTrue(os.path.exists(os.path.join(
                tmp, "results", "rept", "m1-a.pdf")))
        finally:
            engine.DATA_DIR, engine.RESULTS_DIR = old_data, old_results
        shutil.rmtree(tmp)


class EnabledFieldTest(unittest.TestCase):
    def test_enabled_flag_passes_validation_and_defaults_true(self):
        f = engine.validate_flow({
            "id": "e1", "name": "e", "watch_mailbox": "a",
            "reply_mailbox": "agent", "enabled": False,
            "match": {"subject": ["x"]}, "steps": [{"type": "notify"}]})
        self.assertFalse(f["enabled"])
        f2 = engine.normalize(dict(f, enabled=None))
        self.assertIsNone(f2["enabled"])  # router treats None as enabled


class TriggerScanTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        engine.NOTIFY_LOG = os.path.join(self.tmp.name, "notify.jsonl")
        engine.BOT_QUEUE_DIR = os.path.join(self.tmp.name, "bot_queue")
        self.engine_path = os.path.join(self.tmp.name, "engine.json")

    def _scan_flow(self):
        # no unlock/save: keeps the scan side-effect-free beyond tmp dirs
        return flow(steps=[{"type": "notify", "text": "{name}: {subject}"}],
                    id="notify-only", name="notify only")

    def test_scan_runs_engine_and_dedupes(self):
        import trigger
        snap = {"messages": [
            msg(**{"id": "a", "from": "alerts@sbi.co.in", "subject": "statement mar"}),
            msg(**{"id": "b", "subject": "unrelated"}),
        ]}
        flows = [self._scan_flow()]
        state, estate = {"seen": {}}, {"runs": {}}
        runs, already = trigger.scan(snap, {}, flows, state, estate,
                                     engine_path=self.engine_path)
        self.assertEqual((len(runs), already), (1, 0))
        self.assertEqual(runs[0]["flow"], "notify only")
        self.assertEqual(runs[0]["status"], "done")
        # same snapshot again: message already seen -> dedupe, no second run
        runs2, already2 = trigger.scan(snap, {}, flows, state, estate,
                                       engine_path=self.engine_path)
        self.assertEqual((len(runs2), already2), (0, 1))

    def test_dry_run_never_advances_state(self):
        import trigger
        snap = {"messages": [msg(**{"id": "a", "from": "x@sbi.co.in",
                                    "subject": "statement"})]}
        state, estate = {"seen": {}}, {"runs": {}}
        runs, _ = trigger.scan(snap, {}, [self._scan_flow()], state, estate,
                               run=False, engine_path=self.engine_path)
        self.assertEqual(runs[0]["status"], "matched")
        self.assertEqual(state["seen"], {})
        self.assertEqual(estate["runs"], {})


if __name__ == "__main__":
    unittest.main()
