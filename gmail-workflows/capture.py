#!/usr/bin/env python3
"""Intuitive capture loop for gmail-workflows (plan: gmail-flows-v4 S9).

First half of the S9 capture acceptance: a forward to bot26 that matches NO
flow is processed one-off ("does what it can"), and that one run teaches
the rule:

  1. Manual run (allowlisted senders only): attachments are saved under
     results/capture/<msg id>/; encrypted PDFs are unlocked with a secret
     named from the ORIGINAL sender + subject (forwarded headers honored,
     same extraction as the router).
       - secret missing -> REPLY to the sender asking for the password
         (once per message; stage 'ask' in the seen file).
       - secret present / nothing encrypted -> the run just completes.
  2. After EVERY completed manual run the bot offers the flow exactly once:
     'make this a rule?' when a password round-trip happened, or the lighter
     'want this every time?' on plain success. The draft rule (sender /
     subject-contains / attachment shape) is parked in rules_email's pending
     store, so approve-by-reply, the sender check and the 'armed'
     confirmation are literally rules_email's (author.arm) - there is no
     second approval convention.
  3. The password answer is any allowlisted, non-self reply whose body
     carries a 'password ...' line and whose subject matches the asked mail
     (Re:/Fwd:/[...] prefixes stripped). The secret is stored, the run is
     completed by unlock, and the offer follows on the original thread. A
     wrong password keeps the pending entry, so a corrected reply retries.

Dedupe / loop safety: every stage is remembered per message in
state/capture_seen.json under '<stage>:<msg id>' keys (routed/self/sender/
rule-mail/approval/pw-unmatched/skip/run/ask/pw/offer:<mid>), so no ask,
offer or password reply is ever consumed twice. The bot's own mail is
ignored entirely; messages that DO match an enabled flow (incl. the
forwarded view and the same people expansion the router uses) are left to
the router - capture never double-processes them. Non-allowlisted senders
get no reply and no state beyond a seen entry (untrusted input, house rule).

Secrets are stored via attach.secret_set (state/secrets.json, values
write-only); only secret NAMES ever appear in replies, logs or state.

Usage:
  capture.py poll [--dry-run] [--flows ...] [--limit N] [--json]
"""
import argparse
import json
import os
import re
import sys
import tempfile
from datetime import datetime, timezone

import attach
import author
import companion
import engine
import paths
import people
import router
import rules_email
import runlog

BASE = os.path.dirname(os.path.abspath(__file__))
STATE_DIR = paths.STATE_DIR
SEEN_FILE = os.path.join(STATE_DIR, "capture_seen.json")
PENDING_FILE = os.path.join(STATE_DIR, "capture_pending.json")
WORKFLOW = "capture"

SUBJECT_STOP = {"from", "with", "this", "that", "your", "have", "will",
                "email", "gmail", "https", "mail", "www"}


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
    return {"pending": doc.setdefault("pending", {})}


def save_pending(state, path=None):
    path = path or PENDING_FILE
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump(state, f, indent=1, sort_keys=True)
    os.replace(tmp, path)


# ------------------------------------------------------------------ naming

def secret_name(from_field, subject):
    """Deterministic secret name from the original sender + subject."""
    addr = rules_email.sender_address(from_field) or "unknown"
    name = engine._slug("%s %s" % (addr, str(subject or "")))[:60]
    return name or "capture-secret"


def subject_tokens(subject):
    """Up to 3 lowercase keyword tokens for match.subject (4+ chars)."""
    seen, out = set(), []
    for tok in re.split(r"[^A-Za-z0-9]+", str(subject or "")):
        low = tok.lower()
        if len(low) < 4 or low in SUBJECT_STOP or low in seen:
            continue
        seen.add(low)
        out.append(low)
        if len(out) == 3:
            break
    return out


def norm_subject(subject):
    """Subject with Re:/Fwd:/[tag] prefixes stripped, for reply matching."""
    text = str(subject or "").strip().lower()
    while True:
        nxt = re.sub(r"^(re|fwd?|tr)\s*:\s*|\[[^\]]*\]\s*", "", text, count=1)
        nxt = nxt.strip()
        if nxt == text:
            return text
        text = nxt


def draft_flow(orig_from, orig_subject, att_names, encrypted, secret, mid):
    """Candidate flow from one captured mail; validated via the engine."""
    name = str(orig_subject or "").strip() or "Forwarded mail"
    addr = rules_email.sender_address(orig_from)
    flow = {
        "name": "Captured: %s" % name[:60],
        "watch_mailbox": "active",
        "reply_mailbox": "agent",
        "match": {"subject": subject_tokens(orig_subject),
                  "from": [addr or "unknown-sender"]},
    }
    # slug + mid: unique per captured message, so repeat forwards of the
    # same subject park distinct proposals instead of overwriting one
    fid = "%s-%s" % (engine._slug(flow["name"]),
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


# ------------------------------------------------------------------- texts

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


def ask_markdown(orig_subject, enc_names, secret):
    if len(enc_names) == 1:
        locked = "this PDF is locked"
    else:
        locked = "these PDFs are locked (%s)" % ", ".join(enc_names)
    return ('Got "%s" - %s and I do not have the password yet.\n\n'
            "Reply to this mail with a line like:\n"
            "    password thePassWord\n\n"
            '(I will remember it as the secret "%s" for next time.)'
            % (orig_subject, locked, secret))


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


# --------------------------------------------------------------- detection

def _is_rule(mail):
    return rules_email._is_rule(mail)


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


def encrypted_names(atts):
    """Attachment names whose bytes carry a /Encrypt dict (PDF password)."""
    out = []
    for att in atts or []:
        if not str(att.get("name") or "").lower().endswith(".pdf"):
            continue
        try:
            data = attach.attachment_bytes(att)
        except Exception:
            continue
        if b"/Encrypt" in data[:4096] or b"/Encrypt" in data[-4096:]:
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
    """Park the draft in rules_email's pending store + send the offer."""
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
    replies.append((str(orig_mid), "offer-%s" % kind))


def _manual_run(item, seen, seen_state, seen_path, pending, pending_path,
                rules_pending, rules_pending_path, dry_run, records, replies):
    mid = str(item["id"])
    orig_from, orig_subject = orig_view(item)
    atts = []
    if item.get("attachments") and not dry_run:
        atts = [a for a in companion.fetch_attachments(mid,
                                                       item["attachments"])
                if a.get("b64")]
    saved = [] if dry_run else _save_originals(mid, atts)
    enc_names = encrypted_names(atts) if atts else []
    secret = secret_name(orig_from, orig_subject) if enc_names else None
    have = set() if dry_run else set(attach.secret_names())

    rec = {"id": mid, "from": item.get("from"), "subject": item.get("subject")}
    if enc_names and secret not in have:
        # missing secret: ask once, remember the pending round-trip
        if not dry_run:
            rules_email.send_reply(mid, ask_markdown(orig_subject, enc_names,
                                                     secret))
            pending["pending"][mid] = {
                "secret": secret,
                "orig_from": orig_from,
                "orig_subject": orig_subject,
                "subject": item.get("subject"),  # thread subject (Re: target)
                "from": item.get("from"),
                "enc_names": enc_names,
                "asked_at": now(),
            }
            save_pending(pending, pending_path)
        replies.append((mid, "ask-password"))
        rec["action"] = "asked"
        rec["secret"] = secret
        stages = ("run", "ask")
    else:
        unlocked = []
        if enc_names and not dry_run:
            res = attach.unlock_payload(
                {"message_id": mid, "rule": "capture", "attachments": atts},
                secret_name_override=secret)
            bad = [r for r in res["results"] if r.get("status") == "error"]
            if bad:
                rec["action"] = "run-error"
                rec["error"] = "; ".join(r.get("detail") or "unlock failed"
                                         for r in bad)
                records.append(rec)
                return  # stay unseen: retried on the next pass
            unlocked = [r["file"] for r in res["results"] if r.get("file")]
        flow = draft_flow(orig_from, orig_subject,
                          [a.get("name") for a in atts] or
                          [a.get("name")
                           for a in item.get("attachments") or []],
                          bool(enc_names), secret, mid)
        _park_and_offer(flow, mid, item.get("from"), "again", saved,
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
        if not dry_run:
            attach.secret_set(secret, pw)
        atts = []
        try:
            manifest = companion.read_one(orig_mid).get("attachments")
        except Exception:
            manifest = None
        if manifest and not dry_run:
            atts = [a for a in companion.fetch_attachments(orig_mid, manifest)
                    if a.get("b64")]
        unlocked, bad = [], []
        if atts and not dry_run:
            res = attach.unlock_payload(
                {"message_id": str(orig_mid), "rule": "capture",
                 "attachments": atts}, secret_name_override=secret)
            bad = [r for r in res["results"] if r.get("status") == "error"]
            unlocked = [r["file"] for r in res["results"] if r.get("file")]
        if bad:
            if not dry_run:
                rules_email.send_reply(
                    mid, "Could not unlock with that password (%s) - "
                    "reply again with the correct one."
                    % "; ".join(r.get("detail") or "error" for r in bad))
                replies.append((mid, "pw-retry"))
            rec["action"] = "pw-retry"
            seen_key = "pw:%s" % mid  # consume; pending stays for the retry
        else:
            flow = draft_flow(entry.get("orig_from"),
                              entry.get("orig_subject"),
                              [a.get("name") for a in atts] or
                              entry.get("enc_names") or [],
                              True, secret, orig_mid)
            _park_and_offer(flow, orig_mid, entry.get("from"), "rule",
                            unlocked, rules_pending, rules_pending_path,
                            dry_run, replies)
            if not dry_run:
                pending["pending"].pop(orig_mid, None)
                save_pending(pending, pending_path)
            rec["action"] = "pw-applied"
            rec["flow"] = flow["id"]
            rec["orig"] = orig_mid
            seen_key = "offer:%s" % orig_mid
    records.append(rec)
    if not dry_run:
        seen[seen_key] = now()
        if rec["action"] == "pw-applied":
            seen["pw:%s" % mid] = seen[seen_key]  # reply consumed either way
        save_seen(seen_state, seen_path)


# ------------------------------------------------------------------- poll

def poll(dry_run=False, flows_path=None, limit=25, seen_path=None,
         pending_path=None, rules_pending_path=None, people_path=None,
         log_path=None):
    """One capture pass over the bot26 inbox. Returns the records.

    Password replies are consumed first (they complete earlier asks), then
    every remaining unseen message is a manual-run candidate or a skip.
    dry_run sends and writes nothing.
    """
    flows_path = flows_path or author.DEFAULT_FLOWS
    seen_state = load_seen(seen_path)
    seen = seen_state["seen"]
    pending = load_pending(pending_path)
    rules_pending = rules_email.load_pending(rules_pending_path)
    flows = router.enabled_flows(flows_path)
    pdoc = None
    if people_path is None:
        people_path = people.DEFAULT_STATE
    if people_path != "none":
        pdoc = people.load_state(people_path)

    items = {}
    for meta in companion.list_inbox(limit=limit):
        mid = str(meta.get("id") or "")
        if mid:
            items[mid] = companion.read_one(mid)

    records, replies, handled = [], [], set()

    # phase 1: password replies for earlier asks
    for mid, item in items.items():
        if "pw:%s" % mid in seen or "offer:%s" % mid in seen:
            continue
        sender = item.get("from")
        if rules_email.from_self(sender) or \
                not rules_email.allowlisted(sender):
            continue
        if extract_password(item.get("body")) is None:
            continue
        handled.add(mid)
        _password_reply(item, seen, seen_state, seen_path, pending,
                        pending_path, rules_pending, rules_pending_path,
                        dry_run, records, replies)

    # phase 2: manual-run candidacy for whatever is left
    for mid, item in items.items():
        if mid in handled or \
                "run:%s" % mid in seen or "pw-unmatched:%s" % mid in seen:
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
        description="intuitive capture loop (manual runs + rule offers)")
    ap.add_argument("cmd", choices=["poll"], nargs="?", default="poll")
    ap.add_argument("--dry-run", action="store_true",
                    help="report would-be actions; write/send nothing")
    ap.add_argument("--flows", default=None, help="flows.json override")
    ap.add_argument("--limit", type=int, default=25)
    ap.add_argument("--people", default=None,
                    help="name->email cache; 'none' disables resolution")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()

    records = poll(dry_run=a.dry_run, flows_path=a.flows, limit=a.limit,
                   people_path=a.people)
    if a.json:
        print(json.dumps(records, indent=1))
    else:
        tag = " (dry-run)" if a.dry_run else ""
        print("capture%s: %d message(s) considered" % (tag, len(records)))
        for r in records:
            extra = " -> %s" % r["flow"] if "flow" in r else \
                    (" (%s)" % r["error"] if "error" in r else "")
            print("  [%s] %s | %s%s" % (r["action"], r["id"],
                                        r.get("subject") or "", extra))
    return 0


if __name__ == "__main__":
    sys.exit(main())
