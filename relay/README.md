# Build 13 notification pilot

This source tree includes an optional relay for one trusted Hermes installation. No remote services, accounts, credentials or DNS records are included. Use the existing Xcode project and the Android project for local builds. Both work in local-alert mode without a relay. Push delivery remains unverified on hardware.

## Decision before deployment

| Option | What it requires | Tradeoff |
| --- | --- | --- |
| Local alerts only | No new infrastructure | Requires an active connection. A suspended or closed app can miss requests. |
| Private relay pilot (recommended) | One operator-controlled HTTPS service per Hermes trust boundary, persistent SQLite storage, APNs and FCM credentials | Provides background delivery and history. The operator owns uptime, access, revocation and retention. |
| Managed or shared relay | Confirmation of support for independent app IDs, or a new multi-tenant service with a durable queue, account isolation and device enrollment | More suitable for wider distribution after a separate design and cost review. |

No hosted relay acceptance was verified for com.vikassridhar.hermes or app.hermes.android. The official connector supports a configurable relay and sends authenticated POST requests to /notify. Some Desktop and TUI sidecar requests bypass its prompt hooks. The app still listens for live gateway requests and refreshes the approval queue on reconnect. See the [connector documentation](https://hermesagent.com/marketplace/hermes-mobile-app-connector) and [source](https://github.com/NousResearch/hermes-official-plugins/tree/main/hermes-mobile-app-connector/push).

Changing the effective relay on an already paired profile can divert existing notifications. Use a separate test installation first. Machine settings → Test connection reads the connector pairing endpoint. Registration in Notifications and tasks contacts only the chosen relay. Neither action changes the Hermes pairing.

## Local tests

From the project root, run python3 tests/mobile_checks.py and python3 relay/test_relay.py with the relay dependencies installed. The latter uses temporary SQLite databases, an in-process HTTP client and a simulated sender. No provider account is needed. There is no dependency on the relay for native compilation.

## Optional setup after infrastructure approval

1. Select an isolated Hermes test installation and decide who will host the relay. Each distinct trust boundary needs separate credentials, database and process. Do not share this single-install prototype between unrelated people. All approved device keys can read the same generic event stream.
2. Prepare a private runtime with Python 3.11 or later and the dependencies in requirements.txt. Place an HTTPS reverse proxy with rate limits and a request size cap in front of the service. Protect the persistent database volume and avoid request body, header and token logging. Use one Uvicorn worker for the pilot. From this directory the application entry point is uvicorn relay:create_app --factory --host 127.0.0.1 --port 8080 --no-access-log.
3. Generate independent high-entropy URL-safe secrets, at least 32 random bytes each. Give the connector its own key through HERMES_MOBILE_PUSH_INSTALL_KEY and set HERMES_MOBILE_PUSH_RELAY_URL to the HTTPS relay origin. Set INSTALL_SHA256 on the relay to the lowercase SHA-256 hex digest of the exact connector key. Set DEVICE_SHA256 to comma-separated lowercase SHA-256 hex digests of separate device keys, one per machine and phone. Set RELAY_DB to an absolute private SQLite path. The phone receives only its own device key. No Hermes login, connector key, preview key or provider signing key belongs in that field.
4. For iOS, enable Push Notifications on the existing App ID and signing profile. Set the user-defined Xcode target build setting MESHER_PUSH_ENTITLEMENTS to Push.entitlements. Verify the signed environment for development and distribution. The relay uses APPLE_TEAM, APNS_KEY_ID and APNS_KEY_FILE (a private APNs signing key path). Set APNS_SANDBOX=1 for development tokens. TestFlight requires production APNs. Use separate pilots for the two token environments.
5. For Android, supply android/app/google-services.json for app.hermes.android before Gradle sync. Enable FCM HTTP v1 for that project. Provide Google application default credentials to the relay with permission to send messages for the same project. Never put a service account key in the Android project.
6. On the phone, open Settings → Machines → the test machine → Notifications and tasks. Allow notifications and set categories and bot mutes. Enter the approved HTTPS relay and device key. Register, then run Sync now. Successful registration confirms only the relay exchange.
7. Confirm delivery from the gateway on both physical devices. Test a normal reply, failure, approval, question, a disabled category, a muted known bot, app lock, a stale request, offline recovery and sign-out. Tap a notification and check the destination with two machines connected. Verify the correct chat opens and an ambiguous session opens Needs attention. Test that no tap alone accepts a request. Repeat after a token change.

## Limits and data handling

- A notification contains a generic event category, timestamp, random event ID, sign-in binding and optional hashed session ID. The relay discards incoming preview fields. Hashes remain linkable metadata. Both devices retain up to 100 history entries per signed-in machine. Clear history resets the local cutoff. Signing out clears local history and preferences and attempts relay removal.
- The relay stores provider tokens, device settings and up to 100 generic events. Sync returns at most seven days of history. Expired records are pruned on subsequent events. Devices lapse after 30 days without sync. For immediate offline revocation, remove the device hash from configuration, restart the worker and remove the retired device record. An offline sign-out can leave generic system alerts arriving until revocation. Never reuse a device credential across accounts.
- Conversation links use the connector's stored session ID when available. The client hashes known session IDs and restricts matches to the signed-in machine. Unknown sessions follow machine-level settings. Bot mutes are best effort for newly created or unidentified sessions. Live task states reflect observed gateway events and roster activity. This pilot ignores /activity snapshots and implements no Device Access features.
- The Review action opens the app. Approval responses use the existing gateway request, identity and expiry checks. System notifications contain no authority to approve. App unlock and device authentication may be required.
- Background refresh is opportunistic. Apple may delay background delivery, and Android may defer work. Opening the app also refreshes the live state. The pilot sends synchronously and has no durable retry queue. A relay acceptance or provider response cannot prove device delivery. Do not depend on it as the sole channel for time-sensitive requests.
