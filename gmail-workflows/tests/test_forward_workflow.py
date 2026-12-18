#!/usr/bin/env python3
"""End-to-end tests for the forward-email -> password chat -> save -> suggest-rule workflow."""
import base64
import json
import os
import shutil
import subprocess
import sys

import pytest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

import attach
import author
import capture
import companion
import console
import engine
import paths
import push_notify
import router
import rules_email
import runlog

SENDER = "Mazin <mazin.biviji1@gmail.com>"
QPDF = shutil.which("qpdf") or os.path.expanduser("~/bin/qpdf")
HAVE_QPDF = bool(QPDF and os.path.exists(QPDF))

SBI_FWD_BODY = (
    "---------- Forwarded message ---------\n"
    "From: State Bank of India <cbssbi.cas@alerts.sbi.co.in>\n"
    "Date: Fri, Dec 18, 2026 at 9:15 AM\n"
    "Subject: Your SBI Account Statement for December 2026\n"
    "To: mazin.biviji1@gmail.com\n\n"
    "Dear Customer, please find your monthly statement attached.\n"
)


def make_plain_pdf(tmp_path, name="plain.pdf"):
    p = tmp_path / name
    # Minimal valid PDF 1.4
    p.write_bytes(
        b"%PDF-1.4\n"
        b"1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n"
        b"2 0 obj<</Type/Pages/Count 1/Kids[3 0 R]>>endobj\n"
        b"3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]>>endobj\n"
        b"xref\n0 4\n0000000000 65535 f \n0000000009 00000 n \n"
        b"0000000054 00000 n \n0000000107 00000 n \n"
        b"trailer<</Size 4/Root 1 0 R>>\nstartxref\n171\n%%EOF\n"
    )
    return p.read_bytes()


def make_enc_pdf(tmp_path, password, name="sbi_stmt.pdf"):
    plain = tmp_path / ("raw_" + name)
    plain.write_bytes(make_plain_pdf(tmp_path, "src_" + name))
    enc = tmp_path / name
    if HAVE_QPDF:
        subprocess.run(
            [QPDF, "--empty", "--encrypt", password, password, "256", "--", str(enc)],
            check=True,
            capture_output=True,
        )
        return enc.read_bytes()
    return b"%PDF-1.4\n/Encrypt\n%%EOF\n"


@pytest.fixture
def env(tmp_path, monkeypatch):
    data = tmp_path / "data"
    state = data / "state"
    results = data / "results"
    cons = data / "console"
    reqs = cons / "requests"
    for d in (state, results, cons, reqs):
        d.mkdir(parents=True, exist_ok=True)

    flows_p = data / "flows.json"
    flows_p.write_text(json.dumps({"version": 3, "flows": []}))

    monkeypatch.setattr(paths, "DATA_DIR", str(data))
    monkeypatch.setattr(paths, "STATE_DIR", str(state))
    monkeypatch.setattr(paths, "RESULTS_DIR", str(results))
    monkeypatch.setattr(paths, "CONSOLE_DIR", str(cons))

    monkeypatch.setattr(attach, "SECRETS_FILE", str(state / "secrets.json"))
    monkeypatch.setattr(attach, "KEY_FILE", str(state / "secrets.key"))
    monkeypatch.setattr(attach, "RESULTS_DIR", str(results))
    monkeypatch.setattr(attach, "DERIVED_FILE", str(state / "derived.json"))
    monkeypatch.setattr(author, "DEFAULT_FLOWS", str(flows_p))
    monkeypatch.setattr(engine, "DATA_DIR", str(data))
    monkeypatch.setattr(engine, "STATE_DIR", str(state))
    monkeypatch.setattr(engine, "RESULTS_DIR", str(results))
    monkeypatch.setattr(engine, "ENGINE_STATE", str(state / "engine.json"))
    monkeypatch.setattr(engine, "NOTIFY_LOG", str(state / "notify.jsonl"))
    monkeypatch.setattr(engine, "BOT_QUEUE_DIR", str(state / "bot_queue"))
    monkeypatch.setattr(capture, "STATE_DIR", str(state))
    monkeypatch.setattr(capture, "SEEN_FILE", str(state / "capture_seen.json"))
    monkeypatch.setattr(capture, "PENDING_FILE", str(state / "capture_pending.json"))
    monkeypatch.setattr(router, "SEEN_FILE", str(state / "router_seen.json"))
    monkeypatch.setattr(rules_email, "SEEN_FILE", str(state / "rules_seen.json"))
    monkeypatch.setattr(rules_email, "PENDING_FILE", str(state / "rules_pending.json"))
    monkeypatch.setattr(console, "CONSOLE_DIR", str(cons))
    monkeypatch.setattr(console, "SNAPSHOT_FILE", str(cons / "flows.json"))
    monkeypatch.setattr(console, "REQUESTS_DIR", str(reqs))
    monkeypatch.setattr(console, "DONE_DIR", str(reqs / "done"))
    monkeypatch.setattr(console, "CHANGES_DIR", str(cons / "changes"))
    monkeypatch.setattr(runlog, "LOG_FILE", str(state / "runs.jsonl"))

    sent_replies = []
    monkeypatch.setattr(rules_email, "send_reply", lambda mid, body: sent_replies.append((str(mid), body)))

    sent_pushes = []
    def fake_push(title, body, prompt, thread, extra=None, auto_send=True, dry_run=False, **kw):
        if not dry_run:
            sent_pushes.append({
                "title": title, "body": body, "prompt": prompt,
                "thread": thread, "extra": extra or {}, "auto_send": auto_send,
            })
        return [("iPhone", 200, "")]
    monkeypatch.setattr(push_notify, "send_chat_prompt", fake_push)

    return {
        "data": data, "state": state, "results": results,
        "flows": str(flows_p), "console": cons, "requests": reqs,
        "replies": sent_replies, "pushes": sent_pushes,
    }


def _wire_inbox(monkeypatch, msgs, att_bytes=None):
    att_bytes = att_bytes or {}
    by_id = {m["id"]: m for m in msgs}
    monkeypatch.setattr(companion, "list_inbox", lambda limit=25: [{"id": m["id"]} for m in msgs[:limit]])
    monkeypatch.setattr(companion, "read_one", lambda mid: dict(by_id[str(mid)]))
    def fake_fetch(mid, manifest):
        out = []
        for a in manifest:
            name = a.get("name") or a.get("filename")
            raw = att_bytes.get((str(mid), name))
            if raw is not None:
                out.append({"name": name, "b64": base64.b64encode(raw).decode("ascii")})
        return out
    monkeypatch.setattr(companion, "fetch_attachments", fake_fetch)


def test_sbi_forward_password_chat_save_unlock_suggest_approve_e2e(env, monkeypatch, tmp_path):
    """Full E2E: SBI forward -> missing secret -> APNs chat push -> save secret -> unlock -> suggest rule -> approve -> auto-route."""
    pdf = make_enc_pdf(tmp_path, "SBI2026!", "SBI_Dec_2026.pdf")
    msg1 = {
        "id": "m-sbi-1",
        "from": SENDER,
        "subject": "Fwd: Your SBI Account Statement for December 2026",
        "body": SBI_FWD_BODY,
        "attachments": [{"name": "SBI_Dec_2026.pdf"}],
    }
    _wire_inbox(monkeypatch, [msg1], {("m-sbi-1", "SBI_Dec_2026.pdf"): pdf})

    # 1. First poll: detects encrypted SBI PDF, secret "sbi" missing -> parks pending capture + sends APNs chat push
    recs = capture.poll(flows_path=env["flows"], people_path="none")
    assert recs[0]["action"] == "asked"
    assert recs[0]["secret"] == "sbi"
    assert recs[0]["reason"] == "missing_secret"
    assert len(env["pushes"]) == 1
    p = env["pushes"][0]
    assert p["auto_send"] is True
    assert p["extra"]["capture_id"] == "m-sbi-1"
    assert p["extra"]["secret"] == "sbi"
    assert "attach.py secret set sbi --stdin" in p["prompt"]
    assert "capture.py complete m-sbi-1" in p["prompt"]

    # Console snapshot exposes the pending capture with the exact prompt
    snap = console.snapshot(flows_path=env["flows"])
    assert len(snap["captures"]) == 1
    assert snap["captures"][0]["secret"] == "sbi"
    assert snap["captures"][0]["status"] == "needs_password"
    assert snap["captures"][0]["enc_names"] == ["SBI_Dec_2026.pdf"]

    # 2. Idempotent re-poll does NOT spam duplicate push notifications
    capture.poll(flows_path=env["flows"], people_path="none")
    assert len(env["pushes"]) == 1

    # 3. Hermes saves the secret via attach.secret_set and runs capture.complete_pending
    attach.secret_set("sbi", "SBI2026!")
    comp = capture.complete_pending("m-sbi-1", flows_path=env["flows"], refresh_console=True)
    assert comp["ok"] is True
    assert "flow" in comp
    if HAVE_QPDF:
        assert len(comp["unlocked"]) == 1

    # Pending capture cleared, suggested rule parked, rule-suggested push sent
    snap2 = console.snapshot(flows_path=env["flows"])
    assert snap2["captures"] == []
    assert len(snap2["pending"]) == 1
    rule = snap2["pending"][0]
    assert rule["secret"] == "sbi"
    assert rule["via"] == "capture"
    assert rule["match"]["from"] == ["cbssbi.cas@alerts.sbi.co.in"]
    # Month/year ("december", "2026") stripped from match.subject so future months match!
    assert "december" not in rule["match"]["subject"]
    assert "2026" not in rule["match"]["subject"]
    assert "statement" in rule["match"]["subject"]
    assert len(env["pushes"]) == 2
    assert env["pushes"][1]["extra"]["rule_slug"] == rule["slug"]

    # 4. Approve the suggested rule via console request
    (env["requests"] / "01-approve.json").write_text(json.dumps({
        "action": "approve", "slug": rule["slug"]
    }))
    applied = console.apply(flows_path=env["flows"])
    assert applied[0]["ok"] is True
    armed = engine.load_flows(env["flows"])
    assert len(armed) == 1 and armed[0]["id"] == rule["slug"]

    # 5. Next month's SBI forward auto-routes through router.py without re-asking for password!
    pdf2 = make_enc_pdf(tmp_path, "SBI2026!", "SBI_Jan_2027.pdf")
    msg2 = {
        "id": "m-sbi-2",
        "from": SENDER,
        "subject": "Fwd: Your SBI Account Statement for January 2027",
        "body": SBI_FWD_BODY.replace("December 2026", "January 2027"),
        "attachments": [{"name": "SBI_Jan_2027.pdf"}],
    }
    _wire_inbox(monkeypatch, [msg1, msg2], {
        ("m-sbi-1", "SBI_Dec_2026.pdf"): pdf,
        ("m-sbi-2", "SBI_Jan_2027.pdf"): pdf2,
    })
    runs, _ = router.poll(flows_path=env["flows"], people_path="none")
    assert any(r["message_id"] == "m-sbi-2" and r["status"] == "done" for r in runs)
    # Capture skips m-sbi-2 because router handled it; no extra push!
    capture.poll(flows_path=env["flows"], people_path="none")
    assert len(env["pushes"]) == 2


def test_existing_flow_missing_secret_triggers_chat_push(env, monkeypatch, tmp_path):
    """When an already-armed flow (like sbi-statement) fails unlock due to missing secret, router surfaces it to capture + push."""
    flows_doc = {
        "version": 3,
        "flows": [{
            "id": "sbi-statement",
            "name": "SBI statement",
            "enabled": True,
            "watch_mailbox": "active",
            "reply_mailbox": "agent",
            "match": {"subject": ["statement"], "from": ["sbi"]},
            "steps": [
                {"type": "attachment", "require": True},
                {"type": "unlock", "secret": "sbi"},
                {"type": "save", "dir": "results/sbi-statement"},
                {"type": "notify", "text": "SBI statement: {subject}"},
            ],
        }],
    }
    open(env["flows"], "w").write(json.dumps(flows_doc))
    pdf = make_enc_pdf(tmp_path, "SBI2026!", "SBI_Dec.pdf")
    msg = {
        "id": "m-flow-1",
        "from": SENDER,
        "subject": "Fwd: SBI Statement",
        "body": SBI_FWD_BODY,
        "attachments": [{"name": "SBI_Dec.pdf"}],
    }
    _wire_inbox(monkeypatch, [msg], {("m-flow-1", "SBI_Dec.pdf"): pdf})

    # Router matches sbi-statement, unlock fails (secret 'sbi' missing) -> records pending capture + sends push ONCE
    router.poll(flows_path=env["flows"], people_path="none")
    pend = capture.load_pending()["pending"]
    assert "m-flow-1" in pend
    assert pend["m-flow-1"]["flow_id"] == "sbi-statement"
    assert pend["m-flow-1"]["secret"] == "sbi"
    assert len(env["pushes"]) == 1

    # Re-polling router before password is saved does NOT duplicate push
    router.poll(flows_path=env["flows"], people_path="none")
    assert len(env["pushes"]) == 1

    # Save secret -> complete_pending unlocks & clears pending capture
    attach.secret_set("sbi", "SBI2026!")
    comp = capture.complete_pending("m-flow-1", flows_path=env["flows"])
    assert comp["ok"] is True
    assert comp["flow_id"] == "sbi-statement"
    assert "m-flow-1" not in capture.load_pending()["pending"]


@pytest.mark.skipif(not HAVE_QPDF, reason="qpdf required for wrong-password test")
def test_wrong_stored_password_triggers_chat_update_and_recovers(env, monkeypatch, tmp_path):
    """If a stored secret fails to unlock, capture parks reason='wrong_password' and pushes to update it."""
    attach.secret_set("sbi", "OLD_WRONG_PW")
    pdf = make_enc_pdf(tmp_path, "NEW_GOOD_PW", "stmt.pdf")
    msg = {
        "id": "m-wrong-1",
        "from": SENDER,
        "subject": "Fwd: SBI Statement",
        "body": SBI_FWD_BODY,
        "attachments": [{"name": "stmt.pdf"}],
    }
    _wire_inbox(monkeypatch, [msg], {("m-wrong-1", "stmt.pdf"): pdf})

    recs = capture.poll(flows_path=env["flows"], people_path="none")
    assert recs[0]["action"] == "asked"
    assert recs[0]["reason"] == "wrong_password"
    assert len(env["pushes"]) == 1
    assert "didn't unlock" in env["pushes"][0]["body"]

    # Update secret with correct password -> complete_pending succeeds
    attach.secret_set("sbi", "NEW_GOOD_PW")
    comp = capture.complete_pending("m-wrong-1", flows_path=env["flows"])
    assert comp["ok"] is True
    assert len(comp["unlocked"]) == 1


def test_non_encrypted_forward_saves_and_suggests_rule_directly(env, monkeypatch, tmp_path):
    pdf = make_plain_pdf(tmp_path, "receipt.pdf")
    msg = {
        "id": "m-plain-1",
        "from": SENDER,
        "subject": "Fwd: Monthly Receipt",
        "body": "---------- Forwarded message ---------\nFrom: billing@acme.io\nSubject: Monthly Receipt\n\nAttached.",
        "attachments": [{"name": "receipt.pdf"}],
    }
    _wire_inbox(monkeypatch, [msg], {("m-plain-1", "receipt.pdf"): pdf})

    recs = capture.poll(flows_path=env["flows"], people_path="none")
    assert recs[0]["action"] == "offered"
    assert capture.load_pending()["pending"] == {}
    assert len(rules_email.load_pending()["pending"]) == 1
    assert len(env["pushes"]) == 1


def test_non_allowlisted_sender_ignored_completely(env, monkeypatch, tmp_path):
    pdf = make_enc_pdf(tmp_path, "pw", "stmt.pdf")
    msg = {
        "id": "m-stranger-1",
        "from": "Random <stranger@evil.example>",
        "subject": "Fwd: SBI Statement",
        "body": SBI_FWD_BODY,
        "attachments": [{"name": "stmt.pdf"}],
    }
    _wire_inbox(monkeypatch, [msg], {("m-stranger-1", "stmt.pdf"): pdf})

    recs = capture.poll(flows_path=env["flows"], people_path="none")
    assert recs[0]["action"] == "sender"
    assert env["pushes"] == []
    assert env["replies"] == []
    assert capture.load_pending()["pending"] == {}


def test_console_dismiss_capture_and_apple_mail_forward_fallback(env, monkeypatch, tmp_path):
    # Forward without standard Gmail banner (subject starts with Fwd:, body has From:/Subject:)
    fwd = router.extract_forwarded({
        "subject": "Fwd: HDFC Card Statement",
        "body": "From: alerts@hdfcbank.net\nDate: Dec 18, 2026\nSubject: HDFC Card Statement\n\nHi",
    })
    assert fwd is not None
    assert fwd["from"] == "alerts@hdfcbank.net"
    assert capture.secret_name(fwd["from"], fwd["subject"]) == "hdfc"

    # Dismiss capture via console request
    pend = capture.load_pending()
    pend["pending"]["m-dismiss"] = {"id": "m-dismiss", "secret": "hdfc", "orig_subject": "HDFC"}
    capture.save_pending(pend)
    (env["requests"] / "01-dismiss.json").write_text(json.dumps({
        "action": "dismiss-capture", "id": "m-dismiss"
    }))
    recs = console.apply(flows_path=env["flows"])
    assert recs[0]["ok"] is True
    assert "m-dismiss" not in capture.load_pending()["pending"]
