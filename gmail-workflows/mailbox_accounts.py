#!/usr/bin/env python3
"""Refresh the connected Gmail accounts snapshot (Settings -> Mailboxes).

Each gmail-workflows cycle this asks the hosted Gmail connector which accounts
are linked (label, active flag, status) and asks the active account who it is
(GMAIL_WHO_AM_I, read-only). The connector never reports an address for an
inactive account, so every address learned while an account was active is
remembered in state/mailbox_identities.json and reused later.

The connector client lives in the Hermes install and needs its own Python
environment, so the live read runs in a helper interpreter (see
_helper_pythons); this module itself only uses the standard library.

Writes snapshots/accounts-live.json (sorts after the dated accounts-*.json
files, so console.mailboxes_snapshot picks it up). Never writes tokens.
"""
import datetime
import glob
import json
import os
import subprocess
import sys

import paths

LIVE_SNAPSHOT = "accounts-live.json"
IDENTITIES = "mailbox_identities.json"
HERMES_AGENT = os.path.join(os.path.expanduser("~"), ".hermes", "hermes-agent")

# Addresses observed via GMAIL_WHO_AM_I while each label was the active
# account (Dec 17-18 session history). Used only until a live read confirms.
SEED_IDENTITIES = {
    "gmail_stower-bito": "mazin.biviji1@gmail.com",
    "gmail_adays-doline": "mazin.biviji1@gmail.com",
}

_PROBE = r'''
import sys, os, json
sys.path.insert(0, ROOT)
os.chdir(ROOT)
out = {"ok": False, "accounts": [], "active_email": "", "error": ""}
try:
    from tools.connectors.portal.client import PortalConnectorClient
    rows = PortalConnectorClient().list_accounts()
    for r in rows:
        if r.get("connector") != "gmail" or r.get("disabled"):
            continue
        out["accounts"].append({
            "label": r.get("label") or "",
            "alias": r.get("alias") or "",
            "active": bool(r.get("active")),
            "status": r.get("status") or "",
            "status_reason": r.get("statusReason") or "",
        })
    out["ok"] = True
except Exception as e:
    out["error"] = "accounts: %s" % type(e).__name__
if out["ok"] and any(a["active"] for a in out["accounts"]):
    try:
        from tools.connectors.gateway.client import ConnectorClient
        from tools.connectors.gateway.merge import PlannedCall
        res = ConnectorClient().execute([PlannedCall(
            position=0, name="GMAIL_WHO_AM_I", connector="gmail",
            tool="GMAIL_WHO_AM_I", arguments={})])
        r = res[0] if res else {}
        if r.get("error"):
            err = r["error"]
            out["identity_error"] = str(err.get("code") or "error") if isinstance(err, dict) else "error"
        d = r.get("data")
        for _ in range(3):
            if isinstance(d, dict) and isinstance(d.get("data"), dict):
                d = d["data"]
        if isinstance(d, dict):
            out["active_email"] = str(d.get("email") or d.get("emailAddress") or "")
    except Exception as e:
        out["identity_error"] = type(e).__name__
print(json.dumps(out))
'''


def _helper_pythons():
    env = os.environ.get("GMAIL_WF_CONNECTOR_PYTHON", "").strip()
    if env:
        return [env]
    home = os.path.expanduser("~")
    cands = [sys.executable]
    cands += sorted(glob.glob(os.path.join(
        home, ".hermes", "installs", "*", "environments", "*", "venv", "bin", "python")))
    cands += sorted(glob.glob(os.path.join(home, ".venvs", "*", "bin", "python")))
    seen, out = set(), []
    for c in cands:
        if c and c not in seen and os.path.exists(c):
            seen.add(c)
            out.append(c)
    return out


def probe_live(timeout=45):
    """Return the helper's dict, or {"ok": False, "error": ...}."""
    code = _PROBE.replace("ROOT", repr(HERMES_AGENT))
    last = "no helper python"
    best = None
    for py in _helper_pythons():
        try:
            p = subprocess.run([py, "-c", code], capture_output=True, text=True,
                               timeout=timeout)
        except (OSError, subprocess.TimeoutExpired) as e:
            last = type(e).__name__
            continue
        lines = (p.stdout or "").strip().splitlines()
        if p.returncode != 0 or not lines:
            last = "helper exit %s" % p.returncode
            continue
        try:
            res = json.loads(lines[-1])
        except ValueError:
            last = "helper output unreadable"
            continue
        if res.get("ok") and res.get("active_email"):
            return res
        if res.get("ok") and best is None:
            best = res  # accounts listed, identity tool missing here; keep looking
        elif not res.get("ok"):
            last = str(res.get("error") or last)
    if best is not None:
        return best
    return {"ok": False, "accounts": [], "active_email": "", "error": last}


def _read_json(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def _write_json(path, doc):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(doc, f, indent=1)
    os.replace(tmp, path)


def _now_local():
    return datetime.datetime.now().astimezone().isoformat(timespec="seconds")


def _dated(snap_dir):
    try:
        names = sorted(n for n in os.listdir(snap_dir)
                       if n.startswith("accounts-") and n.endswith(".json")
                       and n != LIVE_SNAPSHOT)
    except OSError:
        return {}
    return _read_json(os.path.join(snap_dir, names[-1]), {}) if names else {}


def refresh(probe=None, data_dir=None, now=None):
    """Refresh snapshots/accounts-live.json. Returns the written doc."""
    base = data_dir or paths.data_dir()
    snap_dir = os.path.join(base, "snapshots")
    live_path = os.path.join(snap_dir, LIVE_SNAPSHOT)
    ids_path = os.path.join(base, "state", IDENTITIES)
    ids = dict(SEED_IDENTITIES)
    ids.update(_read_json(ids_path, {}) or {})
    stamp = now or _now_local()
    res = (probe or probe_live)()
    prev = _read_json(live_path, {})

    if not res.get("ok"):
        doc = dict(prev) if prev.get("accounts") else dict(_dated(snap_dir) or {})
        doc.setdefault("connector", "gmail")
        doc.setdefault("accounts", [])
        doc["verified"] = False
        doc["refresh_error"] = str(res.get("error") or "connector unreachable")
        doc["last_attempt"] = stamp
        for acc in doc.get("accounts") or []:
            if not acc.get("address") and ids.get(acc.get("label")):
                acc["address"] = ids[acc["label"]]
        _write_json(live_path, doc)
        return doc

    accounts = []
    active_email = str(res.get("active_email") or "")
    for a in res.get("accounts") or []:
        label = a.get("label") or ""
        if not label:
            continue
        if a.get("active") and active_email:
            ids[label] = active_email
        accounts.append({
            "label": label,
            "active": bool(a.get("active")),
            "status": a.get("status") or "",
            "status_reason": a.get("status_reason") or "",
            "address": ids.get(label, ""),
        })
    doc = {
        "connector": "gmail",
        "captured": stamp,
        "source": "connector accounts + GMAIL_WHO_AM_I (active account)",
        "verified": True,
        "refresh_error": "",
        "accounts": accounts,
        "agent_mailbox": prev.get("agent_mailbox") or _dated(snap_dir).get("agent_mailbox") or {
            "address": "mazinbot26@gmail.com", "source": "default"},
    }
    if res.get("identity_error"):
        doc["identity_error"] = res["identity_error"]
    _write_json(ids_path, ids)
    _write_json(live_path, doc)
    return doc


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if "--dry-run" in argv:
        res = probe_live()
        safe = {k: res.get(k) for k in ("ok", "active_email", "error", "identity_error")}
        safe["accounts"] = [{k: a.get(k) for k in ("label", "active", "status")}
                            for a in res.get("accounts") or []]
        print(json.dumps(safe))
        return 0
    doc = refresh()
    print("mailbox accounts: %d (%s)" % (
        len(doc.get("accounts") or []),
        "verified" if doc.get("verified") else "unverified"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
