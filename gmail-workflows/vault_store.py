#!/usr/bin/env python3
"""Hermes-vault bridge for gmail-workflows (plan: gmail-flows-v4 S11).

The Hermes vault is a profile-scoped Fernet-encrypted store at
``<HERMES_HOME>/vault/vault.json.enc`` (key in ``vault.key``, 0600; see
hermes-agent ``agent/vault_store.py``). Its document shape is::

    {"version": 1, "items": [...], "sections": {...}}

``items`` are the CLI-visible login/payment/address records; this module
manages the ``sections.pdf-passwords`` list beside them and preserves every
other key on write. One caveat mirrored from the store's own writer: the
``hermes vault`` CLI rewrites the document as ``{"version", "items"}`` and
would drop foreign keys -- today nothing else writes the file, and the
engine keeps the legacy secrets.json fallback, so a later CLI write costs
re-migration at worst.

Concurrency/atomicity mirror the canonical store: every read-modify-write
holds the shared flock on ``<base>/.vault.lock`` (the same file
``hermes vault`` locks) and lands via atomic replace, 0600.

Secret values never reach logs or runlog rows; only names and pattern
hints do. The redacted views (``list redacted=True``, console snapshot)
carry password length, never the value.

Vault dir resolution: $GMAIL_WF_VAULT_DIR (tests) else
$HERMES_HOME/vault else ~/.hermes/vault -- the real Hermes vault.
"""
import json
import os
import stat
import tempfile
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path

from cryptography.fernet import Fernet, InvalidToken

SECTION = "pdf-passwords"
VERSION = 1


class VaultUnavailable(Exception):
    """Vault cannot be opened here; callers fall back to secrets.json."""


def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def vault_dir(base_dir=None):
    env = os.environ.get("GMAIL_WF_VAULT_DIR", "").strip()
    if base_dir:
        return Path(base_dir)
    if env:
        return Path(env)
    home = os.environ.get("HERMES_HOME", "").strip() or os.path.expanduser("~/.hermes")
    return Path(home) / "vault"


class PdfVault:
    """Locked, atomic adapter on the Hermes vault's encrypted document."""

    def __init__(self, base_dir=None):
        self.base = vault_dir(base_dir)
        self.cipher_path = self.base / "vault.json.enc"
        self.key_path = self.base / "vault.key"
        self.keyref_path = self.base / "vault.keyref"

    # ---------------------------------------------------------------- io

    @contextmanager
    def _locked(self):
        import fcntl

        self.base.mkdir(mode=0o700, parents=True, exist_ok=True)
        try:
            os.chmod(self.base, 0o700)
        except OSError:
            pass
        fd = open(self.base / ".vault.lock", "a+")
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield
        finally:
            try:
                fcntl.flock(fd, fcntl.LOCK_UN)
            except OSError:
                pass
            fd.close()

    def _key(self, create):
        if self.key_path.exists():
            key = self.key_path.read_bytes().strip()
            if key:
                return key
            raise VaultUnavailable("vault.key is empty")
        if self.keyref_path.exists():
            key = _keychain_key(self.keyref_path)
            if key:
                return key
            raise VaultUnavailable("vault key lives in the OS keychain "
                                   "(vault.keyref); not readable here")
        if self.cipher_path.exists() and self.cipher_path.stat().st_size > 0:
            raise VaultUnavailable("ciphertext present but vault.key is missing")
        if not create:
            return None
        key = Fernet.generate_key()
        fd, tmp = tempfile.mkstemp(dir=self.base, suffix=".key.tmp")
        with os.fdopen(fd, "wb") as f:
            f.write(key)
        os.chmod(tmp, 0o600)
        os.replace(tmp, self.key_path)
        os.chmod(self.key_path, 0o600)
        return key

    def _fernet(self, create=False):
        key = self._key(create)
        return None if key is None else Fernet(key)

    def _load_doc(self, fernet):
        """Full decrypted document, or the empty seed for a fresh vault."""
        if not self.cipher_path.exists() or self.cipher_path.stat().st_size == 0:
            return {"version": VERSION, "items": []}
        try:
            raw = fernet.decrypt(self.cipher_path.read_bytes())
            doc = json.loads(raw.decode("utf-8"))
        except InvalidToken as e:
            raise VaultUnavailable("vault file key mismatch: %s" % e) from e
        except (ValueError, json.JSONDecodeError) as e:
            raise VaultUnavailable("vault file corrupted: %s" % e) from e
        if not isinstance(doc, dict):
            raise VaultUnavailable("vault file has an unexpected shape")
        return doc

    def _save_doc(self, doc):
        blob = json.dumps(doc, sort_keys=True).encode("utf-8")
        fd, tmp = tempfile.mkstemp(dir=self.base, suffix=".enc.tmp")
        with os.fdopen(fd, "wb") as f:
            f.write(Fernet(self._key(create=True)).encrypt(blob))
        os.chmod(tmp, 0o600)
        os.replace(tmp, self.cipher_path)

    @staticmethod
    def _sections(doc):
        sec = doc.get("sections")
        if not isinstance(sec, dict):
            sec = doc["sections"] = {}
        entries = sec.get(SECTION)
        if not isinstance(entries, list):
            entries = sec[SECTION] = []
        return entries

    # ------------------------------------------------------------ public

    def entries(self):
        """Raw entries (with passwords) under the shared lock; [] when new."""
        with self._locked():
            fernet = self._fernet(create=False)
            return [dict(e) for e in self._sections(self._load_doc(fernet))]

    def put(self, name, password, sender_contains=None, subject_contains=None):
        """Insert or update one entry by name (locked read-modify-write)."""
        name = str(name or "").strip()
        if not name:
            raise ValueError("entry name is required")
        password = str(password or "")
        if not password:
            raise ValueError("password is required for %r" % name)
        entry = {
            "name": name,
            "password": password,
            "sender_contains": _clean_str(sender_contains),
            "subject_contains": _clean_list(subject_contains),
            "updated_at": now(),
        }
        with self._locked():
            fernet = self._fernet(create=True)
            doc = self._load_doc(fernet)
            entries = self._sections(doc)
            for i, old in enumerate(entries):
                if old.get("name") == name:
                    entry["created_at"] = old.get("created_at") or entry["updated_at"]
                    entries[i] = entry
                    break
            else:
                entry["created_at"] = entry["updated_at"]
                entries.append(entry)
            self._save_doc(doc)
        return dict(entry)

    def redacted(self):
        """Metadata view for console/CLI: names + hints + pw length only."""
        return [{
            "name": e.get("name"),
            "sender_contains": e.get("sender_contains"),
            "subject_contains": e.get("subject_contains") or [],
            "password_len": len(str(e.get("password") or "")),
            "updated_at": e.get("updated_at"),
        } for e in self.entries()]

    def resolve(self, name=None, sender=None, subject=None):
        """Best password for a mail: exact name, else pattern-hint score.

        A hint entry scores +1 per hit (sender substring, each subject
        token); entries with no hints never match by side effect. Ties go
        to the most recently updated entry. None when nothing matches.
        """
        name = str(name or "").strip()
        sender = str(sender or "").lower()
        subject = str(subject or "").lower()
        best, best_score = None, -1
        for e in self.entries():
            if name and e.get("name") == name:
                return str(e.get("password") or "")
            score = 0
            if e.get("sender_contains") and \
                    str(e["sender_contains"]).lower() in sender:
                score += 1
            for tok in e.get("subject_contains") or []:
                if tok and str(tok).lower() in subject:
                    score += 1
            if score > best_score or (score == best_score and best is not None and
                                      str(e.get("updated_at") or "") >
                                      str(best.get("updated_at") or "")):
                if score > 0:
                    best, best_score = e, score
        return None if best is None else str(best.get("password") or "")

    def names(self):
        return sorted(e.get("name") for e in self.entries() if e.get("name"))


def _clean_str(value):
    value = str(value or "").strip()
    return value or None


def _clean_list(value):
    if isinstance(value, str):
        value = [value]
    out = []
    for item in value or []:
        item = str(item or "").strip().lower()
        if item and item not in out:
            out.append(item)
    return out


def _keychain_key(keyref_path):
    """Best-effort keychain read for a ``vault.keyref`` pointer (the
    keychain storage mode is opt-in and not used on this head; supported
    so a future switch does not silently break the engine)."""
    try:
        ref = json.loads(Path(keyref_path).read_text())
    except (OSError, ValueError):
        return None
    try:
        import keyring
        value = keyring.get_password(str(ref.get("service") or
                                        "Hermes Agent vault key"),
                                     str(ref.get("account") or ""))
    except Exception:
        return None
    if not value:
        return None
    return value.encode("utf-8").strip() or None
