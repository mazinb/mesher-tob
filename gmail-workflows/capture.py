#!/usr/bin/env python3
"""Intuitive capture loop for gmail-workflows (plan: gmail-flows-v4 S9+).

Forward-email -> password check -> open Hermes chat -> save secret -> suggest rule:

  1. Manual run (allowlisted senders only): when a forwarded (or unmatched) email
     arrives at bot26, attachments are saved under results/capture/<msg id>/ and
     PDFs are checked for encryption (/Encrypt + qpdf --is-encrypted).
     A clean, reusable secret name is derived from the ORIGINAL sender + subject
     (e.g. "sbi" for SBI statements, checking existing secrets first).
       - secret missing OR stored secret fails to unlock ->
           * record structured pending capture in state/capture_pending.json
           * send a once-only APNs push notification that taps straight into a
             Hermes chat pre-seeded to capture & save the password via attach.py
           * also send the email reply fallback ("password ...")
       - secret present & unlock succeeds (or nothing encrypted) ->
           * save unlocked files, park a clean suggested rule in rules_pending,
             and send a once-only APNs push + email offer.
  2. Existing-flow unlock failure: when router.py matches an existing flow (e.g.
     sbi-statement) whose unlock secret is missing or wrong, it calls
     record_flow_password_needed() so the exact same pending capture + APNs chat
     push guides Mazin to save the secret.
  3. Completion: either
       - Hermes saves the secret via attach.py secret set <name> --stdin and
         runs `capture.py complete <mid>` right inside the chat turn, OR
       - the next `capture.py poll` detects the secret now exists / updated, OR
       - Mazin replies by email with `password ...`.
     Unlock completes, files are saved, pending capture clears, and (for one-off
     captures) the suggested rule is parked & offered once.

Usage:
  capture.py poll [--dry-run] [--flows ...] [--limit N] [--json]
  capture.py complete <msg_id> [--flows ...] [--json]
"""
import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime, timezone

import attach
import settings
import author
import companion
import engine
import history
import paths
import people
import push_notify
import router
import rules_email
import runlog

BASE = os.path.dirname(os.path.abspath(__file__))
STATE_DIR = paths.STATE_DIR
SEEN_FILE = os.path.join(STATE_DIR, "capture_seen.json")
PENDING_FILE = os.path.join(STATE_DIR, "capture_pending.json")
WORKFLOW = "capture"

SUBJECT_STOP = {
    "from", "with", "this", "that", "your", "have", "will",
    "email", "gmail", "https", "mail", "www",
    "january", "february", "march", "april", "june", "july",
    "august", "september", "october", "november", "december",
    "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug",
    "sep", "sept", "oct", "nov", "dec",
}

GENERIC_DOMAINS = {
    "gmail", "googlemail", "yahoo", "outlook", "hotmail", "live",
    "icloud", "me", "mac", "proton", "protonmail", "aol", "fastmail",
}

KNOWN_SECRET_BRANDS = (
    ("sbi", ("sbi", "state bank")),
    ("hdfc", ("hdfc",)),
    ("icici", ("icici",)),
    ("scb", ("scb", "siam commercial")),
    ("uob", ("uob",)),
    ("hsbc", ("hsbc",)),
    ("citi", ("citibank", "citi")),
    ("amex", ("american express", "amex")),
    ("enbd", ("emirates nbd", "enbd")),
    ("wio", ("wio",)),
    ("ibkr", ("interactive brokers", "ibkr")),
    ("zerodha", ("zerodha",)),
    ("cams", ("camsonline", "cams")),
    ("kfintech", ("kfintech",)),
    ("axis", ("axisbank", "axis bank")),
    ("kotak", ("kotak",)),
    ("dbs", ("dbs",)),
)


def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def load_seen(path=None):
    try:
        with open(path or SEEN_FILE) as f:
            doc = json.load(f)
    except FileNotFoundError:
        doc = {}
    return {"seen": doc.setdefault("seen", {})}


def save_seen(state, path=None):
    path = path or SEEN_FILE
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump(state, f, indent=1)
    os.replace(tmp, path)


def load_pending(path=None):
    try:
        with open(path or PENDING_FILE) as f:
            doc = json.load(f)
    except FileNotFoundError:
        doc = {}
    state = {"pending": doc.setdefault("pending", {})}
    # non-pending bookkeeping (resume_scan stamp) survives the round-trip
    for key, value in doc.items():
        if key != "pending":
            state[key] = value
    return state


def save_pending(state, path=None):
    path = path or PENDING_FILE
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump(state, f, indent=1, sort_keys=True)
    os.replace(tmp, path)


def _secrets_mtime():
    """Newest change across vault + legacy secret stores (see attach.secrets_mtime)."""
    return attach.secrets_mtime()


# ------------------------------------------------------------------ naming

def _domain_brand(addr):
    if not addr or "@" not in addr:
        return ""
    host = addr.split("@", 1)[1].lower().strip()
    parts = [p for p in host.split(".") if p]
    if not parts:
        return ""
    # Handle ccTLD like co.in, co.th, com.sg, org.uk
    if len(parts) >= 3 and parts[-2] in ("co", "com", "org", "net", "ac", "gov"):
        brand = parts[-3]
    elif len(parts) >= 2:
        brand = parts[-2]
    else:
        brand = parts[0]
    if brand in GENERIC_DOMAINS:
        return ""
    return engine._slug(brand)


def secret_name(from_field, subject, existing=None):
    """Deterministic, reusable secret name from the original sender + subject.

    Prefers known institution slugs (e.g. 'sbi'), then existing matching secrets,
    then sender domain brand (so monthly statements share one secret name),
    falling back to a date-stripped subject slug.
    """
    existing_set = set(existing) if existing is not None else set()
    addr = rules_email.sender_address(from_field) or ""
    hay = ("%s %s" % (from_field or "", subject or "")).lower()

    for slug, aliases in KNOWN_SECRET_BRANDS:
        for alias in aliases:
            if re.search(r"(?<![a-z0-9])" + re.escape(alias) + r"(?![a-z0-9])", hay):
                return slug

    brand = _domain_brand(addr)
    if brand:
        if brand in existing_set:
            return brand
        cand = "%s-pdf" % brand
        if cand in existing_set:
            return cand
        return brand

    toks = subject_tokens(subject)
    if toks:
        base = engine._slug("-".join(toks[:2]))[:40]
        if base in existing_set:
            return base
        return base or "capture-secret"

    fallback = engine._slug("%s %s" % (addr or "unknown", str(subject or "")))[:60]
    return fallback or "capture-secret"


def subject_tokens(subject):
    """Up to 3 lowercase keyword tokens for match.subject (4+ chars, no months/years/numbers)."""
    cleaned = strip_subject_prefixes(subject)
    seen, out = set(), []
    for tok in re.split(r"[^A-Za-z0-9]+", cleaned):
        low = tok.lower()
        if len(low) < 4 or low in SUBJECT_STOP or low in seen:
            continue
        if low.isdigit():
            continue
        seen.add(low)
        out.append(low)
        if len(out) == 3:
            break
    return out


def strip_subject_prefixes(subject):
    text = str(subject or "").strip()
    while True:
        nxt = re.sub(r"^(?:re|fwd?|tr)\s*:\s*|\[[^\]]*\]\s*", "", text, count=1, flags=re.IGNORECASE).strip()
        if nxt == text:
            return text
        text = nxt


def norm_subject(subject):
    """Subject with Re:/Fwd:/[tag] prefixes stripped, lowercased, for reply matching."""
    return strip_subject_prefixes(subject).lower()


def draft_flow(orig_from, orig_subject, att_names, encrypted, secret, mid):
    """Candidate flow from one captured mail; validated via the engine."""
    clean_subj = strip_subject_prefixes(orig_subject) or "Forwarded mail"
    addr = rules_email.sender_address(orig_from)
    flow = {
        "name": clean_subj[:60],
        "watch_mailbox": "active",
        "reply_mailbox": "agent",
        "match": {
            "subject": subject_tokens(clean_subj),
            "from": [addr or "unknown-sender"],
        },
    }
    fid = "captured-%s-%s" % (engine._slug(flow["name"]),
                     re.sub(r"[^A-Za-z0-9-]+", "", str(mid)))
    flow["id"] = fid.strip("-") or "captured-mail"
    steps = []
    if att_names:
        steps.append({"type": "attachment", "require": True})
        if encrypted and secret:
            steps.append({"type": "unlock", "secret": secret})
        steps.append({"type": "save"})  # normalize -> results/<id>
    steps.append({"type": "notify"})
    flow["steps"] = steps
    engine.validate_flow(flow)
    return engine.normalize(flow)


# ------------------------------------------------------------------- texts & prompts

_PW_RE = re.compile(r"^password\s*[: ]\s*(.+)$", re.IGNORECASE)


def extract_password(body):
    """Password from the first 'password ...' body line; quotes stripped."""
    for line in rules_email.clean_body(body).splitlines():
        line = line.strip()
        if not line:
            continue
        m = _PW_RE.match(line)
        if m:
            return m.group(1).strip().strip("\"'")
    return None


def ask_markdown(orig_subject, enc_names, secret, wrong_pw=False):
    if len(enc_names) == 1:
        locked = "this PDF is locked (%s)" % enc_names[0]
    else:
        locked = "these PDFs are locked (%s)" % ", ".join(enc_names)
    if wrong_pw:
        lead = 'Got "%s" - %s, and the saved password "%s" did not unlock it.' % (
            orig_subject, locked, secret)
    else:
        lead = 'Got "%s" - %s and I do not have the password yet.' % (
            orig_subject, locked)
    return (
        "%s\n\n"
        "Open the Hermes app (tap the notification or Flows tab) to enter and save it in chat, "
        "or reply to this email with a line like:\n"
        "    password thePassWord\n\n"
        '(I will store it as secret "%s" for next time.)'
        % (lead, secret)
    )


def offer_markdown(flow, kind, unlocked=()):
    """'make this a rule?' (password round-trip) or the lighter
    'want this every time?' (plain success); draft + approve line shared."""
    if kind == "rule":
        lead = "Done - password stored, unlocked and filed%s." % (
            " (%s)" % ", ".join(unlocked) if unlocked else "")
        ask = "Make this a rule? Then I will do this automatically:"
    else:
        lead = "Processed and filed the attachments from that mail."
        ask = "Want this every time? I can do the same automatically:"
    return "%s\n\n%s\n\n%s" % (
        lead, ask, rules_email.proposal_markdown(flow))


def build_password_chat_prompt(entry):
    """Pre-seeded Hermes chat prompt to capture & save a PDF password, unlock, and suggest a rule."""
    mid = str(entry.get("id") or "")
    secret = str(entry.get("secret") or "pdf-secret")
    orig_subj = strip_subject_prefixes(entry.get("orig_subject") or entry.get("subject") or "Forwarded email")
    orig_from = str(entry.get("orig_from") or entry.get("from") or "unknown sender")
    enc_names = entry.get("enc_names") or []
    files_str = ", ".join(enc_names) if enc_names else "encrypted PDF"
    reason = entry.get("reason") or "missing_secret"
    flow_id = entry.get("flow_id")
    status_line = (
        'The saved secret "%s" failed to unlock it.' % secret
        if reason == "wrong_password"
        else 'No saved password exists yet under secret "%s".' % secret
    )
    next_rule = (
        'This email matched existing flow "%s", so once unlocked it will finish automatically.' % flow_id
        if flow_id
        else "Once unlocked, offer to approve or customize the suggested reusable rule for future emails like this."
    )
    return (
        "Forwarded email needs a PDF password:\n"
        "- Subject: %s\n"
        "- Original sender: %s\n"
        "- Locked file(s): %s\n"
        "- Secret name: %s (capture ID: %s)\n"
        "- Status: %s\n\n"
        "Please ask me for the PDF password now. When I reply with it:\n"
        "1. Save it securely without echoing it back:\n"
        "   printf '%%s' '<password>' | GMAIL_WF_DATA_DIR=\"$HOME/.hermes/gmail-workflows-data\" "
        "/usr/bin/python3 %s/attach.py secret set %s --stdin\n"
        "2. Immediately unlock and finish the capture:\n"
        "   GMAIL_WF_DATA_DIR=\"$HOME/.hermes/gmail-workflows-data\" "
        "/usr/bin/python3 %s/capture.py complete %s --json\n"
        "3. Report the saved unlocked file path. %s"
        % (orig_subj, orig_from, files_str, secret, mid, status_line, BASE, secret, BASE, mid, next_rule)
    )


def build_rule_chat_prompt(flow):
    """Pre-seeded Hermes chat prompt to review, tweak, or approve a suggested rule."""
    name = flow.get("name") or flow.get("id") or "Suggested rule"
    slug = flow.get("id") or ""
    match = flow.get("match") or {}
    steps = [s.get("type") for s in (flow.get("steps") or [])]
    return (
        "Help me review or approve this suggested email flow:\n"
        "- Name: %s (slug: %s)\n"
        "- Match from: %s | subject: %s\n"
        "- Steps: %s\n\n"
        "Ask if I want to approve it as-is or tweak the sender/subject/steps, then apply my choice via gmail-workflows."
        % (name, slug, ", ".join(match.get("from") or []),
           ", ".join(match.get("subject") or []), " -> ".join(steps))
    )


# --------------------------------------------------------------- push alerts

def _notify_needs_password(mid, entry, dry_run=False):
    """Send a once-only APNs push opening Hermes chat to capture & save the password."""
    if dry_run or entry.get("push_sent_at"):
        return []
    short_subj = strip_subject_prefixes(entry.get("orig_subject") or entry.get("subject") or "Email")[:42]
    reason = entry.get("reason") or "missing_secret"
    title = "%s needs a password" % short_subj
    body = (
        "Saved password didn't unlock it — tap to update in chat"
        if reason == "wrong_password"
        else "Tap to open chat, enter & save password"
    )
    prompt = build_password_chat_prompt(entry)
    res = push_notify.send_chat_prompt(
        title=title,
        body=body,
        prompt=prompt,
        thread="flow-capture:%s" % mid,
        extra={"capture_id": str(mid), "secret": str(entry.get("secret") or "")},
        auto_send=True,
        dry_run=dry_run,
    )
    entry["push_sent_at"] = now()
    return res


def _notify_rule_suggested(flow, orig_mid, dry_run=False):
    """Send a once-only APNs push announcing a suggested rule."""
    if dry_run:
        return []
    title = "Rule suggested: %s" % (flow.get("name") or flow.get("id"))[:40]
    body = "Tap to review or approve in chat (or Flows tab)"
    return push_notify.send_chat_prompt(
        title=title,
        body=body,
        prompt=build_rule_chat_prompt(flow),
        thread="flow-suggest:%s" % flow.get("id"),
        extra={"rule_slug": str(flow.get("id") or ""), "capture_id": str(orig_mid)},
        auto_send=False,
        dry_run=dry_run,
    )


# --------------------------------------------------------------- detection

def _is_rule(mail):
    return rules_email._is_rule(mail)


def is_forwarded(item):
    """True when the email looks forwarded (Fwd:/FW: subject or forwarded body headers)."""
    if router.extract_forwarded(item):
        return True
    return bool(re.match(r"^\s*(?:fwd?|tr)\s*:", str(item.get("subject") or ""), re.IGNORECASE))


def matched_by_any(item, flows, pdoc):
    """True when any enabled flow matches the mail or its forwarded view
    (exact router/trigger match semantics incl. people expansion)."""
    views = [item]
    fwd = router.extract_forwarded(item)
    if fwd:
        views.append({**item,
                      "from": fwd.get("from") or item.get("from"),
                      "subject": fwd.get("subject") or item.get("subject"),
                      "date": fwd.get("date") or item.get("date")})
    for msg in views:
        if pdoc is not None:
            people.learn_named_addrs(str(msg.get("from") or ""), pdoc)
            for field in ("to", "cc"):
                people.learn_named_addrs(str(msg.get(field) or ""), pdoc)
            people.learn_ics("%s\n%s" % (msg.get("body") or "",
                                          msg.get("preview") or ""), pdoc)
            participants = people.participants(msg, pdoc)
        else:
            participants = None
        for raw in flows:
            flow = (people.expand_participants(raw, pdoc, participants)
                    if pdoc is not None else raw)
            if engine.matches(flow, msg, participants=participants):
                return True
    return False


def _qpdf_is_encrypted(data):
    qpdf_bin = shutil.which("qpdf") or os.path.expanduser("~/bin/qpdf")
    if not qpdf_bin or not os.path.exists(qpdf_bin):
        return False
    fd, tmp = tempfile.mkstemp(suffix=".pdf")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        r = subprocess.run([qpdf_bin, "--is-encrypted", tmp],
                           capture_output=True, timeout=10)
        return r.returncode == 0
    except Exception:
        return False
    finally:
        try:
            os.unlink(tmp)
        except OSError:
            pass


def encrypted_names(atts):
    """Attachment names whose PDF bytes are password-encrypted (/Encrypt or qpdf)."""
    out = []
    for att in atts or []:
        if not str(att.get("name") or "").lower().endswith(".pdf"):
            continue
        try:
            data = attach.attachment_bytes(att)
        except Exception:
            continue
        if b"/Encrypt" in data or _qpdf_is_encrypted(data):
            out.append(att.get("name") or "attachment.pdf")
    return out


def _save_originals(mid, atts):
    """Best-effort one-off save of the raw attachments; returns paths."""
    saved = []
    root = os.path.join(paths.RESULTS_DIR, "capture", str(mid))
    for att in atts or []:
        if "b64" not in att:
            continue
        try:
            data = attach.attachment_bytes(att)
        except Exception:
            continue
        os.makedirs(root, exist_ok=True)
        dst = os.path.join(
            root, engine._safe_slug(att.get("name") or "attachment"))
        with open(dst, "wb") as f:
            f.write(data)
        saved.append(os.path.relpath(dst, paths.DATA_DIR))
    return saved


def _load_saved_originals(mid, enc_names=()):
    """Fallback attachment loader from results/capture/<mid>/ if mail fetch fails."""
    import base64
    root = os.path.join(paths.RESULTS_DIR, "capture", str(mid))
    if not os.path.isdir(root):
        return []
    atts = []
    for fname in sorted(os.listdir(root)):
        fpath = os.path.join(root, fname)
        if not os.path.isfile(fpath):
            continue
        if enc_names and not fname.lower().endswith(".pdf"):
            continue
        with open(fpath, "rb") as f:
            b64 = base64.b64encode(f.read()).decode("ascii")
        atts.append({"name": fname, "b64": b64})
    return atts


def orig_view(item):
    """(from, subject) of the ORIGINAL mail behind a forward, else the
    message's own - the identity the draft rule is built from."""
    fwd = router.extract_forwarded(item)
    if fwd:
        return (fwd.get("from") or item.get("from"),
                fwd.get("subject") or item.get("subject"))
    return (item.get("from"), item.get("subject"))


# ------------------------------------------------------------------- legs

def _park_and_offer(flow, orig_mid, sender, kind, unlocked, rules_pending,
                    rules_pending_path, dry_run, replies):
    """Park the draft in rules_email's pending store + send the offer + push."""
    if not dry_run:
        rules_pending["pending"][flow["id"]] = {
            "flow": flow,
            "from": sender,
            "msg_id": str(orig_mid),
            "proposed_at": now(),
            "via": "capture",
        }
        rules_email.save_pending(rules_pending, rules_pending_path)
        rules_email.send_reply(orig_mid, offer_markdown(flow, kind, unlocked))
        _notify_rule_suggested(flow, orig_mid, dry_run=dry_run)
    replies.append((str(orig_mid), "offer-%s" % kind))


def record_flow_password_needed(item, flow, secret, atts, err="",
                                pending_path=None, dry_run=False):
    """Record a needs_password capture when an existing flow's unlock step fails.

    Idempotent: if this message is already pending with a sent push, does nothing.
    """
    mid = str(item.get("id") or "")
    if not mid:
        return None
    pending = load_pending(pending_path)
    existing = pending["pending"].get(mid)
    if existing and existing.get("push_sent_at"):
        return existing
    orig_from, orig_subject = orig_view(item)
    enc = encrypted_names(atts) if atts else [
        a.get("name") for a in (atts or [])
        if str(a.get("name") or "").lower().endswith(".pdf")
    ]
    have = set() if dry_run else set(attach.secret_names())
    reason = "wrong_password" if secret in have else "missing_secret"
    if not dry_run and atts:
        _save_originals(mid, atts)
    entry = {
        "id": mid,
        "status": "needs_password",
        "reason": reason,
        "secret": secret,
        "flow_id": flow.get("id"),
        "orig_from": orig_from,
        "orig_subject": orig_subject,
        "subject": item.get("subject"),
        "from": item.get("from"),
        "enc_names": enc or ["attachment.pdf"],
        "att_names": [a.get("name") for a in (atts or []) if a.get("name")],
        "asked_at": now(),
        "last_tried_secrets_mtime": _secrets_mtime() if reason == "wrong_password" else 0.0,
    }
    if not dry_run:
        _notify_needs_password(mid, entry, dry_run=dry_run)
        pending["pending"][mid] = entry
        save_pending(pending, pending_path)
    return entry


def _manual_run(item, seen, seen_state, seen_path, pending, pending_path,
                rules_pending, rules_pending_path, dry_run, records, replies):
    mid = str(item["id"])
    orig_from, orig_subject = orig_view(item)
    atts = []
    if item.get("attachments") and not dry_run:
        atts = [a for a in companion.fetch_attachments(mid, item["attachments"])
                if a.get("b64")]
    saved = [] if dry_run else _save_originals(mid, atts)
    enc_names = encrypted_names(atts) if atts else []
    have = set() if dry_run else set(attach.secret_names())
    secret = secret_name(orig_from, orig_subject, existing=have) if enc_names else None

    rec = {"id": mid, "from": item.get("from"), "subject": item.get("subject")}
    need_pw_reason = None
    unlocked = []

    if enc_names and secret not in have:
        need_pw_reason = "missing_secret"
    elif enc_names and not dry_run:
        res = attach.unlock_payload(
            {"message_id": mid, "rule": "capture", "attachments": atts},
            secret_name_override=secret,
        )
        bad = [r for r in res["results"] if r.get("status") == "error"]
        if bad:
            need_pw_reason = "wrong_password"
        else:
            unlocked = [r["file"] for r in res["results"] if r.get("file")]

    if need_pw_reason is not None:
        entry = {
            "id": mid,
            "status": "needs_password",
            "reason": need_pw_reason,
            "secret": secret,
            "flow_id": None,
            "orig_from": orig_from,
            "orig_subject": orig_subject,
            "subject": item.get("subject"),
            "from": item.get("from"),
            "enc_names": enc_names,
            "att_names": [a.get("name") for a in atts if a.get("name")],
            "asked_at": now(),
            "last_tried_secrets_mtime": _secrets_mtime() if need_pw_reason == "wrong_password" else 0.0,
        }
        if not dry_run:
            rules_email.send_reply(
                mid,
                ask_markdown(orig_subject, enc_names, secret,
                             wrong_pw=(need_pw_reason == "wrong_password")),
            )
            _notify_needs_password(mid, entry, dry_run=dry_run)
            pending["pending"][mid] = entry
            save_pending(pending, pending_path)
        replies.append((mid, "ask-password"))
        rec["action"] = "asked"
        rec["secret"] = secret
        rec["reason"] = need_pw_reason
        stages = ("run", "ask")
    else:
        flow = draft_flow(
            orig_from,
            orig_subject,
            [a.get("name") for a in atts] or [a.get("name") for a in item.get("attachments") or []],
            bool(enc_names),
            secret,
            mid,
        )
        _park_and_offer(flow, mid, item.get("from"), "again", unlocked or saved,
                        rules_pending, rules_pending_path, dry_run, replies)
        rec["action"] = "offered"
        rec["flow"] = flow["id"]
        stages = ("run", "offer")
    rec["saved"] = saved
    records.append(rec)
    if not dry_run:
        stamp = now()
        for stage in stages:
            seen["%s:%s" % (stage, mid)] = stamp
        save_seen(seen_state, seen_path)


def complete_pending(orig_mid, pending_path=None, rules_pending_path=None,
                     seen_path=None, flows_path=None, dry_run=False,
                     refresh_console=False):
    """Attempt to unlock & finish a pending capture after its secret has been saved.

    Works for both one-off captures (parks suggested rule) and flow-triggered
    captures (saves unlocked PDF under results/<flow_id>/).
    """
    orig_mid = str(orig_mid)
    pending = load_pending(pending_path)
    entry = pending["pending"].get(orig_mid)
    if not entry:
        return {"ok": False, "id": orig_mid, "detail": "no pending capture %r" % orig_mid}

    secret = entry["secret"]
    have = set(attach.secret_names())
    if secret not in have:
        return {"ok": False, "id": orig_mid, "secret": secret,
                "detail": "secret %r not stored yet" % secret}

    atts = []
    try:
        manifest = companion.read_one(orig_mid).get("attachments")
    except Exception:
        manifest = None
    if manifest and not dry_run:
        try:
            atts = [a for a in companion.fetch_attachments(orig_mid, manifest) if a.get("b64")]
        except Exception:
            atts = []
    if not atts and not dry_run:
        atts = _load_saved_originals(orig_mid, entry.get("enc_names") or ())

    unlocked, bad = [], []
    rule_dir = entry.get("flow_id") or "capture"
    if atts and not dry_run:
        res = attach.unlock_payload(
            {"message_id": orig_mid, "rule": rule_dir, "attachments": atts},
            secret_name_override=secret,
        )
        bad = [r for r in res["results"] if r.get("status") == "error"]
        unlocked = [r["file"] for r in res["results"] if r.get("file")]

    if bad:
        if not dry_run:
            entry["reason"] = "wrong_password"
            entry["last_tried_secrets_mtime"] = _secrets_mtime()
            pending["pending"][orig_mid] = entry
            save_pending(pending, pending_path)
        return {
            "ok": False,
            "id": orig_mid,
            "secret": secret,
            "detail": "; ".join(r.get("detail") or "unlock failed" for r in bad),
        }

    out = {"ok": True, "id": orig_mid, "secret": secret, "unlocked": unlocked}
    if not dry_run:
        pending["pending"].pop(orig_mid, None)
        save_pending(pending, pending_path)
        history.emit("run", orig_mid, actor="engine",
                     meta={"kind": "capture-unlock", "unlocked": len(unlocked),
                           "flow_id": entry.get("flow_id")})

    if not entry.get("flow_id"):
        rules_pending = rules_email.load_pending(rules_pending_path)
        flow = draft_flow(
            entry.get("orig_from"),
            entry.get("orig_subject"),
            [a.get("name") for a in atts] or entry.get("att_names") or entry.get("enc_names") or [],
            True,
            secret,
            orig_mid,
        )
        replies = []
        _park_and_offer(flow, orig_mid, entry.get("from"), "rule", unlocked,
                        rules_pending, rules_pending_path, dry_run, replies)
        out["flow"] = flow["id"]
        if not dry_run:
            seen_state = load_seen(seen_path)
            seen_state["seen"]["offer:%s" % orig_mid] = now()
            save_seen(seen_state, seen_path)
    else:
        out["flow_id"] = entry["flow_id"]

    if refresh_console and not dry_run:
        try:
            import console as _console
            _console.snapshot(flows_path=flows_path, pending_path=rules_pending_path,
                              capture_pending_path=pending_path)
        except Exception:
            pass
    return out


def _password_reply(item, seen, seen_state, seen_path, pending, pending_path,
                    rules_pending, rules_pending_path, dry_run, records,
                    replies):
    mid = str(item["id"])
    pw = extract_password(item.get("body"))
    orig_mid = entry = None
    for omid, cand in sorted(pending["pending"].items(),
                             key=lambda kv: str(kv[1].get("asked_at") or "")):
        norm = norm_subject(item.get("subject"))
        if norm in (norm_subject(cand.get("subject")),
                    norm_subject(cand.get("orig_subject"))):
            orig_mid, entry = omid, cand
            break
    rec = {"id": mid, "from": item.get("from"), "subject": item.get("subject")}
    if entry is None or not pw:
        rec["action"] = "pw-unmatched"
        seen_key = "pw-unmatched:%s" % mid
    else:
        secret = entry["secret"]
        stored = None
        if not dry_run:
            # S11: the answer lands in the vault 'pdf-passwords' section
            # (name + sender/subject pattern hints); secrets.json only if
            # the vault is unavailable. Values never reach logs/state.
            stored = attach.store_password(
                secret, pw,
                sender_contains=rules_email.sender_address(
                    entry.get("orig_from") or ""),
                subject_contains=subject_tokens(entry.get("orig_subject")))
        atts = []
        try:
            manifest = companion.read_one(orig_mid).get("attachments")
        except Exception:
            manifest = None
        if manifest and not dry_run:
            atts = [a for a in companion.fetch_attachments(orig_mid, manifest)
                    if a.get("b64")]
        if not atts and not dry_run:
            atts = _load_saved_originals(orig_mid, entry.get("enc_names") or ())
        unlocked, bad = [], []
        if atts and not dry_run:
            res = attach.unlock_payload(
                {"message_id": str(orig_mid), "rule": entry.get("flow_id") or "capture",
                 "attachments": atts}, secret_name_override=secret)
            bad = [r for r in res["results"] if r.get("status") == "error"]
            unlocked = [r["file"] for r in res["results"] if r.get("file")]
        if bad:
            if not dry_run:
                entry["reason"] = "wrong_password"
                entry["last_tried_secrets_mtime"] = _secrets_mtime()
                pending["pending"][orig_mid] = entry
                save_pending(pending, pending_path)
                rules_email.send_reply(
                    mid, "Could not unlock with that password (%s) - "
                    "reply again with the correct one."
                    % "; ".join(r.get("detail") or "error" for r in bad))
                replies.append((mid, "pw-retry"))
            rec["action"] = "pw-retry"
            seen_key = "pw:%s" % mid  # consume; pending stays for the retry
        else:
            if not entry.get("flow_id"):
                flow = draft_flow(entry.get("orig_from"),
                                  entry.get("orig_subject"),
                                  [a.get("name") for a in atts] or
                                  entry.get("enc_names") or [],
                                  True, secret, orig_mid)
                _park_and_offer(flow, orig_mid, entry.get("from"), "rule",
                                unlocked, rules_pending, rules_pending_path,
                                dry_run, replies)
                rec["flow"] = flow["id"]
            if not dry_run:
                pending["pending"].pop(orig_mid, None)
                save_pending(pending, pending_path)
            rec["action"] = "pw-applied"
            rec["orig"] = orig_mid
            if stored:
                rec["secret_stored"] = stored
            seen_key = "offer:%s" % orig_mid
    records.append(rec)
    if not dry_run:
        seen[seen_key] = now()
        if rec["action"] == "pw-applied":
            seen["pw:%s" % mid] = seen[seen_key]  # reply consumed either way
        save_seen(seen_state, seen_path)


def _resume_scan_state(pending):
    return pending.setdefault("resume_scan", {"last_at": "", "last_mtime": 0.0})


def _resume_scan_due(pending):
    """True when the resume sweep may run: interval elapsed, first run, or a
    secret store changed since the last scan (new password -> apply now, the
    interval only bounds idle re-checks)."""
    state = _resume_scan_state(pending)
    mtime = _secrets_mtime()
    if not state.get("last_at") or mtime > float(state.get("last_mtime") or 0):
        return True
    interval = settings.resume_scan_seconds()
    try:
        last = datetime.fromisoformat(str(state["last_at"]))
        age = datetime.now(timezone.utc) - last
    except ValueError:
        return True
    return age.total_seconds() >= interval


def _resume_scan_stamp(pending, pending_path):
    state = _resume_scan_state(pending)
    state["last_at"] = now()
    state["last_mtime"] = _secrets_mtime()
    save_pending(pending, pending_path)


def _auto_resume_pending(pending, pending_path, rules_pending_path, seen_path,
                         flows_path, dry_run, records):
    """If a secret for a pending capture was saved via chat/CLI/vault, unlock
    and finish it -- silently, no reply, no second push (Mazin's rule: a saved
    password applies itself to every waiting mail).

    Throttled by settings resume_scan_seconds (default 1h) except when a
    secret store changed since the last scan, which triggers an immediate pass.
    """
    if dry_run or not pending["pending"]:
        return
    if not _resume_scan_due(pending):
        return
    have = set(attach.secret_names())
    mtime = _secrets_mtime()
    for omid, entry in list(pending["pending"].items()):
        secret = entry.get("secret")
        if not secret or secret not in have:
            continue
        # Don't re-try a wrong password until a secret store was actually updated
        if entry.get("reason") == "wrong_password" and mtime <= float(entry.get("last_tried_secrets_mtime") or 0):
            continue
        res = complete_pending(
            omid,
            pending_path=pending_path,
            rules_pending_path=rules_pending_path,
            seen_path=seen_path,
            flows_path=flows_path,
            dry_run=dry_run,
            refresh_console=False,
        )
        records.append({
            "id": omid,
            "from": entry.get("from"),
            "subject": entry.get("subject"),
            "action": "pw-applied" if res["ok"] else "pw-retry",
            "secret": secret,
            **({"flow": res["flow"]} if "flow" in res else {}),
            **({"error": res["detail"]} if not res["ok"] else {}),
        })
    # every due pass stamps, candidate or not: a store change with no match is
    # consumed here, and idle scans stay bounded by the interval
    pending = load_pending(pending_path)  # complete_pending rewrote the doc
    _resume_scan_stamp(pending, pending_path)


# -------------------------------------------------------------------- poll

def poll(dry_run=False, flows_path=None, limit=25, seen_path=None,
         pending_path=None, rules_pending_path=None, people_path=None,
         log_path=None):
    """One capture pass over recent bot26 inbox messages."""
    seen_state = load_seen(seen_path)
    seen = seen_state["seen"]
    pending = load_pending(pending_path)
    rules_pending = rules_email.load_pending(rules_pending_path)
    flows = router.enabled_flows(flows_path or author.DEFAULT_FLOWS)
    pdoc = None
    people_path = people_path or people.DEFAULT_STATE
    if people_path != "none":
        pdoc = people.load_state(people_path)

    records, replies = [], []

    # phase 0: auto-resume any pending captures whose secret was saved via chat/CLI
    _auto_resume_pending(pending, pending_path, rules_pending_path, seen_path,
                         flows_path, dry_run, records)
    pending = load_pending(pending_path)
    rules_pending = rules_email.load_pending(rules_pending_path)

    items = {}
    for meta in companion.list_inbox(limit=limit):
        mid = str(meta.get("id") or "")
        if not mid:
            continue
        if any("%s:%s" % (s, mid) in seen for s in (
                "self", "sender", "rule-mail", "approval", "routed",
                "pw", "skip")):
            continue
        item = companion.read_one(mid)
        item["id"] = mid
        items[mid] = item

    # phase 1: password replies to pending asks (consumed before manual runs)
    handled = set()
    for mid, item in items.items():
        if "pw:%s" % mid in seen or "pw-unmatched:%s" % mid in seen:
            continue
        sender = item.get("from")
        if rules_email.from_self(sender) or not rules_email.allowlisted(sender):
            continue
        if not pending["pending"]:
            continue
        if extract_password(item.get("body")) is None:
            continue
        handled.add(mid)
        _password_reply(item, seen, seen_state, seen_path, pending,
                        pending_path, rules_pending, rules_pending_path,
                        dry_run, records, replies)

    # phase 2: manual-run candidacy for whatever is left
    for mid, item in items.items():
        if mid in handled or "run:%s" % mid in seen or "pw-unmatched:%s" % mid in seen:
            continue
        sender = item.get("from")
        if rules_email.from_self(sender):
            action = "self"
        elif not rules_email.allowlisted(sender):
            action = "sender"
        elif _is_rule(item):
            action = "rule-mail"
        elif rules_email.extract_approval(item) is not None:
            action = "approval"
        elif extract_password(item.get("body")) is not None:
            action = "pw-skip"  # stale/unmatched pw reply; never a manual run
        elif matched_by_any(item, flows, pdoc):
            action = "routed"  # the router's domain; never double-process
        else:
            _manual_run(item, seen, seen_state, seen_path, pending,
                        pending_path, rules_pending, rules_pending_path,
                        dry_run, records, replies)
            continue
        records.append({"id": mid, "from": sender,
                        "subject": item.get("subject"), "action": action})
        if not dry_run:
            key = "skip" if action == "pw-skip" else action
            seen["%s:%s" % (key, mid)] = now()

    if not dry_run:
        save_seen(seen_state, seen_path)
        if pdoc is not None and pdoc.get("people"):
            people.save_state(people_path, pdoc)
    if records and not dry_run:
        runlog.log(
            WORKFLOW,
            [r["id"] for r in records],
            ["%s %s %s%s" % (r["action"], r["id"], r.get("subject") or "",
                             (" -> %s" % r["flow"]) if "flow" in r else "")
             for r in records],
            "msgs=%d acted=%d" % (
                len(records),
                sum(1 for r in records if r["action"] in
                    ("asked", "offered", "pw-applied", "pw-retry"))),
            path=log_path,
        )
    return records


def main():
    ap = argparse.ArgumentParser(
        description="intuitive capture loop (manual runs + password chat + rule offers)")
    sub = ap.add_subparsers(dest="cmd")

    p_poll = sub.add_parser("poll", help="poll bot26 inbox for captures")
    p_poll.add_argument("--dry-run", action="store_true",
                        help="report would-be actions; write/send nothing")
    p_poll.add_argument("--flows", default=None, help="flows.json override")
    p_poll.add_argument("--limit", type=int, default=25)
    p_poll.add_argument("--people", default=None,
                        help="name->email cache; 'none' disables resolution")
    p_poll.add_argument("--json", action="store_true")

    p_comp = sub.add_parser("complete", help="unlock and finish a pending capture after secret is saved")
    p_comp.add_argument("msg_id", help="pending capture message id")
    p_comp.add_argument("--flows", default=None, help="flows.json override")
    p_comp.add_argument("--dry-run", action="store_true")
    p_comp.add_argument("--json", action="store_true")

    a = ap.parse_args()
    if a.cmd == "complete":
        res = complete_pending(a.msg_id, flows_path=a.flows, dry_run=a.dry_run,
                               refresh_console=True)
        if a.json:
            print(json.dumps(res, indent=1))
        else:
            print(("ok  " if res["ok"] else "FAIL") + " %s: %s" % (
                res["id"], res.get("detail") or ", ".join(res.get("unlocked") or ["done"])))
        return 0 if res["ok"] else 1

    # default to poll
    records = poll(
        dry_run=getattr(a, "dry_run", False),
        flows_path=getattr(a, "flows", None),
        limit=getattr(a, "limit", 25),
        people_path=getattr(a, "people", None),
    )
    if getattr(a, "json", False):
        print(json.dumps(records, indent=1))
    else:
        tag = " (dry-run)" if getattr(a, "dry_run", False) else ""
        print("capture%s: %d message(s) considered" % (tag, len(records)))
        for r in records:
            extra = " -> %s" % r["flow"] if "flow" in r else (
                " (%s)" % r["error"] if "error" in r else "")
            print("  [%s] %s | %s%s" % (r["action"], r["id"],
                                        r.get("subject") or "", extra))
    return 0


if __name__ == "__main__":
    sys.exit(main())
