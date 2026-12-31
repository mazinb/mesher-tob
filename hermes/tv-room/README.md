# TV Room (Hermes bot)

Hermes profile for the living-room Mac mini + Samsung TV + Handsfree photo wall and phone remote.

## Quick setup (phone)

1. Install **Local Agent** TestFlight **1.0 (65)+**.
2. Connect the **living-room Mac** in Settings (same machine as `zoros-Mac-mini.local`).
3. **Bots → New bot**
   - **Name:** `tv-room`
   - **Description:** Living-room Samsung TV, photo wall, Handsfree overlay, phone remote.
   - **Soul:** paste [`SOUL.md`](SOUL.md).
4. Open **tv-room → ⋯ → Routines → Add**
   - **Name:** `Update photo wall`
   - **Schedule:** `every sunday at 10am`
   - **Prompt:** copy from [`profile.json`](profile.json) → `routines[0].prompt`.

## CLI setup (if gateway token is available)

```bash
export HERMES_GATEWAY_URL=http://127.0.0.1:9120
export HERMES_DASHBOARD_TOKEN=…
./install.sh
```

## Related code

- **Handsfree-Harness** `cursor/tv-phone-remote` — `mac/tv/`, `mac/remote/`, `tv_quick.py`
- **mesher-tob-artifacts** `main` — Local Agent `RemoteView` TV Remote