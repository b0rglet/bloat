# Initial macOS UI profile — 2026-10-29

Measured with `bash tool/profile_macos.sh` after the message-action work. This is
a synthetic UI baseline, not an encrypted Matrix or release acceptance result.

| Environment | Recorded value |
| --- | --- |
| Host | Apple M2 Max (Virtual) |
| OS | macOS 27.0.1 |
| Flutter / Dart | 3.47.2 / 3.13.2 |
| Build | Profile, ARM64, verified source-built native asset |
| Display / logical window | 60 Hz / 1180 × 780 |
| Fixture | 1,000 rooms, 100,000 generated historical events, 500-message window |
| Burst | 2,955 fixture sends over about 30 seconds, each followed by an acknowledgement update |
| Retention / idle sample | 60-second switch/scroll workload / 30-second idle |

The run and its assertions passed. The measured frame-budget target did not.
There were no concurrent project tests/builds during the measured workload.
Virtualization and the live integration harness limit comparisons with physical
hardware and release-mode resource budgets.

| Phase | Frames | Build p95 | Raster p95 | Frames over 16.667 ms in either thread |
| --- | ---: | ---: | ---: | ---: |
| Room switching and history | 147 | 34.081 ms | 3.321 ms | 30 (20.4%) |
| Typing/scrolling during fixture burst | 695 | 13.840 ms | 1.041 ms | 19 (2.7%) |
| Switch/scroll soak | 244 | 46.438 ms | 4.496 ms | 94 (38.5%) |

The largest build sample in the short soak was 246.093 ms. Raster time was much
lower, so the next investigation is UI-isolate build/layout work and room/anchor
restoration. Function-level CPU samples are required to identify the cause;
these frame timings alone do not establish one. Do not change native scrolling
physics or remove anchoring/read guarantees to hide stalls.

Thirty cached fixture room switches measured p50 59.329 ms and p95 78.928 ms to a
rendered snapshot. The fixture mounted its initial shell in 15.523 ms; that
excludes process/engine launch and is not a startup benchmark.

Host `ps` provided 139 one-second resource samples. RSS was about 159–164 MiB
during initial switching, 176–196 MiB during the burst, and 194–215 MiB during
the short soak. It settled around 213 MiB during idle. Overall peak RSS was
411.1 MiB, including startup/cleanup; the lower settled value must not be
presented as the process peak. Mean reported idle CPU was 0.01% over 31 samples.
This uses `ps`'s recent-usage estimate, not a dedicated CPU-time counter.

The raw report and Flutter version metadata remain local under
`.tools/performance/20261029T161452Z/`. It records stage timestamps, individual
RSS/CPU samples, achieved send count and both 60/120 Hz budget counters. The
display was 60 Hz; the 120 Hz counters are not a 120 Hz validation run.

Next checks: capture CPU stacks during the switching stalls, reduce measured
UI work with anchor/read regression tests intact, repeat this workload, then
run real encrypted-sync load, release cached startup, a 30-minute retention
soak and a five-minute idle sample on physical macOS hardware. Rust SDK
retention and encrypted media remain unmeasured by this fixture.
