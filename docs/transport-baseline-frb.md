# Archived FRB/manual prototype baseline

Archive path labels use the current repository layout. Measurements and digests
describe the archived run, not the current source or build.

This records the implementation and measurements before the production manual
FFI/dnix migration. Descriptions of the production transport below refer to that
earlier snapshot. The old executable is no longer the current benchmark.
Its source hashes and raw reports remain available for provenance.

# Matrix transport evaluation

The private Pub workspace separates `apps/bloat` from
`packages/bloat_matrix`. The package owns the Matrix Rust SDK and a public Dart
API with package-owned values and session wrappers. Bloat retains presentation,
Keychain policy, encrypted drafts and native notifications. Its application code
imports no generated bindings. The package can also be used by a Dart CLI.

The production transport remains FRB 2.13.0. The alternative is an experimental,
manually maintained C ABI for deterministic transport workloads. It is not yet a
complete manual Matrix backend and cannot replace FRB in the app today.

## Reproduce

From the repository root, after `flutter pub get`:

```sh
bash tool/benchmark_transports.sh --verify-only
bash tool/benchmark_transports.sh > .tools/transport-result.json
```

`dart build cli` produces a Dart AOT executable and bundles the native library
through `packages/bloat_matrix/hook/build.dart`. The hook uses
`native_toolchain_rust` with a release Rust build and the locked dependencies.
Both transports use the same library, Rust fixture generators, SDK versions,
row counts, bodies, and typed Dart result shapes. The CLI sets FRB's standalone
library search directory to the hook-produced bundle's `lib` directory.

Native asset hooks compile and package native code. They do not select a binding
protocol: both FRB and a manual C ABI can use them. The existing app already used
native asset hooks before this extraction. References:
[Pub workspaces](https://dart.dev/tools/pub/workspaces),
[Flutter native bindings and hooks](https://docs.flutter.dev/platform-integration/bind-native-code).

## Workloads and parity

- A batch of 10,000 trivial synchronous scalar calls establishes call overhead.
- An asynchronous empty payload includes dispatch and completion overhead.
- Byte snapshots for 50 and 500 timeline rows use the exact same binary payload.
- Typed timelines for 50 and 500 rows include object construction and conversion
  into the same public Dart values. FRB uses its generated codec; manual FFI uses
  a documented little-endian byte codec, copied before Rust frees its buffer.
- 1,000 typed room summaries approximate a large sidebar snapshot.
- A stream of 32 complete snapshots of 500 timeline rows exercises batching,
  asynchronous delivery and consumption. Every fixture row has a 120-byte filler
  plus its sequence/index prefix, Unicode sender names and optional event fields.

The empty-payload case means zero message rows; it still returns a 12-byte
timeline header. The manual prototype runs single-result calls through its stream
protocol: a data callback, a Rust scheduler yield, a separate done callback, and
`Stream.single`, which waits for stream closure before completing its Future.
It also copies the packet and calls native accessors/free. FRB completes a normal
request from one result message. These differences add fixed costs to the manual
implementation, especially visible with no rows to process. The measured gap is
not an attribution of time to individual steps. A follow-up comparison should add
a dedicated single-result completion path and match executor settings, preserving
this original baseline for comparison.

Before timing, both paths must agree on every fixture field, byte payload,
scalar overflow, typed invalid-input errors, and ordered stream contents.
Cancellation is exercised after the first event, including repeated manual
transport teardown while Rust callbacks may already be queued. Manual teardown
waits for native completion acknowledgements before closing its NativeCallable.
The decoder also has malformed/truncated/trailing-payload tests. The manual ABI
ownership contract is documented in `packages/bloat_matrix/rust/include/benchmark.h`.

Async manual calls enqueue work on a Tokio runtime and return immediately;
NativeCallable delivers completion to Dart. The benchmark does not compare
blocking work on the Dart UI isolate with asynchronous FRB calls. The trivial
scalar probe alone is synchronous on both paths.

Each workload warms both paths for 30 iterations, then alternates measurement
order. Ordinary asynchronous workloads have 300 samples per transport; scalar
batches have 100 and stream bursts have 50. The report includes median and p95
latencies, host/Dart metadata, and a consumed-result checksum. Run several fresh
processes after builds/tests finish; do not choose the most favorable run.

## Limits and decision criteria

These are transport and fixture-conversion measurements. They do not measure
Dart-to-Rust bulk text/byte uploads, real homeserver latency, SQLite/decryption,
startup, Flutter frame times, or a
complete alternative Matrix implementation. Both transports and their runtimes
are present in the same executable, so process RSS and bundle size cannot be
attributed to either path from these runs. Different dispatch/codec policies are
part of the comparison and should not be mistaken for pure FFI instruction cost.

A production switch needs representative SDK operations and UI profiling in
addition to these fixtures, plus parity for authentication, key recovery,
verification, sync, queue restoration, stream cancellation and shutdown. Compare
separate builds for startup, RSS and binary size; count manual ABI/codec and
ownership maintenance alongside performance. A faster scalar call alone is not
sufficient reason to replace the transport. Keep read-state correctness work
independent of this experiment.

## Initial macOS results (2026-10-28)

Apple M2 Max (Virtual), 4 vCPUs, macOS 27.0.1; Dart 3.13.2 AOT, Rust 1.99.1
release, Matrix SDK 0.19.1, FRB 2.13.0. Builds and regression tests had finished
before timing. Three fresh worker processes were measured.

Numbers below are the median of the three per-run medians, in microseconds;
ranges show the smallest and largest per-run median. Scalar values cover the
whole 10,000-call loop; the stream row covers the whole 32-snapshot burst.

| Workload | FRB median µs (range) | Manual FFI median µs (range) |
| --- | ---: | ---: |
| sync_scalar_10000_calls | 1860.21 (1852.00–1869.79) | 23.75 (23.75–23.75) |
| async_empty_payload | 22.04 (21.92–26.67) | 38.58 (38.25–47.96) |
| bytes_50_messages | 60.08 (59.92–74.12) | 53.29 (52.62–71.04) |
| typed_50_messages | 69.04 (68.71–79.38) | 63.42 (62.62–83.46) |
| bytes_500_messages | 304.96 (298.25–310.25) | 201.96 (201.62–217.92) |
| typed_500_messages | 459.83 (454.12–464.54) | 359.25 (355.25–372.29) |
| typed_1000_rooms | 381.25 (380.42–391.42) | 321.04 (318.92–337.04) |
| stream_32_batches_500_messages | 9231.79 (9147.71–9233.71) | 6280.83 (6257.21–6321.75) |

The manual prototype reduced the median 500-row typed snapshot duration by
about 22% (460 to 359 µs) and the stream-burst duration by about 32% (9.23 to
6.28 ms). FRB completed the empty asynchronous request sooner (22 versus
39 µs). The small-snapshot result varied across runs. These results support
further evaluation of the manual path; they do not establish a universal winner
or an application-level speedup. Production remains on FRB pending real SDK/UI
profiling and complete API/lifecycle parity.

Raw reports include per-run p95 values and sample counts:

- [Run 1](benchmarks/transport-macos-arm64-20261028-run1.json)
- [Run 2](benchmarks/transport-macos-arm64-20261028-run2.json)
- [Run 3](benchmarks/transport-macos-arm64-20261028-run3.json)
- [Source provenance](benchmarks/transport-macos-arm64-20261028-provenance.json)

The report runner separates native diagnostics from JSON by collecting a worker
process's output. FRB can emit a closed-port diagnostic during the deliberately
cancelled-stream probe; that diagnostic is forwarded to stderr and occurs
outside timing. The manual prototype uses two Tokio workers; FRB uses its
default executor. Byte buffers are copied into Dart-owned memory on the manual
path before freeing the Rust packet. Alternative buffer-ownership designs and
concurrent request loads still need evaluation.
