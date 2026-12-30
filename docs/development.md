# Developing Bloat

Work locally, and follow [the repository instructions](../AGENTS.md).
Authorized remote work targets the GitHub repository below. Pushes and other
remote writes require an explicit user request.

This is the current development guide. Use the [documentation map](README.md)
for topic ownership and pinned source locations. Older implementation narratives,
test totals and native hashes are preserved in the checkpoint archive, which
is no longer in the tree: read it with
`git show 3978249:docs/history/development-checkpoints-20261106.md`. It
describes its original revisions rather than the current checkout.

## Repository workflow

The default branch is `master`. The sole remote is `origin`, on GitHub over
SSH; the project's earlier repositories are no longer used.

```sh
git clone git@github.com:b0rglet/bloat.git bloat
cd bloat
fvm install
fvm flutter pub get --enforce-lockfile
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
root, `dart tool/sdk_patches.dart --offline` verifies the vendored crates against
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
The native inventory covers the union of targets in the
[native lock](../packages/bloat_matrix/dnix.lock). Per-target normal/build
dependencies and proc macros are included; development-only dependencies are excluded. Both
bundled notices and the source ZIP identify the covered targets and Cargo lock
digest. Regenerate these assets when changing locked targets as well as dependencies.
The macOS and Windows packagers also check the current vendored source trees and
attribution inputs against the inventory, without invoking Cargo. This catches
source-only patches, feature selection and notice changes even when `Cargo.lock`
stays the same.

## Multiple accounts

The macOS **Bloat → Settings…** menu and **⌘,** open one separate Settings window;
Windows and Linux use **Ctrl+,** and an in-app panel. The sidebar's Appearance
and Account settings controls select the matching section. Appearance is
available on the sign-in screen after saved preferences load. A legacy account's
encrypted workspace must finish its initial preference migration before Settings
permits changes, so an early edit cannot replace its saved layout. The account selected in Settings is
independent of the conversation being viewed. Sensitive account operations block
switching or dismissing Settings until they finish.

Settings uses bounded, grouped forms with label/control rows that stack in
narrow windows or with larger text. macOS gets compact Glass switches, sliders
and neutral secondary buttons; Windows/Linux retain their control sizing.
Keyboard, selection and accessibility behavior remain owned by the underlying
Flutter controls. `settings_visual_test.dart` covers all three desktop layouts
and can capture synthetic-account previews with `BLOAT_CAPTURE_SETTINGS=true`.

On macOS, **Bloat → About Bloat** opens a separate About window. The sign-in
screen and sidebar omit their About buttons on macOS; other platforms retain
them. Reopening About brings its existing window forward, preserving the current
license selection. Its source-export save sheet belongs to that window and is
cancelled when the window closes. About remains available during account restore.
The [About window checks](benchmarks/about-window-macos-arm64-20261111.json)
record native presentation, close latency, save-sheet ownership, and small-window
layout validation.

On macOS, the main, Settings and About windows share one Flutter engine and one
account owner, with separate navigators. Closing Settings or About destroys its view; closing the
chat window hides it and preserves its conversation, draft and scroll state.
Cmd+W closes the key window. Native services bind explicitly to each Flutter view;
notification and read-tracking focus belongs to the main window. Appearance
changes update all windows. Removing an account also dismisses its outstanding
Settings dialogs, so they cannot outlive their account owner.

Flutter's experimental windowing imports and feature activation are isolated in
`apps/bloat/lib/platform/macos_app_windows.dart`. With the pinned Flutter 3.50
SDK, the adapter uses the macOS controller constructor to avoid factory bugs in
minimum-size forwarding and controller registration. Production uses a retained
headless engine and `runWidget`/`ViewCollection`; legacy test entrypoints retain
their implicit view. This changes neither the installed SDK nor the native build
lock. Recheck native window creation, focus, close/reopen and credential fields
when updating Flutter. The process-wide 200 ms user-quit deadline still applies
from any window; no background helper is created.
The [dated Settings and windowing checks](benchmarks/settings-windowing-macos-arm64-20261108.json)
record the original native menu tests and isolated shared-engine prototype.
The [integrated window checks](benchmarks/settings-windows-macos-arm64-20261108.json)
record the production host, plugin and adapter acceptance on that dated checkout;
they do not replace validation after subsequent changes. Run
`dart tool/test_app_windows.dart` to repeat it with synthetic credentials and no
account storage. Add `--foreground` for a brief native focus/typing check; it
restores the prior frontmost app afterward. Both modes restore and audit the
normal Debug build. System Passwords/Touch ID unlocking still needs a manual
check; these probes do not open a real password vault.
The [November 8 close latency and secure storage record](benchmarks/settings-close-storage-macos-arm64-20261108.json)
documents Settings hiding before teardown, the single Keychain vault,
and stable signing across Debug and Release rebuilds for its recorded source hashes.
That first close test
ran inside a platform message and missed an idle native-callback delay. Native
close requests now schedule a Dart event before entering the shared close
path; a microtask alone can wait for unrelated activity in the engine version used for the original observation.
The [idle native-close regression](benchmarks/settings-idle-close-macos-arm64-20261108.json)
requests close from a delayed native callback while Dart is idle, repeating
Settings close/reopen and main-window hiding without polling or forcing frames
during the measured interval.
Flutter 3.50 creates Settings and About offscreen and orders them on their
first rendered frame. Bloat binds and positions each window before mounting
its Flutter content. It keeps the window transparent until AppKit has ordered
it and Flutter's rendered surface is attached, checking at the display's refresh
cadence during this first show only. A two-second rendering failure closes the
unpresented window and leaves opening it retryable. User quit remains
independent of presentation. Once presented, both use the fast native-close
path. The [presentation checks](benchmarks/settings-presentation-macos-arm64-20261108.json)
cover initial concealment, first-build
opacity, rendered content at reveal, final position, resize, and render-failure
cleanup and reopening with the main window hidden.

Click **Add account** (the person-plus button at the bottom of the sidebar) to
sign in to another account. Each signed-in account retains its own
backend/controller, encrypted Matrix store, drafts and read state while the
application is open. A restoring or failed account does not hold up another
account's chat. Account labels identify separate entries when two accounts join
the same room. With one account, the ordinary sidebar and conversation controls
remain unchanged.

**Appearance → Conversation list** offers grouped or combined conversation lists
when multiple accounts are present. The Spaces rail stays stable across
conversation changes: its global entry shows all conversations, and each Space
filters rooms through its own account. Appearance, timestamp format and column
widths are shared app preferences; notification preferences and Matrix room mutes
are account-specific.
The quick switcher spans accounts and lists matching names before matching
room IDs. An ID matches from four characters of its localpart or a leading
`!`. Use Up and Down to move one match, Page Up and Page Down to move a
screenful, and Return to open the highlighted conversation. The highlight
follows the same room and account when activity reorders the list.
Cached message search offers explicit account scopes, including all accounts.

The app's [account registry](../apps/bloat/lib/platform/account_registry.dart)
keeps account records and a protected journal for interrupted catalog changes.
On macOS, sessions, catalog, notification preferences and appearance share one
Keychain item per application namespace. Native atomic record mutations preserve
the other records in that item. Fixture namespaces remain isolated; Windows
retains its existing DPAPI vault. The old per-item macOS records are not imported
or read: local prototype accounts must sign in again. Credentials and store
secrets remain in OS credential storage, with no plaintext fallback.

Live-account sign-out uses the existing server logout path. A failed account's
**Remove saved sign-in** action removes its local credentials while retaining its
encrypted history and archived store key; it does not claim server revocation.
A durable intent prevents a restart from reopening the account if local removal
was interrupted. Other accounts remain connected.

**Search archived messages** on the sign-in screen opens retained device history
offline. In a signed-in window, **Search messages → All accounts** includes the
same archives. The account and device label identifies which copy of a message
will open. Selecting an archived match shows the stored event and its available
neighbors in a read-only view. Its contents reflect the last history and keys
saved on this computer. Opening it leaves read receipts, sync and the send queue
untouched. Older sign-outs are discovered from their local store directories
and matching protected key records.

Run `dart tool/test_archived_search.dart` for the two-device acceptance check.
It signs both devices out and stops the homeserver. A fresh process finds the
same encrypted message on each device, opens its saved neighbors and a thread
reply, checks that edited and redacted text stays out of results, and verifies
that opening a store with the other device’s identity fails.
From `packages/bloat_matrix`, run
`dart run tool/profile_cached_search.dart <synthetic-fixture-copy> --archive`
to time opening a retained store, finding five yearly markers, opening exact
events with their neighbors, and paging through 300 distinct matches.

One app notification router owns OS activation and the combined badge; native
services receive opaque scopes and clear only the intended account. Only the
visible conversation under the active account can suppress its notification or
advance its read exposure. All accounts prepare local quit saves concurrently;
on macOS and Linux that happens under the existing process deadline described
below, while Windows close is always checked and has no deadline.

The real headless acceptance uses disposable loopback accounts and an explicitly
injected memory credential store:

```sh
dart tool/test_multi_account.dart
```

It exercises one through four production native backends, encrypted delivery,
duplicate rejection, independent drafts, restoration of original device identities,
and sign-out isolation. Each workload owns a fresh homeserver so repeated login
tests cannot consume another workload's rate limit. Its timings include fixture
sync/history waits and are descriptive; they are not measurements of UI loading.
OS credential prompts, physical notification clicks, and Windows native runtime
acceptance remain separate from this headless check.

For sustained testing, use a disposable macOS Git worktree with the normal
[toolchain setup](#toolchains-and-running), no local signing configuration and no
inherited signing overrides. From that worktree's root, run short baselines and
a four-hour workload separately:

```sh
dart tool/test_multi_account_soak.dart --counts=1,2,3 --seconds=180,180,180 \
  --cycle-seconds=60 --quiet-seconds=20 --send-seconds=10 --sample-seconds=10 \
  --output=.tools/soak-baselines
dart tool/test_multi_account_soak.dart --counts=4 --seconds=14400 \
  --cycle-seconds=900 --quiet-seconds=300 --send-seconds=10 --sample-seconds=30 \
  --output=.tools/soak-four-accounts
```

Each run needs a fresh output directory. The probe retains the same backend
owners across traffic, quiet periods and real transport interruptions, then
checks restoration and sign-out isolation. It records `checkpoints.jsonl`,
`results.json`, resource samples and `cleanup.json`; its supervisor owns the
fixture processes and temporary storage, including interrupted-run cleanup.
It uses disposable accounts and an in-memory credential store. Delivery times
measure backend readiness, not visible UI latency. Memory samples are descriptive;
the 500-message presentation cap is not a limit on all SDK history or process
memory. This probe does not measure sustained media, threads or UI scrolling.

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

The user-quit deadline exists on macOS and Linux only. Windows never reports a
user-initiated quit and its runner arms no timer or forced exit, so closing
Bloat there always takes the checked route: it waits for pending sends and a
failed save opens the retry/keep-open/discard dialog. See the
[Windows guide](windows-support.md).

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

The primary disposable homeserver is source-built Rust **Tuwunel**.
[`setup_tuwunel.dart`](../tool/setup_tuwunel.dart) owns the exact version,
source hash and compiler selection. It resolves the source through the pinned
Nix input, verifies that hash and compiles the source's locked Cargo graph.
Its private build receipt records source,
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

These commands need macOS or Linux; the homeserver and Matrix fixture tools
refuse Windows.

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

The historical checkpoint (`docs/history/development-checkpoints-20261106.md` at `3978249`)
preserves the original UI/SDK regressions, failed attempts and measured results.
Run `dart tool/test_limited_sync_history.dart` for the maintained strict
limited-sync fixture; use [extended local alpha checks](#extended-local-alpha-checks)
for repeated-history and growing-account campaigns.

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

[Building releases](releases.md) covers current release and packaging commands,
output paths, signing, audits, and coordination with other desktop builds.
The [November 1 private alpha record](benchmarks/private-alpha-hardening-macos-arm64-20261101.json)
preserves the earlier packaging and bundle-audit results for that revision.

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

Within the app, [ChatController](../apps/bloat/lib/core/chat_controller.dart)
owns each pane's navigation, timeline and read tracking.
[ChatAccountState](../apps/bloat/lib/core/chat_account_state.dart) owns the shared
account state and workspace writer; its
[ComposerState](../apps/bloat/lib/core/composer_state.dart) owns drafts and
reply/edit compositions. Closing a pane leaves those shared values alive.
[NativeBackend](../apps/bloat/lib/core/native_backend.dart) owns live native
handles, with account acquisition in
[native_account_opening.dart](../apps/bloat/lib/core/native_account_opening.dart)
and package-to-app conversions in
[native_model_adapters.dart](../apps/bloat/lib/core/native_model_adapters.dart).

Tool entrypoints keep their scenario assertions and delegate reusable mechanics
to [tool/lib](../tool/lib). Matrix workers, independent JavaScript clients and
headless quit fixtures have separate helpers there. Package probes share only
their private-pipe input, safe reporting and polling mechanics through
[probe_runtime.dart](../packages/bloat_matrix/tool/lib/probe_runtime.dart).
The [macOS artifact helper](../tool/lib/macos_artifact.dart) builds, finalizes and
verifies a bundle; callers retain the build lock through use and restoration.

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
available from the sidebar's Appearance control and persist as shared app
preferences in OS credential storage. System Increase Contrast and disabled animations are also
honored. The Glass package has no Matrix/app-policy dependency; its independent
showcase still builds as `Glass.app`. See its [guide](../packages/glass/README.md).

Appearance also controls message text size, compact/comfortable spacing, and
Enter or ⌘/Ctrl Enter to send. Message timestamps use the local timezone and
include the date and seconds in 24-hour time by default. Appearance can hide
the date or seconds and select 12-hour or System time.

**Appearance → Messages → Show joins and leaves** adds a timestamped line
when someone joins a room or leaves voluntarily. It is off by default and
applies to all rooms on this device, including loaded history. These lines
do not appear in threads or count as unread messages.

On macOS, Windows and Linux, **Appearance → Hover actions** turns on icon
buttons for Reply, Reply in thread, React, Edit message, Copy text and Forward.
They are all off by default. The chosen buttons appear left of the message
actions button while the pointer is over a message, in that order, and only
where the message's menu offers the same action. React opens the menu's
reaction row. The buttons are pointer-only: each row keeps a single keyboard
focus stop, and its menu still holds every action. iOS has no hover actions.
On a message with read receipts, the buttons and the actions button sit just
left of the receipts, so the pointer that reveals them can still reach the
receipts on a one-line message. Without hover buttons, the actions button keeps
its own place beside the receipts.

The quick reaction row in a message's menu starts with the emoji you most
recently added as reactions, then fills from 👍 ❤️ 😂 🎉 👀 ✅, up to ten. More
than six emoji wrap into a second row whose icons line up with the first.
Recent reactions are kept on this device with the account's other picker
recents. They are not synced through Matrix account data, which the homeserver
can read. Removed, failed, text and image reactions are not recorded.

## App icon

The icon is a rounded diamond in two pieces; the channel between them draws a
"B". Its geometry and its light and dark colours exist only in
[generate_app_icons.swift](../tool/generate_app_icons.swift). After changing
them, run `xcrun swift tool/generate_app_icons.swift` from the repository root
on macOS and commit every output; the script is deterministic.
`--proof <file.png>` also writes a sheet of the flat icons at their real sizes
on light and dark backgrounds.

- macOS and iOS: Xcode 26 and later build the icon from `AppIcon.icon` in
  each runner, an Icon Composer document with two opaque glass layers, which
  keep the system's rim and shadow without blurring their edges. It uses the
  light colours by default and the dark colours in dark mode; the system adds
  the tinted and clear appearances and Xcode derives the flat icons for
  releases before 26 from it. Icon Composer's `ictool`, inside Xcode, renders
  any appearance for review. Xcode then ignores the asset catalog `AppIcon`
  sets. They keep flat versions for older Xcode, for Flutter's `build ipa`
  checks and for Linux.
- Linux installs the macOS asset catalog PNGs
  ([CMakeLists.txt](../apps/bloat/linux/CMakeLists.txt)).
- Windows uses `app_icon.ico` (PNG entries from 16 to 256 px), which is also
  the installer's icon. Its plate fills the canvas and has no shadow.
- Below 48 px the mark fills more of its plate and its channels widen; below
  24 px the bowls of the "B" are dropped so the two pieces stay distinct.
- [apps/bloat/branding](../apps/bloat/branding) holds full-bleed SVG masters
  for other uses.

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
Pass `--native` to build the fixture with the production multi-window host and
native glass. That mode uses an isolated app identity, restores the previous
foreground app, and rebuilds the normal Debug entry point on exit.

Bloat on macOS uses an AppKit material behind transparent
Flutter chrome: `NSGlassEffectView` on macOS 26 or later, with
`NSVisualEffectView` on older supported macOS versions. The material retains the
existing Flutter controller and file-drop host. Message bodies and inspector
content stay solid; Green, Orange, and reduced-transparency presentation remain
opaque. The system Reduce Transparency and Show Scroll Bars preferences are
read through `desktop_services`; focus styling is scoped to each window.
Windows and Linux retain their existing surfaces and regular-control behavior.
Menu hover/keyboard selection and type-to-select work on all three platforms.
The native titlebar remains standard; full-size content under the traffic lights
is outside the current implementation. Use `tool/test_app_windows.dart --foreground` for
material restoration, auxiliary-window lifecycle, focus, and quit acceptance.

## Cached search and account maintenance

Use the conversation’s Search control or Cmd/Ctrl F to search messages.
The initial scope is the current room, with All rooms and multi-account options.
Search covers all locally stored, decrypted text, including thread history;
there is no message-count, age or total-result cap. Unloaded history and messages
without keys cannot be searched. The SDK maintains an authenticated encrypted
index derived from its protected event store. First-use preparation reports
progress, resumes after interruption, and rebuilds missing derived data.

Choose **Newest first** or **Oldest first** to order the entire index query.
Scrolling near the end fetches the next page of matches. **Refresh results** includes new messages. Edits,
redactions, late decryption and ignore-policy changes invalidate the affected
account's results. In an all-account search, other accounts keep their rows
and continue paging. **Retry search** refreshes the affected accounts.
Results open the original event through SDK context, using locally stored
context while offline. The selected row has a tinted background and a
**Search result** label in rooms, threads and archives. It stays marked while
you read or scroll. Use the × beside the label to clear it, choose another
result, or leave the conversation. Returning to the latest messages also
clears it.
See [search validation](performance.md) for the measured large-history costs.

For a signed-in room, entering a query automatically fetches older history.
The first local matches appear immediately. The SDK pages back to the beginning
of accessible history, and search includes each completed batch. The results
and your scroll position stay in place while it does. When a batch's edits,
redactions or late decryptions invalidate the shown matches, the dialog
refreshes behind them; those rows cannot be opened until the refreshed results
replace them, and a failed refresh removes them. Closing search,
switching scope, or cancelling stops the fetch. The encrypted store retains
completed work for future queries. Read receipts keep their current position.
All-room, all-account and archived queries use locally indexed history.
**Export cached text…** chooses a native Save destination and
streams all locally stored, decrypted room and thread text as text or JSON.
Bounded batches keep memory independent of the export size. The destination is
replaced atomically only after the complete stream succeeds; cancellation or
failure preserves the original file. Attachments, unloaded history and messages
without keys are excluded, and the file labels that scope. Exported files are
unencrypted. Linux uses its native GTK chooser for Save.

Account settings offers display-name, avatar and device-name editing. Fresh
accounts can initialize encryption through the SDK and then set up recovery.
Password confirmation is supported when required by the server; unsupported
authentication stages fail explicitly. Interrupted setup can resume without
resetting an existing account identity. Existing identities still use verification
or recovery. OAuth providers that advertise an HTTPS account-management page
can open that page for password and account administration.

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

`dart run tool/feature_acceptance.dart` exercises the newer profile, setup-resume,
room-safety, discovery and history operations through the public ABI with
disposable loopback accounts. It also covers room creation and permissions,
Space membership links, server-acknowledged notification rules, pins, forwarding
edited encrypted text and an encrypted attachment, typing start and stop,
mentions, emotes and on-demand link previews. The receiving account downloads
the forwarded attachment and checks its bytes.

## Message presentation and room tools

Messages support SDK-generated Markdown and a bounded set of incoming HTML
formatting, including lists, code blocks and click-to-reveal spoilers (**Copy
text** keeps them hidden as `[Spoiler]`; **Copy with spoilers** copies the
whole text). A mention of someone without a name in the room shows the ID it
links, not the caption the sender wrote, so a link to `@alice:elsewhere`
captioned "Alice" cannot pass for the room's Alice. The app
renders native selectable spans; it never executes HTML, applies remote CSS or
loads remote images from formatted message bodies. Web links open explicitly in
the system browser; Matrix links retain in-app routing. A named link shows its
destination after a label that does not already name it: the host for a web
link, the room alias or ID for a Matrix link. The composer provides
Markdown insertion controls. Message content stays on solid surfaces.

Fenced code uses syntax colours, a language picker, horizontal scrolling and a
copy button. Its line-number gutter and toolbar are excluded from selection.
Highlighting runs in cancellable isolates with bounded concurrency, queue,
input length and execution time; oversized or timed-out snippets retain plain
selectable code. Rich panels are capped per message, with additional fences
rendered as ordinary monospace text. The Dart highlighter's license appears in
the app's framework/dependency license list.

Image attachments have a zoom/pan viewer. Supported macOS audio and video
attachments play using the system player from SDK-downloaded bytes held in
memory; no decrypted temporary file or external media reference is used.
Playback is explicitly unavailable on Windows/Linux and for unsupported formats.
Native decoder checks and packaged-app visual/audio acceptance remain distinct.

The room sidebar offers All, Unread, Mentions and Favourites filters. Favourites
use Matrix room tags. **Sort conversations → Recent activity** orders rooms by
the latest SDK event timestamp, including across accounts in the combined list.
Muted conversations are hidden in this sort and available under **Favourites first**.
Bloat remembers the sort choice. The Space rail displays each Space’s avatar
from its owning account, with its initial as a fallback. **Join a room → Browse public rooms** opens discovery;
selected Spaces offer hierarchy browsing beyond already joined rooms. Joins
target immutable room IDs with routing hints. Member actions expose ignore,
kick/ban/unban and role editing according to current SDK/server permissions;
message actions expose reporting and permitted moderator removal. Mutations
retain their originating account and recheck permissions at the native boundary.

An edited message offers **Edit history…** in its menu, and its "(edited)"
marker opens the same list: the original, then each edit by its sender, oldest
first, with times and formatting. Edits come from the server's `m.replace`
relations, joined by those this device stored, so the history still shows
offline; in encrypted rooms each edit decrypts with the room keys. An edit the
timeline would not apply is left out, as the SDK's
`check_validity_of_replacement_events` decides: one by another member, or a
cleartext one of an encrypted message, which a server could add. A time beyond
what Dart can hold shows as the epoch rather than stopping the list.

Inline image previews keep their checked bytes in memory per account, up to
48 MiB, keyed by room, row and content revision, so returning to a conversation
shows them without another download or core call; decoded images are still
released with their rows. A preview load that has not finished after two
minutes shows the load error and **Load preview**. In the core, a media
download holds one of the account's two download slots for at most 150
seconds, including waits outside its HTTP timeout such as a paused token
refresh; before that limit, two stuck downloads left every uncached preview
loading until restart (`downloads_waiting_on_a_paused_refresh_give_their_slots_back`).
`packages/bloat_matrix/tool/preview_stall_probe.dart IMAGE` sends a photo
from a peer on the local fixture and times every preview load.

To message someone from a group conversation, choose **Message NAME** in a
message's menu, or **Message** beside a joined member in the member list.
Both open the existing direct conversation with them or start one
(`startDirectMessage`).

**Settings → Appearance → Compress images before sending** is off by default,
so attachments are sent as the original file. Until the user turns on **Don't
ask again** in the question shown when sending images, or turns off **Ask before
sending images**, the composer asks each time it sends a JPEG, PNG, WebP, HEIC,
HEIF or BMP up to 64 MiB; the answer covers that send, and with Don't ask again
it becomes the setting. Compression happens in the app before the SDK's send
queue: Flutter's decoder scales the image to at most 2048 pixels on the longest
side (applying EXIF rotation), and the pure-Dart `image` package encodes it in
a background isolate as JPEG at quality 85, or PNG if any pixel is transparent.
Re-encoding drops metadata such as location. If compression was requested but
the image cannot be decoded, is animated, or would not get smaller, Bloat asks
before sending the original with its metadata. Cancelling keeps that file
staged. GIF, SVG and files over 64 MiB are sent unchanged.
`image` is pinned to 4.8.0 because 4.11.0 calls an `archive` API
newer than the workspace's `archive` 4.0.9.

**Settings → Appearance → Theme → New custom theme…** saves a theme on this
device, in the appearance preferences (at most 24). A theme stores five opaque
colors: background, panels, text, accent and an optional glow. The rest of the
Glass palette (material, secondary text, borders, shadow, focus ring) is
derived from them in `customThemePalette`, and the brightness follows the
background's luminance. With a glow, the window background is a diagonal
gradient that stays near the background color until the middle of the window
and reaches the glow at the bottom right, like Alpenglow's. A new theme starts
from the theme in use. The editor's picker (`BloatColorPicker`) has a
saturation/brightness square, a hue bar and a hex field, and the editor warns
when text has less than 4.5:1 contrast with the background or panels. Saved
themes that a build cannot read are dropped rather than failing the whole
preferences file, and a chosen theme that is missing falls back to the
built-in palette.

**Settings → Appearance → Show deleted messages** is off by default, as the
Matrix specification expects clients to discard removed content. While it is
on, the patched SDK keeps what a message showed when its removal arrives (its
text, or that of its latest edit) in the encrypted local event store, and the
timeline shows it after "Deleted:". Only messages this device had received
before they were removed can show; one sent and removed while Bloat was closed,
or seen first on another device, arrives already empty. Only an edit the
timeline would apply counts as its latest text. The kept text never reaches
search, exports, notifications or other devices. It is removed with its event,
and turning the setting off erases all of it, including a removal being kept at
that moment. When erasing fails, Settings says on how many accounts, and it is
tried again when the app returns and every five minutes. Signing out erases it
before the store is kept as archived history, and opening an archive erases any
an older version left. The setting reaches each account before its first sync.

`dart tool/test_message_history.dart` (after `bash tool/setup_matrix.sh`)
checks both against a disposable Tuwunel server with real SDK sessions in an
encrypted room: a message edited twice lists three versions, and a removed
edited message shows its latest text to a reader who keeps deleted messages,
not to one who does not, until the setting is turned off. It also records what
the server returns under MSC2815, the unfinished proposal that lets a room
moderator fetch a removed event's original content with
`fi.mau.msc2815.include_unredacted_content=true`. Tuwunel 1.9.4 advertises and
enables it by default (originals kept 60 days): a moderator receives the
original event, which in an encrypted room is still ciphertext, and a member
below the redaction power level receives `M_FORBIDDEN`. Synapse implements it
only with `experimental_features.msc2815_enabled` and otherwise ignores the
parameter. Bloat does not use it.

## Times and time zones

**Settings → Appearance → Time zones → Show times in your time zone**, on by
default, adds a note after a time a message writes with an unambiguous zone:
`UTC`, `GMT`, `Z` or a UTC offset (`16:00 UTC`, `4pm UTC+2`, `16:00-18:00 UTC`,
`2026-12-05T16:00Z`, `2026-12-05T16:00+02:00`). A bare offset counts only in
an ISO date-time joined by `T`; in `2026-12-05 10:00-11:00` it could as well end
a range, so it is not read. Zone abbreviations such as CST or IST are never
read, since they name different offsets in different places; neither are
`12am`/`12pm`, bare hours, or text in code or links. A
candidate that does not read one way only is skipped whole, so part of it is
never converted. The note gives the time in the reader's zone, always, even
when it is the same; its tooltip, or a dialog when tapped, gives UTC and the
offset used. A time without a date gets no date: the note uses the reader's
current offset and says "next day" or "previous day" when the conversion
crosses midnight, and when the reader's zone changes its clocks the tooltip
gives the other result too. A dated time uses the offset at that instant. The
note is not part of the message, so selections and copies leave it out. A
`<time datetime>` element from any client gives its note from its value when
that has a date, a time and a zone (as MSC3160 requires); one without them gets
none, and its text is read as usual. When its text states a different time,
either could be meant, so it gets no note; while a spoiler inside it is hidden,
it gives none from its value. The SDK's timeline sanitizes message
HTML to the specification's list, which lacks `<time>`; Bloat's patched SDK
keeps `<time>` with only its `datetime` attribute.

`/time <date and time> [| message]` sends a time in the sender's zone. The
composer shows what it will send before it is sent. It needs a date (`today`,
`tomorrow`, `yesterday`, `2026-12-05`, `Dec 5 2026`, `5 December 2026`) and a
time (`16:00`, `4pm`, `4:30 p.m.`, `noon`), in either order, or `now` or
`in 2 hours`/`in 1h30m`/`in 3 days`. `UTC`, `GMT` or a `UTC±HH:MM` offset after
the time reads it in that zone; a bare `-06:00` only in a pasted ISO date-time
such as `2026-12-05T16:00-06:00`, since after a time it could end a range.
`today`, `tomorrow` and `yesterday` with a typed zone are refused when that
zone is on another date than the sender. Weekdays alone, dates without a year,
`12am`/`12pm`, `midnight`, zone abbreviations and slashed day-month dates are
refused with the reason, as is a time the sender's clocks skip or show twice on
that date. The preview is read again each minute, as sending reads the clock
then. The
message is `Sat 2026-12-05 16:00 UTC-06:00` (then ` — ` and the text after the
bar) and, in its HTML, a `<time datetime="2026-12-05T16:00-06:00">` element, so
any client can read it and Bloat readers get their own time. The app resolves
the input and the native layer builds the message from the resolved form. An
edit keeps its text, so `/time` typed into one is refused; a message that
already starts with `/time` (sent with `//time`) is edited as text.

**Share my time zone**, off by default, puts this device's IANA zone on each
signed-in account's profile (`m.tz`, MSC4175, in the specification since
v1.16), where anyone who can see the profile can read it, and shows the local
time of people who share theirs in the tooltip on their name. Their zones are
read only when the pointer reaches a name, and kept for an hour. The zone is
shared when an account opens and again when the app returns to the foreground;
after ten minutes the profile is read first, so a zone removed or changed
elsewhere is put back. Writes to one account run one at a time and read the
setting when they run, so a quick on and off ends as the last choice. The zone
put on each account is saved with the preferences before it is written.
Turning the setting off removes it from each account's profile, then or when
the account next opens, retried every five minutes while it fails, and Settings
says how many accounts it is still on; signing out removes it first. Only the
zone Bloat put there is removed: one another client set, or changed to since,
is left alone. The device's zone and
other zones' rules come from `desktop_services`: Foundation on macOS and the
system's TZif files on Linux, where `TZ` may name a zone or a zone file such
as `:/etc/localtime`. A fixed offset (macOS names `TZ=UTC+3` `GMT+0300`) is no
IANA zone and is not shared. Other platforms show the setting as unavailable
until their implementations are tested there.

`dart tool/test_time_zones.dart` (after `bash tool/setup_matrix.sh`) sends a
resolved `/time` with Markdown after the bar between real SDK sessions in an
encrypted room, checks the text and HTML the reader receives and that an
unresolved `/time` is refused, then shares, reads and removes a profile time
zone, recording whether the server keeps the field.

## Room polls

Enter `/poll` in a room or thread to open the poll editor. Confirming the form sends an
[MSC3381](https://github.com/matrix-org/matrix-spec-proposals/blob/main/proposals/3381-polls.md)
poll with 2–20 distinct
answers. It supports one or multiple selections and results hidden until closing.
Polls appear on solid timeline cards within the IRC columns. Members can change
or withdraw votes; creators can close or remove their polls. Existing text drafts
are preserved while the poll form is open. Creating polls inside a thread uses
that thread's SDK timeline owner.

The Rust SDK owns encryption, aggregation, local echoes and the persistent send
queue. Dart receives typed poll snapshots, option counts and the current user's
selection. Open undisclosed polls omit other voters' totals from the bridge.
Votes remain attributable to Matrix accounts; hidden results are a presentation
choice. Queued votes and closures expose retry/cancel controls, and cancelling a
queued closure leaves the poll open. Incoming closures require the creator or
SDK redaction permission and use the earliest valid server timestamp.
The SDK may finish an in-flight cancellation with a server-side redaction;
removing that closure restores the next valid closure or reopens the poll.

The public ABI probe uses disposable loopback accounts and private credential
pipes:

```sh
dart tool/test_matrix_polls.dart
```

The [poll validation record](benchmarks/matrix-polls-macos-arm64-20261108.json)
records test results, native build hashes and runtime coverage limits.

Poll editing and automated closing are not exposed. Interoperability uses the
`org.matrix.msc3381.*` event schema. Totals reflect the responses known to the SDK;
Bloat does not add a separate vote store or a server polling service.

## Toolchains and running

Use the Flutter release in [`.fvmrc`](../.fvmrc), including its bundled Dart SDK,
and the Rust toolchain in [`rust-toolchain.toml`](../rust-toolchain.toml).
On macOS, install Flutter Version Management with `brew install btwld/fvm/fvm`.
From the repository root, `fvm install` sets up the pinned SDK. Use
`fvm flutter` and `fvm dart` for individual commands, or `fvm exec` to run
a script with both tools on its PATH.
Standalone crate checks also have a
[crate toolchain](../packages/bloat_matrix/rust/rust-toolchain.toml).
Source-built artifacts use the toolchains selected by
[`dnix.json`](../packages/bloat_matrix/dnix.json) and the pinned Nix workflow.
SDK dependencies are pinned in the [Cargo manifest](../packages/bloat_matrix/rust/Cargo.toml)
and its lockfile; follow the [native build workflow](native-ffi.md#source-only-dnix)
for reproducible artifacts. Read the pinned files
when installing or updating tools instead of copying version numbers into guides.
Keep Pub, Cargo, flake and native hash lockfiles with the source.

```sh
fvm flutter pub get --enforce-lockfile
bash tool/run.sh -d macos
```

The run helper selects the installed Xcode for the current process on macOS. It
does not change `xcode-select` or the machine's default Rust toolchain. Flutter
build hooks compile, hash-check and bundle the Rust library. Nix is required.
macOS, Windows and Linux each have x86_64 and ARM64 native reference hashes.
Windows OS services and Linux notification/focus services are implemented.
See the platform guides for remaining runtime acceptance, including testing
the macOS app on Intel hardware.
See [source-only build instructions](native-ffi.md) before changing Rust or its
toolchain; missing hashes and mismatches fail the build.

After a Flutter upgrade, Xcode may report that a `FlutterMacOS` header changed
after its Swift module was compiled. Run `fvm flutter clean` from `apps/bloat`
to clear the old build products, then run the usual build again.

Flutter normally requests a universal macOS release. For an Apple Silicon-only
local build, set `FLUTTER_MACOS_ARM64_ONLY=true` in the command's environment.
For Linux dependencies, native service tests and remaining port work, follow
the [Linux guide](linux-support.md). For Windows, follow
the [Windows setup and acceptance guide](windows-support.md), including the
matching Visual Studio C++/ATL toolchain and WSL source-build setup.

The shared macOS Runner scheme runs `tool/finalize_macos_app.sh` after a build.
An incremental Flutter target change can otherwise leave the outer app seal
referencing an older embedded framework signature. The helper verifies every
nested framework before refreshing a stale outer seal, preserves entitlements
and signing identity, and verifies the complete bundle strictly. It refuses to
replace a certificate signature with an ad-hoc signature. Ad-hoc and local
self-signed builds omit a timestamp. This does not
replace source/hash verification of the Matrix native asset or establish a
signed/notarized distribution build.

For local builds that should retain Keychain approval across rebuilds, run
`dart tool/setup_macos_signing.dart` once, then rebuild Bloat. The helper creates
or reuses a non-extractable Code Signing key in OS Keychain, with a self-signed
certificate. It changes no certificate trust settings and exports no private
key. Only the public certificate fingerprint is written to the ignored
`.tools/macos-signing-identity` and
`apps/bloat/macos/Runner/Configs/LocalSigning.xcconfig`. The Xcode include also
covers direct `flutter run`/`flutter build` launches and retains the signer if
the `.tools` cache is cleaned. Conflicting public fingerprints fail clearly.
Setup disables Keychain interaction and fails if the required identity cannot be
accessed. If Keychain is locked, unlock it locally before retrying.
Repository fixture launchers
explicitly retain ad-hoc signing, and normal build restoration uses the configured
identity again.

On the first certificate-signed build, macOS may ask to let `codesign` use
“Bloat Local Development Signing.” Approve that development-key request locally
with **Always Allow**. It is separate from the application's credential vault;
never put the Mac login password into repository tooling or chat.

The signed app's designated requirement binds `dev.slopbot.bloat` to that exact
certificate, so changing app code does not change its Keychain identity. This
avoids rebuild-driven approval changes; it does not bypass a locked Keychain or
other macOS access policies. The new
namespace vault does not import the prototype's earlier per-item records; sign
in again to create the new protected item. Changing the certificate later may
require approval for that one item.
The alpha audit checks the actual certificate and requirement before accepting
the private prototype's existing library-validation exception. Missing or invalid
configured identities fail the build; they do not fall back to ad-hoc signing.
This local certificate is not a Developer ID or notarized distribution identity.
After setup, `dart tool/test_macos_finalizer.dart` validates real certificate
preservation after a plist edit and rejects an ad-hoc downgrade using a
disposable app bundle that is never launched. This explicit test uses the
configured signing key and may trigger its macOS approval prompt.
Apple describes this use of self-signed identities in
[TN2206](https://developer.apple.com/library/archive/technotes/tn2206/).

For fixture conversations without an account or any network access:

```sh
bash tool/run.sh -d macos --dart-define=BLOAT_PREVIEW=true
```

The fixture backend also accepts 1,000 rooms and 100,000 historical messages for
development tests. It generates only the current history page. Preview messages
and drafts exist only in memory.

## Current implementation

- Five desktop themes, a filterable room list, Cmd/Ctrl K room switching,
  room details and selectable messages. Choosing a room from the list or
  switcher focuses the composer with the caret at the end of a restored draft.
- A compact IRC timeline with timestamps and right-aligned names beside message
  bodies. Drag the conversation list, username or inspector divider to resize
  it. The Left and Right arrows move a focused divider eight pixels at a time.
  Double-click or press Home while focused to restore its default width.
  Widths persist across room switches and adapt to narrow windows.
- Right-click highlighted text and choose **Copy selection** to copy the
  same text as ⌘/Ctrl C, including IRC column and row separators. **Copy text**
  copies the message body and keeps hidden spoilers concealed.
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
- Enter and keypad Enter send text and staged files by default. Appearance can
  require ⌘/Ctrl Enter instead.
  Up Arrow in an empty composer edits your last editable message in that room
  or your last reply in that thread. Escape cancels the edit.
  Shift+Enter inserts a newline. Input-method composition is left
  to the text field. Real-account drafts, selected rooms, and sidebar/username
  widths survive restart. Preview state remains in memory.
- Workspace snapshots use AES-256-GCM with a separate HKDF-derived key from the
  account's Keychain-held store secret, and account-bound authentication data.
  Encryption runs off the UI isolate. Writes are serialized, debounced and
  atomically replace the previous snapshot. User quit attempts saves within the
  [native exit deadline](#quit-latency-2026-11-05).
  While the app remains open, failed writes stay visible and retry;
  invalid/corrupt files are preserved.
  Abrupt termination can lose typing that has not reached a committed snapshot.
  Current payload versions, draft/composition/anchor limits and persistence
  admission rules are defined in [workspace.dart](../apps/bloat/lib/core/workspace.dart);
  read-progress capacity is defined in [read_state.dart](../apps/bloat/lib/core/read_state.dart).
  The [encrypted store](../apps/bloat/lib/platform/workspace_store.dart) owns
  key derivation and the on-disk envelope. These files are authoritative for
  numeric limits and format compatibility.
- Password login with homeserver discovery; HTTPS is required except for a
  loopback test server. The resolved homeserver is retained for restoration.
- macOS browser login via `ASWebAuthenticationSession`, using SDK OAuth discovery,
  PKCE/state validation, or legacy SSO when offered. The callback is restricted to
  `dev.slopbot.bloat:/auth/callback`. No browser tokens are logged. OAuth client
  registration metadata has no invented public homepage; servers requiring a
  registered client ID can use the advanced login field. The session is
  private by default (`prefersEphemeralWebBrowserSession`), so the identity
  provider cannot silently reuse the browser's last user; the advanced
  settings can turn that off. Historical
  Keycloak/Synapse checks covered login, cancellation, rotation and expired-token
  restore; delegated MAS and native-host results are also historical. The
  Dart/Tuwunel replacements need separate validation, including Bloat's login UI.
- Account settings includes self-device SAS verification with explicit emoji or
  number comparison, cancellation/mismatch, existing secret-storage key/passphrase
  recovery, and guarded recovery setup on a verified device. There is no automatic
  identity reset. New recovery keys require a saved-key acknowledgement.
- Message menus and the Members list offer **Verify user** for another person.
  Requests identify both the local account and the other person's full Matrix ID;
  incoming requests require explicit acceptance and matching-code confirmation.
  Requests expire after ten minutes, so a pending one shows outside Settings
  too: on desktop as a **Review verification requests** button in the sidebar
  for each signed-in account that has one, and on phones as a row above the
  Chats list. Each opens that account's settings. While no Bloat window is
  focused, a desktop account with notifications on also gets one card saying
  that a verification request is waiting. It never names the requester or a
  device; with several accounts and previews on, its title names the
  receiving account, as message cards do. A newer request replaces it, a
  click opens the account's settings and the card is withdrawn once none is
  pending. Phones get no system alert: they receive requests only while Bloat
  runs, and in the foreground the row shows them.
  The local device and its signing keys must be ready first. Click a message's
  warning icon for its security explanation and verification/account actions.
  Verifying an identity does not by itself prove the original source of restored
  or forwarded encryption keys. The SDK can also retain the earlier trust status
  of existing message keys, so some warnings remain after verification.
  `dart tool/test_user_verification.dart` exercises the public native API with
  disposable signed accounts, rejection, mismatch cancellation, successful
  two-user SAS, fresh-session message trust and backup-only restored-history
  provenance. It does not access Keychain.
- Encrypted sending requires a verified device. Recover existing keys, verify
  with another device, or set up recovery in Account settings. The SDK shares
  new room keys only with devices signed by their owner's cross-signing identity;
  recipients without that identity cannot receive them. Message warnings report
  the SDK's authenticity status independently of the room's encryption setting.
  A sender whose identity this account has never verified gets no inline
  warning. Right-click the message and choose **Message security…** to inspect it.
  A previously verified identity change, unsigned or unknown device, sender
  mismatch, uncertain key source, or cleartext in an encrypted room still warns.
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
- A failed send blocks later sends across the room and its threads. Open
  **Review** above the composer or **Failed sends** in room details to see
  the reason and browse waiting sends in pages of 50. Cancel duplicates
  before retrying or discarding the failure. The SDK sends waiting items
  automatically once the queue resumes. If another pane changes the queue,
  Bloat refreshes the review and asks you to confirm again.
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
  a hidden animated Material button in every row. Optional desktop hover
  buttons run the same actions as their menu items, are built only for the row
  under the pointer, and pause reads only for React and Forward, which open UI
  over the conversation.
- Reply/edit composition is scoped per room. Editing preserves the ordinary
  draft, Escape restores it, and enqueue completion cannot clear newer typing or
  a newer target. SDK edits retain reply relations and local-echo identity. Queued
  operations are durable. Unsent edit/reply composition and ordinary drafts are
  persisted in the encrypted workspace. Restored composition previews grant no
  permission to send: the target must first match a fresh SDK timeline event or
  transaction. See [composition_restore_test.dart](../apps/bloat/test/composition_restore_test.dart)
  for the restoration and target-validation regressions.
  Opening message menus/dialogs obscures the read tracker until they close.
- Timeline subscriptions have generation IDs and sequences. Dart discards stale
  room updates; Rust cancels the previous timeline and rejects late opens from
  older generations.
- Account settings let you choose all messages or mentions and keywords for
  each combination of encrypted or unencrypted rooms and two-person or group conversations. Room
  details offer an explicit override, including mute and return to the account
  default. Personal keywords use the homeserver's Matrix push rules.
- Typing indicators have separate account controls for sending and displaying
  status. Sending starts disabled. The main and thread composers share one
  room-scoped typing notice. Typing stops on send, blur or inactivity.
- **Share online status** in an account's Privacy settings is off by default.
  Off, every sync tells the server the account is offline, so people who share
  a room see neither an online state nor a last-active time from Bloat; on,
  syncs mark it online while Bloat is open. Each change is also sent at once.
  Servers with presence disabled ignore both. `dart tool/test_presence.dart`
  (after `bash tool/setup_matrix.sh`) checks on a local Tuwunel server, once a
  plain client has shown that it keeps presence, that a syncing Bloat session
  reads as offline and its last-active time is not refreshed.
- The composer supports member mentions, permission-checked `@room`,
  `/me`, `/dm`, `/invite`, `/join`, `/topic` and `/poll`. Use `/slap <name>` for
  the IRC large-trout emote. A leading `//` sends a literal
  slash. Code spans, code blocks, block quotes and link labels are excluded
  when extracting mentions. Typing a slash lists the account's commands with
  their arguments and descriptions; arrows choose one, and Tab or Enter
  completes it rather than sending, while Escape hides the list. After `/slap`
  or `/dm`, a name typed without an @ suggests room members, never `@room`.
  In a reply, `/me`, `/slap` and `/time` send as the reply; `/invite`, `/join`,
  `/topic` and `/dm` do not run there, and the composer says so before sending
  rather than posting the text as a reply. `//` still sends a literal slash.
- On macOS, the system spell checker checks the message field through
  `desktop_services`, with your spelling languages and dictionary. Misspelled
  words get a red dotted underline, except Markdown code and the word at the
  cursor, as in AppKit. Right-click one for up to five corrections, **Ignore
  Spelling** until Bloat quits, or **Learn Spelling**, which adds it to the
  macOS dictionary. Corrections are found only for the clicked word, because
  each takes several milliseconds. iOS and Android use Flutter's platform
  checker; Windows and Linux fields are not checked yet. Runtime check:
  `FLUTTER_XCODE_BLOAT_MULTI_WINDOW=NO flutter test integration_test/macos_spelling_test.dart -d macos`
  passed on macOS 27.2.1 on 2 December 2026 in the sandboxed debug build. It
  ignores words for that run only and never learns one.
- `/me` and `/slap` send Matrix actions (`m.emote`). The timeline shows an
  action as IRC does: `*` in the name column and the sender's name starting
  the message, so Alice's `/slap River` reads `* Alice slaps River around a
  bit with a large trout`. Quoted actions, a thread's action root and action
  notifications read the same way.
  Incoming messages that match the account's highlight rules carry an @ beside
  the sender. Click a room’s @ badge or choose **Mentions and highlights** in
  its context menu to open a matching message or thread reply. The list covers
  read and unread highlights. **Search older messages** pages through room history
  when the event is outside the cache.
- Right-click a room or open its ellipsis for read status, favourites,
  notifications, invitations, sharing, details and leaving. Shift+F10 opens the
  same menu from a focused row. Actions target the room’s account.
- Each active account checks its encrypted search index as soon as room sync starts.
  Committed event-cache writes wake the indexer. A 150 ms window groups a burst
  of messages into one pass. It processes up to 1,024 changes per batch and
  yields for 100 ms between backlog batches. A 30-second idle check also picks
  up changes from another process or newly known rooms. The account footer
  shows a spinner for a multi-batch backlog or a batch taking over 500 ms.
  Its tooltip explains that searches can take longer. A failed pass shows a
  retry indicator and retries after five seconds. Searches still check the
  outbox before opening a result snapshot.
- Use the message menu to forward the current text or attachment to another
  joined room on the same account, or to pin the event. Room details list
  pinned messages and open them in context. An external HTTP or HTTPS link
  offers an inline text preview when the homeserver provides a title or
  description. Loading a preview sends the selected URL to the homeserver.
- Room creation supports public and private rooms, encryption, local aliases
  and Spaces. Use the selected Space's management menu to add or remove rooms
  and invite people. Room details expose join and history rules and the power
  levels required for messaging, moderation and individual room settings.
- The bridge sends complete snapshots of at most 500 visible messages. Flutter
  builds only visible rows, and the decoded-image cache is capped at 64 MiB.
- Desktop notifications start enabled for new accounts. On a new Mac, Bloat
  requests permission after sign-in. Existing disabled accounts stay disabled.
  In **Settings → Accounts → Desktop notifications**, **Request notification
  permission** retries an unanswered request and **Open notification settings**
  opens the OS controls after denial.
- Native macOS Notification Center integration includes OS permission
  status/settings, private previews by default, optional sounds, highlights-only
  alerts, and Dock unread counts. The SDK supplies push-rule-filtered events;
  Bloat suppresses own messages, first-sync history, old reconnect events, and
  the focused conversation at its visible live end. Events are deduplicated and
  bursts coalesce to the latest notification per conversation. Bloat delivers
  after 350 ms of quiet or two seconds from the first eligible event, whichever
  comes first. Delivery still rechecks focus and read state. Thread replies
  retain separate alerts from the main room. The Dock badge adds notifying
  replies from each thread to notifying main-room messages. Highlights-only
  accounts count highlights in both places. A displayed thread at its live end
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
- A joined room's context menu offers Mute or Unmute using Matrix's synced
  notification settings. The action stays unavailable until its current mode
  is known. A confirmed mute clears queued and delivered alerts for the room
  and its threads and excludes the room from the Dock notification count.
  Messages, sidebar unread counts and read progress remain available. Unmuting
  does not replay suppressed alerts. Settings failures keep the confirmed
  state and can be retried; a pending request does not block typing, sending
  or user-initiated quit.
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
in OS credential storage. Local search can open that device’s cached history
after sign-out. Downloaded-media controls are available in Storage; a separate interface for removing archived account/crypto data is still required. An error restoring an account
preserves local data and offers retry instead of silently creating a new device.

## Local checks

The aggregate entrypoint is `bash tool/check.sh --headless`, described
in [Repository workflow](#repository-workflow). Use each run's output for its
actual suite size and outcome.

Additional suites have separate entry points and host requirements.

| Check | Host and entry point |
| --- | --- |
| Installer transactions | Windows PowerShell 5.1, run by `dart tool/validate_windows.dart` or `dart tool/test_windows_install.dart`; macOS or Linux with `pwsh` runs the same command, which is not equivalent (see the [Windows guide](windows-support.md#source-only-build-and-local-checks)) |
| Encrypted roundtrip, restart and read receipts | macOS or Linux, `bash tool/test_matrix.sh core` |
| Media queue recovery after a storage write failure | macOS or Linux with `sqlite3`, `dart tool/test_matrix_enqueue_failure.dart` |
| Linux desktop and locked credential store | Linux desktop session, follow the [Linux acceptance instructions](linux-support.md) |
| Runner tests and conversation integration | Mac with an iOS simulator, use the [iOS test commands](ios.md) |
| Desktop preview capture | From `apps/bloat`, run `flutter test test/desktop_shell_test.dart --dart-define=BLOAT_CAPTURE_PREVIEW=true` |

Historical suite counts and earlier ABI checks are preserved in the
checkpoint archive (`docs/history/development-checkpoints-20261106.md` at `3978249`).

Storage tests cover restoring a saved Keychain session and decrypting a fixed
workspace ciphertext produced independently with Swift CryptoKit. The native
lock records `libbloat_core.dylib` and requires an independent source build.

```sh
flutter analyze
(cd apps/bloat && flutter test)
(cd packages/bloat_matrix && dart test)
cargo fmt --manifest-path packages/bloat_matrix/rust/Cargo.toml -p bloat_core -- --check
cargo clippy --manifest-path packages/bloat_matrix/rust/Cargo.toml --locked --all-targets -- -D warnings
cargo test --manifest-path packages/bloat_matrix/rust/Cargo.toml --locked
```

For side-by-side Xcode installations, set `DEVELOPER_DIR` in the shell running
the launcher, native builds and integration fixtures. Use the path to the
Xcode build pinned in [dnix.json](../packages/bloat_matrix/dnix.json).
For example, if the bundle is named `Xcode-27.2-27B52.app`, run the following
without changing the system-wide Xcode selection.

```sh
export DEVELOPER_DIR=/Applications/Xcode-27.2-27B52.app/Contents/Developer
xcodebuild -version
(cd apps/bloat && FLUTTER_XCODE_BLOAT_MULTI_WINDOW=NO flutter test integration_test/bridge_smoke_test.dart -d macos)
(cd apps/bloat && flutter build macos --debug)
```

The `NO` override gives older `runApp` integration fixtures an implicit view.
Repository launch tools apply it automatically to these fixtures and restore
the normal application's multi-window startup afterward. Do not export the
override for normal app launches.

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
cache and bounded inline image previews. Native macOS pick/paste/drop/save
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

These commands need a macOS or Linux host with Nix. They do not run on Windows:
the homeserver build needs a host `nix`, and the owned fixtures require Unix
sockets and private credential pipes.

The helper prepares source-built Tuwunel through
[`tool/setup_tuwunel.dart`](../tool/setup_tuwunel.dart), with verified source and a locked Cargo build.
It starts only disposable loopback fixtures; it is not a server deployment
recommendation. Historical Synapse-based measurements below retain their
original scope and do not validate this replacement server automatically.

The default suite runs the encrypted-crypto/action probe and every case registered in `coreProcessCases`. The `desktop` suite provisions its own server/trusted clients,
drives the real macOS application against them, runs native bridge probes, and
rebuilds the normal application after the test harness, including test failures.
On Linux it drives the real Linux application the same way, inside
`tool/linux_private_session.dart`, so sign-in credentials reach only a disposable
keyring on a private bus; it records the two thread capture points without
taking screenshots and needs no rebuild afterwards. The `all` suite also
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

`dart tool/test_notification_relations.dart` exercises notification routing
before decryption through the hash-verified public Dart ABI. A fresh unsigned
receiver watches real SDK-encrypted main-room and thread messages while the
sender's identity-based policy withholds its room keys. The fixture checks the
server's ciphertext and outer relation, then verifies null notification previews,
the exact thread root (or main-room target), and missing-key timeline rows for
those same event IDs. It uses disposable loopback accounts and private pipes;
the run is headless and does not access Keychain or display OS notifications.
The [2026-11-06 validation record](benchmarks/encrypted-notification-relations-macos-arm64-20261106.json)
also covers visible-conversation suppression and separate main/thread alert buckets.

`dart tool/test_room_notifications.dart` exercises Mute/Unmute through the
hash-verified public Dart ABI and disposable encrypted accounts. It checks
confirmed changes, settings sync between sessions, restoration, muted message
delivery, notification resumption without replay, and offline retry. A request
fence verifies that a pending settings change cannot block message enqueue;
the peer must receive the queued message after reconnecting. Timeline views
must reject account notification changes. The run is headless and uses private
pipes, without Keychain access or OS notification delivery. The
[mute validation record](benchmarks/room-mute-macos-arm64-20261107.json) records
the builds, regression results and coverage limits.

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
a rejected removal. Two encrypted clients verify that cancelling a waiting
message from a stale review cannot discard a new blocker or deliver the message
behind it. A forced-kill case restores a queued edit and proves that a
cancelled send stays cancelled after reopening the same encrypted store.

The desktop test uses the isolated `dev.slopbot.bloat.matrix-fixture` bundle,
private `bloat.integration.<run>` Keychain namespaces and its own sandboxed
Application Support directory. After a killed run, the host removes the two
disposable Keychain scopes for that run without reading credentials. It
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

Like the probe above, this server needs a macOS or Linux host with Nix and
does not run on Windows.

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
refuses to overwrite an identity whose private keys are unavailable. On Linux,
`serve`, `password` and `recovery-key` stop with an error when the Secret
Service is locked or unavailable, including after a dismissed unlock prompt; a
credential is created only when a search confirms that none is stored.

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

## Disposable MatrixRTC backend

[`rtc_fixture.dart`](../tool/rtc_fixture.dart) starts a call backend for tests:
a disposable Tuwunel fixture, a LiveKit SFU and the MatrixRTC authorization
service (lk-jwt-service), from the nixpkgs pinned through dnix
(LiveKit 1.13.10, lk-jwt-service 0.9.0, `lk` 2.18.8). `LocalRtcStack.start()`
returns once all three answer; `stop()` ends them and deletes the run directory.
Each run has a random LiveKit API key and secret in a 0600 file there.

Every listener binds 127.0.0.1: the SFU uses one loopback UDP port and no
ICE/TCP, which LiveKit would bind on all interfaces. The homeserver advertises
the authorization service as a `livekit` transport through MSC4143's
`rtc/transports` endpoint and `org.matrix.msc4143.rtc_foci` in its client
well-known.

The authorization service validates OpenID tokens with an `https` request to
`/_matrix/federation/v1/openid/userinfo` on the token's server name. Tuwunel
serves that endpoint with federation disabled. The fixture's server name is
therefore `127.0.0.1:<port>`, the port of a Dart TLS front that forwards only
that path. On macOS the service's verifier trusts only the OS store, so the
fixture sets `LIVEKIT_INSECURE_SKIP_VERIFY_TLS` rather than changing Keychain
trust. Proxy variables point every non-loopback request at a closed port.

```sh
dart test tool/test_rtc_fixture.dart
```

The check runs headless in about ten seconds. Two users exchange OpenID tokens
for LiveKit grants, and the SFU admits both, as `lk` and the server API confirm.
The SFU rejects a grant with a bad signature, and the service rejects a forged
or unknown token. Tuwunel 1.9.4 does not implement MSC4140 delayed events. It
ignores `org.matrix.msc4140.delay` and applies the state event immediately, so
clients must check `unstable_features` before relying on a delayed leave.
Tuwunel also lacks the homeserver-proxied MSC4195 endpoints. The authorization
service therefore runs in its deprecated standalone mode, and clients call it
directly: `/sfu/get` for state-event memberships, as Bloat sends them, or
`/get_token` for MSC4143 sticky-event memberships.

### Native call tests

```sh
dart tool/run_native_call_tests.dart
dart tool/run_native_call_tests.dart --ios-simulator SIMULATOR_UDID
```

This starts the backend above, registers twelve disposable accounts and runs the
ignored `calls_fixture_` tests in `bloat_core`, passing the password on the
test's standard input. Two Bloat devices join a room call, get grants for the
same LiveKit room under their `@user:server:DEVICE` identities, see each other
as Bloat participants and exchange Olm-encrypted media keys; when one leaves,
the other sees the call empty and replaces its key. On Apple hosts a second
pair also connects to the SFU: a tone one device sends stays silent at the
other until the sender's MatrixRTC key is applied, then arrives decrypted. A
third test joins matrix-js-sdk (the library Element Call uses, driven through
`tool/matrix_js_client.mjs`; set it up with `dart tool/setup_matrix_interop.dart`)
to the same call: each side sees the other's membership and decrypts the
other's key, and Bloat sees the call empty when matrix-js-sdk leaves. Media is
synthetic: no test opens the microphone, camera or screen, so nothing prompts.
The Apple tests need the source-built WebRTC recorded in
`packages/bloat_matrix/rust/webrtc-libraries.toml`; see
[Native build and ABI](native-ffi.md).

With `--ios-simulator`, the same tests are built for the iOS simulator, into
`.tools/call-tests-ios-sim-target` with line tables only, and run in that
booted simulator with `simctl spawn`; the simulator shares this Mac's loopback
network. The matrix-js-sdk test stays on macOS, since its Node client is a
macOS program. Use a simulator of your own: other work may be using the
booted ones.

## Remaining milestone 0 work

This heading is retained for existing links. The
original backlog checkpoint (`docs/history/development-checkpoints-20261106.md` at `3978249`)
records the earlier implementation stage and OS observations; it is not the
current work queue. Use the following maintained references for validation scope:

- [Performance results](performance.md) identify the measured workloads and
  their limits; a successful run does not establish results for new workloads.
- [Notification acceptance](macos-notification-acceptance.md) and
  [quit validation](#quit-latency-2026-11-05) distinguish actual OS observations
  from headless checks and record unverified or deferred cases.
- [Real Matrix fixtures](#real-encrypted-matrix-probe) and
  [provider compatibility](#local-sync-and-federation-compatibility) describe the
  maintained test entrypoints. Historical results apply to their recorded
  server/topology and do not validate a replacement automatically.

Use the [implementation plan](implementation-plan.md) for design and acceptance
criteria. Changes to sync ownership, history caching or supported platforms
need their own validation; the [native workflow](native-ffi.md#source-only-dnix)
defines artifact requirements.

## Shared desktop services

`packages/desktop_services` owns reusable OS mechanics and has no Matrix, Glass
or Rust dependency. Bloat keeps policy/preferences, SDK credentials and account
meaning. Read the [package contract](../packages/desktop_services/README.md) and
[historical extraction assessment](desktop-services-assessment.md).

`bash tool/test_desktop_native.sh` runs Swift state/race checks.
`bash tool/test_desktop_engines.sh` runs two actual windowless Flutter engines
and verifies ownership, stream completion and pending-reply cancellation. Add
`--release` to exercise Release signing and runtime policy; the wrapper forwards
that selection, and the runner creates its local lock directory on first use.
`bash tool/test_matrix.sh smoke` runs the six read-only native/FFI checks without
provisioning Matrix accounts. The full `desktop` suite also exercises encrypted
chat and media. Both run on macOS and Linux only; the wrapper prepares the
homeserver with a host `nix` first and targets the macOS or Linux application.
Widget tests continue to use injected adapters.

`bash tool/test_notification_lifecycle.sh` provisions an isolated, private app
identity and tests actual OS Quit and notification-driven cold launch. Configuration
and credentials stay in Keychain. UI notification fixtures require an unlocked
Mac; they temporarily keep it awake, restore Focus/authorization/preferences,
clean up their private state and restore the normal Debug target. Profiling
helpers now restore both Profile and Debug products so a development benchmark
entrypoint is not left launchable from the Dock.

## Event navigation and real provider validation (2026-10-30)

Use **Open message link…** in the compose menu or **⌘/Ctrl L** to open a Matrix
message URL.

Notification clicks reveal the message in the live room or thread so later
messages continue to appear. An older notification offers **View in history**
while the conversation stays live. Message links and reply quotes use SDK
event-focused contexts. They preserve the live room's composition and position.
Read coverage resumes after positioning settles. Opening a link does not join its room.
The maintained historical-navigation regression is:

```sh
dart test tool/matrix_process_tests.dart --name HistoricalNavigationTests
```

Authentication fixtures use the topology described in
[Dart-only tooling](#dart-only-tooling-migration-2026-11-03). Useful entrypoints:

```sh
BLOAT_TEST_JAVA_HOME=/path/to/jdk dart test tool/test_browser_auth.dart
bash tool/test_delegated_auth.sh
bash tool/test_native_browser.sh
dart tool/test_oauth_manual_abi.dart
dart tool/test_media_transport.dart
bash tool/test_matrix_conditions.sh
```

Browser/native-host checks require their stated OS permissions and are separate
from headless Dart/native API checks. The HTTPS fixtures use disposable trust
roots scoped to loopback clients; they do not change OS trust. See
[native transport policy](native-ffi.md) for the implementation contract.
The historical provider and navigation record (`docs/history/development-checkpoints-20261106.md` at `3978249`)
preserves the earlier Synapse/Keycloak/MAS results and their limitations.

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

Shared media pages SDK-decrypted server history. Valid items remain usable when
a candidate exceeds revision bounds; the gallery reports skipped items instead
of presenting unchecked older content. Network failures retain the existing
page and allow retry. The SDK owns key recovery, edit validation, file checks
and encrypted media storage. See the [native media contract](native-ffi.md)
and [attachment guide](encrypted-attachments.md).

`dart tool/test_media_history.dart` exercises historical media with concurrent
live chat/search and redaction. `dart tool/test_matrix_threads.dart` covers
thread history, unread reconciliation, durable queues and cancellation.
The historical reliability checkpoint (`docs/history/development-checkpoints-20261106.md` at `3978249`)
retains original measurements, failures and retry qualifications.

## Inspector navigation and thread completion

The conversation sidebar’s **Unread threads** shortcut lists unread threads
across accounts and Spaces, with mentions first. Each room with unread threads
also has a thread button. It opens a single unread thread directly or lists
that room’s unread threads when there are several. The list uses the SDK’s
persisted thread receipts and updates as they sync.

Only replies are unread in a thread. Its first message belongs to the room's
timeline, where reading it counts, so viewing it in the thread pane sends no
thread receipt; Synapse refuses one on a message that has no replies yet. A
thread opened with **Reply in thread** and left without replying is therefore
never unread. A saved thread position on a first message, left by an older
version, is dropped when Bloat opens, and a thread saved as unread with no
stored reply is not listed.

Switching back to a room restores its thread list or its open thread. Bloat
keeps one active side timeline per account and uses the saved scroll anchor
when reopening a thread. The thread directory’s **Sort threads** menu offers
**Recent activity** and **Creation date**, newest first. Each account saves its
sort choice. Creation-date ordering includes older server pages and uses the
original message’s timestamp.

A thread opens with its stored replies and pages back automatically until its
window is full; a page already loading, such as a scroll prefetch, makes the
fill wait rather than stop. Each history request in a thread keeps paging until
about 40 more replies are visible or the thread's start is reached, within 40
SDK steps: the SDK takes one step per request, one stored chunk or one server
page of the thread's relations, which is often mostly reactions and edits. It
stops if the thread is closed meanwhile. **Load earlier messages** shows a
spinner while it works. The patched SDK stores a thread's replies from
consecutive syncs as one continuous history rather than a gap before each
sync batch, so a thread followed live opens complete from storage. See the
[navigation profile](performance.md#navigation-on-a-busy-account-2026-12-03).

**Settings → Experimental → Thread names** lets the thread’s author, or a
moderator with enough power, name a thread with the pencil button in the thread
pane. A name is a `moe.crafty.matrix.thread_name` event related to the thread
root (MSC4558), sent through the SDK’s queue and encrypted in encrypted rooms.
Name events never appear as messages in the conversation, including your own.
The queue’s copy of a name you send has no raw event, and the SDK never
replaces it: its default filter drops the server’s copy of a custom event
type. Bloat recognises that copy by its type and hides it.

While the SDK opens a room or thread timeline, the chat can display its last
message window from RAM. The cached view uses the saved reading position and
does not issue receipts or message actions. Live SDK snapshots replace it.
The SDK keeps only the latest events of a room nobody has open, so reopening a
room or thread pages back, from local storage where it can, until it shows as
many messages as the cached window did, within the 500-message window. The
cached view stays up meanwhile: a thread until its first reply arrives, a room
until it is back to the cached count, its refill ends or a second passes, so a
room never shrinks to its latest few events and then grows back in view.
Leaving during that wait keeps the cached window. A room that opens empty
pages back to its first message. These refills and
scroll-driven prefetch page past a bounded number of pages that add no visible
message, such as memberships or reactions folded into shown messages, before
leaving Load history to the reader.

Settings → Appearance → Memory sets the shared conversation cache budget, from
Off to 5 GiB. The default is 1 GiB of estimated retained message data across
accounts. The cache grows on demand, evicts the least recently viewed windows
first, and releases snapshots on memory pressure. Setting the limit to Off
clears it immediately. The same setting decides how many rooms keep their live
SDK timeline loaded: one per 100 MiB, at most 50, split across signed-in
accounts with at least three each. A retained timeline returns at once with its
paged-in history; a room with 500 encrypted messages measured a few MiB. The
setting's tooltip explains both to the reader.
Each signed-in session has its own keys, and room removal and account teardown
discard their entries. Decoded media and the SDK’s disk store are separate.

Threads opens the overview; All threads returns there; Close closes the
inspector. Selecting the same thread preserves its context, position and draft.
Message links reveal the appropriate room/thread; narrow layouts uncover the
destination while retaining the hidden conversation's state. Hidden pages do
not claim read exposure. Both room and thread composers support SDK-backed
attachments. Shared media uses the history workflow described above.

Run `dart tool/test_matrix_threads.dart` for the public-ABI thread workflow.
The original inspector checkpoint (`docs/history/development-checkpoints-20261106.md` at `3978249`)
describes the earlier implementation and acceptance scope, including the
then-loaded-history-only gallery that was replaced by server-history paging.

## Thread overview sidebar and neutral message paint

The historical sidebar checkpoint (`docs/history/development-checkpoints-20261106.md` at `3978249`)
preserves the original interaction changes, regressions, screenshots and
validation. Current architecture and UI policy are described in
[Workspace layout](#workspace-layout) and [Current implementation](#current-implementation).

## Cupertino cleanup and concurrent threads

The historical concurrent-thread checkpoint (`docs/history/development-checkpoints-20261106.md` at `3978249`)
records the initial side-pane implementation and its validation. Its statement
that thread attachments remained future work applies to that earlier revision;
current room and thread attachment behavior is in the
[attachment guide](encrypted-attachments.md).

## Daily settings, restored compositions, Spaces and threads

The maintained interoperability/browser entrypoints are:

```sh
dart tool/setup_matrix_interop.dart
dart tool/test_matrix_interop.dart
BLOAT_INTEROP_DART=1 dart tool/test_matrix_interop.dart
dart tool/test_bloat_browser.dart
```

The browser fixture uses its own app identity and Keychain namespace. See
[current fixture topology](#dart-only-tooling-migration-2026-11-03) before
interpreting historical provider results. The
original settings and composition checkpoint (`docs/history/development-checkpoints-20261106.md` at `3978249`)
preserves the older test counts, native hashes and UI measurements.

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
 Full Matrix user IDs and rich mention links open the linked user’s profile.
 Room and event links open in the current account. For an unjoined room, Bloat
 offers to open it under another signed-in account that belongs to it, or to
 join using the routing servers carried by the link.

 Sending uses explicit SDK `m.mentions`. Bloat includes a room mention only when
 the sender has the room's notification power level.

The compose menu creates rooms and Spaces with a name and optional topic. Rooms
 default to private and encrypted. The creator can choose public visibility, a
 local alias or an unencrypted room. People can be invited afterward from room
 settings. Failed requests retain their inputs and prompt the creator to check
 the room list before retrying. Names and topics save separately.

## Local sync and federation compatibility

### Independent Dendrite implementation

The private loopback fixture also source-builds **Dendrite** using
[`tool/setup_dendrite.dart`](../tool/setup_dendrite.dart), which owns its exact
module version and checksums. Dependencies
use the Go registry/checksum service with no VCS fallback, and cached binaries
are checked against a local source-build receipt. Go is test tooling only, not
a Bloat dependency. Federation, telemetry, tracing and metrics are disabled;
all HTTP listeners bind to IPv4 loopback and stores are disposable/private.
Each build receipt records the actual Go compiler and output hashes.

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

The historical compatibility record (`docs/history/development-checkpoints-20261106.md` at `3978249`)
preserves the Synapse sync/federation results, older native hashes and physical
sleep/wake limitations. Those results do not certify the replacement Tuwunel
topology or authorize changing the SDK sync owner.

Current entrypoints are `dart tool/test_sync_compatibility.dart` and
`dart tool/test_matrix_federation.dart`; prepare the verified federation fixture with
`dart tool/setup_tuwunel.dart --federation`. Physical sleep acceptance remains
`dart tool/test_macos_sleep.dart` and requires an actual OS sleep/wake transition.
See [remaining work](#remaining-milestone-0-work) and the
[notification acceptance record](macos-notification-acceptance.md) for explicitly
unverified or deferred OS cases.
