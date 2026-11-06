# Windows implementation WIP

Windows x86_64 and ARM64 are developed together. This directory contains native
components and tests, without Flutter plugin registration or capability
advertisement. Bloat's Windows credential calls are blocked until migration,
integration and real native acceptance pass.

| Component | Implemented | Still required |
| --- | --- | --- |
| `NotificationGate` | Bounded posts, seen/viewed markers, scope/read/focus/privacy fences and activation queue | Toast delivery/history/settings, COM activation, protected marker persistence |
| `StartupRouter` | Bounded activation protocol, engine/account gates, show coalescing, browser-route validation, quit/disposal state | Current-user-only IPC, runner callbacks, browser launch, registration and Flutter events |
| `ProtectedStore` | Opaque bounded records, reload under an exclusive lease, preservation on failure, protected empty clear | App-owned namespace/path and non-destructive legacy migration |
| `WindowsStoreBackend` | DPAPI, private DACL checks, instance/transaction leases, ciphertext staging/flush/replacement | Actual Windows execution, interruption/disk-full/second-user acceptance and channel integration |

Scope, target, marker, key and value are opaque. The app retains account,
notification, preference and quit policy; Matrix SDK ownership is unchanged.
Serialize native lifecycle on the owner platform thread. The runner must claim
the native instance lease before Flutter or a Matrix store opens, keep it until
teardown completes, and forward later launches to that primary process. The
portable router does not enforce this ordering on its own.

The eventual notification adapter must validate incoming strings, retain
tickets across asynchronous work, recheck before OS submission and guard history
cleanup with account/configuration epochs and replacement identity. Persist seen
markers with OS protection and no preview text. Report API acceptance separately
from observed delivery.

Storage requires a dedicated private directory on a fixed local drive with a
trusted existing parent. It does not choose the application identity, read
legacy `flutter_secure_storage.dat`, or migrate it. Errors never contain input,
paths or raw OS diagnostics. No production plaintext fallback exists. The
in-memory protector in the portable test is deliberately a test double, not
cryptography. Never register it as a production backend.

Browser callbacks are accepted only for a pending custom-protocol route. URLs
and activation frames must never be logged or persisted. Route matching does
not validate OAuth state/PKCE; the SDK must still reject unsolicited or stale
authorization results. No Windows browser transport exists yet.

Run from the repository root:

```sh
dart tool/test_windows_native.dart
dart tool/cross_windows_native.dart
```

The first command needs CMake and a C++17 compiler. macOS/Linux execute three
portable state/transaction suites. On Windows it selects the native Dart
process architecture (`x64` or `ARM64`) for Visual Studio and adds the DPAPI/ACL
fixture, using synthetic values in its own temporary directory. Run with each
native architecture's Dart/Flutter and MSVC tools; emulation is not ARM64
acceptance. Failure assertions release fixture handles before cleanup.

The cross command is for macOS/Linux hosts with Nix. It resolves Zig/Clang, LLD,
LLVM and the Windows SDK/CRT from Bloat's pinned dnix derivation, then compiles
and links all four executables for both targets with warnings denied. It audits
PE architecture and writes local hashes/logs under `.tools/windows-cross`.
It does not run those executables, validate MSVC compilation, or build the
complete Flutter application. It has run successfully on this Apple Silicon
Mac; Linux-host execution remains untested.

Before enabling support, run the
[implementation and acceptance plan](../../../docs/windows-support.md).
In particular, real crashes/power loss, separate processes/users, long paths,
legacy migration, Windows/WSL handoff and OS desktop behavior remain pending.
