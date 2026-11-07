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
