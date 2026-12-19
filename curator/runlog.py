#!/usr/bin/env python3
"""Run log for gmail-workflows (plan: gmail-workflows S6).

Every workflow run appends one JSONL record to state/runs.jsonl:
  {ts, run, workflow, trigger_message_ids, actions, outcome, detail}

- trigger_message_ids: the email id(s) that caused the run (captures, draft
  source messages, unlock payload message) -- empty list for runs with no
  matching mail (the run still happened, outcome records it).
- actions: what the run did, one string per action (rule-match, dedupe-skip,
  draft-created, approved, payload-emitted, unlocked, already-unlocked, ...).
- outcome: human-readable summary; errors carry outcome=error + detail.

The same records render to results/runs.html (regenerated on every append)
so the log is viewable outside the terminal; `runlog.py show` prints it.

Secrets are never written here: only secret *names* appear, never values.

Usage:
  runlog.py show [--json] [--workflow NAME] [--limit N] [--html PATH]
"""
import argparse
import html
import json
import os
import sys
import tempfile
from datetime import datetime, timezone

import paths

BASE = os.path.dirname(os.path.abspath(__file__))
LOG_FILE = os.path.join(paths.STATE_DIR, "runs.jsonl")
HTML_FILE = os.path.join(paths.RESULTS_DIR, "runs.html")


def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def entries(path=None):
    path = path or LOG_FILE
    out = []
    try:
        with open(path) as f:
            for line in f:
                line = line.strip()
                if line:
                    try:
                        out.append(json.loads(line))
                    except ValueError:
                        continue
    except FileNotFoundError:
        pass
    return out


def render_html(rows, path):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    rows = list(reversed(rows))  # newest first in the view
    parts = [
        "<!doctype html><meta charset=utf-8>",
        "<title>gmail-workflows run log</title>",
        "<style>body{background:#111;color:#eee;font:14px/1.4 ui-monospace,monospace;"
        "margin:2rem}h1{font-size:1.1rem}table{border-collapse:collapse;width:100%}"
        "td,th{border:1px solid #333;padding:4px 8px;vertical-align:top;text-align:left}"
        "th{color:#9cd}code{color:#fd6}</style>",
        "<h1>gmail-workflows &mdash; run log (%d runs)</h1>" % len(rows),
        "<table><tr><th>time (UTC)</th><th>run</th><th>workflow</th>"
        "<th>trigger message id(s)</th><th>actions</th><th>outcome</th><th>detail</th></tr>",
    ]
    for r in rows:
        atts = ", ".join(html.escape(str(a)) for a in r.get("trigger_message_ids") or []) or "&ndash;"
        acts = "<br>".join("<code>%s</code>" % html.escape(str(a)) for a in r.get("actions") or [])
        det = r.get("detail")
        det_s = html.escape(det if isinstance(det, str) else json.dumps(det, sort_keys=True)) if det else ""
        parts.append(
            "<tr><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td></tr>"
            % (html.escape(r.get("ts", "")), html.escape(str(r.get("run", ""))),
               html.escape(r.get("workflow", "")), atts, acts,
               html.escape(r.get("outcome", "")), det_s))
    parts.append("</table>")
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), suffix=".html.tmp")
    with os.fdopen(fd, "w") as f:
        f.write("\n".join(parts))
    os.replace(tmp, path)


def next_run(rows):
    return (max((int(r["run"]) for r in rows if str(r.get("run", "")).isdigit()), default=0)) + 1


def log(workflow, trigger_message_ids, actions, outcome, detail=None, path=None):
    """Append one run record and refresh the HTML view. Best effort: a log
    failure warns on stderr but never undoes or blocks the finished work."""
    path = path or LOG_FILE
    rec = {
        "ts": now(),
        "run": next_run(entries(path)),
        "workflow": workflow,
        "trigger_message_ids": [str(x) for x in (trigger_message_ids or [])],
        "actions": [str(a) for a in (actions or [])],
        "outcome": str(outcome),
    }
    if detail is not None:
        rec["detail"] = detail
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "a") as f:
            f.write(json.dumps(rec, sort_keys=True) + "\n")
        render_html(entries(path), HTML_FILE)
    except Exception as e:  # pragma: no cover - best effort by contract
        print("runlog: warning: could not record run: %s" % e, file=sys.stderr)
    return rec


def main():
    ap = argparse.ArgumentParser(description="gmail-workflows run log")
    ap.add_argument("cmd", choices=["show"], nargs="?", default="show")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--workflow", help="filter by workflow name")
    ap.add_argument("--limit", type=int, default=50, help="most recent N (0 = all)")
    ap.add_argument("--html", help="also write the HTML view here")
    a = ap.parse_args()

    rows = entries()
    if a.workflow:
        rows = [r for r in rows if r.get("workflow") == a.workflow]
    if a.limit > 0:
        rows = rows[-a.limit:]
    if a.html:
        render_html(rows, a.html)
    if a.json:
        print(json.dumps(rows, indent=1))
    else:
        if not rows:
            print("(no runs recorded)")
        for r in rows:
            ids = ",".join(r.get("trigger_message_ids") or []) or "-"
            print("%s  #%-3s %-8s ids:%s" % (r.get("ts"), r.get("run"), r.get("workflow"), ids))
            for act in r.get("actions") or []:
                print("      - %s" % act)
            print("      => %s%s" % (r.get("outcome"),
                                     (" | %s" % r["detail"]) if r.get("detail") else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
