#!/usr/bin/env python3
"""Console tool-request executor (idea-card `kind: "tool"` actions).

The iOS app files one request per tapped idea-card action (FeedView
`queueConsoleAction`):

  console/requests/<n>.json
      {"action": "tool", "tool": "space_create", "id": "<req id>",
       "args": {...}}

console.py apply_request routes action=="tool" here. Four tools:

  space_create    ~/.hermes/curator/spaces/<slug>/ with meta.json
                  {req_id,name,brief,slug,created,cadence,artifact,digest}
                  and page.html. artifact=="web" renders the page with ONE
                  plain-POST brain call (chat_ideas pattern, 60s timeout);
                  ANY failure falls back to a deterministic template -- space
                  creation never fails because the brain is down. cadence
                  "daily" also installs a systemd --user timer pair
                  space-digest-<slug>.{service,timer} (OnCalendar=daily,
                  Persistent=true) whose service re-runs
                  `spaces.py digest <slug>`; daemon-reload/enable are
                  best-effort and recorded in the detail, never fatal.
  schedule_task   maps onto tasks_ingest.validate/ingest (title+source task
                  record; schedule goes into the `routine` field). Gaps are
                  recorded as "default: ..." in the detail.
  watch_sender    authors a minimal sender-contains watcher flow via
                  author.arm (id watch-<slug>, notify step), copying the
                  live flows-file schema.
  create_bot      nearest deterministic equivalent: a console action md
                  (actions.py schema, agent hermes, prompt = brief). The
                  detail always says bot runtime pairing is pending -- no
                  daemon is faked.

Idempotency, per request id: console/tool_requests_done.jsonl records every
applied tool request; a duplicate id is an ok no-op. space_create also scans
spaces/*/meta.json for the same req_id (ledger-independent).

The digest re-render writes page.html IN PLACE (same path) so the space's URL
never changes.

Usage:
  spaces.py digest <slug>
  spaces.py list [--json]
"""
import argparse
import datetime
import html as _html
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.request

import actions
import author
import engine
import paths
import tasks_ingest

TOOLS = ("space_create", "schedule_task", "watch_sender", "create_bot")
LEDGER_NAME = "tool_requests_done.jsonl"
UNIT_DIR = os.path.join(os.path.expanduser("~"), ".config", "systemd", "user")
BRAIN_TIMEOUT_S = 60


def _now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat(
        timespec="seconds")


def _slug(text, fallback="space"):
    s = re.sub(r"[^a-z0-9]+", "-", str(text or "").lower()).strip("-")
    return s[:48] or fallback


def spaces_root():
    return paths.under("spaces")


def ledger_path():
    return paths.under("console", LEDGER_NAME)


def _read_json(path):
    with open(path) as f:
        return json.load(f)


def _atomic_write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        f.write(text)
    os.replace(tmp, path)


# ---- idempotency ledger -----------------------------------------------------

def _ledger_seen(req_id, path=None):
    """True when req_id already appears in the done-ledger (torn line ok)."""
    try:
        with open(path or ledger_path()) as f:
            lines = f.read().splitlines()
    except OSError:
        return False
    for line in lines:
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        if str(rec.get("id") or "") == str(req_id):
            return True
    return False


def _ledger_append(req_id, tool, detail, path=None):
    path = path or ledger_path()
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "a") as f:
        f.write(json.dumps({"id": str(req_id), "tool": tool,
                            "ts": _now(), "detail": detail}) + "\n")


# ---- brain page render (one shot, chat_ideas pattern) -----------------------

def _brain_env():
    url = os.environ.get("HERMES_CHAT_BRAIN_URL",
                         "http://127.0.0.1:8888/v1/chat/completions").strip()
    model = os.environ.get("HERMES_CHAT_BRAIN_MODEL", "glm").strip() or "glm"
    return url, model


def _brain_html(title, brief, page_brief):
    """One single-shot brain call -> complete HTML page, or raises."""
    url, model = _brain_env()
    prompt = (
        "Write ONE complete self-contained HTML page for a personal space "
        "page.\nRules: single file, dark background, inline CSS only, no "
        "external resources, no frameworks, no JavaScript libraries; clean "
        "typography; title heading, the brief as intro, and a short section "
        "outline derived from the page brief. Reply with the HTML document "
        "only, no commentary.\nSpace title: %s\nSpace brief: %s\n"
        "Page brief: %s" % (title, brief, page_brief or brief))
    payload = json.dumps({
        "model": model,
        "messages": [
            {"role": "system",
             "content": "You generate single-file HTML pages. Output HTML only."},
            {"role": "user", "content": prompt},
        ],
        "max_tokens": 2000,
        "chat_template_kwargs": {"thinking": False},
    }).encode()
    req = urllib.request.Request(
        url, data=payload, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=BRAIN_TIMEOUT_S) as resp:
        doc = json.loads(resp.read().decode("utf-8", "replace"))
    text = str(doc["choices"][0]["message"]["content"]).strip()
    m = re.search("```(?:html)?\\s*(.*?)```", text, re.S)
    if m:
        text = m.group(1).strip()
    low = text.lower()
    if "<html" not in low and "<body" not in low and "<!doctype" not in low:
        raise ValueError("brain reply is not an HTML document")
    return text


def _template_html(title, brief, page_brief):
    """Deterministic fallback page: the space must exist even brain-down."""
    body = _html.escape(page_brief or brief or "No brief yet.")
    return (
        "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n"
        "<meta charset=\"utf-8\">\n"
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n"
        "<title>%s</title>\n"
        "<style>body{background:#111;color:#eee;font:16px/1.6 -apple-system,"
        "Helvetica,Arial,sans-serif;margin:0;padding:2rem;max-width:42rem;"
        "margin-inline:auto}h1{color:#7dd3fc;font-weight:600}p{color:#ccc}"
        ".brief{background:#1b1b1b;border:1px solid #333;border-radius:8px;"
        "padding:1rem}</style>\n</head>\n<body>\n<h1>%s</h1>\n"
        "<div class=\"brief\"><p>%s</p></div>\n"
        "<p><em>Offline template render.</em></p>\n</body>\n</html>\n"
        % (_html.escape(title), _html.escape(title), body))


def render_page(title, brief, page_brief):
    """(html, how) with how in (brain, template); never raises."""
    try:
        return _brain_html(title, brief, page_brief), "brain"
    except Exception:  # any brain/network/shape failure -> deterministic page
        return _template_html(title, brief, page_brief), "template"


# ---- systemd --user timer pair (best effort) --------------------------------

def _systemctl(*args):
    subprocess.run(["systemctl", "--user"] + list(args), check=True,
                   timeout=30, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def _install_timer(slug):
    """Write space-digest-<slug>.{service,timer}; (notes, ok)."""
    repo = os.path.dirname(os.path.abspath(__file__))
    notes = []
    service = (
        "[Unit]\nDescription=space-digest %s (mesher-tob curator)\n\n"
        "[Service]\nType=oneshot\nExecStart=python3 %s/spaces.py digest %s\n"
        % (slug, repo, slug))
    timer = (
        "[Unit]\nDescription=nightly digest for space %s\n\n[Timer]\n"
        "OnCalendar=daily\nPersistent=true\n\n[Install]\n"
        "WantedBy=timers.target\n" % slug)
    try:
        os.makedirs(UNIT_DIR, exist_ok=True)
        _atomic_write(os.path.join(UNIT_DIR, "space-digest-%s.service" % slug),
                      service)
        _atomic_write(os.path.join(UNIT_DIR, "space-digest-%s.timer" % slug),
                      timer)
    except OSError as e:
        return ["unit files not written (%s)" % e], False
    for cmd in (("daemon-reload",),
                ("enable", "--now", "space-digest-%s.timer" % slug)):
        try:
            _systemctl(*cmd)
        except Exception as e:  # headless/boxed: note it, never fail the space
            notes.append("systemctl %s failed (%s)" % (" ".join(cmd), e))
    return notes, not any("failed" in n for n in notes)


# ---- tools ------------------------------------------------------------------

def _space_scan(req_id):
    """Existing space slug with the same req_id in meta.json, or None."""
    root = spaces_root()
    try:
        names = sorted(os.listdir(root))
    except OSError:
        return None
    for name in names:
        meta_path = os.path.join(root, name, "meta.json")
        try:
            meta = _read_json(meta_path)
        except (OSError, ValueError):
            continue
        if str(meta.get("req_id") or "") == str(req_id):
            return str(meta.get("slug") or name)
    return None


def _unique_space_dir(slug):
    root = spaces_root()
    cand, n = slug, 2
    while os.path.exists(os.path.join(root, cand)):
        cand = "%s-%d" % (slug, n)
        n += 1
    return os.path.join(root, cand), cand


def tool_space_create(req_id, args):
    name = str(args.get("name") or args.get("title") or "").strip()
    if not name:
        return False, "space_create: name is required"
    brief = str(args.get("brief") or "").strip()
    artifact = str(args.get("artifact") or "web").strip() or "web"
    page_brief = str(args.get("artifact_brief") or "").strip()
    cadence_raw = str(args.get("cadence") or "none").strip().lower()
    cadence = "daily" if cadence_raw in ("daily", "day", "nightly") else "none"

    existing = _space_scan(req_id)
    if existing is not None:
        return True, "space %s already exists for request %s" % (existing,
                                                                 req_id)
    dir_path, slug = _unique_space_dir(_slug(name))
    page, how = render_page(name, brief, page_brief)
    created = _now()
    meta = {"req_id": str(req_id), "name": name, "brief": brief, "slug": slug,
            "created": created, "cadence": cadence, "artifact": artifact,
            "digest": created}
    os.makedirs(dir_path, exist_ok=True)
    _atomic_write(os.path.join(dir_path, "meta.json"),
                  json.dumps(meta, indent=1) + "\n")
    _atomic_write(os.path.join(dir_path, "page.html"), page)
    detail = "space %s created (%s, cadence %s, page: %s)" % (
        slug, artifact, cadence, how)
    if cadence == "daily":
        notes, ok = _install_timer(slug)
        detail += "; digest timer %s" % ("installed" if ok else "NOT installed")
        if notes:
            detail += " (%s)" % "; ".join(notes)
    return True, detail


def tool_schedule_task(req_id, args):
    title = str(args.get("title") or "").strip()
    if not title:
        return False, "schedule_task: title is required"
    schedule = str(args.get("schedule") or args.get("routine")
                   or args.get("cadence") or "").strip()
    gaps = []
    source = str(args.get("source") or args.get("bot") or "").strip()
    if not source:
        source = "hermes"
        gaps.append("default: source 'hermes'")
    if not schedule:
        gaps.append("default: no schedule given (stored without a routine)")
    task, err = tasks_ingest.validate({
        "title": title, "source": source,
        "kind": args.get("kind"), "routine": schedule,
        "link": args.get("link")})
    if task is None:
        return False, "schedule_task: %s" % err
    tasks_ingest.ingest(task)
    detail = "task %s queued via task ingest (%s)" % (task["id"], task["kind"])
    if gaps:
        detail += "; " + "; ".join(gaps)
    return True, detail


def tool_watch_sender(req_id, args, flows_path=None):
    sender = str(args.get("sender") or args.get("target")
                 or args.get("from") or args.get("watch") or "").strip()
    if not sender:
        return False, "watch_sender: sender (or target) is required"
    name = str(args.get("name") or "").strip() or ("Watch: %s" % sender)
    fid = "watch-%s" % _slug(name)
    flow = {
        "id": fid, "name": name, "watch_mailbox": "active",
        "reply_mailbox": "agent",
        "match": {"from": [sender.lower()]},
        "steps": [{"type": "notify",
                   "text": "{name}: mail from %s - {subject}" % sender}],
        "enabled": True,
    }
    try:
        fid, how = author.arm(flow, flows_path or author.DEFAULT_FLOWS)
    except engine.FlowError:
        flows = author.load_json(flows_path or author.DEFAULT_FLOWS).get(
            "flows", [])
        if any(f.get("id") == fid for f in flows):
            return True, "watcher %s already armed" % fid
        return False, "watch_sender: could not arm %s" % fid
    try:  # the merged file must still validate end to end
        engine.load_flows(flows_path or author.DEFAULT_FLOWS)
    except engine.FlowError as e:
        return False, "watch_sender: flows invalid after arm: %s" % e
    return True, "watcher %s %s (sender contains '%s')" % (fid, how, sender)


def tool_create_bot(req_id, args):
    name = str(args.get("name") or args.get("bot") or args.get("title")
               or "").strip()
    if not name:
        return False, "create_bot: name is required"
    brief = str(args.get("brief") or args.get("prompt")
                or args.get("description") or args.get("role") or "").strip()
    slug = _slug(name, "bot")
    root = paths.actions_dir()
    path = os.path.join(root, "%s.md" % slug)
    if os.path.exists(path):
        return True, "console action %s already exists" % slug
    doc = {
        "path": path, "title": name,
        "meta_order": ["slug", "name", "status", "agent", "confirm_delete",
                       "last_run", "updated"],
        "meta": {"slug": slug, "name": name, "status": "idle",
                 "agent": "hermes", "confirm_delete": "false",
                 "last_run": "-"},
        "order": list(actions.SECTIONS),
        "sections": {"Prompt": [brief or "No brief yet."],
                     "Questions": [], "Answers": [], "Runs": []},
    }
    actions.save(doc, path)
    return True, ("created as console action %s; bot runtime pairing pending"
                  % slug)


_HANDLERS = {
    "space_create": lambda req_id, args: tool_space_create(req_id, args),
    "schedule_task": lambda req_id, args: tool_schedule_task(req_id, args),
    "watch_sender": lambda req_id, args: tool_watch_sender(req_id, args),
    "create_bot": lambda req_id, args: tool_create_bot(req_id, args),
}


def run_tool(req, flows_path=None):
    """One parsed tool request dict -> (ok, detail). Raises nothing.

    Idempotent per request id: a duplicate id is an ok no-op (done-ledger,
    plus the per-space meta.json scan for space_create).
    """
    try:
        return _run_tool(req, flows_path)
    except Exception as e:  # a bad request must not wedge the queue
        return False, "tool: error: %s" % e


def _run_tool(req, flows_path=None):
    if not isinstance(req, dict):
        return False, "tool: request must be a JSON object"
    tool = str(req.get("tool") or "").strip()
    if tool not in _HANDLERS:
        return False, "tool: unknown tool %r (want %s)" % (tool, "/".join(TOOLS))
    req_id = str(req.get("id") or "").strip()
    if not req_id:
        return False, "tool: missing request id"
    args = req.get("args") if isinstance(req.get("args"), dict) else {}
    if _ledger_seen(req_id):
        return True, "tool %s: request %s already applied (no-op)" % (tool,
                                                                      req_id)
    if tool == "watch_sender":
        ok, detail = tool_watch_sender(req_id, args, flows_path)
    else:
        ok, detail = _HANDLERS[tool](req_id, args)
    if ok:
        _ledger_append(req_id, tool, detail)
    return ok, detail


# ---- CLI --------------------------------------------------------------------

def load_space(slug):
    meta = _read_json(os.path.join(spaces_root(), slug, "meta.json"))
    return meta


def regenerate_digest(slug):
    """Re-render page.html IN PLACE; returns (ok, detail)."""
    try:
        meta = load_space(slug)
    except (OSError, ValueError) as e:
        return False, "digest: no space %r (%s)" % (slug, e)
    page, how = render_page(meta.get("name") or slug,
                            meta.get("brief") or "",
                            meta.get("artifact_brief")
                            or meta.get("brief") or "")
    dir_path = os.path.join(spaces_root(), str(meta.get("slug") or slug))
    _atomic_write(os.path.join(dir_path, "page.html"), page)
    meta["digest"] = _now()
    _atomic_write(os.path.join(dir_path, "meta.json"),
                  json.dumps(meta, indent=1) + "\n")
    return True, "digest %s re-rendered in place (%s)" % (slug, how)


def list_spaces():
    root = spaces_root()
    try:
        names = sorted(os.listdir(root))
    except OSError:
        return []
    out = []
    for name in names:
        try:
            meta = _read_json(os.path.join(root, name, "meta.json"))
        except (OSError, ValueError):
            continue
        meta.setdefault("slug", name)
        out.append(meta)
    return out


def main():
    ap = argparse.ArgumentParser(description="console tool-request executor")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p_d = sub.add_parser("digest", help="re-render one space page in place")
    p_d.add_argument("slug")
    p_l = sub.add_parser("list", help="list spaces")
    p_l.add_argument("--json", action="store_true")
    a = ap.parse_args()
    if a.cmd == "list":
        spaces = list_spaces()
        if a.json:
            print(json.dumps({"spaces": spaces}, indent=1))
        else:
            for s in spaces:
                print("%s  cadence=%s artifact=%s digest=%s" %
                      (s["slug"], s.get("cadence"), s.get("artifact"),
                       s.get("digest")))
            print("%d space(s)" % len(spaces))
        return 0
    ok, detail = regenerate_digest(a.slug)
    print(("ok  " if ok else "FAIL") + " %s" % detail)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
