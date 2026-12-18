#!/usr/bin/env python3
"""Tests for companion.py -- companion inbound poller (gmail-flows-v4 S1).

No network: the mail MCP client functions (list_inbox / read_one) are
monkeypatched with fakes; state and runlog land in tmp_path.
"""
import json
import os

import pytest

import companion
import runlog


def fake_inbox(messages):
    def _list_inbox(limit=20):
        return messages[:limit]
    return _list_inbox


def fake_reader(bodies):
    def _read_one(msg_id):
        return {"id": msg_id, "from": "sender@example.com",
                "subject": "subj %s" % msg_id, "date": "2026-12-18T00:00:00Z",
                "body": bodies[msg_id]}
    return _read_one


@pytest.fixture
def env(tmp_path, monkeypatch):
    """Isolated seen-file + runlog paths, and captured runlog rows."""
    seen = tmp_path / "companion_seen.json"
    runs = tmp_path / "runs.jsonl"
    html = tmp_path / "runs.html"
    captured = {}

    real_log = runlog.log

    def spy_log(workflow, ids, actions, outcome, detail=None, path=None):
        captured["row"] = real_log(workflow, ids, actions, outcome,
                                   detail=detail, path=str(runs))
        # keep the HTML view out of the repo
        runlog.render_html(runlog.entries(str(runs)), str(html))
        return captured["row"]

    monkeypatch.setattr(runlog, "log", spy_log)
    return {"seen": str(seen), "runs": str(runs), "html": str(html),
            "captured": captured}


def _rows(path):
    with open(path) as f:
        return [json.loads(x) for x in f if x.strip()]


def test_new_message_ingest(env, monkeypatch):
    msgs = [{"id": "1-5", "from": "a@b.c", "subject": "hello"}]
    monkeypatch.setattr(companion, "list_inbox", fake_inbox(msgs))
    monkeypatch.setattr(companion, "read_one", fake_reader({"1-5": "body text"}))

    items = companion.poll(state_path=env["seen"])
    assert [i["id"] for i in items] == ["1-5"]
    assert items[0]["body"] == "body text"
    assert items[0]["from"] == "sender@example.com"
    # seen file records the id after successful read
    seen = json.load(open(env["seen"]))
    assert "1-5" in seen["seen"]


def test_dedupe_second_poll(env, monkeypatch):
    msgs = [{"id": "1-5", "from": "a@b.c", "subject": "hello"},
            {"id": "1-6", "from": "d@e.f", "subject": "again"}]
    monkeypatch.setattr(companion, "list_inbox", fake_inbox(msgs))
    monkeypatch.setattr(companion, "read_one", fake_reader({"1-5": "x", "1-6": "y"}))

    first = companion.poll(state_path=env["seen"])
    assert {i["id"] for i in first} == {"1-5", "1-6"}

    calls = []
    real_read = companion.read_one
    def counting(msg_id):
        calls.append(msg_id)
        return real_read(msg_id)
    monkeypatch.setattr(companion, "read_one", counting)

    second = companion.poll(state_path=env["seen"])
    assert second == []          # nothing new
    assert calls == []           # no re-read of seen messages
    # one runlog row per poll, second outcome is no new mail
    rows = _rows(env["runs"])
    assert len(rows) == 2
    assert rows[0]["outcome"] == "new=2"
    assert rows[1]["outcome"] == "no new mail"


def test_seen_not_marked_on_read_failure(env, monkeypatch):
    msgs = [{"id": "1-5", "from": "a@b.c", "subject": "hello"}]
    monkeypatch.setattr(companion, "list_inbox", fake_inbox(msgs))
    def boom(msg_id):
        raise RuntimeError("read failed")
    monkeypatch.setattr(companion, "read_one", boom)

    with pytest.raises(RuntimeError):
        companion.poll(state_path=env["seen"])
    assert not os.path.exists(env["seen"])  # nothing recorded


def test_runlog_row_shape(env, monkeypatch):
    msgs = [{"id": "1-5", "from": "a@b.c", "subject": "hello"}]
    monkeypatch.setattr(companion, "list_inbox", fake_inbox(msgs))
    monkeypatch.setattr(companion, "read_one", fake_reader({"1-5": "x"}))

    companion.poll(state_path=env["seen"])
    row = _rows(env["runs"])[0]
    assert row["workflow"] == "companion-inbound"
    assert row["trigger_message_ids"] == ["1-5"]
    assert any("ingested id=1-5" in a for a in row["actions"])
    assert row["outcome"] == "new=1"
    for key in ("ts", "run", "workflow", "trigger_message_ids", "actions", "outcome"):
        assert key in row
    assert os.path.exists(env["html"])  # view regenerated


def test_dry_run_writes_nothing(env, monkeypatch, capsys):
    msgs = [{"id": "1-5", "from": "a@b.c", "subject": "hello"}]
    monkeypatch.setattr(companion, "list_inbox", fake_inbox(msgs))
    monkeypatch.setattr(companion, "read_one", fake_reader({"1-5": "x"}))

    items = companion.poll(dry_run=True, state_path=env["seen"])
    assert [i["id"] for i in items] == ["1-5"]
    assert not os.path.exists(env["seen"])
    assert not os.path.exists(env["runs"])
    # and a later real poll still picks the message up
    real = companion.poll(state_path=env["seen"])
    assert [i["id"] for i in real] == ["1-5"]


def test_empty_inbox_still_logs(env, monkeypatch):
    monkeypatch.setattr(companion, "list_inbox", fake_inbox([]))
    items = companion.poll(state_path=env["seen"])
    assert items == []
    row = _rows(env["runs"])[0]
    assert row["outcome"] == "no new mail"
    assert row["trigger_message_ids"] == []
