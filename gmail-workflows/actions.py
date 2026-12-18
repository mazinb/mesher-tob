#!/usr/bin/env python3
"""Reusable prompt-style actions for the Flows console (plan: gmail-flows-v4 S8).

An action is one markdown file in ~/.hermes/actions/<slug>.md:

    <!-- hermes-action v1 -->
    # Summarize old transcripts and free space

    - slug: summarize-transcripts
    - name: Summarize old transcripts and free space
    - status: idle          (idle | queued | running | needs-answers | done | error)
    - agent: hermes         (peer-bus agent the run note is addressed to)
    - confirm_delete: false (mass deletes only after a confirmed run request)
    - last_run: -
    - updated: -

    ## Prompt
    What the agent should do on a run (free text).

    ## Questions
    (- <id>: <question>  -- appended when a run needs a decision from Mazin)

    ## Answers
    (- <id>: <answer>    -- written by the console `answer-action` request)

    ## Runs
    (- <ts> · <what happened>)

Lifecycle: the app files a console request
`{"action": "run-action", "slug": ..., "confirm": true|false}` ->
queue_run() parks state/action_queue/<ts>-<slug>.json, marks the md
`status: queued` and appends a Runs line; dispatch_queued() delivers each
queued run to the action's agent as a peer-bus note (title
`gmail-action <slug> run <id>`, body = md path + confirm flag), via the same
transport as bot.py. The agent executes the Prompt, appends Questions when a
decision is needed (status needs-answers), writes result summaries, and never
deletes anything unless the run was confirmed. `answer-action` requests save
Mazin's replies into ## Answers so the next run can use them. Every action is
re-runnable by filing another run-request.

Usage:
  actions.py list [--json]
  actions.py show <slug> [--json]
  actions.py dispatch [--dry-run] [--json]
"""
import argparse
import json
import os
import re
import sys
import tempfile

import paths
import runlog

MARKER = "<!-- hermes-action v1 -->"
STATUSES = ("idle", "queued", "running", "needs-answers", "done", "error")
SECTIONS = ("Prompt", "Questions", "Answers", "Runs")
DEFAULT_AGENT = "hermes"


class ActionError(ValueError):
    pass


def _atomic_write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        f.write(text)
    os.replace(tmp, path)


def parse(path):
    """One action md -> doc dict. Raises ActionError on shape problems."""
    with open(path) as f:
        text = f.read()
    lines = text.splitlines()
    title = None
    meta = {}
    meta_order = []
    sections = {}
    order = []
    cur = None  # None == header block
    for ln in lines:
        m = re.match(r"^##\s+(.+?)\s*$", ln)
        if m:
            cur = m.group(1)
            if cur not in sections:
                sections[cur] = []
                order.append(cur)
            continue
        if cur is None:
            t = re.match(r"^#\s+(.+?)\s*$", ln)
            if t and title is None:
                title = t.group(1)
            b = re.match(r"^-\s+([A-Za-z0-9_+-]+)\s*:\s*(.*?)\s*$", ln)
            if b:
                key = b.group(1)
                val = re.sub(r"\s*\(.*\)$", "", b.group(2)).strip()
                if key not in meta:
                    meta_order.append(key)
                meta[key] = val
        else:
            sections[cur].append(ln)
    slug = meta.get("slug") or (
        os.path.splitext(os.path.basename(path))[0])
    return {"path": path, "slug": slug, "title": title or slug,
            "meta": meta, "meta_order": meta_order or list(meta),
            "sections": sections, "order": order}


def serialize(doc):
    out = [MARKER, "", "# %s" % doc["title"], ""]
    for key in doc["meta_order"]:
        if key in doc["meta"]:
            out.append("- %s: %s" % (key, doc["meta"][key]))
    out.append("")
    for head in doc["order"]:
        out.append("## %s" % head)
        body = list(doc["sections"].get(head, []))
        while body and not body[-1].strip():
            body.pop()  # trailing blanks belong to the file layout, not the section
        out.extend(body)
        out.append("")
    return "\n".join(out).rstrip("\n") + "\n"


def save(doc, path=None):
    path = path or doc["path"]
    doc["meta"]["updated"] = runlog.now()
    if "updated" not in doc["meta_order"]:
        doc["meta_order"].append("updated")
    _atomic_write(path, serialize(doc))
    return path


def _dir(under=None):
    return under or paths.actions_dir()


def list_actions(under=None):
    root = _dir(under)
    try:
        names = sorted(n for n in os.listdir(root) if n.endswith(".md"))
    except OSError:
        return []
    out = []
    for name in names:
        try:
            d = parse(os.path.join(root, name))
        except (ActionError, OSError):
            continue
        out.append({"slug": d["meta"].get("slug") or d["slug"],
                    "name": d["meta"].get("name") or d["title"],
                    "status": d["meta"].get("status", "idle"),
                    "last_run": d["meta"].get("last_run", "-"),
                    "confirm_delete":
                        d["meta"].get("confirm_delete", "false") == "true",
                    "path": d["path"]})
    return out


def get(slug, under=None):
    for a in list_actions(under):
        if a["slug"] == slug:
            return parse(a["path"])
    return None


def set_status(doc, status):
    if status not in STATUSES:
        raise ActionError("bad status %r" % status)
    doc["meta"]["status"] = status
    return save(doc)


def add_run_line(doc, text):
    sec = doc["sections"].setdefault("Runs", [])
    if "Runs" not in doc["order"]:
        doc["order"].append("Runs")
    sec.append("- %s · %s" % (runlog.now(), text))
    doc["meta"]["last_run"] = runlog.now()
    return save(doc)


def set_questions(doc, questions):
    """questions: list of 'id: text' or plain strings (ids auto q1..qn)."""
    lines = []
    for i, q in enumerate(questions, 1):
        q = str(q).strip()
        if not q:
            continue
        if ":" in q and re.match(r"^[A-Za-z0-9_-]+\s*:", q):
            lines.append("- %s" % q)
        else:
            lines.append("- q%d: %s" % (i, q))
    doc["sections"]["Questions"] = [""] + lines if lines else []
    if "Questions" not in doc["order"]:
        doc["order"].append("Questions")
    doc["meta"]["status"] = "needs-answers" if lines else "running"
    return save(doc)


def save_answers(doc, answers):
    """answers: {id: text}; blanks skipped. Returns the saved pairs."""
    lines = [""] if doc["sections"].get("Answers") else []
    saved = {}
    for key in sorted(answers):
        val = str(answers[key]).strip()
        if not val:
            continue
        lines.append("- %s: %s" % (key, val.replace("\n", " ")))
        saved[key] = val
    if "Answers" not in doc["order"]:
        doc["order"].append("Answers")
    doc["sections"]["Answers"] = lines
    return save(doc), saved


def queue_dir():
    return paths.under("state", "action_queue")


def queue_run(slug, confirm=False, under=None, queue=None, run_id=None):
    """Mark <slug> queued and park one run-request file. Returns the path."""
    doc = get(slug, under)
    if doc is None:
        raise ActionError("no action %r" % slug)
    run_id = run_id or runlog.now().replace(":", "").replace("-", "") \
        .replace("+", "")[:15]
    qdir = queue or queue_dir()
    os.makedirs(qdir, exist_ok=True)
    req = {"run": run_id, "slug": slug, "confirm": bool(confirm),
           "path": doc["path"], "requested": runlog.now(),
           "agent": doc["meta"].get("agent", DEFAULT_AGENT)}
    path = os.path.join(qdir, "%s-%s.json" % (run_id, slug))
    _atomic_write(path, json.dumps(req, indent=1) + "\n")
    doc["meta"]["status"] = "queued"
    add_run_line(doc, "queued by console (run %s%s)"
                 % (run_id, ", confirmed" if confirm else ""))
    return path


def compose(req):
    """Queued run request -> (title, body) for the peer-bus note."""
    title = "gmail-action %s run %s" % (req.get("slug"), req.get("run"))
    body = (
        "Action `%s` was queued from the Flows console; run its Prompt now.\n"
        "action file: %s\n"
        "run: %s\n"
        "confirm_deletes: %s\n"
        "answers so far: see the md's ## Answers section\n"
        "On completion: set status done (or needs-answers + ## Questions),\n"
        "append a ## Runs line, and delete nothing unless confirmed."
        % (req.get("slug"), req.get("path"), req.get("run"),
           "yes" if req.get("confirm") else "no"))
    return title, body


def dispatch_queued(queue=None, under=None, _post=None, url=None,
                    project=None, from_agent=None, dry_run=False):
    """Deliver every queued run via bot's transport; queue-move is last."""
    import bot  # local import keeps module import light for tests

    qdir = queue or queue_dir()
    out = []
    try:
        names = sorted(n for n in os.listdir(qdir) if n.endswith(".json"))
    except OSError:
        names = []
    for name in names:
        path = os.path.join(qdir, name)
        try:
            with open(path) as f:
                req = json.load(f)
            title, body = compose(req)
        except (ValueError, OSError) as e:
            out.append({"run": name, "ok": False, "detail": "error: %s" % e})
            continue
        if dry_run:
            out.append({"run": req.get("run"), "slug": req.get("slug"),
                        "ok": True, "detail": "dry-run: note looks valid"})
            continue
        ok, detail = bot.dispatch(
            {"agent": req.get("agent", DEFAULT_AGENT)},
            url=url or bot.DEFAULT_URL,
            project=project or "gmail-flows-actions",
            from_agent=from_agent or bot.DEFAULT_FROM,
            _title=title, _body=body, _post=_post)
        out.append({"run": req.get("run"), "slug": req.get("slug"),
                    "ok": ok, "detail": detail})
        if ok:
            sent = os.path.join(qdir, "sent")
            os.makedirs(sent, exist_ok=True)
            os.replace(path, os.path.join(sent, name))
    return out


def main():
    ap = argparse.ArgumentParser(description="prompt-action store")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("list")
    p_s = sub.add_parser("show")
    p_s.add_argument("slug")
    p_d = sub.add_parser("dispatch")
    p_d.add_argument("--dry-run", action="store_true")
    p_d.add_argument("--json", action="store_true")
    a = ap.parse_args()
    if a.cmd == "list":
        for act in list_actions():
            print("%-24s %-14s last %s" % (act["slug"], act["status"],
                                           act["last_run"]))
        return 0
    if a.cmd == "show":
        doc = get(a.slug)
        if doc is None:
            print("no action %r" % a.slug)
            return 1
        print(open(doc["path"]).read())
        return 0
    recs = dispatch_queued(dry_run=a.dry_run)
    for r in recs:
        print(("ok  " if r["ok"] else "FAIL") + " %s: %s"
              % (r.get("slug") or r["run"], r["detail"]))
    return 0 if all(r["ok"] for r in recs) else 1


if __name__ == "__main__":
    sys.exit(main())
