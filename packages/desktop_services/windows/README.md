# Windows desktop services

Native Windows 11 x86_64 and ARM64 implementations share the typed Dart API with
macOS. Bloat explicitly registers `WindowsDesktopServices` with its pre-engine
primary owner, router and app-supplied shell identity. There is no experimental
build flag or validation-based capability refusal.

| Component | Responsibility |
| --- | --- |
| `NotificationGate` | Bounded seen/read/replacement state, scope, focus and privacy ordering |
| `StartupRouter` | Cold activation buffering, engine/account readiness, browser routes and quit state |
| `WindowsActivationServer` | Same-user/logon IPC, bounded frames/deadlines, explicit acknowledgements and cancellation |
| `ProtectedStore` / `WindowsStoreBackend` | Opaque transactions, current-user DPAPI, private ACLs, ownership, atomic protected publication and legacy import receipts |
| `WindowsShell` | App-supplied registration, COM activation, WinRT toasts/history, browser launch, settings and taskbar overlays |
| `WindowsFiles` | Native dialogs, clipboard/WIC, OLE drops/virtual files, bounded worker jobs and cancellation |
| `WindowsDataTransfer` | Async OLE producer lifetime and completion/marshal cleanup in the originating COM apartment |
| `WindowsDesktopServices` | Flutter method/event adapter, native lifecycle, protected notification metadata |
| `desktop_codec` | Bounded fields, strict legacy JSON, activation encoding and XML text escaping |

Account records, credential namespaces, app identity, Matrix paths, preview
preferences and notification/quit policy belong to Bloat. Only opaque values
cross the plugin boundary. Callback URLs, preview text and credentials never
enter diagnostic logs. Credential persistence has no plaintext fallback.

The app's primary lease is acquired before Flutter and held through teardown.
A separate shared application-file lease prevents an installer from replacing
files while an app is alive; the installer holds the same private file
exclusively during its transaction. This lease does not read the credential vault.
Windows registration is explicit so a generated plugin DLL cannot create another
owner. Native lifecycle belongs to the platform thread. File workers own their
native state; they do not touch Flutter after disposal. Actual OS registration,
permissions and operation failures remain visible to callers.

From the repository root:

```sh
dart tool/test_windows_native.dart
dart tool/cross_windows_native.dart
```

The first command needs CMake/C++20 and runs seven portable suites on macOS/Linux.
On Windows it selects the native Dart CPU and adds DPAPI/ACL/migration,
separate-process activation, OLE lifetime and runner/channel lifecycle fixtures
(eleven total). Fixtures use synthetic data and isolated directories, not
application credentials. The runner fixture uses a fresh GUID for its shell
identity and removes its own protocol/COM registration and shortcut afterward.
It exercises the real Win32 runner and channel adapter with Flutter's test engine
boundary, including stream completion and callback removal on disposal.
Synthetic notification and storage failures exercise replacement bookkeeping
and read cleanup through the adapter without posting real toasts.
The OLE fixture covers failed worker/unmarshal startup, failed extraction,
successful extraction and cleanup after the initiating owner releases its
reference. It also decodes synthetic virtual files, including a stream left at
its end, both EOF conventions, allocation padding, invalid lengths and malformed
media; these cases do not access the real clipboard. The native decoder is
shared with production clipboard/drop handling. Notification ordering and
migration regressions also execute portably.

The cross command resolves the SDK, CRT and compilers from the pinned dnix
flake. It compiles/links all eleven executables for both CPUs with warnings denied
and checks their PE headers. It also compiles the runner and Flutter adapter
against the installed Flutter source headers. Both native runner tests and
cross checks need those headers. Use Flutter's Dart or set
`BLOAT_FLUTTER_SOURCE` to its matching checkout. This does not execute Windows
binaries or link the full Flutter application.

On a native Windows installation, `dart tool/validate_windows.dart` runs the
fixtures, a verified WSL source rebuild, Flutter checks/build and bundle audit
in one command. Reports remain separate for x86_64 and ARM64 and distinguish
fixture execution from GUI/account acceptance. CMake/CTest 3.21+ is needed for
its JUnit report. See the linked support document for prerequisites and output.

See [Windows support](../../../docs/windows-support.md) for implementation,
packaging, storage/registration details and the remaining native acceptance.
No Windows installation or virtualization is available on the current Mac.
