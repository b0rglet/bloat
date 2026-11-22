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
