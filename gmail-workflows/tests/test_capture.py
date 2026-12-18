#!/usr/bin/env python3
"""Tests for capture.py -- intuitive capture loop (gmail-flows-v4 S9).

No network, no repo/live state: companion.list_inbox/read_one/
fetch_attachments and rules_email.send_reply are fakes; the capture
seen/pending, rules_email pending/seen, flows and the secret store live in
tmp_path only; runlog.log is a spy. The unlock leg uses a real qpdf-encrypted
fixture built in-tmp (skipped when no qpdf binary exists).
"""
import json
import os
import shutil
import subprocess
import urllib.request

import pytest

import attach
import author
import capture
import companion
import engine
import paths
import runlog
import rules_email

SENDER = "Mazin Biviji <mazin.biviji1@gmail.com>"
BOT = "bot26 <mazinbot26@gmail.com>"
STRANGER = "Stranger <s@example.com>"

FWD_BODY = ("---------- Forwarded message ---------\n"
            "From: SBI <noreply@sbi.co.in>\n"
            "Date: Tue, 1 Dec 2026 at 09:00\n"
            "Subject: January statement\n\n"
            "please find attached.\n")

MIN_PDF = b"""%PDF-1.4
1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj
3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] >> endobj
trailer << /Root 1 0 R /Size 4 >>
%%EOF
"""

HAVE_QPDF = bool(shutil.which("qpdf") or
                 os.path.exists(os.path.join(os.path.expanduser("~"),
                                             "bin", "qpdf")))


def mail(mid, subject, body="", sender=SENDER, atts=None):
    return {"id": mid, "from": sender, "subject": subject,
            "date": "2026-12-18T00:00:00Z", "body": body,
            "attachments": [{"index": i, "name": n, "type": "pdf",
                             "size": 100}
                            for i, n in enumerate(atts or [])]}


@pytest.fixture
def env(tmp_path, monkeypatch):
    files = {
        "capture_seen": str(tmp_path / "capture_seen.json"),
        "capture_pending": str(tmp_path / "capture_pending.json"),
        "rules_pending": str(tmp_path / "rules_pending.json"),
        "rules_seen": str(tmp_path / "rules_seen.json"),
        "flows": str(tmp_path / "flows.json"),
        "secrets": str(tmp_path / "secrets.json"),
        "secrets_key": str(tmp_path / "secrets.key"),
        "key_file": str(tmp_path / "secrets.key"),
        "derived": str(tmp_path / "derived.json"),
        "results": str(tmp_path / "results"),
        "runlog": str(tmp_path / "runs.jsonl"),
    }
    with open(files["flows"], "w") as f:
        json.dump({"version": 3, "flows": []}, f)
    monkeypatch.setattr(attach, "SECRETS_FILE", files["secrets"])
    monkeypatch.setattr(attach, "KEY_FILE", files["key_file"])
    monkeypatch.setattr(attach, "DERIVED_FILE", files["derived"])
    monkeypatch.setattr(attach, "RESULTS_DIR", files["results"])
    monkeypatch.setattr(attach, "DATA_DIR", str(tmp_path))
    monkeypatch.setattr(paths, "RESULTS_DIR", files["results"])
    monkeypatch.setattr(paths, "DATA_DIR", str(tmp_path))
    replies, logs = [], []

    def fake_reply(msg_id, markdown):
        replies.append((str(msg_id), markdown))
        return {"ok": True}

    def fake_log(workflow, ids, actions, outcome, detail=None, path=None):
        logs.append({"workflow": workflow, "ids": ids, "actions": actions,
                     "outcome": outcome})
        return {"run": 1}

    monkeypatch.setattr(rules_email, "send_reply", fake_reply)
    monkeypatch.setattr(runlog, "log", fake_log)
    env = dict(files, replies=replies, logs=logs)
    env["inbox"] = []
    return env


def set_inbox(env, monkeypatch, messages, att_bytes=None):
    """Fake inbox: list/read/fetch, with b64 payloads for attachments."""
    by_id = {m["id"]: m for m in messages}
    env["inbox"] = list(messages)

    def fake_inbox(limit=25):
        return [{"id": m["id"]} for m in messages[:limit]]

    def fake_read(msg_id):
        import base64
        m = dict(by_id[str(msg_id)])
        return m

    def fake_fetch(mid, manifest):
        out = []
        for i, att in enumerate(manifest or []):
            key = (str(mid), att.get("name"))
            data = (att_bytes or {}).get(key)
            if data is None:
                out.append({"name": att.get("name"), "error": "none"})
                continue
            import base64 as b64mod
            out.append({"name": att.get("name"),
                        "b64": b64mod.b64encode(data).decode()})
        return out

    monkeypatch.setattr(companion, "list_inbox", fake_inbox)
    monkeypatch.setattr(companion, "read_one", fake_read)
    monkeypatch.setattr(companion, "fetch_attachments", fake_fetch)
    return fake_fetch


def cap_poll(env, **kw):
    kw.setdefault("seen_path", env["capture_seen"])
    kw.setdefault("pending_path", env["capture_pending"])
    kw.setdefault("rules_pending_path", env["rules_pending"])
    kw.setdefault("people_path", "none")
    kw.setdefault("log_path", env["runlog"])
    kw.setdefault("flows_path", env["flows"])
    return capture.poll(**kw)


def rules_poll(env, **kw):
    kw.setdefault("pending_path", env["rules_pending"])
    kw.setdefault("seen_path", env["rules_seen"])
    kw.setdefault("flows_path", env["flows"])
    kw.setdefault("secrets_path", env["secrets"])
    kw.setdefault("log_path", env["runlog"])
    return rules_email.poll(**kw)


def make_enc_pdf(tmp_path, password):
    src = tmp_path / "plain.pdf"
    dst = tmp_path / "enc.pdf"
    src.write_bytes(MIN_PDF)
    qpdf = shutil.which("qpdf") or os.path.join(os.path.expanduser("~"),
                                                "bin", "qpdf")
    r = subprocess.run([qpdf, "--encrypt", password, password, "256", "--",
                        str(src), str(dst)], capture_output=True)
    assert r.returncode in (0, 3), r.stderr
    return dst.read_bytes()


# ------------------------------------------------------------------ naming

def test_secret_name_derives_from_sender_and_subject():
    a = capture.secret_name("SBI <noreply@sbi.co.in>", "January statement!")
    b = capture.secret_name("SBI <noreply@sbi.co.in>", "February statement!")
    assert a == b == "sbi"
    assert capture.secret_name("", "")  # still a usable, non-empty name


def test_norm_subject_strips_reply_and_forward_prefixes():
    assert capture.norm_subject("Re: Fwd: January statement") == \
        "january statement"
    assert capture.norm_subject("[BULK] January statement") == \
        "january statement"
    assert capture.norm_subject("January statement") == "january statement"


def test_extract_password_tolerates_quotes_and_noise():
    body = "sure thing\npassword: my secret pw!\n> password quoted"
    assert capture.extract_password(body) == "my secret pw!"
    assert capture.extract_password("no pw here") is None


# ------------------------------------------------- ask on missing secret

def test_ask_on_missing_secret(env, monkeypatch, tmp_path):
    pdf = make_enc_pdf(tmp_path, "pw123") if HAVE_QPDF else b"%PDF-enc"
    set_inbox(env, monkeypatch,
              [mail("m1", "Jan statement", FWD_BODY, atts=["stmt.pdf"])],
              att_bytes={("m1", "stmt.pdf"): pdf})
    recs = cap_poll(env)
    assert [r["action"] for r in recs] == ["asked"]
    rec = recs[0]
    assert rec["secret"] == capture.secret_name("SBI <noreply@sbi.co.in>",
                                                "January statement")
    # the ask is a reply on the sender's thread, asking for the password
    assert env["replies"][0][0] == "m1"
    md = env["replies"][0][1]
    assert "password" in md and rec["secret"] in md
    # pending round-trip recorded, plain flow not offered yet
    pend = capture.load_pending(env["capture_pending"])["pending"]
    assert "m1" in pend and pend["m1"]["secret"] == rec["secret"]
    assert rules_email.load_pending(env["rules_pending"])["pending"] == {}
    seen = capture.load_seen(env["capture_seen"])["seen"]
    assert "run:m1" in seen and "ask:m1" in seen
    assert env["logs"][0]["workflow"] == "capture"

    # second pass: no repeat ask (dedupe per message+stage)
    n = len(env["replies"])
    cap_poll(env)
    assert len(env["replies"]) == n


# ------------------------------- password reply arms secret + processes

@pytest.mark.skipif(not HAVE_QPDF, reason="qpdf not available")
def test_password_reply_stores_unlocks_and_offers_rule(env, monkeypatch,
                                                       tmp_path):
    pdf = make_enc_pdf(tmp_path, "pw123")
    set_inbox(env, monkeypatch,
              [mail("m1", "Jan statement", FWD_BODY, atts=["stmt.pdf"])],
              att_bytes={("m1", "stmt.pdf"): pdf})
    cap_poll(env)  # the ask
    set_inbox(env, monkeypatch,
              [mail("m1", "Jan statement", FWD_BODY, atts=["stmt.pdf"]),
               mail("m2", "Re: Jan statement", "sure!\npassword pw123")],
              att_bytes={("m1", "stmt.pdf"): pdf})
    recs = [r for r in cap_poll(env) if r["action"] == "pw-applied"]
    assert len(recs) == 1 and recs[0]["orig"] == "m1"

    secret = capture.secret_name("SBI <noreply@sbi.co.in>",
                                 "January statement")
    assert attach.secret_names() == [secret]
    assert attach.secret_value(secret) == "pw123"  # stored round-trippable
    # unlock really ran: derived index + unlocked pdf on disk
    derived = json.load(open(env["derived"]))["derived"]
    assert "m1/stmt.pdf" in derived
    unlocked = os.path.join(env["results"], os.pardir,
                            derived["m1/stmt.pdf"]["file"])
    unlocked = os.path.normpath(unlocked)
    assert os.path.exists(unlocked) and open(unlocked, "rb").read(5) == b"%PDF-"
    # capture pending consumed; the offer carries the draft rule
    assert capture.load_pending(env["capture_pending"])["pending"] == {}
    offers = [r for r in env["replies"] if r[0] == "m1" and
              "Make this a rule?" in r[1]]
    assert offers and "approve %s" % _parked_slug(env) in offers[0][1]
    seen = capture.load_seen(env["capture_seen"])["seen"]
    assert "pw:m2" in seen and "offer:m1" in seen

    # third pass: nothing repeats
    n = len(env["replies"])
    cap_poll(env)
    assert len(env["replies"]) == n


def _parked_slug(env):
    pend = json.load(open(env["rules_pending"]))["pending"]
    assert len(pend) == 1
    return next(iter(pend))


def test_draft_rule_shape_and_parking(env, monkeypatch, tmp_path):
    pdf = make_enc_pdf(tmp_path, "pw123") if HAVE_QPDF else b"%PDF-x"
    set_inbox(env, monkeypatch,
              [mail("m1", "Jan statement", FWD_BODY, atts=["stmt.pdf"])],
              att_bytes={("m1", "stmt.pdf"): pdf})
    cap_poll(env)
    set_inbox(env, monkeypatch,
              [mail("m1", "Jan statement", FWD_BODY, atts=["stmt.pdf"]),
               mail("m2", "Re: Jan statement", "password pw123")],
              att_bytes={("m1", "stmt.pdf"): pdf})
    cap_poll(env)
    pend = json.load(open(env["rules_pending"]))["pending"]
    slug = _parked_slug(env)
    flow = pend[slug]["flow"]
    assert pend[slug]["from"] == SENDER  # approve-by-reply sender convention
    # shape: sender / subject-contains / attachment (+unlock) / save
    assert flow["match"]["from"] == ["noreply@sbi.co.in"]
    assert "statement" in flow["match"]["subject"]
    assert [s["type"] for s in flow["steps"]] == \
        ["attachment", "unlock", "save", "notify"]
    assert flow["steps"][1]["secret"] == capture.secret_name(
        "SBI <noreply@sbi.co.in>", "January statement")
    engine.validate_flow(flow)  # parks only valid flows
    assert flow["id"].startswith("captured-january-statement-")


# --------------------------------------------- offer after plain manual run

def test_offer_after_manual_run_without_secret(env, monkeypatch):
    set_inbox(env, monkeypatch,
              [mail("m1", "Weekly newsletter", "plain body",
                    atts=["notes.pdf"])],
              att_bytes={("m1", "notes.pdf"): b"%PDF-1.4 plain"})
    recs = cap_poll(env)
    assert [r["action"] for r in recs] == ["offered"]
    # lighter offer, same approve convention, one-off saves recorded
    md = env["replies"][0][1]
    assert "Want this every time?" in md
    assert "Make this a rule?" not in md
    assert "approve %s" % _parked_slug(env) in md
    assert recs[0]["saved"] == ["results/capture/m1/notes.pdf"]
    assert os.path.exists(os.path.join(env["results"], "capture", "m1",
                                       "notes.pdf"))
    # no unlock leg ran: no derived entries, secret store untouched
    assert not os.path.exists(env["derived"])
    # second pass: no repeat offer
    n = len(env["replies"])
    cap_poll(env)
    assert len(env["replies"]) == n


# -------------------------------------------------------- approve-by-reply

def test_approve_by_reply_arms_via_rules_email(env, monkeypatch):
    set_inbox(env, monkeypatch,
              [mail("m1", "Weekly newsletter", "plain body",
                    atts=["notes.pdf"])])
    cap_poll(env)
    slug = _parked_slug(env)
    # the approval is a plain reply - the SAME convention as rules_email
    set_inbox(env, monkeypatch,
              [mail("m1", "Weekly newsletter", "plain body",
                    atts=["notes.pdf"]),
               mail("m2", "Re: Weekly newsletter", "approve %s" % slug)])
    recs = rules_poll(env)
    armed = [r for r in recs if r["action"] == "armed"]
    assert armed and armed[0]["flow"] == slug
    flows = engine.load_flows(env["flows"])  # armed & re-validated
    assert [f["id"] for f in flows] == [slug]
    assert any("armed flow %s" % slug in md
               for _, md in env["replies"])
    # capture never re-offers the same mail; the armed flow now routes it
    set_inbox(env, monkeypatch,
              [mail("m1", "Weekly newsletter", "plain body",
                    atts=["notes.pdf"])])
    assert [r["action"] for r in cap_poll(env)] == []


# ------------------------------------------------------------- guard rails

def test_routed_self_and_stranger_never_capture_processed(env, monkeypatch):
    with open(env["flows"], "w") as f:
        json.dump({"version": 3, "flows": [{
            "id": "news", "name": "News", "watch_mailbox": "active",
            "reply_mailbox": "agent",
            "match": {"subject": ["newsletter"], "from": [], "participant": []},
            "steps": [{"type": "notify", "text": "got one"}]}]}, f)
    set_inbox(env, monkeypatch, [
        mail("m1", "The weekly newsletter", "body"),       # router's domain
        mail("m2", "hi", "body", sender=BOT),              # bot's own mail
        mail("m3", "hi", "body", sender=STRANGER),         # untrusted
        mail("m4", "rule: x", "name: x\nmatch from: a@b\nnotify hi"),
    ])
    recs = cap_poll(env)
    by_id = {r["id"]: r["action"] for r in recs}
    assert by_id == {"m1": "routed", "m2": "self", "m3": "sender",
                     "m4": "rule-mail"}
    assert env["replies"] == []  # no mail sent at all
    seen = capture.load_seen(env["capture_seen"])["seen"]
    assert {"routed:m1", "self:m2", "sender:m3", "rule-mail:m4"} <= set(seen)
    # and a stranger's unmatched mail gets no reply either
    set_inbox(env, monkeypatch, [mail("m5", "locked thing", FWD_BODY,
                                      sender=STRANGER, atts=["a.pdf"])])
    recs = cap_poll(env)
    assert recs[-1]["action"] == "sender"
    assert env["replies"] == []


def test_forward_view_drives_the_draft_not_the_envelope(env, monkeypatch):
    # forward envelope is mazin; the rule must match the ORIGINAL sender
    set_inbox(env, monkeypatch,
              [mail("m1", "Fwd: statement jan", "hey\n" + FWD_BODY)])
    recs = cap_poll(env)
    assert recs[0]["action"] == "offered"  # no attachments -> no unlock leg
    flow = json.load(open(env["rules_pending"]))["pending"] \
        [_parked_slug(env)]["flow"]
    assert flow["match"]["from"] == ["noreply@sbi.co.in"]
    assert "statement" in flow["match"]["subject"]


def test_dry_run_sends_and_writes_nothing(env, monkeypatch):
    set_inbox(env, monkeypatch,
              [mail("m1", "Weekly newsletter", "body", atts=["a.pdf"])])
    recs = cap_poll(env, dry_run=True)
    assert [r["action"] for r in recs] == ["offered"]  # conservative preview
    assert env["replies"] == []
    assert not os.path.exists(env["capture_seen"])
    assert not os.path.exists(env["capture_pending"])
    assert rules_email.load_pending(env["rules_pending"])["pending"] == {}
    # a real pass afterwards still does the full cycle
    assert [r["action"] for r in cap_poll(env)] == ["offered"]


# ------------------------- auto-resume sweep: silent apply + scan interval

def _pending_entry(mid, secret, reason="missing_secret", mtime=0.0):
    return {
        "id": mid, "status": "needs_password", "reason": reason,
        "secret": secret, "flow_id": None,
        "orig_from": "SBI <noreply@sbi.co.in>",
        "orig_subject": "January statement",
        "subject": "Fwd: January statement",
        "from": SENDER, "enc_names": [], "att_names": [],
        "asked_at": capture.now(), "last_tried_secrets_mtime": mtime,
    }


def _seed_pending(env, entries):
    # keep any resume_scan stamp already on disk (production: same file)
    doc = capture.load_pending(env["capture_pending"])
    doc["pending"] = entries
    with open(env["capture_pending"], "w") as f:
        json.dump(doc, f)
    return doc


def _no_attachments(monkeypatch):
    monkeypatch.setattr(companion, "read_one", lambda mid: {"id": mid,
                                                            "attachments": []})


def test_saved_secret_applies_silently_then_interval_throttles(env, monkeypatch):
    attach.secret_set("sbi", "pw123")
    _seed_pending(env, {"m1": _pending_entry("m1", "sbi")})
    _no_attachments(monkeypatch)
    records = []
    capture._auto_resume_pending(capture.load_pending(env["capture_pending"]),
                                 env["capture_pending"], env["rules_pending"],
                                 env["capture_seen"], None, False, records)
    # unlocked & finished with zero password-asks: silent by design (the only
    # reply is the mandatory make-this-a-rule offer, per the capture loop rule)
    assert [r["action"] for r in records] == ["pw-applied"]
    assert capture.load_pending(env["capture_pending"])["pending"] == {}
    assert len(env["replies"]) == 1 and "Make this a rule?" in env["replies"][0][1]
    doc = capture.load_pending(env["capture_pending"])
    stamp = doc["resume_scan"]
    assert stamp["last_at"] and stamp["last_mtime"] >= attach.secrets_mtime() - 1

    # inside the interval, unchanged stores -> no second pass
    _seed_pending(env, {"m2": _pending_entry("m2", "sbi")})
    records2 = []
    capture._auto_resume_pending(capture.load_pending(env["capture_pending"]),
                                 env["capture_pending"], env["rules_pending"],
                                 env["capture_seen"], None, False, records2)
    assert records2 == []

    # interval elapsed (set to 0) -> scan runs again
    monkeypatch.setattr(capture.settings, "resume_scan_seconds",
                        lambda path=None: 0.0)
    records3 = []
    capture._auto_resume_pending(capture.load_pending(env["capture_pending"]),
                                 env["capture_pending"], env["rules_pending"],
                                 env["capture_seen"], None, False, records3)
    assert [r["action"] for r in records3] == ["pw-applied"]


def test_vault_only_save_wakes_a_wrong_password_entry(env, monkeypatch):
    # legacy store stamped at ask time; the fix lands in the VAULT only
    attach.secret_set("sbi", "old")
    stale = attach.secrets_mtime()  # legacy json only so far
    entry = _pending_entry("m1", "sbi", reason="wrong_password", mtime=stale)
    _seed_pending(env, {"m1": entry})
    _no_attachments(monkeypatch)

    import vault_store
    vault_store.PdfVault().put("sbi", "new")  # vault mtime > legacy stamp

    records = []
    capture._auto_resume_pending(capture.load_pending(env["capture_pending"]),
                                 env["capture_pending"], env["rules_pending"],
                                 env["capture_seen"], None, False, records)
    assert [r["action"] for r in records] == ["pw-applied"]
    assert attach.secret_value("sbi") == "new"  # vault wins over legacy


def test_wrong_password_not_retried_without_store_change(env, monkeypatch):
    attach.secret_set("sbi", "pw")
    mtime = attach.secrets_mtime()
    _seed_pending(env, {"m1": _pending_entry("m1", "sbi",
                                             reason="wrong_password",
                                             mtime=mtime + 60)})
    _no_attachments(monkeypatch)
    records = []
    capture._auto_resume_pending(capture.load_pending(env["capture_pending"]),
                                 env["capture_pending"], env["rules_pending"],
                                 env["capture_seen"], None, False, records)
    assert records == []  # nothing changed since the last failed try
    # ...but the idle scan is stamped so the interval still bounds it
    assert capture.load_pending(env["capture_pending"])["resume_scan"]["last_at"]
