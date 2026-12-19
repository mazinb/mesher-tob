"""Tests for console.py per-rule execution traces (flows-polish S2)."""
import json
import os

import pytest

import console

SBI_FLOW = {
    "id": "sbi-statement", "name": "SBI statement",
    "watch_mailbox": "active", "reply_mailbox": "agent",
    "match": {"subject": ["statement"], "from": ["statements@sbi"]},
    "steps": [{"type": "attachment", "require": True},
              {"type": "unlock", "secret": "sbi"},
              {"type": "save", "dir": "results/sbi"},
              {"type": "notify", "text": "{name}"}],
}
OTHER_FLOW = {
    "id": "meeting-capture", "name": "Meeting capture",
    "watch_mailbox": "active", "reply_mailbox": "agent",
    "match": {"subject": ["invite"]},
    "steps": [{"type": "notify", "text": "m"}],
}


def _steps(*statuses):
    types = ["attachment", "unlock", "save", "notify"]
    return [{"step": types[i], "i": i, "status": s, "note": n}
            for i, (s, n) in enumerate(statuses)]


def _rec(run, ts, mode, runs, actions=None, workflow="router"):
    rec = {"ts": ts, "run": run, "workflow": workflow,
           "trigger_message_ids": [], "actions": actions or [],
           "outcome": "runs=%d" % len(runs),
           "detail": {"mode": mode, "runs": runs}}
    return rec


def _write_lines(path, recs):
    with open(path, "w") as f:
        for r in recs:
            f.write(json.dumps(r, sort_keys=True) + "\n")


@pytest.fixture
def env(tmp_path):
    flows = str(tmp_path / "flows.json")
    with open(flows, "w") as f:
        json.dump({"version": 3, "flows": [SBI_FLOW, OTHER_FLOW]}, f)
    runs = str(tmp_path / "runs.jsonl")
    out = str(tmp_path / "traces")
    return {"flows": flows, "runs": runs, "out": out}


def test_multi_step_flow_trace(env):
    ok = _steps(("ok", "1 item(s)"), ("ok", "2 item(s)"), ("ok", "a.pdf"),
                ("ok", "SBI statement"))
    _write_lines(env["runs"], [
        _rec(7, "2026-12-18T09:20:00+00:00", "live",
             [{"flow_id": "sbi-statement", "sender": "SBI <statements@sbi.in>",
               "subject": "Your statement January", "status": "done",
               "steps": ok}]),
        _rec(9, "2026-12-18T09:27:24+00:00", "live",
             [{"flow_id": "sbi-statement", "sender": "SBI <statements@sbi.in>",
               "subject": "Your statement February", "status": "done",
               "steps": ok}]),
    ])
    out = console.traces(runs_path=env["runs"], flows_path=env["flows"],
                         out_dir=env["out"])
    assert set(out) == {"sbi-statement", "meeting-capture"}
    doc = json.load(open(os.path.join(env["out"], "sbi-statement.json")))
    assert doc["flow"] == "sbi-statement"
    assert [r["run"] for r in doc["runs"]] == [7, 9]  # oldest -> newest
    last = doc["runs"][-1]
    assert last["trigger"] == "live"
    assert last["sender"] == "SBI <statements@sbi.in>"
    assert last["subject"] == "Your statement February"
    assert last["status"] == "done"
    assert [s["status"] for s in last["steps"]] == ["ok"] * 4
    assert [s["step"] for s in last["steps"]] == \
        ["attachment", "unlock", "save", "notify"]
    # every flow gets a file, also one with no runs yet
    empty = json.load(open(os.path.join(env["out"], "meeting-capture.json")))
    assert empty["runs"] == []


def test_error_and_skip_steps(env):
    recs = [_rec(3, "2026-12-18T09:00:00+00:00", "live",
                 [{"flow_id": "sbi-statement", "sender": "s@s",
                   "subject": "stmt", "status": "error",
                   "steps": _steps(("ok", "1 item(s)"), ("error", "wrong pw"))}]),
            _rec(4, "2026-12-18T09:10:00+00:00", "dry-run",
                 [{"flow_id": "sbi-statement", "sender": "s@s",
                   "subject": "stmt", "status": "matched", "steps": []}])]
    _write_lines(env["runs"], recs)
    console.traces(runs_path=env["runs"], flows_path=env["flows"],
                   out_dir=env["out"])
    doc = json.load(open(os.path.join(env["out"], "sbi-statement.json")))
    err = doc["runs"][0]
    assert [s["status"] for s in err["steps"]] == ["ok", "error"]
    assert err["steps"][1]["note"] == "wrong pw"
    assert err["status"] == "error"
    dry = doc["runs"][1]
    assert dry["trigger"] == "dry-run"
    assert dry["steps"] == []


def test_trace_cap_and_order(env):
    recs = []
    for n in range(25):
        recs.append(_rec(n + 1, "2026-12-18T09:%02d:00+00:00" % n, "live",
                         [{"flow_id": "sbi-statement", "sender": "s",
                           "subject": "m%d" % n, "status": "done",
                           "steps": _steps(("ok", ""))}]))
    _write_lines(env["runs"], recs)
    console.traces(runs_path=env["runs"], flows_path=env["flows"],
                   out_dir=env["out"])
    doc = json.load(open(os.path.join(env["out"], "sbi-statement.json")))
    assert len(doc["runs"]) == console.TRACE_LIMIT
    assert doc["runs"][0]["run"] == 6  # 25 runs, keep 20: runs 6..25
    assert doc["runs"][-1]["run"] == 25


def test_legacy_action_strings_parse(env):
    _write_lines(env["runs"], [{
        "ts": "2026-12-18T07:00:00+00:00", "run": 2, "workflow": "trigger",
        "trigger_message_ids": ["m1"],
        "actions": ["flow=SBI statement msg=m1 done",
                    "step0 attachment: ok 1 item(s)",
                    "step1 unlock: ok",
                    "step2 save: skipped",
                    "step3 notify: ok SBI statement"],
        "outcome": "runs=1",
    }])
    console.traces(runs_path=env["runs"], flows_path=env["flows"],
                   out_dir=env["out"])
    doc = json.load(open(os.path.join(env["out"], "sbi-statement.json")))
    assert len(doc["runs"]) == 1
    run = doc["runs"][0]
    assert run["trigger"] == "live"  # legacy rows carry no mode
    assert run["status"] == "done"
    assert [s["status"] for s in run["steps"]] == \
        ["ok", "ok", "skipped", "ok"]
    assert run["steps"][2]["step"] == "save"


def test_run_flow_emits_trace_steps(tmp_path, monkeypatch):
    import engine
    for attr, val in (("DATA_DIR", str(tmp_path)),
                      ("RESULTS_DIR", str(tmp_path / "results")),
                      ("NOTIFY_LOG", str(tmp_path / "notify.jsonl")),
                      ("BOT_QUEUE_DIR", str(tmp_path / "bot"))):
        monkeypatch.setattr(engine, attr, val)
    flow = {"id": "s", "name": "S", "watch_mailbox": "active",
            "reply_mailbox": "agent", "match": {"subject": ["x"]},
            "steps": [{"type": "save", "dir": "results/s"},
                      {"type": "notify", "text": "y"}]}
    actions, status, steps = engine.run_flow(
        flow, {"id": "m1", "from": "a@b", "subject": "x"}, [],
        {"runs": {}}, state_path=str(tmp_path / "engine.json"))
    assert status == "done"
    assert [s["status"] for s in steps] == ["skipped", "ok"]  # no atts -> skip
    assert steps[1]["step"] == "notify"
