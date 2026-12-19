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

Runs hourly (run_once): folds + flushes the learned-signal aggregates
(state/signals.json) every run, atomically, even on a nothing-to-fold pass.

S3 adds the learning half:

- recency decay -- every event weighs 0.5 ** (age_days / 30); folded months
  decay 0.5 ** (months_ago / 2) from the month key (granularity the fold
  can support, deterministic, no mutation on re-read)
- polarity -- likes/approves/edits push an entity up, dismissals/deletes
  down; the per-entity score is the decayed polarity sum (learned behavior:
  more of what was liked/approved, less of what was dismissed/deleted)
- hard cap -- at most MAX_ENTITIES entities are kept in the aggregates
  (lowest-score entities pruned, counts doc pruned the same way); the
  signal doc is rewritten atomically each run

state/signals.json
  {"generated": ts, "half_life_days": 30.0,
   "entities": {"<entity>": {"score": -1.25,
                             "types": {"like": {"n": 3, "w": 2.5}, ...}}}}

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
SIGNALS_NAME = "signals.json"

# --- learning (S3): recency decay + polarity + hard cap -------------------
HALF_LIFE_DAYS = 30.0        # event weight halves every 30 days
MONTH_HALF_LIVES = 2.0       # a folded month decays 0.5 ** (months_ago / 2)
MAX_ENTITIES = 400           # hard cap on tracked entities, however noisy

# learned behavior: + weights up, - weights down (S3 accept: likes/dismissals/
# deletes/approvals => more/less). Unknown types are neutral.
POLARITY = {"like": 1.0, "approve": 1.0, "edit": 0.5, "meeting_action": 0.5,
            "run": 0.1, "dismiss": -1.0, "delete": -1.0}


def polarity(event_type):
    """Decayed-aggregate weight of one event of this type."""
    return POLARITY.get(str(event_type), 0.0)


def decay_weight(ts, now_dt):
    """0.5 ** (age_days / HALF_LIFE_DAYS); unparseable ts weighs full."""
    try:
        dt = _parse_ts(ts)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
    except (TypeError, ValueError):
        return 1.0
    age_days = (now_dt - dt).total_seconds() / 86400.0
    return 0.5 ** (max(0.0, age_days) / HALF_LIFE_DAYS)


def signals(events, counts_doc, now_dt):
    """Recency-decayed, polarity-weighted per-entity/type aggregates.

    Pure: same (events, counts, now) -> byte-identical dict. Recent events
    decay by the day, folded months by half-month steps. The returned doc is
    capped at MAX_ENTITIES entities (best scores kept, ties by entity id).
    """
    entities = {}

    def _add(entity, etype, n, w):
        types = entities.setdefault(str(entity), {})
        cell = types.setdefault(str(etype), {"n": 0, "w": 0.0})
        cell["n"] += n
        cell["w"] += w

    for month in sorted(counts_doc or {}):
        try:
            y, m = int(month[:4]), int(month[5:7])
        except (TypeError, ValueError):
            continue
        months_ago = (now_dt.year - y) * 12 + (now_dt.month - m)
        wm = 0.5 ** (max(0, months_ago) / MONTH_HALF_LIVES)
        for entity, types in (counts_doc[month] or {}).items():
            for etype, n in (types or {}).items():
                _add(entity, etype, int(n), polarity(etype) * int(n) * wm)
    for e in events or []:
        w = decay_weight(e.get("ts"), now_dt)
        _add(e.get("entity", ""), e.get("type", "?"), 1, polarity(e.get("type")) * w)

    scored = {}
    for entity, types in entities.items():
        score = sum(cell["w"] for cell in types.values())
        scored[entity] = (score, types)
    if len(scored) > MAX_ENTITIES:
        keep = sorted(scored, key=lambda e: (-scored[e][0], e))[:MAX_ENTITIES]
        scored = {e: scored[e] for e in keep}
    out = {}
    for entity in sorted(scored):
        score, types = scored[entity]
        out[entity] = {
            "score": round(score, 6),
            "types": {t: {"n": c["n"], "w": round(c["w"], 6)}
                      for t, c in sorted(types.items())},
        }
    return {"generated": now_dt.isoformat(timespec="seconds"),
            "half_life_days": HALF_LIFE_DAYS, "entities": out}


def signals_path():
    return paths.under("state", SIGNALS_NAME)


def _cap_counts(counts_doc, max_entities=MAX_ENTITIES):
    """Prune the lowest-total entities from a folded counts doc (hard cap)."""
    totals = {}
    for per_entity in counts_doc.values():
        for entity, types in per_entity.items():
            totals[entity] = totals.get(entity, 0) + sum(int(v) for v in (types or {}).values())
    if len(totals) <= max_entities:
        return counts_doc
    keep = set(sorted(totals, key=lambda e: (totals[e], e))[-max_entities:])
    return {month: {e: t for e, t in per_entity.items() if e in keep}
            for month, per_entity in counts_doc.items()}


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
    merged = _cap_counts(merged)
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
    ap = argparse.ArgumentParser(description="history compaction (S2/S3)")
    ap.add_argument("--keep-days", type=int, default=KEEP_DAYS)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()
    res = compact(keep_days=a.keep_days, dry_run=a.dry_run)
    # the learned aggregates flush EVERY run, folded or not (S3)
    now_dt = datetime.now(timezone.utc)
    doc = signals(history.events(), _load_counts(), now_dt)
    if not a.dry_run:
        _atomic_write_json(signals_path(), doc)
    res["signals_entities"] = len(doc["entities"])
    print(json.dumps(res) if a.json else
          "history compacted: %(compacted)s folded, %(kept)s kept "
          "(%(months)s months, %(signals_entities)s signal entities)" % res)


def _load_counts():
    try:
        with open(counts_path()) as f:
            doc = json.load(f)
        return doc if isinstance(doc, dict) else {}
    except (FileNotFoundError, ValueError):
        return {}


if __name__ == "__main__":
    main()
