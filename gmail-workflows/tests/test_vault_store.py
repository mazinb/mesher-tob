#!/usr/bin/env python3
"""Tests for vault_store.py + the S11 wiring (attach/capture/console).

The 'pdf-passwords' section of the Hermes vault (vault.json.enc, Fernet,
flocked) round-trips; migration from legacy secrets.json is one-time and
idempotent; every read path falls back to secrets.json when the vault is
unavailable; the capture loop's password replies land in the vault with
pattern hints. No network, no live state: everything lives in tmp_path and
the per-test vault dir from conftest.
"""
import json

import pytest

import attach
import capture
import console
import rules_email
import vault_store


def entry(vault_dir, name):
    for e in vault_store.PdfVault(base_dir=vault_dir).entries():
        if e["name"] == name:
            return e
    return None


# ---------------------------------------------------------------- roundtrip

def test_put_resolve_roundtrip(tmp_path):
    v = vault_store.PdfVault(base_dir=tmp_path / "v")
    v.put("sbi-statement", "pw1", sender_contains="sbi.co.in",
          subject_contains=["statement", "january"])
    assert v.names() == ["sbi-statement"]
    assert v.resolve(name="sbi-statement") == "pw1"
    # key + ciphertext land 0600 next to the lock, hermes-layout
    d = tmp_path / "v"
    assert (d / "vault.json.enc").exists() and (d / "vault.key").exists()
    for path in ("vault.json.enc", "vault.key"):
        mode = (d / path).stat().st_mode & 0o777
        assert mode == 0o600, path


def test_redacted_view_never_carries_values(tmp_path):
    v = vault_store.PdfVault(base_dir=tmp_path / "v")
    v.put("acme", "secret-password", sender_contains="acme.com",
          subject_contains=["invoice"])
    rows = v.redacted()
    assert rows == [{"name": "acme", "sender_contains": "acme.com",
                     "subject_contains": ["invoice"], "password_len": 15,
                     "updated_at": rows[0]["updated_at"]}]
    blob = json.dumps(rows)
    assert "secret-password" not in blob


def test_hint_matching_and_name_priority(tmp_path):
    v = vault_store.PdfVault(base_dir=tmp_path / "v")
    v.put("a", "pw-a", sender_contains="acme.com",
          subject_contains=["invoice", "December"])
    v.put("b", "pw-b", sender_contains="other.org")
    assert v.resolve(sender="Acme <billing@acme.com>",
                     subject="Your December invoice") == "pw-a"
    assert v.resolve(sender="x@other.org", subject="hello") == "pw-b"
    assert v.resolve(sender="nobody@nowhere", subject="zzz") is None
    # exact name wins even when hints point elsewhere
    v.put("a", "pw-a2", sender_contains="acme.com")
    assert v.resolve(name="a", sender="x@other.org") == "pw-a2"
    # update-in-place: same name, no duplicate entry
    assert v.names() == ["a", "b"]


def test_put_validation(tmp_path):
    v = vault_store.PdfVault(base_dir=tmp_path / "v")
    with pytest.raises(ValueError):
        v.put("", "pw")
    with pytest.raises(ValueError):
        v.put("x", "")


def test_doc_preserves_items_and_unknown_keys(tmp_path):
    """Hermes's own items/keys in the same document survive our writes."""
    from cryptography.fernet import Fernet

    d = tmp_path / "v"
    d.mkdir()
    key = Fernet.generate_key()
    (d / "vault.key").write_bytes(key)
    doc = {"version": 1, "items": [{"id": "vault_x", "kind": "login"}],
           "future": {"a": 1}}
    (d / "vault.json.enc").write_bytes(
        Fernet(key).encrypt(json.dumps(doc).encode()))
    v = vault_store.PdfVault(base_dir=d)
    v.put("n", "pw")
    raw = json.loads(Fernet(key).decrypt((d / "vault.json.enc").read_bytes()))
    assert raw["items"] == [{"id": "vault_x", "kind": "login"}]
    assert raw["future"] == {"a": 1}
    assert [e["name"] for e in raw["sections"]["pdf-passwords"]] == ["n"]


# ---------------------------------------------------------------- migration

@pytest.fixture
def legacy_store(tmp_path, monkeypatch):
    monkeypatch.setattr(attach, "SECRETS_FILE", str(tmp_path / "secrets.json"))
    monkeypatch.setattr(attach, "KEY_FILE", str(tmp_path / "secrets.key"))
    attach.secret_set("sbi", "legacy-pw")
    attach.secret_set("other", "other-pw")
    return tmp_path


def test_migration_copies_and_keeps_fallback(legacy_store, tmp_path):
    vault = str(legacy_store / "vault")
    monkey = pytest.MonkeyPatch()
    monkey.setenv("GMAIL_WF_VAULT_DIR", vault)
    try:
        copied, skipped = attach.vault_migrate()
        assert copied == ["other", "sbi"] and skipped == []
        v = vault_store.PdfVault(base_dir=vault)
        assert v.resolve(name="sbi") == "legacy-pw"
        # one-time: second run is a no-op
        copied2, skipped2 = attach.vault_migrate()
        assert copied2 == [] and skipped2 == ["other", "sbi"]
        assert len(v.entries()) == 2
        # legacy store untouched and still readable (read-fallback contract)
        assert attach.secret_value("sbi") == "legacy-pw"
        assert attach.secret_names() == ["other", "sbi"]  # union, no dupes
    finally:
        monkey.undo()


def test_secret_value_vault_first_legacy_fallback(legacy_store, tmp_path):
    vault = str(legacy_store / "vault")
    monkey = pytest.MonkeyPatch()
    monkey.setenv("GMAIL_WF_VAULT_DIR", vault)
    try:
        attach.vault_migrate()
        # vault value wins once present
        vault_store.PdfVault(base_dir=vault).put("sbi", "vault-pw")
        assert attach.secret_value("sbi") == "vault-pw"
        # a name only in legacy still resolves
        assert attach.secret_value("other") == "other-pw"
        # vault unavailable (corrupt ciphertext) -> legacy read-fallback
        (legacy_store / "vault" / "vault.json.enc").write_bytes(b"junk")
        assert attach.secret_value("sbi") == "legacy-pw"
    finally:
        monkey.undo()


def test_store_password_falls_back_when_vault_broken(legacy_store):
    monkey = pytest.MonkeyPatch()
    monkey.setenv("GMAIL_WF_VAULT_DIR", str(legacy_store / "nope" / "v"))
    # unwritable base -> OSError path -> legacy store
    monkey.setattr(vault_store.PdfVault, "_locked",
                   lambda self: (_ for _ in ()).throw(OSError("nope")))
    try:
        where = attach.store_password("x", "pw-x")
        assert where == "secrets"
        assert attach.secret_value("x") == "pw-x"  # via legacy fallback
    finally:
        monkey.undo()


# ------------------------------------------------- capture stores to vault

def _reply_env(tmp_path, monkeypatch):
    seen_path = str(tmp_path / "capture_seen.json")
    pending_path = str(tmp_path / "capture_pending.json")
    rules_pending = str(tmp_path / "rules_pending.json")
    replies = []
    monkeypatch.setattr(rules_email, "send_reply",
                        lambda mid, text: replies.append((str(mid), text))
                        or {"ok": True})
    pending = {"pending": {"orig-1": {
        "secret": "sbi-january-statement",
        "orig_from": "SBI <noreply@sbi.co.in>",
        "orig_subject": "January statement",
        "subject": "Fwd: January statement",
        "from": "Mazin <mazin.biviji1@gmail.com>",
        "enc_names": ["stmt.pdf"],
        "asked_at": "2026-12-18T00:00:00+00:00",
    }}}
    capture.save_pending(pending, pending_path)
    return seen_path, pending_path, rules_pending, replies


def test_capture_password_reply_stores_into_vault(tmp_path, monkeypatch):
    vault = str(tmp_path / "vault")
    monkeypatch.setenv("GMAIL_WF_VAULT_DIR", vault)
    seen_path, pending_path, rules_pending, replies = \
        _reply_env(tmp_path, monkeypatch)
    item = {"id": "r1", "from": "Mazin <mazin.biviji1@gmail.com>",
            "subject": "Re: Fwd: January statement",
            "body": "here you go\npassword: hunter2!\n"}
    records = []
    capture._password_reply(item, {}, {}, seen_path,
                            capture.load_pending(pending_path), pending_path,
                            rules_email.load_pending(rules_pending),
                            rules_pending, False, records, [])
    rec = records[0]
    assert rec["action"] == "pw-applied"
    assert rec["secret_stored"] == "vault"
    e = entry(tmp_path / "vault", "sbi-january-statement")
    assert e["password"] == "hunter2!"
    # hints describe the ORIGINAL sender/subject, not the reply's
    assert e["sender_contains"] == "noreply@sbi.co.in"
    assert "statement" in e["subject_contains"]
    assert "january" not in e["subject_contains"]  # months are filtered hints
    # pending consumed, offer parked for the approve-by-reply flow
    assert capture.load_pending(pending_path)["pending"] == {}
    assert replies and replies[0][0] == "orig-1"


def test_capture_password_reply_falls_back_to_secrets(tmp_path, monkeypatch):
    monkeypatch.setenv("GMAIL_WF_VAULT_DIR", str(tmp_path / "v"))
    monkeypatch.setattr(vault_store.PdfVault, "_locked",
                        lambda self: (_ for _ in ()).throw(OSError("nope")))
    monkeypatch.setattr(attach, "SECRETS_FILE", str(tmp_path / "secrets.json"))
    monkeypatch.setattr(attach, "KEY_FILE", str(tmp_path / "secrets.key"))
    seen_path, pending_path, rules_pending, _ = \
        _reply_env(tmp_path, monkeypatch)
    item = {"id": "r2", "from": "Mazin <mazin.biviji1@gmail.com>",
            "subject": "Re: January statement", "body": "password pw2"}
    records = []
    capture._password_reply(item, {}, {}, seen_path,
                            capture.load_pending(pending_path), pending_path,
                            rules_email.load_pending(rules_pending),
                            rules_pending, False, records, [])
    assert records[0]["secret_stored"] == "secrets"
    assert attach.secret_value("sbi-january-statement") == "pw2"


# ------------------------------------------------------- console visibility

def test_console_pdf_password_set_and_snapshot(tmp_path, monkeypatch):
    vault = str(tmp_path / "vault")
    monkeypatch.setenv("GMAIL_WF_VAULT_DIR", vault)
    monkeypatch.setattr(attach, "SECRETS_FILE", str(tmp_path / "secrets.json"))
    monkeypatch.setattr(attach, "KEY_FILE", str(tmp_path / "secrets.key"))
    flows = tmp_path / "flows.json"
    flows.write_text(json.dumps({"version": 3, "flows": []}))
    monkeypatch.setattr(console, "SNAPSHOT_FILE", str(tmp_path / "snap.json"))

    ok, detail = console.apply_request(
        {"action": "pdf-password-set", "name": "acme",
         "password": "pw-secret", "sender_contains": "acme.com",
         "subject_contains": ["invoice"]})
    assert ok and "acme" in detail
    assert attach.secret_value("acme") == "pw-secret"  # engine reads it back

    bad = console.apply_request({"action": "pdf-password-set",
                                 "name": "", "password": ""})
    assert not bad[0]

    doc = console.snapshot(flows_path=str(flows), engine_state_path="x",
                           pending_path=str(tmp_path / "none.json"),
                           out_path=str(tmp_path / "snap.json"))
    rows = doc["pdf_passwords"]
    assert len(rows) == 1
    assert rows[0]["name"] == "acme" and rows[0]["password_len"] == 9
    assert "pw-secret" not in json.dumps(rows)
