#!/usr/bin/env python3
"""Companion inbound trigger for gmail-workflows (plan: gmail-flows-v4 S1).

Treats mail arriving in the bot26 mailbox (mazinbot26@gmail.com) as work
items. Polls the mail MCP server (stateless HTTP JSON-RPC on 127.0.0.1:8081,
server agent-mail-gateway), dedupes via a seen-id state file
(state/companion_seen.json, same {"seen": {id: ts}} shape as seen_ids.json,
atomic tmp+rename), and appends one runlog row per poll so results/runs.html
regenerates exactly like the v3 trigger.

Every new INBOX message is read in full (mark_read=false: the mailbox is left
untouched; dedupe is purely local) and becomes a work item
{id, from, subject, date, body}. Seen ids are recorded only after a
successful read, so a failed poll retries the same messages. A poll with no
new mail still logs outcome "no new mail".

The bearer token is read at runtime from MAZINBOT26_MAIL_API_KEY in
/home/mazin/.hermes/.env (simple KEY=VALUE parse); values are never printed
or written anywhere.

Usage:
  companion.py poll [--limit N] [--json] [--dry-run]
"""
import argparse
import json
import os
import sys
import tempfile
import urllib.request
from datetime import datetime, timezone

import paths

BASE = os.path.dirname(os.path.abspath(__file__))
DATA_DIR = paths.DATA_DIR
STATE_DIR = paths.STATE_DIR
SEEN_FILE = os.path.join(STATE_DIR, "companion_seen.json")
ENV_FILE = "/home/mazin/.hermes/.env"

MCP_URL = "http://127.0.0.1:8081/mcp"
WORKFLOW = "companion-inbound"


def _api_key(env_file=None):
    """Load MAZINBOT26_MAIL_API_KEY from the env file (never the value)."""
    path = env_file or os.environ.get("HERMES_ENV_FILE", ENV_FILE)
    with open(path) as f:
        for line in f:
            line = line.strip()
            if line.startswith("MAZINBOT26_MAIL_API_KEY="):
                val = line.split("=", 1)[1].strip()
                return val.strip('"').strip("'")
    raise RuntimeError("MAZINBOT26_MAIL_API_KEY not found in %s" % path)


def _rpc(method, params, req_id, _key_cache={}):
    """One JSON-RPC call to the mail MCP server. Handles JSON or SSE
    (data: lines, take the one matching req_id) responses and bare-OK
    notification replies (empty body)."""
    key = _key_cache.get("k") or _api_key()
    _key_cache["k"] = key
    payload = json.dumps({"jsonrpc": "2.0", "id": req_id,
                          "method": method, "params": params}).encode()
    req = urllib.request.Request(
        MCP_URL, data=payload,
        headers={"Content-Type": "application/json",
                 "Accept": "application/json, text/event-stream",
                 "Authorization": "Bearer %s" % key})
    with urllib.request.urlopen(req, timeout=30) as r:
        raw = r.read().decode()
        ctype = r.headers.get("Content-Type", "") or ""
    if not raw.strip():
        return {}  # e.g. bare notifications/initialized: empty body, OK
    if "event-stream" in ctype:
        for line in raw.splitlines():
            line = line.strip()
            if line.startswith("data:"):
                obj = json.loads(line[len("data:"):].strip())
                if obj.get("id") == req_id:
                    return obj
        raise RuntimeError("no SSE event with id %s in response" % req_id)
    return json.loads(raw)


def _result(obj):
    if "error" in obj:
        raise RuntimeError("mail MCP error: %s" % json.dumps(obj["error"]))
    return obj.get("result", {})


def list_inbox(limit=20):
    """INBOX message headers via tools/call list_messages."""
    obj = _rpc("tools/call",
               {"name": "list_messages", "arguments": {"folder": "INBOX",
                                                       "limit": int(limit)}},
               req_id=1)
    return json.loads(_result(obj)["content"][0]["text"]).get("messages", [])


def read_one(msg_id):
    """Full message via tools/call read_message (mailbox left untouched)."""
    obj = _rpc("tools/call",
               {"name": "read_message",
                "arguments": {"id": str(msg_id), "mark_read": False}},
               req_id=2)
    msg = json.loads(_result(obj)["content"][0]["text"])
    return {
        "id": str(msg.get("id") or msg_id),
        "from": msg.get("from"),
        "subject": msg.get("subject"),
        "date": msg.get("date"),
        "body": msg.get("body_markdown") or msg.get("preview") or "",
        "attachments": [
            {"index": a.get("index", i), "name": a.get("name"),
             "type": a.get("type"), "size": a.get("size")}
            for i, a in enumerate(msg.get("attachments") or [])
        ],
    }


def fetch_attachments(msg_id, manifest):
    """Attachment bytes for a message via tools/call get_attachment.

    Returns attach.py payload entries [{"name", "b64"}] (or with an "error"
    note when a single attachment could not be fetched); [] when none.
    """
    out = []
    for i, att in enumerate(manifest or []):
        index = att.get("index", i)
        obj = _rpc("tools/call",
                   {"name": "get_attachment",
                    "arguments": {"id": str(msg_id), "index": index,
                                  "format": "file"}},
                   req_id=5)
        result = _result(obj)
        b64 = attachment_b64(result)
        name = attachment_name(att.get("name"), result, b64, index)
        if not b64:
            out.append({"name": name, "error": "no content"})
            continue
        out.append({"name": name, "b64": b64})
    return out


def _resource_meta(result):
    """(uri, mimeType) of the first embedded resource block, or (None, None)."""
    content = result.get("content") if isinstance(result, dict) else None
    if isinstance(content, dict):
        content = [content]
    for block in content or []:
        if isinstance(block, dict):
            res = block.get("resource")
            if isinstance(res, dict):
                return res.get("uri"), res.get("mimeType")
            if block.get("mimeType"):
                return None, block.get("mimeType")
    return None, None


def _is_pdf_b64(b64):
    if not isinstance(b64, str) or not b64:
        return False
    try:
        import base64
        return base64.b64decode(b64[:16] + "==").startswith(b"%PDF-")
    except Exception:
        return False


def attachment_name(name, result, b64=None, index=0):
    """Best filename for an attachment.

    bot26 can return name: null in the read_message manifest. Recover it from
    the get_attachment resource uri (basename, percent-decoded); otherwise,
    when the MIME type or the %PDF- magic says PDF, use "attachment.pdf" so
    unlock/encryption detection treat it as a PDF. Falls back to the given
    name (possibly None) when nothing indicates a PDF.
    """
    if isinstance(name, str) and name.strip():
        return name
    from urllib.parse import unquote, urlparse
    uri, mime = _resource_meta(result)
    if isinstance(uri, str) and uri:
        base = unquote(urlparse(uri).path.rsplit("/", 1)[-1]).strip()
        base = os.path.basename(base.replace("\\", "/"))
        if base and "." in base:
            return base
    is_pdf = (isinstance(mime, str) and mime.lower() == "application/pdf") \
        or _is_pdf_b64(b64)
    if is_pdf:
        return "attachment.pdf"
    if isinstance(uri, str) and uri:
        base = unquote(urlparse(uri).path.rsplit("/", 1)[-1]).strip()
        if base:
            return base
    return name


_B64_KEYS = ("b64", "content_b64", "content_base64", "blob", "data", "content")


def _b64_from_dict(d):
    if not isinstance(d, dict):
        return None
    for k in _B64_KEYS:
        v = d.get(k)
        if isinstance(v, str) and v:
            return v
        if isinstance(v, dict):
            got = _b64_from_dict(v)
            if got:
                return got
    return None


def _b64_from_text(text):
    """A text block: JSON payload with a base64 field, or raw base64."""
    if not isinstance(text, str) or not text.strip():
        return None
    try:
        data = json.loads(text)
    except ValueError:
        return text.strip() if " " not in text.strip() else None
    if isinstance(data, str):
        return data or None
    return _b64_from_dict(data)


def attachment_b64(result):
    """Base64 attachment bytes from a tools/call result, any MCP content shape.

    Handles text blocks (JSON payload), embedded resource blocks
    (resource.blob / resource.text, as returned by agent-mail-gateway
    get_attachment), image/audio blocks (data), plain blob/data fields,
    and structuredContent. Returns None when nothing usable is found.
    """
    if not isinstance(result, dict):
        return None
    got = _b64_from_dict(result.get("structuredContent"))
    if got:
        return got
    content = result.get("content")
    if isinstance(content, dict):
        content = [content]
    for block in content or []:
        if isinstance(block, str):
            got = _b64_from_text(block)
        elif isinstance(block, dict):
            got = None
            res = block.get("resource")
            if isinstance(res, dict):
                blob = res.get("blob")
                if isinstance(blob, str) and blob:
                    got = blob
                else:
                    got = _b64_from_text(res.get("text"))
            if not got and isinstance(block.get("text"), str):
                got = _b64_from_text(block["text"])
            if not got:
                got = _b64_from_dict({k: v for k, v in block.items()
                                      if k in ("blob", "data", "b64")})
        else:
            got = None
        if got:
            return got
    return None


def load_seen(path=None):
    try:
        with open(path or SEEN_FILE) as f:
            return json.load(f)
    except FileNotFoundError:
        return {"seen": {}}


def save_seen(state, path=None):
    """Atomic write: tmp file in the same dir, then rename over."""
    path = path or SEEN_FILE
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump(state, f, indent=1)
    os.replace(tmp, path)


def poll(limit=20, dry_run=False, state_path=None, log_path=None):
    """One poll: list INBOX, read every unseen message, mark seen, log.

    Returns the list of work items (also printed by the CLI). With dry_run,
    nothing is written: no seen-file update, no runlog row.
    """
    seen_state = load_seen(state_path)
    seen = seen_state.setdefault("seen", {})
    items = []
    for meta in list_inbox(limit=limit):
        mid = str(meta.get("id") or "")
        if not mid or mid in seen:
            continue
        item = read_one(mid)  # seen only after successful read
        item["id"] = mid
        items.append(item)
    if dry_run:
        return items
    now = datetime.now(timezone.utc).isoformat(timespec="seconds")
    for item in items:
        seen[item["id"]] = now
    if items:
        save_seen(seen_state, state_path)
    import runlog
    runlog.log(
        WORKFLOW,
        [it["id"] for it in items],
        ["ingested id=%s from=%s subj=%s" % (it["id"], it["from"], it["subject"])
         for it in items],
        "new=%d" % len(items) if items else "no new mail",
        detail={"polled": limit, "dry_run": False},
        path=log_path,
    )
    return items


def main():
    ap = argparse.ArgumentParser(description="companion inbound poller (bot26)")
    ap.add_argument("cmd", choices=["poll"], nargs="?", default="poll")
    ap.add_argument("--limit", type=int, default=20,
                    help="max INBOX messages to consider (default 20)")
    ap.add_argument("--json", action="store_true", help="print work items as JSON")
    ap.add_argument("--dry-run", action="store_true",
                    help="print would-be work items; write nothing")
    a = ap.parse_args()

    items = poll(limit=a.limit, dry_run=a.dry_run)
    if a.json:
        print(json.dumps(items, indent=1))
    else:
        print("companion-inbound%s: %d new message(s)"
              % (" (dry-run)" if a.dry_run else "", len(items)))
        for it in items:
            print("  [%s] %s | %s" % (it["id"], it["from"], it["subject"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
