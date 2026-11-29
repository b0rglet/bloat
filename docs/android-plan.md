# Android support plan

A proposal for adding an Android client, written on 2026-11-27 on branch
`slop/android-support` (cut from the review branch at `3046ed1`). Nothing in
it is implemented yet. Facts were checked against that tree, the pinned dnix
source and the Windows build host; anything not checked is marked
**unverified**. The owner accepted the first eight recommended decisions at
the end on 2026-11-27.

## Goal

Bloat on Android phones and tablets as a second touch client, sharing the
Matrix engine, the touch shell and the account policy with iOS. The existing
rules carry over unchanged: Cupertino/Glass widgets with no Material import,
credentials and store secrets only in OS-protected storage with no plaintext
fallback, a source-built native library checked against
[`dnix.lock`](../packages/bloat_matrix/dnix.lock), OS mechanics in
`packages/desktop_services` and policy in the app, and unsupported services
that fail explicitly until their native implementation passes tests.

The iOS client is the template: it was delivered as a runner plus touch
layout and native targets first, then OS services and optional push, then a
merge that rebuilt every native target ([iOS guide](ios.md),
[iOS TODO](ios-todo.md)).

## Where things stand

### Native library

- **dnix already builds Android.** The pinned dnix (`2fd2ed7`,
  [`flake.nix`](../packages/bloat_matrix/flake.nix)) accepts
  `aarch64-linux-android`, `x86_64-linux-android`, `armv7-linux-androideabi`
  and `i686-linux-android`. It pins NDK 28.2.13676358 (r28c) by hash, builds
  inside the Nix sandbox with the NDK's clang, and supports a
  `floors.android` API level (default 24). Per its documentation it builds
  Android on x86_64 Linux (including WSL2) and Apple Silicon macOS, not on
  aarch64 Linux. No flake or dnix pin change should be needed.
- **Bloat does not map Android yet.** `nativeTarget` throws for every
  `android/*` pair
  ([`native_build.dart:22-35`](../packages/bloat_matrix/tool/native_build.dart)),
  and [`dnix.json`](../packages/bloat_matrix/dnix.json) lists only the nine
  current targets. `libraryName` already returns `libbloat_core.so` for
  Android triples.
- **64-bit only.** The C ABI refuses 32-bit targets at compile time
  ([`ffi.rs:24-25`](../packages/bloat_matrix/rust/src/ffi.rs)), so Android
  means `arm64-v8a` and `x86_64` (emulator). Flutter's default multi-ABI
  build would also ask the hook for `arm` and fail; release builds must name
  `--target-platform android-arm64,android-x64` and Gradle should filter to
  those ABIs (**unverified** how Flutter 3.50 behaves without it).
- **The Windows host cannot build Android yet.** On Windows the build goes
  through WSL, but [`wsl_build.dart`](../packages/bloat_matrix/tool/wsl_build.dart)
  accepts only the two Windows triples and copies a fixed `bloat_core.dll`.
  The `bloat_nix` distribution is x86_64 Linux, so it could build Android
  once that script is generalised.
- **TLS needs Android initialisation.** reqwest 0.13.5 with `rustls` uses
  `rustls-platform-verifier`, which is already in
  [`Cargo.lock`](../packages/bloat_matrix/rust/Cargo.lock) with its `jni` and
  `rustls-platform-verifier-android` dependencies. According to upstream
  documentation (**unverified** here), on Android it must be initialised with
  a JNI environment and application context, and its Kotlin component must be
  on the Gradle classpath, or certificate checks fail at runtime. This is the
  largest native risk and needs a small Android-only entry point next to the
  manual C ABI. Its initialisation functions (`init_with_env` and others in
  `rustls-platform-verifier` 0.7.1) take a JNI environment and an Android
  `Context`, so Kotlin has to call into the library once at startup. The
  Kotlin component itself is published only as a prebuilt AAR on a GitHub
  `maven-archive` branch; the `rustls-platform-verifier-android` crate carries
  its version but no source. Decision 9 below vendors that source.
- **Hard-coded Apple and desktop names.** The pusher payload is APNs-shaped
  and named "Bloat for iOS"
  ([`notifications.rs:449-456`](../packages/bloat_matrix/rust/src/api/notifications.rs));
  new devices are named "Bloat desktop" (`auth.rs:273`, `session.rs:142`).
- **Lock and licences.** Android adds two lock entries and new crates to the
  licence inventory for review (at least `jni`, `jni-sys`,
  `rustls-platform-verifier-android`), regenerated with
  `tool/native_licenses.dart`. dnix accepts Google's Android SDK licence for
  the NDK inside the Nix build (`android_sdk.accept_license` in its
  `nix/lib.nix`); the owner should know that this licence is part of the
  build.
- **Packaging could change the library.** Gradle stripped the `.so` after
  the hook had checked its hash (F202). The flake now strips it before it is
  hashed, Gradle keeps it as it is, and `tool/audit_android_apk.dart` checks
  the library in the APK against `dnix.lock`. Play requires 16 KB page
  alignment for Android 15 devices; the libraries' load segments are aligned
  to 16 KB (see Phase 1).
- **Process-wide Rust state.** The runtime and handle table are static
  ([`ffi.rs:61-79`](../packages/bloat_matrix/rust/src/ffi.rs)). That is fine
  for one Flutter engine; a second engine for background push would share
  them.

### App

- **No Android project.** `apps/bloat`, `desktop_services` and `duo_ui` have
  no `android/` directory.
- **Touch means iOS.** About 40 checks of
  `defaultTargetPlatform == TargetPlatform.iOS` decide the touch UI, so
  Android falls into desktop branches. The ones that matter most:
  - It gets `DesktopShell` instead of `MobileShell`
    ([`bloat_app.dart:1823`](../apps/bloat/lib/app/bloat_app.dart)), while
    Glass already sizes its controls for touch on any platform other than
    macOS, Windows and Linux
    ([`glass_theme.dart:190-192`](../packages/glass/lib/src/glass_theme.dart)).
  - It scrolls with macOS physics
    ([`scroll_behavior.dart:16`](../apps/bloat/lib/app/scroll_behavior.dart)).
  - **Read markers would never be sent.** Only iOS follows app lifecycle
    for read focus; everything else waits for desktop window-focus events
    ([`read_coordinator.dart:130-159`](../apps/bloat/lib/core/read_coordinator.dart)),
    which Android never delivers.
  - The desktop notification coordinator starts and silently reports
    "unavailable" instead of failing explicitly (`bloat_app.dart:757,815`).
  - Credentials fall through to the `flutter_secure_storage` branch written
    for iOS, with default Android options
    ([`secure_app_storage.dart:29-56`](../apps/bloat/lib/platform/secure_app_storage.dart)).
    It is not plaintext, but it is an unreviewed implicit path.
  - Browser sign-in is offered only on iOS, macOS, Windows and Linux
    ([`login_screen.dart:68-73`](../apps/bloat/lib/features/auth/login_screen.dart)),
    so servers that only offer OAuth would be unusable.
  - The composer and pickers autofocus as on desktop, which opens the
    keyboard unasked.
- **`desktop_services` has no Android implementation.** Its tests pin that
  Android has no native services
  ([`desktop_services_test.dart:796`](../packages/desktop_services/test/desktop_services_test.dart)).
  An Android implementation is a Kotlin plugin on the existing
  `dev.slopbot.desktop_services/methods` and `/events` channels, registered
  in its `pubspec.yaml`.
- **Reusable as is.** The touch shell and layout (back navigation already
  goes through `PopScope`), `duo_ui` (it reports an empty layout off iOS),
  the Dart push policy (its keys are named `apns`), and account data under
  the application support directory.
- **Backups.** Android Auto Backup would restore the encrypted account store
  without the Keystore key that unlocks it, so backup must be off or exclude
  it.

### This Windows host

Android Studio, SDK platforms 36 and 37, build-tools 36, NDK 28.2.13676358,
the emulator and an x86_64 API 37 Play image with one virtual device are
installed. Flutter 3.50.1 defaults to compile and target SDK 36, minimum SDK
24, the same NDK, Gradle 9.5.0 and AGP 9.3.1. `flutter doctor` reports the SDK
`cmdline-tools` as missing and the SDK licences as not accepted; installing
the tools and accepting the licences is the owner's step. The only JDK is
Android Studio's bundled JDK 25 (**unverified** with this Gradle). No
physical device is connected.

## Proposed phases

### Phase 1: native library for Android

1. Add `aarch64-linux-android` and `x86_64-linux-android` to `dnix.json`,
   with `floors.android` set to 29.
2. Map `android/arm64` and `android/x64` in `nativeTarget`, refuse an NDK API
   level below the floor as dnix's own hook does, and extend
   `native_build_test.dart`.
3. Generalise `wsl_build.dart` so the Windows host can build and verify the
   Android triples.
4. Add the Android TLS initialisation entry point. The initialisation and the
   verifier's Kotlin component belong to `bloat_matrix`, so the app still
   never touches the library directly; validate it like any other ABI change.
   Kept in its own Android-only module, appended so no existing source line
   moves, it is expected to leave the other targets' bytes unchanged, but each
   host still has to rebuild and compare its entries. The platform-aware
   pusher payload and device names change every target's library, so they
   move to phase 4, where push changes shared Rust anyway.
5. Build the Android entries with `update_native_lock.dart`, verify them
   independently on a second host (Linux, WSL or an Apple Silicon Mac),
   regenerate the licence files, and update
   [`native-ffi.md`](native-ffi.md).

Done when a debug APK for the emulator loads the verified library and passes
the ABI check in the transport constructor.

Status on 2026-11-27 (Windows 11 x86_64 host, WSL2 `bloat_nix`, Android 17
x86_64 emulator): phase 1 is done.
- On the emulator, `android_chat_test.dart` signed in through the library
  and checked TLS: `https://example.com` passed the certificate check and
  failed only as "not a valid Matrix homeserver", while
  `https://self-signed.badssl.com` failed the certificate check. So the
  library loads, the plugin's `initTls` runs and the verifier uses Android's
  trust store. Logcat shows the library loaded from the APK with no
  `DT_SONAME` warning.
- The `initTls` change left the Windows x64 library's bytes unchanged: the
  build hook rebuilt it and it still matched its lock entry.
- The x86_64 Android entry was rebuilt once for the `initTls` source; it has
  not been rebuilt a second time. The arm64 Android entry is stale until it
  is rebuilt, which must happen before this branch merges, along with the
  entries below.
- Both Android libraries were built from source and rebuilt from scratch
  with matching bytes. The first build took about 61 minutes including the
  toolchain downloads; the rebuilds took 31 minutes (arm64) and 20 minutes
  (x86_64).
- Both align every load segment to 16 KB, need only `libc`, `libm` and
  `libdl`, and carry no debug sections. With their symbol tables they were
  about 117 MB (arm64) and 122 MB (x86_64) uncompressed. Since F202 the
  flake strips them and locks the unstripped copy separately for
  symbolizing crashes. They have no `DT_SONAME`; whether Android's
  loader warns about that when Kotlin loads the library by name is
  **unverified**.
- The licence generator now skips build-script dependencies that only the
  generating host needs (on Windows, `winapi-util` under `jni`), and four
  Android-only crates without a license file use the repository's pinned
  Apache-2.0 text.
- For step 4, the verifier's Kotlin module is vendored unchanged as a
  squashed git subtree, after a review that found no network access of its
  own, no file writes, no dynamic code loading and no data collection
  ([provenance and notes](../packages/bloat_matrix/android/vendor/README.md)).
  Its licence notice now uses upstream's exact licence files.
- The base commit `3046ed1` changed vendored Rust without updating
  `dnix.lock`. The Windows x64 entry was rebuilt for this source; the Apple,
  Linux and Windows ARM64 entries still match the source before it and need
  their own hosts.

### Phase 2: Android project and touch form factor

1. Create `apps/bloat/android` (Kotlin), with application ID
   `dev.slopbot.bloat` (as on iOS), minimum SDK 29, ABI filters for
   `arm64-v8a` and `x86_64`, backup off, and the sign-in callback
   `dev.slopbot.bloat:/auth/callback` as an intent filter.
2. Add one touch form-factor helper (iOS or Android) and use it in place of
   the iOS checks that mean "touch". Keep the checks that really mean iOS
   (APNs, Keychain names, Duo).
3. Fix the fall-throughs above: lifecycle read focus, mobile scroll physics,
   no desktop notification coordinator, no autofocus, and an explicit Android
   credential branch that uses the store from step 4.
4. Start the Android `desktop_services` plugin with credential storage:
   `storage.read`, `write` and `delete` encrypted with AES-GCM under a
   non-exportable Android Keystore key, with the same scope handling as the
   desktop stores. Sign-in and account restore need it, so it comes before
   the other services.
5. Every other `desktop_services` service keeps reporting Android as
   unsupported until phase 3; only the tests that change behaviour move.

Done when the emulator runs the mobile shell, signs in with a password to the
disposable test server, sends and receives an encrypted message, sends read
markers, and restores the account after a restart.

Status on 2026-11-27: phase 2 is done, except the sign-in callback intent
filter, which moves to phase 3 with the browser sign-in that uses it.
- `lib/platform/mobile_platform.dart` decides "mobile" (iOS or Android);
  29 checks that meant touch or "no desktop notifications" use it.
- The `desktop_services` Android plugin implements protected storage only
  (`ProtectedStore.kt`): unscoped records in app-private preferences, each
  sealed with AES-GCM under a non-exportable Keystore key and bound to its key
  name. Five JVM unit tests cover the record format with a software key.
- Flutter runs widget tests as Android unless told otherwise, and 57 app test
  files relied on that default behaving like a generic desktop. They now name
  Fuchsia, which takes the same branches, through
  `test/support/generic_platform.dart`.
- `integration_test/android_chat_test.dart` passed on the Android 17
  x86_64 emulator against the repository's disposable homeserver (run from
  WSL, forwarded with `adb reverse`). It covered password sign-in, encryption
  setup, an encrypted send confirmed as `m.room.encrypted` on the server,
  restore from the Keystore-backed store after the app was closed, a message
  that arrived while closed, decrypted history, and a private read receipt.
  Flutter's on-device test binding never receives the platform lifecycle
  state, so the test supplies `resumed`.
- The real app was also launched normally on the emulator. It showed the
  mobile sign-in screen, signed in with a password through the UI, opened a
  room without raising the keyboard, and sent a private read receipt for the
  other person's message, so read focus follows the real lifecycle.
- Not done here: the app still has Flutter's template launcher icon, release
  builds are signed with the debug key as Flutter's template does, and a
  release build ignores launch intents not sent by the app (the emulator
  launch by `am start` showed that warning; the launcher's own intent was not
  tried in a release build). These belong to phase 5. No arm64 hardware,
  tablet or foldable was used.

### Phase 3: Android services in `desktop_services`

1. Browser sign-in through Custom Tabs, returning through the intent filter.
2. File and photo picking (`files.pick`, `files.read`) through the system
   document and photo pickers.
3. Save, paste and media playback stay hidden as on iOS.

Each service is added to the Dart allowlist only together with its Kotlin
implementation and tests.

Status on 2026-11-28 (Android 17 x86_64 emulator with Chrome): phase 3 is
done.
- Browser sign-in opens a Custom Tab through the Custom Tabs session extra,
  without the AndroidX browser library. The app's activity is single-task and
  declares `dev.slopbot.bloat` as a browsable scheme; the plugin accepts only
  the exact callback route while an attempt is open, and returning to the
  activity without it reports `cancelled`. Flutter's own deep linking is off,
  as on iOS, so the callback is not also pushed as a route. Private sessions
  are refused as `unsupported` and the private-session switch stays
  Apple-only, since Android browsers do not offer apps a private session.
- Files come from the system document picker. Photos and videos come from
  the system photo picker where it exists (Android 13, or 11 and 12 with SDK
  extension 2) and otherwise from the document picker limited to those types.
  Each selection stays open until Dart closes it; a stream that cannot seek
  is copied into the app's cache and deleted on close or at the next start.
- `integration_test/android_services_test.dart` passed on the emulator,
  serving its own pages on the device's loopback interface: the callback
  returned through a Custom Tab, with the redirect delivered to the existing
  activity (no second instance); returning on another route and pressing Back
  in the tab both reported `cancelled`; a private session and a plain-HTTP
  page were refused. With the host driving the pickers, a 300 KiB document
  streamed back intact across the 256 KiB chunk boundary, a photo from the
  photo picker arrived at its exact size (named `37.png`: the photo picker
  hides original names), and a cancelled picker returned nothing. Chrome's
  first run was completed once by hand, signed out, with usage and crash
  reporting turned off.
- Not covered: Android 10's document-picker fallback for photos, a provider
  that streams through a pipe, browsers other than Chrome, and a real
  identity provider (the disposable homeserver has no OAuth).

### Phase 4: notifications

Two builds, as decision 3 describes. An unconfigured build behaves like iOS's
default build: no prompt and no registration, and the app catches up when
opened.

1. **Shared Rust change (ABI 38).** Operation 217 takes the pusher's device
   name and `default_payload` from the app instead of hard-coding Apple's
   alert and "Bloat for iOS". The account scope is still added by the
   library. A plain-HTTP gateway is accepted only on the homeserver's loopback
   interface, for local tests. New sign-ins are named after the platform the
   library was built for ("Bloat for Android", "Bloat for iOS", "Bloat
   desktop"). Every lock entry is then rebuilt on its host, the Apple and
   Linux ones included.
2. **Shared Android notifications.** The app's Android module implements the
   iOS Runner's `dev.slopbot.bloat/mobile_push` channel: the Android 13
   notification permission, a generic "New message" alert on a Messages
   channel (none while Bloat is in the foreground), opening the account, room
   and event from a tapped alert, withdrawing read alerts, and clearing an
   account's alerts when a count-only push reports nothing unread. Push
   policy stays in Dart's `MobilePushAccount`. A Flutter plugin cannot vary
   its dependencies by app flavour, so this lives in the app, as APNs does in
   the iOS Runner, not in `desktop_services`.
3. **`fcm` flavour.** Firebase Messaging from Google's Maven repository,
   pinned with Gradle dependency verification and configured in code from
   values kept out of the repository (no Google services Gradle plugin),
   with automatic initialisation off. Sygnal's FCM data message reaches a
   messaging service that posts the alert. The gateway and pusher app ID come
   from `--dart-define`, as on iOS. Testing it end to end needs the owner's
   Firebase project and gateway.
4. **`unifiedpush` flavour.** The connector protocol, with the distributor's
   Matrix gateway discovered from the endpoint's server; a server without one
   is reported, never replaced by a public gateway. A small test distributor
   built here (no downloaded distributor app) and a loopback gateway let the
   emulator test the whole path: homeserver, gateway, distributor, alert.
5. Packaging checks that the `unifiedpush` APK contains no Firebase or Play
   services classes.

Status on 2026-11-28: phase 4 is done except FCM's end-to-end run, which
waits for the owner's Firebase project and gateway.
- Step 1: ABI 38. The x86_64 Android and Windows x64 lock entries were
  rebuilt once for it and not independently rebuilt. The arm64 Android,
  Windows ARM64, Linux and Apple entries are stale until rebuilt on their
  hosts. The live pusher test in `bloat_matrix` passed.
- Step 4: `integration_test/android_push_test.dart` passed on the Android 17
  x86_64 emulator. Bloat registered with the test distributor, found the
  gateway on the endpoint's server and stored a pusher named "Bloat for
  Android" with only the account scope in its payload. With Bloat in the
  background, a message from the other account went homeserver, gateway,
  distributor, Bloat (acknowledged) and showed a "New message" alert, and
  tapping the alert opened its room. Opting out removed the pusher, and the
  distributor saw the unregistration.
- Step 3: both `fcm` APKs build with dependency verification on; Firebase
  Messaging 26.0.2 (BoM 35.2.0) and its Play services libraries are pinned.
  Firebase's registration, Sygnal's FCM delivery and a real device with
  Play services are untested: there is no Firebase project yet.
- Step 5: the `unifiedpush` release APK has no Firebase, Play services or
  data-transport classes, and its runtime dependency tree has no such
  library. Open-source Google libraries remain: AndroidX, and Tink, Gson and
  JSR 305 through `flutter_secure_storage`, which is bundled on Android
  although only iOS uses it.
- Phase 2 named ABI filters but did not set them; plugins' 32-bit ARM
  libraries reached the APK. The app now packages `arm64-v8a` and `x86_64`
  only, replacing the list Flutter's Gradle plugin fills in.
- Not covered: a real distributor (ntfy) and server, battery management on
  real phones, an alert tapped after Android ended Bloat's process, the
  count-only clearing push (the test homeserver sent none), and Android 10
  to 12.

### Phase 5: validation, packaging and documentation

- An emulator integration test modelled on `tool/test_ios_chat.dart`
  against the disposable loopback homeserver (the emulator reaches the host
  at 10.0.2.2; **unverified** with the server running in WSL).
- Signed hardware runs on an arm64 phone, recorded separately as for other
  platforms.
- A packaging audit like the Windows one: check the `.so` inside the APK or
  bundle against `dnix.lock`, its 16 KB alignment, and the absence of fixture
  entry points.
- Notices for the Android libraries inside the APK (the Flutter embedding's
  AndroidX and Kotlin libraries, and in `fcm` builds Firebase and Google Play
  services) in the app's licences screen, which lists only the Rust crates,
  Dart packages and bundled assets today.
- New `docs/android.md` and `docs/android-todo.md`, rows in
  [`docs/README.md`](README.md), the platform list in the repository README
  and [`architecture.md`](architecture.md), and `android` as a platform value
  in `reviews-and-progress/findings.json`.

## Decisions

The owner accepted recommendations 1 to 8 on 2026-11-27, and decision 9,
which came up during phase 1, the same day. The reasons and the alternatives
that were turned down are kept for later review.

1. **CPU types:** `arm64-v8a` for devices and `x86_64` for the emulator, no
   32-bit. The ABI is 64-bit only, and supporting 32-bit would mean ABI work
   in Rust and Dart.
2. **Minimum Android version:** API 29 (Android 10), where all file access
   goes through the system pickers and there is no legacy storage path to
   test. Flutter and dnix default to API 24 (Android 7), which reaches more
   devices at the cost of more versions to test.
3. **Push:** two Android builds, chosen with a Gradle flavour. `fcm` uses
   Firebase Cloud Messaging through the operator's Matrix push gateway (such
   as Sygnal), like iOS with APNs; `unifiedpush` uses UnifiedPush, where the
   distributor's server is the Matrix gateway. *Revised on 2026-11-28:* the
   first answer was no push, then UnifiedPush only, but UnifiedPush alone
   misses notifications on phones whose battery management stops the
   distributor's connection, while Google Play services is exempt. The owner
   accepted Google's closed-source Firebase libraries in the `fcm` build only,
   pinned by hash; the `unifiedpush` build must contain no Firebase or Google
   Play services code. Both
   builds keep `dev.slopbot.bloat` and one signing key, so one can update the
   other; the app then withdraws the old registration. Bloat never falls back
   to a public UnifiedPush gateway, which would learn which rooms get
   notifications.
4. **Credential storage:** a `storage.*` implementation in
   `desktop_services` with a non-exportable Android Keystore key, matching
   how the desktop platforms keep secrets in the plugin. The faster
   alternative was `flutter_secure_storage` with explicit Android options, as
   iOS uses it.
5. **Browser sign-in in the first release:** yes, since password-only
   sign-in shuts out servers that only offer OAuth.
6. **Tablets and foldables:** the mobile shell everywhere, as on iPad,
   revisited after hardware testing.
7. **Distribution and signing:** local release APKs first, with the signing
   key and its password kept in OS credential storage and never in the
   repository. Play or F-Droid is decided later; Play also requires an app
   bundle and its own signing setup.
8. **Look:** the same Cupertino/Glass look as on other platforms, per
   AGENTS.md, rather than an Android-specific design.
9. **TLS verifier's Kotlin component:** its source is vendored unchanged, as a
   squashed git subtree of the upstream module at the commit both locked
   crates were published from, and built with Gradle, so everything shipped
   is built from reviewed source. Turned down: the upstream prebuilt AAR pinned
   by Gradle dependency verification (a prebuilt binary), and bundled Mozilla
   roots on Android instead of the system trust store (no JNI, but it ignores
   user-installed certificate authorities and Android trust updates, and
   changes shared Rust dependencies).

## Not covered by this plan

Background sync without push, Android Auto, wearables, widgets, share
targets, multiple windows on Android, and any change to the desktop or iOS
clients beyond the form-factor helper and the shared Rust changes listed in
phase 1.
