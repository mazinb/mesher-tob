# Changes

## Build 29 · Approval responses

- Send the expected approval and clarification fields to session-authority gateways. Preserve legacy replies, guard against duplicate submissions during authentication and clarify response errors. See [BUILD-29.md](BUILD-29.md).

## Build 28 · Shared control styling

- Unify the home controls, drawer selection, navigation bars, search fields and chat composers. Keep the existing dock layout and iPhone keyboard dismissal. See [BUILD-28.md](BUILD-28.md).

## Build 27 · iPhone search dismissal

- On Bots and Chat, consume the first tap outside the focused search field. Keep the query and leave the underlying destination closed. See [BUILD-27.md](BUILD-27.md).

## Build 26 · Home navigation styling

- Restore the earlier stacked group and chat icons with a lighter floating tab selector. Preserve safe-area spacing, search and Capabilities. See [BUILD-26.md](BUILD-26.md).

## Build 25 hotfix · PulseView compiler workaround

- Extract initial Space selection into a typed model method, and the reader startup task into a separate async method. Maintain ready-before-unfinished selection, explicit Space override, invalid Space dismissal, recovery and refresh. Keep all voice changes and existing build identifiers.

## Build 25 · Voice stability

- Validate microphone route and native input/output formats, use a fresh iOS audio graph for each capture, and contain Objective-C tap/start exceptions with guarded cleanup. Cancel interrupted capture without sending partial drafts.
- Harden Android speech recognizer startup, permission cancellation and TTS failures. Ignore stale speech callbacks on both platforms. Device testing is still required. See [BUILD-25.md](BUILD-25.md).

## Build 24 · Compact home navigation

- Restore Bots and Chat in a shared floating pill, with a full-width search field above it and the existing capabilities button beside it. Both list roots use the dock, and Space readers and conversation controls remain unchanged. See [BUILD-24.md](BUILD-24.md).

## Build 23 · Full-page Spaces

- Open Spaces directly from the drawer or home search. The reader opens the side menu and highlights the active Space. See [BUILD-23.md](BUILD-23.md).

## Build 22 · Space generation

- Generate now and Generate again explicitly request public web research, useful first editions, and source links. Respect existing Hermes tool permissions and leave daily routine preferences unchanged.
- Format generated Markdown in Latest and reading lists. Open pending generation chats and recover older requests without sending a duplicate.

## Build 21 · Compact bot list

- Default bots use the same row as every other bot. Their orange star takes priority over the yellow favorite marker.

## Build 20 · Home and on-demand Space updates

- Featured default bots, a floating Capabilities button, bottom search and a compact creation menu.
- Generate a one-time update from an empty Space. Daily routines remain separate.

## Build 19 · Quieter navigation

- Named Spaces appear directly in the drawer. Create one with interest chips. A Space opens on Latest with search, reading list and a short options menu.
- Removed the Pulse destination, home cards and persistent chat suggestions. Follow-ups remain in the chat menu.
- New daily briefings default to 07:30 and the machine’s default bot. Approve once when starting a routine and apply later changes in Settings.

## Build 18 · Navigation, Spaces and Pulse

- The leading menu on Bots and Chats lists devices, Settings, Spaces, Pulse, Needs attention and Capabilities. The home screen adds briefing playback and View spaces.
- Default bot chats offer Space and Pulse starters. Edit interests and public sources with chips or bulk text. Choose a machine and bot from the main Spaces or Pulse screen.
- New Pulses target the machine’s default bot, subject to gateway support and explicit authenticated scheduling. Delivery can start an agent turn with tools. Existing scheduled routines retain local delivery.

## Build 17 · Pulse and Spaces (combined Builds 15–17)

- Open any bot conversation, then choose Pulse · Spaces & follow-ups from the chat menu. Spaces belong to the selected bot and machine on this device. Create a space, list interests or public source URLs and set its writing style and corrections. The General space is available by default.
- Build 15 adds follow-ups tied to the current chat. Track a goal with a next step, optionally set a local reminder, correct details, snooze, mute, complete or stop tracking. Reminders require New activity notifications and an unmuted bot. A tap opens the source chat or falls back to Needs attention when its identity cannot be resolved.
- Build 16 adds the collapsible Pulse section on Bots, reply changes, failed or interrupted tasks, duplicate suppression and an optional daily routine. Each new reply can update every tracked goal in its conversation. No background mail or calendar access. More like this adds the topic to the current space. Apply changes explicitly to update the routine.
- Build 17 combines included spaces into one daily script per bot. Schedule it in the phone’s current time zone, then use Listen in Pulse for on-demand speech. The app requests inline dated references, with no guarantee the model supplies them. No autoplay or audio file export. Saved briefings are muted local items. Follow-ups and questions create editable drafts.
- Scheduling requires device authentication, Hermes cron REST support and a running scheduler. The job receives only included space preferences and uses local delivery. The requested tool list is empty unless public web research is enabled. Public web queries can expose personal topics. Do not enter secrets. Sources are prompt suggestions, not guaranteed subscriptions.
- Pulse reads the newest successful-format file under the selected profile’s cron/output/<job id> on reconnect, resume or refresh. The newest file must be accessible, untruncated and include the response header and Pulse marker. No guaranteed push at run time. WorkManager may defer Android reminders.
- Local settings, goals and playback state are not synced across devices. Sign-out clears local Pulse records and pending reminders. The remote routine and historical outputs persist. Remove the schedule before signing out or manage it from Hermes Routines. If a job already exists on another device, Pulse will not overwrite it.

## Build 14

- Bot Chat can display a live checklist for compatible hermes-plan v1 Markdown. Expand a step to see details, owner and progress. Active plans refresh every six seconds while selected, others every 30 seconds.
- The main bot conversation looks for an enabled plan-mode skill and a plans/PINNED index in the profile home. The first 12 valid absolute paths to direct children named like release.md can be pinned. The plan slug must match the file name. Generic Hermes /plan output continues to use the normal Markdown interface.
- Pause, resume, stop and approval requests require device authentication. Approval requeues a waiting step. The server runner must consume the change. Execution approvals still use the existing gateway flow. A file reread detects stale plans, but the gateway provides no conditional write. Avoid simultaneous edits.
- No server software, automation or skills are installed by this release.

## Build 13

- In each machine’s settings, Notifications and tasks shows recent task states, event preferences, bot mutes and a local history of up to 100 alerts. Alerts are opt-in.
- Tapping an alert opens a matching conversation after app unlock. Unknown or ambiguous sessions go to Needs attention. Review each approval in the app. Device authentication protects positive approvals.
- On reconnect and resume, both apps refresh pending approvals and recent chats. Remote notifications can trigger additional background work when the operating system permits.
- APNs and FCM delivery require separate setup. See relay/README.md for the proposed infrastructure and limits. No preview text or attachment data is sent to push providers by this relay.

## Build 12

- On the Bots tab, open Needs attention to answer live approvals and questions across machines. Pending approvals refresh for known bot sessions on gateways that support it. Reopen an individual chat to restore its questions. Sensitive credential prompts stay in that chat.
- Choose Organize to put favorites first or hide bots from this device’s home list. Sign-out clears these preferences for that account.
- The chat model picker uses the gateway’s session override and supports resetting to the default. Changing a model before the first message can create an empty session. The bot editor still controls the bot default.
- Check the resolved URL when adding a machine. Use Test connection in machine settings for web, authentication, session protocol and mobile connector checks.
- Both clients recheck the connection on network changes, invalidate pending browser actions on navigation and isolate cached artifacts by profile and session. Old local artifact histories without verified ownership are not imported. Server files are unchanged.
- Notification taps can route to the inbox after unlocking. This build does not register for push or pair a relay.

## Build 11

- Both apps offer an optional lock in Settings → Privacy. Opening the app or returning from the background requires device authentication when enabled.
- Signing out clears the machine’s local bot details, chat previews and cached artifacts. Signing in again replaces the local cache. Remote chats and files remain on the machine.
- In the Skills Hub, choose one or more bots before adding a skill. Bots that already have it are marked and skipped.

## Build 10

- Both apps now default to HTTPS. Previously saved HTTP connections need explicit approval and sign-in again.
- Vault and card use require a device lock. Request bodies and transcript diagnostics have been removed.
- Both apps refresh credentials for REST requests and retry eligible reads once. Concurrent reconnects are coalesced and group pagination is bounded.
- Both apps support Markdown editing and sandboxed HTML previews from PR #1. Both apps include a persistent browser with approval for each step and a results review before sending to Hermes.
- Voice cancellation no longer submits partial recognition on errors. Android limits image decoding and pauses background polling.
- Android release builds use production signing settings when supplied and otherwise remain unsigned.
