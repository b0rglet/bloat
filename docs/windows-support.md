# Windows native support preparation

Assessed 2026-11-06 against local commit `806b785`. This is a preparation and
implementation plan, not Windows support or a Windows test result. Work is
isolated on `work/windows-native-support`; the original checkout's uncommitted
notification work was not included. Reconcile that work before porting its
native behavior.

Follow-up the same day: committed `master` has advanced to `ae5cd07` with an
encrypted-notification routing fix. Start implementation from that committed
baseline (or newer), preserving this plan and leaving the main checkout's
remaining uncommitted work alone.

The first proposed target is **Windows 11 x64**, using the existing Flutter
Win32 runner. No Windows machine or virtualization is available for this phase.
Windows ARM64 and older Windows versions need their own build and acceptance
decisions. Keep Windows capabilities disabled until native tests pass, as
required by [AGENTS.md](../AGENTS.md).

## Native inventory

| Area | Evidence in this checkout | Windows work and owner |
| --- | --- | --- |
| Application host | `apps/bloat/windows` is a stock C++ runner with per-monitor DPI awareness and plugin registration. | Bloat: startup identity, single-instance routing, close/quit integration, packaging and activation registration. |
| Matrix library | `nativeTarget` and `dnix.json` declare `x86_64-pc-windows-msvc`; `dnix.lock` only contains macOS ARM64. | `bloat_matrix`: build/reproduce the DLL, audit dependencies/exports, integrate source builds with a Windows Flutter host. |
| Desktop services | The plugin manifest registers only macOS. Both the plugin's `_supported` and Bloat's `available` gates are macOS-only. | Plugin: Windows C++ implementation and lifecycle tests. Bloat: capability-aware use of individual services. |
| Notifications | Policy, thread visibility, deduplication and read tracking live in Dart. OS delivery and buffering are Swift. | Plugin: Windows delivery/history/settings and activation transport. Bloat retains Matrix decisions and preview policy. |
| Preferences | `DesktopPreferences.swift` persists five notification booleans through an app channel. | Bloat: durable Windows preferences with the same defaults. Implementing the shared plugin alone will not make `status()` work. |
| Credentials | `flutter_secure_storage` 10.3.1 resolves to Windows backend 4.2.2. `SessionVault` owns namespaces, account records and archived store keys. | Resolve the durability findings below before real sign-in; retain OS-protected storage and app-owned account policy. |
| Data directories | `path_provider_windows` 2.3.0 is locked. Rust's explicit directory protection is `cfg(unix)`. | Verify Windows ACLs, path identity, replacement writes, SQLite/WAL locking and reopen after termination. |
| Browser sign-in | The public API validates a callback route; macOS uses `ASWebAuthenticationSession`. | Plugin: system browser and cancellable callback transport. Runner: protocol registration/forwarding. SDK: state, PKCE and token exchange. |
| Attachments | Pick/save, image/file paste and destination-bound drops have typed, bounded APIs. | Plugin: native dialogs, clipboard and OLE drops, with cancellation/disposal tests. |
| Window/UI | Glass/Cupertino UI is shared; Windows scrolling and several Ctrl shortcuts exist. `QuitPresentation` is macOS-only. | Plugin: focus/visibility/chrome. Bloat: lifecycle policy, platform wording, remaining shortcuts and accessibility. Keep the Glass showcase independent. |
| Tooling/distribution | Build, signing, notification and process fixtures primarily target macOS/Unix. | Dart tooling, private fixture storage, packaging and a Windows acceptance record. `test_quit_windows.dart` tests Mac windows, not the Windows OS. |

## Build path: the first blocker

The native hook requires a reference hash, and `buildSource` explicitly rejects
a Windows host. Even a newly recorded DLL hash would not provide a working
Windows development build from a clean checkout.

Upstream has now merged the WSL handoff in
[`2fd2ed73b9037fe11436f2cde832d7e28d672fa9`](https://github.com/cypherstack/dnix/commit/2fd2ed73b9037fe11436f2cde832d7e28d672fa9).
Native Windows Dart/Flutter can invoke Nix through `wsl.exe`, translate paths
and copy the result back. This resolves the missing upstream mechanism; Bloat
still needs integration because it uses its own Dart hook and the older flake
pin. Updating the flake input alone does not adopt dnix's Dart runner. See the
[upstream WSL implementation](https://github.com/cypherstack/dnix/blob/2fd2ed73b9037fe11436f2cde832d7e28d672fa9/lib/src/wsl_build.dart).

Retain Bloat's mandatory source/hash checks when adapting that handoff. The
general dnix hook defaults to prebuilt mode and falls back to dev mode without
a lock; neither behavior is allowed here. Its WSL script also inherits the
distribution's Nix configuration, so explicitly retain disabled remote builders.
Reuse the source-build mechanism without adopting those mode defaults. This is
local implementation work, not a prerequisite the user must arrange before a WIP.

The pinned dnix source, commit
`e91763ef25d084b3a5cf271a0cfee69159b1f779`, declares Linux x64/ARM64 and macOS
ARM64 build hosts. Its `nix/environment.nix` includes Windows MSVC targets on
those hosts, using the pinned Windows SDK/CRT and cross compiler. This local,
evaluation-only check confirms the Windows package is exposed on this Mac:

```sh
cd packages/bloat_matrix
nix --extra-experimental-features 'nix-command flakes' eval \
  --json --no-write-lock-file .#packages.aarch64-darwin \
  --apply builtins.attrNames
```

The result includes `x86_64-pc-windows-msvc`. This corrects the earlier
Linux-only cross-build guidance; it does **not** establish that Bloat's bundled
SQLite, AWS-LC or complete Rust graph compiles for Windows. No DLL was built or
Windows hash added in this assessment.

Implement in this order:

1. Attempt the pinned cross-build; inspect PE architecture, exported `bloat_*`
   symbols and dependent DLLs. Record failures against actual dependencies.
   Independently compile again and require byte equality before treating a new
   lock entry as verified. The current verifier bypasses the Dart artifact
   cache, but the non-Apple source path runs plain `nix build`, which can reuse
   an existing Nix result. Extend that path to force a derivation rebuild (Nix's
   `--rebuild` compares it with the existing result) before counting it as an
   independent Windows compilation. Preserve existing lock entries and ABI 17.
2. Pin and integrate the new dnix Windows-to-WSL handoff into Bloat's strict
   source hook. WSL2/Nix belongs on the future Windows development machine; it
   is unavailable here and is not an end-user runtime dependency. Build the
   same local sources and verify returned bytes against `dnix.lock`. Do not
   accept an arbitrary DLL path, download a Bloat binary, enable remote builders
   or fall back to unlocked `cargo build`.
3. Specify path conversion, tracked-source inclusion, spaces/Unicode paths,
   argument-array process launching, canonical cache fingerprints across path
   separators, build serialization, cancellation and atomic cache publication.
   Test changed/missing sources, missing lock/target, corrupt cache and failed
   builder. Include Windows Git worktree metadata as seen from WSL, not just a
   plain checkout. Preserve LF source bytes, executable bits, symlinks and the
   vendored-source checksum exceptions when preparing `.gitattributes`.
   Copying a DLL into a cache is not this integration.
4. On Windows, load the verified asset through the existing public Dart API.
   Exercise buffers, bounded streams, cancellation, isolate death and real
   encrypted Matrix operations. Cross-compilation alone does not pass this gate.

The reference commands, from `packages/bloat_matrix` on a supported build host,
remain:

```sh
dart tool/update_native_lock.dart x86_64-pc-windows-msvc
dart tool/verify_native.dart x86_64-pc-windows-msvc
```

These are future build entrypoints, not commands run during preparation; the
verifier needs the non-Apple rebuild correction above. Follow the
[native build rules](native-ffi.md#source-only-dnix), including tracked inputs,
independent compilation and mandatory hash verification. Keep project tooling
Dart-only.

## Notifications: choose the backend with packaging

Keep the typed `desktop_services` API. Do not route OS notifications through
Rust or introduce another Matrix sync owner. Evaluate these native integrations:

| Backend | Benefit | Integration cost |
| --- | --- | --- |
| Windows App SDK `AppNotificationManager` | Microsoft's current app-notification API supports ordinary Win32 applications, with registration and activation facilities. | Separately versioned native runtime, bootstrap/deployment integration and CMake/C++/WinRT setup. Flutter's generated Visual Studio project does not supply these automatically. |
| OS `Windows.UI.Notifications` plus `INotificationActivationCallback` | Uses Windows system APIs; our adapter and COM activator can be source-compiled without adding a notification runtime download. | We own AppUserModelID/shortcut/COM registration, process routing and history handling. More native lifecycle code to maintain. |

For the first source-only port, start by prototyping the **OS API path** in the
private plugin and runner. This is a proposed choice pending a Windows spike.
The earlier desktop assessment names the Windows App SDK; retain it as an
alternative if its dependency/deployment model meets the repository's build
requirements. Do not silently introduce a binary downloader to adopt it.
Microsoft documents [Win32 toast delivery](https://learn.microsoft.com/en-us/windows/win32/shell/quickstart-sending-desktop-toast),
[application identity](https://learn.microsoft.com/en-us/windows/win32/shell/enable-desktop-toast-with-appusermodelid),
[COM activation](https://learn.microsoft.com/en-us/windows/win32/api/notificationactivationcallback/nn-notificationactivationcallback-inotificationactivationcallback)
and [Windows App SDK integration](https://learn.microsoft.com/en-us/windows/apps/windows-app-sdk/use-windows-app-sdk-in-existing-project).

Start with a per-user, unpackaged development install at a stable location.
The app/installer owns its AppUserModelID, activation CLSID, shortcut, callback
scheme and cleanup. Separate development/test identities and data directories
prevent competing builds from taking each other's activation or vault. Final
installer technology, publisher/signing identity and MSIX distribution remain
packaging decisions.

Required behavior, independent of backend:

- Initialize native activation before the Flutter engine or account store.
  Route later launches to the current process through bounded, current-user-only
  IPC. Activation can launch the same app executable; it must not open a second
  SDK/store owner. For the App SDK alternative, subscribe to `NotificationInvoked`
  before `Register`, per its [activation contract](https://learn.microsoft.com/en-us/windows/windows-app-sdk/api/winrt/microsoft.windows.appnotifications.appnotificationmanager.notificationinvoked).
- Buffer opaque actions until Dart restores the account, then drain explicitly.
  Preserve the existing limits: 32 pending actions, 64 handled actions, 512 seen
  markers and 1,000 viewed markers. Initial unbound startup differs from explicit
  `setScope(null)` after logout. Invalid, stale-account or duplicate payloads
  must not navigate or create accounts.
- Keep `identifier` (replacement), `target` (routing/cleanup), `marker` (event)
  and `visibilityTarget` (focused content) distinct. Encode bounded tag/group
  identifiers and versioned activation data; escape XML and argument values.
  Never include tokens, store keys or hidden preview text in activation data.
  OS-retained routing metadata still needs the existing privacy disclosure.
- Serialize delivery decisions with scope/configuration revisions and recheck
  immediately before submission. Windows has no equivalent of the current
  macOS presentation delegate fence. Test that difference; remove invalidated
  cards without a late removal deleting their newer replacement. Port read,
  focus, preview-change, logout and thread races before enabling delivery.
- Query real settings, map blocked/unsupported states honestly and open Windows
  notification settings from an explicit action. Do not simulate an Apple
  permission dialog. Honor Do Not Disturb and lock-screen policy; accepted
  submission does not prove visible delivery or audible sound. The App SDK
  alternative requires a non-elevated process, per its
  [quickstart](https://learn.microsoft.com/en-us/windows/apps/develop/notifications/app-notifications/app-notifications-quickstart).
- Keep taskbar badges a separate capability. A Dock badge does not establish
  Windows badge support. Make unsupported badge behavior explicit in the app;
  notification support must not imply verified badge or sound presentation.
- Marshal native callbacks to the platform thread. Disposal revokes callbacks,
  ends streams and settles pending results once. Secondary engines cannot take
  notification ownership. Quit preserves delivered cards for activation; logout
  clears account cards and invalidates scope.

New notifications while Bloat is fully exited are outside this first port.
Clicking an already delivered card is a separate requirement. Keep sync in the
running application; no push service or background helper is proposed.

## Credential and local-store findings

The exact locked source was inspected in the local Pub cache:
`flutter_secure_storage_windows-4.2.2/lib/src/flutter_secure_storage_windows_ffi.dart`.
Although its README describes AES-GCM/Credential Manager, the default Dart path
uses `DpapiJsonFileMapStorage`, with `CryptProtectData`/`CryptUnprotectData`, and
stores a protected map in `flutter_secure_storage.dat`. Bloat's default
`WindowsOptions` disables backward compatibility. DPAPI provides
[Windows user-bound protection](https://learn.microsoft.com/en-us/windows/win32/api/dpapi/nf-dpapi-cryptprotectdata);
do not introduce a plaintext vault.

Source review found issues to resolve before enabling sign-in:

- Decryption and JSON format failures delete the vault file. All session and
  archived-key entries share that map; preserve failed data for recovery.
- Read `FileSystemException`s are treated as an absent map even when the cause
  may be access failure. Distinguish missing data from unreadable data.
- Saves overwrite the committed file directly and retry filesystem errors in
  an unbounded loop. Use recoverable replacement writes and bounded failures;
  test interruption during refresh and archival.
- Some diagnostics interpolate `FormatException`, which can include decoded
  input. Sanitize dependency logs so credentials cannot enter them.
- Serialization is in-process. Establish process ownership before opening
  storage so a second process cannot overwrite newer entries with an older map.

These are static findings, not reproduced Windows failures. Prefer a narrow,
reviewed dependency fix or a private Windows storage implementation over
changing macOS Keychain behavior. A wrapper around `SessionVault` cannot undo
deletion or logging inside its dependency. Keep namespaces, session/archived-key
policy and sign-out intent in Bloat. Any reusable OS vault implementation must
preserve the OS credential-protection requirement.

`path_provider_windows` derives application support storage under Roaming
AppData using executable `CompanyName`/`ProductName`, currently
`dev.slopbot`/`Bloat`. Freeze identity and decide a migration-safe local versus
roaming store policy before release. Test Unicode/long paths, user-only ACLs,
encrypted workspace replacement, file-sharing failures, SQLite/WAL reopen and
logout after restart. The Unix `0700` comment in the workspace writer does not
establish Windows directory protection.

## Other native integration

**Preferences and UI.** Implement Bloat's app preference channel on Windows,
preserving notifications/previews/mentions-only off and sound/badge on as stored
defaults. Native privacy changes still precede preference-save acknowledgement.
Use service capabilities instead of blanket availability so a missing browser
or file backend cannot disable working window services or appear supported.
Change macOS/Keychain-only messages when Windows services are actually enabled.
Retain Cupertino/Glass controls, solid message surfaces and platform scrolling.

**Window lifetime.** The runner sets `SetQuitOnClose(true)` and has no Bloat quit
channel. Integrate checked exit and test Alt+F4, close, explicit Quit, OS session
end and activation during teardown. Proposed initial Windows behavior is
close-to-exit; hidden-window sync needs a discoverable reopen/quit affordance
before it is offered. Decide that UX during the Windows spike. Preserve the
bounded user-quit policy when adding Windows support: no token-refresh/network
prerequisite or helper process. Measure process exit separately from hiding.

**Browser authentication.** Use the system browser and accept only the configured
scheme/host/path for a pending request. Keep `dev.slopbot.bloat:/auth/callback`
unless SDK/app registration changes deliberately. The installer registers and
quotes the executable route; the runner forwards callbacks to the current
owner. Cancellation settles once and discards late callbacks. Test oversized
or hostile URLs, duplicates, provider errors and cancellation before exchange.
A loopback route is an alternative only after checking SDK/provider support.
Browser launch success is never sign-in success.

**Files, clipboard and drops.** Use native open/save dialogs, file/image clipboard
APIs and OLE drops on the Flutter window. Preserve four files maximum, 16 MiB
per file, pre-decode image bounds, one dialog per engine and captured drop
context/epoch. Reject virtual/unreadable items until implemented. Handle
cancellation and teardown without dangling callbacks. Export plaintext only to
the selected destination; no persistent plaintext staging cache.

## Implementation sequence

| Step | Deliverable | Exit criterion |
| --- | --- | --- |
| 1. Build plumbing | Verified Windows DLL, host/build integration, dependency/export audit and isolated cache. | Two source compilations agree; clean Windows Flutter build loads the public ABI. |
| 2. Safe application host | Stable identity, one process/store owner, durable vault/preferences, window state and close/quit routing. | Real restart, denied-storage, interrupted-write, logout and duplicate-launch tests pass. |
| 3. Notifications | Source-built plugin backend, early activation, history cleanup, settings and capability wiring. | Running/closed-window/exited-app clicks, privacy/read/thread races and OS delivery observations pass. |
| 4. Sign-in and files | Browser callback transport, native dialogs, clipboard and destination-bound drops. | Provider cancellation/redirects, file limits, destination changes and teardown pass. |
| 5. Distribution | Private installer, registration/unregistration, upgrades and signing strategy. | Clean-machine install/update/uninstall, identity continuity and store recovery pass. |

With only this Mac, source review, contract design, portable state-machine tests
and isolated cross-compilation experiments are possible. They cannot certify
COM activation, Windows credential storage or desktop behavior. Do not add an
uncompiled plugin shell solely to change capability flags.

## Future Windows workstation and acceptance

Use a separate Windows 11 x64 machine with Flutter 3.47.2/Dart 3.13.2, Git,
Visual Studio's **Desktop development with C++** workload, Windows SDK and C++
ATL components required by the locked secure-storage plugin. Use Rust 1.99.1 for
checks. Pin actual MSVC/Windows SDK versions when the first build passes. Local
WSL2/Nix is needed for the dnix handoff; end users do not need
Rust or Nix. See [Flutter's setup instructions](https://docs.flutter.dev/platform-integration/windows/setup).

Verify `flutter doctor -v` and `flutter devices`. From the workspace root run
`flutter pub get --enforce-lockfile`. After resolving the build blockers, run
`flutter build windows --release` from `apps/bloat`. Regenerate plugin
registrants through Flutter instead of editing generated files. Use Dart
tooling; the existing Bash/Swift fixtures are not Windows test entrypoints.

The Windows acceptance record must name revision, lock hash, OS build,
toolchains, installed identity and observed versus simulated cases:

- DLL/ABI checks; encrypted login/restore, sends, media, reconnect and durable
  queue recovery; paused streams, cancellation and isolate teardown.
- Vault unavailable/corrupt, interrupted save, account switch, failed logout
  cleanup, restart, update and separate-user access. Preserve recovery data and
  never log secret values.
- OS notification enable/disable, Do Not Disturb, previews off, sound,
  lock/unlock, minimized/focused windows, separate room/thread cards, burst
  replacement, read clearing and unavailable badges. Observe actual banners and
  sound separately from API acceptance.
- Click before account restore, while running, after actual exit, during quit,
  after logout/upgrade and from competing installs. Test malformed activation
  data and single ownership with multiple engines.
- Browser registration/cancellation, blocked callbacks, picker cancellation,
  clipboard bounds, stale drops and engine disposal.
- Close/quit latency, OS shutdown, suspend/resume, per-monitor DPI, keyboard
  navigation, high contrast, screen readers, mouse wheel and precision touchpad.

Keep `flutter analyze`, app/plugin/Glass `flutter test`, package `dart test`,
and Rust formatting, Clippy and tests through
`packages/bloat_matrix/rust/Cargo.toml` in implementation checks. Existing macOS
regressions must stay green; test doubles do not replace Windows acceptance.

## Evidence from this preparation

Read the local runner, plugin/channel contract and gate, vault/workspace
writers, quit adapter, native hook/flake/lock and exact locked Windows
storage/path-provider sources. Consulted the linked primary Microsoft/Flutter
documentation. Evaluated the pinned flake's macOS-host package names without
compiling. Only documentation changed; platform gates, dependencies, ABI and
native hashes are unchanged. No Windows execution, OS-vault access, app launch,
installer registration, upload or remote repository change was performed.
