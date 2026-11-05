# UI profiling follow-up — 2026-10-29

Two local runs used the same profile-mode fixture and host as the
[initial baseline](performance-baseline-2026-10-29.md), with no concurrent project
builds/tests during measurement. Function-level VM CPU samples are now captured
per phase after the workload. They cover all phases in these runs.

The first capture showed substantial row construction and disposal work.
During the switch/scroll phase, `ImplicitlyAnimatedWidgetState.dispose` appeared
in 235 sampled stacks and `ChangeNotifier.removeListener` in 401. Hidden
Material action buttons were still allocating animation/layout state in every
rendered row. The action gutter now uses a small static visual, with persistent
keyboard and semantic access. After the change, those two sampled-stack counts
were 2 and 24 respectively. These are sampled observations, not invocation
counts or exact CPU durations.

The first-unread lookup also moves outside the per-row builder. A separate
regression exposed a visual bug: a pending own message could receive the unread
divider when both it and the missing unread boundary had null IDs. The divider
now requires a real event ID. A failing widget test preceded that fix; another
new test covers action-button semantics before hover, Tab/Enter activation and
Escape dismissal without leaving read tracking obscured.

| Measurement | Before | After |
| --- | ---: | ---: |
| Cached fixture room switch p95 | 69.998 ms | 52.289 ms |
| Room/history build p95 | 28.045 ms | 15.630 ms |
| Room/history frames over 16.667 ms | 22 / 147 | 6 / 147 |
| Typing/scrolling burst build p95 | 13.617 ms | 8.640 ms |
| Burst frames over 16.667 ms | 25 / 1,028 | 9 / 1,078 |
| Switch/scroll build p95 | 36.223 ms | 24.105 ms |
| Switch/scroll maximum build | 282.607 ms | 231.069 ms |
| Switch/scroll frames over 16.667 ms | 66 / 325 | 30 / 340 |
| Achieved fixture sends in burst | 2,719 | 2,866 |
| Overall sampled peak RSS | 326.0 MiB | 234.6 MiB |
| Last idle RSS sample | 220.2 MiB | 216.5 MiB |

This is one before/after comparison on a virtual M2 Max, not a statistical
performance claim or physical-device acceptance. Frame counts and achieved
timer rates vary. The burst's observed miss fraction fell below 1%, but room
changes and the soak still exceed the target. Do not describe all performance
targets as met. Native scrolling physics and message-anchor corrections were
not changed.

Validation passed: 97 Bloat tests, clean analysis, the encrypted two-client
macOS GUI workflow and five native smoke checks. The harness rebuilt the normal
`lib/main.dart` app after testing. The separate Glass refinement also passed
29 package and six showcase tests and its own macOS build; it remains outside
Bloat's dependencies and UI.

The remaining expensive sample windows predominantly traverse sliver child
layout and text/layout work. Further frame-level tracing should investigate
history/viewport restoration and the amount of row construction; the captures
do not establish a single remaining cause. The fixture's own message generation
also contributes CPU during bursts, so these results must not be presented as
Rust SDK sync/decryption measurements.

Raw reports and per-phase CPU samples stay in ignored local directories:

- Before: `.tools/performance/20261029T164829Z/`
- After: `.tools/performance/20261029T170310Z/`

Next acceptance work remains real encrypted-sync load, release cached startup,
a 30-minute retention run and five-minute idle sampling on physical macOS
hardware. Encrypted attachments follow the performance work.
