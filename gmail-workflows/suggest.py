#!/usr/bin/env python3
"""Learned-action suggester for the feed (plan: flows-learning S5).

Builds action candidates meeting-first, then mail, ranks them through the
existing top-5 displacement ranker (feed.rank -- size cap, strictly-higher
displacement, identity-stable survivors) and persists state/feed.json.
Any feed change is recorded as a `feed` history event (added/dropped ids);
the seen ledger stays analytics-only -- it never gates a candidate.

Candidate sources
  mail      the newest primary-mailbox connector snapshot
            (snapshots/primary-*.json, fetched by the operator/Hermes session
            via the hosted gmail connector -- the access proven in
            gmail-flows-v3). Action-worthy mail only; sender/thread history
            weights come from the S3 signal aggregates + raw history.
  meetings  state/meetings.json drafts: prep before a future meeting,
            follow-up/recap after a past one, notes flagged when present.
  vexa      a meeting starting <2h away with a meet link becomes a record-it
            candidate: the run POSTs a bot to the local vexa gateway as
            "Hermes" (best-effort -- a gateway failure never fails the run).
  tasks     agent-ingested tasks (S8): anything queued via
            console/task-requests/*.json enters once as a high-importance
            card carrying source-chip meta, then is marked fed.

Bot-choice learning: `bot_choice` history events (entity = action kind,
meta.bot = the bot a chat handoff used). Auto-selection per kind flips to
the learned bot only once the overrides prove a pattern (BOT_PATTERN_MIN
choices and a strict majority); until then the documented default rides the
card payload.

Card shape (app-visible): id, kind, title (<=12 words), evidence (<=8 words,
e.g. "3 approvals for this sender"), importance in [0,1], bot, meta. Near-
duplicate mail (same sender + thread + action kind) collapses into ONE card;
meta.similar counts the merged messages (S6).

Usage:
  suggest.py [--dry-run] [--json]
"""
import argparse
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone

import brain
import compact
import feed
import history
import meeting
import paths
import tasks_ingest

SNAPSHOT_GLOB = "primary-*.json"
PROMPT_BOOST = 0.10         # entities the compiled prompt names score higher
MUSE_PRIOR_BOOST = 0.10     # per unit of muse prior weight (S8, max +0.10)
TITLE_WORDS = 12
EVIDENCE_WORDS = 8
VEXA_WINDOW_H = 2           # record-it window: meeting starts within 2h
VEXA_GATEWAY = "http://127.0.0.1:18056"
VEXA_DIR = os.path.expanduser("~/projects/vexa")
BOT_NAME = "Hermes"
BOT_PATTERN_MIN = 3         # overrides needed before auto-selection flips
DEFAULT_BOTS = {"notify": "hermes", "mail": "hermes", "record": "hermes",
                "reply": "hermes"}
DEFAULT_BOT = "hermes"

ACTION_STEMS = ("statement", "invoice", "bill", "payment", "sign-in", "password",
                "otp", "failed", "approved", "invite", "meeting", "notice",
                "reminder", "deadline", "due", "ticket", "booking", "receipt")
MEET_LINK_RE = re.compile(r"https?://(?:meet\.google\.com|[\w.-]*zoom\.us|"
                          r"teams\.microsoft\.com|meet\.jit\.si)\S*", re.I)


def _now():
    return datetime.now(timezone.utc)


def _words(text, limit):
    return " ".join(str(text or "").split()[:limit])


def _email(sender):
    m = re.search(r"[\w.+'-]+@[\w.-]+\.\w+", str(sender or ""))
    return m.group(0).lower() if m else str(sender or "").lower()


def _clamp(v):
    return max(0.0, min(1.0, v))


# ------------------------------------------------------------------ mail

def newest_primary_snapshot(dirpath=None):
    """Newest primary-mailbox snapshot path, or None."""
    d = dirpath or paths.under("snapshots")
    try:
        names = sorted(n for n in os.listdir(d)
                       if n.startswith("primary-") and n.endswith(".json"))
    except OSError:
        return None
    return os.path.join(d, names[-1]) if names else None


def load_primary_snapshot(path=None):
    """Messages from the newest primary snapshot; [] when none/corrupt."""
    path = path or newest_primary_snapshot()
    if not path:
        return []
    try:
        with open(path) as f:
            doc = json.load(f)
    except (OSError, ValueError):
        return []
    if isinstance(doc, dict):
        return doc.get("messages") or []
    return doc if isinstance(doc, list) else []


def _action_worthy(msg):
    subject = str(msg.get("subject") or "").lower()
    labels = set(msg.get("labels") or msg.get("labelIds") or [])
    if "IMPORTANT" in labels:
        return True
    return any(stem in subject for stem in ACTION_STEMS)


def mail_candidates(msgs=None, events=None, signals_doc=None, prompt_ents=None,
                    priors=None):
    """Cards from the primary snapshot; sender/thread history weights.

    Near-duplicate collapse (S6): messages sharing sender + thread + action
    kind collapse into ONE card -- the newest message carries the id, the
    strongest label of the group sets the importance bonus, and meta.similar
    counts the merged messages. A busy thread can no longer fill the feed
    with look-alike cards.

    S8 muse priors: a sender named in the muse priors doc gets up to
    MUSE_PRIOR_BOOST added, scaled by its prior weight in [0,1].
    """
    events = history.events() if events is None else events
    signals_doc = signals_doc if signals_doc is not None else {}
    prompt_ents = (brain.prompt_entities()
                   if prompt_ents is None else prompt_ents)
    priors = brain.load_priors() if priors is None else priors

    per_sender = {}   # sender email -> {history type: n}
    for e in events:
        ent = str(e.get("entity", ""))
        if "@" in ent:
            types = per_sender.setdefault(ent.lower(), {})
            t = str(e.get("type"))
            types[t] = types.get(t, 0) + 1
    thread_counts = {}
    for m in msgs or []:
        tid = str(m.get("thread") or m.get("threadId") or m.get("id") or "")
        thread_counts[tid] = thread_counts.get(tid, 0) + 1

    groups = {}   # (sender, thread, action kind) -> [msg, ...]
    for m in msgs or []:
        if not _action_worthy(m):
            continue
        if not str(m.get("id") or m.get("messageId") or ""):
            continue
        sender = _email(m.get("from") or m.get("sender"))
        tid = str(m.get("thread") or m.get("threadId") or m.get("id") or "")
        key = (sender, tid, _action_kind(m.get("subject")))
        groups.setdefault(key, []).append(m)

    cards = []
    for (sender, tid, _kind), members in groups.items():
        # deterministic: oldest first, so the newest message carries the card
        members.sort(key=lambda mm: (_parse_ts(mm.get("date")
                                               or mm.get("messageTimestamp"))
                                     or datetime.min.replace(
                                         tzinfo=timezone.utc),
                                     str(mm.get("id") or "")))
        m = members[-1]
        n = len(members)
        mid = str(m.get("id"))
        important = any("IMPORTANT" in
                        set(mm.get("labels") or mm.get("labelIds") or [])
                        for mm in members)
        hist = per_sender.get(sender, {})
        approved = hist.get("approve", 0) + hist.get("like", 0)
        disliked = hist.get("dismiss", 0) + hist.get("delete", 0)
        sig = float((signals_doc.get("entities", {}).get(sender) or
                     {}).get("score", 0.0) or 0.0)
        thread_n = thread_counts.get(tid, 1)

        importance = 0.30
        if important:
            importance += 0.10
        importance += 0.05 * min(max(thread_n - 1, 0), 4)   # live thread buzz
        importance += 0.05 * min(approved, 6)               # sender history
        importance += 0.10 if sig > 0 else (-0.10 if sig < 0 else 0.0)
        importance -= 0.05 * min(disliked, 4)
        if sender in prompt_ents:      # the compiled task prompt knows it
            importance += PROMPT_BOOST
        pw = priors.get(sender, 0.0)   # muse says this sender deserves eyes
        importance += MUSE_PRIOR_BOOST * float(pw)
        importance = _clamp(importance)

        if approved:
            evidence = "%d approvals for this sender" % approved
        elif disliked:
            evidence = "%d past dismissals" % disliked
        elif thread_n > 1:
            evidence = "thread has %d new messages" % thread_n
        else:
            evidence = "first seen from this sender"
        meta = {"sender": sender,
                "ts": str(m.get("date")
                          or m.get("messageTimestamp") or ""),
                "thread": tid}
        if n > 1:
            meta["similar"] = n       # collapsed near-duplicate count
        cards.append({
            "id": "mail:%s" % mid,
            "kind": "mail",
            "title": _words(re.sub(r"^\[[^\]]+\]\s*", "",
                                   str(m.get("subject") or "(no subject)")),
                            TITLE_WORDS),
            "evidence": _words(evidence, EVIDENCE_WORDS),
            "importance": round(importance, 4),
            "bot": choose_bot("mail", events),
            "meta": meta,
        })
    return cards


def _action_kind(subject):
    """Coarse action kind of a mail (first action stem); dedupe key part."""
    s = str(subject or "").lower()
    for stem in ACTION_STEMS:
        if stem in s:
            return stem
    return "message"


# -------------------------------------------------------------- meetings

def _parse_ts(ts):
    try:
        dt = datetime.fromisoformat(str(ts))
        return dt if dt.tzinfo else dt.replace(tzinfo=timezone.utc)
    except (TypeError, ValueError):
        return None


def meeting_candidates(state=None, events=None, now=None):
    """Prep / follow-up / recap cards from the meetings state (+history)."""
    now = now or _now()
    events = history.events() if events is None else events
    acted = {}
    for e in events:
        if e.get("type") == "meeting_action":
            acted.setdefault(str(e.get("entity")), []).append(e)
    meetings = ((state or {}).get("meetings") if isinstance(state, dict)
                else {})
    return meeting_candidates_core(meetings or {}, acted, now)


def meeting_candidates_core(meetings, acted, now):
    """Pure core (tests): meetings dict, acted = entity id -> [events]."""
    cards = []
    for mid, m in sorted((meetings or {}).items()):
        title = str(m.get("title") or "(untitled meeting)")
        start = _parse_ts(m.get("start"))
        notes = bool(m.get("notes"))
        all_events = [e for evs in (acted or {}).values() for e in evs]
        base = {"kind": "meeting",
                "bot": choose_bot("notify", all_events),
                "meta": {"meeting_id": str(mid),
                         "start": m.get("start") or "",
                         "attendees": len(m.get("attendees") or [])}}
        if notes:
            base["meta"]["notes"] = True
        if start and start > now:
            until_h = (start - now).total_seconds() / 3600.0
            cards.append(dict(base, id="meet:prep:%s" % mid,
                              title=_words("Prep: %s" % title, TITLE_WORDS),
                              evidence=_words("notes attached, starts soon"
                                              if notes else
                                              "starts in %dh" % round(max(until_h, .5), 0),
                                              EVIDENCE_WORDS),
                              importance=round(_clamp(0.9 - until_h / 48.0
                                                      if until_h < 48 else 0.35), 4)))
        elif start:
            days_ago = max((now - start).days, 0)
            n_act = (len(acted.get(str(mid), [])) +
                     len(acted.get(str(m.get("source_msg_id")) or "\0", [])))
            cards.append(dict(base, id="meet:recap:%s" % mid,
                              title=_words("Follow up: %s" % title, TITLE_WORDS),
                              evidence=_words("happened, %d actions logged" % n_act,
                                              EVIDENCE_WORDS),
                              importance=round(_clamp(0.8 - days_ago / 7.0 * 0.5
                                                      if days_ago < 8 else 0.3), 4),
                              meta=dict(base["meta"], actions=n_act)))
        else:
            # no parseable start: the draft still awaits operator approval
            cards.append(dict(base, id="meet:draft:%s" % mid,
                              title=_words("Review: %s" % title, TITLE_WORDS),
                              evidence=_words("meeting draft, time unparsed",
                                              EVIDENCE_WORDS),
                              importance=0.4))
    return cards


def vexa_candidates(meetings, now=None):
    """Meetings starting <VEXA_WINDOW_H away with a meet link -> record-it."""
    now = now or _now()
    out = []
    for mid, m in sorted((meetings or {}).items()):
        start = _parse_ts(m.get("start"))
        if not start or not (now <= start <= now + timedelta(hours=VEXA_WINDOW_H)):
            continue
        link = MEET_LINK_RE.search(str(m.get("location") or ""))
        if not link:
            continue
        out.append({
            "id": "meet:record:%s" % mid,
            "kind": "record",
            "title": _words("Record: %s" % m.get("title"), TITLE_WORDS),
            "evidence": _words("starts within %dh, meet link on file"
                               % VEXA_WINDOW_H, EVIDENCE_WORDS),
            "importance": 0.85,
            "bot": choose_bot("record"),
            "meta": {"meeting_id": str(mid),
                     "link": link.group(0),
                     "start": m.get("start") or ""},
        })
    return out


# ------------------------------------------------------------ bot choice

def learn_bot_choice(action_kind, bot, actor="mazin", path=None):
    """Record one chat-handoff bot choice (the learning signal)."""
    return history.log("bot_choice", str(action_kind), actor=actor,
                       meta={"bot": str(bot)}, path=path)


def choose_bot(action_kind, events=None):
    """Auto-selected bot for an action kind.

    The documented default rides every card until the recorded overrides prove
    a pattern: >= BOT_PATTERN_MIN choices for the kind AND a strict majority.
    """
    events = history.events() if events is None else events
    counts = {}
    for e in events:
        if (e.get("type") == "bot_choice"
                and str(e.get("entity")) == str(action_kind)):
            bot = str((e.get("meta") or {}).get("bot") or "")
            if bot:
                counts[bot] = counts.get(bot, 0) + 1
    default = DEFAULT_BOTS.get(str(action_kind), DEFAULT_BOT)
    if not counts:
        return default
    top_bot, top_n = max(counts.items(), key=lambda kv: (kv[1], kv[0]))
    total = sum(counts.values())
    if top_n >= BOT_PATTERN_MIN and top_n > total - top_n:
        return top_bot
    return default


# ------------------------------------------------------------------ vexa

def vexa_key():
    """Mint/fetch this deployment's API key (idempotent); '' when unavailable."""
    try:
        r = subprocess.run(["make", "-s", "token"], cwd=VEXA_DIR,
                           capture_output=True, text=True, timeout=30)
        key = r.stdout.strip()
        return key if r.returncode == 0 and key else ""
    except (OSError, subprocess.SubprocessError):
        return ""


def vexa_dispatch(link, meeting_id, gateway=VEXA_GATEWAY, key=None, timeout=10):
    """POST a record-bot to the local gateway as Hermes. Best-effort dict."""
    native = str(link or "").rstrip("/").split("/")[-1].split("?")[0]
    if not native:
        return {"ok": False, "error": "no native meeting id in link"}
    key = vexa_key() if key is None else key
    if not key:
        return {"ok": False, "error": "no vexa api key (make token failed)"}
    body = json.dumps({"platform": "google_meet",
                       "native_meeting_id": native,
                       "bot_name": BOT_NAME}).encode()
    req = urllib.request.Request(
        gateway.rstrip("/") + "/bots", data=body, method="POST",
        headers={"Content-Type": "application/json", "X-API-Key": key})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            resp.read(4096)
        return {"ok": True, "status": "requested", "native_id": native}
    except urllib.error.HTTPError as e:
        return {"ok": False, "error": "HTTP %s" % e.code}
    except (urllib.error.URLError, OSError, TimeoutError) as e:
        return {"ok": False, "error": str(e)[:80]}


# ------------------------------------------------------------------ feed

def card_group(card):
    """Near-duplicate identity of a stored/candidate card, or None.

    Mail cards collapse by (kind, sender, thread): only one card may
    represent a given thread/sender/action-kind in the feed.
    """
    meta = card.get("meta") or {}
    thread = meta.get("thread")
    if not thread:
        return None
    return (str(card.get("kind")), str(meta.get("sender") or ""),
            str(thread))


def rank_into_feed(candidates, path=None, events=None):
    """Rank candidates against the stored feed; persist + emit on change.

    A stored card whose collapse-group is re-proposed under a newer id is
    superseded: it counts as dropped rather than surviving as a look-alike.
    Legacy stored cards (no thread in meta) match on kind + sender + title.
    """
    events = history.events() if events is None else events
    prev = feed.load_feed(path).get("feed") or []
    group_ids = {}
    title_ids = {}
    for c in candidates:
        g = card_group(c)
        if g:
            group_ids.setdefault(g, set()).add(c.get("id"))
        meta = c.get("meta") or {}
        if meta.get("sender") and c.get("title"):
            k = (str(c.get("kind")), str(meta["sender"]), str(c["title"]))
            title_ids.setdefault(k, set()).add(c.get("id"))

    def kept(c):
        g = card_group(c)
        if g:
            return g not in group_ids or c.get("id") in group_ids[g]
        meta = c.get("meta") or {}
        if meta.get("sender") and c.get("title"):
            ids = title_ids.get((str(c.get("kind")), str(meta["sender"]),
                                 str(c["title"])))
            if ids and c.get("id") not in ids:
                return False     # legacy look-alike, re-proposed collapsed
        return True

    survivors = [c for c in prev if kept(c)]
    new = feed.rank(candidates, history_events=events, current=survivors)
    if new != prev:
        feed.save_feed(new, path)
        old_ids = [c.get("id") for c in prev]
        new_ids = [c.get("id") for c in new]
        history.emit("feed", "feed", actor="engine", meta={
            "added": [i for i in new_ids if i not in old_ids],
            "dropped": [i for i in old_ids if i not in new_ids]})
    return new


def _signals_doc():
    """The live S3 signal aggregates; {} when missing/corrupt."""
    try:
        with open(compact.signals_path()) as f:
            doc = json.load(f)
        return doc if isinstance(doc, dict) else {}
    except (OSError, ValueError):
        return {}


def task_candidates(tasks=None):
    """Candidate cards from agent-ingested tasks (S8); [] when none queued."""
    tasks = tasks_ingest.pending_tasks() if tasks is None else tasks
    return [tasks_ingest.card(t) for t in tasks]


def collect(now=None, snapshot_path=None, meetings_state=None, events=None,
            tasks=None):
    """Every live candidate, meeting-first. Pure when all inputs given."""
    now = now or _now()
    events = history.events() if events is None else events
    if meetings_state is None:
        meetings_state = meeting.load_state(paths.under("state",
                                                        "meetings.json"))
    cards = []
    cards += meeting_candidates(meetings_state, events=events, now=now)
    cards += vexa_candidates((meetings_state or {}).get("meetings", {}), now=now)
    cards += mail_candidates(load_primary_snapshot(snapshot_path),
                             events=events, signals_doc=_signals_doc())
    cards += task_candidates(tasks)
    return cards


def run(dry_run=False, now=None, snapshot_path=None, meetings_state=None):
    """One pass. Returns (top, dispatched vexa results)."""
    queued = tasks_ingest.pending_tasks()   # S8: consumed exactly once, below
    candidates = collect(now=now, snapshot_path=snapshot_path,
                         meetings_state=meetings_state, tasks=queued)
    if dry_run:
        return (feed.rank(candidates, current=feed.load_feed().get("feed") or []),
                [])
    dispatched = []
    for c in candidates:
        if c.get("kind") != "record":
            continue
        res = vexa_dispatch(c["meta"]["link"], c["meta"]["meeting_id"])
        res["meeting_id"] = c["meta"]["meeting_id"]
        dispatched.append(res)
        history.emit("run", c["meta"]["meeting_id"], actor="engine",
                     meta={"vexa": "ok" if res.get("ok")
                           else res.get("error", "")})
    top = rank_into_feed(candidates)
    tasks_ingest.mark_fed([str(t.get("id")) for t in queued])
    return top, dispatched


def main():
    ap = argparse.ArgumentParser(description="learned feed suggester (S5)")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()
    top, dispatched = run(dry_run=a.dry_run)
    if a.json:
        print(json.dumps({"feed": top, "vexa": dispatched}, indent=1))
    else:
        for i, c in enumerate(top, 1):
            print("%d. [%s] %s (%.2f)" %
                  (i, c.get("kind"), c.get("title"), c.get("importance", 0)))
            print("   %s" % c.get("evidence", ""))
        for d in dispatched:
            print("vexa: %s -> %s" % (d.get("meeting_id"),
                                      "dispatched" if d.get("ok")
                                      else d.get("error")))


if __name__ == "__main__":
    main()
