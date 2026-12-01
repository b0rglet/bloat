# Bloat for Android

Android support is being built in phases; the
[Android plan](android-plan.md) records the decisions, the status of each
phase and what is still untested. This guide covers what exists so far.

Bloat runs on Android 10 (API 29) and later, on arm64 phones and x86_64
emulators. It uses the mobile shell, keeps its credentials under an Android
Keystore key and opens browser sign-in in a Custom Tab.
The message field underlines misspelled words when the device has a
spell checker turned on; tap one to choose a correction.

## Build flavours

Every Android build names how background notifications arrive, so pass a
flavour to each `flutter run`, `flutter build` and `flutter test` command:

| Flavour | Notifications | Closed-source Google libraries |
| --- | --- | --- |
| `fcm` | Firebase Cloud Messaging through your Matrix push gateway, like iOS | Firebase Messaging and Google Play services |
| `unifiedpush` | UnifiedPush, through the person's distributor app | None |

Both builds also contain open-source libraries published by Google: the
Flutter embedding's AndroidX libraries, and Tink, which
`flutter_secure_storage` brings along although Bloat stores Android
credentials through `desktop_services`.

Bloat's native library is 64-bit only, so the APK contains `arm64-v8a` and
`x86_64` libraries only. Name those CPU types when building, as
`--target-platform android-arm64,android-x64`: Flutter's default list also
includes 32-bit ARM, which the native build hook refuses as an unsupported
target.

```sh
fvm flutter run --flavor unifiedpush
```

The native library is already stripped by its Nix build and hashed in
`packages/bloat_matrix/dnix.lock`, and the Gradle build packages it
unchanged (`keepDebugSymbols`). To check a built APK or app bundle, run this
from the repository root; it fails if a library differs from the lock:

```sh
dart tool/audit_android_apk.dart \
  apps/bloat/build/app/outputs/flutter-apk/app-unifiedpush-release.apk
```

The unstripped library, for symbolizing a native crash, is described in
[the native build guide](native-ffi.md#source-only-dnix).

Both flavours use the application ID `dev.slopbot.bloat` and must be signed
with the same key, so either can update the other and keep its accounts.

Firebase's libraries are closed source. Gradle checks every file it
downloads against the SHA-256 hashes in
`apps/bloat/android/gradle/verification-metadata.xml`, and refuses a file
that is missing or different. That includes the Flutter engine's artifacts
(group `io.flutter`), which Flutter's Gradle plugin downloads from
download.flutter.io rather than taking from the Flutter SDK; the
`arm64_v8a` and `x86_64` jars hold the `libflutter.so` that ships in the
APK. Their entries cover debug and release builds for those two CPU types.
The wrapper checks the Gradle distribution it downloads against
`distributionSha256Sum` in `gradle/wrapper/gradle-wrapper.properties`.
After changing a Gradle dependency, regenerate the file from
`apps/bloat/android` and review the difference:

```sh
./gradlew --write-verification-metadata sha256 \
  :app:assembleFcmDebug :app:assembleUnifiedpushDebug \
  :app:assembleFcmRelease :app:assembleUnifiedpushRelease \
  :app:testFcmDebugUnitTest :app:testUnifiedpushDebugUnitTest \
  :desktop_services:testDebugUnitTest \
  -Ptarget-platform=android-arm64,android-x64
```

A Flutter upgrade changes the engine version, so regenerate then too and
check each new `io.flutter` file against the MD5 that download.flutter.io
sends in its `x-goog-hash` header, since it publishes no checksum files. A
Gradle upgrade needs the new distribution's SHA-256 from
<https://gradle.org/release-checksums/>.

Gradle records only what the host it runs on downloads. The Android resource
compiler, `com.android.tools.build:aapt2`, comes as a separate jar for each
host system (`-linux`, `-osx` and `-windows`), so keep all three entries:
after regenerating, add the other two hosts' jars, checking each against the
SHA-1 that Google's Maven repository publishes next to it, or the build fails
verification on those hosts. A host can also resolve other files the
generating host did not, such as `guava-parent-33.4.0-jre.pom`, which only
macOS needed; check such additions the same way.

## Background notifications

Notifications work like iOS's. Each account registers an event-ID-only
pusher with its homeserver, which applies the account's push rules, including
room mutes. A push carries IDs only, so Bloat shows a generic "New message"
alert, and no alert while it is in the foreground. Tapping an alert opens its
account, room and event after sync. Alerts are withdrawn as the messages are
read in Bloat, and an account's alerts are cleared when a push reports that
nothing is unread. Once a room is read through its latest message, here or
on another device, Bloat also withdraws the alerts of its earlier messages
outside threads after it has synced them; it loads up to two pages of older
messages to find ones a sync skipped. Alerts for unread thread replies stay. Android 13 and later ask for notification permission when
an account first turns notifications on. **Account → Background
notifications** shows the registration status and turns alerts off for that
account.

### FCM builds

FCM needs a Firebase project and an HTTPS Matrix push gateway, such as
[Sygnal](https://github.com/element-hq/sygnal), holding that project's
service account. Neither is in the repository.

1. Create `apps/bloat/android/firebase.properties` (ignored by Git) with the
   Android app's values from the Firebase console:

   ```properties
   applicationId=1:123456789012:android:0123456789abcdef
   apiKey=AIza...
   projectId=your-project
   ```

   Without this file the build has no Firebase project: Bloat never contacts
   Firebase and reports that no project is configured. Bloat sets Firebase up
   from these values itself; the Google services Gradle plugin is not used,
   and Firebase's automatic registration is off until an account turns
   notifications on.
2. Configure the gateway's app for FCM's v1 API, for example in Sygnal:

   ```yaml
   apps:
     dev.slopbot.bloat.android:
       type: gcm
       api_version: v1
       project_id: your-project
       service_account_file: /path/to/service-account.json
       send_badge_counts: false
   ```

   `send_badge_counts: false` stops pushes that only update unread counts.
   Sygnal sends those at high priority, and Android lowers the priority of
   apps whose high-priority messages show nothing. The cost is that alerts
   read on another device stay until Bloat opens and syncs.
3. Build with the gateway's notify endpoint and the app ID configured in it:

   ```sh
   fvm flutter build apk --flavor fcm --release \
     --dart-define=BLOAT_ANDROID_PUSH_GATEWAY=https://push.example.org/_matrix/push/v1/notify \
     --dart-define=BLOAT_ANDROID_PUSH_APP_ID=dev.slopbot.bloat.android
   ```

   Without a gateway the build reports that none is configured and never
   asks for permission.

FCM needs Google Play services on the device. Firebase is replacing FCM
tokens with installation IDs; Sygnal does not support those yet, so Bloat
still registers tokens.

### UnifiedPush builds

The person installs a UnifiedPush distributor, such as
[ntfy](https://ntfy.sh). If several are installed, Bloat opens the
distributor's own screen to choose one, once for all accounts. If the person
leaves that screen without choosing, it opens again only when they tap
**Background notifications**. The distributor's server must also
relay Matrix notifications (ntfy does): Bloat asks the endpoint's server for
its Matrix gateway and reports a server without one. It never falls back to a
public gateway, which would learn which rooms get notifications. A
registration or lookup that fails is retried with the account's backoff,
from 15 seconds up to five minutes, when Bloat returns to the foreground or
when the person taps. An endpoint longer than Matrix's 512-byte
push key limit is reported instead of registered. Each time Bloat starts, it
registers again with its existing token, as the protocol asks, so a
distributor that lost the registration (its data cleared, for example) gives
it a new endpoint.

Bloat implements the UnifiedPush protocol itself instead of using the
connector library, which would add Tink and protobuf for Web Push decryption
that Matrix gateways do not use: they forward the homeserver's notification
unencrypted. Delivery depends on the distributor keeping its connection, so
battery management that stops the distributor also stops notifications.

## Running the integration tests

Run the Android integration tests through
`tool/android_integration_test.dart`, which runs `flutter test` in
`apps/bloat` and grants the notification permission as soon as Bloat is
installed:

```sh
fvm dart tool/android_integration_test.dart \
  "$ANDROID_HOME/platform-tools/adb" emulator-5554 \
  integration_test/android_chat_test.dart --flavor unifiedpush \
  --dart-define=BLOAT_ANDROID_FIXTURE_PORT=<homeserver port>
```

On Android 13 and later notifications are a runtime permission. Declaring it
in the manifest only lets Bloat ask, and `flutter test` installs the app
afresh for each run without granting anything, so Bloat asks when an account
with notifications on resumes. The system prompt then covers the app, which
stops read receipts and hides the alerts the push test waits for.

`android_chat_test.dart` signs in to the disposable homeserver whose port is
forwarded with `adb reverse`, and also checks TLS against `example.com` and
`self-signed.badssl.com`, so the device needs internet access.
`android_services_test.dart` serves its own pages on the device.

### Testing UnifiedPush on the emulator

`integration_test/android_push_test.dart` follows a notification from the
homeserver to a tapped alert. The host runs:

- the disposable homeserver from `tool/matrix_fixture.dart` with
  `ip_range_denylist: []`, so it may reach a gateway on loopback;
- `tool/android_push_gateway.dart`, a test gateway that hands notifications
  to the device through `adb`;
- `tool/android/push_test_distributor`, a test distributor installed on the
  device, built with
  `apps/bloat/android/gradlew -p tool/android/push_test_distributor assembleDebug`
  (it has its own `gradle/verification-metadata.xml`; regenerate it the same
  way with `assembleDebug` when its Android Gradle plugin changes, and keep
  all three `aapt2` host jars) and configured with
  `adb shell am broadcast -n dev.slopbot.bloat.pushtest/.DistributorReceiver -a dev.slopbot.bloat.pushtest.CONFIGURE --es base http://127.0.0.1:<gateway port>`.

Forward both ports with `adb reverse`, then run the test through
`tool/android_integration_test.dart` with `--flavor unifiedpush` and the two
ports as `BLOAT_ANDROID_FIXTURE_PORT` and `BLOAT_ANDROID_PUSH_GATEWAY_PORT`.
The test asks the host for the two actions it cannot take itself through
the gateway, which prints `STEP home` (press Home, since Bloat shows no alert
in the foreground) and then `STEP tap` (tap the "New message" alert). Debug
builds allow plain HTTP to loopback for this gateway; release builds do not.
