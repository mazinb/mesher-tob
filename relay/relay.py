"""Optional single-Hermes-install ASGI relay. Run only behind a trusted TLS terminator."""
import hashlib
import hmac
import json
import os
import re
import sqlite3
import time
import uuid
from contextlib import contextmanager
from pathlib import Path

CATEGORIES = {"reply": "complete", "turn_error": "failed", "approval": "approval",
              "clarify": "question", "input": "question", "sudo": "question",
              "secret": "question", "delivery": "update", "system": "update", "credits": "update"}
LABELS = {"complete": "A reply is ready.", "failed": "A task failed.", "approval": "Approval requested.",
          "question": "Input requested.", "update": "New activity."}


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


class Relay:
    def __init__(self, database, install_hash, device_hashes, send):
        self.database = database
        self.install_hash = install_hash
        self.devices = set(device_hashes)
        self.send = send
        if not self.devices or install_hash in self.devices or not all(
                re.fullmatch("[a-f0-9]{64}", h) for h in self.devices | {install_hash}):
            raise ValueError("Separate installation and device credential hashes required")
        with self.db() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS devices (id TEXT PRIMARY KEY, token TEXT, os TEXT,
                  kinds TEXT, muted TEXT, binding TEXT, renewed INTEGER);
                CREATE TABLE IF NOT EXISTS events (id TEXT PRIMARY KEY, kind TEXT, ts INTEGER, thread TEXT);
            """)

    @contextmanager
    def db(self):
        conn = sqlite3.connect(self.database, timeout=5)
        try:
            with conn:
                yield conn
        finally:
            conn.close()

    def dispatch(self, path, bearer, payload):
        if not isinstance(payload, dict) or not bearer:
            return 400, {}
        key = digest(bearer)
        now = int(time.time())
        if path in ("/notify", "/activity"):
            if not hmac.compare_digest(key, self.install_hash):
                return 401, {}
            if path == "/activity":
                return 200, {"status": "skipped"}
            kind = CATEGORIES.get(str(payload.get("kind")), "update")
            meta = payload.get("hermes")
            sid = meta.get("session_id") if isinstance(meta, dict) else None
            thread = digest(sid) if isinstance(sid, str) and sid else ""
            eid = uuid.uuid4().hex
            # Neither encrypted previews nor arbitrary inbound strings are stored or forwarded.
            with self.db() as db:
                db.execute("DELETE FROM devices WHERE renewed < ?", (now - 30*86400,))
                db.execute("INSERT INTO events VALUES(?,?,?,?)", (eid, kind, now, thread))
                db.execute("DELETE FROM events WHERE ts < ? OR rowid NOT IN (SELECT rowid FROM events ORDER BY rowid DESC LIMIT 100)", (now-604800,))
                rows = db.execute("SELECT id,token,os,kinds,muted,binding FROM devices").fetchall()
            sent = failed = 0
            for device, token, platform, kinds, muted, binding in rows:
                if device not in self.devices or kind not in json.loads(kinds) or thread in json.loads(muted):
                    continue
                try:
                    self.send(platform, token, dict(event=eid, kind=kind, binding=binding, ts=str(now), thread=thread))
                    sent += 1
                except Exception:
                    failed += 1
            return 200, {"status": "sent" if sent else "failed" if failed else "filtered",
                         "sent": sent, "failed": failed}

        if key not in self.devices:
            return 401, {}
        binding = payload.get("binding")
        if not isinstance(binding, str) or not re.fullmatch("[a-f0-9]{64}", binding):
            return 400, {}
        with self.db() as db:
            if path == "/remove":
                db.execute("DELETE FROM devices WHERE id=? AND binding=?", (key, binding))
                return 200, {}
            if path != "/sync":
                return 404, {}
            platform, token = payload.get("os"), payload.get("token")
            kinds, muted = payload.get("kinds"), payload.get("muted", [])
            if (platform not in ("ios", "android") or not isinstance(token, str)
                    or not re.fullmatch("[a-zA-Z0-9_:.-]{32,4096}", token)
                    or platform == "ios" and not re.fullmatch("[a-f0-9]{32,512}", token)
                    or not isinstance(kinds, list) or any(not isinstance(k,str) or k not in LABELS for k in kinds)
                    or not isinstance(muted, list) or any(not isinstance(t,str) or not re.fullmatch("[a-f0-9]{64}",t) for t in muted)):
                return 400, {}
            db.execute("INSERT OR REPLACE INTO devices VALUES(?,?,?,?,?,?,?)",
                       (key, token, platform, json.dumps(kinds), json.dumps(muted), binding, now))
            since = payload.get("since")
            if type(since) is not int or since <= 0:
                return 200, {"events": []}
            rows = db.execute("SELECT id,kind,ts,thread FROM events WHERE ts>=? ORDER BY rowid",
                              (max(since, now-604800),)).fetchall()
            return 200, {"events": [dict(event=e,kind=k,ts=str(t),binding=binding,thread=h) for e,k,t,h in rows
                                     if k in kinds and h not in muted]}


def envelope(platform, token, event):
    if platform == "android":
        return {"message": {"token": token, "data": event, "android": {"priority": "high", "ttl": "300s"}}}
    return {"aps": {"alert": {"title": "Mesher Tob", "body": LABELS[event["kind"]]},
                    "category": "REVIEW" if event["kind"] in ("approval", "question") else "ACTIVITY",
                    "sound": "default", "content-available": 1}, **event}


def send(platform, token, event):
    import httpx
    body = envelope(platform, token, event)
    if platform == "ios":
        import jwt
        now = int(time.time())
        global apple_token, apple_expiry
        if now >= apple_expiry:
            apple_token = jwt.encode({"iss": os.environ["APPLE_TEAM"], "iat": now},
                Path(os.environ["APNS_KEY_FILE"]).read_bytes(), algorithm="ES256", headers={"kid":os.environ["APNS_KEY_ID"]})
            apple_expiry = now + 2400
        host = "api.sandbox.push.apple.com" if os.getenv("APNS_SANDBOX") == "1" else "api.push.apple.com"
        with httpx.Client(http2=True, timeout=5) as client:
            client.post("https://" + host + "/3/device/" + token, json=body,
                headers={"authorization":"bearer "+apple_token, "apns-topic":"com.vikassridhar.hermes",
                         "apns-expiration":str(now+300), "apns-push-type":"alert"}).raise_for_status()
    else:
        import google.auth
        from google.auth.transport.requests import Request
        creds, project = google.auth.default(scopes=["https://www.googleapis.com/auth/firebase.messaging"])
        creds.refresh(Request())
        httpx.post("https://fcm.googleapis.com/v1/projects/"+project+"/messages:send",
                   headers={"Authorization":"Bearer "+creds.token}, json=body, timeout=5).raise_for_status()


apple_token, apple_expiry = "", 0


def create_app():
    from starlette.applications import Starlette
    from starlette.responses import JSONResponse
    from starlette.routing import Route
    from starlette.concurrency import run_in_threadpool
    os.umask(0o077)
    relay = Relay(os.environ["RELAY_DB"], os.environ["INSTALL_SHA256"], os.environ["DEVICE_SHA256"].split(","), send)

    async def handle(request):
        auth = request.headers.get("authorization","")
        if not auth.startswith("Bearer "):
            return JSONResponse({}, status_code=401)
        raw = bytearray()
        async for chunk in request.stream():
            if len(raw)+len(chunk) > 131072:
                return JSONResponse({}, status_code=413)
            raw.extend(chunk)
        try:
            payload = json.loads(raw)
        except (ValueError, RecursionError):
            return JSONResponse({}, status_code=400)
        code, result = await run_in_threadpool(relay.dispatch, request.url.path, auth[7:], payload)
        return JSONResponse(result, status_code=code)

    return Starlette(routes=[Route(p, handle, methods=["POST"]) for p in ("/notify","/activity","/sync","/remove")])
