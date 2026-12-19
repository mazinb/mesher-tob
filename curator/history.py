#!/usr/bin/env python3
"""Hidden history log for gmail-workflows (plan: flows-learning S2).

Append-only JSONL of everything that happens to flows/messages/meetings:

  state/history.jsonl  one event per line
    {"ts": "...+00:00", "type": "approve", "entity": "<flow_id|msg_id|
     meeting_id>", "actor": "mazin"|"engine", "meta": {...}}

Event types: like | delete | dismiss | approve | edit | run | meeting_action |
bot_choice (chat handoff picked a bot for an action kind; entity = kind,
meta.bot = the chosen bot) | feed (the top-5 changed; meta names added/dropped) |
task_create (S8 agent ingest accepted a task; entity = task id, meta carries
kind + source bot, never the title text).
Actors: mazin (user actions: console requests, approve-by-reply, meeting
approvals) | engine (automated: flow run completions).

NEVER rendered to the user: this powers suggestion ranking (S3+) and the
redacted stats line in the runlog, nothing else. Appends are fsync'd so a
crash mid-cycle cannot lose an acknowledged event; a torn last line is
tolerated on read (same rule as runlog).

Compaction lives in compact.py (30d fold into monthly per-entity counts).

Usage:
  history.py stats                 print redacted counts only
  history.py stats-log             append the redacted counts to the runlog
"""
import json
import os
import sys
from collections import Counter
from datetime import datetime, timezone

import paths

EVENT_TYPES = ("like", "delete", "dismiss", "approve", "edit", "run",
               "meeting_action", "bot_choice", "feed", "task_create")
ACTORS = ("mazin", "engine")


def log_path():
    """History file under the live data dir, resolved at call time."""
    return paths.under("state", "history.jsonl")


def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def log(event_type, entity, actor="engine", meta=None, path=None, ts=None):
    """Append one event. Validates type/actor; fsync before returning so the
    event survives a crash. entity is the flow_id / msg_id / meeting_id.
    meta is a small JSONable dict (redact before calling: no bodies, no
    secrets -- names, ids, counts and statuses only)."""
    if event_type not in EVENT_TYPES:
        raise ValueError("bad history event type %r" % (event_type,))
    if actor not in ACTORS:
        raise ValueError("bad history actor %r" % (actor,))
    entity = str(entity)
    if not entity:
        raise ValueError("history event needs an entity id")
    rec = {"ts": ts or now(), "type": event_type, "entity": entity,
           "actor": actor}
    if meta:
        rec["meta"] = meta
    path = path or log_path()
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "a") as f:
        f.write(json.dumps(rec, sort_keys=True) + "\n")
        f.flush()
        os.fsync(f.fileno())
    return rec


def emit(event_type, entity, actor="engine", meta=None, path=None):
    """Best-effort log for call sites inside poll/run paths: a history
    failure must never break the workflow action it observes."""
    try:
        return log(event_type, entity, actor=actor, meta=meta, path=path)
    except Exception as e:  # pragma: no cover - defensive
        print("history: emit failed (%s)" % e, file=sys.stderr)
        return None


def events(path=None):
    """All events, oldest first. Torn/blank lines skipped."""
    path = path or log_path()
    out = []
    try:
        with open(path) as f:
            for line in f:
                line = line.strip()
                if line:
                    try:
                        out.append(json.loads(line))
                    except ValueError:
                        continue
    except FileNotFoundError:
        pass
    return out


def counts(path=None):
    """Redacted aggregate: {type: n} plus total. No entities, no meta."""
    c = Counter(e.get("type", "?") for e in events(path))
    return {"total": sum(c.values()), **dict(c)}


def stats_line(path=None):
    c = counts(path)
    parts = ["%s=%d" % (t, c[t]) for t in EVENT_TYPES if c.get(t)]
    return "history: total=%d %s" % (c["total"], " ".join(parts) or "-")


def stats_log(path=None):
    """The redacted runlog line: counts only, no entities, no content."""
    import runlog
    line = stats_line(path)
    runlog.log("history", [], ["history-stats"], line)
    return line


def main():
    import argparse
    ap = argparse.ArgumentParser(description="hidden history log (S2)")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("stats", help="print redacted counts")
    sub.add_parser("stats-log", help="append redacted counts to the runlog")
    a = ap.parse_args()
    print(stats_log() if a.cmd == "stats-log" else stats_line())


if __name__ == "__main__":
    main()
