#!/usr/bin/env python3
"""Bot dispatcher for gmail-workflows (plan: gmail-flows-v3 S5).

The engine's ``bot`` step (engine.step_bot) queues one payload JSON per run
in state/bot_queue/.  This module delivers each payload to the named teammate
agent on the agent-manager peer bus (POST /api/note with agent/to_agent) and
records the outcome in the runlog.

Delivery contract
- title   "gmail-flow <flow id> run <run key>"  -> the note UPSERTS by title
  within the project, so a crash between send and queue-move can only
  overwrite the same note on redo, never duplicate it.
- body    carries the full context: who sent the mail, subject/date, the
  saved attachment paths (engine ``save`` output) and the payload file path.
- ack     a 200 with ok:true; the payload file then moves to
  state/bot_queue/sent/ (crash-safe: move is the last act).
- runlog  one record per delivery attempt: outcome ok / error, never fatal —
  a failed dispatch stays queued for the next `bot.py run`.

The agent name in the flow step is the teammate's slug on the peer bus
(e.g. "ledger-bot"); it is passed through as to_agent verbatim.

Secrets: the agent-manager token is read from $AGENT_MANAGER_TOKEN or the
agent-manager .env file; only its presence is reported, never its value.

Usage:
  bot.py run [--dry-run] [--url URL] [--project NAME] [--from NAME]
  bot.py show [--limit N]
"""
import argparse
import json
import os
import sys
import urllib.error
import urllib.request

import engine
import runlog

BASE = engine.BASE
QUEUE_DIR = engine.BOT_QUEUE_DIR
SENT_DIR = os.path.join(QUEUE_DIR, "sent")
DEFAULT_URL = "http://127.0.0.1:8075"
DEFAULT_PROJECT = "gmail-flows"
DEFAULT_FROM = "hermes"
AM_ENV_FILE = os.path.expanduser("~/projects/agent-manager/.env")
TIMEOUT_S = 10


def token(env_var="AGENT_MANAGER_TOKEN", env_file=AM_ENV_FILE):
    """Agent-manager token: env first, then the service .env. Never logged."""
    val = os.environ.get(env_var, "").strip()
    if val:
        return val
    try:
        with open(env_file) as f:
            for line in f:
                if line.startswith("%s=" % env_var):
                    return line.split("=", 1)[1].strip()
    except OSError:
        pass
    return ""


def compose(payload):
    """Payload -> (title, body). Pure; title keyed by run for idempotent upsert."""
    msg = payload.get("message") or {}
    atts = ", ".join(payload.get("attachments") or []) or "none"
    title = "gmail-flow %s run %s" % (payload.get("flow"), payload.get("run"))
    body = (
        "Flow `%s` matched mail and asks you to act.\n"
        "run: %s\n"
        "from: %s\nsubject: %s\n date: %s\n"
        "saved attachments: %s\n"
        "payload file: %s"
        % (payload.get("flow"), payload.get("run"),
           msg.get("from") or "?", msg.get("subject") or "?",
           msg.get("date") or "?", atts,
           payload.get("payload_file") or "(in queue)"))
    return title, body


def post_note(url, token_value, body_dict, _post=None):
    """POST /api/note; returns (status_code, response_dict)."""
    def real_post(url, headers, payload_bytes):
        req = urllib.request.Request(url, data=payload_bytes, headers=headers,
                                     method="POST")
        try:
            with urllib.request.urlopen(req, timeout=TIMEOUT_S) as resp:
                return resp.status, json.loads(resp.read().decode() or "{}")
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read().decode() or "{}")

    headers = {"Content-Type": "application/json"}
    if token_value:
        headers["X-Token"] = token_value
    poster = real_post if _post is None else _post
    return poster(url, headers, json.dumps(body_dict).encode())


def dispatch(payload, url=DEFAULT_URL, project=DEFAULT_PROJECT,
             from_agent=DEFAULT_FROM, _post=None, _title=None, _body=None):
    """Deliver one queued payload to its agent. Returns (ok, detail).

    _title/_body override compose() (used by the actions dispatcher); the
    upsert-by-title contract is the caller's to keep sane.
    """
    token_value = token()
    if not token_value:
        return False, "no agent-manager token (env %s or %s)" % (
            "AGENT_MANAGER_TOKEN", AM_ENV_FILE)
    title, body = (_title, _body) if _title else compose(payload)
    status, resp = post_note(
        url.rstrip("/") + "/api/note", token_value,
        {"project": project, "agent": from_agent,
         "to_agent": payload.get("agent"), "title": title, "body": body},
        _post=_post)
    ok = status == 200 and resp.get("ok") is True
    detail = "note accepted (%s)" % resp.get("title") if ok else \
        "http %s: %s" % (status, resp.get("error") or resp)
    return ok, detail


def run_once(queue_dir=None, url=DEFAULT_URL, project=DEFAULT_PROJECT,
             from_agent=DEFAULT_FROM, dry_run=False, _post=None):
    """Drain the bot queue once. Returns (dispatched, failed, skipped)."""
    queue_dir = queue_dir or QUEUE_DIR
    sent_dir = os.path.join(queue_dir, "sent")
    if not dry_run:
        os.makedirs(sent_dir, exist_ok=True)
    dispatched = failed = skipped = 0
    try:
        names = sorted(n for n in os.listdir(queue_dir) if n.endswith(".json"))
    except FileNotFoundError:
        return 0, 0, 0
    for name in names:
        path = os.path.join(queue_dir, name)
        with open(path) as f:
            payload = json.load(f)
        payload["payload_file"] = os.path.relpath(path, engine.DATA_DIR)
        if dry_run:
            title, _ = compose(payload)
            print("would post to %s: %s" % (payload.get("agent"), title))
            skipped += 1
            continue
        ok, detail = dispatch(payload, url=url, project=project,
                              from_agent=from_agent, _post=_post)
        msg = payload.get("message") or {}
        runlog.log(
            payload.get("flow") or "unknown",
            [msg.get("id") or ""],
            ["bot: message_agent %s %s (%s)"
             % (payload.get("agent"), "ok" if ok else "FAILED", detail)],
            "bot dispatched to %s" % payload.get("agent") if ok
            else "bot dispatch failed",
            detail={"agent": payload.get("agent"), "run": payload.get("run"),
                    "result": detail})
        if ok:
            os.replace(path, os.path.join(sent_dir, name))
            dispatched += 1
        else:
            failed += 1
    return dispatched, failed, skipped


def main():
    ap = argparse.ArgumentParser(description="gmail-workflows bot dispatcher")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p_run = sub.add_parser("run", help="dispatch every queued bot payload")
    p_run.add_argument("--dry-run", action="store_true",
                       help="show what would be posted; change nothing")
    p_run.add_argument("--url", default=DEFAULT_URL)
    p_run.add_argument("--project", default=DEFAULT_PROJECT)
    p_run.add_argument("--from", dest="from_agent", default=DEFAULT_FROM)
    p_show = sub.add_parser("show", help="recent bot runlog entries")
    p_show.add_argument("--limit", type=int, default=20)
    a = ap.parse_args()

    if a.cmd == "run":
        sent, failed, skipped = run_once(url=a.url, project=a.project,
                                         from_agent=a.from_agent,
                                         dry_run=a.dry_run)
        print("bot: %d dispatched, %d failed, %d skipped%s"
              % (sent, failed, skipped, " (dry-run)" if a.dry_run else ""))
        return 1 if failed and not sent else 0
    if a.cmd == "show":
        rows = [r for r in runlog.entries()
                if any(str(s).startswith("bot:") for s in r.get("actions") or [])]
        for r in rows[-a.limit:]:
            print("%s  %s  %s" % (r.get("ts"), r.get("workflow"),
                                  "; ".join(r.get("actions") or [])))
        if not rows:
            print("(no bot dispatches recorded)")
        return 0


if __name__ == "__main__":
    sys.exit(main())
