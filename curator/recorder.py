#!/usr/bin/env python3
"""Meeting recorder link for gmail-workflows (plan: meeting-recorder S2).

Binds calendar meetings (meeting.py state) to Vexa gateway bots and files the
transcripts back into the meeting record.  The consumer is the Hermes app's
Recorder/Meetings UI (ios/Hermes/Views/Recorder.swift + FlowsView.swift):

- REST   every call carries ``X-API-Key``; ``POST /bots``
         ``{platform, native_meeting_id, bot_name}``, lifecycle read from
         ``GET /bots/status`` (``running[]`` rows, ``normalized_status`` in
         requested/joining/awaiting_admission/active/stopping/completed/failed),
         transcript ``GET /transcripts/{platform}/{id}`` ->
         ``{segments: [{speaker, text, start}]}``, stop ``DELETE /bots/{p}/{id}``.
- runlog the app's meeting trail renders runlog records whose
         trigger_message_ids / actions name the meeting id (FlowsView
         loadMeetings); live transcript + suggestion rows are ordinary
         ``workflow=recorder`` records, actions plain human strings.

Pieces
- engine step ``record``  arms the scheduler for the meeting draft carried by
  the matched message (meetings.json key or source_msg_id); optional
  ``bot_name`` / ``platform`` / ``lead_s`` in the step, house defaults else.
- scheduler poll      armed meetings whose window is open get a bot requested
      once (state/recorder_seen.json ``requested`` marker); once the meeting
      ends (past end+grace, or the bot left ``running`` shortly after the
      request) the transcript is fetched once and filed into the meeting
      record (``recording`` key) + runlog (``transcripted`` marker).
- live link           while the bot is joining/active each poll appends the
      transcript delta to the runlog and tries one follow-up suggestion via
      an OpenAI-compatible endpoint (VEXA_AGENT_LLM_URL/KEY/
      VEXA_AGENT_LLM_MODEL, default the local brain 127.0.0.1:8888/v1 with
      the model discovered from /v1/models).  Unconfigured/unavailable LLM:
      one ``ready-for-follow-up`` row says so, the transcript tail stands
      alone.  HTTP only; the brain process is never touched.

Secrets: the gateway key (secret name ``vexa-gateway-key``) and the LLM key
(``vexa-llm-key``) live in the vault-first secret store (attach.store_password
/ secret_value, S11 pattern) or env; only names/lengths are ever logged.

Idempotence & crash safety: every stage is a marker in
state/recorder_seen.json (armed/requested/transcripted) written after the
side effect it guards; an engine restart or a redo re-reads the markers and
at most retries the stage that did not complete.  run_once.sh holds the flock.

Usage:
  recorder.py poll [--dry-run]              # scheduler + live leg, one pass
  recorder.py watch [--interval S] [--max-cycles N]   # standalone live loop
  recorder.py arm <meeting_id> [--bot-name N] [--platform P]
  recorder.py offer --meeting <id> [--skip T,...] [--keep T,...] [--json]
  recorder.py adopt --meeting <id> [--flows F] [--template P]
        [--skip T,...] [--keep T,...] [--subject T,...] [--dry-run]
  recorder.py store-key --key-file F [--name vexa-gateway-key]
  recorder.py verify                        # cred check, values never printed
  recorder.py status                        # marker state, names only

Template + adopt (meeting-recorder S3): templates/meeting-recorder.json is the
canonical flow for the pipeline above.  ``offer`` prints the editable
"Record & follow up" card for one meeting (the exact shape the app's feed card
carries, meta.steps included); ``adopt`` instantiates the template into the
live flow set bound to that meeting id and arms the scheduler in one confirmed
step.  Idempotent per meeting: the flow id is derived from the meeting id, so
a re-adopt replaces the earlier flow and rewrites the same armed marker --
never duplicates.  --skip/--keep drop/keep template steps before the merge.
"""
import argparse
import copy
import json
import os
import re
import sys
import tempfile
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone

import attach
import meeting
import paths
import runlog

WORKFLOW = "recorder"
SECRETS_DIR = paths.STATE_DIR
SEEN_FILE = os.path.join(paths.STATE_DIR, "recorder_seen.json")
MEETINGS_STATE = meeting.DEFAULT_STATE

DEFAULT_GATEWAY = "http://127.0.0.1:18056"
KEY_SECRET = "vexa-gateway-key"        # gateway X-API-Key (same shape the app stores as vexa.key)
LLM_KEY_SECRET = "vexa-llm-key"
LLM_URL_ENV = "VEXA_AGENT_LLM_URL"
LLM_KEY_ENV = "VEXA_AGENT_LLM_KEY"
LLM_MODEL_ENV = "VEXA_AGENT_LLM_MODEL"
LLM_URL_SECRET = "vexa-llm-url"
LLM_MODEL_SECRET = "vexa-llm-model"
DEFAULT_LLM_URL = "http://127.0.0.1:8888/v1"   # local GLM brain: HTTP calls only

PLATFORM_DEFAULT = "google_meet"
BOT_NAME_DEFAULT = "Hermes Recorder"   # RecorderStore.botName
LEAD_S_DEFAULT = 120                   # request the bot this long before start
DURATION_DEFAULT_S = 3600              # meeting with no end: assumed length
GRACE_S_DEFAULT = 900                  # keep waiting for the transcript post-end
GONE_GRACE_S = 180                     # bot left `running`: wait this long, then finalize
LIVE_STATUSES = ("joining", "awaiting_admission", "active")
MAX_LIVE_ACTIONS = 8                   # runlog actions per live poll, oldest dropped
SUGGEST_EVERY = 3                      # new segments between suggestion attempts
TAIL_LINES = 12                        # transcript lines shown to the LLM
TIMEOUT_S = 15

MEET_RE = re.compile(r"meet\.google\.com/([A-Za-z0-9\-]+)", re.I)

TEMPLATE_ID = "meeting-recorder"
TEMPLATE_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                             "templates", "%s.json" % TEMPLATE_ID)
TITLE_WORDS = 12         # card title cap, same discipline as suggest.py
EVIDENCE_WORDS = 8
# One human line per engine step type: the offer card's meta.steps face.
STEP_SUMMARY = {
    "record": "record: vexa bot joins at the scheduled start; live transcript "
              "while it is on the call",
    "notify": "notify: follow-up draft - summary + action items once the "
              "transcript is filed",
}
STEP_VERB = {"record": "records call", "notify": "drafts follow-up"}


def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


# ------------------------------------------------------------------ secrets

def secret(name, env_var=None):
    """One secret value: env first, then the vault-first store. None when
    absent. Never logged."""
    if env_var:
        val = os.environ.get(env_var, "").strip()
        if val:
            return val
    try:
        return attach.secret_value(name)
    except (SystemExit, OSError, ValueError):
        return None


def gateway_url():
    env = os.environ.get("VEXA_GATEWAY_URL", "").strip().rstrip("/")
    return env or DEFAULT_GATEWAY


# ------------------------------------------------------------------- state

def load_seen(path=None):
    try:
        with open(path or SEEN_FILE) as f:
            doc = json.load(f)
    except (OSError, ValueError):
        return {"meetings": {}}
    if not isinstance(doc, dict):
        return {"meetings": {}}
    if not isinstance(doc.setdefault("meetings", {}), dict):
        doc["meetings"] = {}
    return doc


def save_seen(state, path=None):
    path = path or SEEN_FILE
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump(state, f, indent=1, sort_keys=True)
    os.replace(tmp, path)


# ------------------------------------------------------------------ helpers

def meet_code(location):
    """Bare Meet id from a location string (same shape the app extracts)."""
    m = MEET_RE.search(location or "")
    return m.group(1) if m else None


def parse_when(value):
    """ISO-ish string -> aware UTC datetime; None when unparseable."""
    if not value:
        return None
    try:
        dt = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)


def window(m):
    """(start, end) for a meeting record; end defaults to start+DURATION."""
    start = parse_when(m.get("start"))
    if start is None:
        return None
    end = parse_when(m.get("end")) or start + timedelta(seconds=DURATION_DEFAULT_S)
    return start, end


def clean_segments(raw):
    """Gateway segments -> the {speaker, text, start} shape the app renders."""
    out = []
    for seg in raw if isinstance(raw, list) else []:
        if not isinstance(seg, dict):
            continue
        out.append({
            "speaker": str(seg.get("speaker") or ""),
            "text": str(seg.get("text") or "").strip(),
            "start": seg.get("start") if isinstance(seg.get("start"), (int, float)) else None,
        })
    return out


def render_line(seg):
    """`speaker: text` with the `spk-` prefix stripped -- byte-for-byte the
    app's RecorderStore.render."""
    speaker = str(seg.get("speaker") or "").replace("spk-", "").strip()
    if not speaker:
        speaker = "Unknown"
    return "%s: %s" % (speaker, seg.get("text") or "")


# ------------------------------------------------------------------ gateway

def _send(method, url, headers, body=None):
    """One HTTP exchange -> (status, raw bytes); status 0 = transport error."""
    req = urllib.request.Request(url, data=body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT_S) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        try:
            return e.code, e.read()
        except OSError:
            return e.code, b""
    except (urllib.error.URLError, OSError, ValueError) as e:
        return 0, str(e).encode()


def _exchange(method, url, headers, body, _send=None):
    """One HTTP exchange -> (status, parsed-json dict)."""
    sender = _send if _send is not None else _send_default
    status, raw = sender(method, url, headers, body)
    try:
        doc = json.loads(raw.decode()) if raw else {}
    except (ValueError, UnicodeDecodeError):
        doc = {}
    if not isinstance(doc, dict):
        doc = {"value": doc}
    return status, doc


def _send_default(*a, **k):
    return _send(*a, **k)


def gateway(method, path, key, base=None, payload=None, _send=None):
    """One gateway call, X-API-Key auth (the app's `request`)."""
    url = (base or gateway_url()).rstrip("/") + path
    return _exchange(method, url, {"X-API-Key": key or "", "Accept": "application/json"},
                     json.dumps(payload).encode() if payload is not None else None,
                     _send)


def running_row(doc, code):
    """The `running` row for one meeting id (0.12 `running`, 0.10 alias)."""
    rows = doc.get("running")
    if not isinstance(rows, list):
        rows = doc.get("running_bots")
    for row in rows if isinstance(rows, list) else []:
        if not isinstance(row, dict):
            continue
        if str(row.get("native_meeting_id") or row.get("native_id") or "") == code:
            return row
    return None


def row_status(row):
    return str(row.get("normalized_status") or row.get("status") or "")


# --------------------------------------------------------------------- llm

def llm_config(seen=None):
    """(url, key, model) for the suggestion LLM; model None = must discover."""
    url = (os.environ.get(LLM_URL_ENV, "").strip().rstrip("/")
           or secret(LLM_URL_SECRET) or DEFAULT_LLM_URL).rstrip("/")
    key = secret(LLM_KEY_SECRET, LLM_KEY_ENV)
    model = os.environ.get(LLM_MODEL_ENV, "").strip() or secret(LLM_MODEL_SECRET)
    if not model and isinstance(seen, dict):
        model = seen.get("llm_model") or None
    return url, key, model or None


def llm_discover_model(url, key, _send=None):
    status, doc = _exchange("GET", url + "/models",
                            {"Authorization": "Bearer %s" % key} if key else {}, None, _send)
    data = doc.get("data")
    if status == 200 and isinstance(data, list) and data:
        first = data[0]
        return str(first.get("id") or "") or None if isinstance(first, dict) else None
    return None


LLM_SYSTEM = ("You assist during a live meeting. Given the transcript tail, decide if "
              "there is a concrete follow-up question, decision or action worth raising "
              "right now. Reply with that one short sentence. If nothing is worth "
              "raising, reply exactly READY.")


def llm_suggest(lines, url, key, model, _send=None):
    """Transcript tail -> one suggestion sentence, or None for 'nothing now'."""
    payload = {
        "model": model,
        "messages": [
            {"role": "system", "content": LLM_SYSTEM},
            {"role": "user", "content": "\n".join(lines[-TAIL_LINES:]) or "(silent so far)"},
        ],
        "max_tokens": 120,
        "temperature": 0.3,
        "chat_template_kwargs": {"thinking": False},
    }
    headers = {"Content-Type": "application/json", "Accept": "application/json"}
    if key:
        headers["Authorization"] = "Bearer %s" % key
    status, doc = _exchange("POST", url + "/chat/completions", headers,
                            json.dumps(payload).encode(), _send)
    if status != 200:
        return None, "http %s" % status
    try:
        text = doc["choices"][0]["message"]["content"]
    except (KeyError, IndexError, TypeError):
        return None, "malformed completion"
    text = (text or "").strip()
    if not text or text.upper().startswith("READY"):
        return None, None
    return " ".join(text.split())[:300], None


# ------------------------------------------------------- engine record step

def _arm_meeting(mid, flow_id, step):
    """Write the armed marker for one meeting (the redo-safe stage gate)."""
    seen = load_seen()
    seen.setdefault("meetings", {}).setdefault(mid, {})["armed"] = {
        "flow": flow_id,
        "bot_name": str(step.get("bot_name") or "").strip() or BOT_NAME_DEFAULT,
        "platform": str(step.get("platform") or "").strip() or PLATFORM_DEFAULT,
        "lead_s": step.get("lead_s"),
        "ts": now(),
    }
    save_seen(seen)
    return seen


def step_record(flow, step, ctx):
    """Engine `record` step: arm the scheduler for this message's meeting.

    An optional ``meeting_id`` in the step pins the meeting outright (the
    adopt path); without it the meeting draft is resolved from the matched
    message id / source_msg_id as before.
    """
    state = meeting.load_state(MEETINGS_STATE)
    meetings = state.get("meetings", {})
    mid = str(ctx["msg"].get("id") or ctx["msg_id"])
    m = meetings.get(mid)
    if m is None:
        for key, cand in meetings.items():
            if str(cand.get("source_msg_id") or "") == mid:
                mid, m = key, cand
                break
    pin = str(step.get("meeting_id") or "").strip()
    if pin:
        mid, m = pin, meetings.get(pin)
    if m is None:
        return {"status": "skipped",
                "detail": "no meeting draft for message %s" % mid}
    code = meet_code(m.get("location"))
    if not code:
        return {"status": "skipped",
                "detail": "meeting %s has no meet link to record" % mid}
    if ctx.get("dry"):
        return {"status": "ok",
                "detail": "dry-run: would arm recorder for %s (meet %s)" % (mid, code)}
    _arm_meeting(mid, flow["id"], step)
    return {"status": "ok", "detail": "recorder armed for %s (meet %s)" % (mid, code)}


# --------------------------------------------------- template / offer / adopt

def _id_slug(s):
    slug = re.sub(r"[^A-Za-z0-9._-]+", "_", str(s)).strip("._-")
    return (slug or "meeting")[:60]


def _words(text, limit):
    return " ".join(str(text or "").split()[:limit])


def load_template(path=None):
    """The canonical meeting-recorder flow, engine-validated. Lazy engine
    import: engine imports this module at load time."""
    import engine  # noqa: circular-safe at call time (engine -> recorder)
    with open(path or TEMPLATE_PATH) as f:
        flow = json.load(f)
    engine.validate_flow(flow)
    return flow


def instantiated(mid, m, template=None, skip=(), keep=(), subject=None):
    """Template -> the concrete flow for one meeting. Pure.

    Binding: the flow id is ``meeting-recorder-<slug(mid)>`` (idempotency
    anchor), the record step carries ``meeting_id`` and the match keys on the
    meeting title's words, so later mail in the meeting's thread re-arms the
    same meeting via the pinned step.
    """
    import engine  # lazy, see load_template
    m = m or {}
    flow = copy.deepcopy(template) if template is not None else load_template()
    title = str(m.get("title") or "(untitled meeting)")
    flow["id"] = "%s-%s" % (TEMPLATE_ID, _id_slug(mid))
    flow["name"] = _words("Meeting recorder: %s" % title, 60)
    for step in flow["steps"]:
        if step.get("type") == "record":
            step["meeting_id"] = str(mid)
            break
    if subject:
        if isinstance(subject, str):
            subject = subject.split(",")
        toks = [str(t).strip() for t in subject if str(t).strip()]
    else:
        toks = [t.lower() for t in re.split(r"[^A-Za-z0-9]+", title)
                if len(t) >= 3][:3]
    flow["match"] = {"subject": toks or ["meeting"], "from": [], "participant": []}
    steps = flow["steps"]
    if keep:
        keep = {str(k).strip() for k in keep if str(k).strip()}
        steps = [s for s in steps if s.get("type") in keep]
    if skip:
        skip = {str(s).strip() for s in skip if str(s).strip()}
        steps = [s for s in steps if s.get("type") not in skip]
    if not steps:
        raise engine.FlowError("adopt: step overrides removed every step")
    flow["steps"] = steps
    engine.validate_flow(flow)
    engine.normalize(flow)
    return flow


def offer_card(mid, m, template=None, skip=(), keep=(), bot="hermes",
               link=None, now=None):
    """The 'Record & follow up' card for one meeting. Pure; the exact shape
    the app's feed path renders: title / evidence / importance / bot / meta,
    with meta.steps carrying the pipeline the adoption will run."""
    m = m or {}
    flow = instantiated(mid, m, template=template, skip=skip, keep=keep)
    steps = ["%s" % STEP_SUMMARY.get(s["type"], s["type"]) for s in flow["steps"]]
    verbs = ", ".join(STEP_VERB.get(s["type"], "runs %s" % s["type"])
                      for s in flow["steps"])
    evidence = verbs
    start = parse_when(m.get("start"))
    if start and (now is None or start > now):
        mins = (start - (now or start)).total_seconds() / 60.0 if now else None
        if mins is not None:
            evidence += "; starts in %s" % (
                "%dm" % round(max(mins, 1), 0) if mins < 60
                else "%dh" % round(mins / 60.0, 0))
    evidence = _words(evidence, EVIDENCE_WORDS)
    return {
        "id": "meet:record:%s" % mid,
        "kind": "record",
        "title": _words("Record & follow up: %s" % m.get("title"), TITLE_WORDS),
        "evidence": evidence,
        "importance": 0.85,
        "bot": bot,
        "meta": {
            "meeting_id": str(mid),
            "link": link if link is not None else str(m.get("location") or ""),
            "start": m.get("start") or "",
            "template": TEMPLATE_ID,
            "flow": flow["id"],
            "steps": steps,
        },
    }


def adopt(mid, flows_path, template=None, skip=(), keep=(), subject=None,
          dry_run=False, via="recorder-adopt"):
    """Instantiate the template for ``mid`` into the live flow set and arm.

    Idempotent per meeting: author.arm merges with replace=True under the
    derived flow id, so a re-adopt updates the flow in place and rewrites the
    same armed marker -- never duplicates.  Returns (flow, info).
    """
    import author  # lazy: reuses the audited arm/merge path
    state = meeting.load_state(MEETINGS_STATE)
    m = state.get("meetings", {}).get(str(mid))
    if m is None:
        raise SystemExit("no meeting %s in %s" % (mid, MEETINGS_STATE))
    flow = instantiated(mid, m, template=template, skip=skip, keep=keep,
                        subject=subject)
    code = meet_code(m.get("location"))
    if dry_run:
        return flow, {"dry-run": True, "meeting": str(mid), "flow": flow["id"],
                      "steps": [s["type"] for s in flow["steps"]],
                      "match_subject": flow["match"]["subject"], "meet": code,
                      "would": "merge into %s, then arm the recorder" % flows_path}
    fid, how = author.arm(copy.deepcopy(flow), flows_path, replace=True, via=via)
    _arm_meeting(str(mid), fid, next(
        (s for s in flow["steps"] if s.get("type") == "record"), {}))
    return flow, {"meeting": str(mid), "flow": fid, "how": how,
                  "steps": [s["type"] for s in flow["steps"]], "meet": code}


# ---------------------------------------------------------------- scheduler

def _file_transcript(mid, m, segments, state, meetings_path, st):
    m["recording"] = {
        "source": "vexa",
        "segments": segments,
        "segment_count": len(segments),
        "fetched_at": now(),
    }
    meeting.save_state(meetings_path, state)
    st["transcripted"] = now()
    st["segments"] = len(segments)


def _active_live_row(code, platform, key, base, _send=None):
    """The gateway's live bot row for this meeting, when one is up."""
    status, doc = gateway("GET", "/bots/status?platform=%s" % platform,
                          key, base, _send=_send)
    if status != 200:
        return None
    row = running_row(doc, code)
    if row is None or row_status(row) not in LIVE_STATUSES:
        return None
    return row


def poll(dry_run=False, now_dt=None, _send=None, base=None, key=None,
         meetings_path=None, seen_path=None, log=True):
    """One scheduler + live pass. Returns (requested, transcripted, live_rows)."""
    now_dt = now_dt or datetime.now(timezone.utc)
    key = key if key is not None else secret(KEY_SECRET, "VEXA_API_KEY")
    base = base or gateway_url()
    meetings_path = meetings_path or MEETINGS_STATE
    state = meeting.load_state(meetings_path)
    meetings = state.get("meetings", {})
    seen = load_seen(seen_path)
    sseen = seen.setdefault("meetings", {})
    requested = transcripted = live_rows = 0
    actions = []

    for mid, m in sorted(meetings.items()):
        code = meet_code(m.get("location"))
        if not code:
            continue
        st = sseen.setdefault(mid, {})
        armed = st.get("armed")
        if not isinstance(armed, dict):
            continue
        platform = armed.get("platform") or PLATFORM_DEFAULT
        bot_name = armed.get("bot_name") or BOT_NAME_DEFAULT
        try:
            lead = float(armed.get("lead_s") if armed.get("lead_s") is not None
                         else LEAD_S_DEFAULT)
        except (TypeError, ValueError):
            lead = float(LEAD_S_DEFAULT)
        win = window(m)
        if win is None:
            if not st.get("window_noted"):
                actions.append("window-unknown %s (start unparsable; not scheduled)" % mid)
                st["window_noted"] = now()
            continue
        start, end = win
        open_from = start - timedelta(seconds=lead)
        close_at = end + timedelta(seconds=GRACE_S_DEFAULT)

        # 1. bot request, once per meeting
        fresh = False
        if not st.get("requested"):
            if not (open_from <= now_dt <= close_at):
                continue
            if not key:
                actions.append("request-blocked %s (no %s secret stored)"
                               % (mid, KEY_SECRET))
                st.setdefault("key_noted", now())
                continue
            if dry_run:
                actions.append("would request bot %s meet=%s bot=%s"
                               % (mid, code, bot_name))
                continue
            status, doc = gateway("POST", "/bots", key, base,
                                  payload={"platform": platform,
                                           "native_meeting_id": code,
                                           "bot_name": bot_name},
                                  _send=_send)
            if 200 <= status < 300:
                st["requested"] = now()
                st["request"] = {"platform": platform, "native_meeting_id": code,
                                 "bot_name": bot_name, "status": status}
                requested += 1
                fresh = True
                actions.append("bot-requested %s meet=%s bot=%s (%s)"
                               % (mid, code, bot_name, status))
            else:
                if status == 409:
                    # 409 = a bot is already up for this meeting (app toggle,
                    # a previous engine life, or a parallel worker).  Adopt it
                    # instead of retrying forever: the recording must not be
                    # duplicated and must not be lost.
                    row = _active_live_row(code, platform, key, base, _send=_send)
                    if row is not None:
                        st["requested"] = now()
                        st["request"] = {"platform": platform,
                                         "native_meeting_id": code,
                                         "bot_name": str(row.get("data", {}).get(
                                             "meet_respawn", {}).get(
                                             "spawn", {}).get("bot_name")
                                             or bot_name),
                                         "status": status, "adopted": True}
                        actions.append("bot-adopted %s meet=%s (%s)"
                                       % (mid, code, row_status(row)))
                        continue
                detail = doc.get("detail") or doc or "transport"
                actions.append("request-failed %s meet=%s http %s"
                               % (mid, code, status))
                st["last_error"] = "request http %s: %s" % (status, str(detail)[:120])
                continue  # retry next cycle

        if st.get("transcripted") or fresh:
            continue  # just requested: status/transcript legs wait for the next pass
        if not st.get("requested"):
            continue

        # 2. live leg while the bot is on the call
        req_ts = parse_when(st.get("requested")) or now_dt
        row = None
        seen_ok = False
        if not dry_run:
            status, doc = gateway("GET", "/bots/status?platform=%s" % platform,
                                  key, base, _send=_send)
            seen_ok = status == 200
            row = running_row(doc, code) if seen_ok else None
            if row is not None and row_status(row) in LIVE_STATUSES:
                live, noted = _live_pass(mid, code, platform, key, base, st, seen,
                                         now_dt, _send)
                live_rows += live
                if live or noted:
                    if log:
                        runlog.log(WORKFLOW, [mid], noted,
                                   "live transcript +%d segment(s)" % live
                                   if live else "live leg: no new segments")

        # 3. finalize: transcript once the meeting is over
        gone = seen_ok and row is None
        ended = now_dt > close_at or (gone and now_dt >= req_ts + timedelta(seconds=GONE_GRACE_S))
        if not ended:
            continue
        if dry_run:
            actions.append("would fetch transcript %s meet=%s" % (mid, code))
            continue
        status, doc = gateway("GET", "/transcripts/%s/%s" % (platform, code),
                              key, base, _send=_send)
        if status == 200:
            segments = clean_segments(doc.get("segments"))
            _file_transcript(mid, m, segments, state, meetings_path, st)
            transcripted += 1
            actions.append("transcript-filed %s segments=%d" % (mid, len(segments)))
        elif status == 404:
            _file_transcript(mid, m, [], state, meetings_path, st)
            transcripted += 1
            actions.append("transcript-none %s (gateway has none; closed)" % mid)
        else:
            st["last_error"] = "transcript http %s" % status
            actions.append("transcript-retry %s http %s" % (mid, status))

    dirty = any(st for st in sseen.values())
    if dirty and not dry_run:
        seen["updated"] = now()
        save_seen(seen, seen_path)
    if actions and log and not dry_run:
        runlog.log(WORKFLOW, [], actions, "recorder poll: requested=%d transcripted=%d live=%d"
                   % (requested, transcripted, live_rows))
    if dry_run and log:
        for a in actions:
            print("would %s" % a if not a.startswith("would") else a)
    return requested, transcripted, live_rows


def _live_pass(mid, code, platform, key, base, st, seen, now_dt, _send=None):
    """Transcript delta + at most one suggestion, for one live meeting.

    Returns (new_count, extra_actions); the runlog row is the caller's."""
    status, doc = gateway("GET", "/transcripts/%s/%s" % (platform, code),
                          key, base, _send=_send)
    if status != 200:
        return 0, []
    segments = clean_segments(doc.get("segments"))
    seen_count = int(st.get("live_count") or 0)
    new = segments[seen_count:]
    extra = []
    if new:
        st["live_count"] = len(segments)
        st["last_live"] = now()
        for seg in new[-MAX_LIVE_ACTIONS:]:
            extra.append("live %s %s" % (mid, render_line(seg)))
    elif int(st.get("suggested_at") or 0):
        return 0, extra  # already suggested; nothing new to say
    # suggestion leg: on new segments, or once as soon as the model is known
    # even if the discovery landed on a quiet pass (the call must not end
    # without its follow-up suggestion just because no word was spoken in
    # that particular poll)
    url, llm_key, model = llm_config(seen)
    suggested_at = int(st.get("suggested_at") or 0)
    if model is None:
        model = llm_discover_model(url, llm_key, _send)
        if model:
            seen["llm_model"] = model
    if model is None:
        if not st.get("followup_noted") and len(segments) >= SUGGEST_EVERY:
            extra.append("ready-for-follow-up %s (llm unconfigured; transcript tail "
                         "%d lines available)" % (mid, min(len(segments), TAIL_LINES)))
            st["followup_noted"] = True
        return len(new), extra
    if len(segments) - suggested_at >= SUGGEST_EVERY or not suggested_at:
        text, err = llm_suggest([render_line(s) for s in segments], url, llm_key,
                                model, _send)
        if text:
            extra.append("suggestion %s: %s" % (mid, text))
            st["suggested_at"] = len(segments)
            st.pop("followup_noted", None)
        elif err:
            st["llm_error"] = str(err)[:120]
    return len(new), extra


# ---------------------------------------------------------------------- cli

def cmd_poll(args):
    requested, transcripted, live = poll(dry_run=args.dry_run)
    print("recorder: requested=%d transcripted=%d live_rows=%d%s"
          % (requested, transcripted, live, " (dry-run)" if args.dry_run else ""))
    return 0


def cmd_watch(args):
    import time
    for cycle in range(args.max_cycles):
        requested, transcripted, live = poll()
        print("watch cycle %d: requested=%d transcripted=%d live_rows=%d"
              % (cycle + 1, requested, transcripted, live))
        if cycle + 1 < args.max_cycles:
            time.sleep(args.interval)
    return 0


def cmd_arm(args):
    seen = load_seen()
    st = seen.setdefault("meetings", {}).setdefault(args.meeting_id, {})
    st["armed"] = {"flow": "manual", "bot_name": args.bot_name or BOT_NAME_DEFAULT,
                   "platform": args.platform or PLATFORM_DEFAULT, "ts": now()}
    save_seen(seen)
    print("armed %s (bot=%s platform=%s)" % (args.meeting_id, st["armed"]["bot_name"],
                                             st["armed"]["platform"]))
    return 0


def cmd_offer(args):
    state = meeting.load_state(MEETINGS_STATE)
    mid = str(args.meeting)
    m = state.get("meetings", {}).get(mid)
    if m is None:
        print("no meeting %s in %s" % (mid, MEETINGS_STATE))
        return 1
    skip = args.skip.split(",") if args.skip else ()
    keep = args.keep.split(",") if args.keep else ()
    card = offer_card(mid, m, template=load_template(args.template)
                      if args.template else None,
                      skip=skip, keep=keep,
                      now=datetime.now(timezone.utc))
    if args.json:
        print(json.dumps(card, indent=1))
        return 0
    print("offer %s (importance %.2f, bot %s)" %
          (card["id"], card["importance"], card["bot"]))
    print("  title: %s" % card["title"])
    print("  evidence: %s" % card["evidence"])
    print("  steps it will run:")
    for i, s in enumerate(card["meta"]["steps"], 1):
        print("    %d. %s" % (i, s))
    print("  confirm: recorder.py adopt --meeting %s" % mid)
    print("  edit:    recorder.py adopt --meeting %s --skip notify"
          "   # or --keep record" % mid)
    return 0


def cmd_adopt(args):
    skip = args.skip.split(",") if args.skip else ()
    keep = args.keep.split(",") if args.keep else ()
    flow, info = adopt(args.meeting, args.flows,
                       template=load_template(args.template)
                       if args.template else None,
                       skip=skip, keep=keep, subject=args.subject,
                       dry_run=args.dry_run)
    if info.get("dry-run"):
        print("dry-run adopt for meeting %s" % info["meeting"])
    else:
        print("adopted flow %s (%s) for meeting %s; recorder armed"
              % (info["flow"], info["how"], info["meeting"]))
    print("  steps: %s" % " -> ".join(info["steps"]))
    print("  match subject: %s" % ", ".join(info.get("match_subject")
                                            or flow["match"]["subject"]))
    print("  meet: %s" % (info["meet"] or "(none on file)"))
    if info.get("dry-run"):
        print("  would: %s" % info["would"])
        print("  confirm: recorder.py adopt --meeting %s" % info["meeting"])
    return 0


def cmd_store_key(args):
    with open(os.path.expanduser(args.key_file)) as f:
        value = f.read().strip()
    if not value:
        print("key file is empty")
        return 1
    where = attach.store_password(args.name, value)
    print("stored secret %r in %s (len %d)" % (args.name, where, len(value)))
    return 0


def cmd_verify(args):
    key = secret(KEY_SECRET, "VEXA_API_KEY")
    if not key:
        print("no gateway key (store with: recorder.py store-key --key-file F)")
        return 1
    print("gateway key: present (len %d)" % len(key))
    status, _ = gateway("GET", "/bots", key)
    print("gateway GET /bots: %s" % status)
    status, _ = gateway("GET", "/agent/claims", key)  # agent domain via the edge
    print("agent-api via edge GET /agent/claims: %s" % status)
    ok = status == 200
    print("verify: %s" % ("ok" if ok else "FAILED"))
    return 0 if ok else 1


def cmd_status(args):
    seen = load_seen()
    rows = seen.get("meetings", {})
    if not rows:
        print("(no recorder state)")
        return 0
    for mid, st in sorted(rows.items()):
        marks = ",".join(k for k in ("armed", "requested", "transcripted") if st.get(k))
        print("%s  [%s] live_count=%s segments=%s" %
              (mid, marks or "-", st.get("live_count", 0), st.get("segments", "-")))
    return 0


def main():
    ap = argparse.ArgumentParser(description="meeting recorder link (vexa)")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("poll", help="one scheduler + live pass")
    p.add_argument("--dry-run", action="store_true")
    p = sub.add_parser("watch", help="standalone live loop")
    p.add_argument("--interval", type=int, default=20)
    p.add_argument("--max-cycles", type=int, default=30)
    p = sub.add_parser("arm", help="arm the scheduler for one meeting id")
    p.add_argument("meeting_id")
    p.add_argument("--bot-name")
    p.add_argument("--platform")
    p = sub.add_parser("offer", help="the editable 'Record & follow up' offer")
    p.add_argument("--meeting", required=True)
    p.add_argument("--template")
    p.add_argument("--skip", help="comma-separated step types to drop")
    p.add_argument("--keep", help="comma-separated step types to keep")
    p.add_argument("--json", action="store_true")
    p = sub.add_parser("adopt", help="instantiate the template (idempotent)")
    p.add_argument("--meeting", required=True)
    p.add_argument("--flows", default=paths.FLOWS_FILE)
    p.add_argument("--template")
    p.add_argument("--skip")
    p.add_argument("--keep")
    p.add_argument("--subject", help="comma-separated match subject tokens")
    p.add_argument("--dry-run", action="store_true")
    p = sub.add_parser("store-key", help="store a secret into the vault-first store")
    p.add_argument("--key-file", required=True)
    p.add_argument("--name", default=KEY_SECRET)
    sub.add_parser("verify", help="check gateway + agent credentials")
    sub.add_parser("status", help="show recorder markers (names only)")
    a = ap.parse_args()
    return {"poll": cmd_poll, "watch": cmd_watch, "arm": cmd_arm,
            "offer": cmd_offer, "adopt": cmd_adopt,
            "store-key": cmd_store_key, "verify": cmd_verify,
            "status": cmd_status}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
