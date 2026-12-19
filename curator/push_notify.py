#!/usr/bin/env python3
"""Direct APNs push helper for gmail-workflows (reuses ~/.hermes/plans/push.json + devices.json).

Stdlib-only (openssl + curl --http2), sharing the cached ES256 JWT with plan.py so
we never trip Apple's 20-minute JWT refresh limit. Gracefully no-ops when APNs
config or registered devices are absent (e.g. in unit tests or offline).
"""
import base64
import contextlib
import fcntl
import json
import os
import subprocess
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path

HERMES_HOME = Path(os.environ.get("HERMES_HOME") or Path.home() / ".hermes")
PLANS_DIR = Path(os.environ.get("HERMES_PLANS_DIR") or HERMES_HOME / "plans")
DEVICES_FILE = PLANS_DIR / "devices.json"
PUSH_CONF_FILE = PLANS_DIR / "push.json"
JWT_CACHE_FILE = PLANS_DIR / ".apns-jwt"

APNS_HOSTS = {
    "production": "api.push.apple.com",
    "sandbox": "api.sandbox.push.apple.com",
}


def _b64(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def _apns_jwt(conf, jwt_cache_path=None):
    cache = Path(jwt_cache_path) if jwt_cache_path else JWT_CACHE_FILE
    try:
        c = json.loads(cache.read_text())
        if c.get("kid") == conf["key_id"] and time.time() - c.get("iat", 0) < 3000:
            return c["jwt"]
    except Exception:
        pass
    iat = int(time.time())
    head = _b64(json.dumps({"alg": "ES256", "kid": conf["key_id"]}).encode())
    body = _b64(json.dumps({"iss": conf["team_id"], "iat": iat}).encode())
    key_path = os.path.expanduser(conf["key_path"])
    der = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", key_path],
        input=(head + "." + body).encode(),
        capture_output=True,
        check=True,
    ).stdout

    def rd(b, k):
        if b[k] != 2:
            raise ValueError("bad DER")
        n = b[k + 1]
        return int.from_bytes(b[k + 2:k + 2 + n], "big"), k + 2 + n

    r, k = rd(der, 2 if der[1] < 0x80 else 3)
    s_, _ = rd(der, k)
    jwt = head + "." + body + "." + _b64(r.to_bytes(32, "big") + s_.to_bytes(32, "big"))
    try:
        cache.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=str(cache.parent), prefix=".apns-")
        with os.fdopen(fd, "w") as f:
            json.dump({"kid": conf["key_id"], "iat": iat, "jwt": jwt}, f)
        os.chmod(tmp, 0o600)
        os.replace(tmp, cache)
    except Exception:
        pass
    return jwt


def live_devices(devices_path=None):
    p = Path(devices_path) if devices_path else DEVICES_FILE
    try:
        d = json.loads(p.read_text())
        return [
            x for x in d.get("devices", [])
            if isinstance(x, dict) and x.get("token") and x.get("enabled", True) and not x.get("dead")
        ]
    except Exception:
        return []


def _mark_dead(tokens, devices_path=None):
    if not tokens:
        return
    p = Path(devices_path) if devices_path else DEVICES_FILE
    lock = p.with_name(".devices.json.lock")
    iso = datetime.now(timezone.utc).isoformat(timespec="minutes")
    with open(lock, "a+") as fh:
        fcntl.flock(fh, fcntl.LOCK_EX)
        try:
            d = json.loads(p.read_text())
            for x in d.get("devices", []):
                if x.get("token") in tokens:
                    x["dead"] = tokens[x["token"]] + " " + iso
            fd, tmp = tempfile.mkstemp(dir=str(p.parent), prefix=".devices-")
            with os.fdopen(fd, "w") as f:
                json.dump(d, f, indent=1)
            os.chmod(tmp, 0o644)
            os.replace(tmp, p)
        finally:
            fcntl.flock(fh, fcntl.LOCK_UN)


def send_chat_prompt(title, body, prompt, thread, extra=None, auto_send=True,
                     dry_run=False, devices=None, push_conf_path=None,
                     devices_path=None, jwt_cache_path=None, _transport=None):
    """Send an APNs alert that opens a Hermes chat pre-seeded with prompt.

    Returns list of (device_name, http_status, reason). Never raises on missing
    APNs config or network failure so mail cycles stay resilient.
    """
    if dry_run or (os.environ.get('PYTEST_CURRENT_TEST') and _transport is None):
        return []
    devs = live_devices(devices_path) if devices is None else devices
    if not devs:
        return []
    conf_p = Path(push_conf_path) if push_conf_path else PUSH_CONF_FILE
    if _transport is None:
        try:
            conf = json.loads(conf_p.read_text())
            jwt = _apns_jwt(conf, jwt_cache_path=jwt_cache_path)
        except Exception:
            return []
    else:
        conf, jwt = {"topic": "com.getzoro.localagent"}, "test-jwt"

    out, dead = [], {}
    for d in devs:
        aps = {
            "alert": {"title": title, "body": body},
            "sound": "default",
            "thread-id": thread,
        }
        hermes_obj = {
            "kind": "chat_prompt",
            "title": title,
            "prompt": prompt,
            "auto_send": bool(auto_send),
            "machine": d.get("machine", ""),
        }
        if extra:
            hermes_obj.update(extra)
        payload = {"aps": aps, "hermes": hermes_obj}
        host = APNS_HOSTS.get(d.get("env", "production"), APNS_HOSTS["production"])
        topic = d.get("bundle") or conf.get("topic", "com.getzoro.localagent")
        if _transport is not None:
            status, reason = _transport(d, payload, host, topic)
        else:
            try:
                r = subprocess.run(
                    [
                        "curl", "-s", "--http2", "--max-time", "20", "-o", "-",
                        "-w", "\n%{http_code}",
                        "-H", "authorization: bearer " + jwt,
                        "-H", "apns-topic: " + topic,
                        "-H", "apns-push-type: alert",
                        "-H", "apns-priority: 10",
                        "--data-binary", json.dumps(payload),
                        f"https://{host}/3/device/{d['token']}",
                    ],
                    capture_output=True, text=True, timeout=30,
                ).stdout
                resp, _, code = r.rpartition("\n")
                status = int(code or 0)
                reason = ""
                if resp.strip():
                    with contextlib.suppress(Exception):
                        reason = json.loads(resp).get("reason", "")
            except Exception as e:
                status, reason = 0, type(e).__name__
        if status == 410 or reason in ("Unregistered", "DeviceTokenNotForTopic"):
            dead[d["token"]] = reason or str(status)
        out.append((d.get("name") or d["token"][:8], status, reason))
    if dead and _transport is None:
        with contextlib.suppress(Exception):
            _mark_dead(dead, devices_path=devices_path)
    return out
