#!/usr/bin/env python3
"""Feed ranking + seen ledger for gmail-workflows (flows-learning design).

FEED RULE (Mazin, 2026-12): the feed is a FIXED-SIZE important set -- the
top MAX_FEED (5, 6 absolute cap) most important things from mail+meetings,
period. A new candidate enters only by displacing a lower-ranked member or
filling a free slot; ties never displace (no churn); retained items keep
their exact position (identity stability). The hourly run may recompute the
set, but what the user sees only changes when something genuinely more
important arrives. No stale-resurface, no aging nudges: not top-5 == not
shown.

SEEN LEDGER (analytics/learning only, NEVER feed gating): the engine records
that a card was laid eyes on:

  state/seen_events.json
    {"seen": {"<card_id>": {"first_seen": ts, "last_seen": ts,
                            "view_count": n}}}

The app fetch regenerates the view from history+seen at that moment; the
hourly cron only re-ranks -- it never pushes or mutates what is shown.

importance() is a stub (S3/S5 land the real scorer); rank() already enforces
the invariants: size cap, displacement only by strictly-higher importance,
and byte-stable output when nothing better arrives.
"""
import json
import os
from datetime import datetime, timezone

import paths

MAX_FEED = 5
HARD_MAX = 6          # absolute ceiling, whatever asks for more
STUB_IMPORTANCE = 0.5


def seen_path():
    return paths.under("state", "seen_events.json")


def load_seen(path=None):
    """The seen ledger; missing/corrupt file == empty ledger."""
    path = path or seen_path()
    try:
        with open(path) as f:
            doc = json.load(f)
        if isinstance(doc, dict) and isinstance(doc.get("seen"), dict):
            return doc
    except (FileNotFoundError, ValueError):
        pass
    return {"seen": {}}


def save_seen(doc, path=None):
    path = path or seen_path()
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(doc, f, sort_keys=True)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def see(card_id, path=None, ts=None):
    """Record one viewing of card_id: first/last seen + view_count."""
    doc = load_seen(path)
    now = ts or datetime.now(timezone.utc).isoformat(timespec="seconds")
    entry = doc["seen"].setdefault(
        str(card_id), {"first_seen": now, "last_seen": now, "view_count": 0})
    entry["view_count"] = int(entry.get("view_count") or 0) + 1
    entry["last_seen"] = now
    save_seen(doc, path)
    return entry


def importance(card, history_events=None):
    """STUB score in [0,1] -- real recency/history-weighted scoring is S3/S5.
    Explicit card importance wins; everything else is the flat default so
    tests and early feeds are deterministic."""
    try:
        v = float(card.get("importance", STUB_IMPORTANCE))
    except (TypeError, ValueError):
        v = STUB_IMPORTANCE
    return max(0.0, min(1.0, v))


def rank(candidates, seen=None, history_events=None, current=None,
         max_items=MAX_FEED):
    """The feed: top max_items of current members + candidates.

    Invariants:
      - len(feed) <= min(max_items, HARD_MAX)
      - a candidate enters only with strictly greater importance than a
        displaced member (or into a free slot); equal importance loses
      - a member that survives keeps its previous position, byte for byte
      - deterministic: same inputs -> same feed (no churn on re-rank)

    seen/history are accepted for the S3+ scorer; the gate today is
    importance-only. Members are dicts with at least an "id".
    """
    max_items = max(1, min(int(max_items), HARD_MAX))
    current = list(current or [])

    def _id(c):
        return str(c.get("id"))

    pool = []
    seen_ids = set()
    for pos, c in enumerate(current):
        pool.append((c, -importance(c), pos))  # members keep their slot
        seen_ids.add(_id(c))
    n_current = len(current)
    fresh = [c for c in (candidates or []) if _id(c) not in seen_ids]
    # stable deterministic order for newcomers: importance desc, then id
    fresh.sort(key=lambda c: (-importance(c), _id(c)))
    for j, c in enumerate(fresh):
        pool.append((c, -importance(c), n_current + j))

    pool.sort(key=lambda t: (t[1], t[2]))
    return [c for (c, _, _) in pool[:max_items]]


def load_feed(path=None):
    """The last computed feed (state/feed.json) -- what the app saw."""
    path = path or paths.under("state", "feed.json")
    try:
        with open(path) as f:
            doc = json.load(f)
        if isinstance(doc, dict) and isinstance(doc.get("feed"), list):
            return doc
    except (FileNotFoundError, ValueError):
        pass
    return {"feed": []}


def save_feed(cards, path=None):
    path = path or paths.under("state", "feed.json")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump({"feed": cards}, f, sort_keys=True)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def refresh(candidates, seen=None, history_events=None, path=None):
    """Recompute the top-N from candidates + the stored feed and persist it.
    Called on app view (regenerate at that moment) and after the hourly
    re-rank; identical inputs leave the stored feed untouched."""
    prev = load_feed(path).get("feed") or []
    feed = rank(candidates, seen=seen, history_events=history_events,
                current=prev)
    if feed != prev:
        save_feed(feed, path)
    return feed
