#!/bin/bash
# Create the TV Room Hermes profile + weekly photo routine on a machine that
# already runs Hermes gateway with webapp (see ios/README.md).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
NAME=tv-room

if ! command -v python3 >/dev/null; then
  echo "python3 required"
  exit 1
fi

GATEWAY_URL="${HERMES_GATEWAY_URL:-}"
TOKEN="${HERMES_DASHBOARD_TOKEN:-${HERMES_TOKEN:-}}"
if [[ -z "$GATEWAY_URL" || -z "$TOKEN" ]]; then
  cat <<EOF
Set HERMES_GATEWAY_URL (e.g. http://127.0.0.1:9120 or https://your-tailscale-host:9120)
and HERMES_DASHBOARD_TOKEN or HERMES_TOKEN, then re-run:

  export HERMES_GATEWAY_URL=...
  export HERMES_DASHBOARD_TOKEN=...
  $0

Or create the bot in Local Agent: Bots → New bot
  Name: tv-room
  Description: Living-room Samsung TV, photo wall, Handsfree overlay, phone remote.
  Soul: paste hermes/tv-room/SOUL.md

Then Routines → Add:
  Name: Update photo wall
  Schedule: every sunday at 10am
  Prompt: (from profile.json routines[0].prompt)
EOF
  exit 0
fi

SOUL="$(cat "$ROOT/SOUL.md")"
DESC="Living-room Samsung TV, photo wall, Handsfree overlay, and phone remote."

python3 - "$GATEWAY_URL" "$TOKEN" "$NAME" "$DESC" "$SOUL" "$ROOT/profile.json" <<'PY'
import json, os, sys, urllib.request

url, token, name, desc, soul, manifest_path = sys.argv[1:7]
manifest = json.load(open(manifest_path))

def rpc(method, params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    req = urllib.request.Request(
        url.rstrip("/") + "/api/rpc",
        data=body,
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=120) as resp:
        out = json.load(resp)
    if "error" in out:
        raise SystemExit(out["error"])
    return out.get("result")

print("Creating profile", name)
try:
    rpc("profiles.create", {"name": name, "description": desc, "soul": soul, "share_auth": True, "mirror_credentials": True})
except SystemExit as e:
    msg = str(e)
    if "exist" not in msg.lower():
        raise
    print("Profile already exists, continuing")

for job in manifest.get("routines", []):
    print("Adding routine", job["name"])
    rpc(
        "cron.manage",
        {
            "action": "add",
            "profile": name,
            "name": job["name"],
            "schedule": job["schedule"],
            "prompt": job["prompt"],
        },
    )

print("Done. Open Local Agent → Bots → TV Room.")
PY