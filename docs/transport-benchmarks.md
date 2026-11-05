# Matrix transport measurements

The production transport is a manual asynchronous C ABI. It uses VM ports,
direct single-result completion, VM-owned buffers, and four-item stream
backpressure. The Matrix package has no FRB runtime or generated binding tree.
See [the native ABI and source-only dnix build](native-ffi.md).

## Run the current benchmark

From the repository root, after `flutter pub get`:

```sh
bash tool/benchmark_transports.sh --verify-only
bash tool/benchmark_transports.sh > .tools/transport-result.json
```

`dart build cli` bundles the same hash-verified dnix source build used by the
application. The executable runs in Dart AOT with release Rust. It measures
10,000 synchronous scalar calls, a true async unit response, byte snapshots,
typed 50/500-row timelines, 1,000 room summaries, and 32 streamed 500-row
snapshots. Rows include Unicode and a 120-byte body filler. Async workloads warm
30 times, then collect 300 samples (50 stream bursts), reporting median/p95,
host metadata and a consumed-result checksum. Verification checks typed shapes,
ordering, Unicode and cancellation before timing.

Single-result calls now complete from one VM message; they do not use a
stream-and-done protocol. Structured snapshots decode directly from VM-owned
external data into owned Dart values. The raw byte fixture explicitly copies to
Dart-owned bytes. Unit tests cover invalid wire data, typed native errors,
pause/resume, cancellation while paused, and isolate termination with replies
in flight. Real Matrix and macOS integration tests cover the SDK-facing API.

Run timing after builds and tests finish, and use several fresh processes.
These fixtures measure dispatch and conversion, not homeserver latency,
decryption, SQLite, Flutter frame times, or full application performance.
Handwritten ownership and codecs remain maintenance responsibilities.

## Production manual ABI v1 baseline (2026-10-28)

These recorded runs predate the ABI v2 read-state fields. They remain a
historical baseline; rerun the current harness for current payload timings.

Apple M2 Max (Virtual), four logical CPUs, macOS 27.0.1, Dart 3.13.2 AOT,
Rust 1.99.1 release, Matrix SDK 0.19.1, pinned dnix source build. Builds and
tests finished before these three fresh processes ran. Values are the median
of the per-run medians in microseconds; ranges show those three medians.
The scalar row covers the whole 10,000-call batch, and the stream row covers
the whole 32-snapshot burst.

| Workload | Manual median µs (range) |
| --- | ---: |
| sync_scalar_10000_calls | 20.79 (19.92–20.79) |
| async_unit | 35.46 (34.38–37.71) |
| bytes_50_messages | 62.75 (62.04–63.88) |
| typed_50_messages | 68.46 (67.79–69.17) |
| bytes_500_messages | 247.79 (242.54–252.46) |
| typed_500_messages | 358.71 (348.88–365.54) |
| typed_1000_rooms | 319.25 (317.38–326.12) |
| stream_32_batches_500_messages | 6295.62 (6276.12–6373.50) |

Raw reports include p95 and sample counts:
[run 1](benchmarks/manual-dnix-macos-arm64-20261028-run1.json),
[run 2](benchmarks/manual-dnix-macos-arm64-20261028-run2.json),
[run 3](benchmarks/manual-dnix-macos-arm64-20261028-run3.json), and
[source/build provenance](benchmarks/manual-dnix-macos-arm64-20261028-provenance.json).

## Historical comparison

The [archived FRB/manual prototype baseline](transport-baseline-frb.md) preserves
three earlier runs and their source provenance. Its median FRB/manual results
were 460/359 microseconds for typed 500-row snapshots, 9.23/6.28 milliseconds for
32-snapshot bursts, and 22/39 microseconds for an empty-row async payload.

Those numbers describe the former prototype, which used NativeCallable,
copied reply buffers and stream completion even for single-result calls. Its
empty-row fixture also included a timeline header. The current transport uses a
different protocol, build pipeline and true async-unit fixture. Do not subtract
historical timings to claim a current speedup or attribute them solely to FFI
instruction cost. FRB has been removed from the current dependency graph, so
the current runner reports manual-transport measurements only.
