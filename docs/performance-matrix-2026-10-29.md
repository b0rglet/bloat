# Encrypted Matrix performance, 2026-10-29

Latest follow-up, 2026-10-30: the observer-lifetime source fix completed a
normal-binding 30-minute run with 3,105 encrypted switches. Visible decrypted
text p95 was at most 47 ms, and the history-ready reopen maximum was 68.499 ms.
Memory growth is substantially reduced, but a flat plateau and the frame-budget
target remain unproven. See the [completed follow-up](#completed-observer-lifetime-follow-up).

## Result and scope

The real encrypted workload completed a 30-minute wall-clock switching/scrolling
exercise and a five-minute harness idle phase without a crash. The short history,
burst, reconnect and cached-restore phases had no recorded build/raster duration
over the 16.667 ms budget. The long exercise still has frame misses, and background
test-frame waits contaminate its maximum room-switch latency. This is useful
functional/resource evidence, not completion of every performance target.

Local artifacts: `.tools/performance/20261029T192546Z/`, including `report.json`,
live `resources.ndjson`, CPU samples and `interventions.json`. The smaller
`.tools/performance/20261029T191820Z/` run validates the harness only.

Environment: macOS 27.0.1, virtual Apple M2 Max, ARM64 profile build, Flutter
3.47.2/Dart 3.13.2, 60 Hz reported refresh, 1180 × 780 logical Flutter view.
Matrix native lock: `099336e889f9`, independently source-built and hash verified.
The server and two trusted peer SDK workers run in separate processes.

## Workload

`bash tool/profile_matrix.sh` creates disposable local Synapse accounts and three
encrypted rooms with 600 seed messages. A preparation process saves an isolated
Keychain session/cache and exits. A different profile process restores that
session, verifies decrypted fixture content, switches rooms and loads history,
types/scrolls during a 30-second peer burst, queues a message offline and waits
for its acknowledgement after reconnect, reopens the SDK session, and repeatedly
switches/scrolls with periodic encrypted peer traffic. It asserts the displayed
timeline stays bounded to 500 rows throughout. The long run completed 1,133
switch/scroll cycles; the burst peer queued 440 messages.

## Measurements

| Operation | Observed |
| --- | ---: |
| Fresh-process cached restore → decrypted timeline | 1,108 ms |
| In-process cached SDK reopen → decrypted timeline | 990 ms |
| Reconnect → queued send acknowledgement | 14,670 ms |
| First 12 room switches, median / p95 | 83.7 / 85.5 ms |
| Long exercise switches, median / p95 / p99 | 83.7 / 101.4 / 107.2 ms |
| Long exercise maximum switch | 102,356 ms; see visibility limitation below |

Restore starts at the Dart SDK restore call, excluding OS launch and engine
initialization. Switch timings include polling at 50 ms intervals and waiting
for a rendered snapshot, so they are coarse upper bounds rather than exact
input-to-photon latency. Reconnect includes sync/network/backoff work.

| Phase | Frames | Build p95 / max, ms | Raster max, ms | Over 16.667 ms |
| --- | ---: | ---: | ---: | ---: |
| Encrypted history and switching | 284 | 5.348 / 7.403 | 1.763 | 0 |
| Encrypted burst while typing/scrolling | 1,899 | 4.478 / 7.418 | 4.032 | 0 |
| Offline queue and reconnect | 870 | 0.466 / 5.643 | 8.083 | 0 |
| Cached SDK reopen | 45 | 7.547 / 11.143 | 1.830 | 0 |
| 30-minute wall-clock exercise | 76,360 | 4.561 / 61.286 | 12.425 | 181 |

The long exercise's build p99 was 12.833 ms; approximately 0.24% of recorded
frames exceeded the 60 Hz budget. Counts flag build or raster duration above
the budget, not compositor-confirmed dropped frames. The 61 ms maximum needs a
foreground reproduction and CPU correlation before calling the target met.

Whole-process RSS reached 223.7 MiB during the burst and 282.8 MiB during the
long exercise, ending that exercise at 266.6 MiB. This includes Dart, Flutter,
Rust/SDK stores and test instrumentation; server/peer memory is excluded. History
grew and the harness retained frame timings. These figures do not establish a
memory plateau or absence of leaks.

## Harness limitations and idle correction

The integration harness uses `fullyLive` test frames. Bringing System Settings
and another application forward caused long waits for test-rendered frames.
Progress logs show gaps during the exercise, including approximately 339 seconds
between two 30-cycle checkpoints. A native activation request returned success
without actually making Bloat active; an AppleScript activation at 19:54:07 UTC
immediately resumed progress. The intervention and window-state records are
retained with the report. This supports a background test-frame scheduling
explanation, but the switch outlier remains in the raw results. The run is not
30 uninterrupted minutes of foreground activity.

The harness also rendered 18,045 frames during its nominal five-minute idle
phase. CPU stacks show `LiveTestWidgetsFlutterBinding` repeatedly driving
rendering. Its approximately 10.4% mean `ps` CPU is therefore not a normal-app
idle result. Do not use it to evaluate Bloat's idle target.

Use `bash tool/profile_matrix_idle.sh` for the independent normal-scheduling
check. It runs a regular `WidgetsFlutterBinding` profile entry point with real
encrypted SDK sync, 100 peer messages, no focused text caret, a 30-second warmup
and a five-minute quiet interval. The helper records whole-process RSS and CPU
time each second, plus actual Flutter frame count. CPU is calculated from
accumulated process CPU time divided by elapsed wall time, avoiding `ps`'s
recent-usage decay. The helper now restores both ordinary Profile and Debug apps
afterward; the old Profile product previously remained a test entrypoint.

The completed normal-binding run is
`.tools/performance/20261029T204317Z-idle/`: 300 seconds, 294 resource samples,
**0.067% of one logical core**, 14 rendered frames, and a maximum build duration
of 6.045 ms. RSS started at 175.3 MiB, peaked at 180.4 MiB and ended at 174.9 MiB.
The native window was confirmed focused at the start and by an additional host
inspection during measurement. No desktop UI interactions or concurrent builds ran
during the measured interval. This meets the five-minute CPU target for this
quiet, one-room, 100-message fixture. It does not establish the same result for
large accounts or media workloads. OS notification presentation is substituted
in the probe; encrypted sync and the Flutter chat UI are real.

## Follow-up

Reproduce the remaining long-exercise build misses with the measured window
continuously foregrounded and isolate their stacks. A future retention check
should hold room/history volume fixed and reduce retained profiler data before
interpreting RSS growth. Remote-server latency, large accounts, media-heavy
scrolling, physical hardware and a matched Element comparison remain separate
measurements. No result here establishes that Bloat outperforms Element.

## Fixed-data retention baseline, 2026-10-30 UTC

The new normal-binding run keeps its dataset fixed, checks actual native focus,
and retains bounded frame histograms instead of frame-timing arrays. It repeats
room switching, scrolling, draft edits and event-context navigation across three
encrypted rooms. No messages are added during the measurement.

`.tools/performance/20261030T013837Z-retention/report.json` completed 1,801 seconds,
806 cycles and 2,418 cached room switches. Cached switch-to-frame p95 is at most
70 ms, p99 at most 71 ms, with a 72.042 ms maximum. These exclude the subsequent
extra pagination to the larger history window.

Of 80,636 measured frames, one build was above 16.667 ms (16.822 ms); none of the
raster durations exceeded that budget. Build p95/p99 upper bounds are 6.3/10.9 ms,
and maximum raster time is 11.740 ms. Histograms use 0.1 ms bins for frames and
1 ms bins for room switches; maxima are exact. No foreground changes, forced GC,
or outlier exclusions were used. Two read-only VM memory-counter requests were
made during the run; there were no concurrent builds or tests.

**Retention failed this baseline.** RSS rose from 205.84 to 284.92 MiB, peaking at
296.20 MiB. The six 5-minute mean windows were 209.95, 226.57, 240.06, 252.00,
263.09 and 275.66 MiB. A small Dart heap (about 18–24 MiB) and external buffers
(about 11–15 KiB at the inspection points) do not explain that native growth.
This is active workload CPU, about 59.94% of one core, not an idle measurement.

The pinned SDK's task monitor retained abort handles when futures were cancelled;
its normal-completion cleanup was skipped. Private regressions fail against the
published source and pass after lifetime-based cleanup and registration-race
handling. See `packages/bloat_matrix/rust/vendor/matrix-sdk-common/BLOAT-PATCH.md`.
The SDK common crate is vendored locally with its original license/provenance;
there is no public issue or pull request. A matched post-fix run is required
before declaring that the fixed dataset reaches a memory plateau.


The task-lifetime patch passes all 166 common-crate tests, Root Rust checks, the
14 real encrypted process scenarios, desktop Matrix workflow/bridge smoke tests,
and both real-provider SSO cases. Its independent native build matches
`dnix.lock` release `a45f28b1ee45` (SHA-256
`eb1e4428bcc5d89b533cec10236e2cd27819d7fe491a61c2750f1a7a6961eced`).
The runner independently verifies the host's unlocked/foreground state every
15 seconds and cancels cleanly if it changes; native focus checks still run every
cycle. The 2026-10-30 repeat (`20261030T122543Z-retention`) was deliberately
cancelled after the user noticed visible loading delays. Its 605 resource samples
and 41 valid host checks cover about ten minutes, not the required 30-minute
confirmation. RSS started at 193.19 MiB, ended at 213.66 MiB and peaked at
221.88 MiB. Do not treat that interrupted run as completed retention acceptance.

## Visible room loading investigation

The short normal-binding run `20261030T124443Z-retention` separated the first SDK
batch from the completed visible frame using notifier-driven measurements.
Across 24 room switches, first-batch maximum was 10.003 ms and visible-frame
maximum was 39.907 ms. Opening and then expanding each room's history took up
to 376.782 ms, including intentional 80 ms pauses between page requests. Build
maximum was 13.250 ms and raster maximum 5.209 ms, with no durations over the
16.667 ms budget. The visible-frame number includes frame scheduling and is an
upper bound, not exact compositor latency. This old run did not count first-batch
missing-key placeholders, so its first SDK batch is not proof of decrypted text.

A real encrypted-server regression separately reproduced the underlying waste:
closing and reopening a room reduced 161 already-loaded messages to 44. Recent
SDK timelines now remain alive (three live rooms, one event context), preserving
their paginated history and processing background edits. Older-history prefetch
starts a viewport before the boundary while keeping existing rows visible and
anchored. Errors stop automatic retries; hidden-state-only pages cannot cause a
request loop. First-frame cached scrolling and slow-page visibility have widget
coverage. Post-change measurements are recorded below when completed.

### Completed loading/retention run: remaining observer leak

`20261030T135633Z-retention/report.json` completed **1,801 seconds**, 1,040
cycles and 3,120 encrypted room switches. Visible decrypted-message frame
latency p95/p99 upper bounds were **43/48 ms**, maximum 75.226 ms. No measured
first batch contained missing-key placeholders. The history-filled reopen
maximum was 75.229 ms, compared with the earlier 376.782 ms discard/refill case
(which included 80 ms pauses between unnecessary pagination requests).

Build p95/p99 upper bounds were 10.3/17.3 ms; 768 of 66,191 builds exceeded
16.667 ms, with a 51.351 ms maximum. Raster maximum was 10.425 ms, with none
over budget. The build 99% target is still missed. No outliers were removed.
`observer-notes.json` records two read-only VM memory-counter inspections, a
native memory-map summary, and a no-content native allocation-class summary;
these observations can perturb individual frames and are not input-to-photon
measurements. Active CPU was about 24.59% of one core under the longer 300 ms
reading dwell; this is not matched throughput against the old 100 ms workload.

**Retention failed again:** RSS rose from 199.33 to 310.31 MiB, peaking at
323.81 MiB. Five-minute means were approximately 212.26, 228.59, 249.72, 273.74,
286.37 and 302.65 MiB. Dart used heap fell from about 26.43 to 20.89 MB between
the two inspections, and external buffers remained small. The task-monitor
patch fixed its independent regression but did not eliminate native retention.

A separate malloc-stack diagnostic (not timing acceptance) identified roughly
16 KiB Tokio task cells allocated by `bloat_request`. The long-run heap had
about 5,000 such blocks, close to the number of timeline subscriptions. A real
encrypted SDK regression then proved that a dropped timeline observer retained
its polling task waker. Matrix's timeline `SkipCount` uses `eyeball` 0.8.8;
that crate stores strong wakers on each pending poll and only drains them when
its value changes or closes. An idle, long-lived publisher therefore keeps
cancelled subscription tasks allocated.

The private `eyeball` patch gives each subscriber its own waker slot and stores
weak registrations in the publisher. Dropping the subscriber releases the task
without requiring a new message, and repeated polls no longer accumulate task
references. Four regressions fail against the published source and pass with
the patch; async-lock and bounded-registration tests also pass. The real
encrypted SDK observer regression passes. See
`packages/bloat_matrix/rust/vendor/eyeball/BLOAT-PATCH.md` for provenance and
license. The source build and independent verification now match native lock
`41d0811d83e6` (SHA-256
`7ebcfe2cd7ed06f7cae2d19300901f7bf4ae156b1b0d029ba36ce54b64747322`).
The source fix and short tests alone do not establish a measured memory plateau;
the subsequent resource evidence is recorded below.

### Post-patch interrupted foreground run

`20261030T160535Z-retention` reached approximately 25.5 minutes before a
native focus check failed. Its 1,508 resource samples span 1,530.8 seconds;
all 101 host inspections before interruption saw an unlocked, foreground app.
The probe exited and cleaned up; there is no completion marker or accepted
30-minute report. The log is preserved as
`.tools/message-waker-retention-25min-interrupted.log`.

RSS began at 222.75 MiB, ended at 222.97 MiB and peaked at 229.61 MiB.
The complete time-based five-minute means were 203.65, 207.62, 210.98,
211.57 and 211.64 MiB. This is encouraging retention evidence, but the
interrupted run does not fulfill the full-duration check. Of 56,453 measured
builds, 799 exceeded 16.667 ms; build p99 was at most 18.4 ms and maximum
97.369 ms. The outlier remains in the data. This older abort path did not
preserve the loading histograms, so it provides no final post-patch loading
percentiles.

The follow-up runner refreshes native focus immediately after warmup. It
permits bounded, recorded focus recovery during measurement and retains all
timings and memory samples. A recovered run is wall-clock retention evidence,
not uninterrupted foreground latency acceptance; locked or unrecoverable
sessions still cancel. The revised abort record also preserves all loading
histograms.

### Completed observer-lifetime follow-up

`20261030T163656Z-retention/report.json` completed **1,801 seconds**, 1,035
cycles and **3,105 encrypted room switches** using native lock `41d0811d83e6`.
The fixture, normal Flutter binding, 300 ms read dwell and fixed dataset match
the preceding loading/retention workload. No forced GC, VM profiler, allocation
tracing or concurrent builds/tests ran during measurement.

| Warm room opening | p95 upper bound | p99 upper bound | Maximum |
| --- | ---: | ---: | ---: |
| First SDK presentation batch | 16 ms | 20 ms | 27.890 ms |
| First completed frame | 42 ms | 48 ms | 54.948 ms |
| Visible decrypted message text | 47 ms | 53 ms | 68.496 ms |

All 3,105 first batches had zero missing-key placeholders. The visible-text
check matches rendered content against a decrypted text message, rather than
counting a placeholder as loaded. Frame completion and visibility checks are
conservative scheduling bounds, not compositor input-to-photon measurements.
The history-ready reopen maximum was **68.499 ms**, compared with the earlier
376.782 ms discard/refill scenario. That earlier scenario included deliberate
80 ms waits between unnecessary page requests; this is not a decryption-speed
comparison. Warm SDK timelines now preserve those already-loaded pages.

Of 66,225 builds, **1,178 (1.78%)** exceeded 16.667 ms. Build p95/p99 upper
bounds were 11.3/19.5 ms, with a 35.266 ms maximum. Raster p99 was at most
1.4 ms; one raster frame exceeded budget, with a 17.150 ms maximum.
**The 99% frame-budget target remains missed.** The preceding interrupted run's
97.369 ms build outlier also remains relevant; a smaller maximum in this run
does not establish its elimination.

Native focus recovered once, at elapsed second 140, in **114.231 ms**.
All 119 sampled host inspections saw the measured app foregrounded and the
desktop unlocked; no host recovery was needed. The app-side recovery is retained
in the report. No frames, resource samples or outliers were excluded for it.
This is a completed wall-clock retention workload with a recorded intervention,
not uninterrupted foreground latency acceptance.

There were 1,772 in-interval resource samples. RSS started at 199.28 MiB,
ended at 213.66 MiB and peaked at 239.69 MiB. Time-based five-minute means were
**208.60, 209.60, 209.82, 210.87, 212.08 and 215.13 MiB**, compared with
212.26 through 302.65 MiB in the prior completed run. The large native task
retention is substantially reduced, and the SDK observer regression proves
the cancelled waker is released. The remaining roughly 6.5 MiB increase between
the first and last mean windows still needs characterization; do not claim a
flat memory plateau or absence of other retention. Active CPU was about
26.31% of one core; this is not an idle result or evidence of a CPU improvement.

Functional validation includes 140 app tests, 12 native-transport tests, Rust
formatting/Clippy and tests, the 166 SDK-common regressions, the private eyeball
unit/upstream/async-lock tests, 16 real encrypted process scenarios plus the
encrypted roundtrip, and the macOS chat workflow plus six bridge smoke tests.
The normal Debug and Profile entrypoints were restored after the run. Glass
remains separate from Bloat.

The measured loading fix is SDK timeline reuse, early history prefetch and less
Flutter row/selection work. Cached key availability was not the dominant wait
in this fixture. Cold remote history and unavailable keys can still need I/O.
Remaining work is the tail of Flutter build times and the smaller residual
memory trend, followed by larger-account, media, remote-server and physical
hardware measurements. No result establishes a matched advantage over Element.

### Follow-up: visibility geometry and profiling retention (2026-10-30)

Read coverage now uses the timeline sliver's measured row coordinates, retaining
one viewport transform to reject unpaintable geometry. It no longer requires a
GlobalKey and global render-tree transform for every message on each report.
The regression compares reported fractions with the actually painted rows at
multiple scroll offsets, including partial rows and the jump-button clip.
All 141 app tests pass, including unread gaps, anchor restoration and degenerate
geometry. Native trackpad scrolling and dwell requirements are unchanged.

The remaining memory trend was inspected separately from acceptance timings:

- `.tools/next-memory2/` takes four forced-GC class/allocation snapshots across
  six minutes. Live Dart class bytes are **23,464,048 → 23,463,584 → 23,895,056 →
  23,527,984**. Native allocated heap bytes are **33,851,817 → 34,173,481 →
  34,504,761 → 34,658,297**. The 16 KiB native block count stays at 43. These
  diagnostic samples do not establish a flat whole-process RSS plateau.
- `.tools/next-native-alloc/corrected-summary.json` includes every allocator
  class from a separate two-minute MallocStackLogging run: live native blocks
  grow from 30,034,777 to 30,591,305 bytes. Of that net growth, 141,472 bytes
  are classified at the Dart VM's async timeline-track metadata allocator;
  associated generic Dart/hash-map allocations also grow. This identifies a
  profiling contribution, not the cause of every retained byte. The original
  non-object-only summary is explicitly superseded by the corrected file.
- `.tools/next-perf-cpu2/` contains bounded CPU samples, without heap contents.
  Its capture and a background Nix evaluation are recorded interventions.
  Large CPU-sample responses themselves increased RSS. Neither this run nor the
  forced-GC/allocation tracing runs are latency or memory acceptance evidence.

The diagnostic helpers inspect class counts, allocation sizes and native stacks;
they do not inspect heap objects, fields, message bodies, session tokens or keys.
The separate release run below uses normal scheduling and no VM service,
forced GC, CPU profiling or allocation tracing.

### Uninterrupted release baseline before the overlay fix

`.tools/performance/20261030T211612Z-retention/report.json` completed **1,800
seconds**, 1,038 cycles and **3,114 room switches** with native lock
`68af19c69d81`. It uses the normal Flutter binding in **release** mode, the
fixed encrypted dataset, 300 ms read dwell and the measured-row visibility fix.
A real native focus-event observer recorded zero focus losses; the host checks
also remained foreground/unlocked, with no recovery interventions. Bounded late
frame timestamps were enabled; no frame crossed the 33.333 ms logging threshold.
There was no VM service, forced GC, allocation/CPU profiler or concurrent build.

| Metric | p95 upper bound | p99 upper bound | Maximum |
| --- | ---: | ---: | ---: |
| First SDK batch | 12 ms | 17 ms | 22.514 ms |
| Visible decrypted text | 43 ms | 48 ms | 58.411 ms |
| Flutter build | 8.9 ms | 17.0 ms | 28.518 ms |
| Flutter raster | 1.0 ms | 1.2 ms | 5.686 ms |

Of 66,310 frames, **717 builds (1.08%)** exceeded 16.667 ms; no raster frame
exceeded it. The build target therefore narrowly misses 99%. These results
precede the subsequent removal of single-child message overlay stacks and the
read-receipt baseline correction; they are not validation of those later edits.

Memory does establish a stable resident working set for this workload. RSS
started at 180.66 MiB, ended at 164.58 MiB and peaked at 190.69 MiB. Time-based
five-minute means were **164.91, 165.62, 164.97, 164.40, 164.45 and 164.98 MiB**.
This is evidence against the earlier monotonic growth in this fixed workload,
not a bound for arbitrary incoming history, larger accounts or media. It is a
different Flutter mode from the earlier profile reports, so the difference is
not attributed solely to a product-code optimization.

The preceding release attempt,
`.tools/performance/20261030T203907Z-retention/partial-report.json`, stopped after
repeated external foreground changes. Its three recoveries, 69.957 ms build,
182.687 ms raster and 548.686 ms visible-text maxima remain in the evidence.
Another GUI workload was observed on the host. Those outliers did not recur in
the completed controlled pass; this does not establish their individual cause.
The runner now starts an owned release executable directly and preserves partial
reports, avoiding a `flutter run --release` wrapper waiting after its app exits.

### Overlay geometry and remaining cold row work

Four rendered-row regressions exposed a read-receipt icon affecting the text
baseline, including a larger shift for quoted replies. Receipt overlays now
ignore the baseline, and rows without overlays skip their single-child stacks.
Tests compare row sizes and timestamp/name/body geometry for plain, wrapped,
reply and attachment rows at two username-column widths.

The subsequent release diagnostic,
`.tools/performance/20261030T224046Z-retention/partial-report.json`, was deliberately
stopped after **314.8 seconds**, 181 cycles and 543 switches to investigate the
remaining tail. With native lock `40fa07fd8787`, 186 of 11,624 builds (1.60%)
exceeded 16.667 ms; build p99 was at most 19.2 ms and the maximum was 31.386 ms.
No raster exceeded the budget and no native focus loss occurred. This does not
demonstrate a performance improvement from the overlay edits. Of the first 32
late builds, 31 were tagged `room_open`; the last 64 also concentrated on room
construction. The controlled stop and all partial evidence are retained.

The next change simplifies the always-present row action's focus/shortcut
hierarchy to one Flutter `Focus`, retaining pointer and semantic actions, focus
traversal and the existing activation keys. The app suite passes **150 tests**,
including new Space, context-menu, Shift-F10, modified-Enter and actual semantic
tap cases. This is a cold construction optimization, not a change to scrolling
physics or SDK decryption. The harness now reports frame histograms by build
phase as well as the unchanged overall totals; phase labels indicate the active
operation at frame build start and do not constitute an exact causal trace.

### Completed release acceptance after the action-button simplification

`.tools/performance/20261030T225148Z-retention/report.json` completes the requested
30-minute pass (**1,801 seconds**, finishing its current cycle), 1,042 cycles,
**3,126 room switches**, **6,252 scroll jumps** and **3,126 composer edits**.
Native lock is `40fa07fd8787`. The captured `harness.dart` records the exact
probe. It uses the same fixed three-room encrypted dataset, normal Flutter
binding and 300 ms read dwell, with no VM service, forced GC, CPU/allocation
profiler or concurrent build/test during measurement. Native focus events report
zero losses; every host inspection remained foreground/unlocked, without a
recovery intervention.

| Metric | p95 upper bound | p99 upper bound | Maximum |
| --- | ---: | ---: | ---: |
| First SDK batch | 14 ms | 19 ms | 27.495 ms |
| Visible decrypted text | 43 ms | 49 ms | 63.624 ms |
| Flutter build | 8.7 ms | 15.7 ms | 33.143 ms |
| Flutter raster | 1.2 ms | 1.5 ms | 26.549 ms |

Of **66,705 frames**, 473 builds and two rasters exceeded 16.667 ms. Thus
**99.2909% of builds** and **99.9970% of rasters** meet the budget: the overall
99% target passes. This is not a claim that every frame is smooth. The tagged
scroll operation has build p99 at most 13.0 ms, with 28 of 18,775 builds late
(99.8509% within budget) and one late raster. Cold room construction still
dominates the tail: 348 of its 6,779 builds are late, with p99 at most 24.8 ms.
Returning to live contributes another 64 late builds. These totals keep the
remaining costs visible rather than treating the aggregate pass as elimination
of all stalls. Scroll phases use programmatic jumps, not a physical trackpad
gesture; native input behavior has separate regression coverage. Composer edits
may be painted in the following read-dwell phase.

RSS starts at **178.28 MiB**, ends at **163.78 MiB** and peaks at **184.94 MiB**.
Time-based five-minute means are **164.73, 164.24, 164.91, 164.25, 163.80 and
163.81 MiB**. This confirms a stable resident working set across the fixed
workload. Active CPU averages 22.26% of one core; this is not an idle CPU result.
No first batch contains missing-key placeholders. The independent missing-key
recovery test covers that condition instead of delaying this cache benchmark.

The revised run meets the frame target that the preceding baseline and overlay
diagnostic missed. The action hierarchy is smaller by inspection, but the runs
are sequential observations on a shared Mac, not a randomized attribution of
every timing difference. The realistic-condition, delegated-auth and native
notification records are in [development](development.md) and
[notification acceptance](macos-notification-acceptance.md). Larger text datasets,
media-heavy sustained workloads, real WAN/federation, 120 Hz displays and physical
machine sleep remain separate acceptance work; the three-room retention result
does not establish those limits or a matched advantage over Element.

### Glass UI integration regression (2026-10-31 UTC)

The user has approved Glass adoption. Bloat now shares its five palettes,
buttons, switches and dialog materials; three bounded backdrop planes cover
the sidebar, room header and composer. Timeline rows remain solid and do not
create backdrop filters. The compact columns, selection and native scroll
physics are preserved. Neon palettes also apply to sender names. Appearance,
Reduce Transparency and Reduce Motion persist in the encrypted workspace;
older payloads use the existing Dark default. System Increase Contrast disables
the filters independently of that preference.

`.tools/performance/20261031T004455Z-retention/report.json` is a separate **five-minute
release rendering regression**, with the default Dark Glass appearance and blur
enabled. It completes 301 seconds, 175 cycles, **525 room switches**, 1,050 scroll
jumps and 525 composer edits on the fixed encrypted fixture. Native lock remains
`40fa07fd8787`. The normal Flutter binding, no-profiler conditions and strict
foreground requirement are retained. No focus losses or recoveries occur.

| Metric | p95 upper bound | p99 upper bound | Maximum |
| --- | ---: | ---: | ---: |
| First SDK batch | 10 ms | 17 ms | 21.483 ms |
| Visible decrypted text | 43 ms | 46 ms | 50.315 ms |
| Flutter build | 8.2 ms | 14.4 ms | 30.549 ms |
| Flutter raster | 2.0 ms | 2.5 ms | 7.669 ms |

Of 10,947 frames, 65 builds and zero rasters exceed 16.667 ms: **99.4062% of
builds and 100% of rasters** meet the budget. Glass has a measurable raster cost,
but the sampled workload passes the frame target. Sequential shared-host runs
are not a causal attribution of all differences from the earlier baseline.

RSS averages **176.79 MiB**, peaks at **199.59 MiB** and ends at **161.33 MiB**.
Active CPU averages 26.17% of one core. This short sample is not a replacement
for the preceding 30-minute retention result, which predates Glass, or a normal
idle CPU measurement. The report's first/last five-minute means are identical
because they cover the same short run; they do not prove a memory plateau.

App checks cover palette changes without draft loss, encrypted-workspace
preference restoration and legacy defaults, modal read shielding, larger text,
Escape, system contrast, opaque materials, switch dispatch and readable busy
indicators. The real encrypted macOS workflow and all six native bridge checks
also pass after updating their control finders. The standalone Glass showcase
remains independent of Matrix and Bloat's preferences.

The final full app suite passes 158 tests, with clean workspace analysis and
normal Debug/Profile/Release builds. The signed-out login form also has an integration widget regression for required
fields, rejected sign-in and readable error presentation. Sidebar, dialog and
login glass planes supply an internal transparent Material for Flutter ink/form
controls, so their backgrounds and interaction feedback paint above the glass.

## Daily settings, Spaces and threads regression (2026-10-31 UTC)

`.tools/performance/20261031T024047Z-retention/report.json` records a separate
five-minute **release** run after the ABI v6/settings/Spaces/thread changes.
Glass uses its normal translucent default, the normal Flutter binding drives
frames, and Bloat remains foreground throughout. No builds or other test suites
run during measurement. The fixed encrypted three-room workload completes
300 seconds, 175 cycles, 525 room switches, 1,050 scroll jumps and 525 composer
edits.

Of 10,904 frames, seven builds and four rasters exceed 16.667 ms:
**99.9358% of builds and 99.9633% of rasters** meet the budget. Build p99 is at
most 13.0 ms; raster p99 is at most 2.3 ms. Cached switching reaches a painted
frame within 33 ms at p99, and decrypted message text is visible within 39 ms at
p99 (maximum 51.506 ms). There are zero native focus losses.

RSS averages 168.79 MiB, peaks at 190.41 MiB and ends at 158.30 MiB across
296 process samples. This short run does not establish a long-term memory
plateau, larger-room behavior or the initial network cost of opening a new
thread. The earlier 30-minute run remains a separate baseline. Shared-host
runs do not isolate the cause of differences between batches.

Validation also passes 173 app tests, 12 package tests, clean analysis and Rust
formatting/Clippy/tests, the encrypted recovery/core probe and 16 process/room
regressions. The actual macOS app passes encrypted thread sending and separate
room/thread draft restoration through real message menus, alongside the six
native bridge checks. Full Bloat browser login/cancellation and saved-account
restoration pass against disposable MAS. Independent Matrix JS interoperability
passes recovery, incoming SAS, Spaces and threads both directly and through the
production Dart/manual ABI. The ABI v6 library's independent source compilation
matches its new locked hash. Lock-screen presentation remains deferred.
