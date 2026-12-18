#!/usr/bin/env python3
"""History compaction for gmail-workflows (plan: flows-learning S2).

Folds history events older than KEEP_DAYS into per-entity per-type monthly
counts and truncates history.jsonl in place, atomically:

  state/history_counts.json
    {"2026-11": {"<entity>": {"like": 3, "approve": 1}}, ...}

- counts merge across runs (never lose a folded event)
- recent events (>= cutoff) stay in the jsonl untouched
- the rewrite is tmp-file + fsync + os.replace in the same dir: a crash
  leaves either the old or the new file, never a truncated mix

Runs at feed time (run_once); S3 wires the counts into the prompt later.

Usage:
  compact.py [--keep-days N] [--dry-run] [--json]
"""
import argparse
import json
import os
import tempfile
from datetime import datetime, timedelta, timezone

import history
import paths

KEEP_DAYS = 30
COUNTS_NAME = "history_counts.json"


def counts_path():
    return paths.under("state", COUNTS_NAME)


def _parse_ts(ts):
    return datetime.fromisoformat(ts)


def fold(events, cutoff, counts_doc=None):
    """Split events at cutoff (older/equal folded). Returns
    (recent_events, merged_counts_doc). month key = YYYY-MM of ts (UTC)."""
    counts_doc = dict(counts_doc or {})
    recent = []
    for e in events:
        try:
            dt = _parse_ts(e["ts"])
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=timezone.utc)
        except (KeyError, ValueError):
            recent.append(e)  # unparseable ts: keep, never lose an event
            continue
        if dt >= cutoff:
            recent.append(e)
            continue
        month = dt.strftime("%Y-%m")
        per_month = counts_doc.setdefault(month, {})
        per_entity = per_month.setdefault(str(e.get("entity", "")), {})
        t = str(e.get("type", "?"))
        per_entity[t] = per_entity.get(t, 0) + 1
    return recent, counts_doc


def _atomic_write_json(path, doc):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path),
                               suffix=".tmp")
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(doc, f, sort_keys=True)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def compact(path=None, counts_file=None, now_dt=None, keep_days=KEEP_DAYS,
            dry_run=False):
    """Fold events older than keep_days into the counts file and rewrite the
    jsonl without them. Returns {compacted, kept, months}."""
    path = path or history.log_path()
    counts_file = counts_file or counts_path()
    now_dt = now_dt or datetime.now(timezone.utc)
    cutoff = now_dt - timedelta(days=keep_days)
    if cutoff.tzinfo is None:
        cutoff = cutoff.replace(tzinfo=timezone.utc)

    events = history.events(path)
    old_counts = {}
    try:
        with open(counts_file) as f:
            old_counts = json.load(f)
    except (FileNotFoundError, ValueError):
        pass

    recent, merged = fold(events, cutoff, old_counts)
    compacted = len(events) - len(recent)
    if dry_run or compacted == 0:
        return {"compacted": 0, "kept": len(events),
                "months": len(merged)}

    _atomic_write_json(counts_file, merged)
    # rewrite the jsonl in place, same atomic recipe as the counts file
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), suffix=".tmp")
    try:
        with os.fdopen(fd, "w") as f:
            for e in recent:
                f.write(json.dumps(e, sort_keys=True) + "\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return {"compacted": compacted, "kept": len(recent),
            "months": len(merged)}


def main():
    ap = argparse.ArgumentParser(description="history compaction (S2)")
    ap.add_argument("--keep-days", type=int, default=KEEP_DAYS)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()
    res = compact(keep_days=a.keep_days, dry_run=a.dry_run)
    print(json.dumps(res) if a.json else
          "history compacted: %(compacted)s folded, %(kept)s kept "
          "(%(months)s months)" % res)


if __name__ == "__main__":
    main()
