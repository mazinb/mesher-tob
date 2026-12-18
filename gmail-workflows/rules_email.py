#!/usr/bin/env python3
"""Rule-by-email flow authoring for gmail-workflows (plan: gmail-flows-v4 S2).

Closes the loop on flow authoring: a plain email to the bot26 mailbox can
define a flow, and a reply approves it. No chat, no Hermes in the loop.

  1. Mail with subject starting ``rule:`` carries the flow definition in the
     body (line-based grammar, '#' comments and blank lines ignored):

         name: SBI statement            # required exactly once -> flow id slug
         match subject: statement, sbi  # comma-separated substring tokens
         match from: sbi.co.in          # at least one match key needed
         watch: active                  # optional (default 'active')
         reply: agent                   # optional (default 'agent')
         require attachment             # steps, 'do: ' prefix optional
         unlock secret sb2026
         save to results/sbi
         notify: SBI stmt arrived
         bot ledger-bot

     The parsed flow is validated (engine.validate_flow) and normalized, then
     parked in state/rules_pending.json and a proposal reply goes back with
     the exact instruction line: Reply "approve <slug>" to arm this flow.

  2. An approval mail (subject or first body line starting 'approve', followed
     by the slug) arms the flow -- but only if the sender matches whoever
     proposed it. author.arm merges it into flows.json, engine.load_flows
     revalidates the whole file, a confirmation reply goes back, the pending
     entry is dropped.

State (same atomic tmp+rename pattern as companion.save_seen):
  state/rules_pending.json  {"pending": {slug: {flow, from, msg_id, proposed_at}}}
  state/rules_seen.json     {"seen":   {msg_id: iso}}  -- written only after a
  message's action fully succeeded, so failures retry on the next poll.

Usage:
  rules_email.py poll    [--dry-run] [--flows PATH] [--limit N] [--json]
  rules_email.py pending [--pending PATH] [--json]
"""
import argparse
import copy
import json
import os
import re
import sys
import tempfile
from datetime import datetime, timezone

import author
import companion
import engine
import paths
import runlog

BASE = os.path.dirname(os.path.abspath(__file__))
STATE_DIR = paths.STATE_DIR
PENDING_FILE = os.path.join(STATE_DIR, "rules_pending.json")
SEEN_FILE = os.path.join(STATE_DIR, "rules_seen.json")

# Senders who may create (rule:) or approve flows by email. Entries are
# address prefixes matched case-insensitively against the bare address
# parsed out of 'Name <addr>'; 'local@' pins the local part on any domain.
# Mazin's own addresses; extend only when Mazin names a new one.
ALLOWLIST = ("mazin.biviji1@",)
# The bot's own address (any domain): its proposals/replies must never be
# re-ingested as new rules or approvals (loop guard).
SELF_SENDERS = ("mazinbot26@",)

GRAMMAR_HELP = (
    "grammar: name: <name> | match subject: t, t | match from: t, t | "
    "watch: <mailbox> | reply: <mailbox|agent> | steps: "
    "require attachment / attachment [optional] / unlock [with|secret] <s> / "
    "save [to] <dir> / notify <text> / bot|tell|ask <agent>"
)


class RuleParseError(ValueError):
    """A rule mail could not be parsed into a valid flow."""


# --------------------------------------------------------------------- parse

def _strip_comment(line):
    """Drop '#' comments (whole-line, or ' #' trailing) and whitespace."""
    line = re.split(r"\s#", line, maxsplit=1)[0]
    return line.strip()


def _tokens(raw):
    return [t.strip() for t in raw.split(",") if t.strip()]


_STEP_RES = (
    # (regex on the stripped body of the step, builder)
    (r"require\s+attachment$", lambda m: {"type": "attachment", "require": True}),
    (r"attachment\s+optional$", lambda m: {"type": "attachment", "require": False}),
    (r"attachment$", lambda m: {"type": "attachment", "require": True}),
    (r"unlock(?:\s+with)?(?:\s+secret)?\s+(.+)$",
     lambda m: {"type": "unlock", "secret": m.group(1).strip()}),
    (r"save\s+to\s+(.+)$", lambda m: {"type": "save", "dir": m.group(1).strip()}),
    (r"save\s+(.+)$", lambda m: {"type": "save", "dir": m.group(1).strip()}),
    (r"notify\s*:\s*(.*)$", lambda m: {"type": "notify", "text": m.group(1).strip()}),
    (r"notify\s+(.+)$", lambda m: {"type": "notify", "text": m.group(1).strip()}),
    (r"(?:bot|tell|ask)\s+(.+)$", lambda m: {"type": "bot", "agent": m.group(1).strip()}),
)


def _parse_step(text, lineno):
    """One step line (already minus any 'do: ' prefix) -> step dict or None."""
    for pat, build in _STEP_RES:
        m = re.match(pat, text, re.IGNORECASE)
        if m:
            return build(m)
    # unknown 'key: value'-style lines are ignored, anything else is an error
    if not re.match(r"^[\w][\w .-]*:", text):
        raise RuleParseError("line %d: cannot parse step %r (%s)"
                             % (lineno, text, GRAMMAR_HELP))
    return None


def parse_rule(item):
    """rule mail {id,from,subject,date,body} -> normalized flow dict.

    Raises RuleParseError (a ValueError) with the line number on any
    unparseable/missing bit; engine validation failures surface the same way.
    """
    name = None
    match = {}
    watch = "active"
    reply = "agent"
    steps = []
    body = str(item.get("body") or "")
    for lineno, raw in enumerate(body.splitlines(), start=1):
        line = _strip_comment(raw)
        if not line or line.startswith("#"):
            continue
        low = line.lower()

        if low.startswith("do:"):
            line = line[3:].strip()
            low = line.lower()
        elif low.startswith("do "):  # tolerate 'do require attachment'
            line = line[3:].strip()
            low = line.lower()

        m = re.match(r"^name\s*:\s*(.+)$", line, re.IGNORECASE)
        if m:
            if name is not None:
                raise RuleParseError("line %d: 'name:' given more than once" % lineno)
            name = m.group(1).strip()
            continue
        m = re.match(r"^match\s+subject\s*:\s*(.*)$", line, re.IGNORECASE)
        if m:
            match.setdefault("subject", []).extend(_tokens(m.group(1)))
            continue
        m = re.match(r"^match\s+from\s*:\s*(.*)$", line, re.IGNORECASE)
        if m:
            match.setdefault("from", []).extend(_tokens(m.group(1)))
            continue
        m = re.match(r"^watch\s*:\s*(\S+)$", line, re.IGNORECASE)
        if m:
            watch = m.group(1)
            continue
        m = re.match(r"^reply\s*:\s*(\S+)$", line, re.IGNORECASE)
        if m:
            reply = m.group(1)
            continue

        step = _parse_step(line, lineno)
        if step is not None:
            steps.append(step)

    where = []
    if name is None:
        where.append("missing 'name:' line")
    if not any(match.get(k) for k in ("subject", "from")):
        where.append("need at least one non-empty 'match subject:'/'match from:'")
    if not steps:
        where.append("no step lines found")
    if where:
        raise RuleParseError("rule: %s" % "; ".join(where))

    flow = {
        "id": engine._slug(name),
        "name": name,
        "watch_mailbox": watch,
        "reply_mailbox": reply,
        "match": {k: v for k, v in match.items() if v},
        "steps": steps,
    }
    try:
        engine.validate_flow(flow)
    except engine.FlowError as e:
        raise RuleParseError("rule invalid: %s" % e) from None
    return engine.normalize(copy.deepcopy(flow))


# -------------------------------------------------------------------- state

def load_pending(path=None):
    try:
        with open(path or PENDING_FILE) as f:
            doc = json.load(f)
    except FileNotFoundError:
        doc = {}
    pend = doc.setdefault("pending", {})
    return {"pending": pend}


def save_pending(state, path=None):
    """Atomic write: tmp file in the same dir, then rename over."""
    path = path or PENDING_FILE
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(path)),
                               suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump(state, f, indent=1, sort_keys=True)
    os.replace(tmp, path)


def load_seen(path=None):
    try:
        with open(path or SEEN_FILE) as f:
            doc = json.load(f)
    except FileNotFoundError:
        doc = {}
    return {"seen": doc.setdefault("seen", {})}


def save_seen(state, path=None):
    # default here, not inside save_pending: save_pending falls back to
    # PENDING_FILE, which would route seen-writes into the pending file
    # (clobbering pending entries and never persisting seen ids -> every
    # poll re-proposes the same rule mail).
    save_pending(state, path if path is not None else SEEN_FILE)


def _now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


# ------------------------------------------------------------- sender guard

_ADDR_RE = re.compile(r"<([^<>\s]+@[A-Za-z0-9._\-]+)>")
_PLAIN_ADDR_RE = re.compile(r"^[A-Za-z0-9._'+\-]+@[A-Za-z0-9._\-]+$")


def sender_address(from_field):
    """Bare lower-cased address from 'Name <a@b>' / 'a@b' / a header chunk."""
    text = str(from_field or "").strip()
    m = _ADDR_RE.search(text)
    if m:
        return m.group(1).lower()
    m = _PLAIN_ADDR_RE.search(text)
    return m.group(0).lower() if m else text.lower()


def allowlisted(from_field):
    """True when the sender's bare address matches the allowlist."""
    addr = sender_address(from_field)
    return any(addr.startswith(prefix) for prefix in ALLOWLIST)


def from_self(from_field):
    """True for the bot's own outbound identity (loop guard)."""
    addr = sender_address(from_field)
    return any(addr.startswith(prefix) for prefix in SELF_SENDERS)


def clean_body(body):
    """Body with reply/forward noise stripped, for approval detection.

    Drops quoted lines (starting '>'), everything from 'On ... wrote:' /
    '-----Original Message-----' / forwarded-message markers on, and
    trailing signature-ish '-- ' blocks. The plain body lines remain.
    """
    out = []
    for line in str(body or "").splitlines():
        stripped = line.strip()
        low = stripped.lower()
        if stripped.startswith(">"):
            continue
        if re.match(r"^on .+wrote\s*:", stripped, re.IGNORECASE) or \
                low.startswith("on ") and low.endswith("wrote:"):
            break
        if low.startswith("-----original message-----") or \
                "original message" == low.strip("- "):
            break
        if re.match(r"^-+\s*(forwarded|forward|original)", low) or \
                low.startswith("begin forwarded") or \
                low.startswith("---------- forwarded"):
            break
        if stripped == "--":
            break
        if not stripped and out and not out[-1]:
            continue
        out.append(stripped)
    return "\n".join(out)


# ----------------------------------------------------------------- approval

_SLUG_RE = re.compile(r"[a-z0-9][a-z0-9-]*", re.IGNORECASE)


def extract_approval(msg):
    """Approval slug from a mail, or None.

    The subject - or, failing that, the first body line starting with
    'approve' - carries it; the first slug-like token after the word
    'approve' is the flow id. 'approve' alone (or a non-approval mail) -> None.
    Quoted lines and quoted reply/forward tails are stripped first, so an
    approval instruction inside a quote never counts (loop guard).
    """
    subject = str(msg.get("subject") or "")
    text = None
    if subject.strip().lower().startswith("approve"):
        text = subject
    else:
        for line in clean_body(msg.get("body")).splitlines():
            line = line.strip()
            if line and line.lower().startswith("approve"):
                text = line
                break
    if text is None:
        return None
    m = re.search(r"\bapprove\b", text, re.IGNORECASE)
    if not m:
        return None
    filler = {"the", "a", "flow", "rule", "this", "that", "new",
              "please", "pls"}
    for tok in _SLUG_RE.finditer(text, m.end()):
        if tok.group(0).lower() not in filler:
            return tok.group(0).lower()
    return None


# -------------------------------------------------------------------- reply

def send_reply(msg_id, markdown):
    """Reply to a mail via the mail MCP (same transport as companion)."""
    obj = companion._rpc("tools/call",
                         {"name": "reply_message",
                          "arguments": {"id": str(msg_id),
                                        "body_markdown": markdown}},
                         req_id=3)
    return companion._result(obj)


def _step_words(step):
    t = step["type"]
    if t == "attachment":
        return "require attachment" if step.get("require", True) \
            else "attachment optional"
    if t == "unlock":
        return "unlock with secret %s" % step["secret"]
    if t == "save":
        return "save to %s" % step.get("dir", "(default)")
    if t == "notify":
        return "notify: %s" % step.get("text", "(default text)")
    if t == "bot":
        return "ask agent %s" % step["agent"]
    return t


def proposal_markdown(flow, missing_secrets=()):
    m = flow["match"]
    parts = []
    if m.get("subject"):
        parts.append("subject tokens: %s" % ", ".join(m["subject"]))
    if m.get("from"):
        parts.append("from tokens: %s" % ", ".join(m["from"]))
    lines = [
        "New flow proposal:",
        "",
        "- name: %s" % flow["name"],
        "- id: %s" % flow["id"],
        "- watch mailbox: %s, replies from: %s" % (flow["watch_mailbox"],
                                                   flow["reply_mailbox"]),
        "- match: %s" % ("; ".join(parts) or "(none)"),
        "- steps:",
    ]
    for i, step in enumerate(flow["steps"], start=1):
        lines.append("  %d. %s" % (i, _step_words(step)))
    if missing_secrets:
        lines.append("")
        lines.append(
            "Note: unlock secret(s) not in the engine store: %s - the flow "
            "will fail at unlock until the secret is stored."
            % ", ".join(sorted(set(missing_secrets))))
    lines.append("")
    lines.append('Reply "approve %s" to arm this flow.' % flow["id"])
    return "\n".join(lines)


def missing_secrets(flow, store_path=None):
    """Unlock secret names the flow names but the engine store lacks."""
    import attach
    have = attach.secret_names(store_path)
    return [s["secret"] for s in flow["steps"]
            if s["type"] == "unlock" and s.get("secret") not in have]


def rejection_markdown(exc):
    return ("Could not parse that rule: %s\n\n%s" % (exc, GRAMMAR_HELP))


# --------------------------------------------------------------------- poll

def _is_rule(msg):
    return str(msg.get("subject") or "").strip().lower().startswith("rule:")


def _handle_rule(item, pending, dry_run, replies, secrets_path=None):
    """Parse + park + reply. Returns the action record (no seen marking)."""
    try:
        flow = parse_rule(item)
    except RuleParseError as e:
        if not dry_run:
            send_reply(item["id"], rejection_markdown(e))
        replies.append((item["id"], "rejected"))
        return {"id": item["id"], "from": item.get("from"),
                "subject": item.get("subject"), "action": "rejected",
                "error": str(e)}
    slug = flow["id"]
    missing = [] if dry_run else missing_secrets(flow, secrets_path)
    if not dry_run:
        pending["pending"][slug] = {
            "flow": flow,
            "from": item.get("from"),
            "msg_id": str(item["id"]),
            "proposed_at": _now(),
        }
    md = proposal_markdown(flow, missing)
    if not dry_run:
        send_reply(item["id"], md)
    replies.append((item["id"], "proposed"))
    rec = {"id": item["id"], "from": item.get("from"),
           "subject": item.get("subject"), "action": "proposed",
           "flow": slug}
    if missing:
        rec["missing_secrets"] = sorted(set(missing))
    return rec


def _handle_approval(item, slug, pending, dry_run, flows_path, replies):
    rec = {"id": item["id"], "from": item.get("from"),
           "subject": item.get("subject")}
    entry = pending["pending"].get(slug)
    sender = sender_address(item.get("from"))
    if entry is None or sender_address(entry.get("from")) != sender:
        rec["action"] = "ignored"
        rec["why"] = "unknown slug" if entry is None else "sender mismatch"
        return rec
    flow = entry["flow"]
    if not dry_run:
        try:
            fid, how = author.arm(flow, flows_path, via="reply")
            engine.load_flows(flows_path)  # re-validate the merged file
        except engine.FlowError as e:
            send_reply(item["id"],
                       "Could not arm flow %s: %s" % (slug, e))
            replies.append((item["id"], "arm-failed"))
            rec["action"] = "arm-failed"
            rec["error"] = str(e)
            return rec
        send_reply(item["id"], "armed flow %s (%s) into %s - it is live."
                   % (slug, how, flows_path))
        pending["pending"].pop(slug, None)
    else:
        fid = slug
    replies.append((item["id"], "armed"))
    rec["action"] = "armed"
    rec["flow"] = fid
    return rec


def poll(dry_run=False, flows_path=author.DEFAULT_FLOWS, limit=25,
         pending_path=None, seen_path=None, secrets_path=None, log_path=None):
    """One poll pass. Returns one record per considered message:

    action: proposed | rejected (rule mails, reply sent, seen marked)
            armed | arm-failed | ignored (approval mails)
            ignored-self | ignored-sender (loop/allowlist guards, no reply)
            skip (everything else; no seen entry, nothing sent)

    Only allowlisted senders (mazin's addresses) may propose or approve; the
    bot's own mail is ignored entirely (loop guard). Non-allowlisted rule and
    approve mails are logged and seen-marked but get no reply. Seen ids are
    recorded only after a message's action fully succeeded, so a failure
    mid-action (parse OK but reply bounced, arm blew up, ...) is retried on
    the next poll. dry_run writes nothing and sends nothing.
    """
    seen_state = load_seen(seen_path)
    seen = seen_state["seen"]
    pending = load_pending(pending_path)
    records, replies = [], []

    for meta in companion.list_inbox(limit=limit):
        mid = str(meta.get("id") or "")
        if not mid or mid in seen:
            continue
        item = companion.read_one(mid)
        item["id"] = mid
        sender = item.get("from")

        if from_self(sender):
            rec = {"id": mid, "from": sender, "subject": item.get("subject"),
                   "action": "ignored-self"}
        elif not allowlisted(sender):
            # untrusted sender: log + ignore, never reply (loop-safe)
            rec = {"id": mid, "from": sender, "subject": item.get("subject"),
                   "action": "ignored-sender"}
        elif _is_rule(item):
            rec = _handle_rule(item, pending, dry_run, replies,
                               secrets_path=secrets_path)
        else:
            slug = extract_approval(item)
            if slug is None:
                rec = {"id": mid, "from": sender,
                       "subject": item.get("subject"), "action": "skip"}
            else:
                rec = _handle_approval(item, slug, pending, dry_run,
                                       flows_path, replies)
        records.append(rec)

        if dry_run:
            continue
        if rec["action"] == "proposed":
            save_pending(pending, pending_path)
        elif rec["action"] == "armed":
            save_pending(pending, pending_path)
        if rec["action"] in ("proposed", "rejected", "armed",
                             "arm-failed", "ignored", "ignored-self",
                             "ignored-sender"):
            seen[mid] = _now()
            save_seen(seen_state, seen_path)

    if not dry_run and records:
        runlog.log(
            "rules-email",
            [r["id"] for r in records if r["action"] != "skip"],
            ["%s %s %s%s" % (r["action"], r["id"], r.get("subject") or "",
                             " (%s)" % r["why"] if "why" in r else "")
             for r in records if r["action"] != "skip"]
            or ["no rule/approve mail"],
            "msgs=%d acted=%d" % (len(records),
                                  sum(1 for r in records
                                      if r["action"] not in ("skip",))),
            path=log_path,
        )
    return records


# ---------------------------------------------------------------------- CLI

def main():
    ap = argparse.ArgumentParser(
        description="rule-by-email authoring for gmail-workflows")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p_poll = sub.add_parser("poll", help="process rule/approval mail")
    p_poll.add_argument("--dry-run", action="store_true",
                        help="report would-be actions; write/send nothing")
    p_poll.add_argument("--flows", default=author.DEFAULT_FLOWS)
    p_poll.add_argument("--limit", type=int, default=25)
    p_poll.add_argument("--json", action="store_true",
                        help="print action records as JSON")
    p_pend = sub.add_parser("pending", help="list pending rule proposals")
    p_pend.add_argument("--pending", default=PENDING_FILE)
    p_pend.add_argument("--json", action="store_true")
    a = ap.parse_args()

    if a.cmd == "pending":
        state = load_pending(a.pending)["pending"]
        if a.json:
            print(json.dumps(state, indent=1))
        else:
            print("%d pending rule proposal(s)" % len(state))
            for slug, e in sorted(state.items()):
                print("  %s | from %s | proposed %s"
                      % (slug, e.get("from"), e.get("proposed_at")))
        return 0

    records = poll(dry_run=a.dry_run, flows_path=a.flows, limit=a.limit)
    if a.json:
        print(json.dumps(records, indent=1))
    else:
        tag = " (dry-run)" if a.dry_run else ""
        print("rules-email%s: %d message(s) considered" % (tag, len(records)))
        for r in records:
            extra = " (%s)" % r["why"] if "why" in r else \
                    (" -> %s" % r["flow"] if "flow" in r else "")
            print("  [%s] %s | %s%s" % (r["action"], r["id"],
                                        r.get("subject") or "", extra))
    return 0


if __name__ == "__main__":
    sys.exit(main())
