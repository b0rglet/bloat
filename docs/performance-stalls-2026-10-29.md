# History and viewport stall fix — 2026-10-29

The [previous follow-up](performance-followup-2026-10-29.md) still recorded a
231.069 ms build in the switch/scroll workload. A failing widget regression
reproduced 519 message-row builds while restoring a deep position in a
500-message window. The list constructed intervening offscreen rows to reach
the saved anchor.

The timeline now uses standard Flutter slivers around a measured viewport
window. Offscreen gaps have estimated heights, while mounted rows always
receive natural layout constraints. Measurements use bounded ID/signature/size
metadata and invalidate on content or layout changes. The active snapshot and
widget cache remain bounded by the existing 500-message limit. Scrollbar extent
can refine as previously unseen heights become known, as with lazy sliver
estimates; message positioning and read coverage use real rendered geometry.

A loaded saved event seeds the initial scroll position, avoiding the initial
live-end build. Subsequent viewport corrections can reselect the row window
during layout before paint. Native wheel deltas, trackpad velocity, elastic
edges and scrollbar behavior still use Flutter's platform scroll machinery.
Large deliberate input is not pulled back toward an old offscreen anchor.

The regression suite covers bounded construction for deep restoration and
large jumps, skipping the live-end build for a cached anchor, a partially read
tall anchor, mixed-height reflow with text scaling/column resizing, late edits,
return to live, selection/copying, absolute accessibility indices and arrivals
during large input. Existing pagination, decryption, removal, room switching,
momentum and rendered read-coverage checks remain passing.

## Local profile comparison

Same virtual M2 Max, macOS 27.0.1, Flutter 3.47.2 profile build, ARM64,
1180 × 780 logical window at 60 Hz. Fixture: 1,000 rooms, 100,000 generated
historical messages, 500-message display, 30-second send/ack burst, 60-second
switch/scroll run, 30-second idle. No project tests/builds ran concurrently with
the measured workload. Per-frame timestamps now allow direct CPU-sample
correlation with the worst frames.

| Measurement | Previous | Windowed + seeded restore |
| --- | ---: | ---: |
| Switch/scroll maximum build | 231.069 ms | 25.274 ms |
| Switch/scroll build p95 | 24.105 ms | 17.130 ms |
| Switch/scroll build p99 | 183.384 ms | 21.723 ms |
| Typing/scrolling burst maximum build | 22.804 ms | 9.928 ms |
| Typing/scrolling burst build p95 | 8.640 ms | 5.663 ms |
| Burst frames over 16.667 ms | 9 / 1,078 | 0 / 1,210 |
| Room/history maximum build | 23.356 ms | 28.707 ms |
| Cached room switch p95 | 52.289 ms | 57.967 ms |
| Sampled peak RSS | 234.6 MiB | 203.0 MiB |
| Last idle RSS | 216.5 MiB | 186.1 MiB |

The long history stalls are removed in this comparison. Cold room changes
still have occasional 20–29 ms builds, and not every phase meets the 99%
16.667 ms target. The observed cold-switch timing did not improve. This is a
single virtual-host comparison with varying frame counts/timer rates, not
physical-hardware or encrypted-sync acceptance. Achieved fixture sends were
2,866 before and 2,986 after. Do not claim all performance targets are met.

An intermediate version removed full-history traversal but still built the
live end before seeking; its maximum switch/scroll build was 53.520 ms.
Seeding the viewport and reducing offscreen pre-layout to 96 logical pixels
removed that extra pass. Raw reports/CPU stacks remain local:

- Previous: `.tools/performance/20261029T170310Z/`
- Intermediate: `.tools/performance/20261029T174029Z/`
- Final: `.tools/performance/20261029T175218Z/`

Validation: 103 app tests, clean analysis, encrypted macOS two-client GUI test
and five native smoke checks. The desktop harness rebuilt the normal
`lib/main.dart` app. Glass and Rust/FFI sources were unchanged. Release startup,
real encrypted load, physical-device frame pacing and longer retention/idle
acceptance remain separate measurements.
