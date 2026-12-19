"""New-bot suggestions + bot-published ideas (ideas core).

Every test runs against the isolated GMAIL_WF_DATA_DIR from conftest; no
network or live data is touched.
"""
import json
import os

import feed
import paths


def _data():
    return paths.data_dir()


# ---- Make a new Bot: activity-grounded suggestions -------------------------

def _bot_idea():
    doc = feed.build_ideas_snapshot()
    return next(i for i in doc["ideas"] if i["id"] == "starter:bot")


def test_new_bot_suggestions_follow_activity():
    base = _bot_idea()
    assert base["picker_mode"] == "model"
    q = next(q for q in base["questions"] if q["id"] == "bot_suggestion")
    assert q["options"][-1] == "Custom"
    assert "inspect only the existing context" in base["actions"][0]["prompt"]

    with open(paths.under("flows.json"), "w") as f:
        json.dump({"flows": [{"id": "sbi-statement", "enabled": True,
                              "match": {"from": "enq_sbimf"}}]}, f)
    with open(os.path.join(_data(), "state", "meetings.json"), "w") as f:
        json.dump({"meetings": {"m1": {"title": "Weekly sync",
                                       "recording": {"segment_count": 4}}}}, f)
    idea = _bot_idea()
    q = next(q for q in idea["questions"] if q["id"] == "bot_suggestion")
    assert "Receipts & Statements Bot" in q["options"]
    assert "Meeting Follow-up Bot" in q["options"]
    assert q["default"] in ("Receipts & Statements Bot", "Meeting Follow-up Bot")
    assert "Based on" in idea["description"]
    # text field for custom descriptions stays available
    assert any(x["id"] == "bot_role" and x["kind"] == "text" for x in idea["questions"])


# ---- bot-published ideas ---------------------------------------------------

def _feed_ids():
    doc, _ = feed.write_console_snapshots(force=True)
    return {i["id"]: i for i in doc["items"]}


def test_add_idea_upsert_and_feed_merge():
    row, replaced = feed.add_bot_idea({"title": "Review Q1 budget", "summary": "Draft is ready.",
                                       "bot": "healthbot", "why": "New statement arrived."})
    assert not replaced
    items = _feed_ids()
    assert row["id"] in items
    assert items[row["id"]]["author_bot"] == "healthbot"
    assert items[row["id"]]["status_label"] == "From healthbot"

    row2, replaced = feed.add_bot_idea({"title": "Review Q1 budget", "summary": "Updated.",
                                        "bot": "healthbot"})
    assert replaced and row2["id"] == row["id"]
    assert len(feed.load_bot_ideas()) == 1
    assert feed.load_bot_ideas()[0]["description"] == "Updated."


def test_bot_idea_delete_and_focus_filter():
    row, _ = feed.add_bot_idea({"title": "Plan weekend trip", "bot": "main",
                                "audience": "personal"})
    prefs_path = feed.ideas_prefs_path()
    prefs = feed.load_ideas_prefs(prefs_path)
    prefs["focus"] = "work"
    feed._atomic_write(prefs_path, prefs)
    assert row["id"] not in _feed_ids()
    prefs["focus"] = "personal"
    feed._atomic_write(prefs_path, prefs)
    assert row["id"] in _feed_ids()

    feed.record_feedback(row["id"], "delete", kind="idea", topic="bot")
    assert row["id"] not in _feed_ids()
    assert feed.remove_bot_idea(row["id"])
    assert feed.load_bot_ideas() == []


def test_add_idea_cli_stdin(monkeypatch, capsys):
    import io
    monkeypatch.setattr(feed.sys, "stdin", io.StringIO(json.dumps(
        {"title": "CLI idea", "bot": "gmailer", "steps": ["One", "Two"]})))
    monkeypatch.setattr(feed.sys, "argv", ["feed.py", "add-idea"])
    assert feed.main() == 0
    rows = feed.load_bot_ideas()
    assert rows and rows[0]["title"] == "CLI idea"
    assert "[ ] One" in rows[0]["steps_md"]
