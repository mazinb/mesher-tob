"""Tests for storage.py + actions.py + their console wiring (S8)."""
import json
import os
import subprocess

import pytest

import actions
import console
import storage

ACTION_MD = """<!-- hermes-action v1 -->
# Summarize old transcripts and free space

- slug: summarize-transcripts
- name: Summarize old transcripts and free space
- status: idle
- agent: hermes
- confirm_delete: false
- last_run: -
- updated: -

## Prompt
Summarize old transcripts under the data dir, write the summaries, and
propose (never perform) deletions.

## Questions

## Answers

## Runs
"""


@pytest.fixture
def wenv(tmp_path, monkeypatch):
    """Isolated actions dir + data dir + console dirs."""
    adir = tmp_path / "actions"
    data = tmp_path / "data"
    (adir).mkdir()
    for sub in ("console", "console/requests", "state"):
        (data / sub).mkdir(parents=True)
    monkeypatch.setenv("GMAIL_WF_ACTIONS_DIR", str(adir))
    monkeypatch.setenv("GMAIL_WF_DATA_DIR", str(data))
    (adir / "summarize-transcripts.md").write_text(ACTION_MD)
    return {"adir": str(adir), "data": str(data),
            "console": str(data / "console"),
            "requests": str(data / "console" / "requests")}


# --------------------------------------------------------------- storage

def test_storage_scan_matches_du(tmp_path):
    root = tmp_path / "d"
    (root / "sub").mkdir(parents=True)
    (root / "a.txt").write_bytes(b"x" * 100)
    (root / "sub" / "b.bin").write_bytes(b"y" * 50)
    entries, total = storage.scan(str(root))
    by = {e["name"]: e for e in entries}
    assert by["a.txt"]["bytes"] == 100 and not by["a.txt"]["is_dir"]
    du = subprocess.run(["du", "-sb", str(root)], capture_output=True)
    du_bytes = int(du.stdout.split()[0]) - 4096  # minus the root dir itself
    assert total == by["a.txt"]["bytes"] + by["sub"]["bytes"]
    # du counts directory inodes too; allow slack for them
    assert abs(total - du_bytes) < 8192
    assert entries[0]["bytes"] >= entries[-1]["bytes"]


def test_storage_snapshot_file(wenv):
    doc = storage.snapshot(out_path=os.path.join(wenv["console"],
                                                 "storage.json"))
    with open(os.path.join(wenv["console"], "storage.json")) as f:
        disk = json.load(f)
    assert disk["total_bytes"] == doc["total_bytes"]
    assert disk["fs"]["free_bytes"] > 0
    assert any(e["name"] == "console" and e["is_dir"] for e in disk["entries"])


def test_console_snapshot_writes_storage_and_actions(wenv):
    # console.snapshot needs a real flows file; build a minimal one
    flows = os.path.join(wenv["data"], "flows.json")
    with open(flows, "w") as f:
        json.dump({"version": 3, "flows": []}, f)
    engine_state = os.path.join(wenv["data"], "engine.json")
    with open(engine_state, "w") as f:
        json.dump({"runs": {}}, f)
    pending = os.path.join(wenv["data"], "pending.json")
    import rules_email
    rules_email.save_pending({"pending": {}}, pending)
    doc = console.snapshot(flows_path=flows, engine_state_path=engine_state,
                           pending_path=pending,
                           out_path=os.path.join(wenv["console"],
                                                 "flows.json"))
    assert doc["actions"][0]["slug"] == "summarize-transcripts"
    with open(os.path.join(wenv["console"], "storage.json")) as f:
        st = json.load(f)
    assert os.path.realpath(st["root"]) == os.path.realpath(wenv["data"])


# --------------------------------------------------------------- actions

def test_action_parse_roundtrip(wenv):
    doc = actions.get("summarize-transcripts")
    assert doc["meta"]["status"] == "idle"
    assert doc["meta"]["confirm_delete"] == "false"
    assert "transcripts" in "\n".join(doc["sections"]["Prompt"])
    text = actions.serialize(doc)
    import tempfile as tf
    p2 = os.path.join(wenv["adir"], "roundtrip.md")
    with open(p2, "w") as f:
        f.write(text)
    doc2 = actions.parse(p2)
    assert doc2["meta"] == doc["meta"]
    assert doc2["sections"]["Prompt"] == doc["sections"]["Prompt"]


def test_status_questions_answers_runs(wenv):
    doc = actions.get("summarize-transcripts")
    actions.set_status(doc, "running")
    assert actions.get("summarize-transcripts")["meta"]["status"] == "running"
    with pytest.raises(actions.ActionError):
        actions.set_status(actions.get("summarize-transcripts"), "bogus")
    doc = actions.get("summarize-transcripts")
    actions.set_questions(doc, ["keep transcripts older than 90 days?"])
    doc = actions.get("summarize-transcripts")
    assert doc["meta"]["status"] == "needs-answers"
    assert "90 days" in "\n".join(doc["sections"]["Questions"])
    doc = actions.get("summarize-transcripts")
    _, saved = actions.save_answers(doc, {"q1": "yes, 90 days"})
    assert saved == {"q1": "yes, 90 days"}
    doc = actions.get("summarize-transcripts")
    assert "yes, 90 days" in "\n".join(doc["sections"]["Answers"])
    actions.add_run_line(doc, "summaries written, nothing deleted")
    doc = actions.get("summarize-transcripts")
    assert "nothing deleted" in "\n".join(doc["sections"]["Runs"])
    assert doc["meta"]["last_run"] != "-"


def test_queue_run_and_dispatch(wenv, monkeypatch):
    path = actions.queue_run("summarize-transcripts", confirm=True)
    assert os.path.exists(path)
    doc = actions.get("summarize-transcripts")
    assert doc["meta"]["status"] == "queued"
    req = json.load(open(path))
    assert req["confirm"] is True and req["slug"] == "summarize-transcripts"
    title, body = actions.compose(req)
    assert title.startswith("gmail-action summarize-transcripts run ")
    assert "confirm" in body or "confirmed" in body or "yes" in body
    # dispatch: fake poster captures the note; queue-move is the last act
    seen = {}

    def fake_post(url, headers, payload_bytes):
        seen["body"] = json.loads(payload_bytes.decode())
        return 200, {"ok": True, "title": seen["body"]["title"]}

    monkeypatch.setenv("AGENT_MANAGER_TOKEN", "test-token")
    recs = actions.dispatch_queued(_post=fake_post)
    assert recs and recs[0]["ok"]
    assert seen["body"]["title"].startswith("gmail-action summarize-")
    assert seen["body"]["to_agent"] == "hermes"
    sent = os.path.join(os.path.dirname(path), "sent")
    assert os.listdir(sent), "queue file must move to sent/"
    # a second dispatch is a no-op (idempotent)
    assert actions.dispatch_queued(_post=fake_post) == []


def test_console_run_and_answer_requests(wenv):
    flows = os.path.join(wenv["data"], "flows.json")
    with open(flows, "w") as f:
        json.dump({"version": 3, "flows": []}, f)
    # queue via a console request file, then apply
    req = os.path.join(wenv["requests"], "1.json")
    with open(req, "w") as f:
        json.dump({"action": "run-action",
                   "slug": "summarize-transcripts", "confirm": True}, f)
    recs = console.apply(flows_path=flows,
                         requests_dir=wenv["requests"])
    assert recs[0]["ok"], recs[0]
    assert actions.get("summarize-transcripts")["meta"]["status"] == "queued"
    # unknown slug fails cleanly
    with open(os.path.join(os.path.dirname(req), "2.json"), "w") as f:
        json.dump({"action": "run-action", "slug": "nope"}, f)
    recs = console.apply(flows_path=flows, requests_dir=wenv["requests"])
    assert not recs[0]["ok"]
    # answers round-trip through a console request too
    with open(os.path.join(os.path.dirname(req), "3.json"), "w") as f:
        json.dump({"action": "answer-action",
                   "slug": "summarize-transcripts",
                   "answers": {"q1": "keep 90 days"}}, f)
    recs = console.apply(flows_path=flows, requests_dir=wenv["requests"])
    assert recs[0]["ok"], recs[0]
    assert "keep 90 days" in "\n".join(
        actions.get("summarize-transcripts")["sections"]["Answers"])
    # empty answers rejected
    with open(os.path.join(os.path.dirname(req), "4.json"), "w") as f:
        json.dump({"action": "answer-action",
                   "slug": "summarize-transcripts", "answers": {}}, f)
    recs = console.apply(flows_path=flows, requests_dir=wenv["requests"])
    assert not recs[0]["ok"]
