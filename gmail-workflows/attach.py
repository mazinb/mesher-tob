#!/usr/bin/env python3
"""Attachment flow for gmail-workflows (plan: gmail-workflows S5).

Selected mail with a PDF -> unlock via a stored secret: /Encrypt detect ->
qpdf --decrypt with the stored password -> derived file result with sha256
and per (message,attachment) dedupe. Runs directly on fetched attachment
bytes; no external service hop, no forwarding, no mail sent.

Secret store: the Hermes vault section 'pdf-passwords' (vault.json.enc,
Fernet, same lock/key layout as `hermes vault`; see vault_store.py) with
state/secrets.json (AES-256-GCM, key = $GMAIL_WF_SECRETS_KEY else
state/secrets.key) kept as a read-fallback. Values are write-only via the
CLI; `secret list` / `vault list` show names/metadata only.

Usage:
  attach.py secret set <name> [--stdin]      # value from --stdin or --value
  attach.py secret list
  attach.py vault list                       # redacted vault section
  attach.py vault migrate                    # one-time secrets.json -> vault
  attach.py unlock --payload payload.json [--secret NAME] [--json]

payload format (attachments from the mail MCP get_attachment (format=file),
or local fixture paths):
  {"message_id": "..", "rule": "sbi-statement",
   "attachments": [{"name": "stmt.pdf", "b64": ".."} | {"name": .., "path": ..}]}
"""
import argparse
import base64
import hashlib
import json
import os
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

import paths
import runlog
import vault_store

BASE = os.path.dirname(os.path.abspath(__file__))
DATA_DIR = paths.DATA_DIR
STATE_DIR = paths.STATE_DIR
SECRETS_FILE = os.path.join(STATE_DIR, "secrets.json")
KEY_FILE = os.path.join(STATE_DIR, "secrets.key")
DERIVED_FILE = os.path.join(STATE_DIR, "derived.json")
RESULTS_DIR = paths.RESULTS_DIR
QPDF = os.path.join(os.path.expanduser("~"), "bin", "qpdf")
if not os.path.exists(QPDF):
    QPDF = "qpdf"


def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def load_json(path, default=None):
    try:
        with open(path) as f:
            return json.load(f)
    except FileNotFoundError:
        return default


def save_json(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump(data, f, indent=1)
    os.chmod(tmp, 0o600 if path == SECRETS_FILE else 0o644)
    os.replace(tmp, path)


def load_key():
    env = os.environ.get("GMAIL_WF_SECRETS_KEY", "").strip()
    if env:
        raw = bytes.fromhex(env) if len(env) == 64 and all(c in "0123456789abcdefABCDEF" for c in env) else base64.b64decode(env)
        if len(raw) != 32:
            raise SystemExit("GMAIL_WF_SECRETS_KEY must be 32 bytes (hex or base64)")
        return raw
    os.makedirs(STATE_DIR, exist_ok=True)
    if not os.path.exists(KEY_FILE):
        key = AESGCM.generate_key(bit_length=256)
        with open(KEY_FILE, "wb") as f:
            f.write(key)
        os.chmod(KEY_FILE, 0o600)
    with open(KEY_FILE, "rb") as f:
        key = f.read()
    if len(key) != 32:
        raise SystemExit("key file corrupted")
    return key


def enc_value(key, plain):
    import secrets as _s
    iv = _s.token_bytes(12)
    ct = AESGCM(key).encrypt(iv, plain.encode(), None)
    return {"ciphertext": base64.b64encode(ct).decode(), "iv": base64.b64encode(iv).decode()}


def dec_value(key, row):
    return AESGCM(key).decrypt(base64.b64decode(row["iv"]), base64.b64decode(row["ciphertext"]), None).decode()


def secret_set(name, value):
    store = load_json(SECRETS_FILE, {"secrets": {}})
    key = load_key()
    store["secrets"][name] = dict(enc_value(key, value), created_at=now(), kind="pdf_password")
    save_json(SECRETS_FILE, store)
    return name


def secret_value(name):
    """Password for `name`: the vault 'pdf-passwords' section first, the
    legacy secrets.json store as read-fallback (S11). Vault trouble
    (missing key, keychain-only, corruption) degrades to the fallback."""
    try:
        pw = vault_store.PdfVault().resolve(name=name)
    except (vault_store.VaultUnavailable, OSError, ValueError):
        pw = None
    if pw is not None:
        return pw
    store = load_json(SECRETS_FILE, {"secrets": {}})
    row = store["secrets"].get(name)
    if row is None:
        raise SystemExit(f"no stored secret named {name!r}")
    return dec_value(load_key(), row)


def secrets_mtime():
    """Newest change across both secret stores (vault enc file, legacy json).

    0.0 when neither exists. The resume sweep compares this against a pending
    entry's last-tried stamp, so a vault-only save (the normal chat path)
    registers exactly like a legacy secrets.json write.
    """
    newest = 0.0
    for path in (SECRETS_FILE,
                 os.path.join(vault_store.vault_dir(), "vault.json.enc")):
        try:
            newest = max(newest, os.path.getmtime(path))
        except OSError:
            pass
    return newest


def secret_names(store_path=None):
    """Names only, never values (vault section + legacy store union)."""
    names = set()
    if store_path is None:
        try:
            names.update(vault_store.PdfVault().names())
        except (vault_store.VaultUnavailable, OSError, ValueError):
            pass
    store = load_json(store_path or SECRETS_FILE, {"secrets": {}})
    names.update(store.get("secrets", {}))
    return sorted(names)


def store_password(name, password, sender_contains=None, subject_contains=None):
    """Store a pdf password: vault section first, legacy store fallback.

    Returns where it landed ('vault' / 'secrets') for runlog/rec use --
    names and pattern hints only, never the value.
    """
    try:
        vault_store.PdfVault().put(name, password,
                                   sender_contains=sender_contains,
                                   subject_contains=subject_contains)
        return "vault"
    except (vault_store.VaultUnavailable, OSError, ValueError):
        secret_set(name, password)
        return "secrets"


def vault_migrate():
    """One-time copy of legacy secrets.json pdf entries into the vault
    section. Idempotent: names already in the vault are skipped and the
    legacy store stays untouched as the read-fallback. Returns (copied,
    skipped) name lists."""
    store = load_json(SECRETS_FILE, {"secrets": {}})
    have = set()
    try:
        have = set(vault_store.PdfVault().names())
    except (vault_store.VaultUnavailable, OSError, ValueError):
        pass
    copied, skipped = [], []
    for name, row in sorted(store.get("secrets", {}).items()):
        if row.get("kind") and row.get("kind") != "pdf_password":
            continue  # only pdf passwords belong in the section
        if name in have:
            skipped.append(name)
            continue
        value = dec_value(load_key(), row)
        where = store_password(name, value)
        (copied if where == "vault" else skipped).append(name)
    return copied, skipped


def vault_list():
    """Redacted vault section: names + pattern hints + pw length."""
    try:
        return vault_store.PdfVault().redacted()
    except (vault_store.VaultUnavailable, OSError, ValueError) as e:
        print(f"vault unavailable ({e}); showing legacy secrets.json names")
        return [{"name": n} for n in secret_names()]


def attachment_bytes(att):
    if "b64" in att:
        return base64.b64decode(att["b64"])
    with open(att["path"], "rb") as f:
        return f.read()


def qpdf_decrypt(src, dst, password):
    r = subprocess.run(
        [QPDF, f"--password={password}", "--decrypt", src, dst],
        capture_output=True, timeout=60,
    )
    # qpdf rc 3 = succeeded with warnings; only 2+/missing output is a failure
    if r.returncode not in (0, 3) or not os.path.exists(dst) or open(dst, "rb").read(5) != b"%PDF-":
        msg = (r.stderr.decode(errors="replace").strip().splitlines() or ["qpdf failed"])[0]
        raise RuntimeError(msg[:200])


def unlock_payload(payload, secret_name_override=None, dry=False):
    """Unlock payload attachments; dry=True decrypts to a temp dir and
    persists nothing (no results/<mid>/ files, no derived.json update)."""
    mid = str(payload.get("message_id") or "")
    if not mid:
        raise SystemExit("payload needs message_id")
    rule_name = payload.get("rule") or ""
    secret_name = secret_name_override
    if not secret_name:
        raise SystemExit("no secret: pass --secret / secret_name_override")

    pw = secret_value(secret_name)
    derived = load_json(DERIVED_FILE, {"derived": {}})
    results = []
    for att in payload.get("attachments", []):
        name = att.get("name") or "attachment"
        if not name.lower().endswith(".pdf"):
            results.append({"attachment": name, "status": "skipped", "detail": "not a pdf"})
            continue
        dkey = f"{mid}/{name}"
        if dkey in derived["derived"]:
            d = derived["derived"][dkey]
            results.append({"attachment": name, "status": "already-unlocked", "file": d["file"], "sha256": d["sha256"]})
            continue
        data = attachment_bytes(att)
        if dry:
            out_dir = tempfile.mkdtemp(prefix="wf-dry-unlock-")
        else:
            out_dir = os.path.join(RESULTS_DIR, mid)
            os.makedirs(out_dir, exist_ok=True)
        src = os.path.join(out_dir, "in.pdf")
        dst = os.path.join(out_dir, (name[:-4] or "attachment") + "-unlocked.pdf")
        with open(src, "wb") as f:
            f.write(data)
        encrypted = b"/Encrypt" in data[:4096] or b"/Encrypt" in data[-4096:]
        if not encrypted:
            os.remove(src)
            results.append({"attachment": name, "status": "not-encrypted"})
            continue
        try:
            qpdf_decrypt(src, dst, pw)
        except Exception as e:
            results.append({"attachment": name, "status": "error", "detail": str(e)})
            continue
        finally:
            if os.path.exists(src):
                os.remove(src)
        with open(dst, "rb") as f:
            out = f.read()
        sha = hashlib.sha256(out).hexdigest()
        size = len(out)
        rec = {"file": os.path.relpath(dst, DATA_DIR), "sha256": sha, "size": size,
               "kind": "pdf_unlocked", "secret": secret_name, "at": now()}
        if not dry:
            derived["derived"][dkey] = rec
        results.append(dict(rec, attachment=name, status="unlocked"))
    if any(r.get("status") == "unlocked" for r in results) and not dry:
        save_json(DERIVED_FILE, derived)
    return {"message_id": mid, "rule": rule_name, "results": results}


def main():
    ap = argparse.ArgumentParser(description="gmail-workflows attachment flow")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_set = sub.add_parser("secret", help="store/list secrets (write-only values)")
    ssub = p_set.add_subparsers(dest="s_cmd", required=True)
    p_sset = ssub.add_parser("set")
    p_sset.add_argument("name")
    p_sset.add_argument("--value", help="secret value (prefer --stdin)")
    p_sset.add_argument("--stdin", action="store_true", help="read value from stdin")
    ssub.add_parser("list")

    p_un = sub.add_parser("unlock")
    p_un.add_argument("--payload", required=True, help="JSON with message_id + attachments")
    p_un.add_argument("--secret", required=True, help="secret name (vault section / secrets.json)")
    p_un.add_argument("--json", action="store_true")

    p_v = sub.add_parser("vault", help="pdf-passwords vault section (S11)")
    vsub = p_v.add_subparsers(dest="v_cmd", required=True)
    vsub.add_parser("list")
    vsub.add_parser("migrate")

    a = ap.parse_args()
    if a.cmd == "secret":
        if a.s_cmd == "set":
            value = sys.stdin.read() if a.stdin else a.value
            if not value:
                raise SystemExit("empty secret value")
            where = store_password(a.name, value.rstrip("\n"))
            print(f"stored secret {a.name!r} ({where})")
        else:
            store = load_json(SECRETS_FILE, {"secrets": {}})
            for n, row in sorted(store["secrets"].items()):
                print(f"{n}  kind={row.get('kind')} created={row.get('created_at')}")
            if not store["secrets"]:
                print("(no secrets stored)")
    elif a.cmd == "vault":
        if a.v_cmd == "list":
            rows = vault_list()
            for r in rows:
                print("%s  sender~%s subject~%s pw_len=%s updated=%s" % (
                    r.get("name"), r.get("sender_contains") or "-",
                    ",".join(r.get("subject_contains") or []) or "-",
                    r.get("password_len", "-"), r.get("updated_at") or "-"))
            if not rows:
                print("(vault section empty)")
        else:
            copied, skipped = vault_migrate()
            print("migrated: %s" % (", ".join(copied) or "(none)"))
            print("skipped:  %s" % (", ".join(skipped) or "(none)"))
    else:
        out = unlock_payload(load_json(a.payload), a.secret)
        runlog.log(
            "attach",
            [out["message_id"]],
            ["%s:%s%s" % (r["attachment"], r["status"],
                          (" -> %s" % r["file"]) if r.get("file") else "")
             for r in out["results"]] or ["unlock: no attachments in payload"],
            "attachments=%d unlocked=%d" % (
                len(out["results"]),
                sum(1 for r in out["results"] if r.get("status") == "unlocked")),
            {"rule": out.get("rule") or None},
        )
        if a.json:
            print(json.dumps(out, indent=1))
        else:
            for r in out["results"]:
                print(f"  {r['attachment']}: {r['status']}" +
                      (f" -> {r['file']} sha256={r['sha256'][:12]}" if r["status"] == "unlocked" else "") +
                      (f" ({r['detail']})" if r.get("detail") else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
