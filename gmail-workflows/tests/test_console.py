"""Tests for console.py -- app bridge snapshot + request apply (S3)."""
import datetime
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
    monkeypatch.setattr(console, "MAILBOXES_FILE",
                        os.path.join(files["console"], "mailboxes.json"))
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


# ---- connected-mailboxes snapshot (flows-polish S1) ------------------------

NOW = datetime.datetime(2026, 12, 18, 9, 30, tzinfo=datetime.timezone.utc)


def _accounts(env, captured="2026-12-18T09:20+00:00"):
    path = os.path.join(env["tmp"], "accounts-snap.json")
    with open(path, "w") as f:
        json.dump({
            "connector": "gmail",
            "captured": captured,
            "accounts": [
                {"label": "gmail_stower-bito", "active": True},
                {"label": "gmail_adays-doline", "active": False},
            ],
            "agent_mailbox": {"address": "mazinbot26@gmail.com",
                              "source": "mcp mail get_mailbox_info"},
        }, f)
    return path


def _runs(env, ts="2026-12-18T09:25:00+00:00", outcome="no new mail"):
    path = os.path.join(env["tmp"], "runs.jsonl")
    with open(path, "w") as f:
        f.write(json.dumps({"run": 1, "workflow": "companion-inbound",
                            "ts": ts, "outcome": outcome,
                            "actions": [], "trigger_message_ids": []}) + "\n")
    return path


@pytest.fixture
def mb_env(env, tmp_path):
    env["tmp"] = str(tmp_path)
    return env


def test_mailboxes_lists_connector_agent_and_health(mb_env):
    doc = console.mailboxes_snapshot(
        accounts_path=_accounts(mb_env), runs_path=_runs(mb_env),
        flows_path=mb_env["flows"],
        out_path=os.path.join(mb_env["console"], "mailboxes.json"), now=NOW)
    labels = {b["label"]: b for b in doc["mailboxes"]}
    assert set(labels) == {"gmail_stower-bito", "gmail_adays-doline", "bot26"}
    assert labels["gmail_stower-bito"]["kind"] == "connector"
    assert labels["gmail_stower-bito"]["health"] == "ok"
    assert labels["gmail_adays-doline"]["health"] == "ok"
    bot = labels["bot26"]
    assert bot["kind"] == "agent"
    assert bot["address"] == "mazinbot26@gmail.com"
    assert bot["health"] == "ok"
    assert bot["last_poll"] == "2026-12-18T09:25:00+00:00"


def test_mailboxes_stale_and_unknown_health(mb_env):
    doc = console.mailboxes_snapshot(
        accounts_path=_accounts(mb_env, captured="2026-12-18T01:00+00:00"),
        runs_path=_runs(mb_env, ts=""),
        flows_path=mb_env["flows"],
        out_path=os.path.join(mb_env["console"], "mailboxes.json"), now=NOW)
    by_kind = {b["kind"]: b["health"] for b in doc["mailboxes"]}
    assert by_kind["connector"] == "stale"
    assert by_kind["agent"] == "unknown"


def test_mailboxes_agent_error_outcome(mb_env):
    doc = console.mailboxes_snapshot(
        accounts_path=_accounts(mb_env), runs_path=_runs(
            mb_env, outcome="imap error: connection refused"),
        flows_path=mb_env["flows"],
        out_path=os.path.join(mb_env["console"], "mailboxes.json"), now=NOW)
    bot = [b for b in doc["mailboxes"] if b["kind"] == "agent"][0]
    assert bot["health"] == "error"
    assert "error" in bot["last_error"]


def test_mailboxes_flow_ref_unknown_row(mb_env):
    flows = json.load(open(mb_env["flows"]))
    flows["flows"].append(dict(FLOW_A, id="flow-c",
                               watch_mailbox="gmail_third-account"))
    with open(mb_env["flows"], "w") as f:
        json.dump(flows, f)
    doc = console.mailboxes_snapshot(
        accounts_path=_accounts(mb_env), runs_path=_runs(mb_env),
        flows_path=mb_env["flows"],
        out_path=os.path.join(mb_env["console"], "mailboxes.json"), now=NOW)
    ref = [b for b in doc["mailboxes"] if b["label"] == "gmail_third-account"]
    assert ref and ref[0]["kind"] == "flow-ref"
    assert ref[0]["health"] == "unknown"


def test_mailboxes_snapshot_has_no_secrets(mb_env):
    doc = console.mailboxes_snapshot(
        accounts_path=_accounts(mb_env), runs_path=_runs(mb_env),
        flows_path=mb_env["flows"],
        out_path=os.path.join(mb_env["console"], "mailboxes.json"), now=NOW)
    text = json.dumps(doc)
    for key in ("password", "token", "secret", "key", "oauth"):
        assert key not in text.lower().replace("kind", "").replace("keys", "")


def test_snapshot_refresh_also_writes_mailboxes(mb_env):
    console.snapshot(flows_path=mb_env["flows"],
                     engine_state_path=mb_env["engine"],
                     pending_path=mb_env["pending"],
                     capture_pending_path=os.path.join(
                         mb_env["tmp"], "capture_pending.json"))
    path = os.path.join(mb_env["console"], "mailboxes.json")
    assert os.path.exists(path)
    doc = json.load(open(path))
    assert isinstance(doc["mailboxes"], list)
