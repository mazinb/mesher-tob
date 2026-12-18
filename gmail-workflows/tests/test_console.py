"""Tests for console.py -- app bridge snapshot + request apply (S3)."""
import json
import os

import pytest

import console
import engine
import runlog
import rules_email

FLOW_A = {
    "id": "flow-a", "name": "Flow A", "watch_mailbox": "active",
    "reply_mailbox": "agent", "match": {"subject": ["alpha"]},
    "steps": [{"type": "notify", "text": "a"}],
}
RULE_FLOW = {
    "id": "rule-b", "name": "Rule B", "watch_mailbox": "active",
    "reply_mailbox": "agent", "match": {"subject": ["beta"]},
    "steps": [{"type": "notify", "text": "b"}],
}


@pytest.fixture
def env(tmp_path, monkeypatch):
    files = {
        "flows": str(tmp_path / "flows.json"),
        "engine": str(tmp_path / "engine.json"),
        "pending": str(tmp_path / "rules_pending.json"),
        "console": str(tmp_path / "console"),
        "requests": str(tmp_path / "console" / "requests"),
        "runlog": str(tmp_path / "runs.jsonl"),
    }
    with open(files["flows"], "w") as f:
        json.dump({"version": 3, "flows": [dict(FLOW_A)]}, f)
    os.makedirs(files["requests"], exist_ok=True)
    logs = []

    def fake_log(workflow, ids, actions, outcome, detail=None, path=None):
        logs.append({"workflow": workflow, "actions": list(actions),
                     "outcome": outcome})
        return {"run": 1}

    monkeypatch.setattr(runlog, "log", fake_log)
    # console dirs default to module constants -> point them at tmp_path
    monkeypatch.setattr(console, "CONSOLE_DIR", files["console"])
    monkeypatch.setattr(console, "SNAPSHOT_FILE",
                        os.path.join(files["console"], "flows.json"))
    monkeypatch.setattr(console, "REQUESTS_DIR", files["requests"])
    monkeypatch.setattr(console, "DONE_DIR",
                        os.path.join(files["requests"], "done"))
    monkeypatch.setattr(console, "CHANGES_DIR",
                        os.path.join(files["console"], "changes"))
    return dict(files, logs=logs)


def _request(env, name, doc):
    with open(os.path.join(env["requests"], name), "w") as f:
        json.dump(doc, f)


def test_snapshot_lists_flows_enabled_and_last_run(env):
    state = {"runs": {engine.run_key("flow-a", "m1"): {
        "flow": "flow-a", "status": "done", "steps_done": [0],
        "updated": "2026-12-18T01:00:00+00:00"}}}
    engine.save_engine_state(state, env["engine"])
    doc = console.snapshot(flows_path=env["flows"],
                           engine_state_path=env["engine"],
                           pending_path=env["pending"],
                           out_path=os.path.join(env["console"], "flows.json"))
    assert doc["flows"][0]["id"] == "flow-a"
    assert doc["flows"][0]["enabled"] is True
    assert doc["flows"][0]["last_run"]["status"] == "done"
    assert doc["pending"] == []
    with open(os.path.join(env["console"], "flows.json")) as f:
        on_disk = json.load(f)
    assert on_disk["flows"][0]["last_run"]["updated"] == \
        "2026-12-18T01:00:00+00:00"


def test_apply_toggle_disables_and_revalidates(env):
    _request(env, "1.json", {"action": "toggle", "flow": "flow-a",
                             "enabled": False})
    recs = console.apply(flows_path=env["flows"], pending_path=env["pending"])
    assert recs[0]["ok"]
    flows = json.load(open(env["flows"]))["flows"]
    assert flows[0]["enabled"] is False
    engine.load_flows(env["flows"])  # file still valid
    # request consumed
    assert not os.path.exists(os.path.join(env["requests"], "1.json"))
    assert os.path.exists(os.path.join(env["requests"], "done", "1.json"))
    # snapshot refreshed by apply
    snap = json.load(open(os.path.join(env["console"], "flows.json")))
    assert snap["flows"][0]["enabled"] is False
    assert env["logs"] and env["logs"][0]["workflow"] == "console"


def test_apply_toggle_unknown_flow_fails_but_consumes(env):
    _request(env, "1.json", {"action": "toggle", "flow": "nope",
                             "enabled": True})
    recs = console.apply(flows_path=env["flows"], pending_path=env["pending"])
    assert not recs[0]["ok"]
    assert "no flow" in recs[0]["detail"]
    assert os.path.exists(os.path.join(env["requests"], "done", "1.json"))


def test_apply_approve_and_reject_pending_rule(env):
    pending = {"pending": {"rule-b": {"flow": dict(RULE_FLOW),
                                      "from": "x@y.z", "msg_id": "m1",
                                      "proposed_at": "t"}}}
    rules_email.save_pending(pending, env["pending"])
    _request(env, "1.json", {"action": "reject", "slug": "rule-b"})
    _request(env, "2.json", {"action": "approve", "slug": "nope"})
    recs = console.apply(flows_path=env["flows"], pending_path=env["pending"])
    assert [r["ok"] for r in recs] == [True, False]
    # rejection removed it before approve could... order: 1 then 2
    pending_now = rules_email.load_pending(env["pending"])["pending"]
    assert "rule-b" not in pending_now
    # re-propose and approve for real
    rules_email.save_pending({"pending": {"rule-b": dict(
        pending["pending"]["rule-b"])}}, env["pending"])
    _request(env, "3.json", {"action": "approve", "slug": "rule-b"})
    recs = console.apply(flows_path=env["flows"], pending_path=env["pending"])
    assert recs[0]["ok"]
    flows = engine.load_flows(env["flows"])
    assert any(f["id"] == "rule-b" for f in flows)
    assert rules_email.load_pending(env["pending"])["pending"] == {}


def test_apply_describe_parks_change_proposal(env):
    _request(env, "1.json", {"action": "describe",
                             "text": "add a digest flow at 7am"})
    console.apply(flows_path=env["flows"], pending_path=env["pending"])
    changes = os.listdir(os.path.join(env["console"], "changes"))
    assert len(changes) == 1
    doc = json.load(open(os.path.join(env["console"], "changes",
                                      changes[0])))
    assert doc["status"] == "proposed"
    assert "digest" in doc["text"]


def test_apply_dry_run_touches_nothing(env):
    _request(env, "1.json", {"action": "toggle", "flow": "flow-a",
                             "enabled": False})
    console.apply(dry_run=True, flows_path=env["flows"],
                  pending_path=env["pending"])
    assert os.path.exists(os.path.join(env["requests"], "1.json"))
    assert json.load(open(env["flows"]))["flows"][0].get("enabled", True) \
        is True
    assert not os.path.exists(os.path.join(env["console"], "flows.json"))


def test_apply_bad_json_request_reported(env):
    with open(os.path.join(env["requests"], "bad.json"), "w") as f:
        f.write("{not json")
    recs = console.apply(flows_path=env["flows"], pending_path=env["pending"])
    assert not recs[0]["ok"]
    assert "unparseable" in recs[0]["detail"]


def test_apply_update_patches_flow_config(env):
    _request(env, "1.json", {"action": "update", "flow": "flow-a",
                             "patch": {"watch_mailbox": "archive",
                                       "bot": "zoro"}})
    recs = console.apply(flows_path=env["flows"], pending_path=env["pending"])
    assert recs[0]["ok"] and "update" in recs[0]["detail"]
    flow = engine.load_flows(env["flows"])[0]
    assert flow["watch_mailbox"] == "archive"
    assert flow["bot"] == "zoro"
    # unknown flow and empty patch fail cleanly
    _request(env, "2.json", {"action": "update", "flow": "ghost",
                             "patch": {"a": 1}})
    _request(env, "3.json", {"action": "update", "flow": "flow-a",
                             "patch": {}})
    recs = console.apply(flows_path=env["flows"], pending_path=env["pending"])
    assert [r["ok"] for r in recs] == [False, False]
    assert "no flow" in recs[0]["detail"]
    assert "missing patch" in recs[1]["detail"]
