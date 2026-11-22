# Windows follow-up review, 2026-11-22

Reviewed `02cc89a` against the [November 21 review](windows-review-20261121.md). Hold the merge until the desktop native hashes verify. The Windows SQLite fix addresses explicit shutdown. Failed sign-in still has a path that abandons an unregistered store.

## Open findings

**P1 · The native lock rejects both Linux libraries built from this revision.** The branch updates both Windows hashes and retains the three hashes from `master` for the other desktop targets. I cross-compiled both Linux libraries from `02cc89a` on Apple Silicon with the pinned flake. The build hook requires an exact SHA-256 match before Flutter can bundle either library. [Native lock](../packages/bloat_matrix/dnix.lock)

| Target | Committed SHA-256 | SHA-256 from the source build |
| --- | --- | --- |
| Linux x86-64 | `0065204956bb1a274a71bdee725776ddcd40a6b28d29a3147c9b747dc8ad9f51` | `1a6490c03a705cba8aa707010877a2169fe92ae4ad043b733d524ff8e8b28474` |
| Linux ARM64 | `747e1124091d6b5254012aa2ff001b41dd99d59b3f5918576383c467dbc53561` | `32c379facbaf7c6d675f46b3f245e2e1d4b1e284ad545d31442f3c2ac69851aa` |

The earlier Apple Silicon mismatch was measured at `1eb053f`. Its digest at `02cc89a` still needs verification. Rebuild the affected targets on the candidate revision, update the stale entries and run a second independent compilation with the repository verifier for each target. [Rebuild and verification instructions](native-ffi.md)

**P2 · Failed sign-in can leave an unregistered store behind on Windows.** If authentication creates a store and fails before account registration, `discardUncommittedStore` retries a Windows sharing violation for five seconds. If a handle is still open, the function returns and the sign-in attempt drops the path. The next login allocates a fresh store ID. A later handle release therefore leaves the old directory on disk. Preserve the original sign-in error and retain ownership of the disposable path until deletion succeeds. On Windows, hold a file open in a failed sign-in's store past the retry deadline, release it, and verify the subsequent cleanup removes that directory while preserving registered stores. [Failed sign-in cleanup](../apps/bloat/lib/core/native_account_opening.dart#L511)

## Findings addressed

| Previous finding | What changed |
| --- | --- |
| Windows SQLite shutdown | Each open SQLite handle now holds a lease until the raw connection is destroyed. A timeout returns a retryable storage error and preserves the draining pool. The regression holds a reader past the deadline, retries after release, and immediately deletes the directory. Transport fixtures also delete directly after successful explicit shutdown. |
| Offline Cargo cache lookup | The patch verifier and license tool now share the same lookup, including the Windows `USERPROFILE` default. The regression covers an environment with no `HOME`. |
| Wasm event-cache test import | The mock server import now lives inside the native-only test. The Windows-host validation recorded successful compilation of the SDK tests for Wasm. |

Flutter analysis, Rust formatting, all 36 patch and license tooling tests, native license verification, and offline reconstruction of all six vendored SDK patches passed during this review. The x64 runtime results, including the held-reader regression and first-toast activation, come from the Windows host. Native Windows ARM64 runtime acceptance is still pending. [Windows-host validation](windows-review-20261121.md#follow-up-from-the-windows-host)
