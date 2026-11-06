# Development checkpoints preserved on 2026-11-06

These sections preserve implementation and validation notes from
`docs/development.md` at commit `6fd672c`. They describe the revisions and test
runs recorded at the time, including superseded behavior, dependency versions,
ABI versions and suite sizes. They are not the current setup guide or a claim
that those results apply to the current checkout.

Use the [development guide](../development.md) for current commands and policy,
the [native guide](../native-ffi.md) for the bridge contract, and the
[documentation map](../README.md) to find the maintained source for a topic.
Local commands mentioned below are historical evidence; consult the current
guide before running them.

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
See [the rendering record](../benchmarks/history-search-macos-arm64-20261031.json)
and [performance notes](../performance.md#history-and-search-rendering-2026-10-31)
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
logs for this batch and the ABI v10 section in [native FFI](../native-ffi.md).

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
native lock. The release UI probe and limits are in [performance](../performance.md).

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
[measured workload and limits](../performance-matrix-2026-10-29.md#daily-settings-spaces-and-threads-regression-2026-10-31-utc).

Normal Debug, Profile and Release builds have been restored to `lib/main.dart`.
All three pass strict signature verification and contain none of the profiling
or browser-test entry-point markers. No production account was launched for
acceptance; fixtures use separate Keychain namespaces and disposable stores.

## Historical Synapse versions and local federation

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
 zero fixture stores. See the [compact daily-use acceptance record](../benchmarks/daily-use-macos-arm64-20261031.json)
 for exact workload, verification counts, native hash and the unverified physical
 sleep/wake outcome. `tool/test_room_directory.dart` additionally verifies encrypted
 reply and thread mentions. No remote repository operation or production-account
 login is part of these checks.

## Early local-check checkpoint

The read-state and message-anchor pass completed 80 Flutter tests, nine package
tests, ten Rust unit tests, the encrypted SDK/recovery/SAS probe, six process and
room-workflow tests, the macOS encrypted-chat test and five native smoke tests.
A second source compilation matched the locked native SHA-256. The AOT ABI
fixture and cancellation check passes with wire schema v2. The normal macOS
app is rebuilt after the desktop harness.


## Superseded workspace summary

The old current-implementation list contained these stale limits and composition
claims when it was archived. The maintained guide now links the implementation
for numeric limits and describes persisted compositions.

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

- Reply/edit composition is scoped per room. Editing preserves the ordinary
  draft, Escape restores it, and enqueue completion cannot clear newer typing or
  a newer target. SDK edits retain reply relations and local-echo identity. Queued
  operations are durable; unsent edit buffers and reply/edit mode are currently
  memory-only and do not restore after quitting. Ordinary drafts still persist.
  Opening message menus/dialogs obscures the read tracker until they close.

## Milestone 0 backlog checkpoint

- Expand provider/server interoperability beyond the disposable local fixtures.
  Bloat's actual browser login/cancellation, saved-account restore, incoming SAS
  and independent-client recovery now pass their acceptance checks.
- The 1,000-room/30-minute Glass soak, normal-binding deep-history release
  workload, cached offline startup and normal idle checks are recorded in
  [performance results](../performance.md). Extend measurements for new workloads;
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
  [the compatibility record below](../development.md#local-sync-and-federation-compatibility)
  explains why that does not authorize switching a live session's sync owner.
- Consider incremental timeline updates if measurements justify changing the
  bounded snapshot ABI. Preserve SDK ownership and the verified timeline cache
  limits rather than adding an independent app-side sync/history cache.
- Continue retention audits when adding caches or local search. Add cache-removal
  controls for archived account data and validate the
  Linux/Windows implementations and source-build hashes before advertising them.
