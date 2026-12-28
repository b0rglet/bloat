# Bloat for iOS

The iOS target lives in the same Flutter app as the desktop client. Sign in with the system browser or a Matrix username and password, then open a room. If the chat shows **Verify device…**, use it to verify this login or restore an existing recovery key. A new Matrix account can set up encryption and save its recovery key there. Once verified, the composer sends through the SDK’s durable queue. The Account tab provides account switching, sign-out, verification and key recovery. See the [iOS TODO](ios-todo.md) for outstanding features and device testing.

On iPhone, Chats opens first. Tap a room and swipe back to the list. The compose button in Chats starts an encrypted direct message, joins a room by link or alias, or creates a room using the active account. Long-press a message for actions such as reply and react. A wide iPad window shows rooms and messages together, and a narrow window uses the phone flow. On Duo, active fold regions set pane boundaries and UIKit supplies the preferred bar edge. The mobile shell reserves space for the keyboard, camera, and home indicator. [Fold layout package](https://github.com/b0rglet/fold_layout)

On iPhone, swipe right from the left edge of Chats, or tap **Chats ⌄** or the current Space name, to reveal the Space avatars. Tap an avatar to filter rooms, including rooms in nested Spaces. The grid at the top restores all conversations. Swipe left or tap the dimmed list to dismiss the drawer. Touch and hold an avatar to see Space names and distinguish accounts with identically named Spaces.

On a wide split screen, the avatar column stays on the far left of Chats. A folded Duo or narrow iPad window opens the named Space menu from the Chats title. Changing the filter keeps the open conversation or thread in place.

Tap the up/down arrows beside **Chats** or the Space name to sort conversations. **Recent activity** shows the newest activity first and hides muted rooms. **Favourites first** includes muted rooms. The app remembers your choice on this device.

In rooms and threads, the floating title is centered over the messages. On a fully open Duo in portrait, Back sits in the side rail beside the conversation. Messages scroll behind the heading, attachment button, and message field. Scroll toward older messages to tuck the heading away. Scroll back toward newer messages to bring it back. The heading stays available when iOS requests accessible navigation.

The message field underlines misspelled words. Tap one to choose a correction. On the desktop, macOS checks spelling with its system spell checker; Windows and Linux do not check it yet.

Double-tap a word in a message to select it. Drag the handles to extend the selection, then tap **Copy**. To start with the entire message selected, touch and hold it and choose **Select text**.

Touch and hold a message to see its reactions and actions. Tap an emoji to react, or tap your selected emoji again to remove it. The row starts with your recent reactions, then the usual ones, showing as many as fit up to ten. The smiley opens the searchable emoji sheet.

Tap the magnifying glass to search messages. On Duo it sits above Threads in the room’s side bar, or above the ellipsis inside a thread. On a phone or when there’s less room beside the keyboard, it moves into the heading. The search sheet opens above the keyboard and expands for results. Room search includes replies in that room. Thread search includes its original message and replies. Tap the sort order to switch between newest and oldest, then tap a result to jump to the message. A connected account searches its local index and fetches older available room history while the search is open.

Bloat stays in portrait while the Duo hinge is closed and allows rotation when it reopens. The layout package reads UIKit’s hinge status independently of window dimensions. [Apple’s hinge status API](https://developer.apple.com/documentation/uikit/uihinge/status-swift.enum)

Use `BloatCenteredPage` for a standalone centered page, `showBloatDialog` for a dialog, and `showBloatActionSheet` for a bottom sheet. The shared layout reads the current view, keyboard, and reserved regions. Pass the opening control’s context so a folded Duo presents the popup in that pane. Inside a chat pane or a control, ordinary Flutter alignment uses its local bounds.

Settings shares the navigation toolbar with Chats and Account. A wide window shows Settings sections and their controls side by side. On a phone, tap a section and swipe back to the list. Use the back chevron to return to the previous workspace.

On Duo, Chats, Account and Settings share the lower end of the side bar. Back is first in the upper group when needed, and Threads is the lowest room action. Tap the room name and its ⓘ to open the topic, encryption status, room ID and room actions. In a thread, Back returns to the thread list, then to the room. The ellipsis opens options for sorting threads or showing the original message. As vertical space runs out, Search moves to the heading first. Back stays beside the conversation until the keyboard covers the strip.

The attachment chooser, conversation actions, thread options and theme picker share an inset glass sheet. Tap the leading close button, tap outside the sheet, or swipe down to dismiss. Bloat follows the iOS Reduce Transparency setting and its own Appearance preference.

## Run on a simulator

Install the repository’s pinned Flutter, Nix and Xcode toolchains on a Mac. Make sure `nix` is on the PATH inherited by Flutter. Boot an iOS simulator and use its ID from `fvm flutter devices`. The first build compiles the Matrix SDK from source and can take several minutes. [Development toolchains](development.md#toolchains-and-running)

```sh
fvm flutter pub get --enforce-lockfile
cd apps/bloat
fvm flutter run -d SIMULATOR_ID
```

For an offline tour of the interface, append `--dart-define=BLOAT_PREVIEW=true`. To build a generic unsigned device app, run `fvm flutter build ios --release --no-codesign` from the same directory. Installing on a physical device requires signing the Runner target for your team.

The tour includes a photo-walk thread in **General**. Search that room for **camera** to jump to Leo’s reply, then use the thread’s magnifier to search its replies. From `apps/bloat`, run `fvm flutter test -d SIMULATOR_ID integration_test/ios_conversation_search_test.dart` to exercise Space selection and both search scopes on the simulator.

If the open Duo in Device Hub shows Bloat but clicks on rooms or tabs stop working after zooming in, choose **View → Zoom to Fit**. On the iOS 27.2 simulator this restored touch input in the running app.

The ordinary build leaves background notifications off. Sign in and use chat normally. When you reopen Bloat with a network connection, Matrix sync catches up on messages that arrived while the app was closed. You can test this by sending a message from another device, then opening Bloat from its app icon.

The iOS Runner targets iOS 15 and later. Duo fold regions and side-bar preferences require the iOS 27.1+ SDK and an iOS 27.1+ runtime. Use the Xcode release pinned for Bloat’s native Matrix library to build both the app and the library. [Toolchain pin](../packages/bloat_matrix/dnix.json) · [Apple’s iPhone Duo guide](https://developer.apple.com/iphone-duo/prepare/)

## Test real messaging

From the repository root, run the integration test on a booted simulator. This starts a disposable loopback homeserver. The test creates a new account and encrypted room, signs in, and completes first-device verification and recovery setup through the UI. It sends text and a captioned attachment, verifies the encrypted events on the server, and downloads and decrypts the file. It closes the app’s Matrix session, posts a message from another device, and checks that a normal reopen displays it with zero registered pushers. A separate restore checks routing from a simulated notification tap. The test also exercises cancellation of the native browser session. The file selection and push payload are test fixtures. Run each simulator in turn since Flutter serializes native asset builds within a workspace.

```sh
fvm dart tool/test_ios_chat.dart SIMULATOR_ID
```

The native Runner tests present both system pickers. They stream a range from a
local document, check that closing the handle releases access, and deliver a late
document cancellation while Photos is open. Only cancelling the active Photos
picker should finish that request. The suite also checks notification tap
payloads and loads the bundled Matrix framework. Run it from `apps/bloat` on a
booted simulator. Give XCTest its own directory under the physical checkout
path so Flutter's cleanup can distinguish its framework outputs from earlier
integration builds, including in a symlinked checkout.

```sh
xcodebuild -workspace ios/Runner.xcworkspace -scheme Runner -configuration Debug \
  -destination 'platform=iOS Simulator,id=SIMULATOR_ID' -parallel-testing-enabled NO \
  -only-testing:RunnerTests "SYMROOT=$(pwd -P)/build/ios-runner-tests" FLUTTER_TARGET=lib/main.dart DART_DEFINES= test
```

The mobile widget tests exercise compact navigation, sending, iPad window sizes and synthetic Duo fold and camera layouts. Actual folds require a Duo simulator or physical device. The native lock distinguishes ARM64 iOS devices from ARM64 and x86-64 simulators. [Native build verification](native-ffi.md)

### Standard iPhone checks

From `apps/bloat`, use a standard iPhone simulator in portrait for the draft and
navigation test. It uses the offline tour. The homeserver test above exercises
the production account and messaging paths separately.

```sh
fvm flutter test test/iphone_workspace_test.dart
fvm flutter test -d SIMULATOR_ID integration_test/ios_phone_navigation_test.dart
fvm flutter test -d SIMULATOR_ID integration_test/ios_conversation_search_test.dart integration_test/ios_message_actions_test.dart
```

The widget tests cover the Chats scroll position after filtering and switching
tabs, the selected account in the accessibility tree, Settings at twice the
default text size, edge navigation during a pending room operation, and a
landscape keyboard appearing over a room draft. The device test opens Spaces
by swiping from Chats and by tapping its title, then uses the same edge gesture
to leave a conversation. It also checks the status bar and home indicator insets
and carries separate room and thread drafts through attachment dismissal and Back.

### Standard iPhone review, November 25, 2026

The iPhone 17 simulator ran iOS 27.0 with Xcode 27.2. The offline tour covered
Space selection, room and thread search, draft restoration, reactions, and
selecting and copying part of a message. Rotating the simulator to landscape
and back updated the native layout without remounting the view. The
[layout package tests](https://github.com/b0rglet/fold_layout#tests) can repeat
this check. The loopback homeserver run covered
encrypted delivery, search-result navigation, restoring the account and missed
messages, and receiving new messages after opening a simulated notification.

All seven Bloat simulator integration tests, both native layout integration
tests, and all three Swift Runner tests passed. The app suite passed 1,522 tests
on the Mac and skipped two Windows-only checks. Flutter analysis reported no
issues.

The review fixed a pane change when the landscape keyboard opened, lost Chats
scroll position after filtering or visiting Account, and an edge swipe that
could leave room details during an outstanding operation. The account list now
exposes its selected row to VoiceOver. The native picker ignores callbacks from
an older presentation and delivers each selection once. Signed-device, cloud
file provider, live identity-provider and APNs checks are tracked in the
[iOS TODO](ios-todo.md).

### Duo simulator validation

On the iPhone Duo simulator with Xcode 27.2 and iOS 27.2, the messaging test passed with the device both fully open and closed. This included encrypted text and attachments, session restoration, catch-up with push disabled, navigation from a notification, and sign-out. A separate test kept one Flutter view mounted while Device Hub changed the fold and rotated the device. [Remaining hardware checks](ios-todo.md)

### Desktop and iOS merge validation, November 24, 2026

On an iPhone simulator, the merged client verified a device, sent encrypted text and a captioned attachment, restored its session from Keychain, and caught up after reopening with push disabled. Opening a simulated notification kept the conversation live through the next acknowledged send. The system browser cancellation test also passed. The [iOS TODO](ios-todo.md) tracks remaining device checks.

On macOS, the release build included both ARM64 and x86-64 in the app and its Matrix framework. The app tests and native macOS lifecycle checks passed. Windows and Linux coverage in this pass used the desktop widget tests and portable native service tests on the Mac. Interactive Windows and Linux sessions were outside this run.

All nine Matrix libraries matched their recorded SHA-256 hashes on a second source build. This covers both desktop architectures on macOS, Windows and Linux, the ARM64 iOS device, and both iOS simulator architectures.

## Browser sign-in and attachments

On the sign-in screen enter the homeserver and tap **Continue in browser**.
Bloat supports Matrix OAuth and legacy SSO. The iOS authentication session returns
to `dev.slopbot.bloat:/auth/callback`. An administrator can register this exact
redirect URI and provide a client ID when the issuer requires one. Enter it
using the settings button beside **Continue in browser**. The authentication
session is private by default, so the identity provider cannot sign in silently
as whoever used the browser last; the same settings can turn that off to reuse
the browser's sign-in. The Matrix SDK checks the callback and completes sign-in
before Bloat saves the account in Keychain.

In a room or thread, tap **+** at the left of the message field, then **Photo Library** or **Browse Files**.
Select up to four items, type a caption and send. With multiple attachments the
caption goes on the last item. Cancelling keeps the current draft. Photos uses
Apple’s system picker and gives Bloat access to the chosen items.

## Background notifications

Background alerts require an HTTPS Matrix push gateway with APNs credentials for
the signed app’s bundle ID. Set up a gateway such as Sygnal and enable the Push
Notifications capability for the app ID and provisioning profile. Use the APNs
sandbox for development signatures and production for distribution. Keep Apple
signing keys on the gateway. [Sygnal application configuration](https://github.com/matrix-org/sygnal/blob/main/docs/applications.md)

For a push-enabled build, create `ios/Flutter/LocalPush.xcconfig` under
`apps/bloat` with the following line. Ordinary local builds use the base
entitlements and can be signed before you provision APNs.

```xcconfig
BLOAT_IOS_ENTITLEMENTS = Runner/Push.entitlements
```

Supply the full gateway notify endpoint and its configured pusher app ID when
building. Replace the example host and identifier with your own values.

```sh
fvm flutter build ios --release \
  --dart-define=BLOAT_IOS_PUSH_GATEWAY=https://push.example.org/_matrix/push/v1/notify \
  --dart-define=BLOAT_IOS_PUSH_APP_ID=dev.slopbot.bloat
```

To check read-alert withdrawal locally, run
`tool/test_ios_notification_center.sh BOOTED_SIMULATOR_UDID` on a Mac.
Its disposable simulator app posts three local alerts, exercises Bloat’s native
withdrawal code, and checks which identifiers remain in Notification Center.

With a gateway configured, Bloat requests permission from iOS. Notifications
default to on per account. Each enabled account registers the device token
through its own homeserver. **Account → Background
notifications** shows registration status and lets you disable alerts for that
account. An unconfigured build shows that status and skips the system prompt.
Removing a saved sign-in clears its delivered alerts. Removal is local and
never sends the saved token to the homeserver, so Bloat keeps the pusher
identifier in Keychain; signing back into the same account withdraws that
registration before registering the current token. Removing the last saved
account also withdraws the device's push token, so the gateway reports it
unregistered and the homeserver drops the pusher. While other accounts remain
on the device the shared token stays registered, and the homeserver may still
send the removed account's generic alerts until it signs in again. Bloat shows
no alerts while it is in the foreground. Once a room is read through its
latest message, here or on another device, Bloat withdraws the alerts of its
earlier messages outside threads after it has synced them, loading up to two
pages of older messages to find ones a sync skipped. After an app
reinstall, Bloat removes saved sign-ins whose installation data was erased.
An ordinary update or offload preserves accounts and their local history.

The gateway receives an event-ID-only notification and sends a generic “New
message” alert. The homeserver applies the account’s push rules, including room
mutes. Opening the alert uses the local account, room and event to resolve the
message or thread after sync. The credential stored for token rotation stays
in Keychain. Sygnal expects the device token in base64 with its default APNs
configuration. [Sygnal token format](https://github.com/matrix-org/sygnal/blob/main/docs/troubleshooting.md)
