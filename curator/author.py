#!/usr/bin/env python3
"""Flow authoring helper for gmail-workflows (plan: gmail-flows-v3 S4).

The chat authoring loop (Hermes does the authoring, the user approves):

  1. Mazin describes a flow in chat ("save SBI statement PDFs and tell me").
  2. Hermes writes the flow JSON (schema v3, see engine.py docstring) to a
     candidate file, e.g. candidates/sbi-statement.json.
  3. author.py preview  -> validates it and dry-runs the pure matcher against
     a real inbox snapshot; prints the would-match list. NO state is touched:
     no seen-ids, no engine runs, no side effects.
  4. The would-match list goes to Mazin for approval in chat.
  5. On approval Hermes runs author.py arm, which re-validates, refuses
     duplicate flow ids (unless --replace) and atomically merges the flow
     into flows.json.

Usage:
  author.py preview --flow cand.json [--snapshot snapshots/inbox.json]
        [--people state/people.json]
  author.py arm     --flow cand.json [--flows flows.json] [--replace]

preview also accepts {"flows": [...]} files and previews the first flow;
arm requires a single-flow file (or single-entry flows list).
"""
import argparse
import copy
import json
import os
import sys
import tempfile

import engine
import history
import paths
import people

BASE = os.path.dirname(os.path.abspath(__file__))
DATA_DIR = paths.DATA_DIR
DEFAULT_FLOWS = paths.FLOWS_FILE


def load_json(path):
    with open(path) as f:
        return json.load(f)


def load_candidate(path):
    """One flow object (or a single-entry flows doc), validated + normalized."""
    doc = load_json(path)
    if isinstance(doc, dict) and "flows" in doc:
        flows = doc["flows"]
        if len(flows) != 1:
            raise engine.FlowError("%s: expected exactly 1 flow, got %d"
                                   % (path, len(flows)))
        flow = flows[0]
    else:
        flow = doc
    engine.validate_flow(flow)
    return engine.normalize(copy.deepcopy(flow))


def preview_matches(flow, snapshot, pdoc=None):
    """Pure would-match scan: which snapshot msgs hit this flow, and why.

    Returns one record per matching message. Mirrors trigger.scan's match
    path (people expansion included) minus ALL state and side effects; any
    name learning happens on an in-memory copy only.
    """
    msgs = snapshot.get("messages") if isinstance(snapshot, dict) else snapshot
    if not isinstance(msgs, list):
        raise SystemExit("snapshot must contain a 'messages' list")
    pdoc = copy.deepcopy(pdoc) if pdoc is not None else None
    hits = []
    for msg in msgs:
        if pdoc is not None:
            people.learn_named_addrs(str(msg.get("from") or ""), pdoc)
            for field in ("to", "cc"):
                people.learn_named_addrs(str(msg.get(field) or ""), pdoc)
            people.learn_ics("%s\n%s" % (msg.get("body") or "",
                                         msg.get("preview") or ""), pdoc)
            participants = people.participants(msg, pdoc)
            flow = people.expand_participants(flow, pdoc, participants)
        else:
            participants = None
        if engine.matches(flow, msg, participants=participants):
            m = flow["match"]
            why = [k for k in engine.MATCH_KEYS if m.get(k)]
            hits.append({"id": msg.get("id"), "from": msg.get("from"),
                         "subject": msg.get("subject"), "date": msg.get("date"),
                         "matched_by": why})
    return hits


def arm(flow, flows_path=DEFAULT_FLOWS, replace=False, via="console"):
    """Atomically merge an approved flow into the live flows file.

    via records who approved: 'console' (app request) or 'reply'
    (approve-by-mail in rules_email) -- history only, never rendered.
    """
    doc = load_json(flows_path)
    existing = {fl.get("id"): i for i, fl in enumerate(doc.get("flows", []))}
    fid = flow["id"]
    if fid in existing and not replace:
        raise engine.FlowError("flow id %r already in %s (use --replace to overwrite)"
                               % (fid, flows_path))
    if fid in existing:
        doc["flows"][existing[fid]] = flow
        how = "replaced"
    else:
        doc.setdefault("flows", []).append(flow)
        how = "added"
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(flows_path)),
                               suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump(doc, f, indent=1)
    os.replace(tmp, flows_path)
    history.emit("approve", fid, actor="mazin",
                 meta={"how": how, "via": via})
    return fid, "replaced" if fid in existing else "added"


def main():
    ap = argparse.ArgumentParser(description="gmail-workflows flow authoring")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p_prev = sub.add_parser("preview", help="validate + would-match vs a snapshot")
    p_prev.add_argument("--flow", required=True, help="candidate flow JSON")
    p_prev.add_argument("--snapshot", default=os.path.join(
        DATA_DIR, "snapshots", "inbox-2026-12-18-0305.json"))
    p_prev.add_argument("--people", default=people.DEFAULT_STATE,
                        help="name->email cache; 'none' disables resolution")
    p_arm = sub.add_parser("arm", help="merge an approved flow into flows.json")
    p_arm.add_argument("--flow", required=True)
    p_arm.add_argument("--flows", default=DEFAULT_FLOWS)
    p_arm.add_argument("--replace", action="store_true")
    a = ap.parse_args()

    flow = load_candidate(a.flow)
    if a.cmd == "preview":
        snapshot = load_json(a.snapshot)
        msgs = snapshot.get("messages") if isinstance(snapshot, dict) else snapshot
        pdoc = None
        if a.people and a.people != "none":
            pdoc = people.load_state(a.people)
        hits = preview_matches(flow, snapshot, pdoc)
        print("flow: %s (%s)  watch=%s  steps: %s"
              % (flow["name"], flow["id"], flow["watch_mailbox"],
                 " -> ".join(s["type"] for s in flow["steps"])))
        print("would-match %d of %d snapshot msg(s):" % (len(hits), len(msgs)))
        for h in hits:
            print("  [%s] %s | %s | matched by: %s"
                  % (h["id"], h["from"], h["subject"], ",".join(h["matched_by"])))
        if not hits:
            print("  (nothing - tighten the match or check the snapshot)")
        return 0

    if a.cmd == "arm":
        fid, how = arm(flow, a.flows, a.replace)
        engine.load_flows(a.flows)  # re-validate the merged file end to end
        print("armed flow %s (%s) into %s; file re-validated ok" % (fid, how, a.flows))
        return 0


if __name__ == "__main__":
    sys.exit(main())
