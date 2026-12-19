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
import os
import sys
from datetime import datetime, timezone

import paths

MAX_FEED = 5
HARD_MAX = 6          # absolute ceiling, whatever asks for more
STUB_IMPORTANCE = 0.5
MAX_CONSOLE_FEED = 12

_SHADOW_MARKERS = ("mazinbot26", "bot26", "v2-probe", "wf v2 gmail-only probe")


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


def _is_shadow_noise(*texts):
    joined = " ".join(str(t or "") for t in texts).lower()
    return any(m in joined for m in _SHADOW_MARKERS)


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
    if act not in ("heart", "unheart", "delete", "discuss"):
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
            scores[topic] = scores.get(topic, 0.0) + 0.5
        elif act == "unheart":
            scores[topic] = scores.get(topic, 0.0) - 0.5
        elif act == "delete":
            scores[topic] = scores.get(topic, 0.0) - 1.5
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
        if _is_shadow_noise(cid, title, sender):
            continue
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

    # 3. Needs-password / actionable captures (state/capture_pending.json)
    cap_doc = _read_json(os.path.join(sdir, "capture_pending.json"), {})
    cap_pending = cap_doc.get("pending") if isinstance(cap_doc.get("pending"), dict) else {}
    for mid, entry in cap_pending.items():
        if not isinstance(entry, dict):
            continue
        subj = str(entry.get("orig_subject") or entry.get("subject") or "Encrypted attachment")
        sender = str(entry.get("orig_from") or entry.get("from") or "")
        if _is_shadow_noise(subj, sender):
            continue
        names = [str(n) for n in (entry.get("enc_names") or []) if n]
        cid = "capture:%s" % mid
        body = "Waiting for a PDF password to unlock %s." % (
            ", ".join(names) if names else "an encrypted attachment")
        items_by_id[cid] = {
            "id": cid,
            "icon": "🔐",
            "title": "Password needed: %s" % subj,
            "body": body,
            "bullets": ["From: %s" % sender] if sender else [],
            "reason": "An encrypted PDF arrived and no matching password was found in your Vault yet.",
            "timestamp": str(entry.get("asked_at") or ts_now),
            "kind": "capture",
            "topic": "finance",
            "importance": 0.9,
            "discuss_prompt": (
                "I want to unlock the encrypted attachment for \"%s\" (capture id: %s). "
                "Ask me for the password and save it in my Vault so future statements unlock automatically."
            ) % (subj, mid),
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
        enriched = dict(item)
        enriched["hearted"] = cid in hearted
        enriched["importance"] = round(adj_imp, 4)
        result.append(enriched)

    result.sort(key=lambda x: (-x["importance"], str(x.get("timestamp") or ""), x["id"]))
    return {
        "generated": ts_now,
        "items": result[:MAX_CONSOLE_FEED],
    }


# ---- Muse-style Ideas snapshot builder (tools + proactive workflows) -------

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


def build_ideas_snapshot(console_dir=None, state_dir=None, feedback_file=None,
                         now=None):
    '''Build console/ideas.json: structured tool setups, checklists, questions & actions.

    Shadow bot mail (bot26 / agent mailbox) is never suggested or required.
    '''
    cdir = console_dir or paths.under("console")
    sdir = state_dir or paths.under("state")
    fb = load_feedback(feedback_file or feedback_path(cdir))
    deleted = set(fb["deleted"])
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

    ideas = []

    # 1. Vexa Meeting Recorder (contextual: if active -> Create a new meeting)
    if vexa_active:
        vexa_steps = [
            (True, "Vexa meeting gateway connected"),
            (True, "Live transcript verified (%d segments)" % vexa_segs),
            (False, "Create or join your next meeting"),
        ]
        ideas.append({
            "id": "setup:vexa",
            "icon": "🎙️",
            "title": "Create a new meeting",
            "description": "Vexa is connected and ready. Start or schedule a meeting with live transcription and automatic Feed recaps.",
            "category": "meetings",
            "configured": True,
            "status_label": "Active",
            "steps_md": _steps_md(vexa_steps),
            "questions": [
                {
                    "id": "meeting_link",
                    "label": "Meeting title or Google Meet link",
                    "kind": "text",
                    "placeholder": "e.g. Product sync or meet.google.com/...",
                    "default": "",
                },
                {
                    "id": "recap_format",
                    "label": "Feed recap style",
                    "kind": "choice",
                    "options": ["Action items + summary", "3-bullet recap", "Transcript link"],
                    "default": "Action items + summary",
                },
            ],
            "actions": [
                {
                    "id": "vexa-create-meeting",
                    "label": "Create a new meeting",
                    "icon": "video.badge.plus",
                    "style": "primary",
                    "kind": "chat",
                    "prompt": "Create a new meeting with Vexa recording enabled and post a recap to my Feed:",
                },
                {
                    "id": "vexa-demo",
                    "label": "Demo recap from latest call" if latest_meeting else "Check Vexa status",
                    "icon": "play.fill",
                    "style": "secondary",
                    "kind": "chat",
                    "prompt": (
                        "Demo a Feed recap using my latest Vexa recording (%s)." % latest_meeting
                        if latest_meeting else
                        "Check Vexa gateway status and show recent recordings."
                    ),
                },
            ],
            "prompt": "Create a new meeting with Vexa recording.",
        })
    else:
        vexa_steps = [
            (False, "Connect Vexa meeting gateway"),
            (False, "Record a test Google Meet call"),
            (False, "Auto-post recaps & action items to Feed"),
        ]
        ideas.append({
            "id": "setup:vexa",
            "icon": "🎙️",
            "title": "Set up Vexa meeting recorder",
            "description": "Connect Vexa behind the scenes to join Google Meet calls, capture transcripts, and post recaps to your Feed.",
            "category": "setup",
            "configured": False,
            "status_label": _step_status_label(vexa_steps, False),
            "steps_md": _steps_md(vexa_steps),
            "questions": [
                {
                    "id": "join_mode",
                    "label": "How should Vexa join calls?",
                    "kind": "choice",
                    "options": ["Ask me first", "Auto-join calendar links", "Manual link only"],
                    "default": "Ask me first",
                },
            ],
            "actions": [
                {
                    "id": "vexa-setup",
                    "label": "Set up Vexa recorder",
                    "icon": "sparkles",
                    "style": "primary",
                    "kind": "chat",
                    "prompt": "Set up the Vexa meeting recorder behind the scenes:",
                },
            ],
            "prompt": "Set up Vexa meeting recorder.",
        })

    # 2. Main Gmail connection (contextual: connected -> scan/track; not connected -> Connect Gmail)
    gmail_steps = [
        (gmail_ok, "Connect main Gmail via OAuth"),
        (bool(flows_snap.get("flows")), "Enable background inbox watchers"),
        (gmail_ok, "Surface priority mail in Feed"),
    ]
    if gmail_ok:
        ideas.append({
            "id": "setup:gmail",
            "icon": "✉️",
            "title": "Scan inbox & add a watcher",
            "description": "Your main Gmail is connected. Pick a topic to watch behind the scenes and surface in your Feed.",
            "category": "inbox",
            "configured": True,
            "status_label": "Active",
            "steps_md": _steps_md(gmail_steps),
            "questions": [
                {
                    "id": "watch_focus",
                    "label": "What should I watch next?",
                    "kind": "choice",
                    "options": ["Statements & bills", "Receipts & orders", "Meeting invites", "Custom sender"],
                    "default": "Statements & bills",
                },
            ],
            "actions": [
                {
                    "id": "gmail-scan",
                    "label": "Scan inbox & create watcher",
                    "icon": "magnifyingglass",
                    "style": "primary",
                    "kind": "chat",
                    "prompt": "Scan my connected main Gmail and create a background watcher for my Feed:",
                },
            ],
            "prompt": "Scan my Gmail and create a background watcher.",
        })
    else:
        ideas.append({
            "id": "setup:gmail",
            "icon": "✉️",
            "title": "Refresh your Gmail connection" if gmail_stale else "Connect your main Gmail",
            "description": "Connect your main Gmail account so Hermes can watch for statements, receipts, and invites behind the scenes.",
            "category": "setup",
            "configured": False,
            "status_label": _step_status_label(gmail_steps, False),
            "steps_md": _steps_md(gmail_steps),
            "questions": [
                {
                    "id": "watch_focus",
                    "label": "What should I watch first?",
                    "kind": "choice",
                    "options": ["Statements & bills", "Receipts & orders", "Meeting invites", "All of these"],
                    "default": "All of these",
                },
            ],
            "actions": [
                {
                    "id": "gmail-oauth",
                    "label": "Reconnect Gmail in Safari" if gmail_stale else "Connect Gmail in Safari",
                    "icon": "safari",
                    "style": "primary",
                    "kind": "connect_gmail",
                    "prompt": "",
                },
                {
                    "id": "gmail-configure",
                    "label": "Configure inbox rules",
                    "icon": "sparkles",
                    "style": "secondary",
                    "kind": "chat",
                    "prompt": "Configure my background Gmail watchers for my Feed:",
                },
            ],
            "prompt": "Connect my main Gmail and configure background inbox watchers.",
        })

    # 3. Vault PDF passwords (contextual: active -> Add PDF password / unlock; empty -> Set up Vault)
    vault_steps = [
        (True, "Encrypted local Vault ready"),
        (has_vault_pws, "%d PDF password%s saved in Vault" % (len(pdf_pws), "" if len(pdf_pws) == 1 else "s") if has_vault_pws else "Save your first PDF statement password"),
        (has_vault_pws, "Auto-unlock incoming encrypted statements"),
    ]
    ideas.append({
        "id": "setup:vault-pdf",
        "icon": "🔐",
        "title": "Add a PDF statement password" if has_vault_pws else "Set up PDF Vault passwords",
        "description": (
            "Vault is active with %d saved password%s. Add another bank or fund statement so encrypted PDFs unlock automatically." % (
                len(pdf_pws), "" if len(pdf_pws) == 1 else "s")
            if has_vault_pws else
            "Save passwords for encrypted bank or mutual fund PDFs in your local Vault so Hermes unlocks and files them automatically."
        ),
        "category": "setup",
        "configured": has_vault_pws,
        "status_label": "Active" if has_vault_pws else _step_status_label(vault_steps, False),
        "steps_md": _steps_md(vault_steps),
        "questions": [
            {
                "id": "statement_sender",
                "label": "Which bank or statement?",
                "kind": "text",
                "placeholder": "e.g. SBI Mutual Fund, UOB, SCB",
                "default": "",
            },
        ],
        "actions": [
            {
                "id": "vault-add",
                "label": "Add PDF password" if has_vault_pws else "Set up PDF Vault",
                "icon": "key.fill",
                "style": "primary",
                "kind": "chat",
                "prompt": "Help me save an encrypted PDF statement password in Vault:",
            },
            {
                "id": "vault-unlock" if has_vault_pws else "vault-list",
                "label": "Unlock pending statement" if has_vault_pws else "See how Vault works",
                "icon": "lock.open.fill" if has_vault_pws else "list.bullet",
                "style": "secondary",
                "kind": "chat",
                "prompt": (
                    "Check if any pending encrypted PDF statements can be unlocked with my saved Vault passwords."
                    if has_vault_pws else
                    "Explain how local PDF Vault passwords work and list any saved rules (without revealing passwords)."
                ),
            },
        ],
        "prompt": "Manage my encrypted PDF passwords in Vault.",
    })

    # 4. Proactive inbox ideas from console/suggestions.json (filtering shadow mail)
    sugg_doc = _read_json(os.path.join(cdir, "suggestions.json"), {})
    sugg_icons = {
        "finance": "🏦",
        "shopping": "📦",
        "travel": "✈️",
        "meetings": "📅",
        "newsletters": "📰",
    }
    for s in sugg_doc.get("suggestions") or []:
        if not isinstance(s, dict):
            continue
        sid = str(s.get("id") or "").strip()
        title = str(s.get("title") or "").strip()
        if not sid or not title:
            continue
        examples = [
            ex for ex in (s.get("examples") or [])
            if isinstance(ex, dict) and not _is_shadow_noise(ex.get("sender"), ex.get("subject"))
        ]
        if (s.get("examples") or []) and not examples:
            continue
        sample_subj = str(examples[0].get("subject") or "") if examples else ""
        tracked = bool(s.get("trackedFlows"))
        s_steps = [
            (True, "Detected matching mail in inbox"),
            (tracked, "Background watcher active" if tracked else "Enable background watcher"),
            (False, "Post clean summaries to Feed"),
        ]
        desc = (
            "Spotted mail like \"%s\". Watch for these behind the scenes and surface clean summaries in your Feed."
            % (sample_subj[:68] + ("..." if len(sample_subj) > 68 else ""))
            if sample_subj else
            "Watch for %s behind the scenes and surface what matters in your Feed." % title.lower()
        )
        ideas.append({
            "id": "idea:%s" % sid,
            "icon": sugg_icons.get(sid, "💡"),
            "title": "Track %s automatically" % title,
            "description": desc,
            "category": "inbox",
            "configured": tracked,
            "status_label": _step_status_label(s_steps, tracked),
            "steps_md": _steps_md(s_steps),
            "questions": [
                {
                    "id": "delivery",
                    "label": "How should Hermes handle matches?",
                    "kind": "choice",
                    "options": ["Summary in Feed", "Save PDF + Feed", "Notify immediately"],
                    "default": "Summary in Feed",
                },
            ],
            "actions": [
                {
                    "id": "track-%s" % sid,
                    "label": "Update watcher" if tracked else "Turn on watcher",
                    "icon": "sparkles",
                    "style": "primary",
                    "kind": "chat",
                    "prompt": "Set up background tracking for %s:" % title,
                },
                {
                    "id": "preview-%s" % sid,
                    "label": "Preview recent matches",
                    "icon": "doc.text.magnifyingglass",
                    "style": "secondary",
                    "kind": "chat",
                    "prompt": "Show me recent %s emails you found and how a Feed post would look." % title.lower(),
                },
            ],
            "prompt": str(s.get("prompt") or ("Track %s in the background." % title)),
        })

    # 5. Storage & transcript cleanup (native console action + checklist)
    cleanup_steps = [
        (storage_scanned, "Workspace storage scanned"),
        (False, "Summarize older transcripts"),
        (False, "Archive stale logs to free space"),
    ]
    ideas.append({
        "id": "setup:storage-cleanup",
        "icon": "🧹",
        "title": "Summarize old transcripts & tidy storage",
        "description": "Compress older meeting transcripts and workflow logs into crisp summaries to keep your workspace lean.",
        "category": "maintenance",
        "configured": False,
        "status_label": _step_status_label(cleanup_steps, False),
        "steps_md": _steps_md(cleanup_steps),
        "questions": [
            {
                "id": "cleanup_mode",
                "label": "How aggressive should cleanup be?",
                "kind": "choice",
                "options": ["Preview only (safe)", "Summarize & keep originals", "Summarize & archive"],
                "default": "Preview only (safe)",
            },
        ],
        "actions": [
            {
                "id": "queue-cleanup",
                "label": "Queue background cleanup",
                "icon": "bolt.fill",
                "style": "primary",
                "kind": "console_action",
                "slug": "summarize-transcripts",
                "prompt": "",
            },
            {
                "id": "review-storage",
                "label": "Review with Hermes",
                "icon": "bubble.left",
                "style": "secondary",
                "kind": "chat",
                "prompt": "Review my workspace storage and old transcripts:",
            },
        ],
        "prompt": "Review my workspace storage and old transcripts.",
    })

    filtered = [idea for idea in ideas if idea["id"] not in deleted]
    return {
        "generated": ts_now,
        "ideas": filtered,
    }


def write_console_snapshots(console_dir=None, state_dir=None, now=None):
    """Generate and atomically write console/feed.json and console/ideas.json."""
    cdir = console_dir or paths.under("console")
    sdir = state_dir or paths.under("state")
    feed_doc = build_feed_snapshot(console_dir=cdir, state_dir=sdir, now=now)
    ideas_doc = build_ideas_snapshot(console_dir=cdir, state_dir=sdir, now=now)
    _atomic_write(console_feed_path(cdir), feed_doc)
    _atomic_write(console_ideas_path(cdir), ideas_doc)
    return feed_doc, ideas_doc


def main():
    ap = argparse.ArgumentParser(description="Muse feed & ideas snapshot generator")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("refresh", help="write console/feed.json and console/ideas.json")
    a = ap.parse_args()
    if a.cmd == "refresh":
        feed_doc, ideas_doc = write_console_snapshots()
        print("feed snapshot: %d item(s), %d idea(s)" % (
            len(feed_doc["items"]), len(ideas_doc["ideas"])))
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())

