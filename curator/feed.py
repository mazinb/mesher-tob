#!/usr/bin/env python3
"""Feed ranking, seen ledger, and Muse-style proactive Feed + Ideas snapshots.

FEED RULE (Mazin, 2026-12): the ranked core feed is a FIXED-SIZE important set
-- the top MAX_FEED (5, 6 absolute cap) most important things from mail+meetings,
period. A new candidate enters only by displacing a lower-ranked member or
filling a free slot; ties never displace (no churn); retained items keep
their exact position (identity stability).

MUSE FEED & IDEAS SNAPSHOTS (console/feed.json & console/ideas.json):
The iOS app reads console/feed.json and console/ideas.json directly and writes
self-learning feedback (heart / unheart / delete) to console/feed_feedback.json.
Tool and capability setups (main Gmail, Vexa meeting recorder, Vault PDF
passwords, storage cleanup) appear as first-class Ideas dynamically reflecting
real local state. Shadow bot mail (bot26 / agent mailbox) is excluded from
user-facing Feed and Ideas.
"""
import argparse
import json
import re
import os
import sys
from datetime import datetime, timezone

import paths

MAX_FEED = 5
HARD_MAX = 6          # absolute ceiling, whatever asks for more
STUB_IMPORTANCE = 0.5
MAX_CONSOLE_FEED = 20
MAX_CHAT_CARDS = 5             # chat-idea cards per snapshot (ideas-from-chats S3)
CHAT_IMPORTANCE_CEILING = 0.8  # chat cards never outrank a recorded meeting (0.86)



def _now_iso(now=None):
    if now is None:
        return datetime.now(timezone.utc).isoformat(timespec="seconds")
    if isinstance(now, datetime):
        return now.astimezone(timezone.utc).isoformat(timespec="seconds")
    return str(now)


def _atomic_write(path, doc):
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
    """STUB score in [0,1] -- explicit card importance wins; everything else
    is the flat default so tests and early feeds are deterministic."""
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
    """Recompute the top-N from candidates + the stored feed and persist it."""
    prev = load_feed(path).get("feed") or []
    feed = rank(candidates, seen=seen, history_events=history_events,
                current=prev)
    if feed != prev:
        save_feed(feed, path)
    return feed


# ---- Muse-style self-learning feedback (heart / unheart / delete) ----------

def feedback_path(console_dir=None):
    if console_dir:
        return os.path.join(console_dir, "feed_feedback.json")
    return paths.under("console", "feed_feedback.json")


def console_feed_path(console_dir=None):
    if console_dir:
        return os.path.join(console_dir, "feed.json")
    return paths.under("console", "feed.json")


def console_ideas_path(console_dir=None):
    if console_dir:
        return os.path.join(console_dir, "ideas.json")
    return paths.under("console", "ideas.json")


def load_feedback(path=None):
    """Load console/feed_feedback.json, normalizing hearted/deleted lists."""
    path = path or feedback_path()
    raw = _read_json(path, {})
    events = raw.get("events") if isinstance(raw.get("events"), list) else []
    hearted = set(str(x) for x in (raw.get("hearted") or []) if x)
    deleted = set(str(x) for x in (raw.get("deleted") or []) if x)
    # Replay events if lists weren't precomputed (e.g. appended by client)
    if events and not raw.get("hearted") and not raw.get("deleted"):
        for ev in events:
            if not isinstance(ev, dict):
                continue
            eid = str(ev.get("id") or "")
            act = str(ev.get("action") or "").lower()
            if not eid:
                continue
            if act == "heart":
                hearted.add(eid)
            elif act == "unheart":
                hearted.discard(eid)
            elif act == "delete":
                deleted.add(eid)
                hearted.discard(eid)
    return {
        "updated": raw.get("updated") or "",
        "events": events,
        "hearted": sorted(hearted),
        "deleted": sorted(deleted),
    }


def save_feedback(doc, path=None):
    path = path or feedback_path()
    _atomic_write(path, doc)


def record_feedback(item_id, action, kind="", topic="", path=None, ts=None):
    """Persist one heart/unheart/delete feedback event to feed_feedback.json."""
    act = str(action or "").strip().lower()
    if act not in ("heart", "unheart", "delete", "discuss", "action", "seen"):
        raise ValueError("unsupported feedback action: %r" % action)
    iid = str(item_id or "").strip()
    if not iid:
        raise ValueError("item_id is required")

    doc = load_feedback(path)
    now = _now_iso(ts)
    hearted = set(doc["hearted"])
    deleted = set(doc["deleted"])
    if act == "heart":
        hearted.add(iid)
        deleted.discard(iid)
    elif act == "unheart":
        hearted.discard(iid)
    elif act == "delete":
        deleted.add(iid)
        hearted.discard(iid)

    doc["events"].append({
        "id": iid,
        "kind": str(kind or ""),
        "topic": str(topic or ""),
        "action": act,
        "ts": now,
    })
    doc["events"] = doc["events"][-500:]
    doc["hearted"] = sorted(hearted)
    doc["deleted"] = sorted(deleted)
    doc["updated"] = now
    save_feedback(doc, path)
    return doc


def topic_affinities(feedback):
    """Compute per-topic learning score from heart/delete events.

    Positive score => user wants more posts on this topic.
    Negative score => user wants fewer posts on this topic.
    """
    scores = {}
    for ev in (feedback or {}).get("events") or []:
        if not isinstance(ev, dict):
            continue
        topic = str(ev.get("topic") or ev.get("kind") or "").strip().lower()
        if not topic:
            continue
        act = str(ev.get("action") or "").lower()
        if act == "heart":
            scores[topic] = scores.get(topic, 0.0) + 1.0
        elif act == "discuss":
            scores[topic] = scores.get(topic, 0.0) + 1.2
        elif act == "action":
            scores[topic] = scores.get(topic, 0.0) + 1.5
        elif act == "unheart":
            scores[topic] = scores.get(topic, 0.0) - 0.5
        elif act == "delete":
            scores[topic] = scores.get(topic, 0.0) - 1.8
    return scores


# ---- Muse-style Feed snapshot builder --------------------------------------

def _icon_for_kind(kind, topic=""):
    k = str(kind or "").lower()
    t = str(topic or "").lower()
    if k == "meeting" or "meeting" in t or "vexa" in t:
        return "🎙️"
    if k == "capture" or "password" in t:
        return "🔐"
    if k == "storage" or "storage" in t or "cleanup" in t:
        return "🧹"
    if "finance" in t or "statement" in t or "bank" in t:
        return "🏦"
    if "github" in t or "ci" in t or "build" in t:
        return "⚙️"
    if "shopping" in t or "order" in t or "amazon" in t:
        return "📦"
    if k == "mail":
        return "✉️"
    return "✨"


def _topic_for_mail(sender, title):
    s = (str(sender or "") + " " + str(title or "")).lower()
    if any(w in s for w in ("sbi", "statement", "bank", "folio", "invoice", "bill")):
        return "finance"
    if any(w in s for w in ("github", "workflow", "ci", "mobile checks", "build")):
        return "engineering"
    if any(w in s for w in ("amazon", "order", "receipt", "prime")):
        return "shopping"
    if any(w in s for w in ("meet", "calendar", "invite", "vexa")):
        return "meetings"
    return "mail"


def _format_bytes(n):
    n = float(n or 0)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            return ("%d %s" % (int(n), unit)) if unit == "B" else ("%.1f %s" % (n, unit))
        n /= 1024.0
    return "0 B"


def build_feed_snapshot(console_dir=None, state_dir=None, feedback_file=None,
                        now=None):
    """Build console/feed.json from real local state + self-learning feedback."""
    cdir = console_dir or paths.under("console")
    sdir = state_dir or paths.under("state")
    fb = load_feedback(feedback_file or feedback_path(cdir))
    deleted = set(fb["deleted"])
    hearted = set(fb["hearted"])
    affinities = topic_affinities(fb)
    ts_now = _now_iso(now)

    items_by_id = {}

    # 1. Meetings & Vexa recordings (state/meetings.json)
    meetings_doc = _read_json(os.path.join(sdir, "meetings.json"), {})
    meetings_map = meetings_doc.get("meetings") if isinstance(meetings_doc.get("meetings"), dict) else {}
    for mid, m in meetings_map.items():
        if not isinstance(m, dict):
            continue
        title = str(m.get("title") or "Meeting %s" % mid).strip()
        rec = m.get("recording") if isinstance(m.get("recording"), dict) else {}
        segs = rec.get("segments") if isinstance(rec.get("segments"), list) else []
        seg_count = int(rec.get("segment_count") or len(segs))
        bullets = []
        for seg in segs[:3]:
            if isinstance(seg, dict):
                txt = str(seg.get("text") or "").strip()
                spk = str(seg.get("speaker") or "").strip()
                if txt:
                    snippet = txt if len(txt) <= 110 else txt[:107].rstrip() + "..."
                    bullets.append("%s: %s" % (spk, snippet) if spk else snippet)
        if seg_count > 0:
            body = "Recorded %d transcript segment%s via Vexa." % (
                seg_count, "" if seg_count == 1 else "s")
            reason = ("Vexa captured %d transcript segment%s for this meeting. "
                      "Tap Discuss to turn it into action items or a recap.") % (
                seg_count, "" if seg_count == 1 else "s")
            imp = 0.86
        else:
            status = str(m.get("status") or "scheduled")
            body = "Meeting status: %s." % status
            reason = "Tracked by your background meeting recorder."
            imp = 0.65

        item_id = "meet:recap:%s" % mid
        items_by_id[item_id] = {
            "id": item_id,
            "icon": "🎙️",
            "title": "Follow up: %s" % title if not title.lower().startswith("follow up") else title,
            "body": body,
            "bullets": bullets,
            "reason": reason,
            "timestamp": str(rec.get("fetched_at") or m.get("start") or m.get("created") or ts_now),
            "kind": "meeting",
            "topic": "meetings",
            "importance": imp,
            "discuss_prompt": (
                "Let's discuss the meeting \"%s\" (id: %s). "
                "Summarize the key takeaways and any follow-ups from the Vexa transcript."
            ) % (title, item_id),
        }

    # 2. Learned feed items (state/feed.json)
    state_feed = _read_json(os.path.join(sdir, "feed.json"), {})
    for card in state_feed.get("feed") or []:
        if not isinstance(card, dict):
            continue
        cid = str(card.get("id") or "").strip()
        title = str(card.get("title") or "").strip()
        if not cid or not title:
            continue
        meta = card.get("meta") if isinstance(card.get("meta"), dict) else {}
        sender = str(meta.get("sender") or "")
        kind = str(card.get("kind") or "mail")
        evidence = str(card.get("evidence") or "").strip()
        if cid in items_by_id:
            # Enrich existing meeting item with learned evidence if helpful
            if evidence and evidence not in items_by_id[cid]["reason"]:
                items_by_id[cid]["reason"] = "%s (%s)" % (
                    items_by_id[cid]["reason"], evidence)
            continue

        topic = "meetings" if kind == "meeting" else _topic_for_mail(sender, title)
        body = ("From %s." % sender) if sender else (evidence.capitalize() + "." if evidence else "Surfaced from your recent activity.")
        reason = ("Surfaced because %s." % evidence) if evidence else "Selected as a high-priority item from your recent mail."
        items_by_id[cid] = {
            "id": cid,
            "icon": _icon_for_kind(kind, topic),
            "title": title,
            "body": body,
            "bullets": [],
            "reason": reason,
            "timestamp": str(meta.get("ts") or meta.get("start") or ts_now),
            "kind": kind,
            "topic": topic,
            "importance": importance(card),
            "discuss_prompt": (
                "Let's discuss \"%s\" (id: %s). "
                "Give me the context and tell me if I should take any action."
            ) % (title, cid),
        }

    # 4. Queued maintenance/storage actions (console/flows.json + console/storage.json)
    flows_snap = _read_json(os.path.join(cdir, "flows.json"), {})
    storage_snap = _read_json(os.path.join(cdir, "storage.json"), {})
    for act in flows_snap.get("actions") or []:
        if not isinstance(act, dict):
            continue
        slug = str(act.get("slug") or "")
        status = str(act.get("status") or "")
        if not slug or status not in ("queued", "waiting"):
            continue
        cid = "action:%s" % slug
        total_b = storage_snap.get("total_bytes")
        body = "Ready to run in the background."
        if isinstance(total_b, (int, float)) and total_b > 0:
            body = "Workflow data currently uses %s. Ready to summarize and tidy up." % _format_bytes(total_b)
        items_by_id[cid] = {
            "id": cid,
            "icon": "🧹",
            "title": str(act.get("name") or slug),
            "body": body,
            "bullets": [],
            "reason": "Queued maintenance action from your local workspace.",
            "timestamp": str(act.get("last_run") or ts_now),
            "kind": "storage",
            "topic": "maintenance",
            "importance": 0.52,
            "discuss_prompt": (
                "Let's review the queued maintenance action \"%s\" (slug: %s) before running it."
            ) % (act.get("name") or slug, slug),
        }

    # 5. Contextual Ideas mixed into the unified Feed stream (Vexa, Gmail, Vault, inbox)
    ideas_doc = build_ideas_snapshot(console_dir=cdir, state_dir=sdir, feedback_file=feedback_file or feedback_path(cdir), now=now)
    for idx, idea in enumerate(ideas_doc.get("ideas") or []):
        iid = str(idea.get("id") or "")
        if not iid or iid in items_by_id:
            continue
        cat = str(idea.get("category") or "setup")
        configured = bool(idea.get("configured"))
        # Surface contextual active capabilities (like Vexa Create a new meeting) & top setups right in the feed
        base_imp = 0.84 if iid == "setup:vexa" else (0.72 if not configured else 0.62) - (idx * 0.02)
        reason_txt = (
            "Surfaced as an interactive capability because %s is active in your workspace." % idea.get("title")
            if configured else
            "Suggested setup based on your current workspace tools and inbox activity."
        )
        if idea.get("why"):
            reason_txt = str(idea["why"])
        if idea.get("author_bot"):
            reason_txt = "Suggested by %s. %s" % (idea["author_bot"], reason_txt)
        items_by_id[iid] = {
            "id": iid,
            "icon": str(idea.get("icon") or "💡"),
            "title": str(idea.get("title") or ""),
            "body": str(idea.get("description") or ""),
            "bullets": [],
            "reason": reason_txt,
            "timestamp": ts_now,
            "kind": "idea",
            "topic": cat,
            "importance": max(0.35, min(0.9, base_imp)),
            "discuss_prompt": str(idea.get("prompt") or ("Let us discuss %s." % idea.get("title"))),
            "configured": configured,
            "status_label": str(idea.get("status_label") or ""),
            "steps_md": str(idea.get("steps_md") or ""),
            "questions": idea.get("questions") or [],
            "actions": idea.get("actions") or [],
            "audience": str(idea.get("audience") or "both"),
        }
        for extra in ("picker_mode", "author_bot", "badge"):
            if idea.get(extra):
                items_by_id[iid][extra] = idea[extra]

    # 6a. total-sift idea cards (ideas-total-sift S1): evidence-mined, brain-
    # composed next-step ideas. When present they REPLACE the chat status
    # cards below (ask/commitment/stalled) per the total-sift direction.
    import idea_sift  # local module; lazy to avoid import cycles in tests
    data_dir = (os.path.dirname(cdir)
                if os.path.basename(cdir) == "console" else paths.data_dir())
    sift_doc = _read_json(os.path.join(sdir, "idea_sift.json"), {})
    sift_cards = idea_sift.to_feed_cards(
        [c for c in (sift_doc.get("cards") or []) if isinstance(c, dict)]
        if isinstance(sift_doc, dict) else [])
    for card in sift_cards:
        cid = str(card["id"])
        if cid in items_by_id:
            continue
        card.setdefault("actions", _idea_actions(card))
        if card.get("feature") == "bot":
            # present as a real bot-creation idea: same picker/questions the
            # starter:new-bot overlay builds; action becomes the full isolation prompt
            card.setdefault("actions", [{"id": "sift-bot-act", "label": "Discuss",
                                         "icon": "sparkles", "style": "primary",
                                         "kind": "chat",
                                         "prompt": card.get("discuss_prompt") or ""}])
            try:
                card = _apply_new_bot_overlay(
                    card, cdir, sdir, load_ideas_prefs(ideas_prefs_path(cdir)),
                    fb, data_dir)
            except Exception:
                pass
        items_by_id[cid] = card

    # 6. Hermes-chat open loops (ideas-from-chats S3, state/chat_candidates.json).
    # The miner (chat_ideas.py scan/refine, hourly run_once step) owns the seen
    # ledger and deleted suppression at scan time; here we only merge the top
    # MAX_CHAT_CARDS cards into the same pool so they flow through the normal
    # deleted/affinity/rank path with kind "chat" / topic "chats".
    # Suppressed while sift cards exist: status updates lost to next-step ideas.
    chat_doc = _read_json(os.path.join(sdir, "chat_candidates.json"), {})
    chat_cards = [] if sift_cards else [
        c for c in (chat_doc.get("candidates") or []) if isinstance(c, dict)]
    chat_cards.sort(key=lambda c: (-float(c.get("importance") or 0),
                                   str(c.get("timestamp") or "")))
    for card in chat_cards[:MAX_CHAT_CARDS]:
        cid = str(card.get("id") or "").strip()
        ctitle = str(card.get("title") or "").strip()
        if not cid or not ctitle or cid in items_by_id:
            continue
        items_by_id[cid] = {
            "id": cid,
            "icon": "💬",
            "title": ctitle,
            "body": str(card.get("body") or ""),
            "bullets": [],
            "reason": str(card.get("reason") or "Open loop from your chats."),
            "timestamp": str(card.get("timestamp") or ts_now),
            "kind": "chat",
            "topic": str(card.get("topic") or "chats"),
            "importance": float(card.get("importance") or STUB_IMPORTANCE),
            "discuss_prompt": str(card.get("discuss_prompt") or
                                  ("Let's pick up where we left off: %s." % ctitle)),
            "chat_class": str(card.get("class") or ""),
        }

    # Filter deleted + apply self-learning topic affinities
    result = []
    for cid, item in items_by_id.items():
        if cid in deleted:
            continue
        topic = item.get("topic") or item.get("kind") or ""
        aff = affinities.get(topic.lower(), 0.0)
        base_imp = float(item.get("importance", STUB_IMPORTANCE))
        delta = (0.08 * aff) if aff > 0 else (0.12 * aff)
        adj_imp = max(0.0, min(1.0, base_imp + delta))
        if item.get("kind") == "chat":
            # hard ceiling: chat cards never outrank a recorded meeting (0.86)
            adj_imp = min(adj_imp, CHAT_IMPORTANCE_CEILING)
        enriched = dict(item)
        enriched["hearted"] = cid in hearted
        enriched["importance"] = round(adj_imp, 4)
        result.append(enriched)

    prefs = load_ideas_prefs(ideas_prefs_path(cdir))
    if not prefs["show_starters"]:
        result = [x for x in result if x.get("kind") != "idea"]
    if not prefs["show_updates"]:
        result = [x for x in result if x.get("kind") == "idea"]
    if not prefs["show_chats"]:
        result = [x for x in result if x.get("kind") != "chat"]
    result = [x for x in result if _audience_matches(x.get("audience", "both"), prefs["focus"])]
    result.sort(key=lambda x: (-x["importance"], str(x.get("timestamp") or ""), x["id"]))
    # FM-curator contract (apple-intelligence plan P1): full un-capped pool plus
    # learning context, so the on-device model can re-rank semantically. The
    # server-ranked order is preserved; clients enforce feed invariants (cap,
    # displacement, id stability) on whatever order they render.
    candidates_doc = {
        "generated": ts_now,
        "learned_prompt": str(prefs.get("learned_prompt") or prefs.get("page_prompt") or ""),
        "focus": str(prefs.get("focus") or "both"),
        "server_top_ids": [x["id"] for x in result[:MAX_CONSOLE_FEED]],
        "items": result,
    }
    try:
        _atomic_write(os.path.join(cdir, "candidates.json"), candidates_doc)
    except OSError:
        pass
    # Topic diversity: at most MAX_PER_TOPIC cards per topic in the rendered
    # feed (two meetings, not five). The un-capped pool above still reaches
    # the on-device FM curator.
    per_topic = {}
    diverse = []
    for x in result:
        if x.get("kind") == "chat":
            diverse.append(x)  # chat ideas are distinct cards; capped upstream
            continue
        t = str(x.get("topic") or x.get("kind") or "general").lower()
        if per_topic.get(t, 0) >= MAX_PER_TOPIC:
            continue
        per_topic[t] = per_topic.get(t, 0) + 1
        diverse.append(x)
    result = diverse
    return {
        "generated": ts_now,
        "prefs": prefs,
        "items": result[:MAX_CONSOLE_FEED],
    }


# ---- Editable starter ideas + Ideas preferences ----------------------------

DEFAULT_PAGE_PROMPT = (
    "Prioritize actionable meetings, inbox items, and tools I can run now. "
    "Keep each card brief."
)


def starter_ideas_path(data_dir=None):
    if data_dir:
        return os.path.join(data_dir, "starter_ideas.json")
    return paths.under("starter_ideas.json")


def ideas_prefs_path(console_dir=None):
    if console_dir:
        return os.path.join(console_dir, "ideas_prefs.json")
    return paths.under("console", "ideas_prefs.json")


UPDATE_FREQUENCY_SECONDS = {
    "hourly": 3600,
    "few_times_a_day": 6 * 3600,
    "daily": 24 * 3600,
    "weekly": 7 * 24 * 3600,
    "never": None,
}
MAX_PROMPT_CHARS = 240


def load_ideas_prefs(path=None):
    raw = _read_json(path or ideas_prefs_path(), {})
    focus = str(raw.get("focus") or "both").lower()
    if focus not in ("both", "work", "personal"):
        focus = "both"
    freq = str(raw.get("update_frequency") or "hourly").lower()
    if freq not in UPDATE_FREQUENCY_SECONDS:
        freq = "hourly"
    override = str(raw.get("user_prompt_override") or "").strip()
    learned = str(raw.get("learned_prompt") or "").strip()
    page_prompt = override or learned or str(raw.get("page_prompt") or DEFAULT_PAGE_PROMPT).strip()
    return {
        "focus": focus,
        "update_frequency": freq,
        "show_starters": bool(raw.get("show_starters", True)),
        "show_updates": bool(raw.get("show_updates", True)),
        "show_chats": bool(raw.get("show_chats", True)),
        "compact_cards": bool(raw.get("compact_cards", False)),
        "user_prompt_override": override,
        "learned_prompt": learned,
        "page_prompt": page_prompt[:MAX_PROMPT_CHARS],
        "last_proactive_refresh_at": str(raw.get("last_proactive_refresh_at") or ""),
    }


def synthesize_ideas_prompt(prefs, feedback):
    '''Deterministically synthesize a concise (<=240 char) Ideas curation prompt.'''
    focus = str((prefs or {}).get("focus") or "both").lower()
    scores = topic_affinities(feedback)
    liked = [t for t, v in sorted(scores.items(), key=lambda kv: (-kv[1], kv[0])) if v >= 0.8 and t != "chats"][:3]
    avoided = [t for t, v in sorted(scores.items(), key=lambda kv: (kv[1], kv[0])) if v <= -1.0 and t != "chats"][:2]
    if focus == "work":
        base = "Focus on work meetings, projects, and actionable tools."
    elif focus == "personal":
        base = "Focus on personal statements, bills, and home automations."
    else:
        base = "Prioritize actionable meetings, inbox items, and ready tools."
    parts = [base]
    if liked:
        parts.append("Prioritize: " + ", ".join(liked) + ".")
    if avoided:
        parts.append("De-emphasize: " + ", ".join(avoided) + ".")
    chat_score = scores.get("chats", 0.0)
    if chat_score >= 0.8:
        parts.append("Include follow-ups from my chats.")
    elif chat_score <= -1.0:
        parts.append("Leave out chat follow-ups.")
    parts.append("Keep each card brief.")
    prompt = " ".join(parts)
    if len(prompt) > MAX_PROMPT_CHARS:
        prompt = prompt[: MAX_PROMPT_CHARS - 1].rstrip() + "…"
    return prompt


def should_run_proactive_refresh(prefs, now=None, force=False):
    '''Check whether proactive refresh is due according to update_frequency.'''
    if force:
        return True
    freq = str((prefs or {}).get("update_frequency") or "hourly").lower()
    interval = UPDATE_FREQUENCY_SECONDS.get(freq, 3600)
    if interval is None:  # never
        return False
    last_raw = str((prefs or {}).get("last_proactive_refresh_at") or "").strip()
    if not last_raw:
        return True
    try:
        last_dt = datetime.fromisoformat(last_raw.replace("Z", "+00:00"))
        now_dt = now if isinstance(now, datetime) else datetime.now(timezone.utc)
        if last_dt.tzinfo is None:
            last_dt = last_dt.replace(tzinfo=timezone.utc)
        if now_dt.tzinfo is None:
            now_dt = now_dt.replace(tzinfo=timezone.utc)
        return (now_dt - last_dt).total_seconds() >= interval
    except ValueError:
        return True


def _steps_md(steps):
    return "\n".join("- [%s] %s" % ("x" if done else " ", label) for done, label in steps)


def _step_status_label(steps, configured=False):
    done = sum(1 for ok, _ in steps if ok)
    total = len(steps)
    if total == 0:
        return "Active" if configured else "Ready"
    if configured and done == total:
        return "Active"
    return "%d/%d steps" % (done, total)


def default_starter_ideas():
    '''10 easily-editable starter ideas demonstrating what Hermes can do.'''
    return [
        {
            "id": "starter:space",
            "icon": "🗂️",
            "title": "Create a Space",
            "description": "Set up a dedicated workspace for a project or topic with its own pinned notes, files, and daily pulse.",
            "category": "starter",
            "audience": "both",
            "status_label": "Starter",
            "steps_md": "- [ ] Pick a topic or project name\n- [ ] Choose an icon and focus\n- [ ] Pin first notes or sources",
            "questions": [
                {"id": "space_name", "label": "What is this Space for?", "kind": "text", "placeholder": "e.g. Q1 Product Launch, Family Travel", "default": ""},
                {"id": "space_focus", "label": "Work or personal?", "kind": "choice", "options": ["Work", "Personal"], "default": "Work"},
            ],
            "actions": [
                {"id": "space-create", "label": "Create Space", "icon": "plus.square.fill", "style": "primary", "kind": "chat", "prompt": "Create a new Space for me with these details:"},
            ],
            "prompt": "Help me create a new Space for a project or topic.",
        },
        {
            "id": "starter:bot",
            "icon": "🤖",
            "title": "Make a new Bot",
            "description": "Spin up a focused assistant with its own persona, schedule, and tools tailored to one area of your life.",
            "category": "starter",
            "audience": "both",
            "status_label": "Starter",
            "steps_md": "- [ ] Define the bot role & tone\n- [ ] Pick tools and schedule\n- [ ] Run a quick first test",
            "questions": [
                {"id": "bot_role", "label": "What should this bot handle?", "kind": "text", "placeholder": "e.g. Research Scout, Travel Planner", "default": ""},
                {"id": "bot_cadence", "label": "How proactive should it be?", "kind": "choice", "options": ["On demand", "Daily digest", "Event-driven"], "default": "On demand"},
            ],
            "actions": [
                {"id": "bot-create", "label": "Design new Bot", "icon": "person.badge.plus", "style": "primary", "kind": "chat", "prompt": "Help me create a new focused Hermes Bot with these specs:"},
            ],
            "prompt": "Help me create a new focused Bot.",
        },
        {
            "id": "starter:web-artifact",
            "icon": "🌐",
            "title": "Create a web artifact",
            "description": "Generate an interactive web page, calculator, or mini dashboard right inside chat that you can preview and share.",
            "category": "starter",
            "audience": "work",
            "status_label": "Starter",
            "steps_md": "- [ ] Describe what you want to visualize or build\n- [ ] Generate interactive HTML artifact\n- [ ] Preview and iterate live",
            "questions": [
                {"id": "artifact_kind", "label": "What kind of web artifact?", "kind": "choice", "options": ["Interactive dashboard", "Calculator / tool", "One-page brief", "Prototype UI"], "default": "Interactive dashboard"},
                {"id": "artifact_topic", "label": "Topic or data", "kind": "text", "placeholder": "e.g. Portfolio allocation, Sprint tracker", "default": ""},
            ],
            "actions": [
                {"id": "artifact-build", "label": "Build web artifact", "icon": "globe", "style": "primary", "kind": "chat", "prompt": "Build an interactive web artifact for me:"},
            ],
            "prompt": "Create an interactive web artifact in chat.",
        },
        {
            "id": "starter:scheduled-task",
            "icon": "⏰",
            "title": "Create a scheduled task",
            "description": "Set up a recurring morning briefing, price watch, or background check that reports back only when something changes.",
            "category": "starter",
            "audience": "both",
            "status_label": "Starter",
            "steps_md": "- [ ] Choose what to monitor or summarize\n- [ ] Pick schedule cadence\n- [ ] Confirm delivery to Ideas",
            "questions": [
                {"id": "task_what", "label": "What should run on schedule?", "kind": "text", "placeholder": "e.g. Weekday 8 AM calendar & weather brief", "default": ""},
                {"id": "task_cadence", "label": "Schedule", "kind": "choice", "options": ["Every morning", "Weekdays", "Weekly", "Hourly"], "default": "Every morning"},
            ],
            "actions": [
                {"id": "task-schedule", "label": "Create scheduled task", "icon": "clock.badge.checkmark", "style": "primary", "kind": "chat", "prompt": "Set up a recurring scheduled task for me:"},
            ],
            "prompt": "Set up a recurring scheduled task or routine.",
        },
        {
            "id": "starter:a2a",
            "icon": "🔗",
            "title": "Set up A2A messaging",
            "description": "Connect and test agent-to-agent messaging so Hermes can delegate work or exchange updates with another agent.",
            "category": "starter",
            "audience": "work",
            "status_label": "Starter",
            "steps_md": "- [ ] Pick the target agent or endpoint\n- [ ] Send a live A2A handshake ping\n- [ ] Define what tasks to delegate",
            "questions": [
                {"id": "a2a_target", "label": "Target agent or endpoint", "kind": "text", "placeholder": "e.g. Finance Advisor, Model Scout, or URL", "default": ""},
                {"id": "a2a_mode", "label": "Goal", "kind": "choice", "options": ["Run handshake test", "Set up recurring handoff", "Inspect connected agents"], "default": "Run handshake test"},
            ],
            "actions": [
                {"id": "a2a-test", "label": "Test A2A messaging", "icon": "arrow.left.arrow.right", "style": "primary", "kind": "chat", "prompt": "Help me set up and test A2A messaging with another agent:"},
            ],
            "prompt": "Set up and test A2A messaging with another agent.",
        },
        {
            "id": "setup:vexa",
            "icon": "🎙️",
            "title": "Vexa meetings & workflows",
            "description": "Record Google Meet calls, capture live transcripts, and build workflows like auto-join and automatic summaries.",
            "category": "meetings",
            "audience": "work",
            "status_label": "0/3 steps",
            "steps_md": "- [ ] Connect Vexa meeting gateway\n- [ ] Record a test Google Meet call\n- [ ] Auto-post recaps & action items to Ideas",
            "questions": [],
            "actions": [],
            "prompt": "Set up Vexa meeting recorder and workflows.",
        },
        {
            "id": "setup:gmail",
            "icon": "✉️",
            "title": "Connect your main Gmail",
            "description": "Connect your main Gmail account so Hermes can watch for statements, receipts, and invites behind the scenes.",
            "category": "setup",
            "audience": "both",
            "status_label": "0/3 steps",
            "steps_md": "- [ ] Connect main Gmail via OAuth\n- [ ] Enable background inbox watchers\n- [ ] Surface priority mail in Ideas",
            "questions": [],
            "actions": [],
            "prompt": "Connect my main Gmail account.",
        },
        {
            "id": "setup:vault-pdf",
            "icon": "🔐",
            "title": "PDF Vault passwords",
            "description": "Save passwords for encrypted bank or mutual fund PDFs in your local Vault so statements unlock automatically.",
            "category": "setup",
            "audience": "personal",
            "status_label": "1/3 steps",
            "steps_md": "- [x] Encrypted local Vault ready\n- [ ] Save your first PDF statement password\n- [ ] Auto-unlock incoming encrypted statements",
            "questions": [],
            "actions": [],
            "prompt": "Manage my encrypted PDF passwords in Vault.",
        },
        {
            "id": "setup:storage-cleanup",
            "icon": "🧹",
            "title": "Summarize & clean up storage",
            "description": "Review older meeting transcripts and workflow artifacts, summarize them, and free space safely.",
            "category": "maintenance",
            "audience": "both",
            "status_label": "1/3 steps",
            "steps_md": "- [x] Workspace storage scanned\n- [ ] Summarize older transcripts\n- [ ] Archive stale logs to free space",
            "questions": [
                {"id": "cleanup_mode", "label": "How aggressive should cleanup be?", "kind": "choice", "options": ["Preview only (safe)", "Summarize & keep originals", "Summarize & archive"], "default": "Preview only (safe)"},
            ],
            "actions": [
                {"id": "queue-cleanup", "label": "Queue background cleanup", "icon": "bolt.fill", "style": "primary", "kind": "console_action", "slug": "summarize-transcripts", "prompt": ""},
                {"id": "review-storage", "label": "Review with Hermes", "icon": "bubble.left", "style": "secondary", "kind": "chat", "prompt": "Review my workspace storage and old transcripts:"},
            ],
            "prompt": "Review my workspace storage and old transcripts.",
        },
        {
            "id": "starter:recurring-statement",
            "icon": "🏦",
            "title": "Track a recurring email or statement",
            "description": "Set up an automated inbox rule for bank statements, mutual fund folios, or monthly electricity bills.",
            "category": "inbox",
            "audience": "personal",
            "status_label": "Starter",
            "steps_md": "- [ ] Pick the sender or subject pattern\n- [ ] Choose whether to unlock & save PDFs\n- [ ] Post monthly summaries to Ideas",
            "questions": [
                {"id": "sender_hint", "label": "Which sender or bill?", "kind": "text", "placeholder": "e.g. SBI Mutual Fund, MEA electricity, UOB", "default": ""},
                {"id": "delivery", "label": "When it arrives", "kind": "choice", "options": ["Summary in Ideas", "Unlock PDF + save + Ideas", "Notify immediately"], "default": "Unlock PDF + save + Ideas"},
            ],
            "actions": [
                {"id": "recurring-create", "label": "Create inbox rule", "icon": "sparkles", "style": "primary", "kind": "chat", "prompt": "Create a background workflow to track this recurring email or statement:"},
            ],
            "prompt": "Set up a recurring email or statement watcher.",
        },
    ]


def load_starter_ideas(data_dir=None, seed_if_missing=True):
    '''Read starter_ideas.json; auto-seed the 10 defaults on first run.'''
    path = starter_ideas_path(data_dir)
    raw = _read_json(path, {})
    items = raw.get("ideas") if isinstance(raw.get("ideas"), list) else None
    if items is not None:
        return [dict(i) for i in items if isinstance(i, dict) and i.get("id")]
    defaults = default_starter_ideas()
    if seed_if_missing:
        try:
            _atomic_write(path, {"version": 1, "ideas": defaults})
        except OSError:
            pass
    return [dict(i) for i in defaults]


def _audience_matches(item_audience, focus):
    f = str(focus or "both").lower()
    a = str(item_audience or "both").lower()
    return f == "both" or a == "both" or a == f


BOT_SUGGESTIONS = [
    ("meetings", "Meeting Follow-up Bot",
     ("meeting", "vexa", "transcript", "recorder"),
     "your Vexa meeting recordings"),
    ("finance", "Receipts & Statements Bot",
     ("statement", "receipt", "sbi", "invoice", "bill", "order", "bank", "folio"),
     "your statement, receipt and bill workflows"),
    ("projects", "Project Builder Bot",
     ("project", "repo", "github", "build", "code", "deploy", "model", "artifact"),
     "your coding and project work"),
    ("health", "Health Coach Bot",
     ("health", "weight", "steps", "fitness", "workout"),
     "your health tracking"),
    ("travel", "Travel Planner Bot",
     ("travel", "flight", "hotel", "trip", "booking"),
     "your travel plans"),
]


def suggest_new_bots(cdir, sdir, prefs, feedback, data_dir=None):
    """Rank focused-bot ideas from what the user is actually doing.

    Signals: enabled flows (flows.json), Vexa meetings (state/meetings.json),
    recent learned feed items, inbox suggestions, learned topic affinities
    (feed_feedback.json) and the Ideas focus (Work/Personal/Both).
    Returns (options, reasons) -- up to 3 suggestions plus "Custom"."""
    evidence = {k: 0.0 for k, _, _, _ in BOT_SUGGESTIONS}
    text_by_key = {k: words for k, _, words, _ in BOT_SUGGESTIONS}

    def bump(text, weight):
        t = str(text or "").lower()
        if not t:
            return
        for k, words in text_by_key.items():
            if any(w in t for w in words):
                evidence[k] += weight

    try:
        flows = (engine_flows(data_dir) or [])
    except Exception:
        flows = []
    for f in flows:
        if isinstance(f, dict) and f.get("enabled", True):
            bump(f.get("id"), 2.0)
            bump(f.get("name"), 2.0)
            bump(json.dumps(f.get("match") or {}), 1.0)

    meetings = _read_json(os.path.join(sdir, "meetings.json"), {})
    mmap = meetings.get("meetings") if isinstance(meetings.get("meetings"), dict) else {}
    for m in mmap.values():
        if isinstance(m, dict):
            evidence["meetings"] += 1.5
            bump(m.get("title"), 0.5)

    sfeed = _read_json(os.path.join(sdir, "feed.json"), {})
    for card in (sfeed.get("feed") or [])[:40]:
        if isinstance(card, dict):
            meta = card.get("meta") if isinstance(card.get("meta"), dict) else {}
            bump(card.get("title"), 1.0)
            bump(meta.get("sender"), 1.0)
            bump(card.get("kind"), 0.5)

    for topic, score in topic_affinities(feedback).items():
        if score > 0:
            bump(topic, min(score, 3.0))

    focus = str((prefs or {}).get("focus") or "both").lower()
    if focus == "work":
        evidence["projects"] += 0.5
        evidence["meetings"] += 0.5
    elif focus == "personal":
        evidence["finance"] += 0.5
        evidence["health"] += 0.25

    order = sorted(BOT_SUGGESTIONS, key=lambda b: (-evidence[b[0]], BOT_SUGGESTIONS.index(b)))
    picked = [b for b in order if evidence[b[0]] > 0][:3]
    for b in order:  # always offer a few concrete choices
        if len(picked) >= 3:
            break
        if b not in picked:
            picked.append(b)
    options = [b[1] for b in picked] + ["Custom"]
    reasons = [b[3] for b in picked if evidence[b[0]] > 0]
    return options, reasons


def engine_flows(data_dir=None):
    path = os.path.join(data_dir, "flows.json") if data_dir else paths.under("flows.json")
    doc = _read_json(path, {})
    return doc.get("flows") if isinstance(doc.get("flows"), list) else []


NEW_BOT_ISOLATION = (
    "Build this as a focused standalone bot. First inspect only the existing "
    "context for the chosen area (matching workflows in flows.json, recent "
    "Ideas/feed items, meeting notes or statements for that area). Isolate just "
    "that domain's scope, tools and schedule, and scaffold the bot from that "
    "context -- do not drag in unrelated context from the main Hermes session. "
    "Propose the bot (name, role, tools, schedule) for my approval before creating it."
)


def _idea_actions(card):
    """Primary action per idea card: a deterministic tool request where the
    feature maps to one, chat fallback otherwise. The app runs these with one
    tap; args are prefilled here (curator LLM decided them at compose time).
    """
    cid = str(card.get("id") or "")
    feature = str(card.get("feature") or "")
    title = str(card.get("title") or "")
    body = str(card.get("body") or "")
    act = str(card.get("discuss_prompt") or body)
    text = (title + " " + body).lower()
    periodic = any(w in text for w in ("digest", "daily", "weekly", "morning",
                                       "schedule", "every", "nightly", "cron"))
    if feature in ("space", "web-artifact"):
        # Web pages live INSIDE a space: the space's UI is the artifact page;
        # periodic ones regenerate it on a cadence instead of piling cards.
        return [{"id": cid + "-act", "label": "Create space + page",
                 "icon": "plus.square.on.square", "style": "primary",
                 "kind": "tool", "slug": "space_create", "prompt": act,
                 "options": {"name": title, "brief": body, "artifact": "web",
                             "artifact_brief": act,
                             "cadence": "daily" if periodic else "none"}}]
    if feature == "scheduled-task":
        return [{"id": cid + "-act", "label": "Schedule it",
                 "icon": "alarm", "style": "primary",
                 "kind": "tool", "slug": "schedule_task", "prompt": act,
                 "options": {"title": title, "brief": act,
                             "schedule": "daily" if periodic else "weekly"}}]
    if feature == "watcher":
        m = re.search(r"[\w.+-]+@[\w.-]+|\b(?:[\w-]+\.)+[a-z]{2,}\b", title + " " + act)
        if m:
            return [{"id": cid + "-act", "label": "Create watcher",
                     "icon": "eye", "style": "primary",
                     "kind": "tool", "slug": "watch_sender", "prompt": act,
                     "options": {"sender": m.group(0).lstrip("@"), "name": title}}]
        # no concrete sender in the evidence -> chat rounds it out instead
    # chat-execution features (vexa-autopilot, a2a, cleanup, bot overlay):
    return [{"id": cid + "-act", "label": "Discuss", "icon": "sparkles",
             "style": "primary", "kind": "chat", "slug": "", "prompt": act}]


def _apply_new_bot_overlay(out, cdir, sdir, prefs, feedback, data_dir):
    options, reasons = suggest_new_bots(cdir, sdir, prefs, feedback, data_dir)
    if reasons:
        why = reasons[0] if len(reasons) == 1 else ", ".join(reasons[:-1]) + " and " + reasons[-1]
        out["description"] = ("Based on %s, a dedicated bot could own that area on its own. "
                              "Pick one or describe your own." % why)
    else:
        out["description"] = ("Give one area of your work its own focused bot, with its own "
                              "scope, tools and schedule. Pick one or describe your own.")
    qs = [dict(q) for q in (out.get("questions") or []) if isinstance(q, dict)]
    role = next((q for q in qs if q.get("id") == "bot_role"), None)
    if role is None:
        role = {"id": "bot_role", "kind": "text", "label": "What should this bot handle?",
                "placeholder": "e.g. Research Scout, Travel Planner", "default": ""}
        qs.insert(0, role)
    suggested = {"id": "bot_suggestion", "kind": "choice", "label": "Suggested for you",
                 "options": options, "default": options[0]}
    qs = [q for q in qs if q.get("id") != "bot_suggestion"]
    idx = qs.index(role)
    qs.insert(idx, suggested)
    out["questions"] = qs
    acts = []
    for a in out.get("actions") or []:
        a = dict(a)
        if a.get("kind", "chat") == "chat" and NEW_BOT_ISOLATION not in str(a.get("prompt") or ""):
            a["prompt"] = (str(a.get("prompt") or "").rstrip() + "\n" + NEW_BOT_ISOLATION).strip()
        acts.append(a)
    out["actions"] = acts
    out["picker_mode"] = "model"
    return out


def _starter_engaged(iid, fb):
    '''True when the user already acted on this starter (action/discuss/delete).

    Engaged starters hide for good: the user has done it once and knows it is
    there — only data-driven cards belong in the feed after that.
    '''
    for ev in fb.get("events") or []:
        if isinstance(ev, dict) and str(ev.get("id") or "") == iid \
                and str(ev.get("action") or "").lower() in ("action", "discuss", "delete"):
            return True
    return False


STARTER_ALWAYS = {"starter:space", "starter:bot"}
MAX_PER_TOPIC = 2  # rendered-feed diversity cap; full pool stays in candidates.json


def build_ideas_snapshot(console_dir=None, state_dir=None, feedback_file=None,
                         now=None):
    '''Build console/ideas.json from starter_ideas.json + live contextual state.

    Shadow bot mail (bot26 / agent mailbox) is never suggested or required.
    '''
    cdir = console_dir or paths.under("console")
    sdir = state_dir or paths.under("state")
    data_dir = os.path.dirname(cdir) if os.path.basename(cdir) == "console" else paths.data_dir()
    fb = load_feedback(feedback_file or feedback_path(cdir))
    deleted = set(fb["deleted"])
    prefs = load_ideas_prefs(ideas_prefs_path(cdir))
    ts_now = _now_iso(now)

    mailboxes_snap = _read_json(os.path.join(cdir, "mailboxes.json"), {})
    connectors = [
        m for m in (mailboxes_snap.get("mailboxes") or [])
        if isinstance(m, dict) and m.get("kind") != "agent"
    ]
    gmail_ok = any(m.get("health") == "ok" for m in connectors)
    gmail_stale = bool(connectors) and not gmail_ok

    meetings_doc = _read_json(os.path.join(sdir, "meetings.json"), {})
    meetings_map = meetings_doc.get("meetings") if isinstance(meetings_doc.get("meetings"), dict) else {}
    latest_meeting = None
    vexa_segs = 0
    for _, m in meetings_map.items():
        if isinstance(m, dict) and isinstance(m.get("recording"), dict):
            cnt = int(m["recording"].get("segment_count") or len(m["recording"].get("segments") or []))
            if cnt > 0:
                vexa_segs += cnt
                latest_meeting = m.get("title") or latest_meeting
    vexa_active = vexa_segs > 0

    flows_snap = _read_json(os.path.join(cdir, "flows.json"), {})
    pdf_pws = flows_snap.get("pdf_passwords") if isinstance(flows_snap.get("pdf_passwords"), list) else []
    has_vault_pws = len(pdf_pws) > 0
    storage_snap = _read_json(os.path.join(cdir, "storage.json"), {})
    storage_scanned = bool(storage_snap.get("entries"))

    # Real recurrence signal (ideas-rework): most frequent sender in the learned
    # feed history. Two or more messages from one sender == a concrete watcher
    # candidate; below that the generic scheduling starters stand down.
    sender_counts = {}
    for card in (_read_json(os.path.join(sdir, "feed.json"), {}).get("feed") or []):
        if isinstance(card, dict):
            s = str((card.get("meta") or {}).get("sender") or "").strip().lower()
            if s:
                sender_counts[s] = sender_counts.get(s, 0) + 1
    recurring_sender, recurring_n = (
        max(sender_counts.items(), key=lambda kv: (kv[1], kv[0]))
        if sender_counts else ("", 0))

    starters = load_starter_ideas(data_dir=data_dir)
    ideas = []
    for item in starters:
        iid = str(item.get("id") or "")
        out = dict(item)
        out.setdefault("audience", "both")
        out.setdefault("configured", False)
        # Apply live contextual overlays for Vexa, Gmail, Vault, Storage
        if iid == "setup:vexa":
            if vexa_active:
                vexa_steps = [
                    (True, "Vexa meeting gateway connected"),
                    (True, "Live transcript verified (%d segments)" % vexa_segs),
                    (False, "Create or join your next meeting"),
                ]
                out.update({
                    "title": "Create a new meeting",
                    "description": "Vexa is connected and ready. Start a meeting with live transcription, or build auto-join & summary workflows.",
                    "configured": True,
                    "status_label": "Active",
                    "steps_md": _steps_md(vexa_steps),
                    "questions": [
                        {"id": "meeting_link", "label": "Meeting title or Google Meet link", "kind": "text", "placeholder": "e.g. Product sync or meet.google.com/...", "default": ""},
                        {"id": "recap_format", "label": "Workflow & recap style", "kind": "choice", "options": ["Action items + summary", "Auto-join + 3-bullet recap", "Explain Vexa capabilities"], "default": "Action items + summary"},
                    ],
                    "actions": [
                        {"id": "vexa-create-meeting", "label": "Create a new meeting", "icon": "video.badge.plus", "style": "primary", "kind": "chat", "prompt": "Create a new meeting with Vexa recording enabled and post a recap to Ideas:"},
                        {"id": "vexa-workflows", "label": "Build Vexa workflows & recap" if not latest_meeting else "Demo recap from latest call", "icon": "play.fill", "style": "secondary", "kind": "chat", "prompt": ("Demo a recap using my latest Vexa recording (%s) and explain what auto-join / summary workflows we can build." % latest_meeting) if latest_meeting else "Explain Vexa capabilities and help me build auto-join and summary workflows."},
                    ],
                })
            else:
                vexa_steps = [
                    (False, "Connect Vexa meeting gateway"),
                    (False, "Record a test Google Meet call"),
                    (False, "Auto-post recaps & action items to Ideas"),
                ]
                out.update({
                    "title": "Set up Vexa meeting recorder",
                    "configured": False,
                    "status_label": _step_status_label(vexa_steps, False),
                    "steps_md": _steps_md(vexa_steps),
                    "questions": [
                        {"id": "join_mode", "label": "How should Vexa join calls?", "kind": "choice", "options": ["Ask me first", "Auto-join calendar links", "Manual link only"], "default": "Ask me first"},
                    ],
                    "actions": [
                        {"id": "vexa-setup", "label": "Set up Vexa recorder", "icon": "sparkles", "style": "primary", "kind": "chat", "prompt": "Set up the Vexa meeting recorder behind the scenes and explain its auto-join & summary workflows:"},
                    ],
                })
        elif iid == "setup:gmail":
            gmail_steps = [
                (gmail_ok, "Connect main Gmail via OAuth"),
                (bool(flows_snap.get("flows")), "Enable background inbox watchers"),
                (gmail_ok, "Surface priority mail in Ideas"),
            ]
            if gmail_ok:
                out.update({
                    "title": "Scan inbox & add a watcher",
                    "description": "Your main Gmail is connected. Pick a topic to watch behind the scenes and surface in Ideas.",
                    "configured": True,
                    "status_label": "Active",
                    "steps_md": _steps_md(gmail_steps),
                    "questions": [{"id": "watch_focus", "label": "What should I watch next?", "kind": "choice", "options": ["Statements & bills", "Receipts & orders", "Meeting invites", "Custom sender"], "default": "Statements & bills"}],
                    "actions": [{"id": "gmail-scan", "label": "Scan inbox & create watcher", "icon": "magnifyingglass", "style": "primary", "kind": "chat", "prompt": "Scan my connected main Gmail and create a background watcher for Ideas:"}],
                })
            else:
                out.update({
                    "title": "Refresh your Gmail connection" if gmail_stale else "Connect your main Gmail",
                    "configured": False,
                    "status_label": _step_status_label(gmail_steps, False),
                    "steps_md": _steps_md(gmail_steps),
                    "questions": [{"id": "watch_focus", "label": "What should I watch first?", "kind": "choice", "options": ["Statements & bills", "Receipts & orders", "Meeting invites", "All of these"], "default": "All of these"}],
                    "actions": [
                        {"id": "gmail-oauth", "label": "Reconnect Gmail in Safari" if gmail_stale else "Connect Gmail in Safari", "icon": "safari", "style": "primary", "kind": "connect_gmail", "prompt": ""},
                        {"id": "gmail-configure", "label": "Configure inbox rules", "icon": "sparkles", "style": "secondary", "kind": "chat", "prompt": "Configure my background Gmail watchers for Ideas:"},
                    ],
                })
        elif iid in ("starter:bot", "starter-new-bot"):
            out = _apply_new_bot_overlay(out, cdir, sdir, prefs, fb, data_dir)
        elif iid == "setup:vault-pdf":
            vault_steps = [
                (True, "Encrypted local Vault ready"),
                (has_vault_pws, "%d PDF password%s saved in Vault" % (len(pdf_pws), "" if len(pdf_pws) == 1 else "s") if has_vault_pws else "Save your first PDF statement password"),
                (has_vault_pws, "Auto-unlock incoming encrypted statements"),
            ]
            out.update({
                "title": "Add a PDF statement password" if has_vault_pws else "Set up PDF Vault passwords",
                "description": ("Vault is active with %d saved password%s. Add another bank or fund statement so encrypted PDFs unlock automatically." % (len(pdf_pws), "" if len(pdf_pws) == 1 else "s")) if has_vault_pws else out["description"],
                "configured": has_vault_pws,
                "status_label": "Active" if has_vault_pws else _step_status_label(vault_steps, False),
                "steps_md": _steps_md(vault_steps),
                "questions": [{"id": "statement_sender", "label": "Which bank or statement?", "kind": "text", "placeholder": "e.g. SBI Mutual Fund, UOB, SCB", "default": ""}],
                "actions": [
                    {"id": "vault-add", "label": "Add PDF password" if has_vault_pws else "Set up PDF Vault", "icon": "key.fill", "style": "primary", "kind": "chat", "prompt": "Help me save an encrypted PDF statement password in Vault:"},
                    {"id": "vault-unlock" if has_vault_pws else "vault-list", "label": "Unlock pending statement" if has_vault_pws else "See how Vault works", "icon": "lock.open.fill" if has_vault_pws else "list.bullet", "style": "secondary", "kind": "chat", "prompt": "Check if any pending encrypted PDF statements can be unlocked with my saved Vault passwords." if has_vault_pws else "Explain how local PDF Vault passwords work (without revealing passwords)."},
                ],
            })
        elif iid == "setup:storage-cleanup":
            cleanup_steps = [(storage_scanned, "Workspace storage scanned"), (False, "Summarize older transcripts"), (False, "Archive stale logs to free space")]
            out["status_label"] = _step_status_label(cleanup_steps, False)
            out["steps_md"] = _steps_md(cleanup_steps)
        # Done-once + real-signal gates (ideas-rework): core starters stay for
        # discovery; every other starter hides after first engagement, and
        # generic ones only surface when real data backs them.
        if iid not in STARTER_ALWAYS:
            if _starter_engaged(iid, fb):
                continue
            if iid == "setup:storage-cleanup" and not storage_scanned:
                continue
            if iid in ("starter:scheduled-task", "starter:recurring-statement"):
                if recurring_n < 2:
                    continue  # no repeated sender to watch yet
                if iid == "starter:scheduled-task":
                    continue  # the concrete recurring-watcher card replaces it
                pretty = recurring_sender.split("@")[-1]
                out.update({
                    "title": "Watch %s?" % pretty,
                    "description": "%d messages from %s already — I can summarize or unlock them automatically on arrival." % (recurring_n, recurring_sender),
                    "configured": False,
                    "status_label": "From your inbox",
                    "reason": "Repeated sender spotted in your feed history (%d messages)." % recurring_n,
                })
                for q in out.get("questions") or []:
                    if q.get("id") == "sender_hint" and not q.get("default"):
                        q["default"] = recurring_sender
            if iid == "starter:web-artifact":
                continue  # no curator-side artifact signal yet; chat ideas cover this
        ideas.append(out)

    # Bot-published ideas (bot_ideas.json, written by `feed.py add-idea`)
    for b in load_bot_ideas(data_dir):
        ideas.append(b)

    filtered = [
        idea for idea in ideas
        if idea["id"] not in deleted and _audience_matches(idea.get("audience"), prefs["focus"])
    ]
    return {
        "generated": ts_now,
        "prefs": prefs,
        "starter_ideas_path": starter_ideas_path(data_dir),
        "ideas": filtered,
    }


# ---- Bot-published ideas (any bot can add an Idea card) ---------------------

BOT_IDEA_LIMITS = {"title": 80, "summary": 200, "why": 240}


def bot_ideas_path(data_dir=None):
    if data_dir:
        return os.path.join(data_dir, "bot_ideas.json")
    return paths.under("bot_ideas.json")


def _slug(text):
    out = re.sub(r"[^a-z0-9]+", "-", str(text or "").lower()).strip("-")
    return out[:48] or "idea"


def _clip(text, n):
    t = " ".join(str(text or "").split())
    return t if len(t) <= n else t[: n - 1].rstrip() + "…"


def load_bot_ideas(data_dir=None):
    raw = _read_json(bot_ideas_path(data_dir), {})
    items = raw.get("ideas") if isinstance(raw.get("ideas"), list) else []
    out = []
    for it in items:
        if isinstance(it, dict) and it.get("id") and it.get("title"):
            row = dict(it)
            row.setdefault("category", "bot")
            row.setdefault("audience", "both")
            row.setdefault("configured", False)
            author = str(row.get("author_bot") or "").strip()
            row["badge"] = author or "Bot Idea"
            row["status_label"] = row.get("status_label") or (("From %s" % author) if author else "Bot Idea")
            out.append(row)
    return out


def _save_bot_ideas(items, data_dir=None):
    _atomic_write(bot_ideas_path(data_dir), {"version": 1, "ideas": items})


def add_bot_idea(spec, data_dir=None):
    """Upsert one bot-published idea (dedupe by id, else by author+title)."""
    title = _clip(spec.get("title"), BOT_IDEA_LIMITS["title"])
    if not title:
        raise ValueError("title is required")
    author = str(spec.get("bot") or spec.get("author_bot") or "").strip()
    audience = str(spec.get("audience") or "both").lower()
    if audience not in ("both", "work", "personal"):
        raise ValueError("audience must be both, work or personal")
    iid = str(spec.get("id") or "").strip() or ("bot:%s:%s" % (_slug(author or "bot"), _slug(title)))
    summary = _clip(spec.get("summary") or spec.get("description"), BOT_IDEA_LIMITS["summary"])
    why = _clip(spec.get("why"), BOT_IDEA_LIMITS["why"])
    steps = spec.get("steps") or []
    if isinstance(steps, str):
        steps = [x.strip(" -[]x") for x in steps.splitlines() if x.strip()]
    action_label = _clip(spec.get("action_label") or "Discuss", 40)
    action_prompt = str(spec.get("action_prompt") or ("Let's discuss '%s'." % title)).strip()
    questions = spec.get("questions") or []
    row = {
        "id": iid,
        "icon": str(spec.get("icon") or "💡"),
        "title": title,
        "description": summary,
        "category": "bot",
        "audience": audience,
        "configured": False,
        "status_label": ("From %s" % author) if author else "Bot Idea",
        "steps_md": _steps_md([(False, str(x)) for x in steps]) if steps else "",
        "questions": [q for q in questions if isinstance(q, dict)],
        "actions": [{"id": "bot-idea-action", "label": action_label, "icon": "sparkles",
                     "style": "primary", "kind": "chat", "prompt": action_prompt}],
        "prompt": action_prompt,
        "why": why,
        "author_bot": author,
        "badge": author or "Bot Idea",
        "updated": _now_iso(),
    }
    items = load_bot_ideas(data_dir)
    kept = []
    replaced = False
    for it in items:
        same = it.get("id") == iid or (
            not spec.get("id") and it.get("title", "").lower() == title.lower()
            and str(it.get("author_bot") or "") == author)
        if same:
            if not replaced:
                row["id"] = it.get("id") or iid
                kept.append(row)
                replaced = True
            continue
        kept.append({k: v for k, v in it.items() if k != "badge"})
    if not replaced:
        kept.append(row)
    _save_bot_ideas([{k: v for k, v in x.items() if k != "badge"} for x in kept], data_dir)
    return row, replaced


def remove_bot_idea(iid, data_dir=None):
    items = load_bot_ideas(data_dir)
    kept = [x for x in items if x.get("id") != iid]
    _save_bot_ideas([{k: v for k, v in x.items() if k != "badge"} for x in kept], data_dir)
    return len(kept) != len(items)


def write_console_snapshots(console_dir=None, state_dir=None, now=None, force=True):
    """Generate and atomically write console/feed.json and console/ideas.json."""
    cdir = console_dir or paths.under("console")
    sdir = state_dir or paths.under("state")
    ppath = ideas_prefs_path(cdir)
    prefs = load_ideas_prefs(ppath)
    fb = load_feedback(feedback_path(cdir))
    # Check if user feedback/prefs changed since last feed.json
    feed_out = console_feed_path(cdir)
    user_dirty = False
    try:
        f_mtime = os.path.getmtime(feed_out)
        for dep in (feedback_path(cdir), ppath, starter_ideas_path(os.path.dirname(cdir) if os.path.basename(cdir) == "console" else None), bot_ideas_path(os.path.dirname(cdir) if os.path.basename(cdir) == "console" else None)):
            if os.path.exists(dep) and os.path.getmtime(dep) > f_mtime:
                user_dirty = True
    except OSError:
        user_dirty = True
    if not force and not user_dirty and not should_run_proactive_refresh(prefs, now=now):
        return _read_json(feed_out, {"generated": _now_iso(now), "items": []}), _read_json(console_ideas_path(cdir), {"generated": _now_iso(now), "ideas": []})
    # Synthesize concise learned prompt and persist prefs metadata
    learned = synthesize_ideas_prompt(prefs, fb)
    prefs["learned_prompt"] = learned
    if not prefs["user_prompt_override"]:
        prefs["page_prompt"] = learned
    prefs["last_proactive_refresh_at"] = _now_iso(now)
    try:
        _atomic_write(ppath, prefs)
    except OSError:
        pass
    feed_doc = build_feed_snapshot(console_dir=cdir, state_dir=sdir, now=now)
    ideas_doc = build_ideas_snapshot(console_dir=cdir, state_dir=sdir, now=now)
    _atomic_write(feed_out, feed_doc)
    _atomic_write(console_ideas_path(cdir), ideas_doc)
    return feed_doc, ideas_doc


def main():
    ap = argparse.ArgumentParser(description="Muse feed & ideas snapshot generator")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p_r = sub.add_parser("refresh", help="write console/feed.json and console/ideas.json")
    p_r.add_argument("--respect-frequency", action="store_true")
    p_a = sub.add_parser("add-idea", help="publish an Idea card (any bot); JSON on stdin or flags")
    p_a.add_argument("--title")
    p_a.add_argument("--summary")
    p_a.add_argument("--bot", help="authoring bot name")
    p_a.add_argument("--audience", choices=["both", "work", "personal"])
    p_a.add_argument("--why")
    p_a.add_argument("--steps", help="steps separated by '|' or newlines")
    p_a.add_argument("--action-label")
    p_a.add_argument("--action-prompt")
    p_a.add_argument("--questions-json")
    p_a.add_argument("--icon")
    p_a.add_argument("--id")
    p_l = sub.add_parser("list-ideas", help="list bot-published ideas")
    p_l.add_argument("--json", action="store_true")
    p_d = sub.add_parser("remove-idea", help="remove a bot-published idea by id")
    p_d.add_argument("id")
    a = ap.parse_args()
    if a.cmd == "refresh":
        feed_doc, ideas_doc = write_console_snapshots(force=not a.respect_frequency)
        print("feed snapshot: %d item(s), %d idea(s)" % (
            len(feed_doc["items"]), len(ideas_doc["ideas"])))
        return 0
    if a.cmd == "add-idea":
        spec = {}
        if not sys.stdin.isatty():
            raw = sys.stdin.read().strip()
            if raw:
                spec.update(json.loads(raw))
        for k in ("title", "summary", "bot", "audience", "why", "steps",
                  "action_label", "action_prompt", "icon", "id"):
            v = getattr(a, k, None)
            if v:
                spec[k] = v
        if a.questions_json:
            spec["questions"] = json.loads(a.questions_json)
        if isinstance(spec.get("steps"), str) and "|" in spec["steps"]:
            spec["steps"] = [x.strip() for x in spec["steps"].split("|") if x.strip()]
        try:
            row, replaced = add_bot_idea(spec)
        except ValueError as e:
            print("error: %s" % e)
            return 2
        write_console_snapshots(force=True)
        print("%s idea %s" % ("updated" if replaced else "published", row["id"]))
        return 0
    if a.cmd == "list-ideas":
        rows = load_bot_ideas()
        if a.json:
            print(json.dumps(rows, indent=1, ensure_ascii=False))
        else:
            for r in rows:
                print("%s\t%s\t%s\t%s" % (r["id"], r.get("author_bot") or "-",
                                              r.get("audience") or "both", r["title"]))
        return 0
    if a.cmd == "remove-idea":
        gone = remove_bot_idea(a.id)
        write_console_snapshots(force=True)
        print("removed %s" % a.id if gone else "not found %s" % a.id)
        return 0 if gone else 1
    return 1


if __name__ == "__main__":
    sys.exit(main())

