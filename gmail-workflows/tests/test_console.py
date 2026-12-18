"""Tests for console.py -- app bridge snapshot + request apply (S3)."""
import base64
import datetime
import json
import os

import pytest

import companion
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


# ---- per-rule Test (dry-run) / Re-run (flows-polish S3) ---------------------

SAVE_FLOW = {
    "id": "flow-s", "name": "Flow S", "watch_mailbox": "active",
    "reply_mailbox": "agent", "match": {"subject": ["alpha"]},
    "steps": [
        {"type": "attachment", "require": True},
        {"type": "save", "dir": "results/flow-s"},
        {"type": "notify", "text": "s: {subject}"},
    ],
}
MSG = {"id": "mid-1", "from": "a@sbi.example", "subject": "alpha stmt",
       "date": "2026-12-18T09:00:00Z",
       "attachments": [{"index": 0, "name": "stmt.pdf", "type": "pdf",
                        "size": 9}]}


@pytest.fixture
def rule_env(env, tmp_path, monkeypatch):
    """Isolate every runtime path the rule runner touches; fake the mail MCP."""
    state = {"runs": {}}

    def load_state(path=None):
        return json.loads(json.dumps(state))

    def save_state(s, path=None):
        state.clear()
        state.update(s)

    monkeypatch.setattr(engine, "load_engine_state", load_state)
    monkeypatch.setattr(engine, "save_engine_state", save_state)
    monkeypatch.setattr(engine, "DATA_DIR", str(tmp_path))
    monkeypatch.setattr(engine, "RESULTS_DIR", str(tmp_path / "results"))
    monkeypatch.setattr(engine, "NOTIFY_LOG", str(tmp_path / "notify.jsonl"))
    monkeypatch.setattr(engine, "BOT_QUEUE_DIR", str(tmp_path / "bot_queue"))
    monkeypatch.setattr(runlog, "LOG_FILE", str(tmp_path / "runs.jsonl"))
    monkeypatch.setattr(companion, "list_inbox",
                        lambda limit=20: [{"id": MSG["id"]}])
    monkeypatch.setattr(companion, "read_one", lambda mid: dict(MSG))
    monkeypatch.setattr(companion, "fetch_attachments",
                        lambda mid, manifest: [
                            {"name": a["name"],
                             "b64": base64.b64encode(b"%PDF-fake").decode()}
                            for a in manifest])
    captured = []
    log_file = str(tmp_path / "runs.jsonl")

    def fake_log(workflow, ids, actions, outcome, detail=None, path=None):
        rec = {"run": 50 + len(captured), "workflow": workflow, "ts": "t",
               "actions": list(actions), "outcome": outcome, "detail": detail,
               "trigger_message_ids": list(ids)}
        with open(log_file, "a") as f:
            f.write(json.dumps(rec) + "\n")
        captured.append(rec)
        return {"run": rec["run"]}

    monkeypatch.setattr(runlog, "log", fake_log)
    flows_path = str(tmp_path / "flows-s.json")
    with open(flows_path, "w") as f:
        json.dump({"version": 3, "flows": [dict(SAVE_FLOW)]}, f)
    env["flows"] = flows_path  # apply()'s final snapshot validates against it
    env["state"] = state
    env["captured"] = captured
    env["tmp"] = str(tmp_path)
    return env


def test_apply_dry_run_accepts_test_and_rerun_requests(env):
    _request(env, "1.json", {"action": "test", "flow": "flow-a"})
    _request(env, "2.json", {"action": "rerun", "flow": "flow-a"})
    recs = console.apply(dry_run=True, flows_path=env["flows"],
                         pending_path=env["pending"])
    assert [r["ok"] for r in recs] == [True, True]
    assert not os.path.exists(os.path.join(env["requests"], "done", "1.json"))


def test_test_dry_run_writes_nothing_and_traces(rule_env):
    _request(rule_env, "1.json", {"action": "test", "flow": "flow-s"})
    recs = console.apply(flows_path=rule_env["flows"],
                         pending_path=rule_env["pending"])
    assert recs[0]["ok"]
    # no engine run state, no results/, no notify log: dedupe + fs untouched
    assert rule_env["state"]["runs"] == {}
    assert not os.path.exists(os.path.join(rule_env["tmp"], "notify.jsonl"))
    results = os.path.join(rule_env["tmp"], "results")
    assert not os.path.exists(results) or not os.listdir(results)
    # request consumed, outcome logged for the trace with dry-run mode
    assert os.path.exists(os.path.join(rule_env["requests"], "done", "1.json"))
    log = [c for c in rule_env["captured"] if (c["detail"] or {}).get("mode")][-1]
    assert log["workflow"] == "console"
    assert log["detail"]["mode"] == "dry-run"
    run = log["detail"]["runs"][0]
    assert run["flow_id"] == "flow-s" and run["message_id"] == "mid-1"
    statuses = [s["status"] for s in run["steps"]]
    assert statuses == ["ok", "ok", "ok"]  # attachment, save(dry), notify(dry)
    assert "dry-run" in run["steps"][2]["note"]


def test_rerun_is_idempotent_and_force_redo_once(rule_env):
    key = engine.run_key("flow-s", "mid-1")
    rule_env["state"]["runs"][key] = {"flow": "flow-s", "status": "done",
                                      "steps_done": [0, 1, 2]}
    # 1: plain re-run -> already-done, no duplicate notify/save
    _request(rule_env, "1.json", {"action": "rerun", "flow": "flow-s"})
    recs = console.apply(flows_path=rule_env["flows"],
                         pending_path=rule_env["pending"])
    assert recs[0]["ok"] and "already-done" in recs[0]["detail"]
    assert not os.path.exists(os.path.join(rule_env["tmp"], "notify.jsonl"))
    # 2: forced re-run executes once: one notify record, deterministic save
    _request(rule_env, "2.json", {"action": "rerun", "flow": "flow-s",
                                  "force": True})
    recs = console.apply(flows_path=rule_env["flows"],
                         pending_path=rule_env["pending"])
    assert recs[0]["ok"]
    notify_path = os.path.join(rule_env["tmp"], "notify.jsonl")
    lines = open(notify_path).read().strip().splitlines()
    assert len(lines) == 1  # exactly one notification for the (rule, message)
    saved = os.path.join(rule_env["tmp"], "results", "flow-s")
    assert sorted(os.listdir(saved)) == ["mid-1-stmt.pdf"]
    assert rule_env["state"]["runs"][key]["status"] == "done"


def test_test_unknown_flow_and_unresolvable_message(rule_env, monkeypatch):
    _request(rule_env, "1.json", {"action": "test", "flow": "nope"})
    recs = console.apply(flows_path=rule_env["flows"],
                         pending_path=rule_env["pending"])
    assert not recs[0]["ok"] and "no flow" in recs[0]["detail"]
    # no matching INBOX mail (subject mismatch) and no history file: reject
    other = dict(MSG, id="mid-2", subject="unrelated")
    monkeypatch.setattr(companion, "list_inbox",
                        lambda limit=20: [{"id": "mid-2"}])
    monkeypatch.setattr(companion, "read_one", lambda mid: dict(other))
    _request(rule_env, "2.json", {"action": "test", "flow": "flow-s"})
    recs = console.apply(flows_path=rule_env["flows"],
                         pending_path=rule_env["pending"])
    assert not recs[0]["ok"] and "no message for flow" in recs[0]["detail"]


def test_test_history_fallback_marks_trace_dry_run(rule_env, monkeypatch):
    # no live INBOX match -> most recent runs.jsonl match for the flow
    monkeypatch.setattr(companion, "list_inbox", lambda limit=20: [])
    hist = {"run": 7, "workflow": "router", "ts": "2026-12-18T09:00:00+00:00",
            "detail": {"mode": "live", "runs": [
                {"flow_id": "flow-s", "message_id": "old-1",
                 "sender": "h@x.y", "subject": "older", "status": "ok",
                 "steps": []}]}}
    with open(rule_env["tmp"] + "/runs.jsonl", "w") as f:
        f.write(json.dumps(hist) + "\n")
    _request(rule_env, "1.json", {"action": "test", "flow": "flow-s"})
    console.apply(flows_path=rule_env["flows"],
                  pending_path=rule_env["pending"])
    log = [c for c in rule_env["captured"] if (c["detail"] or {}).get("mode")][-1]
    run = log["detail"]["runs"][0]
    assert run["message_id"] == "old-1" and run["sender"] == "h@x.y"
    # the dry-run outcome lands in the rule's trace file, trigger=dry-run
    traces = console.traces(runs_path=rule_env["tmp"] + "/runs.jsonl",
                            flows_path=rule_env["flows"],
                            out_dir=os.path.join(rule_env["tmp"], "traces"))
    entry = traces["flow-s"]["runs"][-1]
    assert entry["trigger"] == "dry-run"
    assert entry["message_id"] == "old-1"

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
