# Try Build 24

## iPhone

Use a Mac with Xcode, your existing development signing setup, and an unlocked, paired iPhone running iOS 17 or later with Developer Mode enabled. This source package uses the same bundle identifier as Builds 17 through 23. Installing updates the existing app on the phone. Back up important local data before testing. Use another phone to keep the older installation in place.

1. Extract the ZIP and connect your iPhone.
2. Open **ios/Hermes.xcodeproj** in Xcode. Select the **Hermes** scheme and your iPhone. Verify the signing team under **Signing & Capabilities** and press **Run**. Keep any custom signing or push settings you used for Build 23. Use the included project directly, as the generic project generator template uses a placeholder identifier.
3. Alternatively, double-click **Install-on-iPhone.command** on your Mac and select the phone by number. It uses the active Xcode command-line tools, checks the build number and installs a Debug build using existing signing assets. If macOS blocks the script or Xcode cannot find your device, use step 2.

## Android

Open the **android** folder in Android Studio and let Gradle sync. Select the app configuration and your paired device, then run. Use the same signing key and application ID as your existing installation for an in-place update.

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
