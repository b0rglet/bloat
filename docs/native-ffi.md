# Native build and ABI

This is the current guide to building and maintaining the private Dart/Rust
interface. The [documentation map](README.md) distinguishes current references
from historical checkpoints.

`bloat_matrix` uses a manually maintained asynchronous C ABI over the Matrix
Rust SDK. Its public Dart models and API remain independent of the transport.
Rust owns SDK sync, crypto, SQLite and the durable send queue. There is no FRB
runtime, generated binding tree or second backend.

Changing values live in their source definitions:

| Value | Authoritative files |
| --- | --- |
| ABI/frame version and wire layout | [Dart codec](../packages/bloat_matrix/lib/src/ffi/wire.dart), [Rust codec](../packages/bloat_matrix/rust/src/wire.rs), [Rust dispatch](../packages/bloat_matrix/rust/src/ffi.rs) and [C header](../packages/bloat_matrix/rust/include/bloat_matrix.h) |
| Exported calls and Dart API | [C header](../packages/bloat_matrix/rust/include/bloat_matrix.h), [bindings](../packages/bloat_matrix/lib/src/ffi/bindings.dart) and [client](../packages/bloat_matrix/lib/src/client.dart) |
| Native toolchain and declared targets | [dnix.json](../packages/bloat_matrix/dnix.json) |
| dnix/Nix inputs and Rust dependencies | [flake.lock](../packages/bloat_matrix/flake.lock), [Cargo.toml](../packages/bloat_matrix/rust/Cargo.toml) and [Cargo.lock](../packages/bloat_matrix/rust/Cargo.lock) |
| Reference artifact hashes | [dnix.lock](../packages/bloat_matrix/dnix.lock) |

Keep the Rust and Dart codecs, dispatch and C header in agreement when changing
the ABI. The transport rejects incompatible libraries and reply frames. Avoid
copying their current version number into overview paragraphs or package READMEs.

Application/tooling setup and disposable homeserver commands belong in the
[development guide](development.md#toolchains-and-running).

## Source-only dnix

The [package flake](../packages/bloat_matrix/flake.nix) calls the build library
from [cypherstack/dnix](https://github.com/cypherstack/dnix). The files listed
above pin dnix, its transitive Nix inputs, the native Rust/Xcode toolchains and
Rust dependencies. This uses dnix's Nix library directly, without its Dart
prebuilt/download modes, release tooling or an implicit development mode.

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
required. The build refuses omitted native inputs: any untracked file under
`rust/`, including one Git ignores, except local OS and editor files such as
`.DS_Store`, `Thumbs.db`, Vim and Kate swap files, Emacs auto-save and lock
files and `.idea/`. Toolchain/config/source
changes require an independent second compilation. The lock updater preserves
the old hash for each target omitted from its arguments. When shared Rust
inputs change, rebuild and verify every target declared in `dnix.json`.
On Apple Silicon, run:

```bash
cd packages/bloat_matrix
# Run these scripts directly; dart run would invoke the hook first.
bloat_targets=(
  aarch64-apple-darwin
  x86_64-apple-darwin
  aarch64-apple-ios
  aarch64-apple-ios-sim
  x86_64-apple-ios
  x86_64-unknown-linux-gnu
  aarch64-unknown-linux-gnu
  x86_64-pc-windows-msvc
  aarch64-pc-windows-msvc
  aarch64-linux-android
  x86_64-linux-android
)
dart tool/update_native_lock.dart "${bloat_targets[@]}"
for bloat_target in "${bloat_targets[@]}"; do
  dart tool/verify_native.dart "$bloat_target"
done
```

The native license inventory uses the targets in `dnix.lock`. After adding a
target, run `dart tool/native_licenses.dart --generate` from the repository
root and review the inventory alongside the lock.

`verify_native.dart` bypasses the package's local artifact cache and does not
update the lock. On Apple targets this runs the source compiler again. On
non-Apple targets it first ensures a reference derivation exists, then runs
`nix build --rebuild` to compile it again and compare outputs. This applies to
the Windows/WSL handoff as well. Keep the resulting lock under version control.
A hash verifies byte reproducibility against this project's reference; it is
not a signature or a
claim that the entire Flutter application is reproducible.

For both Windows targets, the flake gives the Rust panic type descriptor a
fixed place in the DLL. Otherwise it can move between compilations and change
the hash; Windows ARM64 failed its rebuild this way until it had the same
ordering as x64 (F205).

On Apple targets the crate's build script links with small Objective-C stubs
(`-objc_stubs_small`). WebRTC's Objective-C code calls through selector stubs
while the core's objc2 calls `objc_msgSend` directly; with the default fast
stubs the linker gave `objc_msgSend` two GOT entries and chose differently
from link to link which one the selector stubs load, so two of six
aarch64-apple-darwin builds did not reproduce the lock. Small stubs branch to
the one `objc_msgSend` stub instead.

The build script also links the clang runtime's stack probe objects
(`chkstk_darwin.S.o` and `chkstk_darwin2.S.o`, extracted from the
`libclang_rt` archive of the pinned Xcode) directly. C code from zstd, aws-lc
and webrtc-sys calls `___chkstk_darwin` for large stack frames; libSystem
exports it and the clang runtime that webrtc-sys links defines it too, and
the linker took one or the other in about one link in twenty, also with
`-u ___chkstk_darwin`. Objects on the command line always win, and 100
relinks of the same inputs were then identical. Apple's clang ignores
`-fstack-clash-protection`, and `-fno-stack-check` would drop the probes.

Source builds require Nix on Linux or an Apple Silicon Mac, or Nix in WSL2 on
a Windows development host. Apple targets also require the exact configured
Xcode locally. Linux x86_64 and ARM64 map to separate GNU targets and `.so`
reference hashes. Windows x86_64 and ARM64 similarly use separate MSVC targets
and DLL hashes. Neither architecture can reuse the other's library. Targets
without a reference hash fail before compilation.

Android ARM64 and x86_64 map to `aarch64-linux-android` and
`x86_64-linux-android` `.so` hashes. dnix links them with its pinned NDK at the
API level in `floors.android` of `dnix.json`, and the hook refuses an
application whose `minSdkVersion` is lower. Android packaging would strip
the symbol tables from a library it bundles, so the flake strips each Android
library itself, with `llvm-strip --strip-unneeded` from the LLVM of dnix's
pinned nixpkgs, and the locked `<target>/libbloat_core.so` is the file an APK
ships. The output also keeps the unstripped library, whose loaded sections are
identical, as `symbols/libbloat_core.so` for symbolizing crash addresses, and
`dnix.lock` holds its hash as `<target>/symbols/libbloat_core.so`. A source
build must reproduce both. The hook bundles only the stripped library;
`verify_native.dart` leaves both in
`.dart_tool/dnix-verify/verified/<target>/`. The app's Gradle build keeps the
library's symbols, so packaging does not change it again, and
`dart tool/audit_android_apk.dart PACKAGE...` from the repository root checks
each library in an APK or app bundle against the lock. 32-bit Android ABIs are not
targets, because the C ABI is 64-bit only. dnix builds Android on x86_64 Linux,
WSL2 and Apple Silicon macOS, but not on ARM64 Linux, which has no NDK. The
NDK's build accepts Google's Android SDK license inside dnix's Nix
configuration. On Apple Silicon both Android libraries were built from
source on 2026-11-29, for release APKs of both flavours, and are byte for
byte the entries the Windows host built through WSL. On Android the TLS verifier also needs its
Kotlin component, which is vendored unchanged with provenance and
verification steps in
[`android/vendor`](../packages/bloat_matrix/android/vendor/README.md), and the
Java VM and application context. bloat_matrix's Android plugin class loads
the library and calls its one JNI entry point, `initTls`
([`src/android.rs`](../packages/bloat_matrix/rust/src/android.rs)), when
Flutter attaches it, before Dart starts. That module compiles only for
Android; everything else still goes through the C ABI.

The custom Windows hook adapts dnix's source handoff and retains mandatory hash
checks. Through WSL it builds the Windows and Android targets; Linux and Apple
targets are built on their own hosts. It snapshots tracked native working
files, preserving Git executable modes and source bytes, then builds from
Linux storage inside WSL. The snapshot excludes `.git`, application files and
build products, so Windows worktree pointers cannot escape into Linux. Native
symlinks are rejected until explicit
snapshot handling exists. A fresh output is atomically copied back, verified
and placed in an architecture-specific cache. Remote builders and flake lock
updates are disabled. `wsl_distribution` is an optional package hook setting;
otherwise WSL's default distribution is used.

On Windows x64 the automated validator, including the independent WSL rebuild
against `dnix.lock`, has passed; interactive acceptance on x64 and all native
acceptance on ARM64 are still outstanding. See the
[Windows build and acceptance guide](windows-support.md#source-only-build-and-local-checks)
for commands, host requirements and current build evidence. WSL is a build
dependency only; shipping Bloat must not require it.

The [Linux build and acceptance guide](linux-support.md) records Linux host
dependencies, native service tests and desktop runtime validation separately.
Cross-compiling the Matrix library or testing the D-Bus protocol does not by
itself validate the Flutter engine, display server or OS credential service.

### WebRTC for calls (Apple targets)

The Flutter native asset hook prepares WebRTC automatically before an Apple
source build. It builds only the requested target. The first build can take
several minutes. Run the following from the repository root to prepare WebRTC
before invoking Cargo directly or to see the compiler output on its own.

```sh
fvm dart tool/webrtc_apple.dart aarch64-apple-darwin
```

Use the pinned Xcode and run Flutter and Dart natively on Apple Silicon.
The hook and standalone command look for `nix` and `nix-store` on `PATH`,
then in `/nix/var/nix/profiles/default/bin` on macOS.
Use `x86_64-apple-darwin` for an Intel macOS cross-build. The target for the
Apple Silicon iOS simulator is `aarch64-apple-ios-sim`. If the compiler runs
out of memory, set `WEBRTC_JOBS=2` for the command.

Calls use LiveKit's Rust SDK over LiveKit's WebRTC fork, which Bloat builds
from source; see the [calls plan](calls-plan.md). `webrtc-sys` would download
a prebuilt WebRTC, so the vendored `webrtc-sys-build`
([`BLOAT-PATCH.md`](../packages/bloat_matrix/rust/vendor/webrtc-sys-build/BLOAT-PATCH.md))
has no download path: each target reads its library from the Nix store path
recorded below, and fails without one. Upstream's `LK_CUSTOM_WEBRTC` override
is removed, so nothing else can stand in. Only Apple targets depend on LiveKit
so far.

- [`webrtc/sources.json`](../packages/bloat_matrix/webrtc/sources.json) pins
  every git dependency of `webrtc-sdk/webrtc` at `a6e4448` (the revision
  `webrtc-sys` 0.4.0 expects) by hash, including the macOS and iOS ones.
  [`webrtc/default.nix`](../packages/bloat_matrix/webrtc/default.nix) unpacks
  them, applies LiveKit's patches from the hash-locked `webrtc-sys` crate, and
  builds GN at the revision WebRTC's DEPS names. Chromium's downloaded clang,
  sysroots and hooks are not used.
- [`webrtc/build-apple.sh`](../packages/bloat_matrix/webrtc/build-apple.sh)
  compiles one or more Apple targets outside the sandbox, as dnix's Apple Rust
  build does: nixpkgs' LLVM 23 clang and tools against the pinned Xcode's SDK
  and linker (this Chromium passes flags Apple's clang 21 rejects), and no
  software H.264/H.265 codec (VideoToolbox provides them). It produces
  `lib/libwebrtc.a`, the headers, GN's define files and the target's
  third-party notices, and adds them to the Nix store as a content-addressed
  path, so the path names the bytes.
- [`rust/webrtc-libraries.toml`](../packages/bloat_matrix/rust/webrtc-libraries.toml)
  records that path per target. The patched crate reads it relative to its own
  source, so local Cargo builds from any directory and dnix's Apple build
  agree. A missing pin or a different content address stops the build.
- [`licenses/source-assets/livekit-webrtc-LICENSE.md`](../licenses/source-assets/livekit-webrtc-LICENSE.md)
  is the union of every recorded target's notices, listed in the source asset
  manifest so the app's licence page includes them.

```sh
dart tool/webrtc_apple.dart                 # build any missing recorded library
dart tool/webrtc_apple.dart --verify TARGET # rebuild; require the same path
dart tool/webrtc_apple.dart --update TARGET # record a new build
dart tool/webrtc_apple.dart --notices       # rewrite the merged notices
```

Targeted builds check every notice for the requested platforms and verify
the manifest checksum of the combined file. With no target, the command
builds missing libraries for all five Apple targets and compares the exact
union of notices. The maintenance commands `--update` and `--notices` need
all five builds to regenerate that union and its manifest checksum. Use them
only for intentional dependency changes. Rerun
`dart tool/native_licenses.dart --generate` after changing notices.

Results are kept from garbage collection by roots in `.tools/webrtc-roots`.
Each Apple target is a large C++ build. To regenerate `sources.json` for
another WebRTC revision, list the dependencies with `gclient2nix eval` (with
`checkout_mac` and `checkout_ios` set) and hash them in parallel under unique
names; nurl's own prefetches share one placeholder output path and run one at
a time.

## HTTP transport

Account requests and the bounded media downloader share the user agent,
minimum TLS policy, HTTPS requirement outside loopback and validated extra roots.
Production builds use system trust. The test executable and the separately
compiled fixture-diagnostics variant can load a loopback fixture CA for
account and media tests. Both retain certificate and hostname checks. Account requests follow same-origin
redirects; media refuses redirects. The exact timeouts, concurrency and byte
limits are defined in [client setup](../packages/bloat_matrix/rust/src/api/client_setup.rs)
and [media transport](../packages/bloat_matrix/rust/src/api/media.rs).
SDK token refresh, decryption and encrypted media caching retain their ownership.

The [A11 validation record](benchmarks/media-transport-macos-arm64-20261105.json)
contains the native build hashes, TLS and encrypted-media checks, test counts,
release audit and coverage limits.

## ABI ownership

Poll commands create, vote on and close MSC3381 events through the SDK's durable
queue. Timeline frames carry an optional typed poll with bounded answer lists,
SDK totals, own selections and action availability. Open undisclosed polls mask
totals before crossing the bridge. Poll actions are available on timeline views;
targets remain opaque row handles scoped to their owning SDK timeline. Native
reply ownership and stream flow control are unchanged.

The [poll validation record](benchmarks/matrix-polls-macos-arm64-20261108.json)
covers ABI 19, encrypted room and thread operations, queue cancellation, stream
teardown and reproducible native builds.

The native library is `bloat_core`, the package is `bloat_matrix`, and the
exported C symbols use the prefix `bloat_`. The linked codecs and dispatch above
define the current wire version; the checkpoint archive (`docs/history/native-ffi-checkpoints-20261106.md` at `3978249`)
records earlier ABI changes.

`rust/include/bloat_matrix.h` and `lib/src/ffi/bindings.dart` describe the small
ABI. Operations are dispatched on Tokio and never run SDK I/O on the UI isolate.
Numeric resource IDs name sessions, browser flows, and verifications. Explicit
`dispose()` and Dart native finalizers both release them idempotently. SDK
cleanup runs inside the owning Tokio runtime. Async jobs retain their Dart
owner; disposing an owner also cancels its outstanding jobs.

`ChatSession.requestUserVerification(userId)` starts SDK-owned SAS verification
with another joined-room member. It uses the same verification handle and
stream as self-device verification, but requires the local account's verified
identity and signing keys. Incoming offers carry opaque identifiers bound to
the SDK request's sender, room and flow; acceptance rechecks their scope. The
inbox holds eight offers and keeps one place for the user's own devices. When
it is full, a request from a direct-message room with its sender displaces the
oldest offer from a shared group room that the user is not accepting, which is
cancelled; other requests are declined.
Other-user completion requires SDK identity trust, not just matching device
codes. These account operations are unavailable on timeline-only handles.
The [user-verification validation record](benchmarks/user-verification-macos-arm64-20261111.json)
records two-user SAS, restored-history provenance, lifecycle tests and native builds.

A single-result call completes from one native port message. Streams permit
four unacknowledged buffers. Pausing postpones decoding and acknowledgement;
cancelling releases pending buffers and waits for a terminal message after
native subscription cleanup. Existing timeline generation/sequence checks
remain in the SDK adapter and app.

Account profile/setup, room administration/discovery and history operations are
implemented in dedicated Rust API modules and Dart client parts. They use the
same owner, cancellation and wire-validation paths. Setup eligibility is separate
from identity presence, so partially published setup can resume without resetting
an existing identity. Timeline snapshots carry optional formatted text. The
SDK bounds and sanitizes the HTML of text, notice and emote messages; media
captions (image, file, video and audio) are only capped at 64,000 bytes in
Rust and are neither sanitized nor markup-budgeted by the SDK. The UI applies
its own markup budget (`withinMarkupBudget`) and restricted formatting renderer
to all formatted text. Room snapshots carry
the SDK favourite tag. History preparation and cached-text export are bounded,
finite streams; cancellation stops further pages and releases their subscriptions.
All these account/room/history control operations are rejected on timeline-only
handles. The codecs, C header and dispatch define the current ABI version.

`ChatSession.createTimelineView()` opens one bounded side view.
It clones the SDK Client handle and shares sync, encryption, the durable queue,
room mutation locks and read serialization. It creates no additional SDK event
handlers or sync owner. Each view has independent timeline generations, active
items and bounded timeline cache. The native dispatcher rejects account, room
management and sync operations on a view handle. View shutdown/disposal cancels
only its presentation; parent shutdown also cancels the child. Closing a view
never disables the SDK send queue. Reply ownership and four-buffer stream flow
control are unchanged. A released view slot cannot be decremented twice.

Closing a timeline subscription stops delivery to Flutter. Each presentation
owner keeps a small LRU of live SDK timelines and one event context, so
revisiting a room preserves its loaded history without reconstructing/decrypting
its SDK items. An account keeps three live timelines unless the application sets
between 1 and 64 with `set_warm_rooms`; lowering the count releases the least
recently used rooms at once. Bloat derives the count from its conversation
memory setting and splits it across signed-in accounts. A retained timeline
also keeps its room's SDK event cache subscribed, so that history is not
trimmed to the latest events while the room is closed.
These SDK timelines continue processing sync, edits and late decryption while
inactive; no second plaintext cache or Matrix state owner is added in Flutter.
The two cache classes have independent eviction limits. Shutdown releases the
cached owners, and finalizer-driven drops move them onto the owning runtime.
The 500-row wire limit bounds the active presentation, not the SDK's entire
event cache or every retained SDK timeline's item count.

Unfinished live-room loads share those same slots with completed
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
string arguments.

For orderly in-process teardown, `ChatSession.prepareShutdown()` obtains the
SDK refresh barrier, waits for
any in-flight refresh, and returns the final session record. The SDK guard also
covers a detached OAuth refresh after its original caller is cancelled. Bloat
saves that record to OS credential storage and checks pending workspace writes
before committing with `shutdown()`. A failed save calls `cancelShutdown()`,
releases the barrier and resumes session updates. Committing seals refresh
before releasing the barrier and stopping the owner, so pending requests wake
before coordinator disposal. Timeline views cannot prepare account shutdown.

Application process exit is a separate policy from orderly native teardown.
User-initiated quit takes a bounded path that does not wait for token refresh
or pending sends. The [quit lifecycle](development.md#quit-latency-2026-11-05)
is the maintained reference for the deadline, local-save behavior, explicit
reopen and checked system termination. Earlier quit policies remain in the
checkpoint archive (`docs/history/native-ffi-checkpoints-20261106.md` at `3978249`).

The private `matrix-sdk-sqlite` patch binds each remote media cache format key
to a versioned hash of the complete SDK media source, including encrypted-file
key, IV and hash. A changed source cannot reuse another source's plaintext.
URI-wide removal, encrypted storage, retention and upload-key replacement stay
SDK-owned. Legacy remote cache entries are refetched once; local queued uploads
keep their existing keys so unsent attachment bytes survive the upgrade. This
patch covers the SQLite stores Bloat uses, not the SDK's optional memory store.
This patch does not change the C ABI. The archive hash, rationale and regression
tests are in the [SQLite patch notes](../packages/bloat_matrix/rust/vendor/matrix-sdk-sqlite/BLOAT-PATCH.md);
its reproducible delta is the [SQLite patch](../packages/bloat_matrix/rust/patches/matrix-sdk-sqlite.patch).

Restore also opens the encrypted SDK account before client restoration and
requires its user/device identity to match the saved session. Valid SQLite
headers without an account are rejected before Olm initialization can recreate
keys. SDK storage retains responsibility for decryption, schema and identity
validation; Flutter does not inspect crypto-store tables.

The private `eyeball` patch in `rust/vendor/eyeball` also releases idle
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

<a id="wire-schema-v17"></a>

## Wire schema

The exported ABI version and reply frame-version byte must match
`nativeAbiVersion` in the [Dart codec](../packages/bloat_matrix/lib/src/ffi/wire.dart)
and `ABI_VERSION` in [Rust](../packages/bloat_matrix/rust/src/ffi.rs).
Request arguments have no version prefix.
Integers are little endian. Boolean and enum tags are u32. Strings are u32 UTF-8
byte length followed by bytes; lists are u32 element count followed by elements;
options are u32 tag 0/1 and an optional value. Request/resource IDs are u64;
update sequences and subscription IDs are u32. Message timestamps are i64. Room highlight timestamps and optional room latest-activity and reader-receipt
timestamps are u64. Verification
decimals are u16. Record field order is
explicit in `rust/src/wire.rs` and `lib/src/ffi/wire.dart`. Readers reject invalid
tags, truncated data, oversized lists, malformed UTF-8, and trailing bytes.
Core failures use the public typed `CoreError`; panic details are not exported.

`ChatSession.beginDeviceRemoval()` starts a fresh SDK removal request. It returns
null when removal succeeds without authentication, or an owned
`DeviceRemovalAttempt` when a password is required. Its `submitPassword()` call
consumes the challenge before validation or network work; every retry starts a
fresh removal attempt. The nullable handle is decoded directly so existing
reply-buffer claiming and isolate finalizers retain ownership correctly.

Cancelling the dialog releases the attempt locally, without another server
request. The app also releases it on failure, success and unmount. Releasing the
parent session invalidates its attempts; releasing an attempt clears pending
authentication state immediately. There is no challenge TTL or account-level
challenge cache. A cancelled request already received by the server cannot be
undone by local disposal.

`RoomMediaPage.skippedItems` counts candidates whose attachment
revision checks exceed their bounds or receive an invalid/repeating cursor.
These candidates are omitted without falling back to unchecked older content.
The page keeps its valid items and next cursor. Transport and whole-page
failures still return a typed error so the same page can be retried.

`IncomingNotification.threadRootId` identifies a thread independently of its
preview.
Rust derives it from `m.thread` relations on SDK-decrypted `m.room.message` events
or the cleartext relationship metadata on unresolved `m.room.encrypted` events,
and validates the event ID. Thread classification does not require a decrypted
preview body. An absent or invalid thread relation selects the main conversation.

Operation numbers are private. Their mapping is maintained in the
[Dart client](../packages/bloat_matrix/lib/src/client.dart) and
[Rust dispatcher](../packages/bloat_matrix/rust/src/ffi.rs); record layouts are
maintained in the paired codecs. Read those definitions instead of maintaining
another numeric dispatch table here. Adding or changing an operation must keep
both implementations and the ABI compatibility check in agreement.

Maintain the two small codecs together and validate real SDK operations whenever
changing them. Handwritten bindings remove generator dependencies while making
ownership and schema compatibility the package's responsibility.

ABI 43 ends each timeline message with the optional plain and HTML text kept
for a removed message, present only while the user shows deleted messages.
Operation 225 takes a room and an event and returns the message's versions,
original first: body, optional HTML and a u64 time in ms each. Operation 226
takes a boolean: true keeps what messages show when they are removed, from then
on; false stops that and erases everything kept.

ABI 44 adds profile time zones (`m.tz`, MSC4175). Operation 227 takes a user ID
and returns the IANA zone name that user shares, or none when they share none,
their server keeps no such field, or the value is not a zone name. Operation
228 takes an optional zone name: a name shares it on this account's profile;
none removes it. The same ABI sends `/time` through the existing message
operations: the app resolves the typed time and passes
`/time YYYY-MM-DDTHH:MM[:SS](Z|±HH:MM)[ | message]`, which the native layer
sends as readable text and a `<time datetime>` element.

ABI 45 adds operation 229, which takes a boolean: whether this account's syncs
tell the server it is online. Every session starts with it off, so each sync
sends `set_presence=offline`; the change is also sent at once as the account's
presence, best effort. Operations 172 (reaction details) and 216 (reply image
thumbnails) are also accepted on timeline views, as thread panes read them
there.

ABI 46 adds room calls (MatrixRTC with LiveKit; see the
[calls plan](calls-plan.md)). Operation 230 takes a room ID, joins that room's
call with the microphone on and the camera off, and returns a call handle at
once, while the call connects. Only macOS has native calls so far; elsewhere
it fails with a reason. A join that fails later (the app may not use the
microphone, another call holds it, the room is not encrypted) ends the call
with that reason, and leaving or releasing the handle while it connects stops
the join without leaving a membership behind. On a call handle, operation 231 streams
`CallState` (phase, own microphone and speaking, the other devices with their
connection, speaking and microphone, and an optional reason the call ended)
until the phase is ended; 232 takes a boolean that turns the microphone on or
off, where off stops capture as well as sending; 233 leaves and replies once
the membership has ended. Releasing the handle, or the session, leaves in the
background. Operation 234 streams the user IDs in a room's call, oldest
membership first. Timeline views accept neither 230 nor 234.

ABI 47 adds camera video and screen sharing. `CallState` is now the phase,
the microphone and camera flags, a `u32` screen sharing state (0 off, 1
previewed on this device only, 2 shared), the speaking flag, the members,
an optional notice (something to tell the user that did not end the call,
such as the camera stopping on its own) and the optional reason it ended.
Each member ends with camera and screen flags. Operation 237 takes a `u32` action on a call
handle: 1 shows macOS's screen sharing picker and previews what was picked,
replying whether something was (macOS 14 and later; earlier versions fail
with a reason), 2 shares the preview, 0 stops.
On a call handle, operation 235 takes a boolean that turns the camera on or
off (on asks macOS for camera access the first time; off stops capture).
Operation 236 shows a device's video: it takes a user ID, a device ID, a
`u32` source (0 camera, 1 screen) and the `u64` address of a sink block,
and streams the frame size (`u32` width, height and clockwise rotation in
degrees) whenever it changes, until the video or the call ends. The app's
own user and device show this device's camera as it is sent. The sink block
is 40 bytes, 8-byte aligned: a `u64` version (1), a context pointer, and the
C functions `retain(context)`, `release(context)` and
`push(context, CVPixelBufferRef)`. The core retains the context when the
request arrives and releases it before the stream's terminal message, after
which nothing is pushed; `push` borrows the buffer for the call, from any
thread. desktop_services' `DesktopVideoTexture` makes such blocks for
Flutter textures, so frames go from VideoToolbox or the camera to the
screen without passing through Dart. A block address the app did not make
is undefined behaviour, as with any pointer.

ABI 50 adds an optional list of per-room send issues to `RoomUpdate`. A
missing list means the SDK queue could not be read, so retain the previous
indicators. An empty list clears them. Each summary identifies the room,
transaction, kind, optional timestamp, safe reason, retry state and waiting
count. Summaries omit previews and review tokens.

Operation 218 on the account session takes a joined room ID and a zero-based
`u32` offset. It returns an optional `RoomSendIssue` for a blocked queue,
even when the originating timeline is closed. The explicit review includes
an opaque token for the full queue, the effective offset and up to 50 waiting
items in SDK queue order. An offset past the last item returns the first
page. If the token changes between pages, restart the review.

Operation 238 takes the room ID, target transaction ID, action (`u32` with
0 for retry, 1 for discard and 2 for cancelling a waiting item) and review
token. Under the shared room lock Rust checks the current queue and the
target's role before acting. A stale review returns `false` without changing
the queue. Refresh the review and require a new user action. Failed removals
support discard only. Cancelling a waiting item leaves the blocker in place.
Operations 9 and 34 reject direct recovery while the room is blocked.

ABI 50 is incompatible with ABI 48 and the ABI 49 prototype. Rebuild and
verify each native target against the updated lock before use.

ABI 48 appends a list of up to 500 joins and voluntary leaves to each
`TimelineUpdate`. Each record carries the number of preceding messages in
that update (u32), row ID, user ID, display name, timestamp (i64 ms) and
joined flag. SDK order is preserved even when timestamps coincide. The
list is empty in threads. These notices never consume the 500-message
window or participate in read tracking.

ABI 40 adds operation 223, which takes a room, a read-through event and at
most 100 event IDs, and returns those that the room's event cache places at
or before that event, leaving out thread replies by their cleartext
relation. It scans the cached events newest first, so an event this device
has not synced is never returned. While some are missing it loads up to two
older pages of 50 events, keeping what it found if a page fails or takes
over 20 seconds, and returns nothing when the read-through event is not
cached. The mobile app uses it to withdraw the push alerts of a room read
through its latest event.

ABI 39 bounds the lists in room summaries and timeline rows that other users
or servers can grow, which the Dart reader rejects past 100,000 items. A row
lists at most 64 readers, keeping its author's receipt, followed by
`reader_count`, the number of all of them. A room summary lists at most 1,000
unread threads, those with mentions and notifications first, and ends with
their totals (threads, notifications, mentions); a space lists at most 4,096
children, the joined rooms first.

ABI 38 appends the pusher's device name and `default_payload` (a JSON object
of at most 2 KiB) to operation 217, so each app build chooses them: Apple's
alert on iOS, nothing extra on Android, where the app posts its own alert.
The library still adds the account scope as `bloat_account`. A plain-HTTP
gateway is accepted only on the homeserver's loopback interface, for local
tests. New sign-ins name the device after the platform the library was built
for: "Bloat for Android", "Bloat for iOS" or "Bloat desktop".

ABI 37 appends the membership room IDs to room-policy replies and adds a
cancellable stream of the local SDK device verification state (operation 222).
It emits the current state and subsequent updates.

ABI 36 combines the thread-scoped search and failed-send lookup from ABI 34
with the sticker operations from ABI 35. Operation 80 takes an optional thread
root after the order flag. A scoped search requires a room and includes both
the root and its replies. The current encrypted v5 search index rebuilds from retained SDK events.
Startup retires superseded v3/v4 and damaged index directories, holding each
directory's writer lock across the rename. Windows refuses to rename a
directory with an open file inside, so there the lock is released just
before the rename. A directory that another writer still uses is left for a
later start and logged; cleanup never stops the current index from opening.
SQLite records pending work for the current index separately
from older releases so one consumer cannot acknowledge another’s work.

ABI 36 introduced operation 218 for failed sends. ABI 50 supersedes its
original `PendingChange` reply and transaction-only recovery.

ABI 35 adds `MessageKind.sticker`. Sticker rows carry an image `Attachment` resolved through
the existing download operations. Operation 219 returns a
sticker catalog: the room's packs and a list of readable notices for sources
that could not be loaded. Packs come from the user's image pack, the user's
Element sticker-picker widget, the room's packs, then globally enabled room
packs (`im.ponies.*` or `m.image_pack*` image packs from synced state). For a
`m.stickerpicker` widget in `m.widgets` account data, Rust reads the static
`packs/index.json` beside the widget page and its listed pack files, as
published by maunium/stickerpicker. That fetch is HTTPS-only, sends no Matrix
credentials, follows only same-origin redirects and pack files, is bounded in
size and count, and is cached for ten minutes. Each pack has an opaque ID, a
name and stickers with a key, description and plain `mxc://` URI. Widget
sticker keys derive from the media URI and label and survive pack reordering.
Operation 219 also indexes the preview URIs for that room. Operation 220 checks
this index before fetching a thumbnail. When the thumbnail fails, it reads the
original instead only if every pack entry offering that URI declares a nonzero
size within the 1 MiB preview limit, through the SDK media cache and at most
1 MiB whatever was declared. The sticker has no preview only when the
homeserver refuses lastingly (a client error other than a timeout or rate
limit, or an over-limit file) every request it was sent; a transport failure,
server error, timeout or rate limit is a retryable network error instead, so
the picker can ask again. Each timeline view retains up to two
room indexes for ten minutes and shares a refresh across concurrent lookups.
Reopening the picker refreshes the index. Operation 221 verifies the selected
media URI and resolves the sticker again from its room, pack ID and key before
queuing an `m.sticker` event.
On a side timeline the send requires the active thread root.

Room summaries reuse the avatar field introduced for Spaces in ABI 27. It
holds the room's `m.room.avatar` URI. For a one-to-one direct chat without a
room picture, it holds the peer's avatar URI from the local room profile when
available. Operation 212 takes the room ID and expected URI and returns the
current thumbnail, or no bytes if the URI is stale.

ABI 33 adds operation 217 on an owner session. It takes the pusher app ID,
push key, opaque local account scope and optional HTTPS gateway URL and returns
an empty success reply. Omitting the URL removes the pusher. The SDK owns the
authenticated request and token refresh.

ABI 32 adds operation 45 for sender-filtered, backwards room or thread edit lookup.
Operation 182 accepts an optional UTF-8 caption when queuing staged media.

ABI 31 adds a boolean date-order argument to live and archive searches. The SDK
applies it to the indexed query and its continuation cursor. The room-link
resolver returns the room ID and an optional event ID. Alias resolution can
succeed before joining, so the UI can ask before following a federated link.

ABI 30 appends unread threads to each room summary. Each entry carries the
thread root event ID and the SDK's unread message, notification and mention
counts. These counts are separate from the main-room counts and are available
before the client opens a thread timeline.

ABI 29 adds optional image attachment metadata to reply previews. Operation 216
loads a thumbnail by room, original event ID and image revision. Both thumbnail
and full-image requests check the current image content, including edits and
redactions, before reading media. Encrypted media keys stay in the SDK.

ABI 28 carries the sender's room avatar key and the optional Matrix timestamp
for each timeline read receipt. Operation 214 reads a member's display name
and avatar key from the account's local room state. Operation 215 loads a
96-pixel thumbnail through the SDK after checking that room member's current
avatar key. Thumbnail bytes are fetched separately from timeline updates.

ABI 27 appends the latest SDK event timestamp and optional Space avatar key to
room summaries. Operation 212 fetches the current Space thumbnail through the
owning account. Operation 213 returns cached or paged room highlights with
event IDs, senders, timestamps, thread roots and an optional history cursor.

ABI 26 adds an owned local archive handle. Operation 208 takes a store path,
protected store key, user ID and device ID. Operation 209 takes the query and
optional room ID and streams the existing cached-search batch schema. Operation
210 takes a search ID to request the next page. Operation 211 takes room ID,
event ID and optional thread root and returns the bounded local context as a
list of cached-search results. Only these archive operations read the handle.
The reader validates the saved crypto identity and opens SDK stores without
constructing a Matrix client. Stream cancellation and handle release use the
ordinary transport lifecycle.

ABI 25 adds operation 207, a bounded watch stream for the account search index.
Each subscriber receives the current ready, indexing or retrying state and then
changes, including when the search dialog is closed. Cancellation releases the
watcher independently of the sync-owned background worker.

ABI 24 adds account notification rules, room policies, Space membership, pins,
typing, forwarding and link-preview operations. The sync owner handles account
and room state. A timeline view can forward a selected event through its
account's SDK send queue. Cached search hits also carry the original event's
optional thread root so clients can open the matching reply directly.

Attachment records carry `contentRevision`, an opaque SDK-source-derived digest
including validated replacement identity and metadata. It contains no media URL
or key. Previews and saves carry that revision to the download call, which
rejects a stale revision before downloading. Gallery history uses SDK-decrypted events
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

Room summaries also expose the effective SDK notification mode, or an unknown
value while the required push rules or room metadata are unavailable. The
session retains one SDK notification-settings handle shared with its timeline
views; completed syncs refresh room summaries after account-data handlers run.
`ChatSession.setRoomMuted()` changes Matrix push rules through that SDK handle
and returns the confirmed room revision. Muting suppresses room message alerts,
including thread replies. Unmuting restores the SDK's room default: all messages
or mentions and keywords. Calling unmute on a room already known to be unmuted
leaves its existing mode intact. Other account-wide push rules still apply.
Timeline views cannot change account notification settings. This adds no local
mute-preference store, receipt action, sync owner or quit barrier.

Timeline messages carry edited state, a bounded reply preview, reaction summaries,
action capabilities, pending queue changes and edit/removal send states.
Actions take the active timeline's stable row ID; Rust resolves
its current SDK identifier across local-echo acknowledgement. Cancellation and
retry take SDK transaction IDs. Replies and edits use the SDK's relation-aware
APIs, and mutations remain on its durable send queue. Failed removals expose
cancel rather than retry because the SDK removal handle has no retry operation.

Focused history also uses the SDK room cache for reactions received outside
the loaded page. The summary, selected state, participant list and removal
action all use the same SDK aggregation. After adding a reaction, Bloat keeps
the room lock until the SDK timeline observes its local echo, with a one-second
limit. This closes the gap in which an immediate second toggle could enqueue
a duplicate reaction and block later sends.

Before delivering a reaction, the SDK queue checks the message's server
annotations for the current user's exact emoji. This also runs after offline
delivery resumes or a send loses its acknowledgement. An existing reaction
satisfies the queued request with its original event ID. The lookup is
limited to three pages of 100 events and three seconds. If it cannot find a
match, the usual transaction-ID-based send proceeds. Two devices sending
simultaneously can still race on a server that allows duplicate annotations.
On explicit removal, the SDK redacts all loaded copies for that user, message
and emoji. No reactions are removed in the background.

## Validation on macOS ARM64

Run the [local checks](development.md#local-checks), the two independent native
builds above, and the real Matrix fixtures affected by the change. Wire/ownership
changes also need bounded-stream cancellation, isolate teardown and release-bundle
verification; the [thread fixture](../tool/test_matrix_threads.dart) exercises
those lifecycle paths. Follow [release validation](development.md#extended-local-alpha-checks)
for packaging and platform acceptance.

Measured hashes, test counts and platform limits belong in dated records under
[benchmarks](benchmarks/), rather than in this guide's current-state prose.
For example, the [encrypted notification record](benchmarks/encrypted-notification-relations-macos-arm64-20261106.json)
records its source revision, checks and coverage limits; it is evidence for that
change, not a claim about all later commits. Earlier ABI validation is preserved
in the checkpoint archive (`docs/history/native-ffi-checkpoints-20261106.md` at `3978249`).

## Private SDK task-lifetime fix

The [matrix-sdk-common patch notes](../packages/bloat_matrix/rust/vendor/matrix-sdk-common/BLOAT-PATCH.md)
are the maintained record of the upstream version/checksum, license, task-monitor
registration fix and regression tests. `bloat_core` remains the default Rust
workspace member. The [check script](../tool/check.sh) also validates the patched
crate with its workspace lock.

Native fingerprints include the vendored source and C header. Patches require
the same reference build, independent hash match and mandatory native hook as
other native changes. Application cache resets and session replacement do not
substitute for fixing SDK lifetime defects.

## Private SDK timeline coherence fixes

The [matrix-sdk](../packages/bloat_matrix/rust/vendor/matrix-sdk/BLOAT-PATCH.md)
and [matrix-sdk-ui](../packages/bloat_matrix/rust/vendor/matrix-sdk-ui/BLOAT-PATCH.md)
patch notes define their source provenance, coherence fixes and regression tests.
The [eyeball notes](../packages/bloat_matrix/rust/vendor/eyeball/BLOAT-PATCH.md)
cover subscriber/waker ownership. Flutter does not repair protocol events or own
another crypto/event store.

The [encrypted search patch notes](../packages/bloat_matrix/rust/vendor/matrix-sdk-search/BLOAT-PATCH.md) describe index publication and filesystem durability. The [Ruma patch notes](../packages/bloat_matrix/rust/vendor/ruma-common/BLOAT-PATCH.md) cover push-rule evaluation.

Use `dart tool/sdk_patches.dart --offline` to verify cached upstream archives plus
the reproducible deltas. The [check script](../tool/check.sh) runs the patched SDK
tests. See the [repository workflow](development.md#repository-workflow) for
vendored-source maintenance; keep version/checksum/rationale details in each
patch's own notes.

## Earlier feature introductions

The following headings retain existing links to older ABI introductions. Their
original field lists, limits and validation totals are archived. For current
values use the linked implementations and the paired codecs above.

## ABI v6: Spaces, threads and incoming verification

Current behavior lives in [threads](../packages/bloat_matrix/rust/src/api/threads.rs),
[session timelines](../packages/bloat_matrix/rust/src/api/session.rs) and
[verification](../packages/bloat_matrix/rust/src/api/security.rs).
Original introduction and validation (`docs/history/native-ffi-checkpoints-20261106.md` at `3978249`).

## ABI v7: cached search, media storage and other devices

See [search](../packages/bloat_matrix/rust/src/api/search.rs),
[media](../packages/bloat_matrix/rust/src/api/media.rs),
[devices](../packages/bloat_matrix/rust/src/api/devices.rs) and the
[current maintenance guide](development.md#cached-search-and-account-maintenance).
Original introduction and validation (`docs/history/native-ffi-checkpoints-20261106.md` at `3978249`).

## ABI v8: room members, mentions and room management

See [room directory](../packages/bloat_matrix/rust/src/api/room_directory.rs),
[room operations](../packages/bloat_matrix/rust/src/api/rooms.rs) and their
[public Dart API](../packages/bloat_matrix/lib/src/client.dart).
Original introduction and validation (`docs/history/native-ffi-checkpoints-20261106.md` at `3978249`).

## ABI v10: thread directory and separate room replies

See [thread operations](../packages/bloat_matrix/rust/src/api/threads.rs) and the
[thread fixture](../tool/test_matrix_threads.dart).
Original introduction and validation (`docs/history/native-ffi-checkpoints-20261106.md` at `3978249`).

## ABI v11: durable thread media and SDK thread read counts

See [thread operations](../packages/bloat_matrix/rust/src/api/threads.rs),
[read-state handling](../packages/bloat_matrix/rust/src/api/read_state.rs) and the
[encrypted attachments guide](encrypted-attachments.md).
Original introduction and validation (`docs/history/native-ffi-checkpoints-20261106.md` at `3978249`).

## ABI v12: paginated room media

See [room media](../packages/bloat_matrix/rust/src/api/media.rs) and its
[real history fixture](../tool/test_media_history.dart).
Original introduction and validation (`docs/history/native-ffi-checkpoints-20261106.md` at `3978249`).

### Complete history and streamed attachments

Cached search keeps a native immutable snapshot behind its stream. The response
includes a search identifier, page number and indexing progress; requesting the
next page continues that snapshot. Preparation batches and result pages bound
working memory, not the number or age of searchable stored events. Export reads
the same SDK index chronologically in bounded batches and the app writes each
batch to a native atomic Save transaction.

Attachment upload uses an opaque transfer resource: begin validates metadata and
the homeserver limit, writes append contiguous chunks of at most 256 KiB, and
finish transfers ownership to the SDK durable queue. Releasing unfinished work
removes its protected staging. Download preparation is a cancellable stream,
including before it produces its first item. Its item is a transfer resource
with the verified file size; reads use bounded chunks. The Dart decoder returns
the resource itself, with size stored on it, so normal reply-buffer claiming
owns it. Returning a tuple containing a resource would leave it unclaimed and
cause native cleanup.

The complete native schemas remain in the Rust/Dart sources linked above.
Preview byte buffers retain their independent safety limits; full-file Save
and upload use the streaming APIs.

### Search dependency advisory review

The search dependency audit also reports
[RUSTSEC-2026-0253](https://rustsec.org/advisories/RUSTSEC-2026-0253.html) for
Tantivy's `lru` 0.16.4 dependency. The defect requires `LruCache::pop()` and a key
whose destructor panics. Tantivy 0.26.2's sole LRU use is its document-store cache
(`src/store/reader.rs`), keyed by `usize`; it calls `get`, `put`, `len` and
`peek_lru`, with no `pop` call or user-defined key destructor. That trigger is
not reachable through this usage. Keep the advisory visible in audits and
recheck this reasoning when changing Tantivy or introducing another `lru` user;
do not treat it as a blanket dependency exemption.
