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

## Windows tooling verification on x86-64

Windows validation used Flutter 3.50.1 and Dart 3.14.0 at `6a54c61` . Four commits cover
the 47 Windows platform skips (`dba4172`), portable fixtures and campaign locking
(`fd124c4`), Windows process ownership (`7e56c6e`), and worker shutdown (`6a54c61`).

- The full tooling manifest passed 235 cases with 86 skips. The runner's case names matched
  all 47 approved Windows skips plus the 39 existing skips. All 16 worker cases passed in
  five additional isolated runs. A separate stress check exercised 24 short-lived command
  launches in batches of four and checked the error on a missing executable.
- The native validator passed all 18 stages. The independent Windows DLL rebuild matched
  `dnix.lock` . Flutter analysis, 1,464 app tests, 66 desktop services tests, 56 Matrix
  package tests (4 skipped), 107 Glass tests, 12 showcase tests, and 10 native CTest cases
  passed. Installer tests, release build, and package audit passed. The unsigned x86-64 ZIP
  had SHA-256 `7e38c57b9eb5355d802e6ec0ad35bde91835d061805017657e111d1b56efe167` .
- All 21 Rust formatting, Clippy, and test commands from `tool/check.sh` passed on Windows.
  SDK patch reconstruction and the native license check passed. All six bridge smoke cases
  passed on the native Windows Flutter runner. A synthetic notification passed real COM
  activation, history, routing, and cleanup checks.

## Native merge checks for the Windows tooling fixes

The code candidate is `6a54c61d31800e82f93a7da03319df5fc4c783ae` . Compare it with
`247fea8389d625955014aa027fdd1db57912df71` , the Windows branch tip immediately before
these changes. Run the following on native macOS and native Linux. Use separate checkouts
so generated artifacts, build locks, and package state from one revision cannot affect the
other.

```bash
git fetch origin master
runs=$(mktemp -d)
git worktree add --detach "$runs/base" 247fea8389d625955014aa027fdd1db57912df71
git worktree add --detach "$runs/candidate" 6a54c61d31800e82f93a7da03319df5fc4c783ae
```

Run both revisions. The block preserves both logs and returns the candidate’s exit status, including when the baseline fails.

```bash
for label in base candidate; do
  status=0
  bash -eu -s -- "$runs/$label" >"$runs/$label.log" 2>&1 <<'CHECKS' || status=$?
    cd "$1"
    git rev-parse HEAD
    uname -sm
    fvm install
    fvm flutter pub get --enforce-lockfile
    export PATH="$PWD/.fvm/flutter_sdk/bin:$PATH"
    flutter --version
    if [ "$(uname -s)" = Darwin ]; then
      export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
      test -x /usr/bin/plutil
      xcodebuild -version
    fi
    for n in 1 2 3 4 5; do
      dart test --reporter expanded --concurrency=1 tool/test_worker_deadlines.dart
    done
    dart test --reporter expanded \
      tool/test_process_ownership.dart tool/test_build_tools.dart \
      tool/test_desktop_command.dart tool/test_tool_runtime.dart \
      tool/test_campaign.dart tool/test_oauth_fixture.dart tool/test_setup_keycloak.dart \
      tool/test_run_launcher.dart tool/test_launcher_arguments.dart \
      tool/test_macos_artifact.dart tool/test_release_signing.dart \
      tool/test_profile_macos.dart tool/test_setup_macos_signing.dart
    bash tool/check.sh --headless
CHECKS
  printf '%s exit=%s log=%s\n' "$label" "$status" "$runs/$label.log"
done
(exit "$status")
```

- **Workers on both hosts.** All three adapters must enforce request and close deadlines,
  return a sanitized pipe failure after deadline termination, preserve reply order on a
  healthy 2 MiB request, and finish repeated close. All 16 candidate cases must pass on
  each of the five runs. The baseline has 12. macOS can fail the blocked stdin flush. Linux
  can complete the flush and then return EOF. Both paths have regression coverage from
  `648c45e` .
- **Process and lock ownership on both hosts.** In the POSIX ownership suite, SIGINT and
  SIGTERM must return 130 and 143 respectively. Descendant heartbeats must have stopped
  before a competitor acquires the lock, including when the group leader has already
  exited. On macOS the interactive launch case must also preserve terminal stdin and
  stdout. These exercise the behavior restored by `4d85c2f` and `8ecda04` .
- **macOS.** Run the launcher, profile restoration and signing tests with the host's real
  `plutil` . Verify the six target spellings, the prebuilt handoff, and Debug restoration
  after an injected failure. On the candidate, run
  `(cd "$runs/candidate/apps/bloat" && fvm flutter build macos --debug)` on the configured
  Mac and record the result.
- **Linux.** Verify that the Linux launcher route, Unix sockets, FIFO and ELF bundle tests
  execute with their normal Linux eligibility. The aggregate check runs the native Linux
  plugin through Nix. On the candidate, run
  `(cd "$runs/candidate/apps/bloat" && fvm flutter build linux --release)` and record the
  result.

Run the candidate against real local Matrix workers as well. These commands use disposable
local accounts. The interoperability runs cover the Rust worker and the Dart public API
talking to the independent JavaScript peer.

```bash
(
  set -eu
  cd "$runs/candidate"
  export PATH="$PWD/.fvm/flutter_sdk/bin:$PATH"
  bash tool/test_matrix.sh core
  dart tool/setup_matrix_interop.dart
  dart tool/test_matrix_interop.dart
  BLOAT_INTEROP_DART=1 dart tool/test_matrix_interop.dart
) >"$runs/candidate-matrix.log" 2>&1
```

Before merging, attach the revision, OS/architecture, Flutter version, command exits and
any failing test names from each host. Compare skip reasons by test name. The 47 new
Windows selectors must add zero skips on macOS or Linux. The two new Windows-specific
campaign-lock and detached-descendant tests have their own explicit host skips. If
resolving a branch conflict changes shared tooling, rerun the worker, process-ownership,
and launcher checks on the resolved merge commit on both native hosts.

## Follow-up after merging the desktop branches

The merge at `841f82c` contains both reviewed branch tips. Revision `13f9c30`
discards the eagerly requested first reply on worker cancellation. The regression
exposed the stale reply before the fix and also covers an early stream error.
All three worker types use a zero-reply child and check the child exit and client
close deadlines separately. The cancellation and early-close tests passed on
Apple Silicon macOS and Debian ARM64.

The campaign retry assertions compare the complete command argument list. A
temporary mutation that appended an unexpected argument, an argument containing
a space and an empty argument failed all three retry assertions. The four
applicable campaign tests passed on Debian at `693bd8f`. The baseline and
candidate commands above were also exercised with a failing command in the
middle of either suite. Both logs were retained in all four pass/fail
combinations and the final exit status matched the candidate.

On Apple Silicon the Flutter app suite passed 1,463 tests, the desktop-services
suite passed 66, and the tooling suite passed 318. Flutter analysis, the unsigned
macOS release build, Rust formatting and Clippy passed. The Rust suite passed
187 tests with four ignored. The Windows runtime evidence above comes from the
Windows branch before the merge. The [Linux follow-up](linux-review.md#follow-up-on-the-desktop-merge)
records the Linux builds and display-backed tests.
