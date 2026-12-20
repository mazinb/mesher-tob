#!/usr/bin/env python3
"""total-sift idea composer (plan: ideas-total-sift S1).

The personalized Ideas source: mines the FULL user history (no 21d window)
for what the user actually does, then composes forward-looking Ideas cards
with the local brain (GLM; the PCC curation path replaces this call later
without changing the contract):

  pattern   - repeated user asks (decayed), -> automation ideas      x1.0
  done      - finished work clusters -> follow-on ideas              x1.2
  affinity  - hearted/discussed/acted topics (strongest)             x2.0
  untried   - app features never interacted with, matched to history x1.5

Output cards carry kind "idea", a feature tag and an action prompt; the
feed snapshot (feed.build_feed_snapshot) merges them and suppresses the
old chat status cards (ask/commitment/stalled) whenever sift cards exist
-- status cards are retired in favor of next-step ideas.

The brain call is best-effort: any failure keeps deterministic heuristic
cards, so the chain never breaks (mirrors chat_ideas.refine).

Usage:
  idea_sift.py run   [--dry-run]   # mine + compose -> state/idea_sift.json
  idea_sift.py print               # mine + compose, print cards, no write
"""
import argparse
import json
import os
import re
import sqlite3
import sys
import time
import urllib.request
from collections import Counter
from datetime import datetime, timezone

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import paths  # noqa: E402

DAY = 86400.0
HALFLIFE = 30 * DAY            # topic decay; floor keeps old themes alive
FLOOR = 0.25
CARD_RANGE = (5, 10)           # composer decides inside this band; no fixed cap
ROTATE_SEEN = 2                # seen >= N without engagement -> rotation candidate
ROTATE_CYCLES = 3              # live this many cycles unseen -> rotate anyway
IMPORTANCE = 0.78              # above chat (<=0.8 ceiling, base 0.55), <meeting 0.86
CARD_MAX = {"title": 60, "body": 140, "evidence": 90}

FEATURES = ("scheduled-task", "bot", "space", "web-artifact", "a2a",
            "vexa-autopilot", "watcher", "cleanup")
FEATURE_ICON = {               # varied icons; the app renders what we send
    "scheduled-task": "⏰", "bot": "🤖", "space": "🗂️", "web-artifact": "📊",
    "a2a": "🔗", "vexa-autopilot": "🎙️", "watcher": "👀", "cleanup": "🧹",
}
FEATURE_PAT = {
    "scheduled-task": r"scheduled|cron|every morning|daily|remind me|timer|each day",
    "bot": r"\bbot\b|agent|watch|monitor",
    "space": r"space|workspace|project notes|per.project",
    "web-artifact": r"html|dashboard|chart|visual|page",
    "a2a": r"a2a|agent.to.agent|message .{0,6}agent",
    "vexa-autopilot": r"meeting|recap|transcript|vexa",
    "watcher": r"statement|invoice|bill|bank|sender|inbox",
    "cleanup": r"storage|logs|archive|disk|cleanup",
}
ASK_VERBS = ("check", "deploy", "restart", "status", "backup", "summary",
             "summarize", "report", "price", "track", "monitor")
DONE_RX = re.compile(r"\b(done|shipped|pushed|merged|deployed|created|fixed)\b", re.I)

SYSTEM_PROMPT = (
    "You compose Ideas cards for the user's personal-assistant app. "
    "Output ONLY a JSON array, no markdown, no prose.")

COMPOSER_PROMPT = """Turn this usage evidence into Ideas cards about what the user could DO NEXT in the app.

Evidence (real, mined from the user's own history):
untried features: %(untried)s
repeated asks: %(asks)s
finished work: %(done)s
engaged topics (hearted/acted cards in the app): %(affinity)s
trajectory themes: %(terms)s

Cards the user has seen recently — do NOT repeat these ideas or titles:
%(live)s
Engaged suggestions (the user acted on these — they liked the direction):
%(double)s

Card count: between %(nmin)d and %(nmax)d. Decide based on the evidence: as
many distinct cards as the evidence genuinely supports, no filler — when the
evidence for a new distinct card runs out, stop.

Required mix (flex by one when evidence is thin):
- mostly tactical: automate or follow up on the repeated asks / finished work.
- at least 1 proactive: things the user has NOT asked for — one step ahead of
  the trajectory; the evidence line says why they will want it.
- at least 1 ambitious: combine two capabilities into one new workflow that
  visibly saves time.
- If engagement directions are listed, at least 2 cards must be follow-ons
  that go DEEPER along those directions (next step, not a rerun).
- At least 2 cards must be outside the top affinity topics (variety).
- Anything periodic (digests, reports, monitoring summaries) is ONE space card
  whose UI is a generated web page that regenerates on a cadence — never a
  scheduled-task + web-artifact pair, never a bare web page without a space.

Rules:
- Forward-looking only; NEVER status cards. Ban in titles: done, complete, built, running, pending, stuck.
- Name the app capability that delivers each card (one of: %(features)s).
- Every card cites evidence. No two cards share a feature tag unless one is an engagement follow-on.

Return a JSON array of the card objects:
[{"title": <=8 words, "kind": "tactical"|"proactive"|"ambitious", "feature": tag, "body": <=140 chars, "evidence": <=80 chars quoting the evidence, "action": imperative prompt for the in-app chat to run it}]"""

STOP = set("""the a an and or of to in on for with is are was were be been it its
this that i you he she we they my your me him her them us our at as by from not
no yes ok okay do did can could will would should just so if then than when what
how why who which there here about into over under again more most some any all
one two three new now get got have has had up down out off""".split())


def _now_iso(now=None):
    return datetime.fromtimestamp(now if now is not None else time.time(),
                                  timezone.utc).isoformat(timespec="seconds")


def _decay(ts, now):
    age = max(now - ts, 0)
    return max(FLOOR, 0.5 ** (age / HALFLIFE))


def _clip(text, n):
    t = " ".join(str(text or "").split())
    return t if len(t) <= n else t[:n - 1].rstrip() + "…"


def _words(text):
    return [w for w in re.findall(r"[a-z0-9][a-z0-9_.-]{2,}", (text or "").lower())
            if w not in STOP and not w.isdigit()]


def sift_db():
    return os.environ.get("GMAIL_WF_SIFT_DB", "") or os.path.join(
        os.path.expanduser("~"), ".hermes", "state.db")


def history_rows(db_path=None):
    con = sqlite3.connect("file:%s?mode=ro" % (db_path or sift_db()), uri=True)
    try:
        return con.execute(
            "SELECT s.id, s.source, m.role, m.content, m.timestamp FROM messages m"
            " JOIN sessions s ON s.id = m.session_id"
            " WHERE s.source IN ('telegram','local','tui','cli')"
            " AND m.role IN ('user','assistant') AND m.active = 1"
            " ORDER BY m.timestamp, m.id").fetchall()
    finally:
        con.close()


def mine(rows, now, feedback=None):
    """Pure evidence miner: rows -> evidence dict (see module docstring)."""
    feedback = feedback if feedback is not None else _feedback()
    affinities, interacted = {}, set()
    for ev in feedback.get("events") or []:
        act = str(ev.get("action") or "")
        w = {"heart": 1.0, "action": 1.25, "discuss": 0.75}.get(act, 0)
        if w:
            topic = str(ev.get("topic") or ev.get("kind") or "").lower()
            affinities[topic] = affinities.get(topic, 0.0) + w
        interacted.add(str(ev.get("id") or ""))

    asks, done, terms, bigrams = [], [], Counter(), Counter()
    for sid, src, role, text, ts in rows:
        ts = ts if isinstance(ts, (int, float)) else 0
        ws = _words(text)
        if role == "user":
            for w in ws:
                terms[w] += _decay(ts, now)
            for a, b in zip(ws, ws[1:]):
                bigrams["%s %s" % (a, b)] += _decay(ts, now)
            for verb in ASK_VERBS:
                if re.search(r"\b%s" % verb, text or "", re.I):
                    asks.append((verb, _decay(ts, now), ts, text))
        elif DONE_RX.search(text or ""):
            done.append((ts, text))

    patterns = Counter()
    for verb, decayed, _ts, text in asks:
        patterns[verb] += decayed
    asked = [{"verb": v, "score": round(s, 2),
              "object": _object_for(v, bigrams)}
             for v, s in patterns.most_common(3) if s >= 0.6]

    done_items, seen = [], []
    for ts, text in sorted(done, key=lambda x: -x[0])[:14]:
        first = re.split(r"[\n:]", text or "", maxsplit=1)[0]
        toks = [w for w in _words(first) if not re.fullmatch(r"[0-9a-f]{7,}", w)][:3]
        if not toks or any(len(set(toks) & set(p)) and len(set(toks) | set(p)) <= 3
                           for p in seen):
            continue
        seen.append(toks)
        done_items.append({
            "theme": " ".join(toks[:2])[:40],
            "day": datetime.fromtimestamp(ts, timezone.utc).strftime("%b %d")
            if ts else "?",
            "snip": _clip(text, 110)})

    hist = " ".join(str(r[3] or "") for r in rows[-500:] if r[2] == "user").lower()
    untried = []
    idea_meta = _idea_meta()
    for fid, pat in FEATURE_PAT.items():
        iid = "starter:%s" % ("recurring-statement" if fid == "watcher"
                              else "storage-cleanup" if fid == "cleanup"
                              else "vexa" if fid == "vexa-autopilot" else fid)
        if str(iid) in interacted or any(str(k).endswith(":%s" % fid)
                                         for k in interacted):
            continue
        m = re.search(pat, hist)
        if m or fid in ("scheduled-task", "bot"):
            untried.append({"feature": fid, "matched": m.group(0) if m else "",
                            "title": str(idea_meta.get(iid, {}).get("title") or fid)})

    aff_items = [{"topic": t, "score": round(s, 2)}
                 for t, s in sorted(affinities.items(), key=lambda kv: -kv[1])
                 if s >= 0.75 and t not in ("starter", "setup", "chats")][:4]
    return {"asks": asked, "done": done_items[:4], "untried": untried[:5],
            "affinity": aff_items,
            "top_terms": [w for w, _ in terms.most_common(6)]}


def _object_for(verb, bigrams):
    best = max(((v, k) for k, v in bigrams.items() if k.startswith(verb + " ")),
               default=(0, ""))
    return best[1].split(" ", 1)[1] if best[1] else ""


def _feedback():
    doc = _read_json(paths.under("console", "feed_feedback.json"), {})
    return doc if isinstance(doc, dict) else {}


def _idea_meta():
    doc = _read_json(paths.under("console", "ideas.json"), {})
    return {i.get("id"): i for i in doc.get("ideas", []) if isinstance(i, dict)}


def _read_json(path, default):
    try:
        with open(path) as f:
            doc = json.load(f)
        if isinstance(doc, type(default)):
            return doc
    except (FileNotFoundError, ValueError, OSError):
        pass
    return default


# ---- brain compose (GLM now, PCC later; identical contract) -----------------

def brain_env():
    url = os.environ.get("HERMES_CHAT_BRAIN_URL",
                         "http://127.0.0.1:8888/v1/chat/completions").strip()
    model = os.environ.get("HERMES_CHAT_BRAIN_MODEL", "glm").strip() or "glm"
    return url, model


def composer_user_prompt(ev, n=None, live=None):
    """live: [(title, status)] of the cards currently in the feed."""
    live = live or []
    return COMPOSER_PROMPT % {
        "nmin": CARD_RANGE[0], "nmax": CARD_RANGE[1],
        "untried": ", ".join("%s (%s)" % (u["feature"], u["matched"] or "core")
                             for u in ev["untried"]) or "none",
        "asks": "; ".join("%s %s x%s" % (a["verb"], a["object"], a["score"])
                          for a in ev["asks"]) or "none",
        "done": "; ".join("%s (%s)" % (d["theme"], d["day"]) for d in ev["done"]) or "none",
        "affinity": "; ".join("%s x%s" % (a["topic"], a["score"])
                              for a in ev["affinity"]) or "none",
        "terms": ", ".join(ev.get("top_terms") or []) or "none",
        "features": "|".join(FEATURES),
        "live": "; ".join("%s [%s]" % (t, s) for t, s in live[:12]) or "none",
        "double": "; ".join("%s (%s)" % (d["title"], d["feature"])
                            for d in ev.get("double_down") or []) or "none",
    }


def compose(evidence, url=None, model=None, timeout=25, live=None):
    """One best-effort brain call; returns validated cards or []."""
    url, model = url or brain_env()[0], model or brain_env()[1]
    payload = json.dumps({
        "model": model,
        "messages": [{"role": "system", "content": SYSTEM_PROMPT},
                     {"role": "user", "content": composer_user_prompt(evidence, live=live)}],
        "max_tokens": 1200,
        "chat_template_kwargs": {"thinking": False},
    }).encode()
    req = urllib.request.Request(url, data=payload,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        doc = json.loads(resp.read().decode("utf-8", "replace"))
    text = doc["choices"][0]["message"]["content"]
    return parse_cards(text, evidence)


def parse_cards(text, evidence, live_slugs=None):
    """Tolerant JSON-array extraction + validation -> card dicts.

    Accepts anywhere inside CARD_RANGE; dedupes by title slug (the card
    identity), and drops cards whose slug is already live.
    """
    start, end = text.find("["), text.rfind("]")
    if start < 0 or end <= start:
        raise ValueError("no JSON array in brain reply")
    items = json.loads(re.sub(r",\s*([\]}])", r"\1", text[start:end + 1]))
    out, seen = [], set()
    live_slugs = set(live_slugs or ())
    for it in items if isinstance(items, list) else []:
        if not isinstance(it, dict):
            continue
        feature = str(it.get("feature") or "").strip()
        title = _clip(it.get("title"), CARD_MAX["title"])
        slug = card_slug(title)
        if not title or feature not in FEATURES or slug in seen or slug in live_slugs:
            continue
        seen.add(slug)
        out.append({
            "title": title,
            "kind": str(it.get("kind") or "") in ("tactical", "proactive",
                                                  "ambitious")
            and str(it.get("kind")) or "",
            "body": _clip(it.get("body"), CARD_MAX["body"]),
            "feature": feature,
            "evidence": _clip(it.get("evidence"), CARD_MAX["evidence"]),
            "action": _clip(it.get("action") or ("Let's set up %s." % feature), 200),
        })
        if len(out) >= CARD_RANGE[1]:
            break
    if not out:
        raise ValueError("no valid cards after parse")
    return out


# ---- deterministic fallback (also the shape of the final cards) -------------

def fallback_cards(evidence):
    cards = []
    for a in evidence["affinity"][:2]:
        cards.append(_card(
            "Deepen %s with a dedicated watcher" % a["topic"],
            "You engaged with %s cards repeatedly; let the app own it end to end."
            % a["topic"], "watcher" if a["topic"] != "meetings" else "vexa-autopilot",
            "engagement x%s" % a["score"],
            "Set up a background %s watcher and report to Ideas." % a["topic"]))
    for d in evidence["done"][:2]:
        cards.append(_card(
            "Give '%s' a follow-on" % d["theme"],
            "You finished this on %s; schedule its monitoring or next step." % d["day"],
            "scheduled-task", "finished %s: %s" % (d["day"], d["snip"]),
            "Schedule a follow-up for '%s' and report here." % d["theme"]))
    for u in evidence["untried"][:2]:
        base = "You keep doing this in chat; the app can own it."
        cards.append(_card("Try %s" % u["feature"], base, u["feature"],
                           u["matched"] or "never used",
                           "Set up %s for my most repeated request." % u["feature"]))
    for a in evidence["asks"][:1]:
        label = "%s %s" % (a["verb"], a["object"]) if a["object"] else a["verb"]
        cards.append(_card("Automate '%s'" % label,
                           "Recurring ask in your chats; make it hands-free.",
                           "scheduled-task", "asked repeatedly (x%s)" % a["score"],
                           "Automate my repeated '%s' requests." % label))
    return cards[:CARD_RANGE[1]]


def _card(title, body, feature, evidence, action):
    return {"title": _clip(title, CARD_MAX["title"]),
            "body": _clip(body, CARD_MAX["body"]), "feature": feature,
            "evidence": _clip(evidence, CARD_MAX["evidence"]),
            "action": _clip(action, 200)}


def card_slug(title):
    """Content-addressed card id: the idea, not the feature tag."""
    return re.sub(r"[^a-z0-9]+", "-", str(title or "").lower()).strip("-")[:48] or "idea"


def to_feed_cards(cards, now=None):
    """App-visible shape, merged by feed.build_feed_snapshot (kind idea)."""
    out, seen = [], set()
    for c in cards:
        cid = "sift:%s" % card_slug(c.get("title"))
        if cid in seen:
            continue
        seen.add(cid)
        out.append({
            "id": cid, "kind": "idea", "topic": str(c.get("feature") or "sift"),
            "icon": FEATURE_ICON.get(str(c.get("feature") or ""), "💡"),
            "title": str(c.get("title") or ""), "body": str(c.get("body") or ""),
            "reason": "From how you actually work: %s" % c.get("evidence", ""),
            "timestamp": _now_iso(now), "importance": IMPORTANCE,
            "sift": True, "feature": c.get("feature"),
            "sift_kind": c.get("kind") or "",
            "evidence": c.get("evidence", ""),
            "discuss_prompt": str(c.get("action") or ""),
        })
    return out


def store_path():
    return paths.under("state", "idea_sift.json")


def _feedback_counts():
    """Per-id (seen, engaged) counts from the feed feedback events."""
    seen, engaged = {}, set()
    for ev in (_feedback().get("events") or []):
        if not isinstance(ev, dict):
            continue
        iid = str(ev.get("id") or "")
        act = str(ev.get("action") or "").lower()
        if act == "seen":
            seen[iid] = seen.get(iid, 0) + 1
        elif act in ("heart", "discuss", "action"):
            engaged.add(iid)
    return seen, engaged


def _since(rows, cursor):
    """Rows after the last occurrence of the stored cursor value.

    Timestamps are whatever the history db stores (epoch floats in tests,
    'YYYYMMDD_hhmmss_hash' strings live); compare as given, in sort order.
    """
    if cursor is None:
        return rows
    idx = -1
    for i, r in enumerate(rows):
        if r[0] == cursor or str(r[0]) == str(cursor):
            idx = i
    return rows[idx + 1:] if idx >= 0 else rows


def run(dry_run=False, now=None, rows=None, db_path=None):
    """One pass. Never raises: brain failure -> heuristic cards.

    No-change by default: with no new history rows and no card that earned
    rotation (engaged -> retire+double-down; seen-enough or stale -> rotate),
    the previous cards stay untouched and the brain call is skipped.
    """
    now = time.time() if now is None else now
    prev = _read_json(store_path(), {})
    prev_cards = [c for c in prev.get("cards", []) if isinstance(c, dict)]
    prev_cursor = prev.get("cursor")

    all_rows = rows if rows is not None else history_rows(db_path)
    since = _since(all_rows, prev_cursor) if prev else all_rows
    seen_n, engaged_ids = _feedback_counts()

    live, retired, double_down = [], [], []
    for c in prev_cards:
        cid = "sift:%s" % card_slug(c.get("title"))
        meta = prev.get("ledger", {}).get(cid, {})
        cycles = int(meta.get("cycles") or 0)
        if cid in engaged_ids:
            retired.append(c)
            double_down.append({"title": c.get("title"), "feature": c.get("feature")})
            continue
        if seen_n.get(cid, 0) >= ROTATE_SEEN or cycles + 1 >= ROTATE_CYCLES:
            retired.append(c)          # seen-but-idle or stale: make room
            continue
        live.append(c)
        meta.update({"cycles": cycles + 1, "seen": seen_n.get(cid, 0),
                     "engaged": False})
        prev.setdefault("ledger", {})[cid] = meta

    if since or not prev:
        evidence = mine(since or all_rows, now)  # fresh signal only
    else:
        evidence = prev.get("evidence",
            {"asks": [], "done": [], "untried": [], "affinity": [], "top_terms": []})
    evidence["double_down"] = double_down

    changed = bool(since) or bool(retired) or not prev_cards
    cards = list(live)
    if changed:
        live_slugs = set(card_slug(c.get("title")) for c in live)
        retired_slugs = set(card_slug(c.get("title")) for c in retired)
        try:
            fresh = compose(evidence, live=live and
                            [(c["title"], "live") for c in live] or None)
            used_brain = bool(fresh)
        except Exception as exc:
            print("idea_sift: brain compose failed (%s); heuristic fallback" % exc,
                  file=sys.stderr)
            fresh = []
            used_brain = False
        if not fresh:
            fresh = fallback_cards(evidence)
            used_brain = False
        kept, seen_slugs = [], set(live_slugs)
        for c in live:
            kept.append(c); seen_slugs.discard(card_slug(c.get("title")))
        for c in fresh:
            s = card_slug(c.get("title"))
            if s in seen_slugs or s in retired_slugs:
                continue
            seen_slugs.add(s)
            c = dict(c)
            kept.append(c)
            prev.setdefault("ledger", {})["sift:%s" % s] = {
                "title": c.get("title"), "feature": c.get("feature"),
                "cycles": 0, "seen": 0, "engaged": False}
        # Hard ceiling on what the user sees: the carried card with the most
        # idle cycles retires first; fresh cards are never trimmed.
        ledger = prev.setdefault("ledger", {})
        while len(kept) > CARD_RANGE[1] and len(kept) > len(fresh):
            worst_i, worst_c = None, -1
            for i, c in enumerate(kept):
                if c in live:
                    cyc = int(ledger.get("sift:%s" % card_slug(c.get("title")),
                                         {}).get("cycles") or 0)
                    if cyc > worst_c:
                        worst_i, worst_c = i, cyc
            if worst_i is None:
                break
            gone = kept.pop(worst_i)
            ledger.pop("sift:%s" % card_slug(gone.get("title")), None)
        cards = kept

    doc = {"generated": _now_iso(now),
           "mode": "idle" if not changed else ("brain" if used_brain
                                               else "fallback"),
           "changed": changed,
           "cursor": (all_rows[-1][0] if all_rows else prev_cursor),
           "evidence": evidence,
           "cards": cards,
           "ledger": prev.get("ledger", {})}
    if not dry_run:
        _atomic_write(store_path(), doc)
    return doc


def _atomic_write(path, doc):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(doc, f, indent=1, sort_keys=True)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def main(argv=None):
    ap = argparse.ArgumentParser(description="total-sift idea composer")
    ap.add_argument("cmd", choices=("run", "print"))
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args(argv)
    doc = run(dry_run=(a.cmd == "print" or a.dry_run))
    if a.cmd == "print":
        print(json.dumps(doc["cards"], indent=1))
        return 0
    print("idea_sift: %d card(s), mode=%s" % (len(doc["cards"]), doc["mode"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
