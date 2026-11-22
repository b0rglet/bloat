# Windows branch review, 2026-11-21

Reviewed `1eb053f` against `master` at `ee87fc5`. Hold the merge until the
native build lock and Windows store shutdown are addressed.

| Priority | Finding | Suggested fix and regression check |
| --- | --- | --- |
| P1 | A pinned Apple Silicon source build produced SHA-256 `878b46389943c0680536d046511131b9e416ebb2c8250c1e40d746c3d819a49e`. The verifier rejected it because the [native lock](../packages/bloat_matrix/dnix.lock) retains the previous macOS hash. The shared Rust code changed, but only the two Windows entries were updated. | Independently rebuild the macOS and both Linux targets, update any stale entries and rerun verification. The macOS mismatch was reproduced. Linux hashes still need checking. |
| P2 | During Windows shutdown the [SQLite close routine](../packages/bloat_matrix/rust/vendor/matrix-sdk-sqlite/src/connection.rs) gives outstanding readers five seconds to drain. After a timeout, it logs a warning and returns success. Failed sign-in cleanup can then leave a directory behind. The [test helper](../packages/bloat_matrix/test/store_fixture.dart) retries deletion for up to 15 seconds, hiding that race. | Wait for native handles to close or return a retryable cleanup failure. On Windows, hold a reader open past the deadline and require immediate deletion after shutdown reports success. |
| P3 | The [offline SDK patch verifier](../tool/sdk_patches.dart) still looks for Cargo under `HOME` when `CARGO_HOME` is absent. With only `USERPROFILE` set, verification failed to locate archives that passed all six checks with `HOME` set. This predates the branch. | Share the Windows Cargo cache lookup with the license tool. Test the default Windows environment against an already-populated cache. |
| P3 | The [vendored event-cache tests](../packages/bloat_matrix/rust/vendor/matrix-sdk/src/event_cache/mod.rs) import `MatrixMockServer` for every target. Its module is compiled only on non-Wasm targets. | Move the import into the native-only test and compile the SDK test module for Wasm. |

## Validation

Flutter analysis, 76 tooling tests, 66 desktop-services tests, six portable C++
tests, Rust formatting, native license verification and reconstruction of all
six vendored SDK patches passed on macOS. The Apple Silicon verifier failed
after a successful compilation. Native Windows x64 and ARM64 execution,
including first-toast delivery and SQLite handle release, remains outstanding.

## Follow-up from the Windows host

| Finding | Resolution and evidence |
| --- | --- |
| P1, native lock | Both Windows DLLs were rebuilt and independently reproduced for native lock `f20c9e404da6`. The reported Apple Silicon mismatch still blocks merge. Rebuild and verify `aarch64-apple-darwin`, `x86_64-unknown-linux-gnu` and `aarch64-unknown-linux-gnu` on their native hosts. The Apple Silicon digest above belongs to the earlier revision. |
| P2, SQLite shutdown | Windows tracks each raw SQLite handle through its actual destruction. A reader held past five seconds produces a retryable storage failure. Close and reopen retain the draining pool so that a retry cannot report success prematurely. The Windows regression holds a reader past the deadline, releases it, retries shutdown and immediately deletes the directory. Transport fixtures now delete directly after explicit shutdown. Failed sign-in before a session is returned retries a Windows sharing violation for up to five seconds. |
| P3, Cargo cache | The offline patch verifier and the license tool share one Cargo cache lookup. With only `USERPROFILE` set and a populated cache, all six upstream archives plus their patches reconstructed the vendored trees offline. |
| P3, Wasm | Moved native-only event-cache fixtures into the native test. The SDK test module compiled for `wasm32-unknown-unknown` with `js,indexeddb,e2e-encryption`. |

On Windows x64, all 43 SQLite close/reopen tests and 36 SDK patch and license
tooling tests passed. The Rust core suite passed 187 tests with four ignored.
Clippy passed with warnings treated as errors. The native event-cache regression
also passed. An isolated first-toast test submitted a synthetic
notification under a fresh application identity, found it in Windows history,
verified COM activation routed its scope, target and marker, and removed it.
All 18 stages of the x64 Windows validator passed, including Flutter analysis,
1,462 app tests, 56 Matrix package tests, the release build and packaging. The
DLL in the release bundle matched the x64 lock. All six native bridge integration
tests passed. Both transport suites passed with direct deletion before session
disposal. Windows ARM64 runtime acceptance still requires an ARM64 host.
