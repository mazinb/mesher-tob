#!/usr/bin/env python3
"""Flow engine for gmail-workflows (plan: gmail-flows-v3 S2).

One flow = watch a mailbox, match incoming mail, run a FIXED step pipeline.
No transitions, no branching: every match runs the same steps, in order.

    {
     "version": 3,
     "flows": [
      {
       "id": "sbi-statement",           # stable slug: state keys, dirs, logs
       "name": "SBI statement",         # user-facing display name
       "watch_mailbox": "active",       # account to watch (gate: mailboxes.py)
       "reply_mailbox": "agent",        # reply identity: account or 'agent'
       "match": {                       # AND across non-empty keys, OR within a key,
         "subject": ["statement"],      # case-insensitive substring tokens
         "from": ["sbi"],
         "participant": []              # resolved via people.py at scan time
       },
       "steps": [
        {"type": "attachment", "require": true},
        {"type": "unlock", "secret": "sbi"},
        {"type": "save", "dir": "results/sbi-statement"},
        {"type": "notify", "text": "SBI statement: {subject}"},
        {"type": "bot", "agent": "ledger-bot"}
       ]
      }
     ]
    }

Step types (fixed vocabulary):
  attachment  require/unrequire attachments; passes the manifest downstream
  unlock      decrypt PDFs from upstream attachments via the secret store
  save        write attachment bytes under a per-run deterministic name
  notify      append a notification record to state/notify.jsonl
  bot         enqueue a payload file for the message_agent invoker (S5)
  record      arm the meeting-recorder scheduler for this message's meeting
              draft (meeting-recorder S2; recorder.py does the gateway work);
              optional ``meeting_id`` pins the meeting outright (S3 adopt)

Determinism & crash safety
- match is pure: same message + attachments + people cache -> same result.
- run state lives in state/engine.json keyed ``<flow_id>:<msg_id>``; each
  completed step is recorded with an atomic tmp+rename write BEFORE the next
  starts, so an interrupted run resumes at the first uncompleted step.
- every handler tolerates a redo (crash between side effect and state write):
  save overwrites a deterministic path, unlock dedupes via attach.py's
  derived-index, notify/bot records are keyed by run id and overwritten.

Usage:
  engine.py check   [--flows flows.json]
  engine.py migrate --rules rules.json --flows OUT.json   # one-shot v2->v3
"""
import argparse
import json
import os
import re
import sys
import tempfile
from datetime import datetime, timezone

import attach
import history
import paths
import recorder as recorder_mod

BASE = os.path.dirname(os.path.abspath(__file__))
DATA_DIR = paths.DATA_DIR
STATE_DIR = paths.STATE_DIR
ENGINE_STATE = os.path.join(STATE_DIR, "engine.json")
NOTIFY_LOG = os.path.join(STATE_DIR, "notify.jsonl")
BOT_QUEUE_DIR = os.path.join(STATE_DIR, "bot_queue")
RESULTS_DIR = paths.RESULTS_DIR

SCHEMA_VERSION = 3
MATCH_KEYS = ("subject", "from", "participant")
STEP_TYPES = ("attachment", "unlock", "save", "notify", "bot", "record")
UPSTREAM = {"attachment", "unlock"}  # step types that produce files


class FlowError(ValueError):
    pass


def _slug(name):
    s = re.sub(r"[^a-z0-9]+", "-", str(name).lower()).strip("-")
    return s or "flow"


def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


# ---------------------------------------------------------------- validation

def validate_step(step, where, seen_types):
    if not isinstance(step, dict):
        raise FlowError("%s: step must be an object" % where)
    stype = step.get("type")
    if stype not in STEP_TYPES:
        raise FlowError("%s: unknown step type %r (want %s)"
                        % (where, stype, "/".join(STEP_TYPES)))
    if stype == "unlock":
        if not str(step.get("secret") or "").strip():
            raise FlowError("%s: unlock needs a 'secret' name" % where)
        if not (seen_types & UPSTREAM):
            raise FlowError("%s: unlock needs a preceding attachment step" % where)
    if stype == "save":
        d = step.get("dir")
        if d is not None:
            if not isinstance(d, str) or not d.strip():
                raise FlowError("%s: save.dir must be a non-empty string" % where)
            if os.path.isabs(d) or ".." in d.split(os.sep) or ".." in d.split("/"):
                raise FlowError("%s: save.dir must be a relative path" % where)
        if not (seen_types & UPSTREAM):
            raise FlowError("%s: save needs a preceding attachment/unlock step" % where)
    if stype == "bot" and not str(step.get("agent") or "").strip():
        raise FlowError("%s: bot needs an 'agent' name" % where)
    if stype == "record":
        for key in ("bot_name", "platform", "meeting_id"):
            if key in step and not str(step[key] or "").strip():
                raise FlowError("%s: record.%s must be a non-empty string" % (where, key))
        lead = step.get("lead_s")
        if lead is not None and not isinstance(lead, (int, float)):
            raise FlowError("%s: record.lead_s must be a number (seconds)" % where)
    if "require" in step and stype == "attachment" and not isinstance(step["require"], bool):
        raise FlowError("%s: attachment.require must be boolean" % where)
    return stype


def validate_flow(flow, idx=0):
    where = "flows[%d]" % idx
    if not isinstance(flow, dict):
        raise FlowError("%s: not an object" % where)
    name = flow.get("name")
    if not name or not str(name).strip():
        raise FlowError("%s: missing user-facing 'name'" % where)
    if not str(flow.get("watch_mailbox") or "").strip():
        raise FlowError("%s: missing 'watch_mailbox'" % where)
    if not str(flow.get("reply_mailbox") or "").strip():
        raise FlowError("%s: missing 'reply_mailbox' "
                        "(account label/address or 'agent')" % where)
    match = flow.get("match")
    if not isinstance(match, dict):
        raise FlowError("%s: missing 'match' object" % where)
    for key in match:
        if key not in MATCH_KEYS:
            raise FlowError("%s: unknown match key %r (want %s)"
                            % (where, key, "/".join(MATCH_KEYS)))
    for key in MATCH_KEYS:
        val = match.get(key, [])
        if not isinstance(val, list) or not all(isinstance(t, str) for t in val):
            raise FlowError("%s: match.%s must be a list of strings" % (where, key))
    if not any(match.get(k) for k in MATCH_KEYS):
        raise FlowError("%s: needs at least one non-empty match key" % where)
    steps = flow.get("steps")
    if not isinstance(steps, list) or not steps:
        raise FlowError("%s: needs a non-empty 'steps' list" % where)
    seen = set()
    for i, step in enumerate(steps):
        seen.add(validate_step(step, "%s.steps[%d]" % (where, i), seen))
    return flow


def normalize(flow):
    flow["id"] = flow.get("id") or _slug(flow["name"])
    for key in MATCH_KEYS:
        flow["match"].setdefault(key, [])
    for step in flow["steps"]:
        if step["type"] == "attachment":
            step.setdefault("require", True)
        elif step["type"] == "save":
            step["dir"] = _results_rel(step["dir"]) if step.get("dir") \
                else "results/%s" % flow["id"]
        elif step["type"] == "notify":
            step.setdefault("text", "{name}: mail matched - {subject}")
        elif step["type"] == "record":
            step.setdefault("bot_name", recorder_mod.BOT_NAME_DEFAULT)
            step.setdefault("platform", recorder_mod.PLATFORM_DEFAULT)
    return flow


def load_flows(path):
    with open(path) as f:
        doc = json.load(f)
    version = doc.get("version", SCHEMA_VERSION)
    if version != SCHEMA_VERSION:
        raise FlowError("%s: unsupported schema version %r" % (path, version))
    flows = doc.get("flows", [])
    for i, fl in enumerate(flows):
        validate_flow(fl, i)
        normalize(fl)
    return flows


# --------------------------------------------------------------------- match

def _hit_all(tokens, hay):
    return all(t.lower() in hay for t in tokens)


def _hit_any(tokens, hay):
    return any(t.lower() in hay for t in tokens)


def _participant_hit(want, have):
    have = [str(p).lower() for p in (have or [])]
    return all(any(w.lower() in p for p in have) for w in want)


def _participant_hit_any(want, have):
    have = [str(p).lower() for p in (have or [])]
    return any(any(w.lower() in p for p in have) for w in want)


def matches(flow, msg, atts=None, participants=None):
    """Pure deterministic match: AND across the non-empty match keys (OR
    within a key), no side effects.

    Every non-empty dimension the flow specifies (subject, from, participant)
    must match. A flow with from ["mazin.biviji1"] and subject ["gmailer"]
    therefore does not match every mail from mazin.biviji1. Empty or missing
    keys are ignored. Within one key the tokens are alternatives: from
    ["sbi", "state bank"] matches a sender containing either token (e.g. the
    forwarded "SBI Mutual Fund <enq_sbimf@camsonline.com>" sender).
    """
    m = flow["match"]
    frm = (msg.get("from") or "").lower()
    subj = (msg.get("subject") or "").lower()
    checks = []
    if m.get("subject"):
        checks.append(_hit_any(m["subject"], subj))
    if m.get("from"):
        checks.append(_hit_any(m["from"], frm))
    if m.get("participant"):
        checks.append(_participant_hit_any(m["participant"],
                                           participants or msg.get("participants")))
    return bool(checks) and all(checks)


# --------------------------------------------------------------- run state

def load_engine_state(path=ENGINE_STATE):
    try:
        with open(path) as f:
            return json.load(f)
    except FileNotFoundError:
        return {"runs": {}}


def save_engine_state(state, path=ENGINE_STATE):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump(state, f, indent=1, sort_keys=True)
    os.replace(tmp, path)


def run_key(flow_id, msg_id):
    return "%s:%s" % (flow_id, msg_id)


def _safe_slug(s):
    return re.sub(r"[^a-zA-Z0-9._-]+", "_", str(s))[:80] or "run"


# ------------------------------------------------------------------- steps

def step_attachment(flow, step, ctx):
    atts = ctx["attachments"]
    if step.get("require", True) and not atts:
        return {"status": "skipped", "detail": "no attachments (require=true)"}
    return {"status": "ok", "attachments": [
        {"name": a.get("name"), "type": a.get("type"), "size": a.get("size")}
        for a in atts]}


def step_unlock(flow, step, ctx):
    res = attach.unlock_payload(
        {"message_id": ctx["msg_id"], "rule": flow["name"],
         "attachments": ctx["attachments"]},
        secret_name_override=step["secret"], dry=ctx.get("dry"))
    bad = [r for r in res["results"] if r.get("status") == "error"]
    return {"status": "error" if bad else "ok", "detail": res["results"]}


def _results_rel(dir_value):
    """Normalize a save dir to a results/-confined relative path.

    'results/x' stays; anything else ('x', 'a/b') is nested under results/.
    Caller/validation guarantees no absolute path and no '..'.
    """
    d = os.path.normpath(str(dir_value or "").strip().strip("/"))
    if not (d == "results" or d.startswith("results/") or
            d.startswith("results" + os.sep)):
        d = os.path.join("results", d)
    return d


def step_save(flow, step, ctx):
    rel = _results_rel(step.get("dir"))
    out_dir = os.path.join(DATA_DIR, rel)
    root = os.path.realpath(RESULTS_DIR)
    if not os.path.realpath(out_dir).startswith(root + os.sep) \
            and os.path.realpath(out_dir) != root:
        return {"status": "error", "detail": "save dir escapes results/"}
    if ctx.get("dry"):
        # dry-run: resolve the exact target paths, touch nothing
        would = []
        for att in ctx["attachments"]:
            name = att.get("name") or "attachment"
            would.append(os.path.join(
                rel, "%s-%s" % (_safe_slug(ctx["msg_id"]), _safe_slug(name))))
        if not would:
            return {"status": "skipped", "detail": "no attachments (dry-run)"}
        return {"status": "ok", "files": would, "note": "dry-run: not written"}
    os.makedirs(out_dir, exist_ok=True)
    saved = []
    for att in ctx["attachments"]:
        name = att.get("name") or "attachment"
        # deterministic per (run, attachment): redo overwrites, never duplicates
        dst = os.path.join(out_dir, "%s-%s" % (_safe_slug(ctx["msg_id"]), _safe_slug(name)))
        with open(dst, "wb") as f:
            f.write(attach.attachment_bytes(att))
        saved.append(os.path.relpath(dst, DATA_DIR))
    return {"status": "ok" if saved else "skipped", "files": saved}


def step_notify(flow, step, ctx):
    text = str(step["text"]).format(
        name=flow["name"], id=flow["id"], subject=ctx["msg"].get("subject") or "",
        **{"from": ctx["msg"].get("from") or ""})
    if ctx.get("dry"):
        return {"status": "ok", "notified": text,
                "detail": "dry-run: notification not recorded"}
    rec = {"ts": now(), "run": _safe_slug(ctx["key"]), "flow": flow["id"], "text": text}
    os.makedirs(os.path.dirname(NOTIFY_LOG), exist_ok=True)
    with open(NOTIFY_LOG, "a") as f:
        f.write(json.dumps(rec, sort_keys=True) + "\n")
    return {"status": "ok", "notified": text}


def step_bot(flow, step, ctx):
    payload = {
        "run": ctx["key"],
        "flow": flow["id"],
        "agent": step["agent"],
        "message": {"id": ctx["msg_id"], "from": ctx["msg"].get("from"),
                    "subject": ctx["msg"].get("subject"), "date": ctx["msg"].get("date")},
        "attachments": ctx.get("saved") or [],
        "created": now(),
    }
    # deterministic path keyed by run: a redo overwrites, never duplicates
    path = os.path.join(BOT_QUEUE_DIR, _safe_slug(ctx["key"]) + ".json")
    if ctx.get("dry"):
        return {"status": "ok", "payload": os.path.relpath(path, DATA_DIR),
                "detail": "dry-run: not enqueued"}
    os.makedirs(BOT_QUEUE_DIR, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=BOT_QUEUE_DIR, suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump(payload, f, indent=1, sort_keys=True)
    os.replace(tmp, path)
    return {"status": "ok", "payload": os.path.relpath(path, DATA_DIR)}


HANDLERS = {"attachment": step_attachment, "unlock": step_unlock, "save": step_save,
            "notify": step_notify, "bot": step_bot, "record": recorder_mod.step_record}


# ------------------------------------------------------------------- runner

def run_flow(flow, msg, atts, engine_state, state_path=ENGINE_STATE,
             dry_run=False):
    """Run the flow's steps for one message, resuming past completed steps.

    Returns (actions, status, steps): actions is one human string per step
    attempt (for the runlog); status is done | already-done | error; steps is
    the structured per-step outcome trail for console traces -- one record per
    step attempt: {step, i, status: ok|skipped|error, note} with no secrets
    and no attachment contents (names/counts only).

    dry_run=True executes every step in memory only (clean-room: prior run
    state is ignored, no engine-state/seen write, no results/ save, no
    notification record, no bot queue file) for console per-rule Test.
    """
    key = run_key(flow["id"], str(msg.get("id") or ""))
    run = engine_state["runs"].get(key)
    if not dry_run and run and run.get("status") == "done":
        return [], "already-done", []

    def _note(res):
        d = (res or {}).get("detail") or (res or {}).get("files") \
            or (res or {}).get("payload") or (res or {}).get("notified") or ""
        if isinstance(d, list):
            return "%d item(s)" % len(d)
        return str(d)[:120]

    ctx = {"key": key, "msg_id": str(msg.get("id")), "msg": msg,
           "attachments": atts or [], "saved": [], "dry": dry_run}
    done = set() if dry_run else set((run or {}).get("steps_done", []))
    actions, step_recs, error = [], [], None
    for i, step in enumerate(flow["steps"]):
        if i in done:
            actions.append("step%d %s: done (resumed past)" % (i, step["type"]))
            step_recs.append({"step": step["type"], "i": i, "status": "ok",
                              "note": "done in an earlier run (resumed)"})
            continue
        try:
            res = HANDLERS[step["type"]](flow, step, ctx)
        except (SystemExit, Exception) as e:  # a failing step stops the run
            actions.append("step%d %s: error %s" % (i, step["type"], e))
            step_recs.append({"step": step["type"], "i": i, "status": "error",
                              "note": str(e)[:120]})
            error = "%s: %s" % (step["type"], e)
            break
        tag = "ok" if res.get("status") == "ok" else res.get("status", "ok")
        detail = res.get("detail") or res.get("files") or res.get("payload") or res.get("notified") or ""
        actions.append("step%d %s: %s%s" % (i, step["type"], tag,
                                            (" %s" % detail) if detail else ""))
        step_recs.append({"step": step["type"], "i": i,
                          "status": res.get("status", "ok"), "note": _note(res)})
        if step["type"] == "save":
            ctx["saved"] = res.get("files") or []
        # record BEFORE the next step: crash-safe resume point (never in dry-run)
        if not dry_run:
            run = engine_state["runs"].setdefault(
                key, {"steps_done": [], "flow": flow["id"]})
            run.setdefault("steps_done", []).append(i)
            run["updated"] = now()
            save_engine_state(engine_state, state_path)
        if res.get("status") == "error":
            error = "step%d %s" % (i, step["type"])
            break

    if error is None:
        if not dry_run:
            run = engine_state["runs"].setdefault(
                key, {"steps_done": [], "flow": flow["id"]})
            run["status"] = "done"
            run["updated"] = now()
            save_engine_state(engine_state, state_path)
            history.emit("run", flow["id"], actor="engine",
                         meta={"msg_id": str(msg.get("id")),
                               "status": "done"})
        return actions, "done", step_recs
    if not dry_run:
        history.emit("run", flow["id"], actor="engine",
                     meta={"msg_id": str(msg.get("id")), "status": "error"})
    return actions, "error", step_recs


# ----------------------------------------------------------------- migrate

def migrate_v2(rule):
    """One deterministic v2 rule -> v3 flow mapping."""
    steps = []
    has_att = rule.get("has_attachment")
    secret = rule.get("secret")
    if has_att or secret:
        steps.append({"type": "attachment", "require": bool(has_att)})
    if secret:
        steps.append({"type": "unlock", "secret": secret})
    if has_att or secret:
        steps.append({"type": "save"})
    steps.append({"type": "notify"})
    return {
        "id": rule.get("id"),
        "name": rule["name"],
        "watch_mailbox": rule.get("mailbox") or "active",
        "reply_mailbox": "agent",
        "match": {
            "subject": list(rule["match"].get("subject_contains") or []),
            "from": list(rule["match"].get("from") or []),
            "participant": list(rule["match"].get("participant") or []),
        },
        "steps": steps,
    }


# ---------------------------------------------------------------------- CLI

def main():
    ap = argparse.ArgumentParser(description="gmail-workflows flow engine")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p_chk = sub.add_parser("check", help="validate a flows file")
    p_chk.add_argument("--flows", default="flows.json")
    p_mig = sub.add_parser("migrate", help="one-shot v2 rules -> v3 flows")
    p_mig.add_argument("--rules", required=True, help="v2 rules JSON (legacy)")
    p_mig.add_argument("--flows", required=True, help="output path")
    a = ap.parse_args()

    if a.cmd == "check":
        flows = load_flows(a.flows)
        for fl in flows:
            steps = " -> ".join(s["type"] for s in fl["steps"])
            keys = [k for k in MATCH_KEYS if fl["match"].get(k)]
            print("%-20s watch=%-12s match: %-30s steps: %s"
                  % (fl["id"], fl["watch_mailbox"], " | ".join(keys), steps))
        print("ok: %d flow(s), schema v%d" % (len(flows), SCHEMA_VERSION))
        return 0

    if a.cmd == "migrate":
        with open(a.rules) as f:
            doc = json.load(f)
        flows = []
        for i, r in enumerate(doc.get("rules", [])):
            fl = migrate_v2(r)
            validate_flow(fl, i)
            normalize(fl)
            flows.append(fl)
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(a.flows)),
                                   suffix=".tmp")
        with os.fdopen(fd, "w") as f:
            json.dump({"version": SCHEMA_VERSION, "flows": flows}, f, indent=1)
        os.replace(tmp, a.flows)
        print("migrated %d rule(s) -> %s" % (len(flows), a.flows))
        return 0


if __name__ == "__main__":
    sys.exit(main())
