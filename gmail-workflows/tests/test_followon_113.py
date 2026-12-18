"""Regression tests for forwarded SBI statement 1-13 follow-on bugs.

1. engine.matches: AND across non-empty match keys (see test_engine.py).
2. router: per-(flow, message) failure tracking -- an unrelated flow that
   succeeds on the same message must not hide a failed unlock, and the
   message must be parked as Needs password.
3. companion: attachment manifest name null -> recover filename from the
   get_attachment resource uri / PDF mime / %PDF- magic so unlock and
   encryption detection treat it as a PDF.
"""
import pytest
import base64
import json

import attach
import capture
import companion
import engine
import console
import router

import os
import shutil
import subprocess

import author
import paths
import push_notify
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

SBI_FLOW = {
    "id": "sbi-statement", "name": "SBI statement", "enabled": True,
    "watch_mailbox": "active", "reply_mailbox": "agent",
    "match": {"subject": ["statement"], "from": ["sbi", "state bank"]},
    "steps": [{"type": "attachment", "require": True},
              {"type": "unlock", "secret": "sbi"},
              {"type": "save", "dir": "results/sbi-statement"},
              {"type": "notify", "text": "SBI statement: {subject}"}],
}
GMAILER = {
    "id": "gmailer-roundtrip", "name": "Gmailer roundtrip",
    "watch_mailbox": "active", "reply_mailbox": "agent",
    "match": {"subject": ["gmailer"], "from": ["mazin.biviji1"]},
    "steps": [{"type": "notify", "text": "g"}],
}
# Old-style OR semantics let any flow whose "from" matches the forwarder fire.
FROM_ONLY_ANY = {
    "id": "from-mazin-any", "name": "From Mazin any",
    "watch_mailbox": "active", "reply_mailbox": "agent",
    "match": {"from": ["mazin.biviji1"]},
    "steps": [{"type": "notify", "text": "m"}],
}

RESOURCE_URI = "attachment://1-13/0/L%24719889260%2408122026.pdf"


def _resource_rpc(pdf, uri=RESOURCE_URI, mime="application/pdf"):
    def fake_rpc(method, params, req_id, **kw):
        assert params["name"] == "get_attachment"
        return {"jsonrpc": "2.0", "id": req_id, "result": {"content": [{
            "type": "resource",
            "resource": {"uri": uri, "mimeType": mime,
                         "blob": base64.b64encode(pdf).decode()}}]}}
    return fake_rpc


def _msg(mid="1-13", name=None):
    return {"id": mid, "from": SENDER,
            "subject": "Fwd: Statement of Account for Folio No. XXXXX177 in SBI Mutual Fund",
            "body": SBI_FWD_BODY,
            "attachments": [{"index": 0, "name": name, "type": None, "size": 100}]}


def _wire(monkeypatch, msgs, pdf):
    by_id = {m["id"]: m for m in msgs}
    monkeypatch.setattr(companion, "list_inbox",
                        lambda limit=25: [{"id": m["id"]} for m in msgs[:limit]])
    monkeypatch.setattr(companion, "read_one", lambda mid: json.loads(json.dumps(by_id[str(mid)])))
    monkeypatch.setattr(companion, "_rpc", _resource_rpc(pdf))


def test_null_name_recovered_from_resource_uri(monkeypatch, tmp_path):
    pdf = make_enc_pdf(tmp_path, "pw", "x.pdf")
    monkeypatch.setattr(companion, "_rpc", _resource_rpc(pdf))
    got = companion.fetch_attachments("1-13", [{"index": 0, "name": None}])
    assert got[0]["name"] == "L$719889260$08122026.pdf"
    assert capture.encrypted_names(got) == ["L$719889260$08122026.pdf"]


def test_null_name_pdf_mime_or_magic_fallback(monkeypatch, tmp_path):
    pdf = make_enc_pdf(tmp_path, "pw", "x.pdf")
    # uri without a filename: fall back to mimeType application/pdf
    monkeypatch.setattr(companion, "_rpc", _resource_rpc(pdf, uri="attachment://1-13/0"))
    got = companion.fetch_attachments("1-13", [{"index": 0, "name": None}])
    assert got[0]["name"] == "attachment.pdf"
    # no resource metadata at all: fall back to %PDF- magic bytes
    monkeypatch.setattr(companion, "_rpc", lambda *a, **k: {"result": {"content": [
        {"type": "text", "text": json.dumps({"b64": base64.b64encode(pdf).decode()})}]}})
    got = companion.fetch_attachments("1-13", [{"index": 0, "name": ""}])
    assert got[0]["name"] == "attachment.pdf"


def test_named_attachment_keeps_its_name(monkeypatch, tmp_path):
    pdf = make_enc_pdf(tmp_path, "pw", "x.pdf")
    monkeypatch.setattr(companion, "_rpc", _resource_rpc(pdf))
    got = companion.fetch_attachments("1-13", [{"index": 0, "name": "mine.pdf"}])
    assert got[0]["name"] == "mine.pdf"


def test_null_name_encrypted_pdf_unlocks_with_secret(monkeypatch, tmp_path, env):
    import shutil
    if not shutil.which("qpdf") and not __import__("os").path.exists(
            __import__("os").path.expanduser("~/bin/qpdf")):
        import pytest
        pytest.skip("qpdf required")
    pdf = make_enc_pdf(tmp_path, "SBI2026!", "x.pdf")
    monkeypatch.setattr(companion, "_rpc", _resource_rpc(pdf))
    got = companion.fetch_attachments("1-13", [{"index": 0, "name": None}])
    attach.secret_set("sbi", "SBI2026!")
    res = attach.unlock_payload({"message_id": "1-13", "rule": "sbi", "attachments": got},
                                secret_name_override="sbi")
    statuses = [r["status"] for r in res["results"]]
    assert "unlocked" in statuses, res
    assert not any(r.get("detail") == "not a pdf" for r in res["results"])


def test_failed_unlock_parked_even_when_other_flow_succeeds(env, monkeypatch, tmp_path):
    flows = {"version": 3, "flows": [SBI_FLOW, GMAILER, FROM_ONLY_ANY]}
    open(env["flows"], "w").write(json.dumps(flows))
    pdf = make_enc_pdf(tmp_path, "SBI2026!", "x.pdf")
    _wire(monkeypatch, [_msg()], pdf)

    router.poll(flows_path=env["flows"], people_path="none")

    runs = engine_runs()
    # gmailer-roundtrip (from+subject) must NOT fire on the SBI forward
    assert "gmailer-roundtrip:1-13" not in runs
    # the from-only flow does succeed on the same message ...
    assert runs.get("from-mazin-any:1-13", {}).get("status") == "done"
    # ... but sbi-statement failed unlock (no 'sbi' secret) and is parked
    assert runs.get("sbi-statement:1-13", {}).get("status") != "done"
    pend = capture.load_pending()["pending"]
    assert "1-13" in pend, pend
    assert pend["1-13"]["status"] == "needs_password"
    assert pend["1-13"]["secret"] == "sbi"
    assert pend["1-13"]["flow_id"] == "sbi-statement"
    assert len(env["pushes"]) == 1
    # not marked completely done while waiting on unlock
    assert "1-13" not in router.load_seen()["seen"]

    # console snapshot exposes it under captures (Needs password)
    console.snapshot(flows_path=env["flows"])
    snap = json.loads((env["console"] / "flows.json").read_text())
    caps = {c.get("id"): c for c in snap.get("captures", [])}
    assert "1-13" in caps, snap.get("captures")

    # re-poll: no duplicate push
    router.poll(flows_path=env["flows"], people_path="none")
    assert len(env["pushes"]) == 1


def engine_runs():
    import engine
    return engine.load_engine_state().get("runs", {})
