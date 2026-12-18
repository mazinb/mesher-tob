"""Tests for router.py -- bot26 mail routing (gmail-flows-v4 S3).

No network: companion list/read/fetch and runlog are fakes; flows, router
seen, engine state and people live in tmp_path only.
"""
import json
import os
import sys
import tempfile

import pytest

import companion
import engine
import runlog
import router
import rules_email

MAZIN = "Mazin Biviji <mazin.biviji1@gmail.com>"
OTHER = "someone@example.com"


def flow_doc(flows):
    return {"version": 3, "flows": flows}


STMT_FLOW = {
    "id": "stmt-save",
    "name": "Statement saver",
    "watch_mailbox": "active",
    "reply_mailbox": "agent",
    "match": {"subject": ["statement"], "from": ["sbi"]},
    "steps": [{"type": "attachment"}, {"type": "save"},
              {"type": "notify", "text": "statement saved"}],
}
OFF_FLOW = {
    "id": "off-one",
    "name": "Disabled",
    "watch_mailbox": "active",
    "reply_mailbox": "agent",
    "enabled": False,
    "match": {"subject": ["statement"]},
    "steps": [{"type": "notify", "text": "x"}],
}


@pytest.fixture
def env(tmp_path, monkeypatch):
    files = {
        "flows": str(tmp_path / "flows.json"),
        "seen": str(tmp_path / "router_seen.json"),
        "engine": str(tmp_path / "engine.json"),
        "rules_seen": str(tmp_path / "rules_seen.json"),
        "runlog": str(tmp_path / "runs.jsonl"),
    }
    with open(files["flows"], "w") as f:
        json.dump(flow_doc([STMT_FLOW, OFF_FLOW]), f)
    with open(files["rules_seen"], "w") as f:
        json.dump({"seen": {}}, f)
    logs = []

    def fake_log(workflow, ids, actions, outcome, detail=None, path=None):
        logs.append({"workflow": workflow, "ids": list(ids),
                     "actions": list(actions), "outcome": outcome})
        return {"run": 1}

    monkeypatch.setattr(runlog, "log", fake_log)
    monkeypatch.setattr(engine, "DATA_DIR", str(tmp_path))
    monkeypatch.setattr(engine, "RESULTS_DIR", str(tmp_path / "results"))
    return dict(files, logs=logs)


def _route(env, monkeypatch, messages, manifests=None, fetch=None,
           rules_seen=None, **kw):
    by_id = {m["id"]: m for m in messages}
    manifests = manifests or {}

    def fake_inbox(limit=25):
        return [{"id": m["id"]} for m in messages[:limit]]

    def fake_read(msg_id):
        m = dict(by_id[str(msg_id)])
        m.setdefault("attachments", manifests.get(str(msg_id), []))
        return m

    monkeypatch.setattr(companion, "list_inbox", fake_inbox)
    monkeypatch.setattr(companion, "read_one", fake_read)
    monkeypatch.setattr(companion, "fetch_attachments",
                        fetch if fetch is not None
                        else (lambda mid, man: [{"name": "a.pdf",
                                                 "b64": "JVBERi0="}]
                              if man else []))
    monkeypatch.setattr(rules_email, "load_seen",
                        lambda path=None: {"seen": dict(rules_seen or {})})
    kw.setdefault("seen_path", env["seen"])
    kw.setdefault("engine_state_path", env["engine"])
    kw.setdefault("people_path", "none")
    kw.setdefault("log_path", env["runlog"])
    return router.poll(flows_path=env["flows"], **kw)


def test_routes_matching_mail_and_marks_seen(env, monkeypatch):
    runs, already = _route(env, monkeypatch, [
        {"id": "m1", "from": "SBI <stmt@sbi.co.in>",
         "subject": "Your statement", "body": "here"},
    ])
    assert len(runs) == 1 and runs[0]["status"] == "done"
    assert runs[0]["flow_id"] == "stmt-save"
    seen = router.load_seen(env["seen"])["seen"]
    assert "m1" in seen
    state = engine.load_engine_state(env["engine"])
    assert engine.run_key("stmt-save", "m1") in state["runs"]
    assert env["logs"] and env["logs"][0]["workflow"] == "router"


def test_disabled_flow_never_runs(env, monkeypatch):
    flows = json.load(open(env["flows"]))
    flows["flows"] = [OFF_FLOW]
    with open(env["flows"], "w") as f:
        json.dump(flows, f)
    runs, already = _route(env, monkeypatch, [
        {"id": "m1", "from": "x@y.z", "subject": "statement", "body": ""}])
    assert runs == []
    seen = router.load_seen(env["seen"])["seen"]
    assert "m1" in seen  # no-match mail is seen-marked, no endless re-poll


def test_forwarded_original_headers_match(env, monkeypatch):
    body = ("---------- Forwarded message ---------\n"
            "From: SBI <stmt@sbi.co.in>\n"
            "Date: Mon, 17 Dec 2026\n"
            "Subject: Your December statement\n\n"
            "see attached")
    runs, _ = _route(env, monkeypatch, [
        {"id": "m1", "from": "Friend <friend@example.com>",
         "subject": "Fwd: look", "body": "check this\n\n" + body}])
    assert len(runs) == 1 and runs[0]["flow_id"] == "stmt-save"
    # single engine run despite two views with the same id
    state = engine.load_engine_state(env["engine"])
    keys = [k for k in state["runs"]
            if k == engine.run_key("stmt-save", "m1")]
    assert keys == [engine.run_key("stmt-save", "m1")]


def test_extract_forwarded_variants():
    gmail = {"body": "fyi\n\n---------- Forwarded message ---------\n"
                     "From: a b <a@b.c>\nSubject: s1\n\nbody"}
    assert router.extract_forwarded(gmail) == {"from": "a b <a@b.c>",
                                               "subject": "s1"}
    outlook = {"body": "-----Original Message-----\nFrom: x@y.z\n"
                       "Sent: Monday\nSubject: s2\nTo: me"}
    assert router.extract_forwarded(outlook)["subject"] == "s2"
    assert router.extract_forwarded({"body": "no markers"}) is None
    assert router.extract_forwarded({"body": ""}) is None


def test_attachment_bytes_flow_into_engine_save(env, monkeypatch, tmp_path):
    fetched = []

    def fake_fetch(mid, man):
        fetched.append((mid, [a["name"] for a in man]))
        return [{"name": "stmt.pdf", "b64": "JVBERi0xLjUK"}]

    runs, _ = _route(env, monkeypatch, [
        {"id": "m1", "from": "SBI <stmt@sbi.co.in>", "subject": "statement",
         "body": "x"}],
        manifests={"m1": [{"index": 0, "name": "stmt.pdf"}]},
        fetch=fake_fetch)
    assert fetched == [("m1", ["stmt.pdf"])]
    assert runs[0]["status"] == "done"
    state = engine.load_engine_state(env["engine"])
    run = state["runs"][engine.run_key("stmt-save", "m1")]
    assert run["steps_done"] == [0, 1, 2]  # attachment, save, notify
    saved = os.listdir(os.path.join(str(run and "") or
                                    engine.DATA_DIR, "results", "stmt-save"))
    assert saved and saved[0].startswith("m1-")


def test_rule_mail_seen_by_rules_email_is_skipped(env, monkeypatch):
    runs, _ = _route(env, monkeypatch, [
        {"id": "m1", "from": MAZIN, "subject": "rule: whatever",
         "body": "name: X\nmatch subject: q\nnotify: x"}],
        rules_seen={"m1": "ts"})
    assert runs == []  # the rules leg owns it; router never looks
    assert router.load_seen(env["seen"])["seen"] == {}


def test_failed_run_stays_unseen_for_retry(env, monkeypatch):
    orig = engine.HANDLERS["notify"]

    def boom(flow, step, ctx):
        raise RuntimeError("smtp down")

    monkeypatch.setitem(engine.HANDLERS, "notify", boom)
    runs, _ = _route(env, monkeypatch, [
        {"id": "m1", "from": "SBI <s@sbi.co.in>", "subject": "statement",
         "body": "x"}])
    assert runs == []  # error runs are not reported as done
    assert "m1" not in router.load_seen(env["seen"])["seen"]
    monkeypatch.setitem(engine.HANDLERS, "notify", orig)
    runs, _ = _route(env, monkeypatch, [
        {"id": "m1", "from": "SBI <s@sbi.co.in>", "subject": "statement",
         "body": "x"}])
    assert runs and runs[0]["status"] == "done"  # resumed, not restarted


def test_dry_run_matches_but_writes_nothing(env, monkeypatch):
    runs, _ = _route(env, monkeypatch, [
        {"id": "m1", "from": "SBI <s@sbi.co.in>", "subject": "statement",
         "body": "x"}], dry_run=True)
    assert len(runs) == 1
    assert not os.path.exists(env["seen"])
    assert not os.path.exists(env["engine"])
