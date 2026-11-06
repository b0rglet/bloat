# Windows native support WIP

Started 2026-11-06 in the isolated `work/windows-native-support` worktree,
based on committed `master` at `6fd672c`. The original checkout's uncommitted
work remains separate. This includes the committed encrypted-notification
routing fix from `ae5cd07`; reconcile later notification changes before porting
their native behavior.

The targets are **Windows 11 x86_64 and ARM64**, using the existing Flutter
Win32 runner and native binaries for each architecture. Both are first-class
targets in this WIP; running the x64 executable under ARM64 emulation does not
validate the ARM64 build. No Windows machine or virtualization is available
here. Keep Windows capabilities disabled until native tests pass, as required
by [AGENTS.md](../AGENTS.md). Older Windows versions remain a separate decision.

## Native inventory

| Area | Evidence in this checkout | Windows work and owner |
| --- | --- | --- |
| Application host | The runner has a default-off single-instance WIP: lease before Flutter, named-pipe handoff, and quit coordination. Its six source files cross-compile for both CPUs. | Bloat: native runner acceptance, final identity/data paths, packaging and activation registration. |
| Matrix library | Both Windows MSVC DLLs have reproduced hashes in `dnix.lock`; the strict hook has a Windows-to-WSL build path. | `bloat_matrix`: validate the native asset and its runtime dependencies with Windows Flutter on both architectures. |
| Desktop services | The plugin manifest registers only macOS. Both the plugin's `_supported` and Bloat's `available` gates are macOS-only. | Plugin: Windows C++ implementation and lifecycle tests. Bloat: capability-aware use of individual services. |
| Notifications | Policy, thread visibility, deduplication and read tracking live in Dart. The Windows C++ state component has portable tests; OS delivery remains macOS-only. | Plugin: Windows delivery/history/settings and activation transport. Bloat retains Matrix decisions and preview policy. |
| Preferences | `DesktopPreferences.swift` persists five notification booleans through an app channel. | Bloat: durable Windows preferences with the same defaults. Implementing the shared plugin alone will not make `status()` work. |
| Credentials | `SessionVault` now refuses Windows access before calling the locked storage dependency. A private DPAPI replacement compiles for both CPUs, with portable failure tests. | Finish path/migration and app-channel integration, then pass real storage acceptance before enabling sign-in. Bloat retains account/archive policy. |
| Data directories | `path_provider_windows` 2.3.0 is locked. Rust's explicit directory protection is `cfg(unix)`. | Verify Windows ACLs, path identity, replacement writes, SQLite/WAL locking and reopen after termination. |
| Browser sign-in | The public API validates a callback route; macOS uses `ASWebAuthenticationSession`. | Plugin: system browser and cancellable callback transport. Runner: protocol registration/forwarding. SDK: state, PKCE and token exchange. |
| Attachments | Pick/save, image/file paste and destination-bound drops have typed, bounded APIs. | Plugin: native dialogs, clipboard and OLE drops, with cancellation/disposal tests. |
| Window/UI | Glass/Cupertino UI is shared; Windows scrolling and several Ctrl shortcuts exist. `QuitPresentation` is macOS-only. | Plugin: focus/visibility/chrome. Bloat: lifecycle policy, platform wording, remaining shortcuts and accessibility. Keep the Glass showcase independent. |
| Tooling/distribution | Build, signing, notification and process fixtures primarily target macOS/Unix. | Dart tooling, private fixture storage, packaging and a Windows acceptance record. `test_quit_windows.dart` tests Mac windows, not the Windows OS. |

## Build path: source-only WSL integration

Upstream has now merged the WSL handoff in
[`2fd2ed73b9037fe11436f2cde832d7e28d672fa9`](https://github.com/cypherstack/dnix/commit/2fd2ed73b9037fe11436f2cde832d7e28d672fa9).
Native Windows Dart/Flutter can invoke Nix through `wsl.exe`, translate paths
and copy the result back. Bloat now pins this revision and adapts the handoff
inside its own strict Dart hook. Updating the flake input alone would not adopt
dnix's Dart runner. See the
[upstream WSL implementation](https://github.com/cypherstack/dnix/blob/2fd2ed73b9037fe11436f2cde832d7e28d672fa9/lib/src/wsl_build.dart).

The adaptation retains Bloat's mandatory source/hash checks. The
general dnix hook defaults to prebuilt mode and falls back to dev mode without
a lock; neither behavior is allowed here. Its WSL script also inherits the
distribution's Nix configuration; Bloat explicitly disables remote builders.
The adapted source retains the upstream MIT license in
`packages/bloat_matrix/tool/dnix-LICENSE`.

Implemented locally:

- Map x64 to `x86_64-pc-windows-msvc` and ARM64 to
  `aarch64-pc-windows-msvc`. The pinned flake exposes both on Linux x64/ARM64
  and Apple Silicon macOS build hosts, using pinned SDK/CRT cross toolchains.
- On Windows, inspect the Git index once and snapshot only tracked native
  inputs, including local edits, into a fresh directory. Do not pass a Windows
  Git worktree's `.git` pointer into WSL. No app files or build products enter
  the snapshot. Preserve bytes and restore executable modes from the index;
  reject native symlinks explicitly until snapshot support exists.
- Launch `wsl.exe` with argument arrays, pass paths as shell positional
  arguments and use `wslpath`. Copy the snapshot onto Linux storage before
  invoking Nix. Spaces, Unicode and shell metacharacters remain path data.
  `.gitattributes` fixes native config line endings and preserves vendored bytes.
- Require a reference hash before invoking the builder, serialize each local
  cache entry and verify every reused or newly built DLL. Keep architecture
  output paths separate. Failed builders and mismatched bytes cannot become
  a verified asset. The WSL copy publishes to a fresh output atomically.
- Force `nix build --rebuild` in `verify_native.dart` for non-Apple targets,
  including WSL. This recompiles the native derivation and asks Nix to compare
  it with the prior result; merely hitting the Nix store is not verification.

The default WSL distribution needs WSL2 and Nix. A different installed
distribution can be selected in the consuming app's `pubspec.yaml`:

```yaml
hooks:
  user_defines:
    bloat_matrix:
      wsl_distribution: Ubuntu
```

This is a development build requirement, not an end-user runtime dependency.
The standalone native tools use WSL's default distribution; `wsl_distribution`
configures the Flutter hook. The reference commands, from `packages/bloat_matrix`,
are:

```sh
dart tool/update_native_lock.dart x86_64-pc-windows-msvc aarch64-pc-windows-msvc
dart tool/verify_native.dart x86_64-pc-windows-msvc
dart tool/verify_native.dart aarch64-pc-windows-msvc
```

Both DLLs were source-built on this Mac, independently recompiled with Nix's
`--rebuild` check and recorded in `dnix.lock`. PE inspection confirms the
expected architectures and public ABI exports.

Follow the [native build rules](native-ffi.md#source-only-dnix). Still required
before Windows acceptance: execute the actual Windows/WSL handoff, test process
interruption and recovery, repeat the dependency/load audit on Windows, then
exercise the asset through the public Dart API on both Windows architectures.
Exercise bounded streams, cancellation, isolate death and encrypted Matrix
operations. Cross-compilation and POSIX handoff simulations do not pass this gate.

DLL inspection is also an installer input: both Windows references import
`VCRUNTIME140.dll`, Universal CRT API sets and Windows system libraries. The
installer must provide the required runtime dependencies for each native
architecture, and clean-machine tests must confirm DLL loading. Do not mistake
the successful build on a developer machine for proof of complete packaging.
The ten `bloat_*` public exports are present; the linked AWS-LC entropy library
also exports nine prefixed `aws_lc_0_46_0_jent_*` symbols. ARM64 additionally
exports `blake3_compress_in_place_portable` from the linked dependency.

## Portable notification state

`packages/desktop_services/windows/notification_gate.{h,cpp}` implements bounded
native state for pending posts, scope binding, buffered activation, replacement,
focus/visibility/read suppression, configuration changes and disposal. It uses
opaque identities only, with no Matrix or Flutter dependency. Source builds with
C++17 and runs through `dart tool/test_windows_native.dart` (also in `check.sh`).
The tests run on this Mac. The same sources also compile with warnings denied
and link into x86_64 and ARM64 Windows test executables using dnix's pinned
Zig/Clang, LLD and Windows SDK/CRT. Those executables have not been run; native
MSVC and Windows execution remain outstanding for both architectures. There is
no registered Windows plugin or notification OS adapter yet.

## Startup and activation foundation

`startup_router.{h,cpp}` adds a versioned, bounded activation frame and a
portable owner-thread router. Frames carry show requests, opaque notification
targets or browser callbacks; they are never shell command lines. Decode checks
field lengths, UTF-8, controls, type-specific fields and trailing bytes within a
16 KiB limit. The Win32 transport authenticates peers before dispatch and never
logs or persists callback URLs.

Show requests coalesce until Flutter is ready. Notification clicks use the
existing bounded `NotificationGate` queue and wait for explicit account binding.
Logout filters stale scopes. Quit rejects new ingress without falsely
acknowledging delivery; cancelling quit retains already queued clicks. Disposal
is terminal, and a secondary router cannot become an owner.

Browser callbacks require an already pending request and an exact configured
custom-protocol route. Scheme/host matching is case-insensitive and path matching
is exact; malformed escapes, unexpected hosts, userinfo, ports and oversized
URLs are rejected. Only one result is queued. Cancellation and quit discard it.
This is transport validation: the Matrix SDK still validates OAuth state and
PKCE, including a stale same-route callback arriving during a newer flow.

Browser launch and COM/URL registration remain pending. The transport and
experimental runner wiring below are implemented but not enabled by default.

### Single-instance handoff WIP

`windows_activation.{h,cpp}` implements one overlapped named-pipe instance on
the owner platform thread. An explicit protected DACL admits the current logon
session, omits the client right to create pipe instances, and rejects remote
clients. Both ends compare the peer process's user and logon SIDs. The first
server requests exclusive pipe-name creation and retains its handle across
connections. These checks follow Microsoft's
[named-pipe access-control contract](https://learn.microsoft.com/en-us/windows/win32/ipc/named-pipe-security-and-access-rights).
They do not protect against arbitrary malicious code already running as the
same user/logon. Separate-user/session runtime tests remain pending.

Messages are capped at 16 KiB. The server defaults to a one-second connection
deadline and the secondary has a three-second connection/reply deadline. Work
per pump is bounded. DSR1 replies distinguish accepted, rejected and unavailable
routing. After attempting a write, a missing or invalid reply is **uncertain**;
the client never automatically resends or becomes another store owner.
Acceptance means the router accepted the action, not that Windows displayed a
notification or Flutter completed navigation.

The server waits for client close before disconnecting, so it does not discard
an unread buffered reply. It never calls a peer-blocking pipe flush. Stop
prevents further dispatch and cancels pending I/O; buffers and `OVERLAPPED`
state remain alive until cancellation completes, as required by
[CancelIoEx](https://learn.microsoft.com/en-us/windows/win32/api/ioapiset/nf-ioapiset-cancelioex).
Request deadlines bound peer waits, not kernel cancellation latency; native
teardown timing still requires measurement.

The app's `startup_host.{h,cpp}` chooses the temporary WIP identity and claims
`instance.lock` before constructing Flutter. A secondary only forwards its
activation and exits. The primary pumps pipe events alongside window messages,
waits for the first frame before showing pending launch requests, and retains
the lease through engine teardown. Its private directory is
`LocalAppData\\dev.slopbot.Bloat.WindowsWip`, separate from the legacy roaming
vault. This currently stores ownership locks only; it is not a credential/store
migration. Align the eventual lease, Matrix directory and vault identity before
enabling real accounts.

The CMake option **`BLOAT_WINDOWS_STARTUP_WIP` defaults to `OFF`**. Build/runtime
acceptance is required before changing that default. With the option enabled,
normal launch and `--bloat-show` route show requests. The parser reserves
`--bloat-notification <scope> <target> <marker>` and
`--bloat-callback <uri>` as bounded literal arguments, but the app host returns
unavailable for those routes until their Dart consumers/native services are
validated. The generic pipe/router fixture exercises all three kinds. Native
activation values are consumed before Dart entrypoint arguments are set.

The experimental `windowsStartup` app channel receives the existing checked
quit coordinator's begin/restore/finish signals. Begin blocks new activation;
showing a save-failure dialog does not reopen ingress; finish after cancelled
quit resumes it. This does not enable macOS-style fast quit, window withdrawal,
notification delivery, browser sign-in or Windows credential access. A default
build has no channel handler and Dart tolerates its absence.

`windows_activation_native_test` includes separate child processes for actual
lease contention, typed handoff, duplicate/unsolicited rejection, idle and
oversized clients, acknowledgement timeout, cancelled quit, pending-read
cancellation and recovery after terminating its own synthetic owner. It also
links and exercises the app host with isolated identity/path parameters and no
Flutter engine or visible window. It compiles/links for both CPUs here; none of
these native cases have executed yet. Test state is disposable and synthetic.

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

These are static findings, not reproduced Windows failures. A wrapper around
`SessionVault` cannot undo deletion or logging inside its dependency. This WIP
therefore adds a private Windows implementation in `desktop_services` while
keeping namespace, session/archive policy and sign-out intent in Bloat. The
macOS Keychain path is unchanged. `SessionVault` explicitly fails all Windows
operations before reaching the old dependency; a regression test verifies that
read, probe, write, delete and archive operations make no storage calls.

### Private protected-store prototype

`protected_store.{h,cpp}` owns bounded opaque records and transactions, separate
from Win32. Every operation acquires an exclusive lease and reloads committed
records; a failed write cannot leave a cached map that overwrites a later
transaction. Malformed, oversized, undecryptable or unreadable data is preserved.
Clear commits an encrypted empty map rather than reviving a recovery copy. The
portable tests inject read, decrypt, encrypt, staging, flush and publication
failures, including an uncertain result after publication. These simulate the
backend contract; they do not prove Windows crash durability.

`windows_store.{h,cpp}` supplies current-user DPAPI protection, an exclusive
process-lifetime `instance.lock`, a transaction lease, private file/directory
DACLs, and ciphertext-only staging followed by same-directory replacement.
The caller supplies a dedicated directory on a fixed local drive with a trusted
existing parent. Network/device/relative paths, unexpected owners/permissions,
reparse points and multiply linked files are rejected. Only an actually missing
file is treated as an absent vault. Access failures return sanitized errors
without an unbounded retry or destructive recovery. Temporary serialized
plaintext and DPAPI output buffers are wiped; this does not guarantee erasure
of every in-memory string copy.

Writes call [FlushFileBuffers](https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-flushfilebuffers)
before publishing with
[MoveFileExW](https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-movefileexw)
replacement and write-through flags. The committed file is never opened for
truncation. Startup does not promote `vault.v1.pending`, and failure cleanup
touches only validated protected staging data. Native interruption, filesystem,
disk-full and power-loss behavior remains an acceptance gate.

The new `vault.v1` format is **not** a migration of
`flutter_secure_storage.dat`. No production channel or app path selects it yet.
Before enabling access, choose the app-owned local directory, detect legacy
data without interpreting it as a fresh account, implement/test an explicit
non-destructive migration, and settle failures once through the typed API.
Do not silently switch paths or invoke the old backend to recover data.

The Windows-only `windows_store_native_test` uses disposable synthetic values
and checks DPAPI round trips, private ACL enforcement, competing backend
ownership, sharing failures, corruption preservation, clear and reopen. It
compiles/links for both Windows CPUs here but has **not executed**. Separate
processes/users, actual termination, long paths and migration still need native
fixtures and execution on each architecture.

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

**Window lifetime.** The runner sets `SetQuitOnClose(true)`. The default-off WIP
adds activation coordination during checked exit, without changing the existing
macOS presentation or enabling Windows fast quit. Test Alt+F4, close, explicit Quit, OS session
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
| 1. Build plumbing | Verified Windows x86_64/ARM64 DLLs, host/build integration, dependency/export audits and isolated caches. | Two source compilations agree per architecture; native Windows Flutter builds load the public ABI. |
| 2. Safe application host | Stable identity, one process/store owner, durable vault/preferences, window state and close/quit routing. | Real restart, denied-storage, interrupted-write, logout and duplicate-launch tests pass. |
| 3. Notifications | Source-built plugin backend, early activation, history cleanup, settings and capability wiring. | Running/closed-window/exited-app clicks, privacy/read/thread races and OS delivery observations pass. |
| 4. Sign-in and files | Browser callback transport, native dialogs, clipboard and destination-bound drops. | Provider cancellation/redirects, file limits, destination changes and teardown pass. |
| 5. Distribution | Private installer, registration/unregistration, upgrades and signing strategy. | Clean-machine install/update/uninstall, identity continuity and store recovery pass. |

With only this Mac, source review, contract design, portable state-machine tests
and isolated cross-compilation experiments are possible. They cannot certify
COM activation, Windows credential storage or desktop behavior. Do not add an
uncompiled plugin shell solely to change capability flags.

## Future Windows workstation and acceptance

Use native Windows 11 x86_64 and ARM64 test environments, each with the matching
Flutter 3.47.2/Dart 3.13.2 distribution, Git, Visual Studio's **Desktop development
with C++** workload, Windows SDK and matching MSVC/ATL components required by
the locked secure-storage plugin. Use Rust 1.99.1 for checks. Pin actual
MSVC/Windows SDK versions when the first build passes. Local WSL2/Nix is needed
for the dnix handoff; end users do not need Rust or Nix. See
[Flutter's setup instructions](https://docs.flutter.dev/platform-integration/windows/setup).

Verify `flutter doctor -v` and `flutter devices`. From the workspace root run
`flutter pub get --enforce-lockfile`. After resolving the build blockers, run
`flutter build windows --release` from `apps/bloat`. The locally inspected
Flutter 3.47.2 command selects x64 or ARM64 from its host platform; use native
ARM64 Flutter/Dart for the ARM64 build. Do not invent an unsupported
`--target-platform` option for this command. Regenerate plugin
registrants through Flutter instead of editing generated files. Use Dart
tooling; the existing Bash/Swift fixtures are not Windows test entrypoints.

The Windows acceptance record must name revision, architecture, lock hash, OS
build, toolchains, installed identity and observed versus simulated cases. Run
the full checklist separately on x86_64 and ARM64:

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

## Local evidence and remaining limits

The [local validation record](benchmarks/windows-native-wip-20261106.json)
contains the DLL hashes, PE architectures, imports/exports, source-snapshot
comparison and test results. These are build results from this Mac, not a
Windows runtime acceptance record.

Read the runner, plugin contract/gate, vault/workspace writers, quit adapter,
native hook and exact locked Windows storage/path-provider sources. Consulted
the linked primary documentation and local Flutter Windows build command.
Build tests cover both target mappings, missing/inconsistent hashes, changed
sources, corrupt caches, rejected source bytes, real Git worktrees, executable
modes and path quoting. The WSL script is exercised with a real POSIX shell and
a fake Nix process; it has not run through `wsl.exe` here. Evaluating a real
tracked-source snapshot and the Git worktree produces identical Nix derivation
paths for both Windows targets on this Mac.

Portable C++ tests cover cold activation, scope changes/logout, duplicate
clicks, both focus/visibility event orders, replacement/read/privacy races,
bounded queues, badge revisions and disposal. The
[storage/startup validation record](benchmarks/windows-storage-startup-wip-20261106.json)
adds failure-preserving storage transactions, activation framing and browser
route checks. `dart tool/test_windows_native.dart` runs four portable suites
on this Mac and includes the DPAPI/ACL and separate-process activation fixtures
when run on Windows.
`dart tool/cross_windows_native.dart` resolves compilers and the SDK from the
locked dnix derivation, compiles/links all six executables for both CPUs, and
audits their PE architectures. It never executes the Windows binaries. Local
logs and the generated report live under `.tools/windows-cross`. It also compiles
the six runner translation units against the installed matching Flutter source
headers for each CPU. This does not link or run the Flutter application. Run
with Flutter's Dart, or point `BLOAT_FLUTTER_SOURCE` at that source checkout.
The [activation validation record](benchmarks/windows-activation-wip-20261106.json)
separates host execution, native fixture linking and runner compilation.

The toast/COM adapter, registration, credential migration, preferences,
plugin/channel integration and native acceptance remain pending. The
experimental runner/transport are prepared behind a default-off build option.
Platform capability gates and ABI 17
remain unchanged; Windows credential access is explicitly blocked. No Windows
execution, real credential access, installer registration, upload or remote
repository change was performed.
