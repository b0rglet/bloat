# Windows history review — 2026-11-07

Reviewed all seven Windows commits, from `91a3b0d` through `4aa835e`, against
their starting point `6fd672c`. The accumulated change covers 103 files.
Work and fixes remain in `~/dev/fatrix-windows` on
`work/windows-native-support`; the original checkout was not changed.

## Findings and fixes

1. **P1 — Initial window creation disposed startup services.**
   `Win32Window::Create()` called `Destroy()` before creating an HWND, and the
   template's `Destroy()` unconditionally called the derived `OnDestroy()`.
   Starting in `ac35ac5`, that override stopped the pre-engine startup host.
   The later desktop implementation therefore inherited a disposed router,
   notification gate and shell. Compilation alone could not detect this.
   Cleanup now belongs to `WM_DESTROY`, once per real window. Failed setup
   destroys its HWND immediately; native final messages retain their actual
   HWND; `FlutterWindow` destroys the window while derived resources still
   exist. This also fixes duplicate cleanup and missing derived cleanup on
   an early return from the message loop.

2. **P2 — Windows service disposal left the event stream open.**
   The adapter introduced in `6634a57` discarded its event sink without an
   end-of-stream message. Listeners could remain pending through explicit
   disposal. Disposal now ends the active stream before dropping the sink,
   matching the existing macOS behavior. A new native fixture covers both
   explicit disposal and destruction, cancelled listeners, rejected later
   requests and removal of message handlers.

3. **P2 — A local JDK could change the Windows runtime dependencies.**
   The existing generated plugin list includes JNI transitively through
   `path_provider_android`. Its pinned CMake source adds `dartjni` and JVM
   linkage when Java is discovered, although Bloat's Windows code never uses
   Java. This could introduce an unbundled JVM dependency or an incompatible
   Java CPU into a desktop build. Windows CMake now disables that optional
   discovery permanently. This removes an unused Android dependency; it is
   not a temporary Windows readiness switch. A local CMake probe of the real
   pinned JNI source confirmed that successful discovery created a JNI target
   before the change and that Bloat's configuration leaves it absent.

The setup instructions also now require the matching x64/ARM64 C++ ATL
component. The pinned secure-storage plugin includes `atlstr.h` and still builds
as a Flutter dependency, even though Windows account storage uses Bloat's own
DPAPI adapter. Obsolete experimental wording in a headless test and the plugin
description was corrected.

## Review coverage

| Area | What was checked |
| --- | --- |
| Native build | Both CPU mappings, pinned dnix revision, tracked source snapshots, Git modes, WSL argument handling, cache identity, mandatory DLL hashes and package audit |
| Startup | Primary ownership before Flutter, peer identity checks, bounded pipe messages/deadlines, uncertain delivery, activation routing, checked close and destruction order |
| Storage | Private directories/DACLs, DPAPI transactions, exclusive ownership, failed writes, legacy import receipt/cleanup, account data paths and no plaintext fallback |
| Notifications/authentication | App policy separation, scope/configuration/read/focus checks, replacement metadata, COM identity, callback matching, cancellation and channel disposal |
| Files | Size/count bounds, clipboard/image conversion, OLE producer lifetime, background COM apartments, cancellation and captured drop destinations |
| Distribution | Runtime/CPU checks, receipt hashes, staging/promotion/rollback, interrupted recovery, registration ownership, application leases and retained accounts |
| Flutter/UI | Normal Windows selection, Ctrl/Command mapping, AltGr/IME handling, unchanged scrolling, private FFI boundary, Glass independence and macOS behavior |
| Evidence | Historical results distinguished from current tests, cross-compilation distinguished from execution, native acceptance required independently for each CPU |

## Validation and limits

The new `windows_runner_native_test` uses the actual runner and desktop adapter,
real Win32 window operations and Flutter's codec. The engine boundary and Dart
messenger are test substitutes. It does not execute a Flutter engine. It uses
an isolated GUID shell identity, not Bloat's registration or credentials.
The native validation command now requires all **nine** fixtures and rejects
reports omitting the new regression suite.

Current checks and source hashes are recorded in
[the review check record](benchmarks/windows-history-review-20261107.json).
They cover analysis, targeted app tests, the desktop plugin, Matrix Dart/build
tests, packaging/validation tools, real PowerShell filesystem transactions,
portable C++ suites and both Windows cross-compilation targets. The JNI probe
simulates successful Java discovery; it does not run a JVM or a Windows compiler.

[The earlier full Mac validation](benchmarks/windows-macos-validation-20261107.json)
includes Rust formatting/Clippy/tests, the full Flutter suites, real Matrix
scenarios and a macOS release build. Rust, the ABI and native asset locks were
not changed during this review, and those results were not relabeled as new runs.

No Windows binary was executed on this Mac. Native MSVC/ATL builds, real WSL
handoff, the nine fixtures, notifications/cold activation, browser callbacks,
clipboard/OLE/dialogs, DPAPI/NTFS behavior and installation acceptance still need
Windows on **both x86_64 and ARM64**. Follow the
[native acceptance list](windows-support.md#native-acceptance-still-to-run).
No remaining confirmed defect was left unfixed by this local review; that is not
a claim of Windows runtime acceptance.

## Second review pass — 2026-11-07

Starting from `8b340d2`, this pass revisited the Windows changes and the previous
fixes, concentrating on failed notification delivery, virtual-file producers,
cancelled operations, protected-store transactions and interrupted installation.
Two additional defects were fixed:

1. **P2 — Virtual attachments could be empty or include allocation padding.**
   Stream extraction began at the producer's current position, which may be
   after the rendered file. It now seeks to the beginning, consumes the final
   partial `S_FALSE` read, and validates returned byte counts before copying.
   HGLOBAL extraction now uses `FD_FILESIZE` when provided, instead of treating
   allocation capacity as file length. Invalid lengths, null or mismatched
   storage media and non-`S_OK` data responses are rejected safely. The native
   OLE fixture adds nine synthetic provider cases, including both documented
   EOF conventions; it does not read or replace the user's clipboard.

   These changes follow Microsoft's contracts for
   [GetData](https://learn.microsoft.com/en-us/windows/win32/api/objidl/nf-objidl-idataobject-getdata),
   [stream reads](https://learn.microsoft.com/en-us/windows/win32/api/objidl/nf-objidl-isequentialstream-read),
   [allocation size](https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-globalsize)
   and [file descriptors](https://learn.microsoft.com/en-us/windows/win32/api/shlobj_core/ns-shlobj_core-filedescriptorw).

2. **P2 — Failed toast replacement could strand the previous card.**
   Delivery metadata was changed to the new message before WinRT preparation
   and submission. A failure could leave the old OS card associated with the
   new marker, so reading the old message no longer removed it. Metadata now
   changes at the submission boundary, after preparation. The old card is
   removed before assigning the new marker. A preparation or removal failure
   preserves its old record; a later storage or submission failure cannot leave
   the old card behind under new metadata. Five cases exercise the actual
   channel adapter with synthetic preparation, removal, storage and submission
   failures, plus successful replacement and old/new read cleanup. They use an
   in-memory test store and simulated delivery, without posting real toasts.

The full `tool/check.sh --headless` run passed: Dart analysis, all Flutter/Dart
suites, five portable C++ suites, headless macOS native checks, Rust formatting,
Clippy, crate/SDK tests, SDK patch reconstruction and native license checks.
`flutter analyze` also passed. The 41 PowerShell installer transaction tests
passed on macOS. The macOS nested AppKit host runtime case was skipped by the
headless command. Three Rust integration/worker entries require the disposable
Matrix homeserver and remained ignored by this command.

All nine Windows executables were cross-compiled, linked and PE-checked for
each CPU, including the expanded native regressions. The 16 runner/adapter
objects and two resource objects also compiled. **These Windows tests have not
been executed.** Full Flutter/MSVC linking, both native acceptance runs and real
OS delivery still need Windows. No readiness switches were added.

The [second review check record](benchmarks/windows-second-review-20261107.json)
records current logs, artifact hashes and changed source hashes separately from
the first review. Rust, the ABI and native asset locks are unchanged. Earlier
real Matrix scenarios and the macOS release build were not repeated during this
pass and remain identified by their original validation record.

## Third review pass — 2026-11-07

Revisited `186a9b6`, including the previous two fixes, notification ordering,
channel teardown, file workers and COM ownership, startup/quit routing,
registration/browser handling, CMake dependencies and installation recovery.
No additional confirmed defect was found, and production code was unchanged.

This pass added a different verification method: all five portable Windows
state/codec suites ran on macOS ARM64 with AddressSanitizer and
UndefinedBehaviorSanitizer, in an optimized build with warnings treated as
errors. They passed without sanitizer diagnostics. A separate local probe of
the real decoders and protected-store implementation checked all **1,112,064
Unicode scalar values**, through escaped JSON and applicable raw UTF-8, plus
**200,000 deterministic malformed/round-trip inputs**. It checked activation
and field encoding, legacy JSON, corrupt store loading and preservation of
committed bytes after rejected writes. The probe uses only synthetic in-memory
data. It also passed under both sanitizers.

The **25 Windows packaging/validation tests** and **41 PowerShell installer
transaction tests** passed again. The
[third review check record](benchmarks/windows-third-review-20261107.json)
identifies the tested commit, sanitizer flags, logs and local probe source.
The earlier full Flutter/Rust checks and both Windows cross-compilation targets
remain historical results for the same unchanged production source; they were
not repeated or relabeled as new results in this pass.

These are additional Mac checks. Native Windows execution and the per-CPU
acceptance list remain outstanding for both x86_64 and ARM64.

## Fourth review pass — 2026-11-07

Revisited `b5c4adf`, concentrating on the source-build/WSL boundary, native
snapshot byte preservation and Git modes, Windows test assumptions, CMake and
runtime dependencies, and protected storage. No additional confirmed defect
was found, and production code was unchanged.

The **20 native-build, snapshot and WSL tests** passed. They cover both target
architectures, mandatory DLL hashes, cache checks, worktree snapshots, symlink
rejection and argument quoting. The real POSIX handoff script runs with
controlled tools in these tests; this does not execute `wsl.exe` on Windows.

Clang static analysis with the pinned Windows SDK and real Flutter headers
examined all **16 Windows runner/plugin translation units for each CPU**
(32 analyses), using the `core`, `cplusplus` and `deadcode` checkers. Thirty
analyses produced no diagnostics. `windows_shell.cpp` produced three
`core.CallAndMessage` null-factory warnings per CPU, inside SDK C++/WinRT code
for `XmlDocument`, `ToastNotification` and notification history. A standalone
program containing only those SDK calls reproduced the same three warnings
for each CPU, without Bloat headers or implementation.

The traces allow a null factory after the SDK's checked activation call.
Microsoft documents successful activation-factory retrieval as returning the
factory/interface, with failures reported through HRESULT. The SDK checks
that HRESULT before using the factory. Together with the standalone
reproduction, this supports treating the warnings as limitations in modeling
the external WinRT factory calls, rather than confirmed Bloat defects. This is
an analysis judgment, not a Windows runtime result. Diagnostics are retained
in the local logs; no warning suppression or production workaround was added.
See Microsoft's contracts for
[RoGetActivationFactory](https://learn.microsoft.com/en-us/windows/win32/api/roapi/nf-roapi-rogetactivationfactory)
and [get_activation_factory](https://learn.microsoft.com/en-us/uwp/cpp-ref-for-winrt/get-activation-factory).

The [fourth review check record](benchmarks/windows-fourth-review-20261107.json)
records the source revision, analyzer configuration, warning comparison and log
hashes. Earlier full Flutter/Rust checks, sanitizer runs, installer tests and
Windows cross-compilation remain historical results for unchanged production
source; they were not repeated or relabeled in this pass. Native MSVC/Flutter
linking, real WSL handoff and runtime acceptance still require Windows on both
x86_64 and ARM64.
