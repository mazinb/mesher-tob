# Hermes for iOS

A native SwiftUI client for **Nous Research's official Hermes Webapp**, the browser version of Hermes Desktop served by your Hermes gateway (`NousResearch/hermes-agent`, `apps/desktop`, `hermes webapp`). It uses a Grok-style look and opens on **Bot Mode** by default.

## What you get

- **Bots first, across machines.** The app opens on your bots from every Hermes machine you've added: your Mac, a home server, a VPS and so on. Each machine is its own section, with a status dot, its group chats and its bots. Machines connect, fail and reconnect independently.
- **Bot Chat.** Tap a bot to open its single canonical chat, the same session Desktop and the Webapp show. Replies stream live, with thinking, tool steps, approvals, questions, stop and photos.
- **Side chats.** Open **⋯ → Chats with <bot>** to list a bot's ordinary chats or start a new one, so separate topics stay apart from the Bot Chat.
- **Group chats.** Choose **New group**, or **⋯ → Start a group** in a chat, to put several bots from one machine in a room. Ask the room, address one bot with `@name`, or everyone with `@all`. You can stop a discussion or disband the group.
- **Model picker.** Tap the model chip in the composer to see that machine's providers and models. It sets the bot's model, which its chats follow, and confirms before an expensive switch.
- **Voice.** The mic dictates. The waveform starts a hands-free conversation: speak, pause, hear the reply, then keep talking. **Read replies aloud** is in Settings and the chat menu. All of this runs on the phone.
- **Bot editor.** Tap the bot's name in a chat to edit:
  - **Avatar:** a photo, an AI portrait (generated on the machine), a pixel pet from the pet gallery, or a coloured face.
  - **Profile:** its title and description, and its personality (SOUL.md).
  - **Model:** which model the bot runs on.
  - **Skills:** turn skills on or off, or search and install from the Skills Hub.
  - **Memory:** view and edit MEMORY.md and USER.md.
  - **Routines:** its scheduled jobs.
- **Routines.** These are the bot's scheduled jobs (Hermes cron). You can add, pause, resume or delete them.
- **New bot.** It creates a profile, with optional SOUL, on whichever machine you choose.
- **Settings.** Open it with the gear on the home screen to add machines, rename them, sign in again, use a token, sign out or remove them. It also has the voice options.

It has no third-party dependencies: only SwiftUI, Observation, PhotosUI, AuthenticationServices, Network, CryptoKit, Speech and AVFoundation.

## Requirements

- Xcode 16 or later. The app targets iOS 17 or later on iPhone and iPad.
- A recent Hermes Agent with the **Webapp** turned on and a sign-in provider: your Nous account, or a password set with `hermes dashboard password`.

## Turn on the Webapp for your phone (on each machine)

Use one of these:

- **Hermes Desktop:** open **Settings → Web Access → Start**. Then use:
  - **This network:** `http://<computer's address>:9120` on the same Wi-Fi.
  - **My own URL:** an HTTPS address from Tailscale Serve, a tunnel or a reverse proxy.
- **Terminal:** set `webapp.enabled: true` and `webapp.host: 0.0.0.0`, or your Tailscale IP, in `config.yaml`. Set a password with `hermes dashboard password`, then restart the gateway. `hermes webapp --status` tells you if something's missing.

## Run the app

1. Open `Hermes.xcodeproj`.
2. Under **Signing & Capabilities**, pick your Team and change the bundle ID (`com.vikassridhar.hermes`).
3. Build and run.
4. In Settings, enter the Webapp address and tap **Sign in**. A browser sheet opens, where you sign in with your Nous account or the Webapp password. The app is then signed in, and the token is stored in the Keychain and refreshed automatically.

If your gateway uses a deployment token (`HERMES_DASHBOARD_SESSION_TOKEN`), choose **Use an access token instead** in Settings.

## How it talks to Hermes

It uses the same channels the official Webapp and Desktop use:

| | |
|---|---|
| Sign-in | RFC 8252 native flow: a loopback listener, `GET /auth/native/authorize` (PKCE S256), then `POST /auth/native/token`, refreshed with `POST /auth/native/refresh` |
| Transport | WebSocket `/api/ws?token=…`, newline-delimited JSON-RPC 2.0, with `gateway.ready` and `client.capabilities {server_requests}` |
| Roster | `profiles.list {include_sessions}` (canonical Bot Chat, previews, `ui_meta`) and `profiles.get_asset` (avatars) |
| Bot Chat | `session.resume` for the bot's `canonical_session`. On a bot's first message, `session.create {title: "Bot Chat", hidden, follow_profile_config}` |
| Turns | `prompt.submit` and `session.interrupt`. Events: `message.start`, `message.delta`, `reasoning.delta`, `tool.start`, `tool.complete`, `message.complete`, `status.update` |
| Prompts | Canonical gateways send `approval.request` and `clarify.request` events, answered with `approval.respond` and `clarify.respond`. Older gateways send server→client `approval` and `clarify` requests |
| Routines | `cron.manage {action: list, pause, resume, add, remove, profile}` |
| New bot | `profiles.create {name, description, soul}` |
| Side chats | `session.list {profile}`, `session.create {profile, follow_profile_config}` |
| Group chats | `groups.list`, `groups.create {room_id, name, members}`, `groups.log {since_seq}`, `groups.state`, `groups.send`, `groups.stop`, `groups.disband`, `groups.changed` events |
| Model | `model.options {profile}`, then `profiles.configure {model, provider, confirm_expensive_model}` |
| Bot editor | `profiles.describe`, `profiles.configure {description, soul, ui_meta, disabled_skills}`, `profiles.set_asset` |
| Skills Hub | `skills.manage {action: search, install}`, `skills.reload` |
| Memory | `GET /api/fs/read-text` and `POST /api/fs/write-text` on `<profile home>/memories/MEMORY.md` and `USER.md` |
| Avatars | `profiles.get_asset`, `image.generate` (AI portrait), `pet.gallery`, `pet.thumb`, `pet.select`, `pet.info`, `pet.disable` |

The app supports both the canonical session-authority wire (current Webapp gateways) and the older one, and it reads which one to use from `gateway.ready`.

## Notes and limits

- **Rule suggestions from Events.** Email events that need review offer "Suggest a rule" (row long-press or the event page): the recon assistant drafts a rule, you refine it by text or on-device dictation (the transcript is sent as text, `input_kind: voice`), then Approve/Reject. Nothing touches the rules until you press Approve.
- **One machine per group chat.** A group chat lives on one machine, so its members must be bots on that machine. Desktop can invite peer bots across machines, and the app doesn't do that yet.
- **Voice runs on the phone.** It uses on-device speech recognition and iOS voices. The gateway's own `voice.*` calls drive the machine's microphone and speakers, so the app doesn't use them.
- **Pets show their first frame.** A pet appears as its idle frame, not animated.
- **Approvals only on screen.** Approvals for a chat that isn't open on the phone stay open for Desktop or the Webapp to answer. The app never auto-denies them.

## License

MIT. This is an independent client. Hermes Agent is © Nous Research (MIT).
