# Developing Bloat

Bloat is private. Work locally, and follow [the repository instructions](../AGENTS.md).
Authorized remote work targets the private Gitea repository below. Pushes and
other remote writes require an explicit user request.

## Repository workflow

The default branch is `master`. The sole remote is `origin`, using SSH on port
222; the former GitHub repository is no longer used.

```sh
git clone ssh://git@git.cypherstack.com:222/slop9000/bloat.git bloat
cd bloat
flutter pub get --enforce-lockfile
bash tool/check.sh --headless
```

Install the [pinned toolchains](#toolchains-and-running) before running the checks.
The headless suite runs Dart/Flutter analysis and tests, Swift state tests, Rust
formatting/Clippy/tests, SDK regressions, vendor reconstruction and tool tests.
It compiles the AppKit host regression but skips its window-based runtime check.
Real homeserver, OS Keychain, notification, sleep/wake and foreground acceptance
remain explicit separate checks.

Track the root `pubspec.lock`, the Rust `Cargo.lock` files, `flake.lock`,
`dnix.lock`, and `tool/matrix-js/package-lock.json`. The Pub workspace owns one
root lockfile; package-local Pub locks are ignored. Build outputs, coverage,
widget-test failure images, `.dart_tool`, `.tools`, native `target` directories
and local session/environment files stay out of Git. Do not copy caches or
generated app bundles into the source tree for distribution.

Keep the vendored SDK sources and their `rust/patches` together. From the repo
root, `dart tool/sdk_patches.dart --offline` verifies all five crates against
locally cached, hash-pinned upstream archives plus their patches. Use the
[native build workflow](native-ffi.md#source-only-dnix) when changing native
inputs; a successful compile alone does not replace hash verification.

## Licensing

Bloat's own code uses MIT. Dependencies and copied assets retain their original
licenses; see [third-party notices](../THIRD_PARTY_NOTICES.txt). Keep the original
licenses and modification notices with vendored source.

**About Bloat → Licenses** displays Flutter/Dart notices together with the native
and asset notices bundled in `apps/bloat/assets/licenses/notices.json`.
The pane is available before signing in. Its **Save MPL source…** action exports
`mpl-sources.zip`, containing the exact covered sources, including our changes.
This provides source access offline without a public repository or a separate
whole-application source export. The source requirement applies to MPL-covered
components; see [MPL sections 3.1–3.3](https://www.mozilla.org/en-US/MPL/2.0/).

When changing dependencies, vendored source or asset attribution, update and
check the two bundled assets from the pinned sources:

```sh
dart tool/native_licenses.dart --generate
dart tool/native_licenses.dart
```

Review and commit the generated assets with the source change. The normal check
suite also detects stale licensing assets. The inventory and supplemental
provenance in `licenses/native` record where the notices came from; they are
maintainer reference material, not an additional app distribution workflow.
Native source changes still require the pinned rebuild and independent hash
verification described in [native-ffi.md](native-ffi.md#source-only-dnix).

Public source distribution retains these notices and original licenses. Binary
distribution includes the notices and covered-source ZIP as ordinary Flutter
assets. Preparing either does not change repository visibility or publish it.
The current native inventory covers Apple Silicon macOS; review dependency
coverage when adding another supported platform.

## Quit latency (2026-11-05)

Cmd+Q and application-menu Quit arm a **200 ms native process-exit deadline**
before requesting Flutter shutdown. Windows and Dock/application-switcher
presence are withdrawn immediately. `QuitCoordinator` attempts to save current
drafts and the available session, without waiting for pending sends or token
refresh. If Flutter approves sooner, the process exits immediately. Otherwise
an independent native dispatch queue ends the whole process at the deadline,
including when the main thread or a secure write is stalled. Repeated Quit
actions do not extend the deadline. No helper process is launched.

User quit may abandon unfinished local writes as well as sends and refreshes.
A save failure does not reopen the window or display a dialog during user quit.
An explicit reopen cancels the deadline and resumes the existing cancellation
or recovery path. Unknown/system termination retains checked saves and its
retry/keep-open/discard dialog.

If reopening races a committed quit, the previous session must finish closing
before another session is restored. Failed cleanup retains that owner and its
unfinished stages; Retry runs those stages again without repeating completed
teardown or disposing UI notifiers twice. A new user Quit during recovery still
receives the native deadline.

```sh
cd apps/bloat
flutter test test/fast_quit_test.dart test/shutdown_workspace_test.dart test/checked_shutdown_test.dart
cd ../..
dart tool/test_quit_deadline.dart
dart tool/test_quit_latency.dart
```

The deadline test uses the production native quit class in child AppKit
processes. It measures actual process exit for menu/key-equivalent actions,
stalled replies and blocked main-thread work, and covers repeated quit,
explicit reopen and checked system termination. It needs no windows, Matrix
server, Flutter engine or Keychain. Results are scheduler measurements; the
native deadline is 200 ms.
The [2026-11-05 validation record](benchmarks/bounded-user-quit-macos-arm64-20261105.json)
records all 17 native process cases, the Release SDK refresh/cold-restore cases,
and the full headless checks. Forced exits were observed at 204–208 ms; the
Release refresh cases exited in under 8 ms through both user routes.

The latency tool builds a disposable headless Release AppKit host, exercises both
menu paths while idle, immediately after typing, offline and with 200 existing
9 KB drafts, and verifies state with a new process after each initial quit.
It measures through process exit and requires every sample below 300 ms.
Credential exchange uses private pipes and a RAM-only fixture vault. It opens
no windows, does not send physical keyboard input and does not use OS Keychain.
It owns the desktop build lock and restores and audits the normal Release app
in `finally`; the release audit rejects the probe entrypoint. Results are in
`.tools/quit-latency/results.json`, with dated evidence in
[`fast-quit-macos-arm64-20261103.json`](benchmarks/fast-quit-macos-arm64-20261103.json).

OS-vault and visible packaged-app acceptance remain separate from the headless
probe. The 2026-11-03/04 timing records describe earlier policies that allowed
the hidden process to finish blocked writes; they do not validate the current
200 ms deadline. Run `flutter test test/quit_presentation_test.dart` in
`apps/bloat` for held writes, save failure/retry and reopening around native
commit. Notification delivery pauses without persisting a preference change
and resumes on cancelled quit.
`dart tool/test_quit_presentation.dart` now tests held writes and cold restore
through the checked system route; user deadlines are covered by
`test_quit_deadline.dart`.

Normal app quit now uses `ProcessExitBackend` to save the currently available
session without waiting for token refresh. Run `dart tool/test_quit_refresh.dart`
to hold a real SDK OAuth response and measure actual process exit for Cmd+Q and
menu Quit, then verify encrypted cold restore and automatic session recovery.
The fixture permits retrying the previous refresh token; a real provider can
invalidate it, in which case fresh sign-in is required at startup. Keychain
stores session tokens and local encryption keys, not a password. Manual sign-out
persists an intent before credential/network work; failed revocation retains
that intent and prevents automatic chat restoration. Evidence is recorded in
[`quit-no-refresh-macos-arm64-20261104.json`](benchmarks/quit-no-refresh-macos-arm64-20261104.json).

Cmd+Q and application-menu Quit also skip pending text, reply, edit, thread and
attachment sends. They freeze the current draft snapshot immediately, so a late
send acknowledgement cannot erase text during final saving. Attachment batches
stop starting further files. Work already committed to the SDK's durable queue
is retained for restart; unfinished intake and unstored attachment selections
may be lost. Preserved text is a draft, never an automatic resend. Required
local writes are attempted within the user-quit deadline. Manual sign-out still
records its intent before revocation, and an already-persisted intent prevents
automatic sign-in after restart. Termination without an explicit user-quit
action retains the conservative send drain.

Run `dart tool/test_quit_sends.dart` for Release Cmd+Q/menu process-exit timings
with gated send intake, encrypted draft recovery and real offline queued-message
delivery after restart. Its direct AppKit termination case verifies the
conservative fallback without performing OS logout or shutdown. Run
`flutter test test/quit_pending_send_test.dart test/media_test.dart` in
`apps/bloat` for late acknowledgements, cancelled quit, side-pane sends and
attachment batches. Evidence is recorded in
[`quit-no-send-macos-arm64-20261104.json`](benchmarks/quit-no-send-macos-arm64-20261104.json).

Run `dart tool/test_quit_account.dart` to verify both quit routes after real SDK
logout or shutdown completes but before the UI detaches its controller. This
uses disposable loopback accounts and a RAM vault, and restores and audits the
normal Release app. Run `flutter test test/lifecycle_races_test.dart` in
`apps/bloat` for login/restore completion during quit, cancellation and disposal.

The unused background-helper experiment and its dedicated tests were removed.
The application uses the single-process quit path above. The loopback OAuth
issuer in `tool/lib/quit_auth_fixture.dart` remains part of the refresh test.
Once Flutter approves termination, AppKit exits the process directly. This
prevents Flutter's termination observer from destroying the Dart VM while
unfinished native work can still post replies. Checked saves and cancelled-quit
handling run before this step; sends and refresh remain outside the exit wait.

## Dart-only tooling migration (2026-11-03)

All maintained project tooling uses Dart. Do not execute Python, bootstrap a
Python environment, or use the retired Synapse virtual environments. Invoke
tool entrypoints directly as `dart tool/<name>.dart`; `dart run` can bootstrap
native assets before a tool gets control. Shell wrappers dispatch to the Dart
entrypoints. The application, SDK ABI, native source inputs and native hash lock
are unchanged by this tooling migration.

The primary disposable homeserver is source-built Rust **Tuwunel 1.9.4**.
`setup_tuwunel.dart` resolves its source through the pinned Nix input, checks
`sha256-TuX1JOCTOaynGho9lGpBKjuoJQXT69kp25FM99rDGcg=`, and compiles the source's
locked Cargo graph with Rust 1.99.1. Its private build receipt records source,
compiler, features, Cargo lock and binary digest. It does not fetch a prebuilt
homeserver or change Bloat's native-library lock. The fixture owns a private
Unix socket and a loopback Dart gateway; readiness is tied to that owned server,
not any service that happens to answer a versions request on the public port.

Federation uses a separate verified fixture build, prepared with
`dart tool/setup_tuwunel.dart --federation`. The small
[`tuwunel-fixture-ca.patch`](../tool/patches/tuwunel-fixture-ca.patch) adds a private
test CA to the homeserver's outbound TLS verifier on macOS. It requires a
loopback server identity, a native TLS listener and an explicit peer host allowlist;
certificate validation stays enabled. Setup checks the patch SHA-256 and records
it with the upstream source and binary hashes. This modifies only the disposable
homeserver build and does not change OS trust or Bloat's native library.

```sh
flutter pub get
dart tool/setup_tuwunel.dart
bash tool/check_tools.sh
dart tool/test_desktop_acceptance.dart
dart tool/test_fixture_credentials.dart
dart tool/test_matrix_fixture.dart
bash tool/test_matrix.sh
```

The first checks are headless tooling regressions. The Matrix suite starts
disposable accounts and SDK processes; desktop, notification, browser and
physical sleep tools remain separate explicit acceptance actions. A code port,
analyzer result or mocked/headless pass does not certify those OS interactions.
Fresh headless migration results are recorded in
[`dart-tooling-migration-macos-arm64-20261103.json`](benchmarks/dart-tooling-migration-macos-arm64-20261103.json).
Dated pass counts and benchmark JSON below retain their original evidence and server/tool versions.
Current Dart command names do not retroactively change that historical scope.

Auth fixtures now use Tuwunel's issuer with a real Keycloak or MAS upstream.
`test_delegated_auth.dart` selects MAS for its HTTP/HTTPS groups;
`test_browser_auth.dart` selects Keycloak explicitly. There is no environment
switch that silently changes the issuer or selects the retired topology.
The direct MAS/Synapse topology and its Python setup are retired. Keycloak's
archive remains hash-checked; MAS/PostgreSQL tools come from the existing pinned
Nix input. Do not read the older provider-validation paragraphs as results for
this replacement topology until the new runs are recorded.

Fixture credentials stay in private stdin or one-use FIFOs, never arguments,
logs or a plaintext fallback. Writers retry without expiring during long builds
and explicit cleanup cancels them under backpressure. Reidentified lifecycle
and replacement apps pass their actual bundle identity to the FIFO helper.
That addresses the source routing mismatch; consumption by the sandboxed GUI
fixtures still requires its own authorized runtime check.

## Sidebar regression and limited-sync checks (2026-10-31)

Glass buttons now retain pointer modality across a menu/modal focus round trip.
Shared keyboard/pointer observers track the most recent input without consuming
it or retaining widget instances. Keyboard navigation restores focus decoration;
mouse dismissal stays neutral even after typing in a dialog. Both observers are
removed with the last button. All four styles have failing-before/passing-after
regressions for both modal paths. Bloat also tests native menu selection and
dismissal.

The conversation-list resize handle previously had zero height because its row
center-aligned an empty child. It now overlays the full-height seam with a six
pixel transparent hit area; the panes meet without a painted gutter. Pointer
tests drag the top, middle and bottom, enforce 220–380 pixel limits, and recreate
the workspace from its saved width. Header geometry/material tests cover all
five palettes at narrow and wide sizes. The username and inspector dividers
remain intact. Validation: 252 app tests, 77 Glass tests, clean Flutter analysis,
22 Rust tests (two intentionally ignored), formatting and Clippy.

The seam hit area accepts mouse/touch/stylus resize drags and passes native
trackpad pans through to the underlying scrollable. A regression reproduces a
two-finger horizontal pan incorrectly widening the list from 280 to 380 points;
it now preserves width and verifies vertical scrolling under the handle. No
wheel scaling or second scroll animation is added.

`tool/test_limited_sync_history.dart` requests a genuine three-event server sync
limit through the fault proxy and records server-declared limited batches. The
strict live audit now requires each expected event ID exactly once and its
correct decrypted body in the already open live timeline after SDK backfill.
Cache search and opening fresh contexts are additional checks, not substitutes.
This stronger requirement reproduced the earlier intermittent media/history
failure: cache memory, persisted history and a separately maintained raw SDK
subscriber agreed while the old SDK UI timeline omitted decrypted messages.

Three private SDK fixes address the reproduced timeline inconsistencies:

- Retain cache write locks through publication so concurrent writers and new
  subscribers observe the same event ordering.
- Initialize a live timeline with the snapshot paired with its subscription.
  An intervening sync previously appeared in a second snapshot and then again
  in queued updates, duplicating event metadata and visible rows.
- Clear hidden remote metadata along with visible remote rows while retaining
  queued local echoes. A hidden reaction previously shifted subsequent Set
  updates onto stale metadata.

Controlled regressions fail before each fix and pass afterward. The SDK cache
suite has 91 passing tests and the SDK UI suite 361. Flutter analysis and root
Rust Clippy pass. Three independent source compilations match the pinned native
hash. Twenty fresh-store strict history runs pass, followed by a two-hour
headless campaign: 96 runs across history, media, process recovery, concurrent
threads, Dendrite and network conditions. Growing foreground UI validation is
recorded separately; the first long run stopped near 55 minutes and is retained
as a failed attempt. A fresh 1,800-message fixture reproduces the media harness's
16-page scan ceiling immediately. Its bounded scan now covers 100 real SDK pages
and records constant failure codes, current phase and maximum page depth. The
deeper-history full hour passes; it does not weaken image decoding or disposal checks.
Original source provenance, licenses and exact changes are documented in
`packages/bloat_matrix/rust/vendor/{matrix-sdk,matrix-sdk-ui}/BLOAT-PATCH.md`.
The test workspace is separate so upstream test dependencies do not expand
Bloat's runtime graph. The manual ABI remains 12.

The user has deferred further physical sleep/visible lock-screen tests. These
remain unverified rather than blocking the history, soak or private packaging
work. Native notifications use UNUserNotificationCenter and application/window
focus uses AppKit notifications. No simulated event is presented as a physical
sleep or visible locked-alert pass.

The growing-data preflight also reproduced an app-layer cancellation stall.
NativeBackend wrapped the live cached-search stream in `async*`/`await for`.
Cancelling while it awaited the next result did not release the source until a
new event arrived. A real window stalled until a synthetic fixture send woke it.
The adapter now uses a lazy mapping/error-transform stream that forwards pause
and cancellation, while preserving typed errors and original stacks. The idle
cancellation regression fails on the old wrapper and passes after the change.
No SDK/ABI change is required for this fix.

The completed growing release UI pass lasts 3,607 seconds: 450 cycles, 1,800
incoming texts, 90 thread replies, 450 exact search selections and 29 encrypted
queue recoveries. There are zero framework/async errors and zero focus losses.
All 453 preview-disposal checks pass through media page 29. Observed
decrypted-model-to-frame p99 is 21 ms; that excludes the deliberately obscured
search arrivals, which have separate return-to-live timing. One build and two
raster timings exceed 16.7 ms among 113,581 frames. RSS starts near 225 MiB,
ends near 250 MiB and peaks near 264 MiB as history grows; this is not a claim
that the heap is leak-free.

One earlier UI attempt stopped with a generic StateError during search after
49 selections. Its original cause remains undetermined. The 602-second
diagnostic and full hour do not reproduce it. The failed attempt is retained;
fixed failure codes, exposure booleans and stage preservation now distinguish
fixture control failures from read-state assertions. Do not relabel the earlier
attempt as a pass or claim that its cause has been identified.

## Extended local alpha checks

`tool/repeat_strict_history.dart --iterations 20 --report <private-report>` repeats
the reproduced mixed encrypted media/reconnect failure on fresh stores, alternating
ordinary sync with a real three-event sync limit. `tool/run_reliability_campaign.dart
--seconds 7200 --output <private-directory>` cycles strict history, mixed media,
process recovery, concurrent threads, historical media and Dendrite. It stops on
failure, keeps bounded private logs and atomic checkpoints, and retries a failed
case when resumed. Actual test time, failures and native locks are recorded;
pauses and builds outside the test subprocesses are not counted as soak time.
Use the direct Dart tooling entrypoints, with the full Xcode developer path.
The November 1 campaign completed 7,223 seconds of test execution with all 96
runs passing. See the [private alpha record](benchmarks/private-alpha-hardening-macos-arm64-20261101.json)
for exact counts, native identity and foreground results.

`BLOAT_RETENTION_GROWING=1 BLOAT_RETENTION_MEDIA=1
BLOAT_RETENTION_BUILD_MODE=release BLOAT_RETENTION_SECONDS=3600` enables the growing
account workload in `tool/profile_matrix_retention.dart`. It runs the real Bloat UI
with WidgetsFlutterBinding, SDK-backed messages, searches, thread arrivals,
periodic network outages and exactly-once queued encrypted-file audits. Per-stage
observed latency (listeners attached before the peer request), actual viewport exposure, read-marker safety, image disposal,
RSS/CPU windows and frame budgets are reported. Failed correctness, focus or
frame-budget gates fail the driver. Keep heavy builds and headless campaigns out
of a measured foreground performance pass.

`tool/test_alpha_replacement.dart` prepares a scoped Keychain account, encrypted
workspace and offline SDK text/file queue in the real release app. It SIGKILLs
only that owned process, replaces the complete signed app slot and exercises
normal saved-session startup. It checks the device, draft, layout, read progress,
queued file bytes and duplicate-free delivery, then deletes fixture credentials.
This uses identical signed app bytes; it does not certify migration across
different SDK/database schema versions. Workspace format 1–4 compatibility is
covered separately by app tests.

For a real version transition, use `dart tool/test_alpha_replacement.dart
--previous-source <isolated-prior-checkout>`. The tool builds that checkout
through its own pinned native hook and hash lock, prepares the old store,
then replaces the whole bundle with the current build. It requires different
compiled application hashes and records both native locks. This checks the
specific old/new store transition, not every historical SDK database schema.
Changed ad-hoc signatures can require macOS Keychain approval during replacement.
Run this acceptance on an interactive desktop and enter any required password
only in the native OS dialog for the disposable fixture. It does not establish
unattended upgrade behavior for a distribution signing identity.

`dart tool/test_macos_quit.dart` runs brief visible macOS acceptance with a
dedicated application identity and Keychain namespace. It exercises real Cmd+Q
input, the native Quit menu, Dock reopening after window close, and reopening
while an admitted secure write is held. Cold launches check encrypted drafts,
account/device identity and interrupted manual sign-out. A gated key-archive
write verifies that restart cleanup preserves the local store key before
deleting the active credential. The tool unregisters its fixture and restores
normal builds; the normal bundle audit rejects its fixture marker.

`dart tool/package_alpha.dart` builds the normal `lib/main.dart` release entry
point through the mandatory source/hash hook, verifies code signatures, app
identity, ABI, locked native section identity (instructions, constants, initial
data and zero-fill declarations) and absence of fixture entry points, and places the reviewed local
app at `.tools/alpha/current/Bloat.app`. A complete previous slot and manifest
remain at `.tools/alpha/previous`; interrupted promotion can be recovered by the
next packaging run. It refuses to replace a running alpha or unrecognized slot.
It leaves account data and Keychain namespaces alone. The local archive is
`.tools/alpha/Bloat-macos-arm64.zip` with a SHA-256 receipt; no upload, GitHub action,
notarization or automatic update is performed. Development signatures may need
normal macOS Keychain approval after a binary changes. The completed results are
in the [November 1 private alpha record](benchmarks/private-alpha-hardening-macos-arm64-20261101.json).
The audit compares native instructions, constants, initial data and zero-fill
declarations with the source artifact whose full hash matches `dnix.lock`, while
allowing framework install-name/signature changes. Six regressions cover this
parser. A layout-preserving constant edit in a re-signed real framework is also
rejected; normal Debug, Profile and Release bundles pass.

The supported macOS launcher (`bash tool/run.sh -d macos`), engine tests,
profilers and alpha packaging share `.tools/matrix-desktop.lock`. Packaging holds
it through the validated copy and archive; the launcher holds it through build,
finalization, audit and the Flutter run session. A competing operation fails
before changing the shared outputs. The launcher rejects `-d all` and ambiguous
macOS prefixes; select `-d macos` for the verified application. Bare
`flutter build`/`flutter run` commands do not participate in this lock and must
not run concurrently with packaging or verified launches. Alpha audits reject
the current standalone development and integration-test entrypoint markers,
including startup, idle and scale probes.

## Workspace layout

The application identity is `dev.slopbot.bloat`, with authentication callback
`dev.slopbot.bloat:/auth/callback`, Keychain namespace `bloat`, and workspace
encryption domain `bloat.workspace.v1`. The local development homeserver uses
`bloat.dev`.

Pub workspaces provide one dependency resolution and root lockfile. The Flutter
app is in `apps/bloat`; `packages/bloat_matrix` owns its Dart API, Matrix Rust
SDK crate, manual FFI implementation and native asset build hook. App-specific
Keychain policy, workspace encryption, Matrix notification/read policy and widgets stay in the app. Shared OS mechanics live in the private `packages/desktop_services` plugin.
The package has no Flutter UI dependency and can also run in a Dart CLI.

Use `bash tool/run.sh -d macos` from the repository root. Direct Flutter commands
that target the app run from `apps/bloat`; their Xcode post-action status is
advisory. The supported launcher and alpha packager verify the completed artifact
explicitly. `bash tool/check.sh` runs local static,
unit and Rust checks. Use `bash tool/check.sh --headless` when no desktop
interaction is permitted: the native state gates still run and the AppKit host
regression compiles, but its window-based runtime check is explicitly skipped.
`bash tool/check_tools.sh` runs the Dart tooling and bundle-parser unit tests
without a GUI. The tests can also be invoked directly with
`dart tool/test_desktop_acceptance.dart` and the other listed test entrypoints;
no Python runtime or PyYAML installation is used.
Real-server scripts still run from the repository root.
See [native builds and ABI](native-ffi.md) and
[transport benchmarks](transport-benchmarks.md). Neither package nor benchmark
is published.

The user has approved adopting `packages/glass` in Bloat. The app uses Glass
buttons, switches and dialogs. Navigation uses a flat sidebar material; a
compact toolbar and composer reserve Glass for controls. Timeline rows remain on a solid background without per-row filters.
The root uses CupertinoApp, Cupertino editing/selection, native popovers,
Glass controls and Cupertino icons. Bloat and Glass do not import material.dart.
Forms retain validation, IME handling and native scroll input. The five palettes and Reduce Transparency/Motion preferences are
available from the sidebar's Appearance control and persist with each account's
encrypted workspace. System Increase Contrast and disabled animations are also
honored. The Glass package has no Matrix/app-policy dependency; its independent
showcase still builds as `Glass.app`. See its [guide](../packages/glass/README.md).

## Native macOS layout

The October 31 UI pass uses edge-to-edge structural planes, a compact 44-point
conversation toolbar, roughly 33-point room rows, system typography and small
Cupertino symbols. It removes repeated rounded cards, boxed room icons and the
permanent composer instruction footer. Toolbar height and rows still grow for
larger accessibility text. Native titlebar traffic lights remain AppKit-owned;
window appearance/background follows the chosen app palette.

The design follows Apple's guidance on [macOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos),
[materials](https://developer.apple.com/design/human-interface-guidelines/materials),
[sidebars](https://developer.apple.com/design/human-interface-guidelines/sidebars)
and [toolbars](https://developer.apple.com/design/human-interface-guidelines/toolbars):
keep the hierarchy clear, keep text-heavy chat content stable and concentrate
glass in controls and navigation. The existing IRC columns and native scrolling
remain intact. Tooltip text, fill and border use the same palette roles so
Light, Dark, One Dark Vivid, Green and Orange remain consistent on hover.
One Dark Vivid uses dusky charcoal/slate with blue and violet; Green uses pure
`#00FF00` on black; Orange uses `#FF6600` and `#4C4C4C` chrome on black.
Green and Orange have opaque materials, independent of the saved Reduce
Transparency preference. Black chat backgrounds sit beside lighter muted-green
or charcoal panels; headers and input borders retain visible boundaries.
One Dark Vivid similarly separates its charcoal canvas from slate chrome.
Legacy workspace palette names migrate automatically:
`matrix` → `oneDarkVivid`, `hacker` → `green`, `ember` → `orange`.

`lib/dev/ui_preview.dart` is an opt-in, account-free visual fixture.
`tool/capture_bloat_ui.dart` captures actual native windows for all five palettes;
outputs remain local under `apps/bloat/build/previews/native-*.png`. Its helper
uses only the process it started and does not capture unrelated windows.

## Cached search and account maintenance

Use the conversation's Search control or Cmd/Ctrl F for cached-message search.
The initial scope is the current room, with an All rooms option. Coverage and
limits are shown explicitly; unloaded history and messages without keys cannot
be searched. Results open the original event using SDK event context. Queries
and results are ephemeral; the encrypted SDK event cache is the only search
source. Edits and redactions refresh an open query.

Account settings contains Storage and Devices. Storage reports SDK media-store
size and can remove downloaded media after confirmation, preserving encryption
keys, message history, encrypted drafts and queued uploads. The remaining size
can include database metadata and protected pending files. Devices identifies
the current session, shows SDK trust and allows confirmed removal of other
sessions. Password UIA is supported when the server offers it; other required
authentication methods need the server's account-management interface.

The wire contracts and maintenance limits are described in
[native builds and ABI](native-ffi.md#abi-v7-cached-search-media-storage-and-other-devices).
`tool/test_matrix_maintenance.dart` exercises these APIs through the real Dart
transport and disposable local accounts. `MaintenanceTests` in the process
suite checks offline cache search, edits/redactions, cleanup with queued media
and authenticated removal of another device.

## Toolchains and running

Use Flutter 3.47.2 / Dart 3.13.2 and Rust 1.99.1. The Flutter version is recorded
in `.fvmrc`; Rust is pinned at the repository root and in the native crate for
the source builder. Matrix SDK crates are pinned to 0.19.1. The package's dnix
flake and transitive Nix inputs are locked; Xcode is pinned to 27.0 / 27A266a.
Keep Pub, Cargo, flake and native hash lockfiles with the source.

```sh
flutter pub get
bash tool/run.sh -d macos
```

The run helper selects the installed Xcode for the current process on macOS. It
does not change `xcode-select` or the machine's default Rust toolchain. Flutter
build hooks compile, hash-check and bundle the Rust library. Nix is required.
Only macOS ARM64 has a verified native hash. Linux, Intel macOS and Windows
runners are scaffolded; they need native hash generation and platform testing.
See [source-only build instructions](native-ffi.md) before changing Rust or its
toolchain; missing hashes and mismatches fail the build.
For profile/release macOS commands, set `FLUTTER_MACOS_ARM64_ONLY=true` in the
command's environment while ARM64 is the sole verified target. Flutter otherwise
requests a universal binary and the Intel native hash check correctly fails.
Linux also needs GTK and libsecret development packages; Windows needs the
Visual Studio desktop C++ toolchain and ATL for secure storage.

The shared macOS Runner scheme runs `tool/finalize_macos_app.sh` after a build.
An incremental Flutter target change can otherwise leave the outer app seal
referencing an older embedded framework signature. The helper verifies every
nested framework before refreshing a stale outer seal, preserves entitlements
and signing metadata, and verifies the complete bundle strictly. Ad-hoc builds
omit a timestamp; configured signing identities request one. This does not
replace source/hash verification of the Matrix native asset or establish a
signed/notarized distribution build.

For fixture conversations without an account or any network access:

```sh
bash tool/run.sh -d macos --dart-define=BLOAT_PREVIEW=true
```

The fixture backend also accepts 1,000 rooms and 100,000 historical messages for
development tests. It generates only the current history page. Preview messages
and drafts exist only in memory.

## Current implementation

- A desktop interface with light/dark themes, a resizable room list, room-name
  filtering, Cmd/Ctrl K room switching, room details, and selectable messages.
- A compact IRC timeline with timestamps and right-aligned names beside message
  bodies. Drag the full-height divider to resize the name column; double-click
  or focus it and press Home to reset. Left/right arrow keys resize a focused
  divider. Width is retained across room switches and clamped in narrow windows.
- Message anchors hold the reader's position through pagination, new messages,
  edits, late decryption, redaction, column/window reflow, and room switching.
  Corrections run during viewport layout; macOS gesture and ballistic physics
  remain in control of input. A removed row can fall back to a visible neighbour.
  Only a reader already at the live end follows arrivals automatically.
- The timeline lays out a window around the viewport and represents skipped
  history with bounded height metadata. Mounted rows retain their natural
  height; estimates apply only offscreen. Restoring an already-loaded anchor
  starts near that event instead of constructing all intervening messages.
  Column/text-scale/content changes invalidate measurements, and rendered
  coverage still governs reads. See the [stall investigation](performance-stalls-2026-10-29.md).
- Up to 100 room positions are retained in the encrypted workspace using event
  IDs and viewport offsets. Restoration loads earlier pages when needed and
  resolves new SDK row IDs from stable event IDs. It stops at the current
  500-message display boundary and explains when a previous position is outside
  available history. "Go to latest messages" cancels restoration. Content is
  excluded from read tracking until the position has settled.
- macOS uses Cupertino overlay scrollbars and fast-decay bouncing physics,
  retaining Flutter's macOS velocity tracking and direct input deltas. Short
  lists can rubber-band. Two-finger panning scrolls through the divider; resizing
  requires a pointer drag, so horizontal trackpad gestures cannot resize it.
- Enter sends; Shift+Enter inserts a newline. Input-method composition is left
  to the text field. Real-account drafts, selected rooms, and sidebar/username
  widths survive restart. Preview state remains in memory.
- Workspace snapshots use AES-256-GCM with a separate HKDF-derived key from the
  account's Keychain-held store secret, and account-bound authentication data.
  Encryption runs off the UI isolate. Writes are serialized, debounced by 200 ms,
  flushed before normal exit, and atomically replace the previous snapshot.
  Failed writes stay visible and retry; invalid/corrupt files are preserved.
  Abrupt termination can lose typing that has not reached a committed snapshot.
  Draft limits are 32 KB each, 100 rooms, and 512 KiB total. Read metadata is
  capped at 2 MiB and scroll anchors at 128 KiB. Payload versions 1 and 2 migrate
  without changing the encrypted envelope or account key. Appearance preferences
  are an additive field in version 3; older payloads default to Dark and the
  existing encrypted envelope is unchanged.
- Password login with homeserver discovery; HTTPS is required except for a
  loopback test server. The resolved homeserver is retained for restoration.
- macOS browser login via `ASWebAuthenticationSession`, using SDK OAuth discovery,
  PKCE/state validation, or legacy SSO when offered. The callback is restricted to
  `dev.slopbot.bloat:/auth/callback`. No browser tokens are logged. OAuth client
  registration metadata has no invented public homepage; servers requiring a
  registered client ID can use the advanced login field. Historical
  Keycloak/Synapse checks covered login, cancellation, rotation and expired-token
  restore; delegated MAS and native-host results are also historical. The
  Dart/Tuwunel replacements need separate validation, including Bloat's login UI.
- Account settings includes self-device SAS verification with explicit emoji or
  number comparison, cancellation/mismatch, existing secret-storage key/passphrase
  recovery, and guarded recovery setup on a verified device. There is no automatic
  identity reset. New recovery keys require a saved-key acknowledgement.
- Tokens, device identity, and a random local store secret are saved in OS
  credential storage. The password is not saved. A storage check runs before
  login, and failures never fall back to plaintext.
- Refreshed Matrix/OAuth tokens are serialized into Keychain writes. A failed write
  retains the newest session in memory, displays a warning, and retries while the
  app stays open. Password sessions from the first prototype remain readable.
- An SDK-managed SQLite store and SDK crypto. Restoration reuses the saved
  device and store rather than creating a new device on each launch.
- Classic Matrix sync with cached room summaries, retry backoff, and visible
  connection/expired-session states. Reconnection re-enables recoverable queues.
- An invitation inbox shows the full inviter ID before acceptance, with
  accept/decline actions. The + menu and Cmd/Ctrl N start encrypted DMs, reusing
  a joined encrypted two-person DM when available. Plaintext DMs are not reused.
  Joining accepts room aliases/IDs and Matrix permalinks, preserving routing
  hints and the room's existing encryption setting. Room details offers confirmed
  leave; pending sends block leaving, and drafts clear only after success.
  Per-room locks protect sends from concurrent leave/decline actions, and revisioned
  snapshots prevent old updates from reversing completed membership changes.
- HTTP retry budgets return persistent errors to the sync owner/send queue;
  unlimited SDK HTTP retries no longer hide the offline state indefinitely.
- Opaque SDK resources defer final cleanup to the Rust runtime when Dart
  releases them from a foreign thread, including session, browser, and
  verification handles. This prevents SQLite pool cleanup from aborting the app.
- The SDK timeline and durable send queue provide local echoes, encryption,
  decryption, stable row identity, and queued-message retry with the same
  transaction ID. A failed enqueue retains the draft.
- Right-click and keyboard-focusable message actions provide replies, editing
  own text, reactions, copying, queued-send retry/cancel and confirmed removal
  of own sent messages. Reply quotes follow edits/removals of loaded targets;
  unavailable targets can be fetched explicitly. Reactions expose selected and
  pending/failed state. Failed hidden edits/reactions/removals retain cancellation
  controls rather than leaving the room queue blocked. Removal handles support
  cancellation, so the UI offers cancel then remove again rather than a retry
  operation the SDK does not provide.
  Action controls expose their semantics before pointer hover and support
  Enter/Space and context-menu shortcuts. Their quiet state avoids constructing
  a hidden animated Material button in every row.
- Reply/edit composition is scoped per room. Editing preserves the ordinary
  draft, Escape restores it, and enqueue completion cannot clear newer typing or
  a newer target. SDK edits retain reply relations and local-echo identity. Queued
  operations are durable; unsent edit buffers and reply/edit mode are currently
  memory-only and do not restore after quitting. Ordinary drafts still persist.
  Opening message menus/dialogs obscures the read tracker until they close.
- Timeline subscriptions have generation IDs and sequences. Dart discards stale
  room updates; Rust cancels the previous timeline and rejects late opens from
  older generations.
- The bridge sends complete snapshots of at most 500 visible messages. Flutter
  builds only visible rows, and the decoded-image cache is capped at 64 MiB.
- Native macOS Notification Center integration: explicit opt-in, OS permission
  status/settings, private previews by default, optional sounds, highlights-only
  alerts, and Dock unread counts. The SDK supplies push-rule-filtered events;
  Bloat suppresses own messages, first-sync history, old reconnect events, and
  the focused conversation at its visible live end. Events are deduplicated and
  bursts coalesce to the latest notification per conversation. Thread replies
  retain separate alerts from the main room. A displayed thread at its live end
  suppresses its own alerts immediately while focused, independently of the
  main pane and the read dwell. Hidden, historical or scrolled-away threads
  remain eligible. Suppression does not mark messages read; only rendered
  coverage advances reads. Pending alerts suppressed by a focused view are
  discarded rather than replayed when the view closes, including during native
  delivery callbacks. Matrix's cleartext relationship metadata identifies a
  thread even while its message body remains encrypted. As in the SDK timeline,
  events without a valid thread relationship belong to the main conversation;
  missing preview text does not create a separate notification target.
  Replacement identifiers hash the account and conversation, so added
  thread context remains in memory rather than OS routing metadata. Native code
  receives both visible conversation targets and checks focus
  and authorization again before delivery, uses ordinary interruption priority,
  and leaves Focus/alert style to macOS. See the
  [visible-thread notification validation](benchmarks/visible-thread-notifications-macos-arm64-20261106.json)
  for rendered-pane regressions and native delivery checks.
- Notification clicks bring the window forward and select the correct account's
  room, including clicks received before session restoration completes. Routing
  payloads contain account/room/event IDs, never tokens or message content.
  Private read receipts and fully-read markers follow actual rendered coverage
  in a focused, unobscured conversation, including reading above the live end.
  Read messages clear only their matching notifications, preserving unseen alerts.
  Leaving also clears coalesced/delivered message alerts for that room.
  Invitations currently appear in the app; native invitation alerts are pending.
- Read-state updates clear local indicators immediately after a 250 ms viewing
  dwell. Tall messages require contiguous rendered coverage; missing-key
  placeholders do not count. Sparse gaps and pending positions survive restart
  in the encrypted workspace and retry independently of notification permission.
  SDK timeline order governs reconciliation; no timestamps or lexical event-ID
  comparisons establish progress. Unread message, notification, and mention
  counts are separate from the explicit "Mark unread for later" reminder.
- Other users' public receipts update beside the corresponding message. Account
  settings can enable public sharing (off by default). Another device's private
  progress is honored without relaying it publicly. New-room and hidden-state
  read markers retain a real SDK boundary so reading the tail cannot erase gaps.
  The first-unread divider requires a real event ID; pending own messages cannot
  become its target merely because both IDs are absent.
- Closing the macOS window keeps the engine and sync alive. Dock reopen and
  notification clicks restore the window. Quit stops sync; no push gateway or
  background service delivers notifications after the process exits.

On sign-out, the prototype revokes the remote session and removes active login
credentials. It retains the local crypto database and archives its store secret
in OS credential storage, without an access token, for future export/recovery
tools. Downloaded-media controls are available in Storage; a separate interface for removing archived account/crypto data is still required. An error restoring an account
preserves local data and offers retry instead of silently creating a new device.

## Local checks

The current aggregate entrypoint is `bash tool/check.sh --headless`, described
in [Repository workflow](#repository-workflow). The counts in the following
paragraphs are historical checkpoints, not the size of the current suite.

The read-state and message-anchor pass completed 80 Flutter tests, nine package
tests, ten Rust unit tests, the encrypted SDK/recovery/SAS probe, six process and
room-workflow tests, the macOS encrypted-chat test and five native smoke tests.
A second source compilation matched the locked native SHA-256. The AOT ABI
fixture and cancellation check passes with wire schema v2. The normal macOS
app is rebuilt after the desktop harness.

Storage tests cover restoring a saved Keychain session and decrypting a fixed
workspace ciphertext produced independently with Swift CryptoKit. The native
lock records `libbloat_core.dylib` and requires an independent source build.

```sh
flutter analyze
(cd apps/bloat && flutter test)
(cd packages/bloat_matrix && dart test)
cargo fmt --manifest-path packages/bloat_matrix/rust/Cargo.toml --check
cargo clippy --manifest-path packages/bloat_matrix/rust/Cargo.toml --locked --all-targets -- -D warnings
cargo test --manifest-path packages/bloat_matrix/rust/Cargo.toml --locked
```

On this Mac, prefix Flutter native build/integration commands with:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
(cd apps/bloat && flutter test integration_test/bridge_smoke_test.dart -d macos)
(cd apps/bloat && flutter build macos --debug)
```

The integration smoke test loads the library bundled inside the macOS app and
calls the asynchronous Rust API, checks typed native errors, and performs a
reversible OS credential-storage probe. Controller/widget tests cover stale room
selection, stale sequence rejection, failed-send draft preservation, typing
during an enqueue, keyboard sending, draft switching, and viewport-limited
widget construction with the large fixture.
The IRC timeline tests also cover column alignment, resizing and reset, long
names, narrow windows, fractional wheel input over the divider, trackpad
momentum, elastic edges, and keeping the reader away from the live end when a
message arrives. Anchor tests assert the same message's screen position after
pagination, tall arrivals/edits, decryption, redaction, resizing, removed rows,
room switches, and restart with changed row IDs and new arrivals. Missing
historical anchors stop at the bounded window rather than paginating forever.
Notification tests cover focus/live-end suppression, coalescing/deduplication,
own/stale events, permissions/highlights, encrypted fallbacks, event-specific
cleanup, and account-safe cold-start click routing. Read-state tests cover
partial/tall messages, reflow, decryption, overlays, stale generations, offline
storage/retries, ongoing arrivals, unread gaps and other-device privacy.
Session persistence tests
cover out-of-order writes and retry after a locked Keychain. Verification widget
tests require explicit matching and wait for the other device's confirmation.
The native smoke test reads notification settings without asking for permission
or posting alerts. The separate, opt-in `bash tool/test_notifications.sh` fixture
uses disposable encrypted accounts and another real application for focus. It
posts real OS alerts, temporarily changes Do Not Disturb with restoration, and
presses actual system notification cards through Accessibility. See the
[acceptance record](macos-notification-acceptance.md) for measured results,
automation permissions and remaining cold-launch/lock-screen/sound cases.

Encrypted images/files use the SDK durable attachment queue, encrypted media
cache, bounded downloads and explicit previews. Native macOS pick/paste/drop/save
operations and actual upload progress are covered alongside process kill,
retry/cancel and corrupt/oversized download tests. See
[attachment behavior and validation](encrypted-attachments.md).

An optional local screenshot can be generated with:

```sh
(cd apps/bloat && flutter test test/desktop_shell_test.dart --dart-define=BLOAT_CAPTURE_PREVIEW=true)
```

It writes `apps/bloat/build/previews/bloat-*.png`, excluded from Git, including
the palette and room-details dialog previews. The capture loads local system
and Flutter fonts to avoid the test framework's block-shaped test font.

## Real encrypted Matrix probe

```sh
bash tool/test_matrix.sh
bash tool/test_matrix.sh desktop
bash tool/test_matrix.sh all
```

The helper prepares source-built Tuwunel 1.9.4 through
`dart tool/setup_tuwunel.dart`, with verified source and a locked Cargo build.
It starts only disposable loopback fixtures; it is not a server deployment
recommendation. Historical Synapse-based measurements below retain their
original scope and do not validate this replacement server automatically.

The default suite runs the encrypted-crypto/action probe and eight separate-process
failure/room tests. The `desktop` suite provisions its own server/trusted clients,
drives the real macOS application against them, runs native bridge probes, and
rebuilds the normal application after the test harness, including test failures. The `all` suite also
runs Flutter analysis/unit tests and ordinary Rust tests. Do not run native
Flutter builds concurrently in the same checkout; the desktop runner takes a
local lock and selects Xcode for all its Flutter commands. Swift Package Manager
is enabled in the project manifest, without changing machine-wide Flutter settings.

The runner starts a new homeserver bound to an ephemeral loopback port with
federation disabled, creates two disposable accounts, runs the ignored Rust
integration test, and terminates the server in cleanup. Server data goes into a
temporary directory; logs stay under ignored `.tools`. Test credentials are
passed to the test process without being printed or committed.

The probe verifies that a recipient decrypts a sent message while the server
stores ciphertext, local-echo identity survives acknowledgement, the device ID
survives session restoration, a persisted queue resumes before reopening its
room, and stored keys decrypt historical messages. It creates cross-signing
identities only for its fresh disposable accounts. Production login does not
bootstrap or reset an existing user's identity automatically.
It also completes SAS against a disposable trusted client, enables recovery,
refuses repeated recovery setup, restores keys to a fresh device, decrypts
backed-up history, exercises notification events/read receipts, and checks that
muted encrypted messages produce no notification event. Read-state probes check
private/public receipt propagation, live public readers, fully-read gaps,
another device's positions, hidden markers, stale retries, fresh-room baselines,
and rapid reminder toggles before the sync echo.
The encrypted action checks cover reply relations, editing sent and queued text,
live quote updates after editing/removal, reactions, own-message permissions,
stale targets, cancellation, and rollback of an unsent removal.

`dart run tool/test_notification_relations.dart` exercises notification routing
before decryption through the hash-verified public Dart ABI. A fresh unsigned
receiver watches real SDK-encrypted main-room and thread messages while the
sender's identity-based policy withholds its room keys. The fixture checks the
server's ciphertext and outer relation, then verifies null notification previews,
the exact thread root (or main-room target), and missing-key timeline rows for
those same event IDs. It uses disposable loopback accounts and private pipes;
the run is headless and does not access Keychain or display OS notifications.
The [2026-11-06 validation record](benchmarks/encrypted-notification-relations-macos-arm64-20261106.json)
also covers visible-conversation suppression and separate main/thread alert buckets.

The process tests run production `ChatSession` sync/send behavior in independent
Rust processes controlled over private pipes. They cover offline enqueue plus
`SIGKILL` and cold restoration; a send committed on the server followed by a kill
before acknowledgement; and client suspension (`SIGSTOP`/`SIGCONT`) combined
with homeserver restart. They assert device identity, queue restoration, cached
history decryption, transaction reuse, and single delivery. The transport proxy
rewrites Matrix discovery/login delegation to ensure requests cannot bypass the
injected outage. Additional room tests create/reuse encrypted DMs, reject plaintext
DM reuse, accept/decline invitations, reject stale decisions, preserve queued sends
when leaving is blocked, and leave/rejoin through aliases, IDs and Matrix links.
No client access tokens or store keys are written to fixture
files or printed.

Worker, security-probe and independent JavaScript-client request deadlines
include waiting in the request queue, writing/flushing stdin and reading the
reply. Timeout marks the connection unusable and terminates the child; close
has an independent deadline even when an earlier write is blocked. The
headless `tool/test_worker_deadlines.dart` regressions exercise all three with
2 MiB requests, queued deadlines, blocked close and healthy ordered replies.

Action failure tests reject an edit once, retry its same transaction, and cancel
a rejected removal. A forced-kill case restores a queued edit and proves that a
cancelled send stays cancelled after reopening the same encrypted store.

The desktop test uses private `bloat.integration.<run>` Keychain namespaces and
an isolated directory under the app's sandboxed Application Support path. It
checks encrypted draft/selected-room/column and message-anchor restoration, keyboard sending to a
second real client, live public receipts, foreground notification suppression,
background notification dispatch, offline local echoes, and reconnect delivery.
It also edits and replies from the composer, adds/removes reactions, confirms
removal with live quote updates on the second client, and cancels an offline
send using its context menu. Test pointers must hit actual laid-out widgets;
missed clicks are fatal.
It also declines an invitation, accepts an encrypted DM, reuses that DM through
the new-conversation form, sends encrypted text, confirms leave/draft removal,
and joins a public room through a Matrix link after correcting invalid input.
OS notification presentation is substituted, so automation never prompts for
permission or changes the user's badge/preferences/delivered notifications.
Cleanup removes its account keys/files; a later run also cleans abandoned test
namespaces after a killed test. Native probes cover deleting absent credentials
without the Darwin plugin's synchronizable-keychain entitlement error.

## Reusable local development server

```sh
bash tool/matrix_server.sh serve
bash tool/matrix_server.sh status
bash tool/matrix_server.sh stop
```

The foreground `serve` command binds only `127.0.0.1:8008`, disables federation
and reporting, and prepares Alice/Bob accounts plus an encrypted room and trusted
local SDK clients. OS credential storage retains passwords, recovery keys, store
secrets, and helper-device sessions. Server data and protected SDK stores live
under ignored `.tools/local-matrix/bloat-server/` and
`.tools/local-matrix/bloat-clients/`; the OS-vault service is
`dev.slopbot.bloat.local-matrix.tuwunel`. The earlier Synapse directories and
credential namespace remain untouched. Client credentials have no plaintext
fallback. Server-owned signing keys and database files remain in the private
Tuwunel server directory. Restart reuses existing identities and
refuses to overwrite an identity whose private keys are unavailable.

Disposable Tuwunel fixtures set `client_sync_timeout_min = 0` to honor the core
test's requested 50 ms sync wait and `bundle_edit_relations = true` so historical
event contexts include the latest edit. These are native homeserver settings;
the gateway does not rewrite Matrix timeline events or pagination tokens.

To sign in through Bloat, use `http://127.0.0.1:8008` and `alice` or `bob`. In
your terminal, `bash tool/matrix_server.sh password alice` retrieves the password;
`bash tool/matrix_server.sh recovery-key alice` retrieves the key for Account
settings → Restore existing keys. Retrieval requires an interactive terminal to
avoid printing credentials into automated logs. These accounts and data are
separate from each disposable test run. There is no login agent or auto-start
service; `stop` retains data for the next `serve`.

## Remaining milestone 0 work

- Expand provider/server interoperability beyond the disposable local fixtures.
  Bloat's actual browser login/cancellation, saved-account restore, incoming SAS
  and independent-client recovery now pass their acceptance checks.
- The 1,000-room/30-minute Glass soak, normal-binding deep-history release
  workload, cached offline startup and normal idle checks are recorded in
  [performance results](performance.md). Extend measurements for new workloads;
  this is not evidence about untested servers or media-heavy long-term retention.
- Physical sleep/wake is unverified. The authorized October 31 attempt on
  `VirtualMac2,1` produced no OS transition: direct sleep returned 0xe00002e2,
  the Apple-menu/System Events paths produced no will-sleep/did-wake events,
  and `pmset -g uuid` remained null. Process suspension/restart already passes.
  Native notification sound policy has OS evidence, but physical audibility is
  unobserved. Locked delivery/private content and unlock/read cleanup pass in one
  October 31 run; no visible locked alert was observed. The follow-up confirms an
  unlocked banner, then times out at authenticated unlock. Visible lock-screen
  presentation remains unverified; normal app builds have been restored.
- Classic sync remains Bloat's production owner. The earlier SDK Sliding Sync
  comparison passed on the newer Synapse fixture with a fresh recovered device;
  [the compatibility record below](#local-sync-and-federation-compatibility)
  explains why that does not authorize switching a live session's sync owner.
- Consider incremental timeline updates if measurements justify changing the
  bounded snapshot ABI. Preserve SDK ownership and the verified timeline cache
  limits rather than adding an independent app-side sync/history cache.
- Continue retention audits when adding caches or local search. Add cache-removal
  controls for archived account data and validate the
  Linux/Windows implementations and source-build hashes before advertising them.

## Shared desktop services

`packages/desktop_services` owns reusable OS mechanics and has no Matrix, Glass
or Rust dependency. Bloat keeps policy/preferences, SDK credentials and account
meaning. Read the [package contract](../packages/desktop_services/README.md) and
[updated extraction assessment](desktop-services-assessment.md).

`bash tool/test_desktop_native.sh` runs Swift state/race checks.
`bash tool/test_desktop_engines.sh` runs two actual windowless Flutter engines
and verifies ownership, stream completion and pending-reply cancellation. Add
`--release` to exercise Release signing and runtime policy; the wrapper forwards
that selection, and the runner creates its local lock directory on first use.
`bash tool/test_matrix.sh smoke` runs the six read-only native/FFI checks without
provisioning Matrix accounts. The full `desktop` suite also exercises encrypted
chat and media. Widget tests continue to use injected adapters.

`bash tool/test_notification_lifecycle.sh` provisions an isolated, private app
identity and tests actual OS Quit and notification-driven cold launch. Configuration
and credentials stay in Keychain. UI notification fixtures require an unlocked
Mac; they temporarily keep it awake, restore Focus/authorization/preferences,
clean up their private state and restore the normal Debug target. Profiling
helpers now restore both Profile and Debug products so a development benchmark
entrypoint is not left launchable from the Dock.

## Event navigation and real provider validation (2026-10-30)

Notifications and reply quotes open an SDK event-focused context. Select **Open
message link…** from the new-conversation menu or press **⌘/Ctrl L** to paste a
`matrix.to` or `matrix:` message link. Links inside messages use the same route.
Room aliases are resolved by the SDK; opening a message never joins a room.
Contexts paginate in both directions with a bounded 500-row presentation window,
center and highlight the requested event, and offer **Latest messages** to reopen
the live timeline. Historical navigation preserves the room's saved live position,
composer state and staged attachments. A successful new send returns to live
unless the user has since chosen another destination.
OS-wide `matrix:` URL handling is not registered by this change.

Read coverage is empty while positioning settles. A historical context cannot
claim to be the live end or replace an unorderable live receipt/fully-read frontier; actually
viewed historical events are kept as bounded sparse IDs. Unread counts remain
conservative when an old context has no common ordering fence with the live tail.
The real encrypted process regression seeds 620 newer events and opens the old
target directly, then paginates both ways and returns to live:

```sh
dart test tool/matrix_process_tests.dart --name HistoricalNavigationTests
```

Password and legacy SSO login explicitly request refresh tokens from the SDK.
The historical provider run used **Keycloak 26.8.1** and disposable **Synapse 1.99.0**
accounts, exercised provider login and cancellation, checked token rotation,
restarted the SDK client, and verified automatic refresh after access-token expiry.
Tokens travel through private worker pipes and comparison failures never print
actual tokens. No accounts or applications are registered with a public service.

```sh
# Optional identity-provider test; set this to your local JDK 21+ installation.
BLOAT_TEST_JAVA_HOME=/path/to/jdk dart test tool/test_browser_auth.dart
```

`tool/setup_keycloak.dart` downloads the pinned provider distribution from Maven
Central and checks its recorded SHA-256. The current provider/homeserver path
uses Tuwunel's issuer and a real upstream provider, with private loopback
listeners. The old HTTP browser driver allowed Secure cookies only for the
loopback Synapse fixture; that historical exception did not change OS trust or
production TLS policy. It is not evidence for the replacement topology.
The provider's [realm-import guidance](https://www.keycloak.org/server/importExport)
and [release page](https://www.keycloak.org/downloads) describe the upstream service.

The historical delegated-auth fixture used **MAS 1.27.0**, **PostgreSQL 18.6**
and **Synapse 1.164.1**. That direct MAS/Synapse topology is retired. Current
auth tooling uses source-built Tuwunel's issuer with Keycloak or MAS upstream;
MAS/PostgreSQL tools still come from the pinned Nix input, with an owner-only
PostgreSQL socket. Fixture passwords, callbacks and session tokens stay in
private pipes and RAM. No public provider registration or repository interaction
is part of setup. The commands below name the replacement Dart entrypoints;
the following pass descriptions retain the historical runs until new evidence
is recorded.

```sh
bash tool/test_delegated_auth.sh
bash tool/test_native_browser.sh
```

The six historical HTTP/HTTPS delegated-auth cases passed pre-registered and dynamic client flows,
automatic token rotation after expiry, cold SDK restore, cancellation, incorrect
state and one-use callback enforcement. Real MAS exposed its trailing empty
fragment on native callbacks; the Rust adapter now normalizes only that empty
fragment while still rejecting nonempty fragments and incorrect routes.
The earlier native-browser run (now ported to `tool/test_native_browser.dart`) passed the actual macOS
`ASWebAuthenticationSession`, real MAS form/consent controls, SDK account
verification and native cancellation. This native-host check and the Rust
process cases are separate from a full Bloat login-screen acceptance run.
The browser fixture has its own application identity and does not register
Bloat's callback scheme in LaunchServices.

The HTTPS fixture mints a disposable CA and IP certificate, and passes its
public CA explicitly to its clients. `BLOAT_MATRIX_TEST_CA` adds that CA to the
SDK account and media clients' roots only when the homeserver is loopback;
remote homeservers reject this test setting. Invalid or empty files fail closed.
OS trust is not changed, and certificate/hostname checks remain enabled. This is an internal
fixture setting, not an application preference. The ordinary server fixture
and production default continue to use the normal trust configuration. This
matters for logout: the OAuth library requires an HTTPS revocation endpoint,
even when the rest of a development flow works over loopback HTTP.

The public Dart API/manual-ABI check also passes login and restore in separate
processes, preserving the device identity. It verifies that an untrusted TLS
connection cannot log out the session, then checks that a properly trusted
logout revokes both the access and refresh tokens at MAS. Tokens and serialized
sessions stay in the private child-process protocol and are not printed.

```sh
dart tool/test_oauth_manual_abi.dart
```

`dart tool/test_media_transport.dart` checks the shared account/media trust
configuration against a disposable Tuwunel server behind the local HTTPS proxy.
Separate public-ABI processes exercise untrusted-CA and wrong-hostname rejection,
then trusted login, key recovery, an uncached encrypted download and an encrypted
upload downloaded by the peer. Both transfers check exact bytes. Credentials
use private stdin pipes; fixture certificates, accounts and stores are removed
after the run. No system trust change or real account is needed.

`bash tool/test_matrix_conditions.sh` adds 50 real encrypted room summaries and
room revisits, a controlled 250 ms request delay with text/encrypted file/PNG
transfers and offline queue recovery, and late key recovery on a fresh device
through the public Dart/manual-ABI package. The recovered message keeps its row
and event identity. The suspend/restart regression also passes with a stopped
client process, homeserver restart, resumed sync and one queued delivery. These
loopback and process-suspension cases do not establish WAN, federation or
whole-machine sleep behavior on physical hardware.


## Device-removal authentication

The Devices panel's “Sign out device” action requests a fresh authentication
challenge for each attempt. The returned native attempt belongs to that one
password dialog; submission consumes it, and cancellation, errors or panel
teardown release it. A failed password does not retain a reusable challenge.
The former five-minute cache is removed. Immediate server approval still works
without displaying a password prompt, and current-device removal stays blocked.

`dart tool/test_device_removal.dart` exercises this flow through the public ABI
against a disposable local Tuwunel server: prompt cancellation, wrong-password
rejection followed by a fresh retry, actual session revocation, parent disposal
and isolate teardown. Flutter widget tests cover dialog and panel lifetimes;
Rust loopback fixtures cover bounded failures and concurrent submissions.

## Search, Spaces and historical media reliability

The media gallery reports skipped items when one candidate has an oversized
revision list, an invalid/repeating revision cursor, or more revision pages than
the safety bound allows. Valid items and page navigation remain available;
an entirely skipped page does not claim that the room has never shared media.
Refreshing replaces the notice with the new page's result. Network failures
retain the existing page and retry the requested cursor. SDK edit validation
and revision-bound downloads remain authoritative; no unchecked old attachment
is used as a fallback. ABI 16 carries the per-page skipped count.

The left rail now exposes joined Matrix Spaces directly, including nested
Spaces and an All conversations view. Changing the group filters the room list
without closing the active chat or losing its draft. Opening a room outside the
selected group reveals All conversations. Workspace selection remains encrypted
with the existing app state. The right inspector has a visible, draggable
divider and explicit Threads, People, Info and Media sections. Member lookup,
permissions and room settings still use the existing SDK-backed directory.

Search selections reveal the requested conversation even when a narrow inspector
covers it. Delayed cross-room thread opens cannot override newer navigation;
notification clicks use the same uncovering behavior. A loaded-thread reveal is
replayed if it arrived before mounting or while the pane was hidden. Navigation
clears stale reveal requests. When SDK key recovery replaces placeholders with
much taller text, the selected result is repositioned using the decrypted
geometry; deliberate scrolling cancels that correction. Target markers never
change row geometry. Search still explicitly covers cached text, subject to its
existing result/scan limits; this is not a new full-server encrypted text index.

Shared media now pages SDK-decrypted server history rather than only active
conversation rows. One metadata page and at most 64 back cursors are retained.
Newer, Earlier and Newest navigate history; failed requests keep the current
files and retry the requested page. Switching inspector sections retains the
metadata page and scroll position while disposing preview widgets. Image
previews are opt-in and lazy, capped at a 512 by 384 decode and evicted when
unmounted. Disabling previews invalidates pending decodes. Missing-key pages
retry after 0.5, 1 and 2 seconds while visible; hidden pages cancel that timer.
Unrecoverable keys stay disclosed with manual refresh available. The SDK owns
all key downloads, file verification and encrypted disk caching.

The public-ABI fixture finds a 2 MiB encrypted file beyond 620 newer messages,
checks byte equality, keeps live chat and cached search updating, opens the
exact search context and rejects a server-redacted file. A separate 1 MiB file
is included in the historical directory. The first attempt exposed asynchronous
SDK backup-key arrival; the visible page now retries that cursor. Redaction
acceptance waits for the durable queue's server acknowledgement, rather than
mistaking enqueue completion for applied redaction. The encrypted thread probe
also passes directory/history, unread reconciliation, durable offline text/file
queues, paused flow control, parent cancellation and isolate teardown on ABI 12.

The cold-start receipt regression retries previously observed thread progress
without opening a conversation or recording unseen content. The four conditions
cases pass across the initial run and corrected clean rerun: fifty encrypted
rooms, delayed mixed media, sustained transfers/offline recovery and late-key
recovery. The first late-key run hit its runtime deadline while the new native
library was still compiling; one sustained-media run did not observe an expected earlier text in its loaded
window. The unchanged rerun passes; the cause of that first failure was not
established. The late-key rerun also passes after source compilation finishes.
The historical Classic/Sliding Sync comparison on the newer Synapse also passed.
This does not validate additional homeserver implementations, long-term media
retention, physical sleep/wake or lock-screen presentation.

Validation: 239 app tests, 14 Matrix-package tests, 22 Rust tests, Flutter
analysis and all-target Clippy pass. Two independent native compilations match
ABI 12's lock: release
`2aa3160f8ac5`, SHA-256
`26706314b42a7992e5adbaaa5a7c3a225accd7449700f57001f966b68d1fb4af`.
See [the rendering record](benchmarks/history-search-macos-arm64-20261031.json)
and [performance notes](performance.md#history-and-search-rendering-2026-10-31)
for the bounded rendering workload and memory samples.

## Inspector navigation and thread completion

The agreed interaction contract is now explicit. The main Threads action always
opens the overview. All threads returns from a thread to that overview; Close
closes the inspector. Selecting the same thread preserves its current context,
scroll position and draft. Back invalidates a pending thread open. A requested
new thread shows loading instead of stale content from a previous thread.
Failures have an explicit retry action. Ordinary message text remains selectable.

Loaded thread quotes reveal their destination locally, without replacing the
SDK timeline. A quote of the separately rendered original reveals that section.
The neutral marker paints over it without changing layout. Message links from a
thread route through the main controller to the appropriate room/thread, rather
than turning the thread pane into a room view. Revealing the original in the
main conversation preserves the side thread. In a narrow window, room-message
links, Show message and Show original hide the inspector so that their target
is actually visible, retaining the thread's SDK view, draft and anchor for
reopening. The existing layout, separate original scroller, IRC columns and
native pointer scrolling remain.

Room details, members/settings, loaded shared media and threads use one inspector
host and common chrome. Visited forms retain unfinished input between inspector
pages; room changes rebuild those pages with the new room's scope. Busy settings
requests disable inspector navigation. Hidden thread pages disable focus,
exposure and ticking. Hidden shared-media content releases previews and listeners;
its scroll position uses page storage. Shared media is explicitly limited to the
loaded main/thread history and deduplicates roots; it is not a full-room media
index. Preview/download remains opt-in and SDK-backed.

Thread composers support the same attachment review, paste/drop, queue failures
and native export as room composers. A global drop is staged only in the last
focused visible composer. Actual thread uploads use the SDK timeline's durable
queue. Thread overview unread/mention badges use optional SDK cached receipt
counts, with no parallel app counter. Acknowledged thread reads refresh an open
overview immediately; an in-flight directory request coalesces a follow-up
refresh so a stale response cannot leave the badge unchanged. Initial history
loads automatically; older thread contexts can now advance beyond the first
500-row window while preserving
the conversation key and anchor. The SDK owns all history and encryption state.
When available in the main SDK projection, the original is included in the
bounded thread presentation and follows main-view edits/redactions.

Validation: 222 app tests, 13 Matrix-package tests, 22 Rust tests, Flutter analysis
and all-target Clippy pass. Debug, Profile and Release builds pass strict code
signature verification, export ABI 11 and contain none of the UI fixture entry
markers. Both native source compilations match ABI 11's locked hash. The
encrypted headless fixture covers 53 thread roots, a 520-reply thread,
encrypted thread file roundtrips and uploads queued offline across view closure,
receipt reconciliation, paused buffers, parent cancellation and isolate teardown.
Independent Matrix JS recovery, SAS, Spaces and thread interoperability pass.
The Space fixture now waits for both membership and child state, rather than
asserting against the first partial room-list snapshot.

This starts the private-alpha hardening batch with automated coverage. It does
not establish compatibility with additional untested homeserver providers or
media-heavy long-term retention. Foreground performance and interactive Mac UI
review are deferred at the user's request. Physical sleep/wake and lock-screen
limitations recorded below remain open. See local `inspector-*` logs.

## Thread overview sidebar and neutral message paint

The right inspector now holds both a room thread directory and individual thread
pages. The Threads toolbar action opens the directory, which shows originals,
latest replies and reply counts, sorted by activity. Server pagination includes
roots outside the loaded main timeline. Refresh preserves content on failure;
room changes reject stale results. Returning with All threads preserves the
active thread draft and scroll position. The reusable inspector chrome keeps
back/close navigation separate from timeline controls.

Individual threads pin the original above the IRC replies with a jump back to
the original in the room. The composer, username column and panel remain
independent and resizable. Small windows retain the main view without exposing
it as read. Hidden pages disable keyboard focus and tickers. The pinned original
reports only its rendered body coverage; no directory preview marks messages
read, and no thread observation advances the room through an unseen gap. Reading
the original after a later reply cannot move a thread receipt backward.

Main timelines now hide threaded replies in both SDK focus and app projection,
including queued local echoes. Roots remain in the room. Known hidden replies
retain bounded ID-only link routing; uncached targets use SDK resolution. The
SDK still owns decryption, sync and the durable queue. ABI 10 adds typed,
server-paginated thread previews through operation 87 with no additional owner.

Targeted message rows no longer have a blue background; navigation uses a
narrow neutral marker. Unread dividers and selected reactions also use neutral
paint. Normal text selection and keyboard focus remain available.

The follow-up sidebar corrections distinguish pointer focus from keyboard focus
in Glass buttons, so a mouse activation cannot leave a keyboard ring looking
like a selected toolbar control. Keyboard activation/traversal still shows the
ring. Server directory pages are authoritative over older timeline summaries;
empty threads are omitted, and a complete refresh cannot reintroduce an absent
root from a stale room or hidden-pane snapshot. Fallback summaries remain usable
before a successful fetch and for unloaded older pages. Entries remain keyed by
root event ID; distinct starting messages are never merged by text.

Opening a normal thread now fetches earlier SDK pages in the background until
its loaded window reaches the beginning or the existing 500-message bound.
The first cached reply renders immediately; event-link contexts retain their
requested position. Closing/switching the pane stops continuation through the
existing generation fence. Errors preserve replies and allow retry. Automatic
requests are also bounded to 20 pages to stop a broken/non-progressing server
from looping indefinitely. This does not advance read exposure for fetched
messages. New controller tests cover multi-page loading, closure and retry.

Follow-up validation: all 213 app tests and 69 Glass tests pass, together with
Flutter analysis, the encrypted macOS workflow and six native bridge checks.
The public ABI fixture now requires exactly one directory root before seeding
and exactly 53 unique roots after pagination. The native workflow also checks
that a second original remains in the room after its only reply is deleted,
while the overview contains only the remaining live thread. SDK thread timelines
can omit a redacted reply entirely; the fixture checks that outcome as well as
server reply counts. Its queue-cancellation check waits for the SDK operation
acknowledgement before reconnecting, rather than racing an optimistic row removal.
Normal Debug/Profile/Release builds and the running normal app copy have valid
strict signatures and ABI 10, without fixture markers. See local
`thread-bugs-*` and `thread-history-*` logs.

Validation for the initial sidebar revision: 208 Bloat tests, 12 Matrix-package
tests and 22 Rust tests pass; Flutter analysis, Rust formatting and Clippy are
clean. The real encrypted macOS workflow and six native bridge checks pass.
The manual-ABI fixture paginates 53 encrypted roots and checks flow control,
queued replies, scoped actions, receipts, parent cancellation and isolate death.
Independent Matrix JS checks confirm recovery, SAS and thread interoperability.
Two independent native source compilations match the ABI 10 lock.

The native fixture captures its disposable window in both
`apps/bloat/build/previews/native-thread-overview.png` and
`apps/bloat/build/previews/native-thread.png`. See the `sidebar-*` local check
logs for this batch and the ABI v10 section in [native FFI](native-ffi.md).

## Cupertino cleanup and concurrent threads

Bloat and Glass use Cupertino/Glass/widgets APIs and Cupertino icons, with no
Material imports. Native forms, selection, menus, dialogs, help tags and busy
states use the app palette. Queued local echoes no longer compare two null
IDs as a navigation target. The sidebar hairline and toolbar capsule are gone;
the IRC username divider remains. Room switches do not display a changing
start-of-history caption. A device-verification notice opens the existing
recovery/SAS controls; unverified logins retain their genuine trust warning.

Threads now open beside the main conversation with an independent composer,
IRC name column and resizable panel. A narrow chat area gives the panel the
available width, preserves the live main view and clears hidden-room exposure.
Closing/reopening retains per-thread drafts, compositions and scroll anchors.
Known and newly resolved thread-message links route to the side panel; the
main room stays live. Room switches invalidate a pending side open immediately
and do not wait for its cleanup.
Both controllers use the parent's encrypted workspace writer, so a side view
cannot overwrite the selected room, appearance or main-room draft.

ABI 9 adds one bounded SDK timeline view that shares the Client, sync, crypto,
durable queue and mutation locks. Closing it leaves queued replies sending;
parent shutdown cancels it. SDK threading is explicitly enabled without
experimental subscriptions under classic sync. This is required for incoming
thread sync/decryption updates, rather than just local echoes. Each pane has
independent exposure/order tracking. Completed thread observations reduce local
unread indicators and suppress notifications for those specific messages;
thread receipts do not advance a room frontier through an unseen gap. Global
menus/dialogs obscure both panes through the same visibility shield.

Concurrent-view batch checks: 203 app tests, 65 Glass tests, 10 showcase tests, 12 Matrix
package tests and 22 Rust tests pass. The actual native encrypted workflow and
6 bridge checks pass, along with public-ABI concurrent threads and independent
JS crypto/thread interoperability. Both ABI 9 source compilations match the
native lock. The release UI probe and limits are in [performance](performance.md).

The current thread workflow supports text replies and existing message actions.
Sending attachments into a thread and a cross-room thread inbox remain future
work. The room thread directory is implemented in the batch above. The existing bounded timeline window still applies.

The native fixture captures only its disposable process/window in
`apps/bloat/build/previews/native-thread.png`; the five account-free palette
captures remain beside it. The app sandbox prevents spawning capture tools, so
capture runs in the parent test harness in response to the fixture PID marker.

The 19-case process regression initially found a fixture assumption that all
620 encrypted burst messages would arrive through sync. A diagnostic observed
175–178 decrypted receiver rows while the sender had 500; SDK pagination
immediately recovered another 50. The history fixture now explicitly fills its
500-row window before testing the excluded event and bidirectional navigation.
Its strict 500-row and decrypted-target checks remain; its corrected run passes.
The other 18 process cases passed, along with encrypted restore and independent
JS recovery/SAS/thread interoperability. See the local `threads-*` check logs
under `.tools` for this private working batch.

## Daily settings, restored compositions, Spaces and threads

Appearance now persists 11–22 pt message text, compact/comfortable density and
Enter/⌘ or Ctrl Enter send behavior. IME composition and Shift Enter retain the
native text service. Typography changes invalidate measured extents and preserve
the current message anchor. The default remains the compact IRC layout.

Workspace version 4 restores reply/edit targets and buffers alongside ordinary
drafts. Restored previews grant no action permissions: the original event or
transaction must be matched in a fresh SDK timeline before sending. A user can
load the original or cancel without losing the ordinary draft.

Spaces project the SDK's joined child state through a cycle-safe sidebar filter.
Filtering does not navigate, join rooms, clear unread counts or discard drafts.
Basic text threads use SDK thread focus and its durable queue. Thread and main
contexts retain independent drafts, compositions and anchors. Thread reads use
sparse local coverage and persisted private/optional public thread receipts;
room fully-read advancement still requires coverage of the main timeline.

Incoming self-device verification requests use a bounded Rust inbox and the
existing explicit SAS comparison UI. The independent Matrix JS 45.0.0 fixture
passes passphrase recovery of cross-signing plus encrypted history, incoming
SAS with matching codes and mutual completion, Spaces child projection, thread
sending/receipts and rejection of a context with a mismatched thread root.
The app adds no independent crypto, sync or plaintext history store.

```sh
dart tool/setup_matrix_interop.dart
dart tool/test_matrix_interop.dart
BLOAT_INTEROP_DART=1 dart tool/test_matrix_interop.dart
dart tool/test_bloat_browser.dart
```

The last command exercises Bloat's actual login form, macOS authentication
session, disposable MAS and an isolated app Keychain namespace. The normal
HTTPS/manual-ABI revocation fixture remains a separate check: the OS browser
fixture uses loopback HTTP and does not install a CA into macOS trust.
This batch passes clean workspace analysis, 173 Bloat tests, 12 package tests,
16 Rust unit tests, the encrypted core/recovery probe and all 16 process/room
regressions. The independent-client suite passes both direct Rust and public
Dart/manual-ABI runs, including incoming offers and thread context validation.
A clean independent dnix compilation matches the reference SHA-256
`11f899c18e0bfb852354e07369e2d01be407aa4fa48bedd960a31daf2d9a01a0`
(release `60f0174e7642`, ABI 6). The real Bloat browser acceptance also passes cancellation, native MAS login
and same-account restoration. The test stores its encrypted data inside the
macOS application sandbox, with a dedicated Keychain namespace and private-pipe
coordination. Foreground performance requires an unlocked desktop; lock-screen presentation remains deferred at the user's request.


The actual encrypted macOS chat acceptance also passes the new thread menu,
SDK-queued threaded delivery and independent room/thread draft restoration;
all six native bridge smoke checks pass. The separate five-minute release
regression meets its 99% frame target: 99.9358% builds and 99.9633% rasters fit
16.667 ms; cached decrypted text is visible within 39 ms at p99. See the
[measured workload and limits](performance-matrix-2026-10-29.md#daily-settings-spaces-and-threads-regression-2026-10-31-utc).

Normal Debug, Profile and Release builds have been restored to `lib/main.dart`.
All three pass strict signature verification and contain none of the profiling
or browser-test entry-point markers. No production account was launched for
acceptance; fixtures use separate Keychain namespaces and disposable stores.

## Members, mentions and room management

Room details opens a searchable members/settings dialog. Display names are
 accompanied by complete Matrix IDs; joined and invited membership is explicit.
 The view reports matched/total counts and truncation at 200 rows per query.
 Refresh updates membership and permission projections from the SDK. Name/topic
 controls become read-only without permission; invite actions are hidden when
 disallowed. Rust rechecks permissions and the server authorizes every mutation.

Typing `@name` at a token boundary offers up to five joined members (excluding
 self), with Arrow Up/Down selection, Tab/Enter completion and Escape dismissal.
 Pointer selection keeps editor focus. Active IME composition, email addresses
 and existing complete IDs do not trigger completion. Stale async query results
 are ignored. Selecting inserts the full Matrix ID; it persists as ordinary
 encrypted draft text and remains meaningful in restored replies/edits/threads.
 Sending uses explicit SDK `m.mentions`; `@room` does not broadcast a room mention.

The compose menu can create a private encrypted room with a name and optional
 topic. People are invited afterward from room settings. Failed requests retain
 input; room creation errors advise checking the room list before retrying a
 potentially successful server creation. Names/topics save separately. There is
 no plaintext-room creation fallback or app-side member/permission database.

## Local sync and federation compatibility

### Independent Dendrite implementation

The private loopback fixture now also source-builds **Dendrite 0.15.2** using
`tool/setup_dendrite.dart`. The module and go.mod checksums are pinned, dependencies
use the Go registry/checksum service with no VCS fallback, and cached binaries
are checked against a local source-build receipt. Go is test tooling only, not
a Bloat dependency. Federation, telemetry, tracing and metrics are disabled;
all HTTP listeners bind to IPv4 loopback and stores are disposable/private.
The tested compiler is Go 1.27.3 on macOS ARM64.

`tool/test_dendrite_compatibility.dart` checks encrypted classic sync, exactly-once
offline text/file delivery, decrypted file-byte equality, cached exact event
contexts, cold device/store restore and fresh-device backup recovery through
the public manual ABI. `BLOAT_TEST_HOMESERVER=dendrite` selects the independent
server in `tool/test_media_history.dart` and `tool/test_matrix_threads.dart`.
Historical media beyond the 500-row active window, bounded decryption, exact
search contexts during live traffic and redaction checks pass on Dendrite.

The complete thread probe reaches concurrent live replies, edits and encrypted
thread attachments, then stops at the directory: the server returns HTTP 404
`M_UNRECOGNIZED` for `/v1/rooms/{roomId}/threads`. Full overview pagination and
long-thread/cancellation acceptance therefore **do not pass on this provider**.
Bloat now classifies that response as a non-retryable unavailable feature with
guidance to open a thread from its original message, preserving individual
thread support. The dedicated provider probe verifies that typed error through
the public ABI. This does not add a partial client-owned room/thread directory.

These checks add an actual second implementation; they do not certify every
provider or imply identical feature coverage. The publisher describes Dendrite
as maintenance-mode software without Simplified Sliding Sync or next-generation
OIDC support in its [module documentation](https://pkg.go.dev/github.com/element-hq/dendrite).
Production Bloat retains classic sync. No public federation, GitHub action or
production account is involved in these disposable tests.

### Historical Synapse versions and local federation

The historical sync comparison used Synapse 1.164.1, with password accounts and
 no MAS dependency in that scenario. The current
 `tool/test_sync_compatibility.dart` is a Dart/Tuwunel replacement requiring a new
 result. In the earlier run, one device started native SDK `SyncService` with a recovered
 identity; its peer uses Bloat's existing classic owner. Encrypted delivery in
 both directions, a transport outage, SDK queue resume and subsequent classic
 delivery pass. A separate service never runs beside classic sync on one client.
 The older 1.99 fixture lacks the native Sliding Sync endpoint. Starting a service
 is insufficient evidence: the first comparison failed to deliver/decrypt until
 the fixture used the newer server and a fresh device. Switching an established
 classic client's cursor to Sliding Sync produced missing-key messages in that
 test. Production therefore retains classic sync; automatic negotiation/live
 switching requires additional lifecycle, read/notification and recovery gates.

The historical federation run used two Synapse 1.164.1 processes with separate
 stores/signing keys and actual TLS federation listeners on IPv4 loopback. A
 temporary certificate is trusted only by those two fixture servers; system
 trust and Bloat's production HTTPS validation are untouched. Each server's
 federation destination whitelist contains only its peer. The test clears the
 fixture's IP blocklist to permit literal loopback destinations (a federation
 agent wrapper ignores the DNS allowlist for literal IPs). All listeners remain
 on loopback. Private encrypted-room creation, cross-server invite/accept,
 Megolm text in both directions, explicit mentions and encrypted-file byte
 equality pass. This establishes two local Synapse peers, not public-network
 outages, other homeserver implementations or federation at scale.

The new manual ABI is v8. Both source compilations match `dnix.lock` (release
 `a23b27e04c3f`, SHA-256
 `9854137754f5ca737262107f93ad45a23f68ee788c8ffeeaf9ce540f9db637c6`).
 Static analysis, 191 app tests, 12 package tests and strict Rust Clippy/21 unit
 tests pass. The public ABI maintenance probe also exercises room-member search,
 encrypted creation, invitations and separate name/topic mutations alongside
 search edits/redactions, media controls, paused cancellation and isolate death.

The native macOS acceptance includes Tab completion and encrypted mention
 delivery, a searchable member dialog and preservation of drafts through modal
 focus, history traffic and encrypted workspace restoration. The test explicitly
 clicks the composer after closing dialogs before injecting text, matching user
 input; assuming the native input connection was already active caused a false
 empty-draft result. The full encrypted/recovery/SAS probe, all 19 process
 regressions and six native bridge checks pass on ABI v8. The four conditions
 tests pass, including 50 encrypted rooms, late-key recovery, delayed networking
 and eleven 1 MiB encrypted files queued/transferred across an outage, with
 byte equality and no duplicate sends. The scale fixture raises only its local
 join rate limit to avoid measuring Synapse's default ten-second admission delay.

The physical power test is `tool/test_macos_sleep.dart`. It launches a normal-binding
 Bloat fixture with an isolated Keychain namespace, saved encrypted draft and
 offline text/file queue. After `HOST_SLEEP_READY`, request Mac sleep and wake/
 unlock the desktop. The host observes `NSWorkspace` will-sleep/did-wake events;
 screen locking alone cannot pass. It then checks delivery exactly once, file
 encryption/bytes, device identity, draft retention and focused unread clearing.
 Ctrl-C cancels through the private loopback protocol so the app logs out and
 removes its Keychain/store. The October 31 VM did not transition, so this case
 is **unverified**, not a pass. Its interrupted fixture's namespace/store was
 explicitly removed; production accounts were never opened. Lock-screen
 notification presentation remains separately deferred as requested earlier.

The repeat cancellation check completed through the app's cleanup path and left
 zero fixture stores. See the [compact daily-use acceptance record](benchmarks/daily-use-macos-arm64-20261031.json)
 for exact workload, verification counts, native hash and the unverified physical
 sleep/wake outcome. `tool/test_room_directory.dart` additionally verifies encrypted
 reply and thread mentions. No remote repository operation or production-account
 login is part of these checks.
