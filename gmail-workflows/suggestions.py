"""Inbox-driven flow suggestions for the Flows console (plan: flows-polish S6).

Writes console/suggestions.json: flow suggestions grouped from REAL inbox
headers only -- bot26 via companion.list_inbox (sender, subject, date) plus
the newest linked main-Gmail snapshot (snapshots/inbox-*.json) when present.
Never bodies, never attachment contents; the app greets these as
"Suggested from your inbox" rows with a ready-to-send Hermes chat prompt.

  suggestions.py build [--dry-run] [--json] [--limit 30]

Grouping: normalized (leading Re:/Fwd:/Tr: stripped) subject keywords plus
sender domain, classified into categories that actually appear in the mail;
categories with no real mail are omitted. Known flows (flows.json ids) are
reported as tracked, not re-suggested as new. A "Something else" row is
always present so any inbox can become a flow.
"""

import argparse
import json
import os
import re
import sys
from collections import Counter
from datetime import datetime, timezone

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import paths

OUT_NAME = "suggestions.json"

# (id, title, SF Symbol, keyword stems) -- matched against from+subject lower.
CATEGORY_RULES = [
    ("finance", "Finance & statements", "banknote.fill",
     ("sbi", "mutualfund", "mutual fund", "folio", "statement", "bank",
      "nsdl", "cams", "kfintech", "dividend", "nps", "fd receipt")),
    ("bills", "Bills & utilities", "bolt.fill",
     ("bill", "electricity", "broadband", "recharge", "airtel", "jio",
      "bescom", "payment due")),
    ("travel", "Travel & bookings", "airplane",
     ("ticket", "booking", "flight", "pnr", "irctc", "airline", "hotel",
      "itinerary")),
    ("meetings", "Meetings & invites", "calendar",
     ("invite", "meeting", "calendar", "zoom", "teams", "schedule",
      "appointment")),
    ("shopping", "Receipts & orders", "bag.fill",
     ("order", "receipt", "shipment", "delivered", "dispatched",
      "amazon", "flipkart", "invoice")),
]

_PREFIX_RE = re.compile(r"^\s*(re|fwd?|tr)\s*:", re.IGNORECASE)


def normalize_subject(subject):
    """Strip leading Re:/Fwd:/Tr: markers and squeeze whitespace."""
    s = str(subject or "").strip()
    while True:
        s2 = _PREFIX_RE.sub("", s).strip()
        if s2 == s:
            return re.sub(r"\s+", " ", s)
        s = s2


def _sender(item):
    return str(item.get("from") or "").strip()


def _classify(text):
    low = " ".join(text.split()).lower()
    for cid, _title, _icon, stems in CATEGORY_RULES:
        if any(stem in low for stem in stems):
            return cid
    return None


def collect_bot26(limit=30):
    """bot26 inbox headers via companion.list_inbox; [] on any failure."""
    try:
        import companion
        return [{"source": "bot26", "from": m.get("from") or "",
                 "subject": m.get("subject") or "", "date": m.get("date") or ""}
                for m in (companion.list_inbox(limit=limit) or [])]
    except Exception:
        return []


def collect_main_snapshot():
    """Newest linked main-Gmail inbox snapshot headers, or []."""
    try:
        names = sorted(n for n in os.listdir(paths.SNAPSHOTS_DIR)
                       if n.startswith("inbox-") and n.endswith(".json"))
    except OSError:
        return []
    if not names:
        return []
    try:
        with open(os.path.join(paths.SNAPSHOTS_DIR, names[-1])) as f:
            msgs = json.load(f).get("messages") or []
    except (OSError, ValueError):
        return []
    return [{"source": "main", "from": m.get("from") or "",
             "subject": m.get("subject") or "", "date": m.get("date") or ""}
            for m in msgs]


def _prompt(title, domain, example_subject):
    pat = " from %s" % domain if domain else ""
    return ("Create a flow that tracks %s mail%s (e.g. \"%s\"), saves the "
            "attachment and tells me." % (title.lower(), pat,
                                          (example_subject or "")[:70]))


def build(items=None, flows_path=None, now=None):
    """Pure grouping core. `items` overrides collection (tests)."""
    if items is None:
        items = collect_bot26() + collect_main_snapshot()
    now = now or datetime.now(timezone.utc).isoformat(timespec="seconds")

    tracked = []
    try:
        with open(flows_path or paths.FLOWS_FILE) as f:
            flows = json.load(f)
        tracked = [fl.get("id") or "" for fl in (flows.get("flows") or [])]
    except (OSError, ValueError):
        pass
    tracked_words = {}
    for t in tracked:
        tracked_words[t] = {w for w in re.split(r"[^a-z0-9]+", t.lower()) if w}

    seen = set()
    groups = {}
    for it in items:
        subj = normalize_subject(it.get("subject"))
        key = (_sender(it).lower(), subj.lower())
        if key in seen or not subj:
            continue            # dedupe repeats / forwards of the same mail
        seen.add(key)
        low = _sender(it).lower() + " " + subj.lower()
        cid = _classify(low)
        if not cid:
            continue
        g = groups.setdefault(cid, {"count": 0, "examples": [],
                                    "sources": Counter(), "domains": Counter()})
        g["count"] += 1
        g["sources"][it.get("source") or "?"] += 1
        dom = (_sender(it).split("@")[-1] or "").lower()
        g["domains"][dom] += 1
        if len(g["examples"]) < 3:
            g["examples"].append({"sender": _sender(it), "subject": subj})

    suggestions = []
    for cid, title, icon, stems in CATEGORY_RULES:
        g = groups.get(cid)
        if not g:
            continue
        domain = g["domains"].most_common(1)[0][0] if g["domains"] else ""
        cat_words = {w.lower() for w in re.split(r"[^a-z0-9]+", title)}
        cat_words |= {w for w in re.split(r"[^a-z0-9]+", cid)}
        cat_words |= set(stems)
        tracked_hits = [t for t in tracked
                        if tracked_words.get(t, set()) & cat_words]
        suggestions.append({
            "id": cid,
            "title": title,
            "icon": icon,
            "count": g["count"],
            "sources": dict(g["sources"]),
            "examples": g["examples"],
            "trackedFlows": tracked_hits,
            "prompt": _prompt(title.split("&")[0].strip(), domain,
                              g["examples"][0]["subject"] if g["examples"] else ""),
        })
    suggestions.sort(key=lambda s: int(s["count"]), reverse=True)

    return {
        "generated": now,
        "sources": {"bot26": sum(1 for i in items if i.get("source") == "bot26"),
                     "main": sum(1 for i in items if i.get("source") == "main")},
        "tracked": [t for t in tracked if t],
        "suggestions": suggestions,
        "somethingElse": {"prompt": "I want to track something from my email: "},
    }


def _classify_words(title):
    return [w.lower() for w in re.split(r"[^a-z]+", title.lower()) if len(w) > 2]


def out_path(base_dir=None):
    return os.path.join(base_dir or paths.CONSOLE_DIR, OUT_NAME)


def build_and_write(dry_run=False, flows_path=None):
    doc = build(flows_path=flows_path)
    if dry_run:
        return doc
    dst = out_path()
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    tmp = dst + ".tmp"
    with open(tmp, "w") as f:
        json.dump(doc, f, indent=1, sort_keys=True)
        f.write("\n")
    os.replace(tmp, dst)
    return doc


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--limit", type=int, default=30)
    ap.add_argument("--json", action="store_true", dest="as_json")
    ns = ap.parse_args()
    doc = build_and_write(dry_run=ns.dry_run)
    if ns.as_json:
        print(json.dumps(doc, indent=1, sort_keys=True))
    else:
        print("suggestions: %d category(ies), bot26=%d main=%d -> %s" % (
            len(doc["suggestions"]), doc["sources"]["bot26"],
            doc["sources"]["main"],
            "dry-run" if ns.dry_run else out_path()))


if __name__ == "__main__":
    main()
