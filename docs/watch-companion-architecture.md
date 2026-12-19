# Watch companion — architecture note (S1)

Date: 2026-12-20 · Status: DECIDED for v1 · Owner: Hermes (plan `hermes-watch-companion`)

Companion watchOS app for the Hermes iPhone app (`ios/`, XcodeGen, single `Hermes` target today).
Goal: push-to-talk on the watch, the box transcribes, the agent replies on the wrist; plus task
capture and a glance of today's tasks / pinned plans. No watch code exists yet; this note is the
design of record for S2–S5.

## 1. Transport: WatchConnectivity phone relay (decided), direct networking deferred

**Decision: the watch never talks to the Hermes gateway directly in v1. All traffic relays through
the iPhone app over WatchConnectivity.**

Why relay wins for v1:

- **Reachability.** The watch is next to the phone in virtually every use case ("tasks on the go
  while out"). `WCSession` works over Bluetooth with zero LAN assumptions; direct `URLSession` from
  the watch requires the watch to have Wi-Fi/cellular and a route to the box's `:8642` (LAN-only,
  bound to `127.0.0.1` today — see §4), plus mDNS/TLS/auth story on the wrist. Relay sidesteps all
  of it.
- **One auth surface. The phone already holds the gateway URL + access token** (`GatewayClient.connect(baseURL:accessToken:)`,
  ws `api/ws`). The watch gets a thin `WatchRelay` model, not a second credential store.
- **Reliable file transfer for audio.** `WCSession.sendFile` queues and retries; a 5–30 s voice
  memo survives the phone app being backgrounded and delivers when reachable. A watch-side upload
  would need its own background-task gymnastics.
- **Existing live-update channel.** `updateApplicationContext` is a natural fit for the glance
  surfaces (today's tasks, pinned-plan checklist): phone publishes a snapshot, watch renders it
  stale-but-present, exact match for a glance.

Direct watch networking is recorded as a **non-goal for v1**; revisit only if a use case appears
where the phone is routinely unreachable but the watch has Wi-Fi (e.g. phone left charging at home).

## 2. Voice path (decided)

```
watch mic (AVAudioRecorder, 16 kHz mono AAC/m4a, ~30 s cap, push-to-talk)
  → WCSession file transfer → iPhone WatchRelay
  → transcription via the box (below)
  → transcript sent as a chat message over the existing GatewayClient ws
  → agent reply streams back on the same ws
  → phone forwards reply text to watch (sendMessage / applicationContext)
  → watch renders reply (live transcript view becomes the reply view)
```

Transcription leg — **box whisper, not Apple speech**, per standing preference. Two candidate
routes, to be pinned down in S2 when the first real packet flows:

1. **Gateway voice ws (preferred):** the gateway already ingests audio over the native ws voice
   path (`tui_gateway/methods_voice.py`, `voice_realtime/`; see `tests/hermes_cli/test_audio_stream_native_ws.py`).
   The phone already has that ws open; feeding the clip through it reuses existing auth and
   session plumbing, and the gateway's STT config selects the model.
2. **Fallback: HTTP proxy route on the gateway** that forwards the file to the whisper.cpp server
   already listening on the box (`:8150`, large-v3 — verified up). Needed only if the ws voice path
   proves awkward for discrete file clips; keep it a ~20-line proxy, no new auth scheme.

Live partial transcript on the watch while recording is local-on-watch approximation (meter +
elapsed); the authoritative transcript arrives from the box. The phone's existing on-device
`SFSpeechRecognizer` path (`ViewModels/Voice.swift`) stays untouched for the phone UI.

## 3. Watch target shape (for S2)

- New watchOS app target `Hermes Watch` in `ios/project.yml` (`type: application`, `platform:
  watchOS`, companion) — standalone-capable storyboard-less SwiftUI app, `watchOS 10` floor.
- **Shared by source membership, not frameworks (as built in S2):** the watch target compiles
  `Hermes/Models/{Artifacts,ToolActivity,Plans,JSONValue}.swift`, `Hermes/Networking/GatewayClient.swift`
  and the shared relay contract `Hermes/Networking/WatchRelayMessages.swift`. `Models.swift` stays
  iPhone-only for now (its dependency closure drags WebKit/CarPlay via BrowserProtocol); `ToolActivity`
  was extracted from it into its own shared file. `GatewayClient`'s connection state and `NativeSignIn`
  stay iPhone-only in v1; the watch speaks the relay message schema (both sides type-check the same
  `Codable` envelope). iOS target embeds the watch app (`dependencies: - target: Hermes Watch`).
- Watch app keeps no secrets: no gateway token on the wrist in v1.
- **Known regen hazard (from repo ops history): xcodegen regen clobbers hand-maintained Info.plist
  keys** — after the S2 regen, diff `Hermes/Info.plist` and restore background-modes/URL-type keys
  via a follow-up commit if lost.

## 4. Deployment topology (context for S4)

- Hermes gateway: `127.0.0.1:8642` on the box (loopback-only today; the phone reaches it through
  the existing relay/tunnel arrangement — unchanged by this plan).
- whisper.cpp `:8150` on the same box — verified listening (2026-12-20).
- Watch notifications ride the existing APNs path (`plan-notify`): phone receives, WatchConnectivity
  + system notification mirroring surfaces them on the watch. No separate watch APNs topic in v1.
- S6 ships the watch target inside the existing `testflight.sh` flow (build 32 was last VALID).

## 5. Acceptance traceability

S2 target+shared sources+green builds · S3 watch UI (PTT, transcript, reply, quick task, glance) ·
S4 the §2 path green on real hardware · S5 task create/complete + plan glance + notifications ·
S6 TestFlight VALID and Mazin's UX sign-off (S6 is gated on him — parked `needs-approval`, never
self-done).
