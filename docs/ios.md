# Bloat for iOS

The iOS target lives in the same Flutter app as the desktop client. Sign in with a Matrix username and password and open a room. If the chat shows **Verify device…**, use it to verify this login or restore an existing recovery key. A new Matrix account can set up encryption and save its recovery key there. Once verified, the composer sends through the SDK’s durable queue. The Account tab provides account switching, sign-out, verification and key recovery. See the [iOS TODO](ios-todo.md) for outstanding features and device testing.

On iPhone, Chats opens first. Tap a room and swipe back to the list. The compose button in Chats starts an encrypted direct message, joins a room by link or alias, or creates a room using the active account. Long-press a message for actions such as reply and react. A wide iPad window shows rooms and messages together, and a narrow window uses the phone flow. On Duo, active fold regions set pane boundaries and UIKit supplies the preferred bar edge. The mobile shell reserves space for the keyboard, camera, and home indicator. [Duo layout package](../packages/duo_ui/README.md)

## Run on a simulator

Install the repository’s pinned Flutter, Nix and Xcode toolchains on a Mac. Make sure `nix` is on the PATH inherited by Flutter. Boot an iOS simulator and use its ID from `fvm flutter devices`. The first build compiles the Matrix SDK from source and can take several minutes. [Development toolchains](development.md#toolchains-and-running)

```sh
fvm flutter pub get --enforce-lockfile
cd apps/bloat
fvm flutter run -d SIMULATOR_ID
```

For an offline tour of the interface, append `--dart-define=BLOAT_PREVIEW=true`. To build a generic unsigned device app, run `fvm flutter build ios --release --no-codesign` from the same directory. Installing on a physical device requires signing the Runner target for your team.

The iOS Runner targets iOS 15 and later. To receive fold regions and side-bar preferences, build the Runner with the iOS 27.1+ SDK and run on iOS 27.1+. The source build for the Matrix library separately uses the Xcode version pinned in `packages/bloat_matrix/dnix.json`. Both Xcode bundles can be installed on the same Mac. [Apple’s iPhone Duo guide](https://developer.apple.com/iphone-duo/prepare/)

## Test real messaging

From the repository root, run the integration test on a booted simulator. This starts a disposable loopback homeserver. The test creates a new account and encrypted room, signs in, and completes first-device verification and recovery setup through the UI. It sends a message, checks the exact encrypted event on the server, reopens the account from Keychain, reads the decrypted message, and signs out. Run each simulator in turn since Flutter serializes native asset builds within a workspace.

```sh
fvm dart tool/test_ios_chat.dart SIMULATOR_ID
```

The mobile widget tests exercise compact navigation, sending, iPad window sizes and synthetic Duo fold and camera layouts. Actual folds require a Duo simulator or physical device. The native lock distinguishes ARM64 iOS devices from ARM64 and x86-64 simulators. [Native build verification](native-ffi.md)
