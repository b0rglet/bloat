# Windows implementation WIP

Windows x86_64 and ARM64 are developed together. This directory contains native
components and tests, without Flutter plugin registration or capability
advertisement. Bloat's Windows credential calls are blocked until migration,
integration and real native acceptance pass.

| Component | Implemented | Still required |
| --- | --- | --- |
| `NotificationGate` | Bounded posts, seen/viewed markers, scope/read/focus/privacy fences and activation queue | Toast delivery/history/settings, COM activation, protected marker persistence |
| `StartupRouter` | Bounded activation/reply protocols, engine/account gates, show coalescing, browser-route validation, quit/disposal state | Browser launch, registration and plugin events |
| `WindowsActivationServer` | Same-user/logon named pipe, authenticated peers, deadlines, explicit acknowledgements and cancellation | Native process, access-control and teardown execution on both CPUs |
| `ProtectedStore` | Opaque bounded records, reload under an exclusive lease, preservation on failure, protected empty clear | App-owned namespace/path and non-destructive legacy migration |
| `WindowsStoreBackend` | DPAPI, private DACL checks, instance/transaction leases, ciphertext staging/flush/replacement | Actual Windows execution, interruption/disk-full/second-user acceptance and channel integration |

Scope, target, marker, key and value are opaque. The app retains account,
notification, preference and quit policy; Matrix SDK ownership is unchanged.
Serialize native lifecycle on the owner platform thread. The runner must claim
the native instance lease before Flutter or a Matrix store opens, keep it until
teardown completes, and forward later launches to that primary process. The
portable router does not enforce this ordering on its own. Bloat's experimental
`StartupHost` now provides that ordering and pumps the pipe alongside GUI events.
Its CMake option `BLOAT_WINDOWS_STARTUP_WIP` defaults to `OFF`; no supported
platform/capability gates changed. With the option enabled, only show requests
are accepted by the app host. Notification and browser requests return
unavailable until their app consumers/services are validated. See the
[handoff details](../../../docs/windows-support.md#single-instance-handoff-wip).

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
authorization results. Callback IPC exists, but browser launch and OS protocol
registration remain pending. An uncertain IPC reply never triggers a resend or
promotion to a second store owner.

Run from the repository root:

```sh
dart tool/test_windows_native.dart
dart tool/cross_windows_native.dart
```

The first command needs CMake and a C++17 compiler. macOS/Linux execute three
portable state/transaction suites plus app-argument validation (four total).
On Windows it selects the native Dart
process architecture (`x64` or `ARM64`) for Visual Studio and adds the DPAPI/ACL
and separate-process activation fixtures, using synthetic values in their own
temporary directories. The process fixture terminates only child processes it
created, to test lease recovery and cancellation with an idle peer. Run with each
native architecture's Dart/Flutter and MSVC tools; emulation is not ARM64
acceptance. Failure assertions release fixture handles before cleanup.

The cross command is for macOS/Linux hosts with Nix. It resolves Zig/Clang, LLD,
LLVM and the Windows SDK/CRT from Bloat's pinned dnix derivation, then compiles
and links all six executables for both targets with warnings denied. It audits
PE architecture and writes local hashes/logs under `.tools/windows-cross`.
It also compiles the six runner translation units with the installed matching
Flutter source headers. Use Flutter's Dart or set `BLOAT_FLUTTER_SOURCE` to that
checkout. The process fixture links the app's host code and its Windows imports.
This does not run the Windows executables, validate native MSVC, or link/build
the full Flutter application. It has run successfully on this Apple Silicon Mac;
Linux-host execution remains untested.

Before enabling support, run the
[implementation and acceptance plan](../../../docs/windows-support.md).
In particular, run the prepared separate-process/crash/cancellation fixtures;
separate users/logons, power loss, long paths, legacy migration, Windows/WSL
handoff and OS desktop behavior still need native acceptance. Stop retains I/O
memory until local cancellation completes, so kernel cancellation latency must
be measured separately from bounded peer waits.
