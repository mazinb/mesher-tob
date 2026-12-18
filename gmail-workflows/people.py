#!/usr/bin/env python3
"""Meeting-person resolution for gmail-workflows (plan: gmail-workflows-v2 S4).

Resolves the participant email set of a message from every source the
connector gives us:

  1. RFC-ish headers        ``To`` / ``Cc`` / ``From`` -- ``Name <a@b>`` forms
  2. invite / event payload ``ATTENDEE;CN="..":mailto:`` and ``ORGANIZER``
                             lines in the body or an inline .ics text
  3. name cache             bare display names with no address are resolved
                             against a learned name->emails map

The cache (state/people.json) is *learned* automatically: every ``Name
<email>`` pair and every ICS ``CN=`` seen while scanning is remembered, so a
later rule that matches on a person's name resolves without any manual step.
``people.py add`` seeds it by hand; ``people.py show`` dumps it.

Participant tokens in a v2 rule may be emails OR human names; trigger.py
resolves names through the cache before rules.matches sees them.

Usage:
  people.py scan  --snapshot msgs.json [--state state/people.json] [--json]
  people.py add "Name" email [--state state/people.json]
  people.py show  [--state state/people.json] [--json]
"""
import argparse
import json
import os
import re
import sys
import tempfile
from datetime import datetime, timezone

import paths

STATE_DIR = paths.STATE_DIR
DEFAULT_STATE = os.path.join(STATE_DIR, "people.json")

EMAIL_RE = re.compile(r"[A-Za-z0-9_'+\-]+(?:\.[A-Za-z0-9_'+\-]+)*@"
                      r"(?:[A-Za-z0-9][A-Za-z0-9\-]*\.)+[A-Za-z]{2,}")
NAMED_ADDR_RE = re.compile(r"(?P<name>[^<>,]+?)\s*<(?P<email>[^<>,\s]+@[^<>,\s]+)>")


def load_state(path):
    try:
        with open(path) as f:
            doc = json.load(f)
    except FileNotFoundError:
        doc = {}
    if not isinstance(doc, dict):
        doc = {}
    doc.setdefault("people", {})
    return doc


def save_state(path, doc):
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    doc["updated"] = datetime.now(timezone.utc).isoformat(timespec="seconds")
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(path)),
                               suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump(doc, f, indent=1, sort_keys=True)
    os.replace(tmp, path)


def _norm(email):
    m = EMAIL_RE.search(str(email or ""))
    return m.group(0).lower() if m else None


def learn(doc, name, email):
    """Record name->email in the cache. Returns True if new knowledge."""
    email = _norm(email)
    if not email:
        return False
    name = re.sub(r"\s+", " ", str(name or "")).strip().lower()
    if not name:
        return False
    changed = False
    emails = doc["people"].setdefault(name, [])
    if email not in emails:
        emails.append(email)
        changed = True
    return changed


def learn_named_addrs(text, doc):
    """Learn every 'Name <email>' pair found in a header/ics blob."""
    changed = False
    for m in NAMED_ADDR_RE.finditer(text or ""):
        changed |= learn(doc, m.group("name"), m.group("email"))
    return changed


def learn_ics(text, doc):
    """Learn CN/email pairs from iCalendar ATTENDEE/ORGANIZER lines."""
    changed = False
    for line in (text or "").splitlines():
        if not re.search(r"^\s*(?:ATTENDEE|ORGANIZER)\b", line, re.I):
            continue
        email = EMAIL_RE.search(line)
        cn = re.search(r"CN\s*=\s*\"?([^\";:]*)\"?", line, re.I)
        if email and cn:
            changed |= learn(doc, cn.group(1), email.group(0))
    return changed


def header_addresses(msg):
    """All emails in the message's to/cc/from headers (no names)."""
    out = []
    for field in ("to", "cc", "from"):
        for e in EMAIL_RE.findall(str(msg.get(field) or "")):
            e = e.lower()
            if e not in out:
                out.append(e)
    return out


def ics_addresses(msg):
    """mailto: addresses from ATTENDEE/ORGANIZER lines in body/preview."""
    text = "%s\n%s" % (msg.get("body") or "", msg.get("preview") or "")
    out = []
    for m in re.finditer(r"mailto:([^\s>,;\)]+)", text, re.I):
        e = _norm(m.group(1))
        if e and e not in out:
            out.append(e)
    return out


def resolve(name, doc):
    """Emails for a person name: exact key, else unique substring hit."""
    key = re.sub(r"\s+", " ", str(name or "")).strip().lower()
    if not key:
        return []
    if key in doc["people"]:
        return list(doc["people"][key])
    hits = []
    for who, emails in sorted(doc["people"].items()):
        if key in who or who in key:
            for e in emails:
                if e not in hits:
                    hits.append(e)
    return hits


def bare_names(msg):
    """Display names in to/cc that carry no email address on that entry."""
    names = []
    for field in ("to", "cc"):
        for chunk in re.split(r"[,;]", str(msg.get(field) or "")):
            chunk = chunk.strip()
            if not chunk or "@" in chunk:
                continue
            if 2 <= len(chunk) <= 80:
                names.append(chunk)
    return names


def participants(msg, doc):
    """Resolved participant email set for a message (the S4 contract).

    Header addrs + ics addrs + cache-resolution of bare names. Cached name
    resolutions are marked learned-safe: they never invent an address, they
    only look one up.
    """
    out = header_addresses(msg) + ics_addresses(msg)
    out = [e for i, e in enumerate(out) if e not in out[:i]]
    for name in bare_names(msg):
        for e in resolve(name, doc):
            if e not in out:
                out.append(e)
    return out


def scan_snapshot(snapshot, doc):
    """Learn from every message; return (per-msg participants, changed)."""
    msgs = snapshot.get("messages") if isinstance(snapshot, dict) else snapshot
    if not isinstance(msgs, list):
        raise SystemExit("snapshot must contain a 'messages' list")
    per_msg, changed = {}, False
    for msg in msgs:
        mid = str(msg.get("id") or "")
        # learn per-header-field: names must not bleed across fields
        changed |= learn_named_addrs(str(msg.get("from") or ""), doc)
        for field in ("to", "cc"):
            changed |= learn_named_addrs(str(msg.get(field) or ""), doc)
        changed |= learn_ics("%s\n%s" % (msg.get("body") or "",
                                         msg.get("preview") or ""), doc)
        per_msg[mid] = participants(msg, doc)
    return per_msg, changed


def expand_participants(rule, doc, participants=None):
    """Rule copy whose participant tokens are match-ready for this message.

    AND semantics in rules.matches means every token must appear inside the
    participant strings -- a bare person name ('zoro') never does. Each token
    is kept when it directly substring-hits the message's participants;
    otherwise it is replaced by its cache-resolved emails (or kept as-is when
    unknown, so unmatched rules stay unmatched rather than silently widening).
    Pure: copies rule/match, never the caller's dicts.
    """
    tokens = (rule.get("match") or {}).get("participant") or []
    if not tokens or not (doc and doc.get("people")):
        return rule
    have = [str(p).lower() for p in (participants or [])]
    out = []
    for t in tokens:
        if participants and any(t.lower() in p for p in have):
            out.append(t)
            continue
        resolved = resolve(t, doc)
        if resolved:
            out.extend(e for e in resolved if e not in out)
        elif t not in out:
            out.append(t)
    changed = out != list(tokens)
    if not changed:
        return rule
    new_rule = dict(rule)
    match = dict(rule["match"])
    match["participant"] = out
    new_rule["match"] = match
    return new_rule


def main():
    ap = argparse.ArgumentParser(description="gmail-workflows person resolution")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p_scan = sub.add_parser("scan", help="learn from a snapshot, print participants")
    p_scan.add_argument("--snapshot", required=True)
    p_scan.add_argument("--state", default=DEFAULT_STATE)
    p_scan.add_argument("--json", action="store_true")
    p_add = sub.add_parser("add", help="seed the cache by hand")
    p_add.add_argument("name")
    p_add.add_argument("email")
    p_add.add_argument("--state", default=DEFAULT_STATE)
    p_show = sub.add_parser("show", help="dump the cache")
    p_show.add_argument("--state", default=DEFAULT_STATE)
    p_show.add_argument("--json", action="store_true")
    a = ap.parse_args()

    if a.cmd == "scan":
        doc = load_state(a.state)
        per_msg, changed = scan_snapshot(load_json(a.snapshot), doc)
        if changed:
            save_state(a.state, doc)
        if a.json:
            print(json.dumps({"participants": per_msg,
                              "cache_entries": len(doc["people"])}, indent=1))
        else:
            for mid, addrs in per_msg.items():
                print("%s: %s" % (mid or "-", ", ".join(addrs) or "-"))
            print("cache: %d name(s)%s" % (len(doc["people"]),
                                           " (updated)" if changed else ""))
        return 0

    if a.cmd == "add":
        doc = load_state(a.state)
        if not learn(doc, a.name, a.email):
            print("no change (bad email or already cached)")
            return 1
        save_state(a.state, doc)
        print("cached '%s' -> %s" % (a.name.strip().lower(), _norm(a.email)))
        return 0

    doc = load_state(a.state)
    if a.json:
        print(json.dumps(doc["people"], indent=1, sort_keys=True))
    else:
        for who, emails in sorted(doc["people"].items()):
            print("%-32s %s" % (who, ", ".join(emails)))
        print("(%d name(s))" % len(doc["people"]))
    return 0


def load_json(path):
    with open(path) as f:
        return json.load(f)


if __name__ == "__main__":
    sys.exit(main())
