# Bloat for iOS

The iOS target lives in the same Flutter app as the desktop client. Sign in with the system browser or a Matrix username and password, then open a room. If the chat shows **Verify device…**, use it to verify this login or restore an existing recovery key. A new Matrix account can set up encryption and save its recovery key there. Once verified, the composer sends through the SDK’s durable queue. The Account tab provides account switching, sign-out, verification and key recovery. See the [iOS TODO](ios-todo.md) for outstanding features and device testing.

On iPhone, Chats opens first. Tap a room and swipe back to the list. The compose button in Chats starts an encrypted direct message, joins a room by link or alias, or creates a room using the active account. Long-press a message for actions such as reply and react. A wide iPad window shows rooms and messages together, and a narrow window uses the phone flow. On Duo, active fold regions set pane boundaries and UIKit supplies the preferred bar edge. The mobile shell reserves space for the keyboard, camera, and home indicator. [Duo layout package](../packages/duo_ui/README.md)

## Run on a simulator

Install the repository’s pinned Flutter, Nix and Xcode toolchains on a Mac. Make sure `nix` is on the PATH inherited by Flutter. Boot an iOS simulator and use its ID from `fvm flutter devices`. The first build compiles the Matrix SDK from source and can take several minutes. [Development toolchains](development.md#toolchains-and-running)

```sh
fvm flutter pub get --enforce-lockfile
cd apps/bloat
fvm flutter run -d SIMULATOR_ID
```

For an offline tour of the interface, append `--dart-define=BLOAT_PREVIEW=true`. To build a generic unsigned device app, run `fvm flutter build ios --release --no-codesign` from the same directory. Installing on a physical device requires signing the Runner target for your team.

The ordinary build leaves background notifications off. Sign in and use chat normally. When you reopen Bloat with a network connection, Matrix sync catches up on messages that arrived while the app was closed. You can test this by sending a message from another device, then opening Bloat from its app icon.

The iOS Runner targets iOS 15 and later. To receive fold regions and side-bar preferences, build the Runner with the iOS 27.1+ SDK and run on iOS 27.1+. The source build for the Matrix library separately uses the Xcode version pinned in `packages/bloat_matrix/dnix.json`. Both Xcode bundles can be installed on the same Mac. [Apple’s iPhone Duo guide](https://developer.apple.com/iphone-duo/prepare/)

## Test real messaging

From the repository root, run the integration test on a booted simulator. This starts a disposable loopback homeserver. The test creates a new account and encrypted room, signs in, and completes first-device verification and recovery setup through the UI. It sends text and a captioned attachment, verifies the encrypted events on the server, and downloads and decrypts the file. It closes the app’s Matrix session, posts a message from another device, and checks that a normal reopen displays it with zero registered pushers. A separate restore checks routing from a simulated notification tap. The test also exercises cancellation of the native browser session. The file selection and push payload are test fixtures. Run each simulator in turn since Flutter serializes native asset builds within a workspace.

```sh
fvm dart tool/test_ios_chat.dart SIMULATOR_ID
```

The native Runner tests present both system pickers. They stream a range from a
local document, check that closing the handle releases access, and cancel Photos.
They also check notification tap payloads and load the bundled Matrix framework.
Run them from `apps/bloat` on a booted simulator.

```sh
xcodebuild -workspace ios/Runner.xcworkspace -scheme Runner -configuration Debug \
  -destination 'platform=iOS Simulator,id=SIMULATOR_ID' -parallel-testing-enabled NO \
  -only-testing:RunnerTests "SYMROOT=$PWD/build/ios" FLUTTER_TARGET=lib/main.dart DART_DEFINES= test
```

The mobile widget tests exercise compact navigation, sending, iPad window sizes and synthetic Duo fold and camera layouts. Actual folds require a Duo simulator or physical device. The native lock distinguishes ARM64 iOS devices from ARM64 and x86-64 simulators. [Native build verification](native-ffi.md)

### Desktop and iOS merge validation, November 24, 2026

On an iPhone simulator, the merged client verified a device, sent encrypted text and a captioned attachment, restored its session from Keychain, and caught up after reopening with push disabled. Opening a simulated notification kept the conversation live through the next acknowledged send. The system browser cancellation test also passed. Signed-device and Duo checks remain on the [iOS TODO](ios-todo.md).

On macOS, the release build included both ARM64 and x86-64 in the app and its Matrix framework. The app tests and native macOS lifecycle checks passed. Windows and Linux coverage in this pass used the desktop widget tests and portable native service tests on the Mac. Interactive Windows and Linux sessions were outside this run.

All nine Matrix libraries matched their recorded SHA-256 hashes on a second source build. This covers both desktop architectures on macOS, Windows and Linux, the ARM64 iOS device, and both iOS simulator architectures.

## Browser sign-in and attachments

On the sign-in screen enter the homeserver and tap **Continue in browser**.
Bloat supports Matrix OAuth and legacy SSO. The iOS authentication session returns
to `dev.slopbot.bloat:/auth/callback`. An administrator can register this exact
redirect URI and provide a client ID for **Advanced browser settings** when the
issuer requires one. The Matrix SDK checks the callback and completes sign-in
before Bloat saves the account in Keychain.

In a room or thread, tap **Attach files**, then **Photo Library** or **Browse Files**.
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

With a gateway configured, Bloat requests permission from iOS. Notifications
default to on per account. Each enabled account registers the device token
through its own homeserver. **Account → Background
notifications** shows registration status and lets you disable alerts for that
account. An unconfigured build shows that status and skips the system prompt.
The gateway receives an event-ID-only notification and sends a generic “New
message” alert. The homeserver applies the account’s push rules, including room
mutes. Opening the alert uses the local account, room and event to resolve the
message or thread after sync. The credential stored for token rotation stays
in Keychain. Sygnal expects the device token in base64 with its default APNs
configuration. [Sygnal token format](https://github.com/matrix-org/sygnal/blob/main/docs/troubleshooting.md)
