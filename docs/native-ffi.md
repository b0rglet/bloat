# Native build and ABI

Current review remediation uses **ABI 17**, making device-removal authentication
an owned, single-use attempt instead of a timed challenge cache.
Version 16 added a skipped-item count to room media pages so one invalid
attachment revision does not block other items.
Version 15 added an optional thread root to incoming notifications so visibility
checks distinguish a thread from its room.
Version 14 added opaque attachment revisions, revision-bound downloads and
checked shutdown operations. Version 13 added SDK
authenticity facts to message/quote/thread/search/media/notification records. Rust writers and private
Dart readers advance together; older native libraries are rejected. Historical
ABI numbers below describe their original validation records.

Repository tooling now uses direct Dart entrypoints (`dart tool/<name>.dart`);
Python execution and fixture Python environments are prohibited. The disposable
server tooling source-builds Tuwunel 1.9.4 through `setup_tuwunel.dart` with its
pinned source hash and locked Cargo graph. That server build is separate from
the source-only Bloat native asset described here and changes no ABI/native
inputs or `dnix.lock`. Historical Synapse/MAS validation below is retained as
historical evidence, not a pass for the Dart/Tuwunel replacements. See the
[tooling migration commands](development.md#dart-only-tooling-migration-2026-11-03).

`bloat_matrix` uses a manually maintained asynchronous C ABI over the Matrix
Rust SDK. Its public Dart models and API remain independent of the transport.
There is no FRB runtime, generator, generated binding tree, or second backend.
Rust keeps ownership of SDK sync, crypto, SQLite, and the durable send queue.

## Source-only dnix

The package flake calls the build library from
[cypherstack/dnix](https://github.com/cypherstack/dnix) at commit
`2fd2ed73b9037fe11436f2cde832d7e28d672fa9`. `flake.lock` pins its transitive Nix
inputs. `dnix.json` pins Rust 1.99.1 and Xcode 27.0 / build 27A266a. `Cargo.lock`
pins the Rust dependencies. This uses dnix's Nix library directly, without its
Dart prebuilt/download modes, GitHub release tooling, or an implicit dev mode.

The Flutter/Dart native asset hook always requires a valid `dnix.lock`, a hash
for the target, and a matching native library. It builds from local source and
compares SHA-256 before bundling. Later hook runs can reuse a local source-built
artifact keyed by the complete native inputs, rechecking its hash every time.
A missing lock, missing target, or hash mismatch fails the build. Nothing is
downloaded from Bloat releases, uploaded, published, or pushed. Nix can still
fetch its ordinary pinned toolchains and dependency cache. Remote builders are
disabled by the local launcher.

Nix flakes include locally Git-tracked inputs. Stage the Rust sources, config,
and flake files locally before building; no commit or remote operation is
required. The build refuses omitted native inputs. Toolchain/config/source
changes require deliberately updating the native hash and verifying a second
independent compilation:

```sh
cd packages/bloat_matrix
# Run these scripts directly; dart run would invoke the hook first.
dart tool/update_native_lock.dart aarch64-apple-darwin
dart tool/verify_native.dart aarch64-apple-darwin
```

`verify_native.dart` bypasses the package's local artifact cache and does not
update the lock. On Apple targets this runs the source compiler again. On
non-Apple targets it first ensures a reference derivation exists, then runs
`nix build --rebuild` to compile it again and compare outputs. This applies to
the Windows/WSL handoff as well. Keep the resulting lock under version control.
A hash verifies byte reproducibility against this project's reference; it is
not a signature or a
claim that the entire Flutter application is reproducible.

Source builds require Nix on Linux or an Apple Silicon Mac, or Nix in WSL2 on
a Windows development host. Apple targets also require the exact configured
Xcode locally. Windows x86_64 and ARM64 map to separate MSVC targets and lock
entries; neither architecture can reuse the other's DLL. Targets without a
reference hash fail before compilation.

The custom Windows hook adapts dnix's source handoff and retains mandatory hash
checks. It snapshots tracked native working files, preserving Git executable
modes and source bytes, then builds from Linux storage inside WSL. The snapshot
excludes `.git`, application files and build products, so Windows worktree
pointers cannot escape into Linux. Native symlinks are rejected until explicit
snapshot handling exists. A fresh output is atomically copied back, verified
and placed in an architecture-specific cache. Remote builders and flake lock
updates are disabled. `wsl_distribution` is an optional package hook setting;
otherwise WSL's default distribution is used.

Windows runtime validation is still outstanding on both architectures. See the
[Windows WIP and acceptance gates](windows-support.md#build-path-source-only-wsl-integration)
for commands, host requirements and current build evidence. WSL is a build
dependency only; shipping Bloat must not require it.

## HTTP transport

Account requests and the bounded media downloader share the user agent,
TLS 1.2 minimum, HTTPS requirement outside loopback, and validated extra roots.
The opt-in loopback fixture CA reaches both clients without changing OS trust
or disabling certificate/hostname checks. Account requests retain a 30-second
timeout and same-origin redirects. Media still refuses all redirects, uses a
15-second connect timeout and 120-second request timeout, allows two concurrent
downloads, and caps a download at 16 MiB. SDK token refresh, decryption and
encrypted media caching retain their existing ownership. This change keeps
ABI 17 and the dependency graph unchanged.

The [A11 validation record](benchmarks/media-transport-macos-arm64-20261105.json)
contains the native build hashes, TLS and encrypted-media checks, test counts,
release audit and coverage limits.

## ABI ownership

The native library is `bloat_core`, the package is `bloat_matrix`, and the
exported C symbols use the prefix `bloat_`. The wire schema
is version 17, adding owned device-removal attempts. Version 16 added
skipped-item counts to room media pages. Version 15 added
thread scope to incoming notifications. Version 14 added
attachment revisions and the shutdown preparation/cancel operations. Version 13 added SDK authenticity metadata to messages, previews,
search, media and notifications. Version 12 added SDK-decrypted room-media pages,
thread read counts and durable thread media.

`rust/include/bloat_matrix.h` and `lib/src/ffi/bindings.dart` describe the small
ABI. Operations are dispatched on Tokio and never run SDK I/O on the UI isolate.
Numeric resource IDs name sessions, browser flows, and verifications. Explicit
`dispose()` and Dart native finalizers both release them idempotently. SDK
cleanup runs inside the owning Tokio runtime. Async jobs retain their Dart
owner; disposing an owner also cancels its outstanding jobs.

A single-result call completes from one native port message. Streams permit
four unacknowledged buffers. Pausing postpones decoding and acknowledgement;
cancelling releases pending buffers and waits for a terminal message after
native subscription cleanup. Existing timeline generation/sequence checks
remain in the SDK adapter and app.

`ChatSession.createTimelineView()` (operation 86) opens one bounded side view.
It clones the SDK Client handle and shares sync, encryption, the durable queue,
room mutation locks and read serialization. It creates no additional SDK event
handlers or sync owner. Each view has independent timeline generations, active
items and bounded timeline cache. The native dispatcher rejects account, room
management and sync operations on a view handle. View shutdown/disposal cancels
only its presentation; parent shutdown also cancels the child. Closing a view
never disables the SDK send queue. Reply ownership and four-buffer stream flow
control are unchanged. A released view slot cannot be decremented twice.

Closing a timeline subscription stops delivery to Flutter. Each presentation
owner keeps a small LRU of three live SDK timelines and one event context, so
revisiting a room preserves its loaded history without reconstructing/decrypting
its SDK items.
These SDK timelines continue processing sync, edits and late decryption while
inactive; no second plaintext cache or Matrix state owner is added in Flutter.
The two cache classes have independent eviction limits. Shutdown releases the
cached owners, and finalizer-driven drops move them onto the owning runtime.
The 500-row wire limit bounds the active presentation, not the SDK's entire
event cache or every retained SDK timeline's item count.

Unfinished live-room loads share those same three slots with completed
timelines. The cache owns each initial SDK build, so cancelling its screen
subscription can leave it finishing for a quick return. Requests for the same
room share that build. Recency follows valid selections; a late completion
cannot promote an old room or replace the current selection. Evicting a slot
aborts its unfinished build, and session cancellation stops pending builds.
Event/thread contexts retain their separate one-slot behavior. This does not
prefetch unseen history or change the application's process-exit deadline.
The [headless retention comparison](benchmarks/timeline-retention-macos-arm64-20261106.json)
records the two-, three- and five-slot workload, its measurement limits, and
the cancelled-initial-load/revisit check. Run it with
`dart tool/profile_timeline_cache.dart` against disposable encrypted accounts.

Row handles include a random SDK timeline namespace, retained with cached
timelines and replaced when a timeline is rebuilt. A handle from another view
or process cannot resolve to a coincidentally numbered event. Restored
compositions rebind by stable event/transaction identity before using a current
handle. A thread root borrowed from the main pane routes its actions through
that owner; refreshing a root already in the side timeline preserves the side
handle. Quoting a borrowed root instead uses its stable event ID through the
selected thread owner, so SDK reply inference keeps the thread relationship.
Only the selected thread's exact root is accepted in that form. These remain
string arguments; the later ABI 14 change does not alter their argument layout.

For orderly in-process teardown, `ChatSession.prepareShutdown()` (90) obtains the SDK refresh barrier, waits for
any in-flight refresh, and returns the final session record. The SDK guard also
covers a detached OAuth refresh after its original caller is cancelled. Bloat
saves that record to OS credential storage and checks pending workspace writes
before committing with `shutdown()` (10). A failed save calls `cancelShutdown()`
(91), releases the barrier and resumes session updates. Committing seals refresh
before releasing the barrier and stopping the owner, so pending requests wake
before coordinator disposal. Timeline views cannot prepare account shutdown.

**Normal application quit does not wait for this barrier.** As of 2026-11-04,
the app's `ProcessExitBackend` reads `sessionRecord()` (3), checks saving that
already-available session to Keychain, and grants process exit after checked
workspace writes. Full native shutdown runs in unawaited cleanup. A refresh
response still in flight may be lost with the exiting process. Startup restores
the saved account and lets the SDK recover/refresh while running; a provider
that rejects all saved tokens can require interactive sign-in. The Keychain
record contains session tokens and store keys, not a password. A same-process
reopen waits for full cleanup before restoring another account owner. These app
policy changes do not change the ABI, native SDK barrier or native hash lock.

Once Flutter approves process termination, the macOS delegate exits the entire
process before AppKit broadcasts its engine-teardown notification. Native
requests may still be pending: Dart's native message API is valid only while
the VM is running, so tearing down the VM first can race a reply and abort.
This final exit step runs after checked local saves; cancelled quit and
same-process reopen keep the VM alive and retain orderly cleanup.

Cmd+Q and application-menu Quit explicitly skip pending sends across both
panes. The controller freezes the current draft snapshot before checked local
saves, preventing late send acknowledgements from clearing it. Text, reply,
edit, thread and attachment intake can be abandoned; attachment batches stop
starting new files. Already durable SDK queue entries remain SDK-owned and
survive restart. Preserved draft text is not automatically resent. Local writes
such as the manual sign-out flag are still awaited. Unclassified/system
termination retains the conservative send drain before freezing publication.

Room/timeline subscriptions and read producers pause during preparation; an
in-flight read acknowledgement remains durably pending for replay. After secure
session preparation, the app checks the final snapshot before granting exit.
Cancelling quit resumes the paused producers. A failed checked workspace close
retains pending data unless the user explicitly discards it. The send policy
does not change the Rust queue or ABI; see the
[acceptance record](benchmarks/quit-no-send-macos-arm64-20261104.json).

The private `matrix-sdk-sqlite` patch binds each remote media cache format key
to a versioned hash of the complete SDK media source, including encrypted-file
key, IV and hash. A changed source cannot reuse another source's plaintext.
URI-wide removal, encrypted storage, retention and upload-key replacement stay
SDK-owned. Legacy remote cache entries are refetched once; local queued uploads
keep their existing keys so unsent attachment bytes survive the upgrade. This
patch covers the SQLite stores Bloat uses, not the SDK's optional memory store.
The C ABI remains version 14. The archive hash, rationale and regression tests
are in `rust/vendor/matrix-sdk-sqlite/BLOAT-PATCH.md`; its reproducible delta is
`rust/patches/matrix-sdk-sqlite.patch`.

Restore also opens the encrypted SDK account before client restoration and
requires its user/device identity to match the saved session. Valid SQLite
headers without an account are rejected before Olm initialization can recreate
keys. SDK storage retains responsibility for decryption, schema and identity
validation; Flutter does not inspect crypto-store tables.

The private `eyeball` 0.8.8 patch in `rust/vendor/eyeball` also releases idle
subscribers' task wakers on drop. Matrix's timeline skip-count observable can
stay unchanged indefinitely; upstream's strong-waker list otherwise retains
completed FFI subscription task allocations. Waker registrations are now weak,
subscriber-owned and deduplicated, with sync/async and real SDK lifecycle
regressions. Its original MPL-2.0 license/provenance is included. This changes
no public Matrix package API, runtime dependency set or C wire schema.

Observable closure and registration now share a lock boundary, so a subscriber
registering after closure receives a terminal wake. Wake callbacks and replaced
waker destruction run after unlocking. SDK lag recovery also replaces its
subscriber together with its snapshot; queued updates from the old subscriber
cannot replay events already included in that snapshot. Real SDK room/thread
overflow regressions and synchronous/asynchronous Tokio task cleanup cover these
paths.

The SDK account HTTP client requires HTTPS except for explicit loopback test
servers and follows only same-origin redirects. A 307/308 cannot replay password
or refresh-token bodies to another origin or downgrade HTTPS. Explicit HTTPS
destinations advertised by discovery or OAuth metadata can still use another
origin. Servers using cross-origin HTTP redirects require their final HTTPS URL.

The transport uses VM-stable `NativeApi.postCObject`, not isolate-local callback
pointers. Replies are external typed data backed by Rust-owned buffers. Dart
decodes directly from that data, constructing owned strings/models, then
acknowledges it with an FFI `Handle` keeping the typed data reachable. The VM
finalizer releases the bytes, cancels orphaned flow control, and releases any
unclaimed resource when messages are dropped during isolate shutdown. Failed
posts reclaim their buffers immediately. Input buffers have separate ownership:
`request` always consumes them, including on rejection.

## Wire schema v17

The exported ABI version and reply frame-version byte are `17`; request arguments have no prefix.
Integers are little endian. Boolean and enum tags are u32. Strings are u32 UTF-8
byte length followed by bytes; lists are u32 element count followed by elements;
options are u32 tag 0/1 and an optional value. Request/resource IDs are u64;
update sequences and subscription IDs are u32; timestamps are i64; verification
decimals are u16. Record field order is
explicit in `rust/src/wire.rs` and `lib/src/ffi/wire.dart`. Readers reject invalid
tags, truncated data, oversized lists, malformed UTF-8, and trailing bytes.
Core failures use the public typed `CoreError`; panic details are not exported.

Operation 78 takes a device ID and starts a fresh SDK removal request. Its u64
reply is zero when removal succeeds without authentication, or an owned
`DeviceRemovalAttempt` handle when a password is required. Operation 92 takes
that handle and a password and returns unit. A submission consumes its challenge
before validation or network work; every retry starts operation 78 again.
The former `DeviceRemoval.password_required` record and optional-password input
are removed. The nullable handle is decoded directly so existing reply-buffer
claiming and isolate finalizers retain ownership correctly.

Cancelling the dialog releases the attempt locally, without another server
request. The app also releases it on failure, success and unmount. Releasing the
parent session invalidates its attempts; releasing an attempt clears pending
authentication state immediately. There is no challenge TTL or account-level
challenge cache. A cancelled request already received by the server cannot be
undone by local disposal.

`RoomMediaPage` appends a u32 `skipped_items` after `missing_keys` (Dart:
`skippedItems` after `missingKeys`). It counts candidates whose attachment
revision checks exceed their bounds or receive an invalid/repeating cursor.
These candidates are omitted without falling back to unchecked older content.
The page keeps its valid items and next cursor. Transport and whole-page
failures still return a typed error so the same page can be retried.

`IncomingNotification` appends optional `thread_root_id` after `authenticity`.
Rust derives it from `m.thread` relations on SDK-decrypted `m.room.message` events
or the cleartext relationship metadata on unresolved `m.room.encrypted` events,
and validates the event ID. Thread classification does not require a decrypted
preview body. An absent or invalid thread relation selects the main conversation.

Operation numbers are private and change only with the ABI version:

| Operations | Meaning |
| --- | --- |
| 0 | Core version |
| 1–3 | Login, restore, session record |
| 4–7 | Room/timeline streams, timeline close and pagination |
| 8–13 | Send, retry, shutdown, logout, notifications, read marker |
| 14–18 | Security, verification request, key recovery/setup, session updates |
| 19–23 | DM, join, accept/decline invitation, leave |
| 24–25 | Advance private/optional public receipts and fully-read position; set unread reminder |
| 26–29 | Reply, edit, toggle reaction, remove own message |
| 30–33 | Begin browser login, URL, finish, cancel |
| 34–35 | Cancel queued send/change; fetch missing reply details |
| 36–37 | Queue bounded SDK attachment; download by row/event ID with optional expected content revision |
| 40–42 | Verification stream, confirm, cancel |
| 43–44 | Paginate event context forwards; resolve a joined-room message link |
| 60–64 | Deterministic performance fixtures |
| 70–71 | SDK-queued thread text and thread-specific receipts |
| 72–74 | Watch, accept and reject incoming self-device verification |
| 75–76 | Media store size and safe downloaded-media cleanup |
| 77–78 | Account devices/trust and removal with optional password UIA |
| 80 | Cancellable cached-message search stream |
| 81 | Bounded active-room member search and SDK permission projection |
| 82–85 | Create private encrypted room; invite; set name/topic |
| 86 | Create one independent timeline view sharing the session |
| 87 | Server-paginated, SDK-decrypted room thread summaries and cached read counts |
| 89 | SDK-decrypted room media history: room ID and optional backward cursor |
| 88 | Queue an attachment on the selected SDK thread |
| 90–91 | Freeze refresh and return final session record; cancel preparation and resume refresh |

Maintain the two small codecs together and validate real SDK operations whenever
changing them. Handwritten bindings remove generator dependencies while making
ownership and schema compatibility the package's responsibility.

Attachment records append `contentRevision`, an opaque SDK-source-derived digest
including validated replacement identity and metadata. It contains no media URL
or key. Previews and saves carry that revision to operation 37, which rejects a
stale revision before downloading. Gallery history uses SDK-decrypted events
and SDK replacement validity checks to project edits onto the original event ID.
Bounded relation pagination also resolves edits outside the gallery page.
An oversized revision response, invalid/repeating cursor or exhausted revision
limit omits that candidate from gallery metadata and increments `skipped_items`.
Direct downloads still return a typed error for these failures. Neither path
serves unchecked older content, and network failures remain retryable.

Room summaries carry separate message, notification, and mention counts, the
unread reminder, and SDK event positions. Timeline rows carry public readers and
push-rule flags. Snapshots include private and fully-read positions plus
`readStartKnown`: the SDK proves the read boundary immediately precedes the
first displayed row. Hidden state-event markers are projected onto visible
rows; an absent marker uses the SDK's existing read position or the room's
creation event as its baseline. This flag does
not mean the whole room history is loaded. Ordering and receipt advancement
remain SDK responsibilities.

Version 3 appends edited state, a bounded reply preview, reaction summaries,
action capabilities, pending queue changes and edit/removal send states to each
timeline message. Actions take the active timeline's stable row ID; Rust resolves
its current SDK identifier across local-echo acknowledgement. Cancellation and
retry take SDK transaction IDs. Replies and edits use the SDK's relation-aware
APIs, and mutations remain on its durable send queue. Failed removals expose
cancel rather than retry because the SDK removal handle has no retry operation.

## Validation on macOS ARM64

The 2026-11-03 ABI 14 validation passes real encrypted replacement media, stale
revision rejection, redactions, SDK-owned detached-refresh shutdown, public ABI
cancellation/isolate teardown and two hardened Release headless engines. Three
pinned source builds produce SHA-256
`5ebccd3a525af9d9ac02f93c68bb8df427374ec73f67c7f3b3de1ae23e65cdc5`.
The final normal Release bundle passes loader, code/section and signing audits.
The [application-fixes record](benchmarks/application-fixes-macos-arm64-20261103.json)
records exact commands, test-fixture corrections, source hashes and remaining
physical desktop limits. Earlier ABI validations below retain their original
scope.

The 2026-10-29 ABI v3 action checks pass encrypted two-client replies, edits,
reaction add/remove, local-echo editing, cancellation and removal rollback.
Eight process/room scenarios include forced-kill queue restoration and rejected
edits/removals. The macOS GUI test exercises the same actions through the manual
ABI and actual menus/composer, including cancellation while offline. The new
library's independent source compilation matches the locked hash. AOT fixtures,
stream cancellation and isolate-lifetime checks pass with v3.
Local validation also passes 95 Bloat tests, ten package tests, ten Rust unit
tests, five native macOS smoke checks and clean analysis/Clippy. The isolated
Glass package/showcase adds fifteen tests and its own successful macOS build;
it is not linked into Bloat.

The 2026-10-28 read-state and timeline work passed static analysis, 80 Flutter tests, nine package
tests, ten Rust unit tests, the encrypted SDK/recovery/verification probe, six
process and room-workflow tests, the full macOS chat integration test, and five
native smoke tests. Package coverage includes typed errors, ordered streams,
pause/resume, cancellation while paused, owner disposal, normal stream closure,
and isolate death with replies in flight. A desktop test caught a teardown error;
stream disposal now ends normally while unfinished requests receive `closed`.

ABI v2 probes verify private/public receipts, live public readers, fully-read
gaps, hidden markers, stale retries, reminder toggles, and another device's
progress. The desktop test restores the same encrypted message at the same
screen position after rebuilding the session and timeline. The AOT transport
fixture/cancellation verification also passes with the new schema; historical
ABI v1 timing reports have not been relabelled as current measurements.

An independent source compilation matched the locked SHA-256. The native asset
hook also verified the final source build before the application tests. The
normal macOS app was rebuilt after the harness. This does not validate other
operating systems, real OAuth providers, or manual Notification Center/Focus
delivery; those existing platform checks remain pending.


ABI v4 adds optional attachment metadata to each message, with u64 size/progress
and no URL, crypto key, or file bytes in snapshots. Operations 36/37 use a separate
u32 byte length followed by at most 16 MiB. Input allocation allows 17 MiB for
payload plus command metadata; ordinary collection limits remain unchanged.
Native API major version remains 2. Encrypted attachments use the SDK queue,
media store and attachment decryption; a bounded fetcher negotiates the SDK's
supported authenticated/legacy media endpoints and disables redirects.

ABI v5 appends an optional event ID after operation 5's room/subscription pair.
Absent selects the SDK live timeline; present selects `TimelineFocus::Event`
with 30 context events and SDK automatic thread handling. Operation 43 takes a
subscription u32 and returns an end-of-history bool. Operation 44 takes a Matrix
message link and returns room/event strings after SDK identifier parsing and
joined-room validation; it never joins a room. Existing message records remain
unchanged. Cancellation still captures the subscription before opening the SDK
context, so cancelling a slow context cannot close a newer room.

## Private SDK task-lifetime fix

`rust/vendor/matrix-sdk-common` is a snapshot of the published 0.19.1 crate with
its original Apache-2.0 license and package checksum recorded in `BLOAT-PATCH.md`.
A local Cargo patch fixes task-monitor registrations retained after cancellation
and handles completion racing with registration. It changes no public SDK API
or wire schema. A test-only native Tokio attribute alias replaces the unpublished
workspace test-macro dependency; it adds no runtime package.

The Rust workspace keeps `bloat_core` as its default member. `tool/check.sh` also
checks the patched common library and runs its upstream/regression tests with
the workspace lock. Native fingerprints include `rust/vendor` and `rust/include`,
and the source builder requires these files to be tracked locally. The patched
library still requires a reference build, an independent hash-matching build,
and the normal mandatory hook hash check. There is no cache-reset or session
replacement workaround in the application.

## Private SDK timeline coherence fixes

`rust/vendor/matrix-sdk` and `rust/vendor/matrix-sdk-ui` are published 0.19.1
source snapshots with their original licenses and package checksums recorded in
`BLOAT-PATCH.md`. The cache retains its write lock until corresponding diffs are
published. Live timeline construction uses the snapshot paired with the original
cache subscription instead of reading a later snapshot. Clearing remote history
also clears hidden remote metadata while retaining real queued local echoes.

These changes fix SDK projection ordering, duplication and stale index mapping;
Flutter does not repair messages or own another event/crypto store. Public SDK
APIs, runtime feature/dependency sets, the durable queue and C ABI 12 remain
unchanged. Controlled regressions reproduce each bug before the fix. Encrypted
reconnect/backfill fixtures also require all expected IDs and decrypted bodies
exactly once in the already open live timeline before checking cached search.

Each source snapshot has an independent upstream test workspace. Its locked
test dependencies stay separate from the app runtime lock. `tool/check.sh` compiles both production libraries
under Clippy and runs cache/UI regressions with `CARGO_TARGET_DIR` outside the
vendor tree. Native fingerprints include the complete patched source snapshots;
two source compilations and the hook's mandatory hash verification still apply.
No generated bindings, prebuilt download or hash bypass is introduced.

## ABI v6: Spaces, threads and incoming verification

Room summaries append `isSpace` and a bounded list of direct child room IDs.
Messages append optional `threadRootId` and `threadReplyCount`. Operation 5 adds
an optional thread root after the optional event ID. A root selects the SDK's
thread timeline, or event focus with `ForceThread` for a thread context. Live
room timelines still include thread replies. Thread/event timelines share the
single context cache slot; the three live-room slots remain independent.

Operations 70/71 queue thread text and send thread-specific private/optional
public receipts. Receipts never set a room's fully-read marker. The app keeps
thread drafts, edits and scroll anchors under separate conversation keys and
persists pending thread receipts in its encrypted workspace.

Operations 72–74 watch, accept and reject incoming self-device verification
requests. Rust retains SDK request objects in an eight-entry inbox, prunes
completed/passive/cancelled requests and expires offers after ten minutes.
Flutter receives opaque flow IDs and device/user identifiers; accepting returns
the existing verification handle. An event handler captures a weak inbox owner
and retained SDK requests use runtime-owned drops. Stream cancellation uses the
same bounded transport and teardown path as other subscriptions.

Acceptance advances the SDK request before sending its response. If that send
fails, or its caller disappears, Rust ends the unusable attempt through SDK
cancellation and gives explicit reconnect/start-new-verification guidance.
It does not replay an already-accepted request or mislabel a network error as
expiry. Cancellation delivery is best effort and bounded; process quit never
waits for it. `dart tool/test_verification_recovery.dart` exercises the failed
acceptance and a fresh SAS flow with an independent Matrix JS device.

The app workspace writes version 4 and accepts versions 1–4. Appearance includes
message size/density/send-key settings; compositions persist bounded target
previews and separate edit buffers. Restored targets remain unsendable until a
fresh SDK timeline validates identity and current action permissions.

`tool/setup_matrix_interop.dart` installs the independent, npm-integrity-locked
Matrix JS 45.0.0 test client. Its RustCrypto WASM dependency belongs only to this
fixture. Bloat continues to source-build its own native asset with mandatory
hash verification. `tool/test_matrix_interop.dart` runs isolated Rust-worker
checks; `BLOAT_INTEROP_DART=1` repeats them through the public Dart/manual ABI.
Credentials, passphrases and SAS values remain on private process pipes. The
fixture covers independent passphrase recovery, encrypted historical messages,
incoming SAS comparison, Spaces and SDK-queued thread replies/receipts.


## ABI v7: cached search, media storage and other devices

Media usage is the SDK media database size, including metadata and protected
pending upload data. Explicit cleanup holds the SDK media lock, temporarily
sets the cache quota to zero, calls SDK cleanup and restores the original policy.
The owned cleanup task finishes even if its FFI caller cancels. SDK retention
exemptions preserve queued uploads. Startup always reinstates Bloat's normal
256 MiB retention policy, including after interrupted cleanup. Keys, event
history and encrypted app workspace data use separate stores and are untouched.

Search scans SDK-persisted room-timeline chunks with a 100,000-event work limit
and stops after 100 matches. Results are ordered within the scanned scope;
limited scans do not claim to be the latest matches across all cached rooms. It reads SDK-decrypted data and validates
same-room replacements through the SDK's edit validator. Original event IDs
remain navigation targets. Bundled edits retain SDK decryption metadata; typed
content parsing removes obsolete text after a valid change to media content. A
fresh redacted relation overrides any older bundled copy, and replacement room
IDs are checked against the SDK room scope. Redacted roots/edits and invalid replacements are
excluded; active queries rescan after cache updates, including late decryption.
No independent plaintext search index is written. Query/results live in memory
only. Cancellation uses the same bounded streams and terminal cleanup as chat.
The dialog reports cache coverage and limits: this is not server/full-history
search, and isolated context/thread-only chunks outside cached room timelines
are outside this first scope. Missing keys cannot produce plaintext results.

The device list combines server sessions with SDK trust, retaining an explicit
unknown state. Current-device removal is rejected in Rust as well as the UI.
Other-device removal uses SDK deletion and password UIA when offered. Current
ABI 17 keeps each pending challenge in one owned Rust attempt, consumed by a
password submission or released when the dialog closes. The earlier five-minute
cache has been removed. Passwords are never persisted or logged. Servers requiring unsupported UIA methods receive
an actionable account-management error instead of a successful-removal claim.

## ABI v8: room members, mentions and room management

Operation 81 takes room ID and query strings. `RoomDirectory` returns name,
 topic, encrypted, canInvite, canSetName, canSetTopic, total, matched and members,
 in that order. Each person is ID/name/membership. Queries are capped at 512
 UTF-8 bytes. The SDK owns member synchronization; the wire contains at most
 200 joined/invited members per query, sorted by name and ID. Counts expose
 truncation. Narrow a query to find people beyond that presentation limit.

82 takes name/topic and returns the existing revisioned RoomChange. The room
 is created with the private-chat preset and Megolm state in the create request;
 SDK encryption confirmation is required before reporting success. 83 takes
 room ID and user ID/Matrix user link. 84/85 take room ID and name/topic and
 return no payload. Metadata requests are separate so a failed topic update
 cannot falsely imply a successful name update was rolled back. Names require
 1–255 bytes and topics at most 4 KiB. Invitations and settings share the room
 mutation lock with leave/sends and recheck SDK permissions; the server remains
 authoritative. Errors preserve input and never expose SDK/debug response bodies.

Text content explicitly includes `m.mentions`, derived from complete standalone
 Matrix user IDs (including selected completions), capped at 100 distinct users.
 Ordinary display names, email addresses, backtick-wrapped IDs, URLs and `@room` do
 not request a room-wide mention. Terminal sentence punctuation is excluded from
 the ID. SDK reply/edit/thread APIs retain relationship handling and their
 durable queue; Bloat does not construct independent encrypted events. The
 plaintext draft needs no separate volatile mention-ID map. See the
 [Matrix mention schema](https://spec.matrix.org/v1.16/client-server-api/#user-and-room-mentions).


## ABI v10: thread directory and separate room replies

Operation 87 takes a room ID and optional pagination token (at most 4 KiB).
`ThreadPage` contains a list of `ThreadSummary` and an optional next-page token.
Each summary contains root preview, optional latest-reply preview and u32 reply
count. A preview is event ID, sender ID, sender name, body, i64 timestamp and
u32 message kind. The server page is capped at 50 entries; preview bodies are
capped at 500 characters. The SDK decrypts roots and bundled replies and owns
member/event interpretation. Flutter receives presentation records only. This
call creates no sync owner, native view or separate event store.

Main live timelines and automatic event contexts hide threaded replies through
SDK focus options. App projection also filters related replies and queued thread
local echoes, while keeping roots. A bounded ID-only routing map retains known
reply destinations for links; unknown links still resolve through SDK event
context. The main conversation and side thread retain independent lifetimes.

The room directory supports pagination beyond the loaded main timeline, stable
existing content on refresh failures, and generation checks on room changes.
Directory rows are previews and do not report read exposure. The separate pinned
original and reply viewport report actual body coverage through the same focus,
dwell and obscuration fences. Hidden pages disable focus, tickers and exposure.
Thread receipt progression follows the loaded SDK order, so an original that
becomes fully visible after a later reply cannot move its receipt backward.

The public manual-ABI fixture checks encrypted pagination across 53 roots,
decrypted latest previews, hidden room replies, queued replies surviving view
closure, scoped edits/receipts, paused stream flow control, parent cancellation
and isolate death. Both source compilations match `dnix.lock`.


## ABI v11: durable thread media and SDK thread read counts

Operation 88 takes room ID, thread-root ID, filename, MIME type and the existing
bounded byte payload. The same filename/MIME/16 MiB validation applies as room
uploads. The root must match the selected SDK thread. `Timeline.send_attachment`
infers its relationship and `use_send_queue()` retains SDK ownership of encrypted
uploads, pending files, retry/cancel, and sending after the side view closes.
View handles permit this operation; no new native symbol or resource is added.

`ThreadSummary` appends optional `ThreadReadCounts`, two u64 values: unread
messages and mentions. These come from the SDK thread event cache's receipt
state. They describe SDK-known history, rather than an independently maintained
or asserted full-server count. An unavailable count stays absent. Fetching the
directory does not advance receipts. The app displays positive counts and lets
SDK receipt reconciliation update them; previews never report body exposure.

Thread history beyond 500 rows uses the existing force-thread event context
around the reading position. Each native snapshot remains capped at 500 rows;
SDK pagination and context loading own all historical data. The app preserves
the thread draft and scroll anchor when advancing contexts, and prefetches
thread contexts at the older edge. Automatic initial loading stops at the first
window instead of marching the reader through successive contexts.

The headless manual-ABI fixture checks encrypted uploads/downloads, offline
upload survival after pane closure, paginated directory records, SDK unread
counts before and after a private thread receipt, a 520-reply thread and an old
reply outside the initial 500-row window. Paused flow control, parent shutdown
and isolate death retain their ownership checks. Both independent source builds
match the ABI 11 lock. Interactive Mac acceptance is a separate, deferred pass.

## ABI v12: paginated room media

Operation 89 takes a joined room ID and optional nonempty cursor of at most
4096 bytes. Each request uses SDK `Room.messages` to decrypt at most 100 text or
encrypted message events. The reply contains attachment metadata (event, sender,
date, file and optional thread root), the next backward cursor, scanned count
and missing-key count. Encrypted attachments cannot be filtered by URL on the
homeserver. Empty pages can therefore have a valid next cursor. No active
conversation is replaced and no read receipt is emitted by browsing.

The app retains one page and at most 64 back cursors; Newest always restarts
from the latest history. Image previews are opt-in, limited to mounted rows,
decoded within 512 by 384 pixels and evicted when their view is disposed.
Existing 16 MiB byte and encoded-dimension limits remain. Hiding the media
inspector disposes its content. File download can resolve an SDK event outside
retained timelines and rejects redacted/non-file events. Crypto, network media
fetching and encrypted disk caching remain SDK-owned.

`tool/test_media_history.dart` and the public Dart probe exercise historical
metadata beyond 500 messages, encrypted byte equality, concurrent cached search
and live delivery, exact event context, cursor validation and redaction. The
new response has matching Rust/Dart schemas and advances frame/export version
together to 12. No new native handle or unbounded stream is introduced.
