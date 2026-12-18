#!/usr/bin/env python3
"""Bot26 mail router for gmail-workflows (plan: gmail-flows-v4 S3).

Every message arriving in the bot26 companion mailbox is work:

  rule:/approve mail  -> handled by rules_email.poll (allowlisted senders
                         only); the router skips ids already seen there.
  everything else     -> matched against ENABLED flows (flows.json entries
                         without an ``enabled`` field count as enabled) and
                         run through the engine's fixed step pipeline via
                         trigger.scan - the exact match/run/dedupe path the
                         linked-Gmail trigger uses.

Forwarded mail: when the body carries forwarded headers
(---------- Forwarded message --------- / Begin forwarded message /
-----Original Message-----, followed by From:/Subject:/Date: lines), a second
match view is built from the ORIGINAL sender/subject/date, so a flow matching
the original mail fires on the forward too. Both views share the message id,
so the engine run key dedupes them to a single run.

Attachments: messages whose manifest (read_message.attachments) is non-empty
get their bytes fetched via the mail MCP get_attachment and handed to the
engine in the same {name, b64} shape attach.py consumes - unlock/save steps
work unchanged for bot26 items.

Dedupe/state (state/router_seen.json, same {"seen": {key: ts}} shape as the
other state files): a message id is seen-marked when its runs completed or it
matched no flow; a matched run that failed stays unseen so the next cycle
resumes it (the engine's per-step state makes that crash-safe). Mail that
arrives before its flow is armed is not back-matched later.

The linked-Gmail watch is NOT here: it stays snapshot-on-demand via
trigger.py on a connector snapshot (no new OAuth, no unattended polling).

Usage:
  router.py poll [--dry-run] [--flows flows.json] [--limit N] [--json]
"""
import argparse
import json
import os
import re
import sys

import companion
import engine
import paths
import people
import rules_email
import runlog
import trigger

DATA_DIR = paths.DATA_DIR
STATE_DIR = paths.STATE_DIR
SEEN_FILE = os.path.join(STATE_DIR, "router_seen.json")
WORKFLOW = "router"

_FWD_MARKERS = (
    "---------- forward",
    "-- forward",
    "begin forwarded",
    "-----original message",
    "original message",
    "forwarded message",
)

_HDR_RE = re.compile(r"^\s*(from|subject|date|to)\s*:\s*(.+)$", re.IGNORECASE)


def extract_forwarded(item):
    """Original From/Subject/Date from forwarded headers in the body, or None.

    Looks for a forwarded-message / original-message marker line and parses
    the RFC-ish header lines right after it (Gmail and Outlook styles).
    """
    lines = str(item.get("body") or "").splitlines()
    start = None
    for i, line in enumerate(lines):
        low = line.strip().lower()
        if any(low.startswith(m) for m in _FWD_MARKERS) or \
                re.match(r"^-+\s*forwarded", low):
            start = i
            break
    hdr = {}
    if start is not None:
        for line in lines[start + 1:start + 12]:
            m = _HDR_RE.match(line)
            if m:
                hdr[m.group(1).lower()] = m.group(2).strip()
            elif hdr and not line.strip():
                break
    elif re.match(r"^\s*(fwd?|tr)\s*:", str(item.get("subject") or ""), re.IGNORECASE):
        # Fallback for forwards without a standard banner (e.g. Apple Mail / inline headers)
        for line in lines[:25]:
            m = _HDR_RE.match(line)
            if m:
                hdr[m.group(1).lower()] = m.group(2).strip()
            elif hdr and not line.strip():
                break
        if "from" not in hdr:
            hdr = {}
    if not (hdr.get("from") or hdr.get("subject")):
        return None
    return hdr


def enabled_flows(flows_path):
    """Validated flows, only the enabled ones (missing field = enabled)."""
    return [f for f in engine.load_flows(flows_path) if f.get("enabled", True)]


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
    import tempfile
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump(state, f, indent=1)
    os.replace(tmp, path)


def poll(dry_run=False, flows_path=trigger.DEFAULT_FLOWS, limit=20,
         seen_path=None, engine_state_path=None, people_path=None,
         log_path=None):
    """One route pass over new bot26 mail. Returns the run records."""
    seen_state = load_seen(seen_path)
    seen = seen_state["seen"]
    rules_seen = rules_email.load_seen()["seen"]
    engine_state = engine.load_engine_state(engine_state_path
                                            if engine_state_path
                                            else engine.ENGINE_STATE)
    msgs, reads = [], {}
    for meta in companion.list_inbox(limit=limit):
        mid = str(meta.get("id") or "")
        if not mid or mid in seen or mid in rules_seen:
            continue
        item = companion.read_one(mid)
        item["id"] = mid
        views = [item]
        fwd = extract_forwarded(item)
        if fwd:
            views.append({**item,
                          "from": fwd.get("from") or item.get("from"),
                          "subject": fwd.get("subject") or item.get("subject"),
                          "date": fwd.get("date") or item.get("date")})
        if not dry_run and item.get("attachments"):
            got = companion.fetch_attachments(mid, item["attachments"])
            if got:
                reads[mid] = {"attachments": got}
        msgs.extend(views)

    if not msgs:
        return [], 0

    flows = enabled_flows(flows_path)
    pdoc = None
    people_path = people_path or people.DEFAULT_STATE
    if people_path != "none":
        pdoc = people.load_state(people_path)
    matched = []
    runs, already = trigger.scan({"messages": msgs}, reads, flows,
                                 seen_state, engine_state, pdoc=pdoc,
                                 run=not dry_run, engine_path=engine_state_path,
                                 matched_out=matched)
    if dry_run:
        return runs, already

    now = runlog.now()
    # Per-(flow, message) outcome. A message is only "done" when EVERY flow
    # that matched it finished; one unrelated flow succeeding must not hide a
    # different flow whose unlock failed (e.g. sbi-statement on a forward).
    items_by_id, views_by_id = {}, {}
    for m in msgs:
        mid = str(m.get("id") or "")
        items_by_id.setdefault(mid, m)
        views_by_id.setdefault(mid, []).append(m)
    runs_map = engine_state.get("runs") or {}
    waiting_ids = set()
    for mid in sorted(items_by_id):
        item = items_by_id[mid]
        matched_flows = []
        for raw in flows:
            hit = False
            for view in views_by_id[mid]:
                flow = raw
                participants = None
                if pdoc is not None:
                    participants = people.participants(view, pdoc)
                    flow = people.expand_participants(raw, pdoc, participants)
                if engine.matches(flow, view, participants=participants):
                    hit = True
                    break
            if hit:
                matched_flows.append(raw)
        if not matched_flows:
            seen[mid] = now
            continue
        unfinished = []
        for fl in matched_flows:
            rinfo = runs_map.get(engine.run_key(fl["id"], mid)) or {}
            if rinfo.get("status") != "done":
                unfinished.append(fl)
        if not unfinished:
            seen[mid] = now
            continue
        # unfinished matched flow(s): keep the message unseen so it resumes
        for fl in unfinished:
            unlock_step = next((st for st in fl.get("steps", [])
                                if st.get("type") == "unlock"), None)
            if not unlock_step:
                continue
            if not rules_email.allowlisted(item.get("from")):
                continue
            atts = (reads.get(mid) or {}).get("attachments") or item.get("attachments") or []
            try:
                import capture as _capture
                _capture.record_flow_password_needed(
                    item, fl, unlock_step["secret"], atts, dry_run=dry_run
                )
                waiting_ids.add(mid)
            except Exception as e:  # never break the cycle, but do not hide it
                print("router: could not park needs-password for %s/%s: %s"
                      % (fl["id"], mid, e))
            break
    save_seen(seen_state, seen_path)
    engine.save_engine_state(engine_state, engine_state_path
                             if engine_state_path else engine.ENGINE_STATE)
    if pdoc is not None and pdoc.get("people"):
        people.save_state(people_path, pdoc)
    if runs or already:
        runlog.log(
            WORKFLOW,
            [r["message_id"] for r in runs],
            ["flow=%s msg=%s %s" % (r["flow"], r["message_id"], r["status"])
             for r in runs]
            + sum((r.get("actions") or [] for r in runs), []),
            "runs=%d already_done=%d views=%d" % (len(runs), already,
                                                  len(msgs)),
            detail={"mode": "dry-run" if dry_run else "live",
                    "runs": trigger._trace_runs(runs)},
            path=log_path,
        )
    return runs, already


def main():
    ap = argparse.ArgumentParser(description="bot26 mail router")
    ap.add_argument("cmd", choices=["poll"], nargs="?", default="poll")
    ap.add_argument("--dry-run", action="store_true",
                    help="match only; write/send nothing")
    ap.add_argument("--flows", default=trigger.DEFAULT_FLOWS)
    ap.add_argument("--limit", type=int, default=20)
    ap.add_argument("--people", default=None,
                    help="name->email cache; 'none' disables resolution")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()

    runs, already = poll(dry_run=a.dry_run, flows_path=a.flows,
                         limit=a.limit,
                         people_path=a.people)
    if a.json:
        print(json.dumps({"runs": runs, "already_done": already}, indent=1))
    else:
        print("router%s: %d run(s), %d already done"
              % (" (dry-run)" if a.dry_run else "", len(runs), already))
        for r in runs:
            print("  [%s] %s | %s | %s" % (r["flow"], r["sender"],
                                           r["subject"], r["status"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
