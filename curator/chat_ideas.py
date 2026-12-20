#!/usr/bin/env python3
"""Hermes-chat idea miner (plan: ideas-from-chats S2).

Mines the root Hermes session store (~/.hermes/state.db, READ-ONLY) for three
classes of open loops and emits feed-shaped candidate cards:

  ask        - un-actioned user request, session idle >= 48h      (imp 0.55)
  commitment - Hermes said "I'll/I will/let me/I can set up" and
               never closed it, idle >= 48h                        (imp 0.50)
  stalled    - thread ends on an assistant question, no user reply,
               idle >= 3 days                                      (imp 0.45)

Scope follows docs/chat-ideas-design.md exactly: user-facing chats only
(`source IN ('telegram','local','tui') OR (source='api_server' AND
chat_type='dm')`), messages role user/assistant with active=1, sessions
started in the last 21 days capped at the 200 most recent. Cards carry
clipped title (<=60, first line) + one-line body (<=140) only; lines that
look like credentials (x=y pairs or key/token/secret words) are skipped in
favor of the next line. The brain refine pass only ever CALLS the local
endpoint; it never manages any service.

Where the design is silent this module chooses the simplest deterministic
behavior (documented here):
  * At most ONE card per session per scan: the class whose anchor message is
    latest wins (a stalled question or a later commitment subsumes an
    earlier un-actioned ask).
  * "tool success" completion evidence is approximated by done-markers
    (done/shipped/pushed/created/completed/merged/deployed) in later
    assistant text, because tool rows are filtered out by the design's
    role/active predicate.
  * The candidates list in chat_candidates.json ACCUMULATES: each scan
    appends newly-seen anchors (never duplicating an id) and prunes entries
    older than the 21d window; the seen ledger marks every emitted anchor so
    re-runs are no-ops (idempotent).
  * importance is the bare class base here (clamped <= 0.8); affinity deltas
    are a feed-time (S3) concern.

Usage:
  chat_ideas.py scan   [--db PATH]   # heuristic pass -> <data>/state/chat_candidates.json
  chat_ideas.py refine              # best-effort local-GLM rewrite of top-K; never fails
"""
import argparse
import json
import os
import re
import sqlite3
import sys
import time
import urllib.request
from datetime import datetime, timezone

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import paths  # noqa: E402

DAY = 86400.0
WINDOW_DAYS = 21
MAX_SESSIONS = 200
IDLE_ASK = 2 * DAY          # 48h
IDLE_COMMIT = 2 * DAY       # 48h
IDLE_STALLED = 3 * DAY      # 3 days
TOP_K_REFINE = 8
IMPORTANCE_CEILING = 0.8
TITLE_MAX = 60
BODY_MAX = 140

BASE_IMPORTANCE = {"ask": 0.55, "commitment": 0.5, "stalled": 0.45}

REASON = {
    "ask": "Un-actioned ask from your chat",
    "commitment": "Hermes committed to this and never closed it",
    "stalled": "Waiting on your reply",
}

# Request-shape heuristic for `ask`: question mark / explicit politeness /
# imperative openers, plus the design's named markers as whole words.
_REQUEST_MARKERS = re.compile(
    r"\?|\bcan you\b|\bcould you\b|\bplease\b|\bset ?up\b|\badd\b|\bfix\b",
    re.I)
_START_VERBS = (
    "add", "check", "clean", "create", "deploy", "fix", "make", "merge",
    "move", "push", "remove", "rename", "run", "send", "set", "setup",
    "ship", "start", "stop", "update", "upgrade", "write",
)
_COMMITMENT = re.compile(r"\bI'll\b|\bI will\b|\blet me\b|\bI can set up\b", re.I)
_DONE_MARKERS = re.compile(
    r"\bdone\b|\bshipped\b|\bpushed\b|\bcreated\b|\bcompleted\b|\bmerged\b"
    r"|\bdeployed\b", re.I)
_CRED_LINE = re.compile(
    r"\w+\s*=\s*\S|\bkey\b|\btoken\b|\bsecret\b|\bpassword\b", re.I)


def candidates_path():
    return paths.under("state", "chat_candidates.json")


def feedback_path():
    return paths.under("console", "feed_feedback.json")


def default_db():
    env = os.environ.get("GMAIL_WF_CHAT_DB", "").strip()
    return env or os.path.join(os.path.expanduser("~"), ".hermes", "state.db")


def _iso(ts):
    return datetime.fromtimestamp(ts, timezone.utc).isoformat(timespec="seconds")


def _now_iso(now=None):
    return _iso(now if now is not None else time.time())


def _atomic_write(path, doc):
    """Mirror feed.py's _atomic_write: tmp file, fsync, atomic replace."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(doc, f, indent=1, sort_keys=True)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def _read_json(path, default):
    try:
        with open(path) as f:
            doc = json.load(f)
        if isinstance(doc, type(default)):
            return doc
    except (FileNotFoundError, ValueError, OSError):
        pass
    return default


def load_deleted(path=None):
    """Ids in the feed's deleted set (same file the console writes)."""
    doc = _read_json(path or feedback_path(), {})
    deleted = doc.get("deleted")
    if isinstance(deleted, list):
        return set(str(x) for x in deleted if x)
    return set()


def load_store(path=None):
    doc = _read_json(path or candidates_path(),
                     {"generated": None, "candidates": [], "seen": {}})
    doc.setdefault("candidates", [])
    doc.setdefault("seen", {})
    return doc


# ---- text shaping ----------------------------------------------------------

def _clean_line(text):
    line = (text or "").strip()
    line = re.sub(r"^[#>*\-+\s]+", "", line).strip()  # markdown bullets/heads
    line = re.sub(r"`", "", line)
    return " ".join(line.split())


def _pick_title(text):
    """First usable line; skip credential-ish lines per the privacy rule."""
    fallback = None
    for raw in (text or "").splitlines():
        line = _clean_line(raw)
        if not line:
            continue
        if fallback is None:
            fallback = line
        if not _CRED_LINE.search(line):
            return line
    return fallback or "Chat follow-up"


def _clip(text, limit):
    text = (text or "").strip()
    if len(text) <= limit:
        return text
    cut = text[:limit]
    sp = cut.rfind(" ")
    if sp > limit // 2:
        cut = cut[:sp]
    return cut.rstrip() + "\u2026"


def _day(ts):
    return datetime.fromtimestamp(ts, timezone.utc).strftime("%b %d")


# ---- detection -------------------------------------------------------------

def _is_request(text):
    t = (text or "").strip()
    if not t:
        return False
    if _REQUEST_MARKERS.search(t):
        return True
    first = _clean_line(t.split("\n", 1)[0]).split(" ")
    return bool(first) and first[0].lower().strip(",.:!'\"") in _START_VERBS


def classify_session(msgs, now):
    """Return (kind, anchor_msg) for the single best card, or (None, None).

    msgs: chronological [{id, role, content, ts}] user/assistant active rows.
    Deterministic tie-break: latest anchoring message wins across classes.
    """
    if not msgs:
        return None, None
    idle = now - msgs[-1]["ts"]
    best = (None, None, -1.0)  # kind, anchor, anchor_ts

    def consider(kind, anchor):
        nonlocal best
        if anchor is not None and anchor["ts"] > best[2]:
            best = (kind, anchor, anchor["ts"])

    # stalled: thread ends on an assistant question, no user reply after.
    last = msgs[-1]
    if last["role"] == "assistant" and "?" in (last["content"] or "") \
            and idle >= IDLE_STALLED:
        consider("stalled", last)

    # ask / commitment: latest qualifying anchor, no later done-marker.
    ask_anchor = None
    commit_anchor = None
    for i, m in enumerate(msgs):
        later = msgs[i + 1:]
        done_after = any(_DONE_MARKERS.search(m2["content"] or "") for m2 in later)
        if m["role"] == "user" and _is_request(m["content"]) \
                and not done_after and idle >= IDLE_ASK:
            ask_anchor = m  # keep the latest
        if m["role"] == "assistant" and _COMMITMENT.search(m["content"] or "") \
                and not done_after and idle >= IDLE_COMMIT:
            commit_anchor = m
    consider("ask", ask_anchor)
    consider("commitment", commit_anchor)
    return best[0], best[1]


def build_card(kind, session, msg):
    title = _clip(_pick_title(msg["content"]), TITLE_MAX)
    day = _day(msg["ts"])
    if kind == "ask":
        body = 'You asked Hermes to "%s" on %s - no completion since.' % (title, day)
    elif kind == "commitment":
        body = 'Hermes committed to "%s" on %s and never closed it.' % (title, day)
    else:
        body = 'Hermes asked "%s" on %s - still waiting on your reply.' % (title, day)
    base = min(BASE_IMPORTANCE[kind], IMPORTANCE_CEILING)
    return {
        "id": "chat:%s:%s" % (session["id"], msg["id"]),
        "kind": "chat",
        "class": kind,
        "session_id": session["id"],
        "message_id": msg["id"],
        "title": title,
        "body": _clip(body, BODY_MAX),
        "reason": REASON[kind],
        "topic": "chats",
        "importance": base,
        "discuss_prompt": (
            "Continue our chat from %s: '%s'. Pick up where we left off "
            "and finish it." % (day, title)),
        "timestamp": _iso(msg["ts"]),
    }


# ---- scan ------------------------------------------------------------------

def scan_sessions(db_path, now, only=None):
    """Yield (session_row, msgs) for in-window user-facing sessions.

    only: optional set of session ids (the delta since the last scan); None
    scans everything (first run / explicit full pass).
    """
    con = sqlite3.connect("file:%s?mode=ro" % db_path, uri=True)
    try:
        sql = ("SELECT id, source, chat_type, user_id, session_key, started_at,"
               " message_count FROM sessions"
               " WHERE (source IN ('telegram','local','tui')"
               " OR (source = 'api_server' AND chat_type = 'dm'))"
               " AND started_at >= ?")
        rows = con.execute(sql + " ORDER BY started_at DESC LIMIT ?",
                           (now - WINDOW_DAYS * DAY, MAX_SESSIONS)).fetchall()
        for row in rows:
            if only is not None and str(row[0]) not in only:
                continue
            msgs = [
                {"id": r[0], "role": r[1], "content": r[2] or "", "ts": r[3]}
                for r in con.execute(
                    "SELECT id, role, content, timestamp FROM messages"
                    " WHERE session_id = ? AND role IN ('user','assistant')"
                    " AND active = 1 ORDER BY timestamp, id", (row[0],))
            ]
            yield dict(zip(
                ("id", "source", "chat_type", "user_id", "session_key",
                 "started_at", "message_count"), row)), msgs
    finally:
        con.close()


def _session_latest(db_path):
    """session_id -> last message epoch, for delta scans."""
    con = sqlite3.connect("file:%s?mode=ro" % db_path, uri=True)
    try:
        return {str(r[0]): float(r[1] or 0) for r in con.execute(
            "SELECT session_id, MAX(timestamp) FROM messages"
            " WHERE role IN ('user','assistant') AND active = 1"
            " GROUP BY session_id")}
    finally:
        con.close()


def run_scan(db_path=None, now=None):
    now = time.time() if now is None else now
    db_path = db_path or default_db()
    store = load_store()
    seen = store["seen"]
    session_ts = store.setdefault("session_ts", {})
    deleted = load_deleted()
    horizon = now - WINDOW_DAYS * DAY

    # Delta: only sessions with messages newer than the last scan cursor get
    # re-classified; everything else is already reflected in the pool.
    latest = _session_latest(db_path)
    dirty = {sid for sid, ts in latest.items()
             if sid not in session_ts or ts > float(session_ts.get(sid) or 0)}

    # Prune candidates whose anchor left the window (seen keeps them suppressed).
    kept = [c for c in store["candidates"]
            if _parse_iso(c.get("timestamp", "")) is not None
            and _parse_iso(c["timestamp"]) >= horizon]
    have = set(c["id"] for c in kept)

    fresh = []
    for session, msgs in scan_sessions(db_path, now, only=dirty):
        kind, anchor = classify_session(msgs, now)
        session_ts[str(session["id"])] = latest.get(str(session["id"])) or 0
        if kind is None:
            continue
        card = build_card(kind, session, anchor)
        cid = card["id"]
        if cid in seen or cid in have or cid in deleted:
            continue
        have.add(cid)
        fresh.append(card)
        seen[cid] = _now_iso(now)

    # Newest first for a stable, readable pool.
    kept = sorted(kept + fresh,
                  key=lambda c: _parse_iso(c["timestamp"]) or 0, reverse=True)
    doc = {"generated": _now_iso(now), "candidates": kept, "seen": seen,
           "session_ts": session_ts}
    _atomic_write(candidates_path(), doc)
    return doc


def _parse_iso(s):
    try:
        return datetime.fromisoformat(s).timestamp()
    except (TypeError, ValueError):
        return None


# ---- refine ----------------------------------------------------------------

def _brain_env():
    url = os.environ.get("HERMES_CHAT_BRAIN_URL",
                         "http://127.0.0.1:8888/v1/chat/completions").strip()
    model = os.environ.get("HERMES_CHAT_BRAIN_MODEL", "glm").strip() or "glm"
    return url, model


def _rank_key(card):
    return (-float(card.get("importance") or 0),
            _parse_iso(card.get("timestamp")) or 0)


def refine_card(card, url, model, timeout=20):
    """One best-effort GLM rewrite; returns (title, body) or None."""
    prompt = (
        "Tighten this notification card. Reply with ONLY a JSON object "
        '{"title": "...", "body": "..."} where title is <= %d chars and body '
        "is one plain line <= %d chars. Keep the meaning; no markdown, no "
        "quotes around the whole answer.\nCard class: %s\nCurrent title: %s\n"
        "Current body: %s" % (TITLE_MAX, BODY_MAX, card.get("class"),
                              card.get("title"), card.get("body")))
    payload = json.dumps({
        "model": model,
        "messages": [
            {"role": "system", "content": "You rewrite short notification text. Output JSON only."},
            {"role": "user", "content": prompt},
        ],
        "max_tokens": 200,
        "chat_template_kwargs": {"thinking": False},
    }).encode()
    req = urllib.request.Request(
        url, data=payload, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        doc = json.loads(resp.read().decode("utf-8", "replace"))
    text = doc["choices"][0]["message"]["content"]
    start, end = text.find("{"), text.rfind("}")
    if start < 0 or end <= start:
        raise ValueError("no JSON object in brain reply")
    out = json.loads(text[start:end + 1])
    title, body = str(out.get("title") or "").strip(), str(out.get("body") or "").strip()
    if not title or not body:
        raise ValueError("empty title/body from brain")
    return _clip(title, TITLE_MAX), _clip(" ".join(body.split()), BODY_MAX)


def run_refine():
    store = load_store()
    cards = sorted(store["candidates"], key=_rank_key)[:TOP_K_REFINE]
    if not cards:
        return store
    url, model = _brain_env()
    changed = False
    for card in cards:
        try:
            title, body = refine_card(card, url, model)
        except Exception as exc:  # any failure keeps heuristic text
            print("chat_ideas: refine skipped (%s)" % exc, file=sys.stderr)
            continue
        if (title, body) != (card.get("title"), card.get("body")):
            card["title"], card["body"] = title, body
            card["refined"] = _now_iso()
            changed = True
    if changed:
        _atomic_write(candidates_path(), store)
    return store


# ---- CLI -------------------------------------------------------------------

def main(argv=None):
    parser = argparse.ArgumentParser(description="Hermes-chat idea miner")
    sub = parser.add_subparsers(dest="cmd", required=True)
    p_scan = sub.add_parser("scan", help="heuristic pass over the session db")
    p_scan.add_argument("--db", default=None,
                        help="state.db path (default $GMAIL_WF_CHAT_DB or ~/.hermes/state.db)")
    sub.add_parser("refine", help="best-effort local-brain rewrite of top-K cards")
    args = parser.parse_args(argv)

    if args.cmd == "scan":
        doc = run_scan(db_path=args.db)
        print("chat_ideas: %d candidate(s), %d seen" %
              (len(doc["candidates"]), len(doc["seen"])))
        return 0
    run_refine()
    return 0


if __name__ == "__main__":
    sys.exit(main())
