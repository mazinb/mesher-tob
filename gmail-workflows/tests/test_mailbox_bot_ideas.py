"""Mailbox email resolution + health freshness, new-bot suggestions, bot ideas.

Every test runs against the isolated GMAIL_WF_DATA_DIR from conftest; the
connector probe is always stubbed so no network or live data is touched.
"""
import datetime
import json
import os

import console
import feed
import mailbox_accounts
import paths


def _data():
    return paths.data_dir()


def _live_probe(active_email="mazin.biviji1@gmail.com"):
    return lambda: {
        "ok": True,
        "active_email": active_email,
        "accounts": [
            {"label": "gmail_adays-doline", "active": False, "status": "active", "status_reason": ""},
            {"label": "gmail_stower-bito", "active": True, "status": "active", "status_reason": ""},
        ],
    }


def _mailboxes(now):
    return console.mailboxes_snapshot(
        out_path=os.path.join(_data(), "console", "mailboxes.json"), now=now)


def test_refresh_resolves_emails_and_health_ok():
    doc = mailbox_accounts.refresh(probe=_live_probe(), data_dir=_data())
    assert doc["verified"] is True
    addrs = {a["label"]: a["address"] for a in doc["accounts"]}
    assert addrs == {"gmail_adays-doline": "mazin.biviji1@gmail.com",
                     "gmail_stower-bito": "mazin.biviji1@gmail.com"}
    now = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(minutes=40)
    mb = {b["label"]: b for b in _mailboxes(now)["mailboxes"] if b["kind"] == "connector"}
    # 40 min after the check (hourly cycle) the rows stay green, with real addresses
    assert all(b["health"] == "ok" for b in mb.values())
    assert all(b["address"] == "mazin.biviji1@gmail.com" for b in mb.values())


def test_refresh_learns_new_account_email_when_active():
    def probe():
        return {"ok": True, "active_email": "new.person@example.org", "accounts": [
            {"label": "gmail_fresh-label", "active": True, "status": "active"}]}
    mailbox_accounts.refresh(probe=probe, data_dir=_data())
    ids = json.load(open(os.path.join(_data(), "state", "mailbox_identities.json")))
    assert ids["gmail_fresh-label"] == "new.person@example.org"

    def later():  # same account now inactive: remembered address is reused
        return {"ok": True, "active_email": "other@example.org", "accounts": [
            {"label": "gmail_fresh-label", "active": False, "status": "active"},
            {"label": "gmail_other", "active": True, "status": "active"}]}
    doc = mailbox_accounts.refresh(probe=later, data_dir=_data())
    addrs = {a["label"]: a["address"] for a in doc["accounts"]}
    assert addrs["gmail_fresh-label"] == "new.person@example.org"
    assert addrs["gmail_other"] == "other@example.org"


def test_unreachable_connector_is_stale_and_auth_failure_is_error():
    mailbox_accounts.refresh(probe=_live_probe(), data_dir=_data())
    doc = mailbox_accounts.refresh(
        probe=lambda: {"ok": False, "error": "helper exit 1"}, data_dir=_data())
    assert doc["verified"] is False
    now = datetime.datetime.now(datetime.timezone.utc)
    mb = [b for b in _mailboxes(now)["mailboxes"] if b["kind"] == "connector"]
    assert mb and all(b["health"] == "stale" for b in mb)
    assert all(b["address"] for b in mb)

    def expired():
        return {"ok": True, "active_email": "", "accounts": [
            {"label": "gmail_stower-bito", "active": True, "status": "expired",
             "status_reason": "token expired"}]}
    mailbox_accounts.refresh(probe=expired, data_dir=_data())
    mb = [b for b in _mailboxes(now)["mailboxes"] if b["kind"] == "connector"]
    assert mb[0]["health"] == "error"


def test_live_snapshot_goes_stale_when_refresh_stops():
    mailbox_accounts.refresh(probe=_live_probe(), data_dir=_data())
    now = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=5)
    mb = [b for b in _mailboxes(now)["mailboxes"] if b["kind"] == "connector"]
    assert all(b["health"] == "stale" for b in mb)


def test_live_snapshot_sorts_after_dated_snapshots():
    snap = os.path.join(_data(), "snapshots")
    os.makedirs(snap, exist_ok=True)
    with open(os.path.join(snap, "accounts-2026-12-18.json"), "w") as f:
        json.dump({"captured": "2026-12-18T00:45+07:00", "accounts": []}, f)
    mailbox_accounts.refresh(probe=_live_probe(), data_dir=_data())
    assert console._latest_account_snapshot().endswith("accounts-live.json")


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
