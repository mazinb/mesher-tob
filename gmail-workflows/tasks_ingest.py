#!/usr/bin/env python3
"""Agent-created task ingest for gmail-workflows (plan: flows-learning S8).

Agents and bots (muse, cron helpers, the hermes session -- anything that can
write a file) hand tasks to the engine through a request queue, the same
pattern the console uses for app requests:

  console/task-requests/<n>.json   one request per file:
      {"title": "file the expense report",       # required, non-empty
       "kind": "reminder",                       # optional, see TASK_KINDS
       "source": "muse",                         # required: source bot/agent
       "routine": "weekly",                      # optional free text
       "link": "https://..." }                   # optional reference URL
  console/task-requests/done/      processed requests land here (audit trail)

Validation: title and source are required; kind is matched against the app's
TypeRegistry enum (meeting/email/goal/reminder/doc/custom) and an unknown or
missing kind coerces to "doc" -- the ingest never rejects on kind.

Accepted tasks are recorded three ways:
  - one `task_create` history event (redacted: kind, source, flags -- no
    title text), so the runlog stats line counts ingested tasks;
  - state/tasks_pending.json: the full task, waiting to be injected as a
    feed candidate by the next suggest run exactly once (then it moves to
    state/tasks.json as status=fed);
  - a runlog line per processed request file.

The candidate card carries the source-chip metadata in meta (source,
source_bot, task_kind, chip) so the app can badge who asked for it.

Usage:
  tasks_ingest.py process [--dry-run] [--json]
  tasks_ingest.py pending [--json]
"""
import argparse
import json
import os
import re
import sys
from datetime import datetime, timezone

import history
import paths
import runlog

TASK_KINDS = ("meeting", "email", "goal", "reminder", "doc", "custom")
DEFAULT_KIND = "doc"
REQUESTS_DIR = paths.under("console", "task-requests")
DONE_SUBDIR = "done"
PENDING_NAME = "tasks_pending.json"
LEDGER_NAME = "tasks.json"
TASK_IMPORTANCE = 0.75      # explicit ask: above ambient mail, under record
TITLE_WORDS = 12
EVIDENCE_WORDS = 8


def requests_dir():
    return paths.under("console", "task-requests")


def pending_path():
    return paths.under("state", PENDING_NAME)


def ledger_path():
    return paths.under("state", LEDGER_NAME)


def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def normalize_kind(kind):
    """Task kind from the app TypeRegistry; unknown/missing -> doc."""
    k = str(kind or "").strip().lower()
    return k if k in TASK_KINDS else DEFAULT_KIND


def slugify(title):
    """Deterministic id stem from the title."""
    s = re.sub(r"[^a-z0-9]+", "-", str(title or "").lower()).strip("-")
    return s[:48] or "task"


def validate(req):
    """Request dict -> (task, None) or (None, error string)."""
    if not isinstance(req, dict):
        return None, "request must be a JSON object"
    title = str(req.get("title") or "").strip()
    if not title:
        return None, "title is required"
    source = str(req.get("source") or req.get("bot") or "").strip()
    if not source:
        return None, "source (originating bot/agent) is required"
    task = {
        "id": "task:%s" % slugify(title),
        "title": " ".join(title.split()),
        "kind": normalize_kind(req.get("kind")),
        "source": " ".join(source.split()),
        "ts": str(req.get("ts") or "") or now(),
    }
    for opt in ("routine", "link"):
        val = str(req.get(opt) or "").strip()
        if val:
            task[opt] = " ".join(val.split())
    return task, None


def _read_json(path):
    with open(path) as f:
        return json.load(f)


def _atomic_write(path, doc):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(doc, f, sort_keys=True, indent=1)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def _read_json_safe(path):
    try:
        return _read_json(path)
    except (OSError, ValueError):
        return {}


def ingest(task, path=None):
    """One validated task -> pending queue + task_create history event."""
    pending = _read_json_safe(path or pending_path())
    if not isinstance(pending, dict):
        pending = {}
    tasks = pending.setdefault("pending", {})
    dup = str(task["id"]) in tasks
    tasks[str(task["id"])] = task
    _atomic_write(path or pending_path(), pending)
    history.log("task_create", task["id"], actor="engine", meta={
        "kind": task["kind"], "source": task["source"],
        "via": "task-ingest", "duplicate": dup,
        "has_link": bool(task.get("link")),
        "routine": bool(task.get("routine"))})
    return task


def card(task):
    """The feed candidate for one ingested task (S8 source-chip shape)."""
    source = str(task.get("source") or "bot")
    evidence = "queued by %s via task ingest" % source
    if task.get("routine"):
        evidence = "routine (%s) queued by %s" % (task["routine"], source)
    meta = {"source": "task-ingest", "source_bot": source,
            "task_kind": str(task.get("kind") or DEFAULT_KIND),
            "chip": "via %s" % source,
            "ts": str(task.get("ts") or "")}
    if task.get("link"):
        meta["link"] = str(task["link"])
    return {
        "id": str(task["id"]),
        "kind": str(task.get("kind") or DEFAULT_KIND),
        "title": " ".join(str(task.get("title") or "").split()[:TITLE_WORDS]),
        "evidence": " ".join(evidence.split()[:EVIDENCE_WORDS]),
        "importance": TASK_IMPORTANCE,
        "bot": "hermes",
        "meta": meta,
    }


def pending_tasks(path=None):
    """Full pending task dicts, oldest insertion first, ids sorted."""
    doc = _read_json_safe(path or pending_path())
    tasks = doc.get("pending") if isinstance(doc, dict) else None
    if not isinstance(tasks, dict):
        return []
    return [tasks[k] for k in sorted(tasks,
                                     key=lambda k: (str(
                                         tasks[k].get("ts") or ""), k))]


def mark_fed(ids, path=None):
    """Move consumed task ids from pending to the fed ledger (status=fed)."""
    path = path or pending_path()
    doc = _read_json_safe(path)
    tasks = doc.get("pending") if isinstance(doc, dict) else None
    if not isinstance(tasks, dict):
        return []
    fed_ids = []
    for tid in ids:
        t = tasks.pop(str(tid), None)
        if t is None:
            continue
        t["status"] = "fed"
        fed_ids.append(str(tid))
        ledger = _read_json_safe(ledger_path())
        ledger.setdefault("tasks", {})[str(tid)] = t
        _atomic_write(ledger_path(), ledger)
    if fed_ids:
        _atomic_write(path, doc)
    return fed_ids


def process(dirpath=None, dry_run=False):
    """Every queued request file -> validate + ingest; done/ on completion.

    Mirrors console.apply: unparseable files stay queued for the next pass,
    rejected requests are archived with the failure recorded.
    """
    req_dir = dirpath or requests_dir()
    done_dir = os.path.join(req_dir, DONE_SUBDIR)
    out = []
    try:
        names = sorted(n for n in os.listdir(req_dir) if n.endswith(".json"))
    except FileNotFoundError:
        names = []
    for name in names:
        path = os.path.join(req_dir, name)
        try:
            req = _read_json(path)
        except ValueError as e:
            out.append({"request": name, "ok": False,
                        "detail": "unparseable: %s" % e})
            continue
        task, err = validate(req)
        ok = task is not None
        detail = err or "task %s queued (%s)" % (task["id"], task["kind"])
        if ok and not dry_run:
            ingest(task)
        if not dry_run:
            os.makedirs(done_dir, exist_ok=True)
            os.replace(path, os.path.join(done_dir, name))
            runlog.log("task-ingest", [],
                       ["task-create: %s" % detail],
                       "task request applied" if ok
                       else "task request rejected",
                       detail={"request": name})
        out.append({"request": name, "id": (task or {}).get("id"),
                    "ok": ok, "detail": detail, "dry_run": dry_run})
    return out


def main():
    ap = argparse.ArgumentParser(description="agent task ingest (S8)")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p_p = sub.add_parser("process", help="apply queued task requests")
    p_p.add_argument("--dry-run", action="store_true")
    p_p.add_argument("--json", action="store_true")
    p_l = sub.add_parser("pending", help="list queued (unfed) tasks")
    p_l.add_argument("--json", action="store_true")
    a = ap.parse_args()
    if a.cmd == "pending":
        tasks = pending_tasks()
        if a.json:
            print(json.dumps({"pending": tasks}, indent=1))
        else:
            for t in tasks:
                print("%s [%s] %s (via %s)" % (t["id"], t["kind"],
                                               t["title"], t["source"]))
            print("%d pending task(s)" % len(tasks))
        return 0
    recs = process(dry_run=a.dry_run)
    for r in recs:
        print(("ok  " if r["ok"] else "FAIL") + " %s: %s" %
              (r.get("id") or r["request"], r["detail"]))
    print("%d task request(s)%s" % (len(recs),
                                    " (dry-run)" if a.dry_run else ""))
    return 0 if all(r["ok"] for r in recs) else 1


if __name__ == "__main__":
    sys.exit(main())
