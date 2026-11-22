# Windows follow-up review, 2026-11-22

Both findings are resolved. The [failed sign-in recheck](#independent-recheck-of-0743a96) and the [six-target native rebuild](#six-target-native-rebuild) record the verification. The original findings below describe `02cc89a` and follow up on the [November 21 review](windows-review-20261121.md).

## Findings at `02cc89a`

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

## Windows resolution for P2

A failed sign-in now writes a deletion intent inside its disposable store. Windows
renames the marked directory before deleting its contents, so even a partial
deletion can be resumed. Sharing violations leave a background retry active.
On startup, Bloat resumes marked and already-renamed directories. Password and
browser sign-in use the same cleanup. Once a credential write may have begun,
the store is ineligible for this cleanup.

The Windows x64 regression used a loopback homeserver that rejected the password.
It confirmed Windows sharing violation 32, kept the file open for six seconds
after Bloat returned the original authentication error, then released it. Bloat
removed the failed store without another sign-in. A separately registered
account retained its credentials and history. A second test exercised startup
recovery from both on-disk states and verified that an unmarked store survived.
The x64 release build, Flutter analysis, all 1,464 app tests and all six desktop
bridge integration tests passed. [Windows cleanup regressions](../apps/bloat/test/windows_failed_sign_in_cleanup_test.dart)

## Linux and macOS agent handoff for P1

P1 remains open. This Windows fix changes Dart application code and tests.
From `packages/bloat_matrix` on the candidate revision, use the pinned toolchain
to run `dart tool/update_native_lock.dart <target>`, then
`dart tool/verify_native.dart <target>` for each target you own. Record the
candidate commit and both build results in this review.

- **Linux agent.** Rebuild and independently verify `x86_64-unknown-linux-gnu`
  and `aarch64-unknown-linux-gnu` on the Linux host. The two cross-build digests
  above are comparison values for `02cc89a`.
- **macOS agent.** Rebuild and independently verify `aarch64-apple-darwin` on
  Apple Silicon. The earlier observed digest belongs to `1eb053f`.

## Independent recheck of `0743a96`

**P2 is resolved.** Password and browser sign-in mark only a disposable store,
before account credentials can be persisted. A failed rename retains the
cleanup intent. A successful rename also leaves enough information for the
next launch to finish a partial deletion. Flutter analysis passed. On macOS,
I ran the startup recovery test in isolation and forced a rename failure in a
second test. Cleanup retried after the obstruction was removed and preserved
the unrelated data. The file-sharing violation itself was tested on Windows
x64 as recorded above.

**P1 still blocks merge.** On Apple Silicon, the pinned release build succeeded
and `dart tool/verify_native.dart aarch64-apple-darwin` rejected the dylib. Its
SHA-256 was `bcac6e8373d2f688d195112dfb7bb2ac943d7f1e6ef687f9c5b905dea7aea432`.
The lock requires `727fddb7108cbca19ae7b851bed1296d6b1c713eecb5886c34ad44f7b593af2c`.
Both Linux flake targets resolved to the same local source-build outputs as
in the preceding review. I rehashed both files and confirmed both mismatches
in the table above. All three entries still need an update and an independent
verification build. [Native lock](../packages/bloat_matrix/dnix.lock)

## Six-target native rebuild

**P1 is resolved in native release `018806e0f4d1`.** The Windows changes touched
the shared Rust shutdown path and SQLite store code. The lock updater replaced
only the two Windows entries it was asked to build. The macOS and Linux entries
therefore still described the previous source. Intel macOS was already declared
in `dnix.json` and had never had a reference hash.

Starting from `48f7b2c`, the dependency review also identified a stack exhaustion
advisory in `url` 2.5.8. The production and vendored test locks now use 2.5.9.
`cargo audit` reported zero known vulnerabilities in the production lock, four
unmaintained dependency warnings and the previously reviewed `lru` warning.
[RustSec advisory](https://github.com/RustSec/advisory-db/blob/main/crates/url/RUSTSEC-2026-0592.md)
and [Tantivy usage review](native-ffi.md#search-dependency-advisory-review).

On Apple Silicon, the pinned recipe built the Rust tree
`ab303641ac60ed5206d7a117142e98e76240e236` for both x86-64 and ARM64 on
macOS, Linux and Windows. An independent build of each of the six produced the
same SHA-256 as its reference. The resulting Mach-O, ELF and PE libraries also
had the expected CPU architectures. [Verified hashes](../packages/bloat_matrix/dnix.lock)

The Apple Silicon dylib loaded and reported ABI 32. Rust formatting and Clippy
passed, as did 187 core tests, 42 SQLite close/reopen tests, the encrypted
round-trip and restore test, and 21 loopback Matrix scenarios. All 60 Matrix
package tests and 1,462 Flutter app tests passed on macOS. The app suite skipped
two Windows-only tests. This run exercised the Apple Silicon library at runtime
and cross-compiled the other five.
