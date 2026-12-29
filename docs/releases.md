# Building releases

Build each beta candidate on its target operating system and CPU. For the
first desktop beta, keep one download per platform. Keep audit manifests,
extra ZIPs and build logs with the build records.

| Build host | Candidate for testers |
| --- | --- |
| Apple Silicon Mac | `Bloat-beta-macos-arm64.dmg` with an Applications shortcut |
| Windows x64 | `bloat-windows-x86_64-setup.exe` from the NSIS packager |
| Linux x64 | `bloat-linux-x86_64.tar.gz` containing the complete bundle |

These commands create local candidates. Public distribution signing and
publishing are separate steps.

The beta warns at startup that a future stable app ID will have a separate
sandbox. **Don’t show again** applies to this installation. Keep the current
ID for beta updates. When switching to the stable ID, also review explicit
data paths, credential namespaces and desktop registrations on platforms
where a new ID alone does not isolate them.

Run commands from the repository root unless a block changes directory.

## Prepare the checkout

Install the [pinned toolchains](development.md#toolchains-and-running). Use the
Flutter release in [`.fvmrc`](../.fvmrc) and its bundled Dart SDK. The app's
version and build number come from [`apps/bloat/pubspec.yaml`](../apps/bloat/pubspec.yaml);
update its `version: name+number` value when preparing a new version.

```sh
fvm install
fvm flutter pub get --enforce-lockfile
fvm dart tool/native_licenses.dart
```

Keep the license notices and covered-source assets with the app; see
[licensing maintenance](development.md#licensing) if their check fails.
On macOS and Linux, run `bash tool/check.sh --headless` for local checks.
Windows has a native validation workflow described below.

The Matrix library is built from source and verified against the committed
[`dnix.lock`](../packages/bloat_matrix/dnix.lock). A missing target or hash
mismatch stops the build. Native source/toolchain changes require the
[lock rebuild and independent verification workflow](native-ffi.md#source-only-dnix)
before packaging. An ordinary app release uses the existing verified lock.

## macOS: build and package

Use an Apple Silicon Mac with Nix and the Xcode version and build in
[`dnix.json`](../packages/bloat_matrix/dnix.json). If multiple versions are
installed, set `DEVELOPER_DIR` to the pinned Xcode's `Contents/Developer`
directory for this shell and check `xcodebuild -version`. The Matrix library
has reference hashes for Apple Silicon and Intel macOS. The local packager
targets Apple Silicon.

For an ad-hoc signed local release, run `./build_unsigned_macos_release.sh`.
It selects the pinned Xcode for this build and writes the app to
`apps/bloat/build/macos/Build/Products/Release/Bloat.app`. No signing
certificate is required.

For a stable local signing identity across rebuilds, configure it once:

```sh
fvm dart tool/setup_macos_signing.dart
```

The private key stays in Keychain. A first signed build may prompt for
`codesign` access; see [local signing](development.md#toolchains-and-running).
This is a local development certificate, not a notarized distribution identity.

Build the drag-and-drop disk image with the pinned Flutter and Dart on `PATH`.
When using FVM, run the command through `fvm exec`.

```sh
dart tool/package_alpha.dart --dmg
```

Open the DMG and drag Bloat into Applications. The packager verifies the
compressed disk image before replacing any existing DMG. Omit `--dmg` for
the original ZIP workflow.

The packager selects Release mode, ARM64, `lib/main.dart`, and the production
window host. It finalizes and verifies signatures, app identity, hardened-runtime
policy, native ABI and locked native contents, bundled license assets, and the
absence of fixture entrypoints. It audits the copied app before archiving it.

| Output | Location |
| --- | --- |
| Ready-to-run app | `.tools/alpha/current/Bloat.app` |
| App audit manifest | `.tools/alpha/current/manifest.json` |
| Disk image with `--dmg` | `.tools/alpha/Bloat-beta-macos-arm64.dmg` |
| Default ZIP | `.tools/alpha/Bloat-macos-arm64.zip` |
| Most recent archive's name, SHA-256 and size | `.tools/alpha/archive.json` |
| Build log | `.tools/alpha/build.log` |

The previous complete app and manifest are retained under `.tools/alpha/previous`.
The next packaging run recovers interrupted promotion; unrecognized slots are
refused. Close the packaged app before replacing it. Packaging, the supported launcher,
and desktop probes share a build lock; finish another running operation before
retrying a lock failure. Do not run bare Flutter builds concurrently with them.

To re-audit an existing package, or launch it after the audit:

```sh
fvm dart tool/package_alpha.dart --audit-app .tools/alpha/current/Bloat.app &&
open .tools/alpha/current/Bloat.app
```

The packager honors the configured local signer; an invalid or unavailable signer
fails the build. Without a configured signer, the default is ad-hoc signing.
The current library-validation exception is permitted only for those local
signing modes. The packager does not implement public distribution signing,
notarization, uploading, or automatic updates.

For a public DMG, first add a distribution build without the local exception.
Sign the nested code, app and DMG with a
[Developer ID Application certificate](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/).
[Notarize the DMG and staple the ticket](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)
before recording the final checksum and testing a downloaded copy on a clean Mac.

## Windows: build and package on each CPU

Use native Windows Flutter/Dart on the matching x64 or ARM64 host. Install Visual
Studio's Desktop development with C++ workload, the matching compiler/runtime
and ATL component, a Windows 11 SDK, and WSL2 with Nix. Follow the
[Windows prerequisites](windows-support.md#build-and-install-on-each-windows-architecture)
and run `fvm flutter doctor -v`. WSL is a build dependency; the packaged app does not
need it at runtime.

For a one-step build, run `./build_windows_release.sh` in Git Bash. It checks
these prerequisites, runs the commands below for the PC's CPU, and prints the
new output directory under `.tools/windows-release/`. It always builds through
a temporary drive letter mapped to the checkout, because the compiled Dart code
records the absolute path of a generated file, and a build from the checkout's
own path would ship that path, which usually contains the Windows user name
(see [the build path](windows-support.md#build-and-install-on-each-windows-architecture)).
The packager refuses a bundle that records any other path.

The installed Flutter SDK selects the native host architecture. To build by
hand, map a free drive letter (here `Z:`) to the repository root, remove build
state recorded from another path, build from the app directory on that drive,
then remove the mapping and return to the repository root:

```powershell
$root = (Get-Location).Path
Remove-Item -Recurse -Force -ErrorAction SilentlyContinue apps/bloat/build, apps/bloat/windows/flutter/ephemeral, apps/bloat/.dart_tool/flutter_build, .dart_tool/flutter_build, .dart_tool/hooks_runner
subst Z: $root
cd Z:\apps\bloat
fvm flutter build windows --release --target=lib/main.dart
cd $root
subst Z: /D
```

For x64, audit and package the resulting bundle:

```powershell
fvm dart tool/package_windows.dart --bundle apps/bloat/build/windows/x64/runner/Release --arch x86_64 --output .tools/windows-candidate-x64
```

For ARM64, use `apps/bloat/build/windows/arm64/runner/Release`, `--arch arm64`,
and a separate output such as `.tools/windows-candidate-arm64`. The output
directory must be new and outside the build bundle.

Each output contains two delivery formats of the same audited files, plus
`manifest.json` with file, archive and setup hashes:

| Output | Contents |
| --- | --- |
| `bloat-windows-<arch>.zip` | The `Bloat/` payload, installation receipt, PowerShell installer/uninstaller scripts and `uninstall.exe` |
| `bloat-windows-<arch>-setup.exe` | An NSIS setup that extracts that same payload privately and runs its `install.ps1` |

Both formats carry one receipt and install identical files through the same
transaction, so either can upgrade an installation made by the other. See the
[Windows installation guide](windows-support.md#build-and-install-on-each-windows-architecture)
for installation, upgrade and removal behavior.

NSIS comes only from the nixpkgs revision pinned in
[`flake.lock`](../packages/bloat_matrix/flake.lock) (currently NSIS 3.12). The
packager runs it through WSL2 and Nix on Windows, like the native Matrix
build, and never uses an NSIS installed on `PATH`. Choose the WSL distribution
with `--wsl-distribution`; it defaults to the workspace `wsl_distribution` hook
setting. The manifest records the NSIS version, Nix store path and nixpkgs
reference. Repeated runs with the same inputs produce identical ZIP and setup
bytes.

The audit checks CPU consistency, the locked Matrix DLL, required assets and
dependencies, license assets, and absence of development/fixture artifacts.
It rejects an `app.so` that records a build path other than a drive letter
mapped to the checkout (`<letter>:/apps/bloat/...`). It also requires
`bloat.exe`'s version resource to match the version in
`apps/bloat/pubspec.yaml`, so a stale bundle cannot be labeled as a new
release. It does not sign or execute the application, the setup or the
uninstaller. Authenticode and clean-machine runtime acceptance remain separate
work on both architectures.

For signed downloads, integrate [SignTool](https://learn.microsoft.com/en-us/windows/win32/seccrypto/signtool)
into packaging. Sign and timestamp Bloat and the generated uninstaller before
recording their hashes, then sign and timestamp the final setup before hashing
it. Changing a payload after packaging invalidates its receipt.

For the complete native Windows validation, build, and packaging sequence:

```powershell
fvm dart tool/validate_windows.dart
```

Run it separately on each native CPU. It writes reports, logs, and a candidate
under `.tools/windows-validation/<architecture>-<run>/`. It includes native
tests and an independent Matrix rebuild, but does not launch Bloat or install
the candidate. Cross-compilation on another OS does not replace this run or
the [desktop acceptance checks](windows-support.md).

## Build and package Linux

Use a Linux host matching the target CPU, with Nix, Clang with C++20 support,
CMake, Ninja, pkg-config, and GTK3, GLib/GIO and libsecret development packages.
The pinned Flutter tool does not support cross-building between x64 and ARM64.

On Linux x64:

```sh
(
  cd apps/bloat &&
  fvm flutter build linux --release --target=lib/main.dart --target-platform=linux-x64
) &&
fvm dart tool/package_linux.dart \
  --bundle apps/bloat/build/linux/x64/release/bundle \
  --arch x86_64 --output ".tools/linux-release/$(date +%Y%m%d-%H%M%S)"
```

Use a new output directory each time. Distribute just the `.tar.gz` file.
It includes optional per-user install and uninstall scripts. On Linux ARM64,
use `--target-platform=linux-arm64`, `apps/bloat/build/linux/arm64/release/bundle`
and `--arch arm64`.

Keep the entire bundle: the `bloat` executable needs its adjacent `data/` and
`lib/` directories. The `share/` directory contains the desktop entry and icon;
building does not install them into the desktop's search paths. The executable
under `intermediates_do_not_run` is not a distributable app.

The native hook still verifies the Matrix library during the build. Runtime
requires the desktop libraries/display, a session bus and a working Secret
Service/keyring; notifications also depend on the desktop's notification daemon.
Follow [Linux support and acceptance](linux-support.md#remaining-desktop-acceptance)
before treating a bundle as a tested release.
