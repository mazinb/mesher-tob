# Try Build 29

## Approval responses

Use a test gateway with harmless mock prompts. Do not replay a live privileged command for testing.

- Verify an approval response contains session_id, execution_generation, prompt_id and choice after profile routing. For clarification use answer in place of choice. A legacy request still uses its original RPC response.
- Check Deny, authenticated Allow once, cancelled authentication and a rapid double tap. Confirm only one response goes out and an expired request cannot be answered.
- Simulate missing generation, a gateway refusal and an interrupted connection. Check the error fits above the composer. Reopen the originating chat to retrieve pending prompts. No decision should be automatically replayed.
- Confirm that resolving one request never applies its error to the next chat card.

## Appearance checks

- Compare Bots and Chat with the keyboard open and closed. Check the selected tab, Search, Clear and Capabilities. The dock keeps its previous layout.
- Open the drawer and switch Spaces. Check the active row, device dots and Settings.
- Try Space search, individual and group message fields, Capabilities, model pickers and the vault. Confirm navigation icons, text and approval actions remain legible in light and dark mode.
- On iOS, try Reduce Transparency. On Android, the controls use a shaded surface without requiring backdrop blur.

## Check iPhone search

1. On Bots, tap Search and type a partial bot name. Tap a result once. The keyboard should close, the query should remain and the list should stay open. Tap the result again to open it.
2. Repeat on Chat. Also try an empty query, blank space, a Space result, the menu, the plus button, tabs and Capabilities. The first tap outside the focused field should dismiss search focus only.
3. Tap inside the field to edit and use the clear button. Verify Return closes the keyboard without clearing text. A first drag outside the focused field dismisses the keyboard on release. Scroll normally after dismissal.
4. Check interactive voice and full-page Spaces. Their controls are outside the scope of this change.

## iPhone

Use a Mac with Xcode, your existing development signing setup, and an unlocked, paired iPhone running iOS 17 or later with Developer Mode enabled. This source package uses the same bundle identifier as Builds 17 through 28. Installing updates the existing app on the phone. Back up important local data before testing. Use another phone to keep the older installation in place.

1. Extract the ZIP and connect your iPhone.
2. Open **ios/Hermes.xcodeproj** in Xcode. Select the **Hermes** scheme and your iPhone. Verify the signing team under **Signing & Capabilities** and press **Run**. Keep any custom signing or push settings you used for Build 28. Use the included project directly, as the generic project generator template uses a placeholder identifier.
3. Alternatively, double-click **Install-on-iPhone.command** on your Mac and select the phone by number. It uses the active Xcode command-line tools, checks the build number and installs a Debug build using existing signing assets. If macOS blocks the script or Xcode cannot find your device, use step 2.

## Android

Open the **android** folder in Android Studio and let Gradle sync. Select the app configuration and your paired device, then run. Use the same signing key and application ID as your existing installation for an in-place update.

## Verify the interactive voice crash fix first

The Build 22 report identified an uncaught Objective-C exception at the microphone tap. It omitted the exception reason and audio route, so the exact trigger is unknown. Build 25 addresses the likely input-format failure and guards the same tap installation call. It also hardens Android speech recognizer startup and playback callbacks. Native compilation and device verification are required.

Use an iPhone, ideally the crash reporter's device or an equivalent iOS version. Enable Microphone and Speech Recognition for Hermes.

| Scenario | Expected |
| --- | --- |
| Start interactive mode using the built-in microphone | Listening starts, partial text appears, a pause sends the request. |
| Complete at least five listen → reply → speak → listen cycles | Each capture starts with a fresh graph, one tap, and no unexpected voice restart. |
| Start/stop dictation repeatedly, including during permission startup | Cancelled startup does not start later; normal dictation remains editable. |
| First-run permission denial or unavailable microphone | A readable error appears, conversation mode exits, no partial request is sent. |
| AirPods/Bluetooth microphone; connect/disconnect while listening | Input changes stop the active capture safely; the draft remains editable. Explicitly retry with the new route. |
| Call/Siri interruption or backgrounding mid-capture | Voice stops, no partial request is automatically sent, and the user can restart manually. |
| Stop interactive mode while speaking | No stale playback callback starts the microphone again. |
| Repeat with Android SpeechRecognizer and TTS | Normal cycle works; speech service failures return to chat with an error. |

If the crash recurs, attach Xcode to the affected device, enable an Objective-C exception breakpoint and save the exception reason and the relevant audio diagnostics. The app logs audio input port types, sample rates, channel counts and private framework exception details locally; no raw recordings, transcripts or route device names are added to crash diagnostics. No new telemetry service is installed.

## Check the compact navigation

1. Open Bots and verify the full-width search sits above the floating Bots/Chat pill. Use the right-hand grid button to open and dismiss the existing Capabilities screen.
2. Select Chat. Confirm the active tab changes, conversation search stays at the bottom, and the grid button still opens Capabilities. Clear a query and try a query with no results.
3. Switch back to Bots. Search for a bot, group, Space and cached chat. Open a conversation or Space. Its own controls remain visible, without the list dock. Return to the list.
4. Check light/dark appearance, narrow screens, larger text, the software keyboard and Android gesture navigation. Confirm the last result remains scrollable above the dock.

## Check full-page Spaces

1. Choose a Space in the side menu. Verify the page fills the screen and the top left menu opens the drawer. Try swiping in from the left edge.
2. Check that the drawer highlights the current Space. Switch between two similarly named Spaces on different machines. Confirm the correct content opens.
3. Open a Space through home search. Try Latest, Reading list, editing, back navigation and returning to Bots or Chats. Check that Settings opens over the reader and returns to it.

## Check existing features

- Check that each machine’s default bot has an orange star and uses the same compact row as other bots. Check the plus menu for creation and organization. Check that hidden bots are absent and favorites remain pinned with aligned avatars.
- Tap the floating grid button to open Capabilities. Search for a visible bot, group, Space or cached chat title or preview. Clear search to return to the roster. Check with the keyboard open and with multiple machines.
- Open a Space with interests and no update. Tap **Generate now** once. This opens a fresh side chat with that Space’s bot and submits its interests, style and corrections. Review any tool approvals in chat. Generate now explicitly requests public web research and dated source links, including a first edition if no personal history is available. Actual tool availability and permissions are controlled by Hermes. Private account access and modifications are prohibited by the prompt.
- Return to the Space to see the formatted Markdown answer in Latest and try adding it to the reading list. If you left early, use Refresh after completion. Recovery requires a readable stored transcript containing the original request and a matching answer. Check the chat if your gateway cannot return that transcript.
- Tap Generate again in Latest to replace an outdated update, including older unhelpful responses. Refresh retrieves existing results. Generate now does not create or edit a daily routine. To schedule a briefing, use Settings → Daily briefing or edit the Space through its options. A newer matching scheduled update takes precedence.

Scheduled briefings retain their own existing web research preference. To enable live research in daily briefings, open Settings → Daily briefing, enable Allow public web research and apply changes. This does not require a new plugin if the gateway already has web tools.
