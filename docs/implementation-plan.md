# Bloat implementation plan

This document preserves the original plan from 2026-10-28 and dated execution
records added during implementation. Use its ownership boundaries, product
requirements and acceptance criteria as design guidance. Milestone status and
sections named “Next” or “First implementation tasks” are planning snapshots;
they are not the current work queue.

Use the [documentation guide](README.md) to find current workflows and reference
contracts, and the [development guide](development.md) for current behavior,
checks and limitations. Version numbers, test counts and machine observations
in dated records retain the scope of those runs. Later recorded decisions can
supersede earlier policy, including the quit phases below.

Useful entry points within this record:

- [Product requirements](#product-requirements) and [release scope](#release-scope).
- [Architecture and ownership](#proposed-architecture).
- [Performance targets](#performance-targets) and [validation strategy](#validation-strategy).
- [Repository layout](#repository-layout).

## Dart tooling migration (2026-11-03)

The user requires Dart-only project tooling. Do not execute Python, create a
Python virtual environment, or invoke retired Synapse/Python fixtures. Current
entrypoints use `dart tool/<name>.dart`; shell launchers dispatch to Dart.
`bash tool/check_tools.sh` and direct tooling test mains provide the headless
checks. Its first validation is recorded in
[`dart-tooling-migration-macos-arm64-20261103.json`](benchmarks/dart-tooling-migration-macos-arm64-20261103.json);
the independent recheck below records subsequent findings. Historical pass
counts and benchmark JSON keep their original scope.

The primary fixture is source-built Rust Tuwunel 1.9.4. Setup resolves the pinned
Nix source, verifies its source hash, builds the source's locked Cargo graph and
records a private source/binary receipt. Auth uses Tuwunel's issuer with Keycloak
or MAS upstream. The former direct MAS/Synapse topology is retired. The Dart
fixture binds a private Unix socket and an owned loopback gateway, and checks
owned-server readiness before account provisioning. This tooling work changes
no application ABI, native source inputs or native hash lock.

```sh
dart tool/setup_tuwunel.dart
bash tool/check_tools.sh
dart tool/test_desktop_acceptance.dart
dart tool/test_fixture_credentials.dart
dart tool/test_matrix_fixture.dart
```

These commands do not authorize GUI, Keychain, browser, alert, lock/sleep or
production-account acceptance. Run those only as separately authorized work.
See the [migration contracts](development.md#dart-only-tooling-migration-2026-11-03)
for fixture privacy and the distinction between ported code and runtime evidence.

### Follow-up fixes after source and runtime double-checks (2026-11-03)

Three further confirmed gaps are addressed without changing ABI 14:

* The production SDK SQLite media cache now keys remote entries by the complete
  media source as well as format. Changed encrypted-file keys, IVs or hashes
  cannot retrieve another source's plaintext. The patch preserves URI-wide
  removal, encrypted storage, retention and queued-upload replacement. Legacy
  remote downloads are fetched again once; local unsent uploads retain their
  original keys. Bloat does not use the unmodified SDK memory store.
* Quit preparation drains workspace-changing operations across both panes,
  including queue intake and draft cleanup. Read producers and room/timeline
  streams pause; after secure session preparation a second drain and final
  checked save run with workspace publication frozen. A late read response
  remains durably pending for replay. Failure keeps quit retryable and resumes
  producers; discarding unsaved changes is explicit.
* Worker, security-probe and independent JavaScript-client deadlines now cover
  queued work, stdin writes and replies. Timeout terminates the child and
  prevents further requests. Close has its own deadline, independent of any
  earlier blocked request. Regression tests use actual blocked process pipes.

The final `bash tool/check.sh --headless` exits successfully: **356 app**, **14
Matrix-package**, **8 plugin**, **77 Glass**, **10 showcase**, **119 tooling**,
**38 core Rust**, **166 SDK-common**, **18 eyeball**, **30 SQLite media-store**,
**91 SDK event-cache** and **363 SDK UI** tests pass, together with analysis,
formatting, Clippy, headless Swift gates and five SDK patch reconstructions.
The real encrypted round trip and **19 process cases** pass, as do public-ABI
thread/cancellation/isolate tests, independent-client crypto/SAS, historical
media and **six encrypted-media revision groups**. Two pinned source builds
match release `ee9cb58bd8a9`; the final normal-hook cache matches that lock.

The [validation record](benchmarks/review-findings-fixes-macos-arm64-20261103.json)
contains commands, source hashes, initial test corrections and limits. Physical
GUI, OS-vault and accessibility acceptance remain separate; this run does not
claim a newly audited release app bundle or a full authentication-provider rerun.

### Device-removal attempt ownership (2026-11-05)

Device removal no longer caches authentication challenges for five minutes.
Each confirmed action starts a fresh SDK request. A password challenge belongs
to one opaque attempt while its dialog is open, and the password submission
consumes it before validation or network work. Success, failure, cancellation
and panel disposal release the attempt. Failed-password retries start fresh.
Parent-session disposal invalidates owned attempts, and late replies after
panel teardown are released without opening a password prompt.

ABI 17 returns an optional owned attempt from operation 78 and submits its
password through operation 92. The UI holds an app interface; SDK objects and
authentication-session details remain in the Matrix package. No timer, helper
process or additional quit wait is introduced.

The [validation record](benchmarks/device-removal-attempts-macos-arm64-20261105.json)
records 84 Rust, 438 app, 26 package and 131 tooling tests passing, with two
server-dependent Rust tests ignored. Both pinned native builds match. Real
Tuwunel probes cover removal/retry/revocation and existing maintenance operations;
the ARM64 Release build and audit pass. The record distinguishes actual native
resource-drop assertions from post-isolate functional checks.

### Media gallery failure isolation (2026-11-05)

Room media pages isolate permanently invalid per-item revision checks:
oversized relation responses, invalid/repeating cursors and revision-page limits.
Those candidates are omitted and counted, while valid metadata and the next
history cursor remain usable. Network and page-level failures retain the
existing retry path. SDK edit checks remain intact, and direct downloads still
reject unresolved revisions instead of serving an unchecked older attachment.

ABI 16 appends the skipped-item count to `RoomMediaPage`. The app displays a
small notice, preserves paging on empty skipped pages, and replaces the count
when refreshed. Missing encryption keys retain their separate recovery behavior.

The [validation record](benchmarks/media-gallery-failure-isolation-macos-arm64-20261105.json)
records 431 app, 17 package, 131 tooling and 73 Rust tests passing (two
server-dependent Rust tests ignored), both matching native source builds,
encrypted-media probes and the ARM64 Release audit. It also records the initial
build-lock timeout and unsupported Intel build attempt, followed by successful
checks with the corrected invocation.

### Bounded user quit and retryable cleanup (2026-11-05)

Current user policy supersedes the waiting behavior recorded in the earlier
quit phases below. Cmd+Q and application-menu Quit start a 200 ms deadline in
the app's native macOS code, before Flutter handles the request. Graceful local
saves may complete within that interval; a separate dispatch queue inside the
same process forces exit when the deadline expires, even if the main thread
or a write is blocked. Repeated Quit does not extend the interval. No helper
process or token-refresh/send barrier is involved. Unfinished writes may be
abandoned. User quit does not display a save-failure dialog.

Explicit reopening cancels the deadline. System/unclassified termination keeps
the checked-save behavior. When reopening races an already-committed quit,
cleanup retains the old session until its failed stages can be retried and
completed. Completed teardown stages and notifier disposal happen once; a
replacement session is opened only after the old owner closes. A new user Quit
during this recovery still receives the native deadline.

See [development status](development.md#quit-latency-2026-11-05) for current
validation commands and the [dated results](benchmarks/bounded-user-quit-macos-arm64-20261105.json).
Historical benchmark records keep their original scope.

### Fast quit, first phase (2026-11-03)

Cmd+Q and the application menu share the checked `QuitCoordinator` path. This
first phase waited for message enqueue acknowledgements and draft cleanup, but did not
wait for navigation, history requests or server-reconciled room actions.
Workspace publication is frozen before the final checked save. Once session
commit succeeds, subscription, controller and platform cleanup start together
without delaying the exit response. Failed saves still offer retry, keep open
or explicit discard.

The acceptance budget is **300 ms**, not a timer that discards unsaved data.
`dart tool/test_quit_latency.dart` measures headless Release AppKit Cmd+Q key
equivalents and menu actions through actual process exit, then cold-restores
the encrypted workspace and SDK store. It uses fresh loopback fixtures per
scenario to respect the homeserver's per-account login limit. See the
[validation record](benchmarks/fast-quit-macos-arm64-20261103.json) for timings
and the distinction between this test host and the packaged app with OS Keychain.

**At this phase, the strict worst-case process-exit requirement remained open.** The first phase
allowed message intake to wait up to 45 seconds and session preparation had a
45-second refresh limit (both removed from user-initiated quit by the policy
updates below),
and an already-running secure write has no fixed completion time. A stalled
disk or maximum-size workspace is also outside a hard 300 ms guarantee. No
background helper or forced credential discard has been introduced. The current
design uses the single-process quit path described below.

### Fast visible quit in the application (2026-11-04)

The normal macOS app now withdraws its windows and removes its Dock/application
switcher presence in `applicationShouldTerminate`, before asking Flutter to
perform checked shutdown. Cmd+Q and the application menu use the same path.
The existing process retains account ownership until admitted work and checked
workspace/credential saves finish; no separate helper is launched. Notification
delivery is suspended without changing saved preferences. Failed saves restore
the window and the existing retry/keep-open/explicit-discard dialog.

Reopening during preparation cancels quit after the current critical operation
settles. Reopening during native commit waits for the old owner to close, then
restores the account; it does not create two owners of the same store. An
overlay explains a pending save without removing Flutter lifecycle observers
while an exit request is being dispatched.

`dart tool/test_quit_presentation.dart` measures native window withdrawal
separately from process exit. Its Release AppKit menu/key-equivalent cases hold
admitted work for another two seconds and then verify checked exit and cold
encrypted restore. This uses an offscreen window, a RAM fixture vault and
disposable loopback accounts. It does not measure physical display/Dock
animation latency or certify OS Keychain behavior. See the
[validation record](benchmarks/visible-fast-quit-macos-arm64-20261104.json).

This phase implemented fast **visible** quit. A blocked secure write could still
keep the original process alive while checked local persistence finished.

### Quit without waiting for token refresh (2026-11-04)

User policy: token refresh must never be an explicit process-quit prerequisite.
The production adapter implements `ProcessExitBackend`: take the SDK's current
local session snapshot, save it securely, finish checked workspace persistence,
then grant exit. Native teardown runs as unawaited cleanup. The existing checked
refresh barrier remains available for orderly same-process shutdown; the normal
application no longer waits on it.

Startup restores the saved Keychain session and uses normal SDK authentication
recovery. A refresh response lost at process exit is deliberately not waited
for. If the provider invalidates all previously saved tokens, interactive sign-in
can be required: the existing Keychain record does not contain the user's
password. No new password retention or separate helper is introduced.

Manual sign-out writes a durable intent before workspace/credential flushes or
server revocation. A failed server request retains that intent. Restart may
finish cleanup but cannot automatically reopen chat for that account.

`dart tool/test_quit_refresh.dart` holds an actual SDK OAuth token response at a
loopback issuer and requires both AppKit quit routes to exit the process within
300 ms before releasing that response. A fresh process verifies encrypted draft
restoration and automatic session recovery when the saved refresh token remains
valid. See [the validation record](benchmarks/quit-no-refresh-macos-arm64-20261104.json).

### User quit without waiting for sends (2026-11-04)

User policy: Cmd+Q and application-menu Quit may abandon unfinished send intake.
The menu action explicitly marks user intent before requesting AppKit
termination. The controller tracks sends separately from required local writes;
user quit freezes the current draft snapshot and skips waiting for text, reply,
edit, thread and attachment sends in either pane. Late acknowledgements cannot
clear frozen drafts or reply/edit state, and attachment batches stop admitting
further files. A cancelled quit unfreezes the controller and resumes work.

Already durable SDK queue entries are left intact and can send after restart.
Unacknowledged intake and unstored attachment selections may be lost. Draft
text remains available for review, never automatically resent. The manual
sign-out flag and other local writes still complete through checked persistence.
Unknown/system termination retains the conservative send drain; no native ABI,
SDK queue, refresh barrier or hash-lock change is needed.

`dart tool/test_quit_sends.dart` checks actual Release process exit below 300 ms
for both user routes with held intake, then cold-restores the encrypted draft.
Separate cases queue real encrypted messages offline and verify peer delivery
after restart. Direct AppKit termination verifies that an unclassified request
still waits for intake, without triggering OS logout/shutdown. Controller and
widget tests cover cancellation, late acknowledgements, side-pane sends,
required local writes and attachment batches. See
[the validation record](benchmarks/quit-no-send-macos-arm64-20261104.json).

The unused background-helper prototype, IPC code, dedicated tests and generated
artifacts were removed after adopting this policy. The single-process quit path
is the maintained architecture. Historical quit records retain their original
source hashes; the OAuth issuer fixture is now named `quit_auth_fixture.dart`.

Cleanup verification exposed a native reply racing Flutter's VM teardown during
process quit. After Flutter approves termination, the macOS delegate now exits
the whole process before AppKit's engine-teardown notification. Checked local
saves still precede approval, and cancellation/reopen still returns normally.
This avoids calling Dart's native message API after VM cleanup without waiting
for send or refresh work. Repeated menu/Cmd+Q requests are ignored while the
first checked-save response is pending. No helper or native ABI change is
involved. Cleanup and exit validation are recorded in
[the cleanup record](benchmarks/helper-cleanup-macos-arm64-20261104.json).

### Five-area local review (2026-11-04)

The requested lifecycle, restart recovery, timeline correctness, hostile-input
and build-reproducibility pass found three additional lifecycle failures. Each
was reproduced before its fix; all are now covered by regression checks.

| ID | Priority | Confirmed failure | Resolution |
| --- | --- | --- | --- |
| F37 | P2 | Password sign-in completing after LoginScreen disposal touched its disposed password controller before closing the newly opened backend | Check mounted state first and close the unclaimed backend; widget regression verifies one close and no attachment |
| F38 | P2 | Login or startup restore could attach a new account after quit captured the current owner, starting chat/sync/notifications during exit | Defer attachment while quit is pending; retain one owner on cancellation and close late results after approved exit; deduplicate restoration and block home input during quit |
| F39 | P2 | A controller whose backend had completed logout/shutdown failed process-exit commit because there was no prepared live session | Treat an already closed account as complete, including teardown winning a local snapshot race; both AppKit quit routes pass against real SDK logout and shutdown |

The full app suite passes 382 tests, with five new widget regressions for F37
and F38. Rust formatting, Clippy with warnings denied and 38 ordinary Rust tests
pass; the separate encrypted roundtrip/restore fixture and 19 process scenarios
exercise the two server-dependent entrypoints. Package transport tests,
desktop plugin, Glass, showcase and 119 tooling tests also pass.

Restart checks include SIGKILL during media/send work, accepted sends with lost
responses, durable offline queues and transaction-ID deduplication. Timeline
checks include independent-client encrypted threads and private receipts,
520-reply history, simultaneous room/thread observers, cancellation/isolate
teardown, strict limited-sync backfill, cached search edits/redactions and
50-room stress. Hostile-input checks cover forged plaintext/identity, extreme
timestamps, edited media revisions and cryptographic metadata, oversized media,
and authentication downgrade/replay handling.

A separate source snapshot contains only the current tracked/nonignored source
files, with no project caches or generated build outputs. It passes offline
Pub resolution, analysis, all 119 tool tests and a Release app build, including
a full native Rust rebuild through pinned dnix. The rebuilt library matches
the existing lock; explicit signing and bundle audits pass. Global Pub/Nix
dependency caches were reused, so this is a clean project-source build, not a
claim of empty-machine provisioning or bit-identical app signatures. Vendored
SDK archives plus patches reconstruct all five crates exactly.

The suspected attachment-batch room-switch issue was rejected: the composer
is keyed by draft destination, and its send loop checks mounted state after
awaiting each file before starting the next. Existing widget tests cover that
boundary. No further reproducible finding was found in the other four areas.

The dated [validation record](benchmarks/five-area-review-macos-arm64-20261104.json)
contains commands, results and source hashes. All native acceptance uses
disposable loopback accounts and RAM credential fixtures; visible packaged-app,
physical input and OS Keychain acceptance remain separate. No background helper,
Rust/ABI change or native lock update was introduced by this pass.

### macOS acceptance and recovery follow-up (2026-11-04)

The user authorized real macOS/Keychain acceptance, upgrade/recovery testing and
a longer soak, then selected a headless campaign with brief desktop tests after
the foreground run lost key focus repeatedly.

* F40 (P2): quit could interrupt manual sign-out before its store-key archive.
  On restart, logout cleanup deleted the active credential without ensuring
  that an archived key existed, leaving the retained encrypted store unreadable.
  Cleanup now archives the key before deletion. Archive failure retains the
  credential and sign-out marker for retry without opening chat. Both new unit
  regressions fail before the fix; the complete 384-test app suite passes after
  it. The real Keychain fixture holds archival before quit and verifies the
  archived key and signed-out UI on the next launch.
* F41 (P2): quit's temporary notification suspension disabled delivery through
  a native configuration path that also removed every delivered card. The real
  OS cold-activation fixture confirmed that no card remained to reopen Bloat.
  Disabled delivery now cancels pending requests while retaining delivered
  cards; Bloat explicitly clears them for a disabled preference or privacy
  downgrade, and sign-out still clears its account. The preference regression
  fails before the fix, including a change while already suspended. After the
  fix all 385 app tests, eight plugin tests and native notification/drop gate
  tests pass. The actual retained OS card launches a fresh process with the same
  account and correct visible room/event, with one private notification.

The real Release app passes Cmd+Q and application-menu Quit, actual Dock window
reopening, held-save withdrawal/reopen with the same owner, and interrupted
manual sign-out. Initial quit samples were 79–120 ms including driver overhead;
held-save window withdrawal was 143 ms. The repeat after F41 measures 90–244 ms
through process exit and 178 ms for held-save withdrawal. Fixture credentials
and archived keys are cleaned after each run. This adds no quit wait, helper,
Rust/ABI change or native lock update.

The notification runner now copies into a fresh per-run app directory: overlaying
an old fixture bundle had retained stale framework resources and failed strict
signature verification. That fixture failure is retained separately from F41.

The prior commit (`38e26ea6ff54e1f09ad8a594085575aa7a8430e6`) rebuilt through its
original native lock (`7aa91851fe64`, ABI 13). Both its app and the current ABI 14
app pass native loader/code/section audits. The first bundle replacement reached
a macOS Keychain password prompt because its ad-hoc signature changed. The
original signed fixture successfully cleaned its disposable credentials. After
the user agreed to handle the OS prompt locally, the complete replacement test
passes: same account/device, saved draft/layout/read position, restored offline
text/file queue, exact encrypted bytes and exactly-once peer delivery. Disposable
Keychain entries are cleaned and normal Release/Debug builds restored. This is
interactive ad-hoc upgrade acceptance, not unattended signing continuity.
Separately, the production Dart/native transports pass ABI 13 → 14 encrypted
store and durable queue recovery after SIGKILL: same device, cached decrypted
history, restored offline text/file, exact encrypted file bytes and exactly-once
peer delivery. Secrets remain in private pipes and memory. This does not certify
Keychain signature continuity or future SDK schemas. Flutter workspace migration
is verified separately by the complete packaged-app replacement above.

Real notification denial also passes with a fresh disposable identity: an actual
OS denial, immediate denial on a second request, the correct app-specific
Settings page and scoped window cleanup. The driver now avoids mistaking its own
fixture for the OS permission service, uses unique fixture names, limits actions
to the named notification group and opens Notification Center once when a
compact permission request is retained there.

The first foreground soak stopped at 190 cycles after four native key-focus
losses. It processed 760 texts, 38 thread replies and three outage queue audits
with zero framework/async errors. This remains a failed foreground measurement,
not a completed hour or a leak-free claim. Its generic StateError is explained
by the recorded focus recovery limit; the probe now reports fixed focus failure
codes. That does not establish the cause of older unclassified failures.

The requested headless campaign completes 47 suite runs over 60 minutes 31
seconds with zero failures or timeouts. Strict limited history, limited-sync
media, process recovery, concurrent threads and historical media each pass
seven times; Dendrite and the broader network/media fault suite each pass six
times. Resource samples cover the owned test/server process tree, not a
continuous UI heap or a leak certification. All 119 tooling tests pass and
analysis is clean. The normal Release app passes signature, native hash/section
and fixture-exclusion audits. Seventeen disposable fixture/build directories
were removed while keeping logs and reports.

The [acceptance record](benchmarks/macos-acceptance-recovery-macos-arm64-20261104.json)
contains the before/after failures, successful reruns, timings, source hashes,
cleanup record and limits. Physical sleep/wake and lock-screen presentation
remain untested in this follow-up.

### Repository housekeeping and desktop boundaries (2026-11-04)

The existing `desktop_services` package is the shared OS boundary for future
Windows/Linux ports. Its public entry point now re-exports separate shared
models and a typed channel client under `lib/src`, retaining the public API and
channel contract. The app's macOS preferences file is now named
`DesktopPreferences.swift`, matching its actual responsibility. Credential
policy, notification policy and the decision to quit remain in Bloat; native
runner lifecycle hooks stay with their owning application. The package README
records the ownership map and requirements for adding another platform.

Linux advertises no plugin capabilities because its native implementation is
absent. Windows selects implemented services normally; native acceptance is
recorded separately from actual platform capabilities and permission failures.

The [Windows implementation](windows-support.md) (2026-11-06) targets x86_64 and
ARM64 together in an isolated worktree. It includes the pinned source-only
dnix/WSL handoff with mandatory hashes, a pre-engine primary lease and bounded
same-user/logon IPC, a private DPAPI vault with transactional legacy migration,
app preferences/data paths, and the Flutter service adapter. WinRT toasts,
COM click activation, protocol registration, browser sessions, taskbar badges,
file dialogs, clipboard/WIC and destination-bound OLE drops are implemented.
The old Windows credential refusal and experimental startup build option have
been removed. The package audit checks architecture, imports, required assets
and the Matrix DLL hash before creating a local candidate ZIP. Registration and
removal are per user and preserve account data.

Five portable native suites execute on this Mac; nine native executables and
the runner/Flutter adapter are cross-compiled for both CPUs. Flutter, package
audit and Rust checks supplement this evidence. No Windows installation or
virtualization is available here, so full Flutter/MSVC linking, native execution,
OS delivery/lifecycle and clean-machine installer acceptance remain outstanding.
The [Windows support document](windows-support.md) records those checks without
adding code switches that need to be removed later.

The integration review fixes notification pending-slot exhaustion and final
submission checks, keeps async OLE cleanup in its owning apartment after worker
failure or engine disposal, and corrects the bundle auditor to recognize
Flutter's ELF AOT snapshot alongside PE executables/DLLs. Migration regressions
cover failure before and after atomic publication, receipt cleanup retries and
conflicting records. `tool/validate_windows.dart` prepares native acceptance
with per-CPU fixture, WSL rebuild, Flutter build and package evidence; its failure
paths are tested locally. Native runtime acceptance remains outstanding; see the
[review record](benchmarks/windows-integration-review-20261106.json).

The Mac validation pass adds platform-correct Ctrl/Command shortcuts and labels,
IME/AltGr/repeat regressions, and transactional Windows installation, upgrades,
rollback and removal. Installation receipts cover payloads and installer scripts;
an app-held shared lease excludes replacement until process teardown. Disposable
PowerShell filesystem tests exercise failures and interruption recovery locally.
The native validation command also runs those tests under Windows PowerShell and
includes the Matrix Dart API, Glass and showcase suites. See the
[Mac validation record](benchmarks/windows-macos-validation-20261107.json) for
executed checks and the remaining Windows runtime boundary.

The [complete Windows history review](windows-review.md) (2026-11-07) fixes the
runner's initial destruction of pre-engine services, gives real window teardown
one cleanup path, ends the adapter event stream on disposal, and removes an
unused transitive Android JNI dependency from Windows builds. A new native
runner/channel fixture is compiled for both CPUs and required by native
validation. Setup now calls out the matching C++ ATL dependency. The
[review checks](benchmarks/windows-history-review-20261107.json) remain distinct
from Windows execution, which is still unavailable here.

The second Windows review fixes virtual-file stream position, EOF and length
handling, validates COM payloads, and prevents failed notification replacement
from leaving an old card associated with a new read marker. Native fixtures
exercise the real decoder and adapter with synthetic providers and delivery/
storage failures. The full Mac check suite and 41 installer transaction tests
pass; all nine Windows fixtures compile/link for both CPUs. Their runtime
execution remains pending. See the
[second review record](benchmarks/windows-second-review-20261107.json).

The third Windows review found no further confirmed defect and left production
code unchanged. All five portable suites passed under AddressSanitizer and
UndefinedBehaviorSanitizer; a local decoder/store probe covered every Unicode
scalar and 200,000 deterministic malformed/round-trip inputs. The 25 Windows
tooling tests and 41 installer tests also passed again. See the
[third review record](benchmarks/windows-third-review-20261107.json); native
Windows acceptance remains outstanding on both CPUs.

The fourth Windows review found no additional confirmed defect. Twenty native
build/snapshot/WSL tests passed, and Clang static analysis covered all 16 Windows
runner/plugin translation units for each CPU. The only diagnostics were three
SDK activation-factory warnings per CPU, also reproduced by a standalone
SDK-only probe; their classification and limits are recorded in the
[fourth review record](benchmarks/windows-fourth-review-20261107.json).
Production code is unchanged; native acceptance remains outstanding.

The pending repository work includes coupled changes, not disposable files:

* SDK source/vendor patches, Cargo dependencies, the Dart/Rust ABI and native
  hash lock must describe the same native build.
* The Python-tool deletions and their Dart replacements, wrappers and root Pub
  dependencies must land together.
* App behavior, lifecycle/notification fixes, UI changes and their regressions
  must be retained with the evidence for the tested source state.

The existing index has partially staged SDK files, so it is not a complete
snapshot of the tested working tree. Preserve that index while preparing a
reviewed baseline before larger structural changes or publishing to Gitea.
An alternate index now captures the complete working tree for review without
changing the original staging. Its whitespace check passes. Narrow Git
attributes account for unified patch context and two unchanged upstream SQL
files; all five vendored crates pass the offline archive-plus-patch check.
Housekeeping validation passes 385 app tests, nine plugin tests, analysis and
the normal macOS Release build/audit. Rust and its native lock are unchanged by
this structural pass. Logs and the source inventory are local under
`.tools/reviews/housekeeping-20261104`.

### Application fixes after the recheck (2026-11-03)

The five application findings are closed by the fixes and automated validation
below. The validation record distinguishes headless checks from physical
desktop acceptance; earlier records keep their original source and artifact
hashes.

* F25: checked session close preserves failed pending writes. Account shutdown
  freezes SDK refresh, settles detached OAuth work, saves the final record to OS
  credential storage and checks workspace state again before committing. A save
  failure releases the barrier and keeps exit retryable. Home input is blocked
  only while exit is pending; the failure dialog remains interactive. Timeline
  views cannot freeze or close the account owner. The 2026-11-04 user policy
  above subsequently removes refresh waiting from process quit while retaining
  checked local saves and the barrier for full in-process cleanup.
* F26: shared persistence bounds reject invalid composition/read identities
  before state replacement. Scroll anchors choose a valid visible neighbour or
  are omitted. Identities are never truncated; previous valid state and
  unrelated draft persistence survive rejected input. Refreshed previews obey
  the aggregate composition budget, legacy context/read keys keep their reader
  boundaries, and oversized optional navigation preferences are omitted from
  every workspace publication path. Normal short preferences use a constant
  time check before any full-map encoding.
* F27: selection retains the selected interval alongside the visible viewport,
  with geometry-only gaps between them. Flutter still owns actual selection,
  mouse autoscroll, copying and scroll physics. Clearing selection releases the
  retained rows; ordinary distant jumps do not mount intervening rows.
* F30/F31: ABI 14 carries an opaque attachment content revision and binds each
  preview/download to it. Edited content invalidates old bytes and pending
  results. Gallery history uses SDK replacement validation and bounded relation
  pagination to show current content under its original event ID, including
  edits beyond the current history page. SDK crypto and media-cache ownership
  are preserved.

Validation passes **351 app**, **14 Matrix-package**, **8 desktop-plugin**, **77
Glass**, **10 showcase**, **38 Rust unit**, **166 SDK-common**, **18 eyeball**,
**91 SDK event-cache**, **363 SDK UI** and **107 Dart tooling** tests, plus
analysis, formatting and Clippy with warnings denied. The two ignored Rust
entrypoints pass through the real encrypted round trip and 19 process cases.
Public ABI thread/independent-client/media tests, provider authentication,
adversarial/federation checks and two Release headless engines pass. Three
pinned source builds match ABI 14 release `5a38ec734bfc`; the final normal
Release bundle passes signing, hardened-runtime, fixture and locked-native
code/section audits.

The canonical invocation passed all app/package/Swift groups, then exposed a
nonblocking socket race in the new Rust test server. After fixing only that
fixture, every native/SDK/tooling gate was rerun successfully. This is recorded
as completed individual gates, not a zero exit from that initial invocation.
Exact commands, source/artifact hashes, corrected fixture attempts and physical
acceptance limits are in the
[application-fixes validation record](benchmarks/application-fixes-macos-arm64-20261103.json).

### Independent recheck (2026-11-03)

Three cross-author reviews rechecked the migrated tooling, app/native boundary,
and Rust media/session paths. The routine headless suites remain separate from
bug-confirmation probes: a passing existing suite does not close the issues
below. Evidence, source hashes, exact commands and limits are recorded in
[`review-recheck-macos-arm64-20261103.json`](benchmarks/review-recheck-macos-arm64-20261103.json).

| ID | Priority | Finding / reproduction | Disposition |
| --- | --- | --- | --- |
| F30 | P2 | A loaded or in-flight image preview remained under changed attachment metadata after a valid media edit with the same row/event identity | Closed; opaque ABI 14 revisions invalidate cached/pending previews and bind downloads; actual widget and encrypted public-ABI regressions pass |
| F31 | P2 | Media history projected a valid replacement edit as another file and retained the stale original | Closed; SDK-validated replacements resolve onto the original event, including off-page edits; encrypted exact-byte, forgery and redaction regressions pass |
| F32 | P2 | Resuming a campaign whose final failed run exhausted its budget marked it complete without retrying | Fixed; failed/timed-out tails must retry even after the duration budget; four actual CLI/checkpoint regressions pass |
| F33 | P3 | The HTTP browser driver ignored cookie Max-Age/deletion and matched `/account` cookies to `/accounting` | Fixed; receipt-relative expiry, Max-Age precedence/deletion, default paths and slash boundaries; four real loopback HTTP regressions pass |
| F34 | P2 | A failed asynchronous build-log open/write left its build process running | Fixed; open before spawn, await bounded writes, and terminate the owned build group on failure; actual child/grandchild regressions pass |
| F35 | P2 | A child not reading a large stdin payload blocked before the command timeout started | Fixed; one deadline covers stdin, exit and output I/O, with explicit cancellation; actual blocked-pipe and failure-path regressions pass |
| F36 | P2 | Concurrent normal/federation fixture builds could publish the other variant from the shared Cargo target with a misleading receipt | Fixed; one shared lock covers Cargo through binary/receipt publication; an actual-function concurrent publication regression passes |

At this recheck, F25–F27 remained open and were independently reproduced again.
The later application-fix section above records their resolution. F26 also admitted an
oversized reply identity into composition state, which can block an unrelated
draft flush; normal automatic read tracking already rejects overlong identities.
F25's late failed secure save is demonstrated with the actual persistence class;
the detached OAuth-refresh shutdown timing remains qualified source evidence.
F27's actual drag/autoscroll correctness assertion still fails when its starting
row is virtualized away. Keep their existing fix order and SDK/OS-storage rules.

The initial F30 confirmation used app widgets plus the SDK edit source path,
without an encrypted network test. The initial F31 public-ABI confirmation used
a synthetic unencrypted room and synthetic MXC references, without media
upload/download. The fix validation above adds real encrypted exact-byte and
replacement/redaction coverage. Retained initial proof programs
and logs are under `.tools/reviews/recheck-20261103/app-confirmations/` and are
not counted as passing correctness tests. No app, Rust or native-lock inputs
were changed by this recheck. Visible desktop, VoiceOver, OS-vault, notification,
lock/sleep and nested AppKit runtime acceptance remain unrun.

Build a Flutter desktop Matrix client that stays responsive during sync and
history loading, preserves messages through failures, and makes encryption and
recovery understandable. Performance and correctness are release requirements.
Using Flutter or Rust does not establish either; the first milestone must prove
the architecture with working encrypted chat and measurements.

Target macOS, Linux, and Windows. Use macOS as the provisional first release
target until a platform preference is established. Mobile and web are outside
the initial scope. Milestones are dependency ordered; estimate dates after the
SDK and bridge prototype resolves the main integration risks.

## Review remediation (2026-11-01)

The user has authorized the combined review remediation locally. The security
review remains evidence of the original alpha; do not mark its findings fixed
until the changed implementation and rebuilt native artifact pass their gates.
No remote repository interaction or artifact upload is authorized.

| Work | Status / closure gate |
| --- | --- |
| Authentication destinations and legacy SSO correlation | Fixed; public ABI rejects downgrade, cross-attempt callbacks, replay and cancellation |
| Message authenticity, sender ambiguity and hostile timestamps | Fixed in ABI 13; hostile server, codec and widget regressions pass |
| Recipient-device policy | Adopted identity-based sharing; signed/unsigned Matrix JS interoperability passes |
| Workspace limits, round trips and failed quit saves | Fixed; encrypted large round trip, UTF-8/count admission and failed-quit regressions pass |
| Login store cleanup and missing-store restore | Fixed; Rust missing/partial-store tests and real desktop wrong-password/missing-store assertions pass |
| Controller cleanup, typed failures and queue shutdown | Fixed; rejecting-close/dispose, typed errors, queue-order test and 19 process cases pass |
| Static native audit, signing and pinned builds | Passed source/loader/signature gates and release headless loading; private ad-hoc library-validation exception documented |
| macOS shortcuts, plugin ownership and safe diagnostics | Passed shortcut, native ownership, diagnostic canary, real desktop and Debug/Release engine checks |
| Reproducible local source tree and fixtures | Complete local tree and locks tracked; patch reconstruction, locked installs and isolated source checks pass |

Claims to retain with qualified dispositions: normal session expiration already
has a dedicated status mapping; `unawaited` is safe when the callee handles its
errors; the inbox creates `notified()` before reading state, and the pinned
Tokio guarantees subsequent `notify_waiters()` even before polling. The DM lock
prevents duplicate creation, receipt timelines preserve SDK ordering, and the
current measured projection cost is not a demonstrated budget failure. Loopback
test roots do not disable remote TLS verification. Previews-off hides visible
content, not OS routing metadata. Vendor size and ignored build-cache size are
maintenance costs. Logout intentionally retains encrypted history and archived
store keys. Record any changed disposition with evidence rather than relabeling
an unmeasured risk as a demonstrated failure.

Validation: **266 app**, 14 Matrix-package, 7 desktop-plugin, 77 Glass and 10
showcase tests pass. Rust passes formatting, Clippy with warnings denied, 27 unit
tests, the encrypted server round trip and all 19 process cases. SDK patch tests,
public-ABI adversarial/OAuth/independent-client/media/thread/maintenance suites,
the encrypted desktop workflow and six bridge cases pass. Debug and hardened
Release headless engines load ABI 13 and pass ownership/cancellation/detach.
Two independent native builds match the lock; the normal local alpha and archive
are rebuilt and audited. Detailed counts, artifact hashes, corrected fixture
failures and remaining limits are in the
[remediation validation record](benchmarks/review-remediation-macos-arm64-20261101.json).
The later foreground release run is **not a pass**: the initial Team-ID launch
failure is fixed for the private policy, but the follow-up host was locked. No
unlock, physical sleep or lock-screen acceptance was attempted.

### Independent review follow-up (2026-11-02)

Nine independent reviews of `38e26ea` found gaps beyond the preceding remediation.
This register supersedes broad closure claims where the new cases overlap.
All 24 findings now have implementation fixes. The final automated checks below
pass against the refreshed native hash. Physical VoiceOver and nested AppKit
host acceptance remain unrun under the no-GUI restriction; those limits are
explicit in the register. Source traces and models are distinguished from actual
SDK and application reproductions.

| ID | Finding | Disposition / next gate |
| --- | --- | --- |
| F01 | Restored edits/replies bind to reused row IDs | Closed; stable rebinding and unique native namespaces; collision, rebuilt-handle and public ABI ownership regressions pass |
| F02 | Thread roots carry another timeline's action ID | Closed; owner routing and side-handle preservation; quoted roots outside the window retain SDK threading and reach the peer |
| F03 | Header-valid SQLite without an account recreates a saved device | Closed; encrypted account/user/device validation; missing-account, unchanged-key and encrypted-restore regressions pass |
| F04 | Request redirects escape authentication transport policy | Closed; shared client enforces production HTTPS and same-origin redirects; actual 307/308 body replay and transport regressions pass |
| F05 | Late browser cancellation still commits login | Closed; Cancel ends before callback exchange creates a server session and remains disabled through secure saving; policy and actual login-widget regressions pass |
| F06 | Post-logout Keychain failure retains dead chat UI | Closed; signed-out retry UI plus durable pending/revoked intent survive restart; invalid refresh tokens are classified consistently by logout, sync and room actions; actual SDK Matrix/sync failures and typed OAuth rejection cases pass |
| F07 | Same errored thread cannot retry directly | Closed; fast return requires healthy state; selecting the failed thread opens a fresh subscription |
| F08 | Pane recreation overwrites newer pending thread receipts | Closed; account-owned frontier survives disposal and cold pending acknowledgement before first pane; historical-context and coordinator regressions pass |
| F09 | Deferred notification open overrides newer navigation | Closed; navigation fences distinguish cold actions and new clicks during startup; coordinator regressions pass |
| F10 | Pending alerts ignore stricter highlight-only policy | Closed; stricter policy drops old buckets and delivery rechecks current policy; ordinary/mixed-bucket timer regressions pass |
| F11 | Cached rows have stale reveal indicators | Closed; mounted thread reveal decoration invalidates and clears; widget regression passes |
| F12 | Mouse-down dismisses mention completion | Closed; suggestions join the field tap region; normal macOS mouse-press regression passes |
| F13 | Visible labels do not name editable semantics | Implemented; actual editable semantics retain labels in all eight password/suffix states and suffix actions remain separate; app regressions pass; physical VoiceOver acceptance unrun |
| F14 | Keyboard menus focus invisible actions | Closed; keyboard focus reveals the action; End/Home/Enter widget regression passes |
| F15 | Slow drops stage files in a newer conversation | Closed; opaque destination context/epoch captured before native reads and checked on both sides; native gate, serialization, account-state and real composer regressions pass |
| F16 | Old settings replies restore cleared badges | Closed; request generations reject old callbacks; gate and exact-handler callback regressions pass; Release headless engine ownership/detach checks pass |
| F17 | Nested Flutter hosts lose window services | Implemented; window discovery is independent of root wrapping; complete plugin and nested-host regression compile; actual nested AppKit runtime acceptance unrun under no-GUI restriction |
| F18 | SDK lag reset replays already included diffs | Closed; actual SDK overflow reproduced 73 rows instead of 41; snapshot/subscriber pairs replaced together; room/thread regressions, 363 SDK UI tests and final native/process/ABI checks pass |
| F19 | Observable close misses concurrent registration | Closed; actual state interleaving/callback-lock regressions and 64 sync/64 async Tokio cleanup cycles pass; final native/process/ABI checks pass |
| F20 | `run.sh -d all` skips final packaged-app gate | Closed; ambiguous/all macOS selection rejected before Flutter; case-insensitive explicit macOS passes verified launcher; regression passes |
| F21 | Alpha audit omits fixtures and uses a different output lock | Closed; all current fixture families rejected; launcher/packager/engine runner share output lock; real isolated contention tests pass |
| F22 | Engine-test wrapper drops `--release` | Closed; wrapper forwards arguments; actual wrapper fake-runner regression passes |
| F23 | Engine test opens lock before creating `.tools` | Closed; shared lock creates parent first; fresh-directory regression passes |
| F24 | Automatic read state blocks unrelated workspace writes | Closed; bounded LRU/UTF-8 cache evicts old nonpending entries; full pending caches decline new observations with a warning and resume after acknowledgement; encrypted 2,001-room draft round trip passes |

Direct discovery downgrade and native-hash bypass candidates were ruled out;
F04/F20 concern different boundaries. The November 3 follow-up below records
new evidence for shutdown persistence, long-ID ingress, virtualized selection
and fixture lifetime/identity. The earlier Tokio `Notify` inbox allegation
remains rejected; F19 concerns observable closure instead. No remote publication
is authorized.

Priority-batch validation: **272 app tests**, **14 Matrix-package tests**, **29
Rust unit tests**, the encrypted round trip and **19 process cases** pass, along
with analysis, formatting and Clippy with warnings denied. Two independent pinned
native builds match the updated lock. The public ABI thread probe checks foreign
handle rejection, a quoted root outside 500 rows, exact historical/live event
navigation, receipts, durable queue, cancellation and isolate teardown. Its setup
now accounts for the new reply becoming the live tail and explicitly seeds a
fresh unread peer message before receipt assertions. See the
[priority-batch validation record](benchmarks/review-followup-priority-macos-arm64-20261102.json).
The wire schema remains ABI 13. Existing packaged alphas and physical macOS
acceptance are outside this batch.

Initial account/persistence batch: **292 app tests** and analysis passed, including **20
new regressions**. Read-cache cost is updated per entry instead of serializing
all rooms on every observation. Pending receipts and unread-reminder requests
are protected from eviction; when all slots are protected, new automatic
tracking remains conservative and the UI warns. Acknowledgement resumes dwell
tracking without requiring a room switch. Logout errors before revocation retain
the live session; errors after revocation show a signed-out cleanup screen and
never restore that controller. Cancellation ends synchronously before Keychain
commit, and a failed OS cancellation can retry without permitting a commit.
Tests model secure-storage/native failures and browser timing; no production
Keychain access or foreground browser acceptance was attempted. Rust/ABI/lock
inputs are unchanged from the verified priority batch. See the
[account/persistence validation record](benchmarks/review-followup-lifecycle-macos-arm64-20261102.json).

The November 2 follow-up automated validation recorded: **324 app tests**, **8 desktop-plugin
tests**, **14 Matrix-package tests**, **37 Rust unit tests**, **363 SDK UI tests**,
and **37 tooling/bundle Python tests**. The two ignored Rust entry points are
exercised by the encrypted round trip and **19 disposable-server process cases**.
The public thread ABI probe passes **28 stages**, including foreign-handle
guards, receipts, encrypted attachments, queue survival, cancellation and isolate
teardown. Release headless engines pass ownership, unavailable-window, event
completion and detach checks. Analysis and Clippy are clean.

Two independent pinned builds match native release `704ca4db4766` (ABI 13).
The restored production Release bundle passes signature, hardened-runtime,
fixture-marker and locked-native code/section audits. It was built locally and
not launched or promoted as an alpha. See the [consolidated validation record](benchmarks/review-followup-complete-macos-arm64-20261102.json) for source hashes
and physical-acceptance limits. Initial priority/lifecycle records above retain
their original source hashes and are historical, rather than the final gate.

### Local follow-up and check cleanup (2026-11-03)

Three targeted independent reviews investigated the remaining candidates rather
than repeating the entire preceding sweep. They found three application issues
that can be addressed locally and two fixture defects fixed in this pass. These
new reproductions extend the coverage of the November 2 results; passing the
older suite did not cover them.

| ID | Priority | Finding and evidence | Disposition / next action |
| --- | --- | --- | --- |
| F25 | P2 | A late failed session save was silently abandoned by close; detached SDK OAuth refresh could outlive its caller | Checked local writes remain retryable; full teardown settles refresh. User policy on 2026-11-04 deliberately allows process quit before an outstanding rotation finishes, with recovery on next startup |
| F26 | P2 | Accepted oversized event IDs became invalid persisted scroll anchors and blocked unrelated draft flushes | Closed; exact reader boundaries, aggregate preview checks and optional preference admission preserve unrelated saves; 32 focused controller/reader/widget checks pass |
| F27 | P2 | Mouse drag/autoscroll unmounted selected rows, then Copy lost starting and intervening text | Closed; bounded selection retention preserves actual Flutter-selected content across virtualization, edits and distant jumps; 28 focused selection/position checks pass with native scroll behavior |
| F28 | P2 | Fixture readiness accepted an unrelated listener while its own Synapse later failed; reproduced with the installed server and no accounts | Closed; readiness requires a fresh per-start nonce from the owned configuration, rejects redirects/proxies and cleans failed children/logs; unit and installed-Synapse regressions pass |
| F29 | P3 | Unlinking an unread credential FIFO left its writer thread blocked until parent exit | Closed; nonblocking open/write retries are explicitly cancellable without expiring slow builds; cleanup joins writers and removes private paths; delayed-reader/backpressure regressions pass |

F28/F29 record the original pre-migration fixes and tests. Their Dart
replacements retain the owned-readiness and cancellable-IPC requirements but
need a separately recorded result; the historical Synapse test is not a
Tuwunel acceptance pass.

The original sandbox/FIFO candidate was source-confirmed: the Python producer
used the stable main-app container while notification-lifecycle and replacement
fixtures used other signed identities. Existing artifact entitlements confirmed
the mismatch; actual sandbox denial was not executed. The Dart migration passes
each reidentified fixture's actual bundle identity to the private FIFO helper.
That corrects the source route; an authorized runtime check must still verify
sandboxed consumption without production credentials or desktop permission changes.

F26 requires a buggy/hostile or SDK-compatibility server response; no ordinary
room-member exploit is established. Ruma accepted 513- and 4,097-byte IDs, and a
516-character app anchor blocked unrelated persistence. Complete native sync
injection was source-traced. F27 uses actual headless macOS mouse events and
uniquely marked rows; the starting row was evicted after more than a viewport of
autoscroll, and Copy omitted it. F25's initial actual-class persistence failure
was proven while detached-refresh timing remained source evidence; the later
fix adds a real delayed SDK OAuth reproduction and passing shutdown assertions.

The initial application fix order was F25, F26, then F27. The implementation
above preserves SDK token/crypto ownership, OS credential storage and bounded UI
state.
Proof programs and their source hashes are retained locally under
`.tools/reviews/local-followup-20261103/`; bug-confirmation probes are not counted
as passing correctness regressions or added to the green routine suite.

Before the Dart migration, local check cleanup added a Python tooling wrapper
(46 fast tests) and `bash tool/check.sh --headless`. The current tooling wrapper
is `bash tool/check_tools.sh`; its replacement suite requires its own result.
The native headless mode runs Foundation gates
and compiles the nested AppKit test while explicitly skipping its window-based
runtime. The separate public-API adversarial suite passes TLS downgrade,
plaintext authenticity/timestamp/identity, search and SSO callback/replay cases.
Two installed-Synapse readiness tests passed in that earlier harness. No application, ABI or native
inputs changed in this pass; the verified `704ca4db4766` library was reused with
normal hook/hash verification. The earlier validation records retain their
original hashes; the check-script changes and new findings are recorded in the
[November 3 local follow-up record](benchmarks/local-followup-macos-arm64-20261103.json).

A storage inventory found 65 GB in the Rust target cache, 23 GB in `.tools`,
1.8 GB in the app build and 3 GB in the package's Dart tooling directory, with
74 GB free. These caches and private evidence were preserved; no broad generated
artifact deletion, Git commit, remote operation or alpha promotion was performed.

### Remediation decisions and limits

The changes use manual ABI 13. Authenticity is a typed SDK fact on timeline
messages, reply previews, thread previews, cached search, historical media and
incoming notifications. UI warnings survive those projections. Search uses the
verification metadata of the edit that supplies the displayed text. Unresolved
encrypted notification/embedded-reply previews get a conservative warning.
Ambiguous display names include the full Matrix identity, with an additional
visible identity where a narrow username column would hide it. Invalid Matrix
milliseconds retain the message and show an unknown time; they do not poison an
entire stream batch. This addresses security-review S1, S3 and S4 without moving
crypto decisions into Flutter.

Login responses cannot replace the destination chosen before authentication
(`respect_login_well_known(false)`, S2). Legacy SSO adds a random per-attempt
callback value; missing, wrong and duplicate values fail before consuming the
attempt. Completed/cancelled attempts remain single use. OAuth still uses the
SDK's state/PKCE flow. A failed token exchange deliberately requires a new browser
attempt: replaying a possibly consumed login token is unsafe, and resetting the
attempt would mask that uncertainty. The UI keeps a clear restart action.

The SDK's identity-based recipient strategy replaces `AllDevices`: only devices
signed by their owner's identity receive new keys. This requires our own device
to be verified and excludes recipients with no cross-signing identity. The
account panel and verification notice describe that consequence. No silent
compatibility fallback or trust bypass is provided. Existing encrypted history
and SDK recovery/SAS remain available. This is owner signature checking, not a
claim that every recipient identity has been verified out of band.

Workspace admission and disk validation share explicit budgets: 256 drafts,
64 KiB UTF-8 per draft, 2 MiB of encoded draft JSON, 2 MiB of composition JSON,
16 MiB clear workspace and 24 MiB encrypted file. The SDK's 32 KB send limit is
separate. Excess edits keep the previous text and report capacity before changing
state. The encrypted format/domain and versions 1–4 remain compatible. Automatic
save retries remain active; quit and logout use checked flushes. A failed quit
save offers retry, keep open or explicit discard. Read-progress capacity remains
bounded and a failed save is visible; this is not unlimited local storage.

Failed sign-in cleanup removes only the fresh random account directory before
any Keychain write could reference it, including rejected credentials, failed
discovery and cancelled browser attempts. Existing stores are never removed.
Once a Keychain write begins, the store is preserved even if saving reports a
failure, because the write outcome may be uncertain. Filesystem deletion failure
can still leave a protected unreferenced directory; the original error is kept.
Restore requires both SDK SQLite databases, including SQLite
headers, before opening them; missing or header-corrupt local data must be recovered from a
backup or signed in as a new device, never silently replaced under the old ID.

A rejecting pane disposal cannot poison subsequent opens/closes. Room-close
failure ends loading and allows retry; clearing a room still cancels its stream.
Root teardown attempts every native/subscription cleanup even after an earlier
failure. Logout clears the authenticated UI after server logout even if local
teardown rejects. Stream adapters preserve typed error categories and cancellation;
unexpected closed/storage errors are stopped, authentication/expiration requires
sign-in, and network failures reconnect. Queue enablement, retry and shutdown share
a mutex and recheck cancellation under that mutex (S6).

The native audit compares runtime sections, imports/exports, fixup/export payloads,
dependencies and remaining loader commands against a full-hash verified source
artifact before loading it (S5). It permits only the known framework install-name,
local-symbol stripping and signature transformations. It does not accept an
allowlisted dependency name as proof of identity. `DNIX_ANY_XCODE=1` is rejected
including cached builds. Release enables hardened runtime and excludes debugger
entitlements; packaging checks the produced signature and entitlements. Local
ad-hoc signing remains local signing; distribution signing/notarization is not
claimed. An actual hardened release launch failed because the Flutter framework
and ad-hoc executable have different Team IDs; re-signing both ad hoc did not
satisfy the loader, and this machine has zero valid signing identities. The
private prototype therefore records a library-validation exception while keeping
hardened runtime, no debugger/JIT/injection exceptions and mandatory native hash
audits. Packaging exposes that exception and refuses to retain it with a real
signing identity. Full distribution hardening requires signing every embedded
component with the same Developer ID, removing this exception and notarizing;
none of that external distribution work is authorized here. See
[Apple's library-validation policy](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.cs.disable-library-validation).
`tool/run.sh` explicitly finalizes/audits the produced app before launch,
so Xcode's advisory post-action status is no longer the supported launch gate.

Control-key application shortcuts are omitted on macOS so native text editing
wins; Command shortcuts remain. The desktop plugin now owns the original root
controller as an AppKit child and restores it on disposal. It no longer requires
an app-held extra strong reference. Preview privacy continues to mean hidden
message content: opaque room/event routing identifiers and deduplication markers
remain in OS notification storage. The preference text discloses that scope.
Hiding Matrix IDs from OS routing storage would require an app-owned encrypted
routing lookup that survives cold launches; that is a possible additional privacy
feature. The present preference promises visible-content privacy explicitly.
Disable notifications to avoid OS notification metadata altogether.

Native request buffers and VM-owned reply buffers are zeroized when their actual
owners release them. Passwords, store keys, recovery inputs and serialized restore
inputs use zeroizing Rust owners. Dart immutable strings, SDK-owned tokens and OS
copies cannot be reliably wiped by this bridge; no total memory-erasure guarantee
is made. Opt-in diagnostics (`BLOAT_CORE_DIAGNOSTICS=1`) emit at most 100 operation
numbers/categories/retry flags, with no SDK response bodies, IDs or input text.
This aids failure localization while deliberately limiting detailed remote-error
logging. Never enable raw SDK tracing as a production substitute.

Every vendored crate has a reproducible patch against a pinned crates.io archive.
`tool/sdk_patches.dart` verifies the archive hash and exact reconstructed tree;
`--offline` uses an existing verified archive. Without a local cache it downloads
only the public upstream archive and verifies it before extraction. The desktop
suite compiles its capture helper. The headless engine fixture builds a fresh
owned app bundle rather than merging old frameworks (which retained a removed
font and invalidated its signature), and verifies the copied source bundle.
The former Synapse fixtures used Python hash locks and source-build backends;
that setup is retired. Current Dart tooling source-builds Tuwunel with a verified
source hash and locked Cargo graph. Fixture secrets use private stdin
or one-use named pipes in the app container's cache. Pipe paths are
non-secret, access is restricted to the current user and no plaintext payload is
stored on disk. Child environments carry only the pipe path; normal startup
never reads it. A historical Python-to-Bloat Keychain fixture prompted for
cross-application access and was replaced, not treated as passing acceptance.
Ignored Rust build caches are not source artifacts; their size is a local cleanup
choice, not a repository leak. No cache deletion is needed to fix the code.

The global DM-creation mutex is retained because it serializes the check/create
sequence and prevents duplicate rooms. A per-peer lock would be a measured
concurrency improvement, not a correctness fix. Inactive-room receipt timelines
are retained to use SDK event ordering rather than compare opaque event IDs.
Reprojecting the bounded 500-message window retains SDK push/read correctness;
current measured p99 passes. Optimize these paths only against a failing workload
and a correctness regression. The loopback-only custom test CA remains runtime
opt-in: it requires a loopback initial homeserver, rejects a direct remote homeserver and
keeps certificate/hostname verification enabled. It is an explicitly configured
process trust root for fixtures, not a restriction on all SDK discovery/redirect
destinations; it must not be set for a normal account. A separate compiled test library
would complicate testing the shipped artifact; no remote TLS bypass was found.

## Next: UI regressions and private-alpha gates

User-reported UI regressions take priority over the remaining hardening work:

1. Reproduce and fix controls that retain an unintended highlight after a click.
   Cover pointer press/release, focus, menus and subsequent clicks in widget
   tests. Preserve visible keyboard focus and meaningful selected navigation
   states; do not assume the cause before reproducing it.
2. Restore reliable resizing of the conversation-list sidebar beside the Spaces
   rail. Check hit testing and overlapping widgets, minimum/maximum widths and
   encrypted workspace restoration. Verify actual pointer dragging in the shell.
3. Clean up the sidebar/chat-header junction: remove the dark strip and unwanted
   full-height divider treatment. Keep the username divider and the newly visible
   right-inspector resize divider. Check light/dark palettes and narrow windows.

Then continue the remaining private-alpha gates, in this order:

4. Search/history/read-state stress across cold restores, reconnects, limited
   sync windows and simultaneous room/thread traffic. Investigate the earlier
   intermittent sustained-media observation failure with a controlled fixture;
   an unchanged passing rerun does not establish its cause.
5. Longer media and memory-retention runs with historical browsing, key recovery,
   preview disposal and queued transfers. The one-minute rendering record is
   not a long-term retention result.
6. Broader homeserver implementation coverage beyond the recorded local providers.
7. Physical macOS sleep/wake and deferred lock-screen notification acceptance
   when a suitable host and authenticated unlock are available.

Items 1–3 are implemented and regression-tested. Pointer-opened menus preserve
pointer focus on dismissal while subsequent keyboard navigation restores a
visible focus ring. The left resize handle now has full-height hit geometry,
overlays the seam without a layout gap, and restores its encrypted saved width.
Sidebar and chat headers meet on the same material across all five palettes.

The extended reliability batch now uses a stricter item 4 audit: every expected
message ID must appear exactly once with its decrypted body in the existing live
timeline after SDK backfill. Cached search and fresh event contexts cannot heal
or substitute for that check. This reproduced omissions that the earlier
cache/context audit did not catch. Private SDK patches now retain write locks
through publication, pair timeline initialization with its original subscription
snapshot, and clear hidden remote metadata while preserving pending local sends.
Controlled regressions fail on the original code and pass with these fixes.
Three independent source compilations match the pinned native hash. Twenty
fresh-store strict history repetitions pass. The two-hour headless campaign
completed 96 runs, all passing, over 7,223 seconds of test execution. The growing
foreground UI result is tracked separately in the
[private alpha record](benchmarks/private-alpha-hardening-macos-arm64-20261101.json).

Item 5 now also passes a 3,607-second growing-account release UI run with the
normal Flutter binding: 450 cycles, 1,800 incoming texts, 90 thread replies, 450
exact search selections and 29 encrypted queue recoveries. All 453 media
preview/disposal checks pass, reaching page 29. There are no runtime errors or
focus losses. Of 113,581 frames, one build and two raster timings exceed 16.7 ms;
the 99% frame budget passes. Observed decrypted-model-to-frame p99 is 21 ms.
RSS rises from about 225 to 250 MiB while the dataset grows; this does not
establish a leak-free heap. The earlier 604-second fixed-data result remains
separate.

The extended batch also found and fixed an idle cached-search cancellation
stall in Bloat's stream adapter, with a failing-before/passing-after regression.
A deep-history fixture reproduced a 16-page media scan ceiling; its bounded scan
now reaches the actual seeded images. One earlier UI test stopped with a generic
StateError during search. Its cause remains undetermined: the instrumented
10-minute diagnostic and full hour did not reproduce it. Failed attempts remain
in the record, with expanded failure codes and exposure diagnostics for future
runs.

The normal local alpha is available at `.tools/alpha/current/Bloat.app`, with a
complete previous slot and local zip archive. Actual SIGKILL/replacement recovery
passes with identical signed app bytes. Signature, entry-point, ABI and locked
native-section audits pass; no upload or repository-host operation is involved.

Item 6 adds pinned, source-built Dendrite 0.15.2 coverage: encrypted sync, queued
file bytes, exact history/search, cold restore, unchanged read markers and
public-ABI recovery pass. Individual thread replies/edits/files work; the provider
lacks the overview endpoint. Bloat reports that capability limit clearly, and its
typed error is verified through the public ABI. Full thread-directory pagination
is not certified on this server.

Physical sleep and visible lock-screen acceptance (item 7) still need a suitable
host. The current virtual Mac's prior physical-sleep attempts produced no OS
sleep/wake transition. A real lock-screen run passes native delivery, private
content, authenticated unlock and subsequent read/badge cleanup; its screenshot
shows no alert. A follow-up confirms an unlocked banner but also shows no locked
alert, then times out at the authenticated-unlock step. It is no longer running;
normal Debug, Profile and Release builds were restored and verified. Visible
lock-screen presentation is not a pass. The user has deferred further physical
power/visible lock-screen checks; continue history, soak and private packaging
work without locking the desktop. AppKit focus/window notifications and
UNUserNotificationCenter remain the native integration. Work remains local/private.

## Search, grouping and history reliability batch (2026-10-31)

- Search selections uncover a covered main conversation. Superseded cross-room
  thread opens cannot replace a newer search/room selection. Navigation outside
  the current Space reveals All conversations so the selected room stays findable.
- Late key recovery repositions the requested result using decrypted geometry;
  deliberate user scrolling cancels that correction. Existing bounded SDK event
  contexts and native scrolling remain authoritative.
- A compact joined-Spaces rail replaces the Space dropdown. The inspector has
  a visible resize divider and direct Threads, People, Info and Media sections.
- Shared media browses server history through SDK-decrypted, bounded pages,
  including files beyond active timeline windows. Metadata paging does not
  advance receipts; previews are opt-in and release their image buffers when
  unmounted. Cold receipt restore, navigation geometry and media failures have
  additional regression coverage.
- The native transport is ABI 12, adding room-media pagination. Continue the
  encrypted history/media/search, source reproducibility and release rendering
  checks recorded in development status. Additional homeserver implementations
  and physical Mac power acceptance remain separate, open gates.

## Inspector interaction and thread-completion batch (2026-10-31)

- Implemented the agreed navigation rules without replacing the existing chat
  layout: Threads opens overview, Back returns there, Close closes the inspector,
  same-thread selection preserves context, and links/quotes use the correct pane.
  Revealing the original in a narrow window retains the thread while uncovering
  the main conversation; self-root IDs do not misroute originals as replies.
- Thread attachments use SDK encryption and the durable queue, including native
  paste/drop and offline delivery after the view closes. Unread/mention badges
  use SDK cached thread receipt counts and refresh after read acknowledgements.
  Older thread history advances through
  bounded event contexts beyond the first 500-row window.
- Room details, members/settings and loaded shared media share the inspector.
  Forms survive page switches, and hidden content does not claim read exposure.
  Shared media currently covers loaded history, not a full-room media directory.
- Started private-alpha hardening with real encrypted multi-page/520-reply,
  media/queue, cancellation, read reconciliation and independent-client checks.
  Additional provider coverage, long-term media retention and the previously
  recorded physical Mac checks remain future acceptance work. Interactive UI
  review is deferred at the user's request; automated checks continue locally.

See [development status](development.md#inspector-navigation-and-thread-completion)
for validation and scope. This preceding batch used manual transport ABI 11.

## Completed native UI and thread sidebar (2026-10-31)

Bloat and Glass now use Cupertino/Glass/widgets APIs and Cupertino icons, with
no Material imports. Queued messages no longer inherit null-ID target
highlighting; the sidebar hairline, toolbar capsule and changing start-of-history
caption are removed. The IRC username divider and native macOS input remain.
An unverified-device notice opens the existing recovery/SAS controls; it does
not suppress genuine trust warnings.

Threads open in a resizable **side panel beside the main conversation**. Both
timelines remain live, with independent drafts, anchors and read coverage. A
narrow window preserves the hidden room and clears its exposure. Thread links
route into the panel. Room switches do not wait for side-view cleanup. Native
ABI 10 shares SDK sync, crypto, queue and mutation locks through one bounded side
view; queued replies survive panel closure and parent shutdown cancels the view.

Validation: 203 Bloat tests, 65 Glass tests, 10 showcase tests, 12 Matrix-package
tests, 22 Rust tests, encrypted restore, the 19 process cases (18 initial passes
plus corrected strict history-fixture rerun), independent JS recovery/SAS/threads,
and the public-ABI concurrent-thread fixture pass. The actual encrypted macOS
workflow and 6 native bridge checks pass. Both native source builds match the
locked hash. The normal release rendering probe records 99.92% of builds and
100% of rasters within 16.667 ms. See [development](development.md) and
[performance](performance.md) for evidence and limits.

The sidebar now has a paginated room thread overview and individual thread
pages with a pinned original, back navigation and preserved drafts. Thread
replies and their local echoes appear only in their thread; starting messages
stay in the room. The directory includes roots outside the loaded room window.
Navigation targets, unread dividers and selected reactions use neutral paint
instead of blue message backgrounds. A cross-room thread inbox remains future
work; thread attachment sending is implemented in the newer batch above. Thread history now fills the existing bounded
window automatically; pointer activation keeps toolbar focus rings from sticking. The latest sidebar revision passes 213 app tests, 69 Glass tests, 12 package tests, 22 Rust
tests, the native encrypted workflow, six bridge checks, encrypted directory
pagination and independent Matrix JS interoperability. Flutter analysis and
Rust formatting/Clippy are clean. The figures above describe the preceding
concurrent-view batch; see development status for current details.

## Completed daily-use batch (2026-10-31)

1. **Implemented and checked.** Room-member lookup and keyboard mention completion; real Matrix mentions,
   including queued text, replies, edits and threads. Preserve native editing/IME.
2. **Implemented and checked.** Private encrypted-room creation, invitations and permission-aware name/topic
   settings. Rust and the server must enforce permissions independently of UI.
3. **Network/media checks pass.** Physical sleep/wake remains unverified: this
   `VirtualMac2,1` session refused `pmset sleepnow` (0xe00002e2); System Events
   and the Apple-menu request produced no OS sleep/wake events or sleep UUID.
   The user authorized the attempt. Retry on a host that performs real sleep;
   the fixture requires observed will-sleep/did-wake events and supports cancel.
4. **Comparison and federation checks pass.** SDK Sliding Sync and the existing
   classic owner exchange encrypted traffic, and two local TLS homeservers
   federate text and media. Production retains classic sync; an isolated service
   comparison does not establish safe migration of an existing sync owner.

## Completed UI and maintenance batch (2026-10-31)

Complete these in order, locally in this private checkout:

1. **UI pass implemented and checked.** Clean up Bloat's Glass integration and native macOS layout. Preserve the IRC
   columns, platform scrolling, five palettes, keyboard/IME behavior and read fences.
2. **Implemented and checked.** Scale coverage includes the 30-minute real
   1,000-room soak, normal release UI stress with 100,000 virtual history/500
   displayed rows, encrypted burst traffic, five offline cached launches,
   five-minute normal idle CPU and the final ABI 7 1,000-room/500-message
   encrypted regression. See [performance results](performance.md).
3. **Implemented and checked.** Media cache usage/removal preserves crypto,
   drafts and the durable send queue, including offline pending uploads.
4. **Implemented and checked.** Cached-message search reports coverage/limits,
   reads the protected SDK cache and follows edits/redactions, including bundles.
5. **Implemented and checked.** Account-device listing reports SDK trust and
   safely revokes other devices with supported password UIA. Current-device
   removal is blocked. Unsupported authentication methods use account management.

The UI cleanup has priority; it is not a replacement for the four later items.
Do not interact with GitHub or use a production account as a test fixture.

## Product requirements

- Show cached rooms and recent messages before waiting for the network.
- Keep typing, scrolling, selection, and room switching responsive during sync.
- Use a compact IRC timeline with a resizable username column and preserve
  native macOS scrolling conventions, including trackpad momentum and elastic
  edges.
- Give each outgoing message a visible state and a useful recovery action.
- Preserve session identity, encryption keys, drafts, and queued sends on restart.
- Handle sleep, network loss, expired sessions, and missing keys explicitly.
- Support keyboard navigation, selectable text, context menus, screen readers,
  text scaling, and familiar platform shortcuts from the first usable build.
- Prefer a compact interface with readable typography, adjustable density,
  light/dark themes, and clear unread indicators. Keep motion brief and optional.

Use a desktop layout with an optional space rail, a resizable room list, and the
active conversation. Open room details and threads in an optional side panel.
Keep the composer visible, preserve room scroll positions, and provide a
keyboard room switcher. Make send-on-Enter behavior configurable and support
Shift+Enter for multiline messages.

## Release scope

The first private alpha covers the encrypted messaging loop. The first public
beta adds the features needed to use Bloat as a daily desktop chat client.

| Area | Private alpha | Public beta |
| --- | --- | --- |
| Accounts | One account; homeserver discovery; password login where offered; session restore; logout | Discovered browser SSO and OAuth flows; refresh and soft logout handling |
| Encryption | Encrypted send/receive; persistent crypto store; verify this device; existing backup recovery | Backup setup and status; recovery key flow; device list and trust changes |
| Rooms | Room list, DMs, unread counts; accept/decline invitations; start a DM; join/leave | Basic space navigation; room creation; room/member details and permissions |
| Timeline | Recent history, pagination, replies, edits, reactions, redactions; unread marker | Message permalinks and context loading; basic thread viewing and replies |
| Composer | Plain text, safe formatted text, multiline input, per-room drafts, send states and retry | Mentions, attachment paste/drop, upload progress and cancellation |
| Media | Safe placeholders and unsupported-event presentation | Encrypted image/file upload and download; thumbnails and bounded previews |
| Offline | Cached history; durable text send queue; reconnect | Durable attachment queue; recovery after sleep and long disconnections |
| Desktop | Keyboard room switcher; copy/select; context menus; window state | Notifications and click-through; unread badge; platform menus and close/quit behavior |
| Search | Room-name search | Local message search with an explicit cached-history scope |
| Compatibility | Tested modern Sliding Sync server | Classic sync fallback; tested password, legacy SSO, and OAuth server configurations |

Defer voice/video calls, screen sharing, bots/widgets, plugin systems, multiple
accounts, advanced room administration, and full-history search to later
releases. Display unsupported events intelligibly, including calls. These
features must not delay a reliable messaging foundation.

## Proposed architecture

```mermaid
flowchart TD
    UI[Flutter desktop interface] --> State[Scoped Dart view state]
    State --> Bridge[Typed asynchronous Dart and Rust bridge]
    Bridge --> Core[Bloat Rust core]
    Core --> SDK[Matrix SDK and UI services]
    SDK --> Server[Matrix homeserver]
    SDK --> Store[SDK SQLite stores]
    UI --> Platform[Desktop platform adapters]
    Platform --> Credentials[OS credential storage]
    Core --> AppData[Separate app data store]
```

| Component | Proposed choice and responsibility |
| --- | --- |
| UI | Flutter stable, pinned for reproducible builds; platform-aware desktop widgets and shortcuts |
| UI state | Immutable view models and scoped Flutter listenables initially; rebuild only affected views |
| Matrix engine | `matrix-sdk` and `matrix-sdk-ui`; Rust owns session lifecycle, sync, crypto, room state, and sending |
| Bridge | Private `bloat_matrix` package with typed commands, errors, and cancellable streams; manually managed C ABI, VM ports, bounded streams, and source-only dnix native assets |
| Persistence | SDK-managed SQLite for Matrix data; separate app storage for drafts and preferences |
| Platform services | Thin adapters for credential storage, notifications, file dialogs, links, and window behavior |
| Diagnostics | Bounded local logs with secrets and message content excluded; explicit diagnostic export |

The Rust SDK supplies sync, encryption, and room-state infrastructure and has
production client users. It is Apache-2.0 licensed. Reusing it lets Bloat focus
on desktop behavior and presentation. This is an architectural recommendation,
not evidence that Bloat will outperform another client. See the
[SDK overview](https://github.com/matrix-org/matrix-rust-sdk#readme).

The main alternative is the Dart `matrix` SDK, which offers a simpler Dart-facing
integration and lists AGPL-3.0 licensing. That requires a deliberate dependency
licensing decision for this MIT repository. Keep it as an alternative if the
Rust bridge proves disproportionately costly; do not implement two backends.
See the [Dart SDK package](https://pub.dev/packages/matrix).

The bridge adds native build and lifetime-management work. Use asynchronous Dart
calls for I/O and expensive Rust work; synchronous bridge calls can execute on
the Dart main thread. Batch updates and keep media bytes out of ordinary state
streams. See the [native ABI and build contract](native-ffi.md).

### Ownership and update flow

- Widgets depend on Bloat view models, never raw Matrix JSON or SDK objects.
- One Rust session owner coordinates sync, encryption, the send queue, and
  shutdown. Avoid separate competing sync loops or retry mechanisms.
- Start with `matrix-sdk-ui` services for timeline and room-list presentation.
  Map their updates into a stable, small Bloat API rather than binding the
  entire upstream SDK. The SDK exposes a high-level
  [timeline API](https://docs.rs/matrix-sdk-ui/latest/matrix_sdk_ui/timeline/index.html).
- Send an initial snapshot followed by ordered changes with subscription IDs,
  generations, and sequence numbers. On overflow or a missed sequence, request a
  fresh snapshot; never silently discard timeline changes.
- Cancel subscriptions on room changes and discard late updates from an older
  generation. Keep room summaries available without keeping every room's full
  timeline alive.
- Bound the Dart timeline window, decoded image cache, bridge queues, and
  inactive-room retention. Measure Rust-side retention too; lazy Flutter lists
  alone do not bound process memory.
- Keep SDK schemas under SDK ownership. Add application tables in a separate
  store; do not duplicate the full message database or modify SDK tables.

### Sync compatibility

`RoomListService` uses Sliding Sync, and `SyncService` coordinates room-list and
encryption sync. Neither should be assumed to provide classic sync fallback
automatically. Observe service errors and explicitly manage restart/offline
behavior. See the [room-list API](https://docs.rs/matrix-sdk-ui/0.19.1/matrix_sdk_ui/room_list_service/struct.RoomListService.html)
and [sync service documentation](https://docs.rs/matrix-sdk-ui/latest/matrix_sdk_ui/sync_service/index.html).

The prototype must test timeline behavior with classic `Client` sync as well as
Sliding Sync. Use one sync mode per session, selected through server capability
discovery. The private alpha may require Sliding Sync with a clear compatibility
message. Classic sync support is a public-beta gate; if upstream APIs make that
impractical, revise the architecture or explicitly narrow supported servers
before announcing beta support.

### Messaging and timeline correctness

- Use the SDK send queue as the authoritative outbox. Surface a pending local
  echo immediately, then reconcile it with the server event without changing
  its visual identity or duplicating the row.
- Distinguish preparing, queued, sending, accepted by server, and failed states.
  A read receipt is a separate signal; server acceptance does not imply reading
  or delivery to every federated recipient.
- Preserve transaction IDs when retrying a send. Matrix uses them for request
  idempotency. See [sending events](https://spec.matrix.org/latest/client-server-api/#put_matrixclientv3roomsroomidsendeventtypetxnid).
- Resume persisted queue tasks at startup, including rooms the user has not
  reopened. Handle blocked queues with visible retry/cancel actions. Verify
  crash recovery rather than assuming normal-shutdown behavior is sufficient.
  See the [SDK send queue](https://github.com/matrix-org/matrix-rust-sdk/blob/main/crates/matrix-sdk/src/send_queue/mod.rs).
- Preserve the viewport anchor during history pagination, edits, late
  decryption, image resizing, and new messages. Follow new messages only when
  the user is already at the live end; otherwise show a jump-to-latest control.
- Treat pagination boundaries and missing history as explicit states. Support
  late keys, missing reply targets, redacted events, and unknown event types.
- Advance read markers only for content actually viewed in a focused room;
  throttle network updates and keep notification counts consistent with server state.

### Read state acceptance requirements

Read-state implementation now measures rendered message coverage and focus,
persists sparse unread gaps, and displays live public receipts. The following
requirements remain regression gates; SDK notification counts alone do not
establish which messages were viewed.

- Track per-room viewed positions using actual laid-out message visibility and
  window focus. Reading above the live end advances only through viewed content;
  newer unseen messages and gaps must not be silently cleared.
- Update local unread indicators, notification state, and Dock counts promptly
  after viewing. Persist pending read progress offline and reconcile through the
  SDK on reconnect; delayed snapshots must not restore already-cleared unread
  state or hide genuinely new messages. Event ordering comes from the timeline,
  never lexical event IDs or client wall-clock timestamps.
- Keep unread messages, mentions, the first-unread divider, and an explicit
  mark-unread reminder distinct. Treat reads from another device consistently.
- Display other users' public receipts against the correct message and update
  them without reopening the room. Keep sending public receipts configurable;
  local/private read progress must work when public sharing is disabled.
- Test partially visible messages, scrolling above the latest message, continuous
  arrivals, overlays, unfocused/minimized windows, offline viewing, restart,
  delayed/out-of-order updates, and reads on a second client. Verify receipt
  propagation and notification-count reconciliation against the local server.

### Next implementation order

Read-state and message-anchor regression checks now pass, including encrypted
macOS session restoration. SDK event-focused contexts now reach historical
messages outside the 500-row window without linear history loading.

1. Replies, edits, reactions, redactions, and retry/cancel controls are implemented
   through the SDK, with encrypted real-server, GUI, failure and crash checks.
   Keep these as regression gates while adding media.
2. Whole-app and real encrypted workloads now cover typing, sync bursts, history,
   reconnect and a 30-minute wall-clock exercise. Follow up the remaining frame
   misses and background test-frame waits described in the
   [encrypted performance report](performance-matrix-2026-10-29.md). Measure normal
   idle separately from the integration binding's forced frames.
3. Encrypted attachments, bounded opt-in previews, native paste/drop/pick/save,
   upload progress and durable retry/cancel/restart checks are implemented; see
   [media behavior and limits](encrypted-attachments.md).
4. Native permission revocation/restoration, real logout cleanup and isolated
   cold notification activation now have an OS baseline. The private
   [desktop-services plugin](../packages/desktop_services/README.md) has been
   extracted with typed APIs, bounded startup actions and native privacy guards.
   Post-extraction OS reruns and the remaining presentation cases are tracked in
   the [macOS acceptance record](macos-notification-acceptance.md).
5. Historical event navigation is implemented for notifications, quotes and
   Matrix links. Historical Keycloak/Synapse checks covered cancellation, token
   rotation and expired-session restore. Revalidate the Dart/Tuwunel issuer
   topology, delegated OAuth and native presentation before expanding auth claims.

### Authentication and local data

Discover the homeserver and offered authentication flows. Use the system browser
for SSO/OAuth and validate callbacks and OAuth state through the SDK-supported
flow. Keep passwords out of persistent storage. The SDK has distinct
[Matrix and OAuth authentication APIs](https://docs.rs/matrix-sdk/latest/matrix_sdk/authentication/index.html).

Persist the matching session, device identity, and crypto store. Restore the
existing device on launch instead of logging in as a new device each time.
Build verification, key backup recovery, and actionable missing-key states into
onboarding. Never silently reset crypto to clear an error. See the
[SDK encryption and restoration guidance](https://docs.rs/matrix-sdk/latest/matrix_sdk/encryption/index.html).

Keep tokens and local store secrets in OS credential storage. If that storage is
unavailable, show an actionable error instead of falling back to plaintext.
Verify encryption coverage for the selected SDK's state, crypto, event, and media
stores; a store secret does not justify claiming that every cache is encrypted.
Define draft, search-index, thumbnail, and temporary-download protection before
persisting encrypted-room plaintext. Clear those stores on logout after handling
pending sends and explaining any recovery consequence.

Render formatted messages through an allowlist, handle links deliberately, and
bound automatic media downloads. Notifications should offer a hidden-preview
mode. Diagnostics must exclude tokens, recovery material, message bodies, and
decrypted attachments.

## Performance targets

These are proposed acceptance targets, not measured results. Milestone 0 records
a reference machine, OS, display refresh rate, build mode, fixture, and measurement
method. Change a target only with recorded evidence and a product decision.

| Measurement | Initial target |
| --- | --- |
| Warm launch to interactive cached room list | p95 below 1 second, independent of network availability |
| Select room to cached recent messages | p95 below 150 ms |
| Send action to pending local echo | p95 below 50 ms, independent of server acknowledgement |
| Timeline scroll on a 60 Hz display | At least 99% of measured frames meet the 16.7 ms build/raster budget |
| High-refresh display | Measure at 120 Hz separately against an 8.3 ms budget |
| Quiescent CPU after catch-up | Average below 1% of one logical core over five minutes |
| Settled process memory for the text fixture | Below 300 MiB RSS, including Dart and Rust allocations |
| Repeated room switches and pagination | Memory plateaus after caches settle; no sustained growth over a 30-minute run |

Use a repeatable fixture with 1,000 room summaries and a room containing 100,000
historical text events, loading a bounded window. Add a separate media-heavy
fixture and a burst of 100 incoming events/second for 30 seconds. Include sync,
decryption, pagination, and edits while typing and scrolling. Real-server runs
must supplement synthetic UI fixtures; first-sync timings should be reported
separately from cached startup.

Profile Flutter in profile mode and measure startup/resources in release builds.
Record UI and raster timings, bridge throughput, process memory, CPU, and catch-up
duration. Compare Element only on the same machine, account dataset, server,
cache condition, and workload before making a comparative performance claim.
Flutter recommends profiling outside debug mode and building long lists lazily:
[performance tooling](https://docs.flutter.dev/tools/devtools/performance) and
[rendering guidance](https://docs.flutter.dev/perf/best-practices).

## Implementation milestones

### 0. Prove the SDK and bridge

Build a narrow Flutter/Rust prototype before committing to a broad feature set.

- Build the bridge on macOS and smoke-build native artifacts on Linux/Windows
  runners. Confirm stream cancellation, error propagation, and shutdown.
- Log into a test homeserver, list rooms, exchange encrypted text with another
  client, verify the device, and decrypt history after restarting.
- Disconnect, enqueue messages, terminate the process, restart, and reconnect.
  Check queue restoration, ordering, stable local echoes, and duplicate sends.
- Probe Sliding Sync and classic sync, including encryption and timeline APIs.
- Prove browser authentication/callback integration against a representative
  OAuth server; document legacy SSO integration requirements.
- Verify credential storage, SDK store protection, and the behavior of a locked
  or unavailable credential store.
- Run initial timeline and memory fixtures; inspect SDK retention and bridge
  update volume. Record risks and baseline measurements.
- Pin released SDK and bridge versions, the manual ABI version,
  Flutter, and a project-specific Rust toolchain. Commit lockfiles.

The inspected machine has Flutter 3.47.2 / Dart 3.13.2 and Rust 1.89.0. The SDK's
inspected `main` branch declares Rust 1.96, so verify the chosen release's minimum
and pin an adequate project toolchain before building; do not rely on the
currently installed compiler. See the [SDK workspace manifest](https://github.com/matrix-org/matrix-rust-sdk/blob/main/Cargo.toml).

Exit: a reproducible encrypted conversation survives restart, the bridge stays
responsive under load, and a short architecture decision records compatibility,
build requirements, retention limits, and remaining work. Revisit the SDK choice
here if the evidence fails.

### 1. Build the application foundation and encrypted chat loop

Create the desktop shell, settings, themes, typed core boundary, and session
lifecycle. Connect real room summaries and a recent-message timeline. Implement
secure session restore, device verification, existing-backup recovery, and logout.
Use fixture data to iterate on layout while keeping the real encrypted path
working. Add formatting, analysis, Rust checks, and desktop build CI.

Exit: start Bloat, sign in, verify/recover, open an encrypted room, send/receive,
quit, and reopen with the same device and readable cached history.

### 2. Make messaging and the timeline dependable

Implement pagination and viewport anchoring; replies, edits, reactions and
redactions; drafts; retry/cancel; invitations; DM creation and room join/leave.
Add the room switcher, keyboard focus, selection, context menus, and readable
offline/error states. Handle event gaps, late decryption, and interrupted sync.

Exit: the private alpha passes send/restart/reconnect scenarios and the timeline
performance targets while new events arrive. Complete a keyboard-only and basic
screen-reader pass before distributing the alpha.

### 3. Complete the daily desktop workflow

Add images/files, attachment persistence, previews, notification rules and
click-through, badges, space navigation, room/member details, and basic threads.
Complete browser authentication, refresh/soft logout, backup setup, and device
management. Implement classic sync fallback and local search over cached history,
including its plaintext-at-rest policy and redaction handling.

Spell check in the message field is still to do on the desktop. On iOS and
Android, the composer uses the platform spell checker that Flutter exposes.
Flutter has none on macOS, Windows or Linux, so the desktop needs a
`SpellCheckService` backed by `desktop_services`: `NSSpellChecker` on macOS,
the Windows spell-checking API, and a library such as Enchant or Hunspell on
Linux. Keep misspellings and suggestions out of logs, since they are message
text.

Exit: the beta feature table is complete and interoperability checks pass against
another established client and the supported authentication/sync configurations.
Notifications and media work across reconnects without duplicates or lost sends.

### 4. Harden and package public releases

Run long-session and failure tests, close performance regressions, and test store
upgrades from the previous build. Provide bounded cache controls and useful
diagnostics. Validate platform-specific focus, input methods, notifications,
links, window lifecycle, and accessibility on all supported desktops.

Start with signed/notarized macOS distribution, then Windows and Linux packages
as their platform acceptance checks pass. Fix package formats and architecture
coverage after confirming platform priority. Use explicit releases and manual
downloads initially; automatic updating is a separate implementation task.

Exit: reproducible release artifacts, documented installation and recovery, and
recorded functional/performance results for every platform advertised as supported.

## Validation strategy

| Layer | Meaningful checks |
| --- | --- |
| Rust core | Session lifecycle; outbox restoration; error/retry classification; sync restart; store upgrades |
| Bridge | Ordered batches; reset after overflow; stale subscription rejection; cancellation; typed errors |
| Flutter | Scroll anchoring after pagination/edits/decryption; stable local echoes; focus; draft restoration |
| Real Matrix integration | Two clients; encrypted rooms; backup recovery; edits/reactions/redactions; both sync modes and supported auth flows |
| Failure scenarios | Server accepts send but response is lost; rate limit; process killed mid-send; expired token; sleep/wake; missing keys; disk full |
| Performance | Cached startup; busy-room scrolling; typing during catch-up; media cache limits; 30-minute memory soak |
| Desktop release | Installation and upgrades; credentials; notifications; file drop/paste; Unicode/IME; keyboard and screen-reader navigation |

Use disposable test accounts and seeded fixtures. Keep routine tests independent
of production servers. Treat real-client interoperability and encrypted recovery
as required checks; successful mocks are insufficient evidence for those flows.

## Repository layout

```text
pubspec.yaml             # Pub workspace and shared dependency resolution
apps/bloat/
  lib/                   # Flutter app, UI state and platform policy
  test/
  integration_test/
  macos/ linux/ windows/
packages/bloat_matrix/
  lib/bloat_matrix.dart # Package-owned public Dart API
  lib/src/               # API adapter, values and private manual bindings
  lib/transport_benchmark.dart # Production-transport fixture API
  rust/                  # Matrix Rust SDK core and shared benchmark fixtures
  hook/build.dart        # Source-only dnix native asset build
  benchmark/             # AOT transport measurements
  test/
packages/desktop_services/ # Reusable typed desktop OS mechanics
  lib/desktop_services.dart # Stable public API
  lib/src/                # Shared models and typed platform-channel client
  macos/                  # Current native implementation; other OS ports pending
  test/                   # API contracts and native ownership/state gates
packages/glass/           # Shared UI materials/controls, adopted by Bloat
  lib/                   # Flutter glass materials and controls
  example/               # Isolated Glass showcase app
tool/                    # Local checks, Matrix fixture, benchmarks
docs/
```

Keep manual FFI handles behind package-owned values and wrappers. Bloat
retains credential and notification policy, drafts and presentation. Reusable
OS mechanics stay in `desktop_services`; app preferences and process lifecycle
remain with Bloat's native runners. Native
builds use the pinned dnix Nix library and mandatory hashes; see
`docs/native-ffi.md`. Historical FRB comparisons remain in
`docs/transport-benchmarks.md`.

## First implementation tasks

1. Scaffold Flutter desktop targets in this repository and preserve the MIT
   license and project identity.
2. Add a minimal Rust core and manual asynchronous ABI with an asynchronous command,
   ordered update stream, and explicit cancellation.
3. Pin toolchains/dependencies and establish native build checks for all three
   desktop platforms.
4. Implement the milestone 0 encrypted send/receive and persisted-session probe.
5. Add a timeline fixture and collect the initial rendering/resource measurements.
6. Record the SDK decision and supported-server requirements before expanding
   the application.
