#!/usr/bin/env python3
"""Meeting flow for gmail-workflows (plan: gmail-workflows S4).

Detects meeting invites / confirmations in a snapshot of messages taken via
the Hermes mail connector, drafts a calendar event proposal for each, and
holds it in a pending queue.  A draft only becomes a create_event payload
after an explicit approval; nothing is ever sent or created automatically.

Mail MCP mapping (mcp__mail__create_event): required title, start, attendees.
This script never calls the connector; the operator session runs
  meeting.py payload <id>
and passes the emitted arguments to mcp__mail__create_event, only for
status==approved drafts.

Usage:
  meeting.py detect --snapshot msgs.json [--reads reads.json]
        [--state state/meetings.json] [--json]
  meeting.py pending [--state state/meetings.json] [--json]
  meeting.py approve <id> [--note "..."] [--state state/meetings.json]
  meeting.py payload <id> [--state state/meetings.json]      # approved only
"""
import argparse
import json
import os
import re
import sys
import tempfile
from datetime import datetime

import paths
import history
import runlog

STATE_DIR = paths.STATE_DIR
DEFAULT_STATE = os.path.join(STATE_DIR, "meetings.json")

EMAIL_RE = re.compile(r"^[A-Za-z0-9_'+\-]+(?:\.[A-Za-z0-9_'+\-]+)*@"
                      r"(?:[A-Za-z0-9][A-Za-z0-9\-]*\.)+[A-Za-z]{2,}$")

# Signals that a message is about a meeting
SUBJECT_KEYWORDS = ["invitation", "invite", "meeting", "call", "sync", "catch up",
                    "confirmed", "confirmation", "rsvp", "calendar"]
INVITE_MARKER = "when"

ICS_NAME_RE = re.compile(r"\.ics$", re.I)


def load_json(path):
    with open(path) as f:
        return json.load(f)


def load_state(path):
    try:
        return load_json(path)
    except FileNotFoundError:
        return {"meetings": {}, "next_id": 1}


def save_state(path, state):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump(state, f, indent=1)
    os.replace(tmp, path)


def clean_title(subject):
    s = subject or ""
    for pat in (r"^invitation:\s*", r"^invite:\s*", r"^accepted:\s*",
                r"^(?:re|fwd):\s*", r"\s*\[calendar\]\s*$", r"\s*-\s*invitation$"):
        s = re.sub(pat, "", s, flags=re.I)
    return s.strip() or "(no subject)"


def extract_timeblob(text):
    """Best-effort: grab a 'When: ...' or '... at <time>' line for the operator to check."""
    for line in text.splitlines():
        if re.match(r"^\s*(when|date|time)\s*[:\-]", line, re.I) and len(line) < 200:
            return line.strip()
    return None


def extract_location(text):
    m = re.search(r"https?://\S*(?:zoom|meet|teams|webex|whereby|calendly)\S*", text, re.I)
    if m:
        return m.group(0).rstrip(").,;")
    m = re.search(r"^\s*(?:location|where)\s*[:\-]\s*(.+)$", text, flags=re.I | re.M)
    if m:
        return m.group(1).strip()[:500]
    return None


def detect_one(msg, atts):
    """Return (confidence, reasons) for why this message is meeting-ish."""
    subj = (msg.get("subject") or "")
    body = (msg.get("preview") or "") + " " + (msg.get("body") or "")
    low = (subj + " " + body).lower()
    reasons, score = [], 0
    ics = [a for a in (atts or []) if ICS_NAME_RE.search(a.get("name") or "")
           or (a.get("type") or "").lower() in ("text/calendar", "ical", "ics")]
    if ics:
        score += 3
        reasons.append("ics attachment: %s" % ics[0].get("name"))
    if re.search(r"\b(?:invitation|invite|meeting|call|sync|catch up|rsvp)\b", subj, re.I):
        score += 2
        reasons.append("subject keyword")
    elif any(k in low for k in ("meeting", "invite", "rsvp")):
        score += 1
        reasons.append("body keyword")
    if re.search(r"\b(?:confirmed|confirmation|accepted|declined|tentative)\b", low):
        score += 1
        reasons.append("rsvp status word")
    if re.search(r"\bwhen\s*[:\-]|\b\d{1,2}:\d{2}\s*(?:am|pm)\b|\b(?:today|tomorrow|monday|tuesday|wednesday|thursday|frriday|friday|saturday|sunday|next week)\b", low, re.I):
        score += 1
        reasons.append("time cue")
    return score, reasons


def _addrs(v):
    if isinstance(v, list):
        return " ".join(str(x) for x in v)
    return v or ""


def draft_from(msg, score, reasons):
    body = (msg.get("preview") or "") + "\n" + (msg.get("body") or "")
    attendees = []
    for addr in re.findall(r"[\w.+'-]+@[\w.-]+\.\w+", _addrs(msg.get("to")) + " " + _addrs(msg.get("cc"))):
        if EMAIL_RE.match(addr) and addr.lower() not in [a.lower() for a in attendees]:
            attendees.append(addr)
    return {
        "title": clean_title(msg.get("subject")),
        "start": None,          # parsed by operator at approval; timeblob kept below
        "end": None,
        "attendees": attendees,
        "location": extract_location(msg.get("body") or msg.get("preview") or ""),
        "timeblob": extract_timeblob(msg.get("body") or "") or extract_timeblob(msg.get("preview") or ""),
        "source_msg_id": msg.get("id"),
        "score": score,
        "reasons": reasons,
    }


def validate_payload(d):
    """Check a draft against mcp__mail__create_event's schema requirements."""
    errs = []
    if not (d.get("title") or "").strip():
        errs.append("title empty")
    if not d.get("start"):
        errs.append("start missing (parse the timeblob, then approve with --start)")
    if not d.get("attendees"):
        errs.append("attendees empty (create_event requires >=1, on allow_send_to)")
    for a in d.get("attendees", []):
        if not EMAIL_RE.match(a or ""):
            errs.append("bad attendee address: %s" % a)
    if d.get("start"):
        try:
            datetime.fromisoformat(d["start"].replace("Z", "+00:00"))
        except ValueError:
            errs.append("unparseable start")
    if d.get("start") and d.get("end"):
        try:
            if datetime.fromisoformat(d["end"].replace("Z", "+00:00")) <= \
               datetime.fromisoformat(d["start"].replace("Z", "+00:00")):
                errs.append("end not after start")
        except ValueError:
            errs.append("unparseable start/end")
    return errs


def cmd_detect(args):
    snap = load_json(args.snapshot)
    msgs = snap.get("messages") if isinstance(snap, dict) else snap
    if not isinstance(msgs, list):
        sys.exit("snapshot must contain a 'messages' list")
    reads = load_json(args.reads) if args.reads else {}
    state = load_state(args.state)
    meetings = state.setdefault("meetings", {})
    new = 0
    new_keys = []
    for msg in msgs:
        mid = str(msg.get("id") or "")
        if not mid or mid in meetings:
            continue
        atts = (reads or {}).get(mid, {}).get("attachments", [])
        score, reasons = detect_one(msg, atts)
        if score < 2:
            continue
        mid_key = mid
        meetings[mid_key] = draft_from(msg, score, reasons)
        meetings[mid_key]["status"] = "draft"
        new += 1
        new_keys.append(mid_key)
    save_state(args.state, state)
    runlog.log(
        "meeting",
        [meetings[k].get("source_msg_id") for k in new_keys],
        ["draft-created:%s score=%s" % (k, meetings[k].get("score")) for k in new_keys]
        or ["detect: no new drafts"],
        "drafts new=%d total=%d" % (new, len(meetings)),
    )
    out = {"new_drafts": new, "total_drafts": len(meetings),
           "ids": list(meetings.keys())}
    print(json.dumps(out, indent=1) if args.json else
          "drafts: %d new, %d total (%s)" % (new, len(meetings), ", ".join(out["ids"]) or "-"))


def cmd_pending(args):
    state = load_state(args.state)
    meetings = state.get("meetings", {})
    rows = [{"id": k, **{kk: v[kk] for kk in ("title", "status", "score", "timeblob", "attendees") if kk in v}}
            for k, v in meetings.items()]
    print(json.dumps(rows, indent=1) if args.json else
          "\n".join("%s [%s] score=%s %s | when: %s" %
                    (r["id"], r["status"], r["score"], r["title"], r.get("timeblob") or "?")
                    for r in rows) or "no drafts")


def _find(state, mid):
    m = state.get("meetings", {}).get(str(mid))
    if not m:
        sys.exit("no draft %s" % mid)
    return m


def cmd_approve(args):
    state = load_state(args.state)
    m = _find(state, args.id)
    if args.start:
        m["start"] = args.start
    if args.end:
        m["end"] = args.end
    errs = validate_payload(m)
    if errs:
        runlog.log("meeting", [m.get("source_msg_id")], ["approve-rejected:%s" % args.id],
                   "error: %s" % "; ".join(errs))
        sys.exit("cannot approve, fix first: %s" % "; ".join(errs))
    m["status"] = "approved"
    if args.note:
        m["approval_note"] = args.note
    save_state(args.state, state)
    runlog.log("meeting", [m.get("source_msg_id")], ["approved:%s" % args.id],
               "approved %s: %s" % (args.id, m["title"]))
    history.emit("meeting_action", args.id, actor="mazin",
                 meta={"action": "approve", "title": m.get("title")})
    print("approved %s: %s" % (args.id, m["title"]))


def cmd_payload(args):
    state = load_state(args.state)
    m = _find(state, args.id)
    if m.get("status") != "approved":
        sys.exit("draft %s is '%s', not approved -- approval gate: nothing is sent "
                 "until meeting.py approve marks it approved" % (args.id, m.get("status")))
    errs = validate_payload(m)
    if errs:
        runlog.log("meeting", [m.get("source_msg_id")], ["payload-invalid:%s" % args.id],
                   "error: %s" % "; ".join(errs))
        sys.exit("approved draft %s no longer valid: %s" % (args.id, "; ".join(errs)))
    payload = {k: m[k] for k in ("title", "start", "end", "attendees", "location")
               if m.get(k)}
    if m.get("timeblob"):
        payload["description_markdown"] = "Drafted from mail %s. Time as stated: %s" % (
            m.get("source_msg_id"), m["timeblob"])
    runlog.log("meeting", [m.get("source_msg_id")], ["payload-emitted:%s" % args.id],
               "create_event payload emitted for operator (status=approved)")
    print(json.dumps(payload, indent=1))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    parent = argparse.ArgumentParser(add_help=False)
    parent.add_argument("--state", default=DEFAULT_STATE)
    p.add_argument("--state", default=DEFAULT_STATE)
    sub = p.add_subparsers(dest="cmd", required=True)
    d = sub.add_parser("detect", parents=[parent])
    d.add_argument("--snapshot", required=True)
    d.add_argument("--reads")
    d.add_argument("--json", action="store_true")
    pd = sub.add_parser("pending", parents=[parent])
    pd.add_argument("--json", action="store_true")
    a = sub.add_parser("approve", parents=[parent])
    a.add_argument("id")
    a.add_argument("--note")
    a.add_argument("--start")
    a.add_argument("--end")
    pl = sub.add_parser("payload", parents=[parent])
    pl.add_argument("id")
    args = p.parse_args()
    {"detect": cmd_detect, "pending": cmd_pending,
     "approve": cmd_approve, "payload": cmd_payload}[args.cmd](args)


if __name__ == "__main__":
    main()
