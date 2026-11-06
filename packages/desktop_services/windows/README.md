# Windows implementation WIP

Windows x86_64 and ARM64 are planned together. This directory currently contains
the portable C++17 notification state component and its tests. It has no Flutter
plugin registration, toast/COM adapter, OS identity registration or Windows
capability advertisement yet.

Run `dart tool/test_windows_native.dart` from the repository root with CMake and
a C++17 compiler installed. On Windows it selects the native Dart process
architecture (`x64` or `ARM64`) for Visual Studio. On macOS/Linux the same tests
exercise state transitions with the host compiler. They do not validate Windows
APIs or MSVC compatibility. A local cross-compile/link with dnix's pinned
Zig/Clang and SDK also succeeded for both Windows targets; the resulting test
executables have not been run. Run them on both native Windows architectures
before claiming either implementation works.

`NotificationGate` owns bounded pending posts, seen/viewed markers and buffered
actions. Scope, target, marker and visibility identities are opaque. All calls
must be serialized on the owner platform thread. The eventual adapter must
validate and bound incoming strings, retain tickets across asynchronous work,
recheck them immediately before OS submission, and guard history cleanup with
the account/configuration epoch as well as replacement identity. Persist seen
markers in an OS-protected, app-isolated location without storing preview text.

The runner must initialize activation before Flutter, enforce a single store
owner and buffer clicks until account restoration can bind their scope. The
plugin must report OS API acceptance separately from observed delivery. Bloat
continues to own notification preferences, Matrix policy and account decisions.
See the [implementation and acceptance plan](../../../docs/windows-support.md).
