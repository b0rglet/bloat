# Windows support

Both **Windows 11 x86_64 and ARM64** are native targets. The implementation is
merged into `master`. On Windows x64 the automated validator, its native
fixtures and a synthetic toast activation have passed; the
[November 21](windows-review-20261121.md#follow-up-from-the-windows-host) and
[November 22](windows-review-20261122.md#windows-tooling-verification-on-x86-64)
review records hold the results. Interactive acceptance on x64 and all native
acceptance on ARM64 remain outstanding.

Windows services are selected normally by platform. There is no experimental
build switch, sign-in refusal, or “not tested yet” capability flag. Missing
registration, denied OS permissions, a disposed engine, an active transaction,
or unavailable storage still produces an actual operation error. Native runtime
acceptance is recorded separately from implementation and compilation.

## Implemented paths

| Area | Implementation |
| --- | --- |
| Native Matrix assets | Source-built MSVC DLLs for both CPUs, pinned dnix/WSL builder, mandatory `dnix.lock` SHA-256 verification |
| Startup | Primary file lease before Flutter, same-user/logon named-pipe handoff, bounded requests/deadlines, explicit acceptance, no retry after uncertain delivery |
| Credentials | Current-user DPAPI, private DACLs, exclusive transactions, flushed ciphertext replacement, non-destructive legacy import with an atomic receipt |
| Data paths | Private LocalAppData directories for new Matrix stores; existing RoamingAppData stores retained in place, conflicting copies rejected |
| Notifications | Windows WinRT toast delivery, permission settings, history removal, persisted seen/replacement metadata, COM click activation, account/read/focus/privacy checks |
| Browser sign-in | System browser, per-user protocol registration, exact pending callback route, cancellation and secondary-launch forwarding; SDK owns state/PKCE/token exchange |
| Preferences | Bloat's five notification settings persisted through its app channel, with the existing defaults |
| Files | Native multi-file/save dialogs, file/image clipboard, WIC PNG normalization, OLE file/virtual-file drops, bounded payloads and captured destination revisions |
| Window | Focus/visibility events, show/close, Windows 11 caption appearance, taskbar badge, checked-close coordination |
| Distribution | Owned registration/removal commands, per-user installation scripts, pinned-NSIS setup and uninstaller, Installed apps entry, local MSVC runtime bundling, architecture/hash/import/version checks and candidate ZIP/setup manifests |

The reusable code lives in `packages/desktop_services/windows`. Bloat explicitly
constructs `WindowsDesktopServices` in its runner, sharing the primary store and
router created before the engine. Windows registration is deliberately explicit
rather than a second automatically registered DLL with another process owner.
The plugin's macOS registration is unchanged. Matrix types, account records,
notification preferences, application identity and data-path choices remain in
Bloat. Glass and the standalone showcase remain independent.

## Identity, startup and lifetime

Both architectures share these application identities:

- AppUserModelID: `dev.slopbot.Bloat`.
- Protocol: `dev.slopbot.bloat`, callback `dev.slopbot.bloat:/auth/callback`.
- Toast activator CLSID: `{C87254B7-C3CB-45A7-99DA-7AF60D68A983}`.
- Private root: `%LOCALAPPDATA%\dev.slopbot.Bloat`.
- Installation: `%LOCALAPPDATA%\Programs\Bloat`.

The primary owns `instance.lock` before creating Flutter or opening a Matrix
store. Later launches forward a show, notification or browser request through
a pipe restricted to the current user and logon SID. Both peers inspect the
other process token. Frames are bounded to 16 KiB, replies to eight bytes;
connect/read/write waits have deadlines. Once a write might have arrived, a
missing reply is uncertain and never causes an automatic resend or promotion
to another store owner.

Native activation arguments are consumed before passing entrypoint arguments
to Dart. Notification clicks may wait for both engine readiness and an account
binding; a readiness event wakes Dart after the first frame. Browser callbacks
require an existing pending route and cannot start an authentication operation.
Nothing persists or logs callback URLs or activation frames.

Checked close uses Flutter's normal exit request plus Bloat's existing save
coordination. Beginning quit stops activation ingress and cancels browser/file
requests. A cancelled quit reopens ingress and restores the retained drop
context. Engine disposal settles pending method replies once, removes channel
handlers/OLE registration, ends the event stream and revokes COM activation.
The runner cleans up only when an actual native window is destroyed; initial
window creation must preserve services prepared before Flutter. The primary lease outlives
the engine. Forced termination and OS session-end persistence still require
real Windows acceptance; this implementation does not promise a save after the
OS forcibly ends the process.

## Secure storage and existing data

`SessionVault` uses the private plugin's opaque storage methods on Windows;
it never calls the old `flutter_secure_storage_windows` read/recovery code.
macOS continues using its existing Keychain implementation.

The native store checks a current-user-owned, private directory on a fixed local
drive. It rejects reparse points, hard-linked vault files, unexpected owners and
non-private vault DACLs. Transactions reload the committed map under an exclusive
lease. Writes protect a complete map with current-user DPAPI, flush a protected
staging file and replace the committed file. Unreadable/corrupt files produce
errors without deletion, reset, or plaintext fallback. Owned temporary native
plaintext buffers are wiped; this is not a claim that every Dart/C++ string copy
can be erased from memory.

The legacy importer reads
`%APPDATA%\dev.slopbot\Bloat\flutter_secure_storage.dat` through an exclusive
handle. It accepts only bounded DPAPI plaintext containing a strict JSON object
of unique string keys and string values. Existing conflicting values fail
without changing either store. Imported records and a ciphertext-hash receipt
are committed together and verified before deleting the original through the
same handle. After interruption, the receipt permits cleanup of the same file,
not reimporting an account that was subsequently signed out. Missing legacy
storage is recorded as absent. Once either receipt exists, a legacy file found
again (an older build writes one when it signs in) is never imported, so it
cannot resurrect credentials, and is left in place for that build; as on
Linux, it does not stop startup.

New Matrix store IDs use private `accounts\<store-id>` directories beneath the
LocalAppData root. An existing store with that ID under the old RoamingAppData
root is reopened there; it is not copied into a second crypto store. Finding
both locations is an error. Matrix still owns database encryption, sync state,
crypto and the durable send queue. Existing legacy database directory ACLs are
not silently rewritten. Network/redirected profiles, legacy directory security,
long paths, disk-full conditions and SQLite/WAL behavior need native validation.

## Notifications and files

Notification posts use the existing bounded `NotificationGate`. App preferences
and Matrix policy decide whether to post; the adapter checks the current scope,
configuration, focused view and read markers before the OS call. Seen markers
and replacement metadata are DPAPI-protected in a store of their own under the
private `notifications` directory, not in the credential vault, and are written
by a worker thread so that a toast never waits for that write; values from an
older version's vault move there on first launch. A failed write is retried with
the next change and at exit. If Bloat is killed between a toast and its write,
that event can be announced once more after a restart. They contain opaque IDs,
not preview text. Toast launch arguments contain only opaque routing data. Title
and body are escaped for XML, and either one over 8192 UTF-8 bytes is shortened
at a character boundary with an ellipsis; silent delivery is explicit. A
successful method reply
means the OS API accepted the toast, not that a banner or sound was observed.
Delivered cards use stable tags; removing an older read marker preserves a newer
replacement. Completed and failed delivery attempts release their pending queue
slots without clearing seen markers or a newer replacement. Replacement metadata
is committed after toast preparation, with the previous card removed before
assigning the new marker. Preparation/removal failures retain the previous
record; a later submission failure cannot strand an older card under a new
marker. The final scope, read and privacy check runs after WinRT toast
preparation, immediately before submission. Taskbar overlays retain the current
count until the shell reports
that its button exists, and are reapplied after Explorer recreates it.

Windows may first record an unpackaged app's notification setting when it receives
the first toast. Until then, Bloat reports an unknown setting and can submit an
eligible toast. A denied setting suppresses submission.

The per-user Start menu shortcut carries the AppUserModelID and toast activator.
COM registration points to the quoted executable with `-Embedding`; protocol
registration uses the app-supplied callback verb and a quoted `%1`. Registration
checks ownership before changing existing entries or a shortcut. Setup and
`install.ps1` register the installed copy with `bloat.exe --register`. A
release build that is simply started leaves a registration that points at
another existing copy alone, so running an unpacked copy does not take over the
installed one; it registers itself only where nothing is registered or the
registered executable no longer exists. Activations that reach the other copy
are handed to the running instance. Registration failure does not disable
messaging or credential storage; notification/browser capabilities and calls
reflect the failed OS registration.

Debug and profile builds (`flutter run`, integration tests and development
entrypoints) use their own data directory
(`%LOCALAPPDATA%\dev.slopbot.Bloat.Development`), vault and activation pipe,
read no roaming legacy accounts, and write no registration, so they cannot
reach the installed app's accounts or change its URL handler, toast activator
or shortcut. Without registration they have no toasts and no browser sign-in;
`--register` refuses to run in them. Use a release build to test those.

File selection allows four files at a time. Ordinary files are held by opaque
native handles and read in bounded chunks, without a fixed total attachment-size
limit. PNG/DIB clipboard images retain their dimensions within the clipboard
decode/buffer safety bounds. A paste marks the entries made from that image
data with `clipboardImage: true`; files copied in Explorer (a file list) or
supplied by a virtual-file provider carry no such mark. File reads, image
encoding and dialogs run on a worker with
its own COM apartment. Drops capture the opaque context and epoch at acceptance,
so switching conversations cannot retarget a pending result. Ordinary paths and
image bytes are captured before a producer returns. Virtual-file producers with
`IDataObjectAsyncCapability` negotiate background extraction and receive
`EndOperation`; other producers supply bounded data synchronously as required by
OLE. Slow non-async producers can therefore still delay their Drop call.
Virtual-provider imports retain a 16 MiB buffered bound: larger files can be
saved to disk and attached through the streamed file path. Virtual streams are
rewound and read with bounded, validated byte counts and
both EOF conventions. Memory-backed virtual files use the descriptor's valid
file length to exclude allocation padding; null/mismatched media and invalid
lengths are rejected.
Async producer completion and unused marshal-packet cleanup run in the original
COM apartment. Their lifetime is independent of Flutter, including worker-start
or unmarshalling failure and cancellation while the engine is being disposed.

Cancellation invalidates worker results and settles the Flutter reply without
waiting for a slow provider. Workers hold their own native state and never call
Flutter. Completions wake the normal message loop without an idle polling timer.
No attachment cache is created. Export stages the decrypted bytes in a
`.bloat-export-*.tmp` file beside the destination selected by the user and
publishes it by rename after the last write, so that destination is never left
partial. Cancellation or a handled failure deletes the staging file. A process
kill or power loss can leave that plaintext staging file in the selected folder,
and nothing removes it later.

A saved file is marked as downloaded from the Internet zone (a
`Zone.Identifier` stream holding only `ZoneId=3`), as a browser download is, so
SmartScreen, Protected View and macro blocking apply when it is opened. The
mark is skipped on volumes that report no named streams and when the Windows
policy "Do not preserve zone information in file attachments" is enabled. A
volume that cannot report its capabilities is marked too, unless it rejects
the stream's name as invalid or unsupported, as a volume without named streams
does; then the save also proceeds unmarked. Anywhere else, a mark that cannot
be written fails the save. Replacing an
existing file keeps its permissions, creation time, supported attributes and any
named streams other than its old download mark (another program's or a sync
tool's data), which are copied onto the replacement; if one cannot be read, the
save fails and the file is left unchanged. Replacing a file with special
attributes is refused. Permissions and streams are not inspected on volumes
that have neither. Where the volume cannot replace an open file by handle (FAT,
exFAT and some network shares, including WSL's), the destination is released and
replaced by name. Cloud/network providers, image
color fidelity, drag feedback, dialog ownership and cancellation timing require
Windows execution.

## Source-only build and local checks

The [Matrix flake](../packages/bloat_matrix/flake.nix) and its
[lock](../packages/bloat_matrix/flake.lock) pin dnix and its build dependencies.
On Windows, the strict hook invokes Nix through `wsl.exe`, snapshots tracked
native inputs including current local bytes and Git executable modes, and
passes paths as arguments. It builds on Linux
storage, disables remote builders and verifies the copied DLL against
`packages/bloat_matrix/dnix.lock`. It never downloads a prebuilt Matrix asset or
accepts an unverified fallback. WSL is needed to build, not to run the packaged
application. An installed distribution can be selected through the package's
`wsl_distribution` hook user define.

[dnix.lock](../packages/bloat_matrix/dnix.lock) holds the current reference
hashes for every native target, and for the unstripped Android libraries. A
Windows host builds the Windows and Android targets through WSL; Apple and
Linux targets are built on their own hosts. After native source or toolchain
changes, rebuild and independently verify every locked target using the
[native build workflow](native-ffi.md#source-only-dnix).

Run from the repository root. Every command runs on Windows, macOS and Linux
except the cross-check, which needs a macOS or Linux host with Nix: on Windows
it exits with code 2 and points to `dart tool/test_windows_native.dart`, which
builds and runs the native fixtures there with MSVC. On a Windows host, omit
that line; `dart tool/validate_windows.dart`, described
[below](#build-and-install-on-each-windows-architecture), is the complete
Windows check.

```sh
flutter analyze
cd apps/bloat
flutter test
cd ../../packages/desktop_services
flutter test
cd ../..
dart tool/test_windows_native.dart
dart tool/cross_windows_native.dart  # macOS/Linux with Nix only
dart test tool/test_windows_package.dart tool/test_windows_validation.dart
dart tool/test_windows_install.dart
```

The installer test command needs PowerShell (`pwsh` on macOS/Linux,
`powershell.exe` on Windows, or `BLOAT_POWERSHELL` for an explicit executable).
It also recognizes an isolated `.tools/powershell/runtime/pwsh` installation;
see Microsoft's [macOS PowerShell installation instructions](https://learn.microsoft.com/en-us/powershell/scripting/install/install-powershell-on-macos).
It tests real filesystem transactions with disposable payloads and injects only
native registration commands. It does not access app accounts, registry keys or
Start Menu shortcuts. The Windows invocation uses a process-only execution
policy for this local test script. PowerShell 7 on a Mac is not equivalent
evidence for Windows PowerShell 5.1 and NTFS behavior. On Windows x64 the
validator has run these transactions with `powershell.exe`; see the
[November 22 record](windows-review-20261122.md#windows-tooling-verification-on-x86-64).
ARM64 still needs that native run.

App shortcuts use Ctrl on Windows and Command on macOS, including settings,
search, room switching, message links and attachment paste. Labels follow the
same platform rule. Widget regressions cover key repeats, AltGr, active IME
composition, committed composition ranges and text-paste fallback. Scrolling
continues to use the existing platform behavior.

The native test
command executes seven portable suites on macOS/Linux. On Windows it additionally
executes the DPAPI/ACL/migration, separate-process handoff, shell/OLE lifetime,
and runner/channel lifecycle fixtures. The runner fixture exercises real Win32
creation, failed setup, recreation, close and destruction, and the actual
adapter's event-stream disposal. It uses a test messenger and Flutter's test
engine boundary; no Flutter engine is executed. Synthetic delivery/storage
failures exercise replacement metadata and read cleanup through the actual
adapter. The same fixture sends the adapter's storage, notification, window,
sign-in and file handlers the values they accept and the bounds and types they
must refuse, and checks the error code of each refusal. Calls that would show a
dialog, a browser, the Settings app or the window, or touch the clipboard, are
made only with arguments that are refused first; `files.pick`, `files.paste`,
`window.show` and `notifications.openSettings` are not called. The OLE fixture
also covers virtual-file, bitmap, PNG and file-list decoding with synthetic COM
producers, and export replacement and download marks in a private directory,
without reading or changing the clipboard. The runner's shell identity uses a fresh
GUID, and its own protocol/COM registration and shortcut are removed afterward.
Other fixtures use synthetic data and private directories; none access Bloat
credentials. The native tests need CMake, C++20 and matching Flutter source
headers. Use Flutter's Dart or set `BLOAT_FLUTTER_SOURCE` to that checkout.
Cross-checking resolves the SDK, CRT, Zig/Clang, LLD and LLVM from the pinned dnix
derivation. It links eleven test executables for each CPU and
compiles the runner/service adapter against real Flutter source headers. PE/COFF
architecture, hashes and logs are recorded under `.tools/windows-cross`. Icon,
version and application manifest resources also compile to each CPU's COFF
format. The package auditor independently parses the real fixture executables.

Cross-compilation does **not** execute Windows code, validate MSVC or link the
complete Flutter app. The review of the complete Windows history, its fixes and
their validation are in [the Windows review](windows-review.md) and
[its check record](benchmarks/windows-history-review-20261107.json).
The [second review record](benchmarks/windows-second-review-20261107.json)
adds virtual-file and failed-replacement fixes, a new full Mac check run and
cross-compilation of the expanded fixtures for both CPUs.
The earlier full checks are in
[the Mac validation record](benchmarks/windows-macos-validation-20261107.json),
following [the integration review](benchmarks/windows-integration-review-20261106.json)
and [the implementation record](benchmarks/windows-desktop-implementation-20261106.json).
Earlier benchmark records retain their historical source state.
The [main-branch merge validation](benchmarks/windows-merge-macos-arm64-20261107.json)
records integration with the newer Matrix ABI and account-opening modules,
including rebuilt native hashes and the checks run on the combined source.
The [post-merge macOS acceptance](benchmarks/windows-merge-macos-integration-20261108.json)
records the Release build/audit and real encrypted Matrix regressions. These
checks do not execute Windows code or replace native Windows acceptance.

## Build and install on each Windows architecture

Use native Windows Flutter/Dart, Visual Studio's Desktop development with C++
workload (including that CPU's compiler/runtime **and matching C++ ATL
component**), a Windows 11 SDK, Git, CMake,
and WSL2 with Nix. Run `flutter doctor -v` first. The installed Flutter version
selects Windows x64 or ARM64 from its native host architecture; do not use x64
emulation as an ARM64 acceptance run or invent a target-platform build flag.
The pinned `flutter_secure_storage_windows` plugin still compiles and includes
`atlstr.h`, even though Bloat uses its private DPAPI implementation for Windows
credentials. Install ATL for each CPU being built. Optional JNI discovery is
disabled in this app's Windows CMake configuration: JNI arrives transitively
through Android's path provider, and Bloat's Windows implementation has no Java
runtime dependency. Installing a JDK must not change the Windows bundle.

The Release build always runs through a temporary drive letter, for two
reasons. The compiled Dart code (`data/app.so`) records the absolute path of
the generated plugin registrant
([flutter/flutter#140558](https://github.com/flutter/flutter/issues/140558)),
so a build from the checkout's own path ships that path, which usually
contains the Windows user name; through a drive letter it records only
`file:///Z:/apps/bloat/...`. And unless Windows long-path support is enabled,
a repository root longer than about 60 characters makes the Release build fail
with MSBuild error MSB3491, because a build file of that same plugin then
exceeds 260 characters. `build_windows_release.sh` and
`tool/validate_windows.dart` therefore map the first letter Windows
does not report, from `Z:` down to `D:`, to the checkout with `subst`, build
from `<letter>:\apps\bloat`, and remove that mapping afterwards, also when the
build fails. They never reuse or remove a mapping they did not make. Generated
build state records the path a build ran from, so `apps/bloat/build`,
`apps/bloat/windows/flutter/ephemeral`, `apps/bloat/.dart_tool/flutter_build`,
`.dart_tool/flutter_build` and `.dart_tool/hooks_runner` are removed before and
after that build, except the bundle in
`apps/bloat/build/windows/<cpu>/runner/Release`; the next Flutter build or test
recreates them. The bundle is packaged from the checkout's own path, because
WSL, which compiles the NSIS setup, cannot see a subst drive. For the same
reason, the native build hook builds the Matrix library in WSL from a private
folder in the Windows temporary directory, not from the checkout. If every
letter is in use, both stop and say so: free a drive letter. The packager
rejects a bundle whose `app.so` records a path other than
`<letter>:/apps/bloat/...`. An interrupted run can leave its drive
mapped; both print the letter, and `subst <letter>: /D` removes it. A directory
junction does not help, because the build tools resolve it to the long path.

The validator's native fixtures build in
`.tools\windows-validation\<cpu>-<run>\native-tests`. The deepest path MSBuild
uses there is not a fixture's file but CMake's compiler check, which runs
while the build directory is configured: after linking a throwaway project
under `CMakeFiles\CMakeScratch`, MSBuild searches that project's tracking
folder, and the search fails with MSB6003 once it would reach 260 characters.
With Visual Studio 2022 17.14 that is about 178 characters inside the
checkout, against about 167 for the deepest fixture file. From a checkout of
about 82 characters, the validator therefore builds the fixtures through a
temporary drive letter in the same way: only
their build directory is reached through the letter, which is removed
afterwards, also when the stage fails, and the report records it as
`native_tests_drive`. That build directory is new for each run, so no build
state needs removing. If every letter is in use, the stage fails before it
builds, naming the limit.

The complete local validation command, run from the repository root with the
native Flutter SDK's Dart, is:

```sh
dart tool/validate_windows.dart
```

Use CMake/CTest 3.21 or later for the JUnit report. This command checks the actual
Windows CPU with `IsWow64Process2`, records the toolchain, executes all eleven
native fixtures, checks their PE architectures, independently rebuilds the
pinned Matrix source through WSL and verifies `dnix.lock`, runs analysis and
Flutter/tool tests and the disposable installer transactions under Windows
PowerShell, builds the Release app, then audits and packages it. A
`hooks.user_defines.bloat_matrix.wsl_distribution` setting in the workspace
pubspec selects the same distribution for the independent rebuild and hook.
It installs no development tools and does not run Bloat or an installer.

Results are saved in a fresh
`.tools/windows-validation/x86_64-<run>/` or `arm64-<run>/` directory. `report.json`
records each stage, source identity, fixture execution and candidate hash;
`source.json`, JUnit output, tool logs and `candidate/` supply the evidence.
Failures remain recorded as failures; missing/skipped tests, mixed CPUs,
source changes during the run and altered archives cannot produce a passed
report. A checkout lock prevents overlapping validation runs. Running the
command on one CPU does not validate the other. GUI, account, signing and
installer acceptance remain explicitly unperformed.

To build by hand, map a free drive letter to the repository root with `subst`
and run `flutter build windows --release` from `<letter>:\apps\bloat`, as
[the release guide](releases.md#windows-build-and-package-on-each-cpu) shows;
a bundle built from the checkout's own path is rejected by the packager. CMake
bundles the selected MSVC runtime from the local toolchain; the Matrix hook
verifies its source-built DLL. From the repository root, audit/package the
resulting bundle:

```sh
dart tool/package_windows.dart --bundle apps/bloat/build/windows/x64/runner/Release --arch x86_64 --output .tools/windows-candidate-x64
```

For ARM64 use its actual `arm64/runner/Release` directory, `--arch arm64`, and a
separate output directory. The tool rejects mixed CPUs, missing assets, modified
Matrix DLLs, development artifacts, links, unresolved non-system DLL imports and
an `app.so` that records the checkout's own path.
Executables/DLLs are checked as PE32+; Flutter's `data/app.so` is checked as a
bounded ELF64 AOT snapshot with the matching CPU, as used by Dart's Windows ELF
loader. Treating the snapshot as a PE DLL would incorrectly reject valid builds.
`bloat.exe`'s version resource must match `apps/bloat/pubspec.yaml`.

The packager compiles [`tool/windows/bloat.nsi`](../tool/windows/bloat.nsi)
with NSIS from the nixpkgs revision pinned in `flake.lock`, through WSL2/Nix on
Windows. It compiles the NSIS uninstaller first and records its exact bytes as
`uninstall.exe`. It then writes `bloat-install.json`, covering every payload
file, all three installer scripts and `uninstall.exe` with sizes and SHA-256
hashes. The ZIP and the second NSIS stage, `bloat-windows-<arch>-setup.exe`,
both carry that receipt and payload. NSIS warnings fail the build. Windows
path/device-name and installer-path collisions are rejected. These integrity
checks do not claim Authenticode verification, Windows execution or a signed
release.

Install a candidate with either format. Close Bloat first.

- **Setup:** run `bloat-windows-<arch>-setup.exe` as the user who will use
  Bloat. It needs no administrator rights and refuses to run elevated (Run as
  administrator, or an administrator's credentials), because it would then
  install Bloat for that administrator instead. It also refuses the wrong CPU or
  a Windows release older than 10. It extracts the candidate to its private
  temporary directory and runs that candidate's `install.ps1` with the native
  Windows PowerShell 5.1 and a process-only execution policy. It never copies
  application files itself. Failure shows PowerShell's output in the details
  and offers a retry; `/S` runs silently and exits non-zero on failure.
- **ZIP:** extract it, review it, and run its `install.ps1` from that separately
  extracted candidate, without elevation:
  `powershell.exe -NoProfile -ExecutionPolicy Bypass -File install.ps1`. The
  extracted scripts carry the ZIP's download mark and are not signed, so the
  default policies refuse them otherwise. `install.ps1` refuses an elevated
  token under UAC and the SYSTEM account.

`-ExecutionPolicy Bypass` sets only the process scope. A Group Policy execution
policy (MachinePolicy or UserPolicy, such as AllSigned) overrides it, and
WDAC or AppLocker script enforcement runs the scripts in constrained language,
where they cannot work; either way installation fails and the details show
PowerShell's reason. Such machines need the scripts signed or allowed by their
administrator.

Either path installs or upgrades `%LOCALAPPDATA%\Programs\Bloat` without
uninstalling first. The native `--prepare-install` command creates/checks the
private application lease without reading credentials. Running apps share this
lease through teardown; installation holds it exclusively to prevent a new
engine from racing replacement. Registration commands retain the existing
primary-owner check.

Installation validates the candidate and any existing installation, stages a
verified copy, journals the replacement, retains the old directory, then calls
`bloat.exe --register`. After native registration succeeds, it writes the
per-user Installed apps entry
(`HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\dev.slopbot.Bloat`)
for installations that contain `uninstall.exe`. The entry's version and
publisher come from `bloat.exe`, its size from the receipt, and its uninstall
command runs that `uninstall.exe`. An entry whose `InstallLocation` names
another directory is preserved and fails registration. Registration failure
restores the old files, native registration and entry. Successful replacement
removes the owned previous version. The transaction journal is retained if
restoring registration also fails, so the same recovery can be retried after
resolving the OS error. A shortcut, folder or other item that is not Bloat's
own under Bloat's Start menu shortcut name is never replaced or deleted.
`bloat.exe --register` then exits with code 3 and the installer names that
shortcut as the cause; `--unregister` leaves the item alone and succeeds, so a
failed fresh installation still rolls back completely and an existing
installation can still be removed.

Remove Bloat from **Settings → Apps → Installed apps**, by running the installed
`uninstall.exe`, or by running the installed `uninstall.ps1`. The NSIS
uninstaller runs from a temporary copy (NSIS leaves that small copy in
`%TEMP%\~nsu*.tmp`, since a per-user process cannot delete its own image) and
only invokes `uninstall.ps1`, which
unregisters, removes the owned entry, and removes the owned application files;
saved accounts and encrypted local data remain in their separate directory.
The scripts and uninstaller release their process working directory before
renaming files.

The adjacent `Bloat.pending`, `Bloat.previous` and `Bloat.transaction.json` paths
belong to the active transaction. Rerunning the extracted candidate's install or
uninstall script recovers an interrupted transaction before proceeding. Partial
staging copies and committed cleanup can be resumed. Modified/extra files in an
existing installation, unexpected directories without a journal, and links are
preserved with an error. Existing installations without a manifest are not
silently adopted. Neither the scripts nor the NSIS setup/uninstaller forcibly
terminate an app or delete accounts; rerunning the setup also recovers.

Filesystem transactions and the Installed apps entry's values and ownership
rules execute in the local PowerShell tests, which never touch the registry.
Packaging tests check the receipt, staged NSIS payload and compiler invocation;
they simulate only the makensis process. Actual NTFS sharing, native
registration, the registry entry, the NSIS setup and uninstaller at runtime,
certificate selection, Authenticode signing and clean-machine acceptance remain
Windows release work.

## Native acceptance still to run

Run each item on **both native architectures**, recording Windows, Flutter,
Visual Studio/SDK, CPU, application commit and artifact hashes.

Part of this is already recorded for Windows x64, from the Windows branch
before the desktop merge. All 18 stages of `tool/validate_windows.dart` passed,
including the ten native fixtures it had then, the independent WSL rebuild matching
`dnix.lock`, the installer tests, the Release build and the package audit, and
a synthetic toast passed real COM activation, history, routing and cleanup. See
the [November 21](windows-review-20261121.md#follow-up-from-the-windows-host)
and [November 22](windows-review-20261122.md#windows-tooling-verification-on-x86-64)
records. That covers the fixture run and the WSL handoff in item 1 on x64. The
interruption-recovery and clean-machine parts of item 1 and the interactive
items 2 to 7 are not recorded for x64, and no item has a native ARM64 run:

1. Execute all eleven native fixtures and the actual Windows-to-WSL handoff.
   Confirm mandatory hash checks, interruption recovery and DLL loading on a
   clean machine with no developer tools or WSL installed for runtime use.
2. Sign in, restore the same device, rotate tokens, restart, sign out, retain an
   archived store key, and retry blocked/corrupt/full-disk credential operations.
   Exercise valid, corrupt, conflicting and interrupted legacy migrations.
3. Start concurrent processes, idle/malformed peers, second users/logons, rapid
   close/reopen, cancelled quit and process termination. Verify one SDK owner,
   bounded handoff waits and no callback/credential diagnostics.
4. Test notification opt-in/out, denied permissions, previews, sound, focused
   views, old/new read markers, account changes, live/cold clicks, Explorer
   restart, taskbar settings, Do Not Disturb and lock-screen behavior.
5. Complete/cancel browser sign-in and test unsolicited, stale, wrong-route and
   wrong-state callbacks. The SDK must reject invalid state/PKCE responses.
6. Pick, paste, drop and save files/images/virtual files; test four-file and size
   limits, malformed images, cloud providers, destination changes, disposal and
   cancellation while a dialog or provider is active.
7. Exercise keyboard navigation, Ctrl shortcuts, IME, accessibility, mixed DPI,
   multiple monitors, minimize/restore, theme changes, scrolling, session end
   and clean-machine installation/upgrade/removal through both the setup and
   the ZIP, including silent setup, Installed apps removal and upgrades between
   the two formats. Include failed registration, a foreign Installed apps entry,
   concurrent launch/installation, interrupted copy/replacement/cleanup, and
   rerunning recovery. Confirm app removal preserves data.

These are outstanding runtime checks, not code switches to remove later.

Primary API references: [desktop toast identity](https://learn.microsoft.com/en-us/windows/win32/shell/enable-desktop-toast-with-appusermodelid),
[COM toast activation](https://learn.microsoft.com/en-us/windows/win32/api/notificationactivationcallback/nn-notificationactivationcallback-inotificationactivationcallback),
[taskbar overlays](https://learn.microsoft.com/en-us/windows/win32/api/shobjidl_core/nf-shobjidl_core-itaskbarlist3-setoverlayicon),
[OLE asynchronous transfer](https://learn.microsoft.com/en-us/windows/win32/shell/datascenarios),
[named-pipe access control](https://learn.microsoft.com/en-us/windows/win32/ipc/named-pipe-security-and-access-rights).
