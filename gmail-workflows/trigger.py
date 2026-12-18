#!/usr/bin/env python3
"""Email trigger for gmail-workflows (plan: gmail-flows-v3).

Consumes a snapshot of messages taken via the Hermes mail connector
(mcp__mail__list_messages / read_message output saved as JSON), matches it
against flows, and runs each match through the engine's fixed step pipeline.
Message-level dedupe via a seen-id state file; step-level resume/dedupe via
the engine run state (state/engine.json). No Gmail server-side filters:
trigger = scheduled connector search -> local match -> act.

Usage:
  trigger.py scan --snapshot msgs.json [--reads reads.json]
        [--flows flows.json] [--state state/seen_ids.json]
        [--engine-state state/engine.json] [--json]

snapshot format: {"messages": [{id, from, subject, date, preview, unread, ...}]}
reads format:    {msg_id: {"attachments": [{"name": .., "type": ..}, ...]}}
                 (optional enrichment with attachment manifests from read_message)
people format:   state/people.json name->[emails] cache (people.py); participant
                 matchers resolve through it during scan
"""
import argparse
import json
import os
import sys
from datetime import datetime, timezone

import engine
import paths
import people

BASE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_FLOWS = paths.FLOWS_FILE
STATE_DIR = paths.STATE_DIR
STATE_FILE = os.path.join(STATE_DIR, "seen_ids.json")
ENGINE_STATE = engine.ENGINE_STATE
PEOPLE_FILE = people.DEFAULT_STATE


def load_json(path):
    with open(path) as f:
        return json.load(f)


def load_state(path):
    try:
        return load_json(path)
    except FileNotFoundError:
        return {"seen": {}}


def save_state(path, state):
    import tempfile
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump(state, f, indent=1)
    os.replace(tmp, path)


def scan(snapshot, reads, flows, state, engine_state, pdoc=None, run=True,
         engine_path=None, matched_out=None):
    """Match the snapshot against flows; run matched flows through the engine.

    Returns (runs, already): one record per flow-run attempt (new or resumed),
    plus the count of already-fully-processed (flow,message) pairs skipped.
    engine_path overrides the engine run-state file (tests); None = default.
    matched_out, when given a list, collects every message id that matched at
    least one flow (whatever the run outcome) - for routers that must tell
    'no match' apart from 'matched but run failed'.
    """
    msgs = snapshot.get("messages") if isinstance(snapshot, dict) else snapshot
    if not isinstance(msgs, list):
        raise SystemExit("snapshot must contain a 'messages' list")
    seen = state.setdefault("seen", {})
    runs, already = [], 0
    for msg in msgs:
        mid = str(msg.get("id") or "")
        if not mid:
            continue
        atts = (reads or {}).get(mid, {}).get("attachments", [])
        # resolve participants (headers + invite payload + name cache) before
        # matching, so participant matchers see real addresses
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
            # name tokens resolve to emails via the (just-learned) cache
            flow = (people.expand_participants(raw, pdoc, participants)
                    if pdoc is not None else raw)
            if not engine.matches(flow, msg, atts, participants=participants):
                continue
            if matched_out is not None and mid not in matched_out:
                matched_out.append(mid)
            key = engine.run_key(flow["id"], mid)
            if key in seen:
                already += 1
                continue
            rec = {
                "flow": flow["name"],
                "flow_id": flow["id"],
                "message_id": mid,
                "sender": msg.get("from"),
                "subject": msg.get("subject"),
                "date": msg.get("date"),
                "attachments": [
                    {"name": a.get("name"), "type": a.get("type"), "size": a.get("size")}
                    for a in atts
                ],
                "matched_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
            }
            if run:
                kw = {"state_path": engine_path} if engine_path else {}
                actions, status, steps = engine.run_flow(flow, msg, atts,
                                                         engine_state, **kw)
                rec["actions"], rec["status"], rec["steps"] = actions, status, steps
                if status == "error":
                    # leave unseen so the next scan retries the run
                    continue
                seen[key] = rec["matched_at"]
            else:
                rec["status"] = "matched"
            runs.append(rec)
    return runs, already


def _trace_runs(runs):
    """Per-run trail for the runlog detail (console traces read this back)."""
    return [{"flow_id": r.get("flow_id"), "message_id": r.get("message_id"),
             "sender": r.get("sender"), "subject": r.get("subject"),
             "status": r.get("status"), "steps": r.get("steps") or []} for r in runs]


def main():
    ap = argparse.ArgumentParser(description="gmail-workflows email trigger")
    ap.add_argument("cmd", choices=["scan"], nargs="?", default="scan")
    ap.add_argument("--snapshot", required=True, help="JSON from mail connector list_messages")
    ap.add_argument("--reads", help="optional JSON {msg_id: read_message attachment manifest}")
    ap.add_argument("--flows", default=DEFAULT_FLOWS)
    ap.add_argument("--state", default=STATE_FILE)
    ap.add_argument("--engine-state", dest="engine_state", default=ENGINE_STATE)
    ap.add_argument("--dry-run", action="store_true",
                    help="match only; do not run steps or advance state")
    ap.add_argument("--people", dest="people", default=PEOPLE_FILE,
                    help="name->email cache (state/people.json); "
                         "'none' disables participant resolution")
    ap.add_argument("--json", action="store_true", help="print run records as JSON")
    a = ap.parse_args()

    state = load_state(a.state)
    engine_state = engine.load_engine_state(a.engine_state)
    pdoc = None
    if a.people and a.people != "none":
        pdoc = people.load_state(a.people)
    runs, already = scan(
        load_json(a.snapshot),
        load_json(a.reads) if a.reads else None,
        engine.load_flows(a.flows),
        state,
        engine_state,
        pdoc=pdoc,
        run=not a.dry_run,
    )
    if not a.dry_run and runs:
        save_state(a.state, state)
        engine.save_engine_state(engine_state, a.engine_state)
    if pdoc is not None and pdoc.get("people"):
        people.save_state(a.people, pdoc)
    import runlog
    runlog.log(
        "trigger",
        [r["message_id"] for r in runs],
        ["flow=%s msg=%s %s" % (r["flow"], r["message_id"], r["status"])
         for r in runs]
        + sum((r.get("actions") or [] for r in runs), [])
        + (["dedupe-skip already_done=%d" % already] if already else []),
        "runs=%d already_done=%d%s" % (len(runs), already,
                                       " (dry-run)" if a.dry_run else ""),
        detail={"mode": "dry-run" if a.dry_run else "live",
                "runs": _trace_runs(runs)},
    )
    if a.json:
        print(json.dumps({"runs": runs, "already_done": already}, indent=1))
    else:
        print(f"flow runs: {len(runs)}  already done: {already}"
              + ("  (dry-run)" if a.dry_run else ""))
        for r in runs:
            atts = ",".join(x["name"] or "?" for x in r["attachments"]) or "-"
            print(f"  [{r['flow']}] {r['sender']} | {r['subject']} | {r['status']} | atts: {atts}")
            for act in r.get("actions") or []:
                print(f"      - {act}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
