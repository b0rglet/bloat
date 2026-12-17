# macOS application profiling

## Deferred profiling: notification-rule reevaluation (C1)

Deferred by user decision on 2026-11-06. The repeated work is confirmed in
source, but its cost has not been measured and no user-visible slowdown has
been established. Keep the implementation unchanged pending a decision to profile.

The [native timeline loop](../packages/bloat_matrix/rust/src/api/session.rs)
rebuilds the presentation snapshot and SDK push context on timeline updates and
own-read-receipt changes. It reevaluates notification rules for non-own events
in the bounded output window even when only the read position changed. These
classifications support local unread/notification counts; the rule pass does
not itself deliver desktop alerts.

If revisited, measure receipt-only and busy-room updates before changing the
implementation. Separate snapshot construction, push-context/rule work and
delivery latency. Any reuse must account for changed notification rules, room
state, edits and newly decrypted content; caching unchanged rows alone is not
enough. Record the workload, source revision and measured impact before deciding
whether added caching or invalidation logic is worthwhile.

## Deferred profiling: read-state workspace saves (C2)

Deferred by user decision on 2026-11-06. The extra save cost has not been measured,
and no user-visible slowdown has been established. Leave the implementation
unchanged.

The [controller's read-state listener](../apps/bloat/lib/core/chat_controller.dart)
updates the workspace and immediately flushes it, bypassing the
[writer's normal debounce](../apps/bloat/lib/core/workspace.dart). Writes remain
serialized, and changes arriving during a write can still share a later
snapshot. This does not establish one physical disk write per read notification.
The [read coordinator](../apps/bloat/lib/core/read_coordinator.dart) also saves
before sending receipts; local progress must remain durable when no receipt is
sent. If revisited, measure save frequency and serialization/encryption/write
cost under real read and reminder activity before changing the persistence policy.

## Measured gallery revision requests (C3)

Baseline measured on 2026-11-06 using the public `ChatSession.roomMedia` API, real
encrypted rooms and the hash-verified native library. The
[aggregate report](benchmarks/media-history-macos-arm64-20261106.json) records
the source/native identity, harness hashes, host, individual samples and controls.

Every measured 100-original-message page made one history request and **100
edit-history requests**, including pages containing no attachments. Three
repeats per case produced these median API completion times:

| Added delay per HTTP request | Text only | 10 attachments | Text edited into an attachment |
| --- | ---: | ---: | ---: |
| 0 ms | 89 ms | 84 ms | 78 ms |
| 50 ms | 3,037 ms | 3,019 ms | 2,999 ms |
| 150 ms | 8,147 ms | 8,171 ms | 8,173 ms |

These are warm metadata calls, excluding fixture setup, login, key recovery and
media downloads. The proxy adds a fixed delay before forwarding each request;
this is neither a real-world RTT measurement nor Flutter rendering latency.
Background sync requests are reported separately. All 27 samples resolved the
expected canonical attachment IDs with no missing keys or skipped items.

The edited case keeps its replacement outside the measured page and verifies
the resulting encrypted attachment bytes before timing. Filtering out original
text messages would lose that valid gallery entry.

The [gallery edit filter](../packages/bloat_matrix/rust/src/api/media_edit_filter.rs)
now uses the server's explicitly advertised reverse-relation filter to identify
messages requiring revision lookups. A bounded unfiltered query establishes
which originals the queried range actually covers, including servers with an
exclusive cursor boundary. Only covered originals absent from a complete
filtered result skip their per-message lookup. Missing edit summaries alone
are never treated as evidence of no edits.

Small pages and servers without the advertised filter keep the existing path.
Malformed responses, incomplete pagination, request failures or the shared
probe deadline also fall back to normal revision resolution. The query result
is used only for the current call; there is no new edit cache. Download-time
revision and encryption checks remain in the
[existing resolver](../packages/bloat_matrix/rust/src/api/media.rs).

The [follow-up measurement](benchmarks/media-history-filter-macos-arm64-20261106.json)
repeated the same 27 samples on the same host. Text-only and mixed pages used
three history requests and one revision request instead of 101 gallery requests;
the edited case used four history requests and two revision requests. All
correctness controls and cleanup passed. Median API completion times were:

| Added delay per HTTP request | Text only | 10 attachments | Text edited into an attachment |
| --- | ---: | ---: | ---: |
| 0 ms | 26 ms | 28 ms | 29 ms |
| 50 ms | 278 ms | 285 ms | 413 ms |
| 150 ms | 690 ms | 703 ms | 1,020 ms |

Two independent pinned native builds matched. Validation also passed 99 Rust
unit tests, 489 app tests, 26 package tests, encrypted revision/history probes,
analysis, formatting, Clippy, license checks and a macOS ARM64 Release bundle
audit. Three existing fixture entrypoints/tests remain ignored by ordinary
Rust unit invocation. The record distinguishes real-server coverage from the
synthetic malformed-response cases and source-reviewed missing-edit-key path.

Reproduce with `dart tool/setup_tuwunel.dart`,
`dart tool/setup_matrix_interop.dart`, then
`dart tool/profile_media_history.dart`. The
[driver](../tool/profile_media_history.dart) creates disposable local accounts
and writes a private aggregate report under `.tools/media-history-profile/`.

## Complete local search and bounded processing

The earlier repeated-scan profiling item (C4, deferred on 2026-11-06) was
superseded by the complete-history correctness work on 2026-11-14. The
[native search](../packages/bloat_matrix/rust/src/api/search.rs) now uses an
SDK-owned encrypted index of all stored room and thread text. Initial indexing
and catch-up use resumable batches. Results use immutable snapshots with keyset
pages; page size is a memory/transport bound, not a total result or history cap.

The search dialog shows indexed matches immediately. In a signed-in room it
also requests older history in batches until the SDK reaches the beginning.
The index orders each query by the selected date direction and scrolling
requests subsequent pages. A reader on a deeper results page keeps their
place during intermediate batches. Edits, redactions, decryption and
ignore-policy changes invalidate stale snapshots. While the room's history
loads, an invalidated query refreshes behind its current rows instead of
clearing them, and no progress row is inserted above results that are already
shown, so the list neither empties nor shifts. Closing search releases
its query and cancels further history requests.

Scale checks use a real encrypted SQLite cache with 365,250 synthetic stored
events (five years at 200 messages/day). This is local-store/index validation;
it does not claim that many encrypted events were fetched from a homeserver.
Record release timings and memory separately from debug tests, including initial
indexing, cold reopen, common/sparse queries and subsequent pages.
The [measurement record](benchmarks/local-search-index-macos-arm64-20261114.json)
includes the reproduction command, binary identities and coverage limitations.

The 2026-11-14 Release run built the current index over all 365,250 events in
255.8 seconds, with peak process RSS about 557 MiB. Initial indexing is a
resumable first-use cost. A subsequent process using that persisted index
prepared it in 284 ms and returned the first 100 common-query matches in 428 ms.
It exhaustively paged all 365,250 matches in 79.9 seconds; peak process RSS for
that run was about 113 MiB. Applying a list of 4,097 ignored sender IDs that
excluded the entire corpus returned an empty page in 58 ms without decoding it.

The same run traversed all 365,250 export records chronologically in 66.9
seconds using the app's 32-record page size. Export snapshots prefetch at most
1,024 address/order pairs, decrypt records on demand, and the Dart writer
coalesces output into 64 KiB writes. The traversal measurement excludes Dart
encoding and destination writes. These checks ran alongside native builds;
they are neither homeserver ingestion nor idle-machine/p99 latency benchmarks.
Reopening the SDK store within the same process was measured separately and
must not be interpreted as a cold filesystem-cache measurement.

### Search and result navigation on November 18

During account sync, committed event-cache writes wake the encrypted indexer.
The worker groups arrivals over 150 ms, drains up to 1,024 changes at a time,
and checks immediately at startup and every 30 seconds when idle. Foreground
search can use the same writer between batches.
Typing a query waits 100 ms for a pause. Pressing Enter starts a pending query
immediately. An all-account search publishes matches from ready accounts while
the others prepare their indexes. The combined list settles into chronological
order as accounts respond. Finishing a history load, or stopping it after a
page arrives, reruns the active query with the newly cached messages.

A click on a loaded message scrolls the existing conversation to that event.
An older result opens a focused context. Indexed thread replies carry the parent
ID from the original event, including when newer text came from an edit. In a
multi-account search the selected result also carries its owning account.

Three release processes searched a persisted encrypted SDK cache of 365,250
synthetic messages on the Apple Silicon VM. The figures exclude the typing
delay, Flutter rendering and network history retrieval. [Benchmark record](benchmarks/conversation-search-macos-arm64-20261118.json)

| Indexed operation | Run 1 | Run 2 | Run 3 |
| --- | ---: | ---: | ---: |
| First 100 matches for a term in every message | 92 ms | 62 ms | 53 ms |
| All 37 matches for a sparse term | 122 ms | 67 ms | 67 ms |
| First 100 common matches after reopening the store | 66 ms | 52 ms | 56 ms |
| No-match query after reopening the store | 9 ms | 9 ms | 10 ms |

Building the index from an already-populated encrypted store took 126.6 seconds
in a separate foreground run. An immediate first search can still wait for
that backlog. Idle preparation reduces how often the user encounters it.

The previous SQLite cache counted every event link in a room to initialize
the SDK's timeline ordering. Two fresh-process measurements on independent
fixture copies took 1,239 and 1,816 ms to open the first selected event. The
timeline trace placed 1,235 ms of the first sample inside the native builder.
Schema v20 maintains the item count when a chunk changes. Opening an event
in the same room now reads 2,854 chunk summaries for its 365,250 stored
messages. The upgrade backfills existing counts once. The stand-alone SQL
backfill took 1,351 ms on a separate copy. A release retest on schema v20
returned the first 100 common matches in 82 ms, all 37 sparse matches in
106 ms and an empty result in 11 ms. It paged all 365,250 common matches and
exported all 365,250 records.

Two fresh processes on separate copies of the upgraded store returned the first
selected event in **232 and 299 ms**. The next four selections took 44–101 ms.
Each found the original event in the first timeline batch, with zero history
requests. A third process that subscribed to room sync for four seconds before
searching opened its first selection in 184 ms. OS filesystem caches remained
enabled, and other builds were running.

The first broad query through Dart took **548 and 524 ms** in the two
fresh processes. Across 38 subsequent broad queries, the median was 45 ms
and p95 was 51 ms. The four-second idle run returned its first broad page in
269 ms. Restoring the account took 3,558 ms when upgrading the schema and
976–1,043 ms on the two upgraded copies. The UI typing delay and the first
build of a missing search index are separate costs.

The final library also ran against the same encrypted corpus after fixing
search ownership on account shutdown and persistence of network event context.

| Final packaged run | First broad page | Median of next 19 broad queries | p95 of next 19 | First selected event |
| --- | ---: | ---: | ---: | ---: |
| Fresh app process | 395 ms | 50 ms | 59 ms | 213 ms |
| Four seconds of room sync before searching | 148 ms | 46 ms | 50 ms | 56 ms |
| Restore after a room timeline and search in the same process | 168 ms | 44 ms | 50 ms | 50 ms |

Each run opened the exact event from all five years without a network history
request. These are first native batches decoded by Dart. The desktop tests
measure when Flutter actually displays the target.

Building the result list could also stall the UI after the search had
finished. Formatting eight excerpts for long pasted messages used to allocate
and lowercase individual characters across each entire body. In three paired
Dart AOT runs, median time per eight excerpts fell from **34–35 ms to 1.3 ms**
for an ASCII log and from **38–39 ms to 5.2–5.3 ms** for multilingual text.
The match was near the end in both cases. The result row now locates the match
and formats the visible slice, with Unicode-aware offsets and collapsed
whitespace. These measurements exclude text layout and painting.

Before the excerpt change, a one-minute Release rendering run used 1,000
generated rooms, 100,000 virtual messages and up to 500 loaded rows per pane. All 367 room
jumps and 367 thread jumps brought the intended message on screen. The p95
time to visible was at most 36 ms for room results and 21 ms for thread
results. Of 2,473 frames, 146 exceeded 16.7 ms during build and one during
rasterization. These timings cover navigation and rendering with generated
content, independently of the real encrypted desktop test.

To reproduce the public-ABI check, make a writable copy of the marked
five-year fixture and run `dart run tool/profile_cached_search.dart <copy>`
from `packages/bloat_matrix`. The benchmark times account restoration, the
first decoded page and the first focused event batch. It checks an exact event
ID in each of five years and fails if the SDK requests network history.
`dart tool/profile_history_search.dart` from the repository root times the
separate Flutter rendering workload and checks the selected row intersects
its visible viewport. Pass `--idle` to the public-ABI benchmark to give room
sync four seconds to prepare the index. Pass `--reopen` to open a room, search,
shut down the account and restore it in the same process before measuring.

The local Matrix desktop test records searchable messages before shutting down
an encrypted account, then requires those same events after restore. It opens
a historical permalink beyond the live pane, disconnects the homeserver, and
checks that tapping its search result visibly highlights the exact event.
All 60 pre-restore search matches survived. In one debug integration run,
the result appeared 369 ms after entering the query and the selected row was
visible 158 ms after the click. This includes the input debounce for the first
measurement and the test driver’s 100 ms polling interval for both.

### Combining results across accounts on November 19

The dialog adds newly fetched matches to an ordered set and reuses its visible
rows while another account reports indexing progress. A Flutter host benchmark
compared this with collecting and sorting every loaded match on each update.
Both implementations received identical batches and produced the same event
and account at every visible position. Times are medians of 19 paired runs
and cover the complete sequence of list updates. Database queries, widget
layout, and painting are outside the measurement.

| Workload | Previous | Updated |
| --- | ---: | ---: |
| Five devices return 100 matches each, then a sixth reports progress 100 times. Show the newest 100. | 8.10 ms | 0.20 ms |
| Six devices return interleaved timestamps in 60 pages of 100. Extend the visible limit through all 6,000 matches. | 49.32 ms | 6.18 ms |

## Deferred profiling: temporary receipt timelines (C5)

Deferred by user decision on 2026-11-06. The
[read-state update](../packages/bloat_matrix/rust/src/api/read_state.rs) constructs
a temporary SDK timeline when the room has no matching active timeline. This
adds work, but its cost has not been measured; it does not imply downloading the
room's entire history. Leave the implementation unchanged.

The [SDK receipt sender](../packages/bloat_matrix/rust/vendor/matrix-sdk-ui/src/timeline/mod.rs)
checks read positions before sending. If revisited, measure inactive-room read
updates and preserve those ordering checks when considering timeline reuse.

## Closed: repeated room-listener registration (C6)

Closed by user decision on 2026-11-06. The
[room summary](../packages/bloat_matrix/rust/src/api/rooms.rs) calls
`listen_to_room` repeatedly, but the
[SDK registration](../packages/bloat_matrix/rust/vendor/matrix-sdk/src/latest_events/mod.rs)
reuses an existing room entry; listeners do not accumulate. The
[client](../packages/bloat_matrix/rust/vendor/matrix-sdk/src/client/mod.rs)
initializes the shared service once. Repeated lookups remain, with no measured
performance defect.

The [session's metadata refresh](../packages/bloat_matrix/rust/src/api/session.rs)
also gates its 50 ms timer on dirty metadata rather than continuously publishing
idle room summaries. No implementation change is needed for this finding.

## Deferred profiling: loaded thread-directory pages (C7)

Deferred by user decision on 2026-11-06. The
[thread overview](../apps/bloat/lib/core/thread_overview.dart) refreshes from
the first cursor through the loaded page depth while visible and online.
Repeated requests are confirmed, but no slowdown has been measured. Retaining
fresh server results also updates reply counts and removes obsolete entries.
Measure realistic directory sizes and server latency before changing that policy.

The separate N4 correctness issue was fixed on 2026-11-06: activity that requests
a refresh during an active fetch now retains one follow-up refresh. Room changes,
visibility and connection state still control whether that refresh runs. This
correction preserves the loaded-page refresh policy; its profiling remains
deferred.

## Deferred profiling: all-room viewed-set rebuilding (C8)

Broader profiling deferred by user decision on 2026-11-06. The
[notification coordinator](../apps/bloat/lib/core/notification_coordinator.dart)
coalesces read changes, then visits tracked rooms and obtains each room's
[bounded viewed-event set](../apps/bloat/lib/core/read_state.dart). The repeated
set construction is confirmed; its cost has not been measured. Profile real
room/read activity before introducing a dirty-room or delta-update mechanism.

The repeated notification-clearing requests (N2) were fixed on 2026-11-06.
Acknowledgments now cover the current bounded viewed-event set instead of
evicting IDs above an unrelated 1,000-entry cap. IDs that leave that set and
rooms removed from read tracking are pruned. Failed clears remain retryable;
an older failed request cannot discard a newer acknowledgment of the same ID.
The [regressions](../apps/bloat/test/notification_clear_churn_test.dart) cover
sets larger than the old cap, new IDs, pending requests, failures and pruning.
This change does not optimize the broader all-room scan.

## Deferred profiling: aggregate draft validation (C9)

Deferred by user decision on 2026-11-06. The ordinary
[draft save path](../apps/bloat/lib/core/chat_controller.dart) copies the draft
map and checks its full encoded size through
[workspace admission](../apps/bloat/lib/core/workspace.dart). The
[composer listener](../apps/bloat/lib/features/composer/message_composer.dart)
can also run for selection or composition changes. This is bounded synchronous
work, but no typing slowdown has been measured.

Measure realistic saved-draft sizes before optimizing. Preserve the per-draft
and aggregate storage bounds, including JSON escaping and UTF-8 byte semantics,
so admitted drafts remain readable after restart.

## Deferred profiling: device verification polling (C10)

Deferred by user decision on 2026-11-06. The
[verification notice](../apps/bloat/lib/features/account/device_verification_notice.dart)
periodically checks security status while online and unverified, with a slower
retry after a failed check. A verified result stops polling; going offline
cancels the timer. The [native status query](../packages/bloat_matrix/rust/src/api/security.rs)
reads SDK state and the local crypto store rather than requesting the identity
from the homeserver. No material cost has been measured. Profile this path
before replacing polling with a new event stream.

## Closed review finding: native source hashing (C11)

Closed without implementation changes by user decision on 2026-11-06. The
[native build hook](../packages/bloat_matrix/tool/native_build.dart) hashes its
pinned inputs to identify the source-build cache, then separately verifies the
cached or newly built library against the native lock. Both checks are needed:
the library hash alone does not identify source changes. This is build-time
work, not application runtime work. Preserve source identity and artifact
verification; removing either is not an appropriate optimization.

## Deferred profiling: immutable wire lists (C12)

Deferred by user decision on 2026-11-06. The
[wire reader](../packages/bloat_matrix/lib/src/ffi/wire.dart) decodes elements
into an intermediate list and returns an immutable copy. The extra allocation
is confirmed, but no allocation profile or user-visible slowdown establishes
a need to change it. Preserve immutable model lists and decoding bounds when
evaluating any future alternative.

## Profiling workflow

Profiling drivers and diagnostic capture tools now use Dart directly. Python
execution is prohibited. Current real-server drivers use source-built Tuwunel
1.9.4 (`dart tool/setup_tuwunel.dart`). The dated results linked below retain the
server/tool versions used for those runs; the tooling migration does not turn
them into validation of the replacement harness. Run the headless tooling checks
with `bash tool/check_tools.sh` before an explicitly authorized GUI measurement.

The [first recorded baseline](performance-baseline-2026-10-29.md) exposes frame
budget misses during room changes and the burst workload. A subsequent
[CPU-guided change](performance-followup-2026-10-29.md) reduces hidden row-control
work and improves the observed results. Those early runs did not meet the
targets; later scoped release runs below do, including the October 31 adopted
UI, 1,000-room soak, cached startup and idle measurements.
The [history-window follow-up](performance-stalls-2026-10-29.md) removes the
remaining long restore/jump stalls, with frame-level CPU correlation and
viewport/anchor/read regressions.

Run from the repository root with no other Flutter build/test running:

```sh
bash tool/profile_macos.sh
```

The helper selects ARM64 for this run using `FLUTTER_MACOS_ARM64_ONLY`, without
changing global Flutter settings.

The runner uses a profile build and the full desktop shell with 1,000 room
summaries and 100,000 generated historical messages. Only the loaded window is
generated; snapshots and retained fixture sends are capped at 500 messages.
It switches rooms, loads history, types and scrolls during a 30-second fixture
send burst, repeats room switching/scrolling for 60 seconds, then idles for
30 seconds. The burst requests 100 sends/second; the report records the achieved
count. Fixture acknowledgements produce a second update for each send.
`BLOAT_PROFILE_FORMATTED=true` gives every other generated message Matrix HTML
(inline code, lists, a code block, links and emphasis) to measure formatted
rendering; the report's workload description says when it was on. The sample
messages live in the performance test, which passes them to the preview
fixture's `historyText` hook.

Reports stay in ignored `.tools/performance/<UTC timestamp>/`. `report.json`
contains per-stage build/raster frame distributions, counts over both 60 Hz and
120 Hz frame budgets, room-switch timings, and one-second host `ps` RSS/CPU
samples matched to the measured app PID. `flutter.json` records the toolchain.
`command-*.log` retains each profiling or restoration command's output while
the same output remains visible in the terminal.
The report also records macOS, processor and stage timestamps. Function-level
CPU samples are retrieved from the app's VM service after the workload and
written as `cpu-<phase>.json`, with inclusive/exclusive summaries in the report.
These contain stacks and function metadata, not heap objects or message data.
The report records requested and returned sample ranges; a bounded VM sample
buffer can omit earlier activity in a long run. RSS covers the
whole process including Dart and the Flutter engine. Rust Matrix work is not
exercised by this fixture.
CPU is the recent-usage estimate provided by `ps`, and includes harness overhead.
Room-switch latency ends after a frame displays the received fixture snapshot;
startup is from mounting the fixture app, excluding process/engine launch.

For the planned 30-minute retention and five-minute idle checks:

```sh
BLOAT_PROFILE_SOAK_SECONDS=1800 BLOAT_PROFILE_IDLE_SECONDS=300 \
  bash tool/profile_macos.sh
```

These measurements cover UI behavior and resource retention with synthetic
updates. They do not measure Matrix sync/decryption, native SDK cache retention,
encrypted attachments, real network catch-up, or cached process-launch latency.
The encrypted local-server suite validates functionality separately. Add matched
real-server profiling workloads before declaring the application's performance
targets met or comparing it with another client. Confirm the display refresh
rate and test window dimensions for any release acceptance run.

The harness app uses fixture state without accounts. The profiling helper now
restores both Profile and Debug products to `lib/main.dart` after success or
failure, then finalizes and verifies each normal app. It holds the shared desktop
build lock through profiling and restoration. Interrupting the profiling run
stops its owned processes before restoration; Debug restoration is still
attempted if restoring Profile fails.

## Real encrypted Matrix workload

Run `bash tool/profile_matrix.sh` on macOS. It provisions disposable Tuwunel
accounts, trusted peer SDK processes and three encrypted rooms; it never uses the
persistent development accounts. Setup saves an isolated Keychain account/cache
in a first application process. A second, fresh profile process restores it and
measures encrypted history/room switching, peer traffic while typing/scrolling,
offline queue/reconnect, an additional in-process restore, a 30-minute active
memory soak and five-minute idle period. `BLOAT_PROFILE_SOAK_SECONDS` and
`BLOAT_PROFILE_IDLE_SECONDS` can shorten a harness smoke run; such runs are not
long-soak evidence.

The real workload uses fully live Flutter frames, including while awaiting network events.
These force rendering during the nominal idle phase and can wait for frames when
the window loses foreground visibility. Treat that idle CPU as harness overhead;
record visibility interventions rather than silently excluding long switch waits.
Reports include the preparation process separately, verify both completion and
stage, and record frame summaries and achieved workload counts. Whole-process
RSS/CPU samples stream to `resources.ndjson` during the run and are included in
`report.json`. Native SDK memory is included; the peer and server are separate
processes. CPU sample retention is VM-buffer limited, so long runs may no longer
contain samples for early phases. The harness does not claim otherwise. A fresh
process cached restore is measured from Dart's restore call through a decrypted
conversation; it excludes OS launch and engine initialization before Dart main.

The helper restores the ordinary Profile and Debug applications after success or failure.
Tests use no actual OS alerts and do not change notification preferences. Avoid
CPU-heavy builds/tests during the measured application workload.

For a five-minute idle measurement with normal Flutter scheduling, run
`bash tool/profile_matrix_idle.sh`. This uses a regular `WidgetsFlutterBinding`,
real encrypted sync and a 30-second warmup, with no `flutter_test` binding.
`BLOAT_IDLE_SECONDS=5` is a harness smoke check only. Its report includes frame
count, RSS and CPU calculated from accumulated process CPU time. Leave the
measured app undisturbed and avoid concurrent builds. See the
[recorded encrypted results and limitations](performance-matrix-2026-10-29.md).


For a fixed-data retention run with normal Flutter scheduling, use
`bash tool/profile_matrix_retention.sh`. It seeds three encrypted rooms with 600
messages before measuring, warms every room/context, then repeats room switching,
scrolling, draft edits and historical event jumps for 30 minutes. No messages are
added during measurement. Frame statistics use fixed 1,001-bucket histograms
(0.1 ms bins, with an overflow bucket); the app retains no frame-timing list.
The report records exact maxima, percentile upper bounds, actual foreground
checks, independent host checks for the unlocked/foreground session every
15 seconds, 5-minute RSS windows and whole-process CPU/RSS. A foreground change
can trigger at most three app-side and three host-side recovery attempts; each
is recorded, and a locked desktop or failed/repeated recovery cancels the run.
No timings, memory samples or outliers are removed for a recovered interruption.
Runs with recoveries are wall-clock retention evidence, not uninterrupted
foreground latency acceptance. Cached room-switch timing
ends after an actual Flutter frame, before the extra history pagination.
`BLOAT_RETENTION_SECONDS=10` checks the harness only. The full run requires the
window to remain focused and restores both ordinary macOS products afterwards.

Room opening now records three separate timings: first SDK presentation batch,
first completed frame with visible messages, and visible decrypted text. The
last check matches the rendered visibility report's content hash to a text
message; a missing-key placeholder does not satisfy it. First-batch missing-key
counts are reported separately. Frame completion is an upper bound on the app's
presentation work, not an OS input-to-photon measurement.

The workload deliberately requests at least 180 history rows and pauses 80 ms
between those requests. `max_switch_with_pagination_micros` includes those
pauses; it is not a decryption benchmark. A warm SDK timeline now retains its
loaded history, so these repeated opens normally need no extra pagination.
The SDK cache retains three live rooms and one event context using separate
eviction limits. SDK objects remain in Rust, with their normal sync, edits and
late-decryption tasks; Flutter holds only the active presentation window.
This limits retained timeline owners, not the SDK's entire event/cache memory.

For a local Rust fixture build with the `fixture-diagnostics` Cargo feature,
`BLOAT_TIMELINE_TRACE=1` enables a short trace. Production libraries omit the switch.
Its first-update native trace reports cumulative SDK-open, subscription,
read-anchor and publish durations plus message/missing-key counts. It contains
no room/event identifiers or content. Leave it off for resource acceptance runs.

The current workload waits 300 ms after each draft edit, allowing the actual
250 ms visibility dwell to mature. It exercises local read progress, SDK receipt
updates and encrypted workspace persistence as well as rapid switching. This
pacing differs from the earlier 100 ms pause; compare achieved cycles and frame
counts, rather than treating CPU percentages as matched throughput.

Late builds retain at most 32 timestamps and phase names for diagnosis. Use
`dart tool/capture_retention_cpu.dart <running-probe-log> <private-output-dir>`
only for a separate short run of at least 45 seconds. It enables the VM profiler
and extracts three bounded CPU sample ranges, recording those interventions.
Sample extraction can pause the VM; its delays are not production loading
latency or acceptance evidence. No heap objects or account records are queried.

Timeline selection uses the messages' known chronological order for comparisons
between rows. Flutter retains geometric ordering within an IRC row. The ordered
container sits inside the viewport and below Flutter's scrolling selection
handler; mouse edge dragging/autoscroll, copying and selection endpoints through
row changes have regression coverage. This avoids sorting every column of every
mounted row by repeated global render transforms. Only public Flutter APIs are
used.

The viewport's offscreen construction extent is now zero: it selects and lays
out the visible destination in the current frame instead of constructing extra
rows on every cold open. Native scroll physics remain in the standard
`CustomScrollView`; SDK history prefetch happens independently ahead of the
loaded-message boundary. First-frame scrolling, large jumps, mixed-height
restoration, selection autoscroll and incoming messages during momentum are
covered by the widget suite.


## Navigation on a busy account (2026-12-03)

`dart tool/profile_navigation.dart` (after `bash tool/setup_matrix.sh`) measures
room switching and thread opening in a fresh profile-mode process, against a
disposable Tuwunel server behind a proxy that adds 60 ms to every request and
counts requests by kind. Two encrypted peers provision eight rooms: four with
500 plain and 60 formatted messages, four with 150. A thread root in the first
room gets 40 replies while the application is syncing, two per sync, then
reactions on every third reply and edits on every tenth. The application reads
the long rooms back to their 500-message window before a second process
restores the account and measures first visits, paging to the window, warm
returns, cold returns with one room kept loaded, opening and reopening the
thread, typing and switching while messages arrive. The report holds paint and
settle times per switch, request counts, frame histograms and a Dart CPU
profile per phase.

The fixture build keeps the stable local signing identity, so the Keychain
recognises it across rebuilds, and turns off the hardened runtime: the profile
entitlements do not disable library validation, which otherwise rejects the
separately signed Flutter framework at launch. `tool/profile_macos.sh` builds
its fixture the same way. Both then rebuild the normal Profile and Debug apps,
which keep the hardened runtime. A locked screen or a covered window throttles
frames; latencies from such phases are invalid, though
per-frame build times still compare. Each phase records the median wait for
an empty frame before and after it (`frame_wait_ms` in `intervals`); a wait
well above one display refresh means the window was throttled. A keystroke is
measured as two frames, the field's focus and the edit.

Opening the thread on the old code (`00e51ef`, all phases at 52 to 59 fps)
painted no replies. The automatic fill stopped after one page, and 40 presses
of Load earlier messages, 53 `/relations` requests and 26.5 s later the pane
still showed 36 of 40 replies. The thread was stored as one gap per sync
batch, so each press resolved one gap and added about one reply. With the
fixes, the same thread painted all 40 replies at once (99 ms; one `/relations`
request, then settled at 116 ms) and needed no presses; reopening it was
equally complete. Room switching was unchanged within noise (warm returns
paint in 51 to 68 ms; cold returns refill 500 messages in 120 to 305 ms). The
worst cold-return frames improved (build p99 28.3 to 15.6 ms; frames over
16.7 ms from 6 to 2) because queued timeline changes now produce one snapshot.
A warm switch still spends one or two frames of 25 to 35 ms laying out and
building the new room's rows.

Rerun with the window visible (every phase's empty-frame wait 16.2 to 17.6 ms),
a keystroke took 33 ms, the two-frame floor; the 350 ms keystrokes of the
earlier runs were throttled frames. A room the SDK had released returned in two
steps: its first live snapshot held only its latest 10 to 60 messages, which
replaced the cached copy on screen, and paging restored the 500-message window
120 to 230 ms after the switch. Returning rooms now keep showing the cached copy
until the live window is back. Across eight cold returns the live room replaced
it with all 500 messages at 181 to 210 ms (`live_shown_ms`), with nothing in
between. Warm returns are unchanged at a 50 ms median, and thread opening
painted all 40 replies at 116 ms.

## October 31 native-layout scale pass

The post-cleanup release UI completed a 30-minute run with **1,000 real joined
rooms**, three active encrypted rooms and 200 cached encrypted messages per
active room. It used normal `WidgetsFlutterBinding` scheduling and retained
foreground focus throughout. The fixed workload made 3,144 room switches,
6,288 scroll actions and 3,144 composer edits.

Build frames met the 16.667 ms budget 99.78% of the time; all raster frames met
it. Cached decrypted text was visible at p99 within 40 ms, maximum 51.918 ms,
with no first batches missing keys. RSS peaked at 267.91 MiB. First/last
five-minute means were 239.78/240.01 MiB, with six five-minute windows remaining
near 240 MiB. Active CPU averaged 27.15% of one core for this workload; this
is not an idle CPU measurement.

The [compact result](benchmarks/ui-scale-macos-arm64-20261031-soak.json) retains
its original native hash and ABI 6 provenance. This validates the new layout
before the ABI 7 maintenance features. Full local frame/resource evidence is in
`.tools/performance/20261031T040039Z-retention/report.json`. The synthetic
100,000-history fixture and real encrypted-burst checks have separate scopes;
no claim of 100,000 encrypted server events is made from this run.


The final ABI 7 normal-binding release UI scale probe used 1,000 fixture rooms,
100,000 virtual history entries and 500 displayed messages in each of ten active
rooms. Its 60-second foreground workload made 138 switches alongside scrolling
and draft edits. Build/raster frames met the 16.667 ms budget 99.70%/100%; build
p99 was 13.2 ms, raster p99 2.4 ms. Switch-to-frame p99 was 37 ms, maximum
41.336 ms. The [compact release result](benchmarks/ui-scale-macos-arm64-20261031-release.json)
records this as a UI fixture, without Matrix network/crypto work.

The integration-harness deep-history room-switch phase separately recorded
build p99 21.821 ms and 35 late frames among 344. Cadence, binding and build mode
differ from the normal release probe, so treat them as distinct workloads.
Geometry-cache and tooltip-structure trials did not establish a decisive gain
and were removed. No extra message, widget or geometry cache was retained.
The [encrypted-burst result](benchmarks/encrypted-burst-macos-arm64-20261031.json)
recorded build p99 4.399 ms during 1,879 burst frames, with one late raster frame;
its 3,640-frame switch/scroll phase had no late frames. Use the normal-binding
release runs for production idle/resource conclusions.

Five fresh release processes restored 1,000 cached rooms while the homeserver
was offline. All remained foreground. Process-launch to rendered room-list
measurements ranged from 452.636 to 478.822 ms; Dart-main to room-list ranged
from 194.773 to 225.776 ms. These are cached-account launches with warm OS file
caches, not first login or cold OS boot. The
[startup result](benchmarks/cached-startup-macos-arm64-20261031.json) retains each
sample and its verified native hash. Fixture vaults/stores were removed afterward.


The five-minute normal-binding release idle check used a real encrypted account
and the native desktop services, with one room and 100 fixture messages. The
app produced 15 frames; its largest build was 3.605 ms. Accumulated process CPU
was 0.0872% of one core. RSS started/ended at 170.72/170.19 MiB and peaked at
174.56 MiB. Foreground was confirmed at start and two host inspections, including
just before the end. The [idle record](benchmarks/normal-idle-macos-arm64-20261031.json)
includes the sampling method and the post-measurement Flutter-runner shutdown
note. The measured app had already exited; the runner now launches the guarded
built fixture directly to avoid waiting for an interactive CLI after app exit.


The final ABI 7 five-minute encrypted release regression used 1,000 joined
rooms, three active encrypted conversations and 500 seeded/loaded messages per
active room. Foreground remained uninterrupted. Build/raster budget compliance
was 99.76%/100%; visible decrypted text p99 was 46 ms, maximum 50.349 ms, with
zero first batches missing keys. RSS averaged 244.47 MiB and peaked at 268.56
MiB. This fixed workload completed 522 room switches and 1,044 scroll actions.
The [final encrypted result](benchmarks/encrypted-scale-macos-arm64-20261031-final.json)
includes exact frame histograms, resource summary, fixture scope and native hash.

After these runs, the remaining visual-only adjustment mapped tooltip text,
background and border to each selected palette. The full 182-test app suite and
normal macOS builds were checked again. Structural layout and scrolling code
from the performance runs remain in the final app.

## Cupertino and thread panel regression (2026-10-31)

The normal-binding release UI probe after the Cupertino/side-panel changes
completed 60 seconds and 139 room switches with 1,000 synthetic rooms, 100,000
virtual history entries and 500 displayed messages in each active room. It used
the foreground app with WidgetsFlutterBinding and source-verified ABI 9.
2,544/2,546 build frames (99.92%) and every raster frame stayed within 16.667 ms.
Build p99 was 12.9 ms, raster p99 1.9 ms, and switch-to-frame p99 34 ms
(maximum 35.961 ms). This account-free rendering workload does not measure
Matrix sync or decryption latency, nor a sustained two-pane soak.

The separate encrypted concurrent-timeline fixture verifies live room/thread
traffic, scoped edits, read receipts, paused-stream isolation/cancellation,
queued thread delivery after pane closure, parent shutdown and isolate death.
The actual native Mac workflow also passes threaded send, independent drafts,
live room arrivals beside the thread and reopening. See the
[UI probe record](benchmarks/cupertino-threads-ui-macos-arm64-20261031.json).

## History and search rendering (2026-10-31)

### Encrypted historical media retention

A separate **604-second release** run uses the normal Flutter binding and real
encrypted Matrix data: three rooms, 620 text messages and four older attachments
per room, bounded 500-row presentation windows, event-context navigation, read
dwell, draft editing and historical media paging. The fresh login recovers keys
before warmup. Opt-in previews download/decrypt/decode actual 768×768 PNGs;
completion requires a decoded image and zero pending, live and keep-alive image
cache entries after every gallery closure. This exercises cached media repeatedly,
not a continuously growing account or an extended WAN upload soak.

The uninterrupted foreground run completed 126 measured cycles, 651 media page
loads and 129 decoded-preview/disposal checks (media counters include three
warmup visits). RSS started at 211.5 MiB, ended at 193.6 MiB and peaked at
217.5 MiB. First/last five-minute means were 201.3/194.2 MiB; average CPU from
accumulated process time was 15.1%. These are process residency measurements,
not a leak-free heap claim. Of 11,888 frames, one build exceeded 16.667 ms
(maximum 16.764 ms); no raster did (maximum 11.948 ms). Build/raster p99 upper
bounds were 11.0/7.6 ms. The 99% frame gate passes.

Run with `BLOAT_RETENTION_BUILD_MODE=release BLOAT_RETENTION_MEDIA=1
BLOAT_RETENTION_SECONDS=600 BLOAT_RETENTION_HISTORY_COUNT=620
BLOAT_RETENTION_LOADED_MESSAGES=500 BLOAT_RETENTION_REQUIRE_FOREGROUND=1
bash tool/profile_matrix_retention.sh` (on one shell line). The
[bounded report](benchmarks/2026-10-31-encrypted-media-retention.json) records
the source-verified ABI 12 hash, workload counters and timing histograms.
Network outage/queued file bytes and in-place late recovery have separate
functional checks; physical sleep and lock-screen acceptance remain separate.

### Generated history navigation

The normal-binding release probe now exercises both panes: 1,000 synthetic
rooms, 100,000 virtual history positions and bounded 500-row room/thread
snapshots with uneven heights, long text and emoji. It alternates room event
contexts and loaded-thread reveals, including first/last targets. Completion
requires the actual requested message row to intersect a painted viewport;
a temporary highlight is not used as a visibility proxy. The probe exposed
requests lost before widget mounting, now replayed on mount/visibility. Widget
regressions also cover a covered inspector, cross-room results, late decryption
and deliberate user scrolling. No wheel multiplier or scroll animation was
added to pointer input.

The final 60-second pass completed 367 room-context jumps and 367 thread reveals,
all with both panes open and zero missing targets. Build p99 was 13.4 ms and
raster p99 2.4 ms. One of 2,523 builds exceeded 16.667 ms (maximum 19.145 ms), as
did one raster (maximum 38.247 ms). Target-visible p99 was 38 ms for room
contexts and 29 ms for thread reveals; maxima were 68.839 and 29.589 ms.
Timings include the probe's widget/geometry observation overhead. A preceding
60-second run completed 368 of each reveal with no missing targets, with p99
39/30 ms. These are generated-data rendering workloads, not Matrix network or
decryption latency measurements. The last notification/cross-room routing guard
adjustment does not change layout or scrolling; the normal builds and full
suite are checked afterward.

One-second `ps` RSS samples started at 135.45 MiB, ended at 147.75 MiB and peaked
at 166.31 MiB. This includes process/framework caches and warm-up growth and does
not establish long-term retention or a leak-free heap. See the
[complete bounded report](benchmarks/history-search-macos-arm64-20261031.json)
for every sample, frame counts and the verified ABI 12 source hash. The separate
public-ABI encrypted fixture checks SDK history, key recovery, media bytes,
concurrent live search/delivery and exact event contexts; it does not replace
foreground latency measurements with a real large account.
