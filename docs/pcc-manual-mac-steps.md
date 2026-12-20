# Manual Mac-side steps: Private Cloud Compute curation

The repo side is done on Linux (branch `fix/pcc-entitlement`): the
`com.apple.developer.private-cloud-compute` entitlement is in
`ios/Hermes/Hermes.entitlements`, PCC fallbacks are recorded in telemetry
(`pcc_fallback`), and CI type-checks the changed path. What follows needs
Xcode + a signed-in Apple Developer account; it cannot be done from Linux.

## 0. Background (verified against Apple's docs, 2026-12)

- `com.apple.developer.private-cloud-compute` is a **managed entitlement**:
  Apple must assign it to the developer account before builds can use PCC —
  adding the key to the entitlements file alone is not enough (runtime fails
  at session construction / `respond` with "Missing entitlement").
- Request form (Account Holder sign-in):
  <https://developer.apple.com/contact/request/private-cloud-compute/>
  (also linked at the bottom of
  <https://developer.apple.com/documentation/foundationmodels/adding-server-side-intelligence-with-private-cloud-compute>).
- Eligibility: App Store **Small Business Program** enrollment and fewer than
  2 million first-time app downloads. Details:
  <https://developer.apple.com/private-cloud-compute/>
- Once granted, the entitlement travels inside the app's provisioning
  profile; Xcode automatic signing picks it up after the capability is on the
  App ID.
- PCC needs the iOS 27 SDK (Xcode 27+) at build time and iOS 27+ at runtime;
  older builds/devices fall back on-device and now say so in telemetry.

## 1. Request the entitlement (once per account)

1. Sign in to <https://developer.apple.com/contact/request/private-cloud-compute/>
   as the **Account Holder**.
2. Submit the form for the team that signs `com.getzoro.localagent`.
3. Wait for the confirmation email; the entitlement is then assignable to
   App IDs for that team.

## 2. Register the capability on the App ID and regenerate profiles

With the entitlement granted, Xcode automatic signing does the App ID
registration — no manual portal edits needed:

1. Open `ios/Hermes.xcodeproj` in Xcode 27+ and select the **Hermes** target
   (iOS app, bundle id `com.getzoro.localagent`). The watch target does not
   need the capability.
2. Signing & Capabilities → ensure the Hermes team is selected →
   **+ Capability** → add **Private Cloud Compute** (Foundation Models
   section). Xcode adds nothing new to the entitlements file (the key is
   already in `Hermes/Hermes.entitlements`) and registers the capability on
   the App ID + regenerates `Local Agent AppStore CI Push`.
3. If the capability does not appear in the list, the access request from
   step 1 has not been granted yet, or Xcode is older than 27.
4. Let Xcode refresh signing (or Product → Clean Build Folder), then confirm
   in the developer portal → Certificates, Identifiers & Profiles →
   Identifiers → `com.getzoro.localagent` that the Private Cloud Compute /
   `com.apple.developer.private-cloud-compute` capability is enabled, and
   that the `Local Agent AppStore CI Push` provisioning profile shows a
   newer creation date including the entitlement.
5. Archive/export once from Xcode and inspect the built entitlements
   (`codesign -d --entitlements :- <app>` or the generated
   `archived-expanded-entitlements.xcent`) — it must contain
   `com.apple.developer.private-cloud-compute = true`.

## 3. Verify end-to-end via telemetry

The curator picks the PCC tier only when the prompt would not comfortably fit
on-device (> `CuratorPolicy.onDeviceContextCharacters` = 24 000 estimated
characters, `CuratorTier.bestTier`), so use a long candidates.json / many
feed items, Apple Intelligence enabled, iOS 27+ device:

1. Render the Ideas feed (or wait for the scheduled refresh).
2. Check the newest line of the machine mirror
   `console/curator_events.jsonl` (or Settings → curator footnote):
   - Success: `"mode":"pcc"`, no `pcc_fallback` key, `ok:true`.
   - Fell back on-device: `"mode":"fm"` plus
     `"pcc_fallback":"ios_pre27"` (device < iOS 27) or
     `"sdk_unavailable"` (binary built with the Xcode 26 SDK — rebuild with
     Xcode 27).
   - PCC attempted but failed: `"mode":"fallback"` (or fm-order failure) with
     `"pcc_fallback":"runtime_error"` and the detail in `err` — a missing
     entitlement surfaces here.
3. Absence of `pcc_fallback` on a `mode":"fm"` event means the on-device tier
   was selected by size, not a PCC failure.

Events without the `pcc_fallback` key (all history before this change) remain
valid; the key is append-only — do not rename `sdk_unavailable`,
`ios_pre27`, `runtime_error`.
