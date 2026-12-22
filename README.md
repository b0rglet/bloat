# Bloat

A desktop Matrix chat client with a compact IRC-style layout, built with Flutter
and the Matrix Rust SDK.

- Encrypted messaging, attachments, threads, Spaces, and cached message search.
- Multiple accounts that stay connected, with grouped or combined chat lists.
- Customizable Glass themes and native desktop controls.

Bloat is a development prototype. macOS on Apple Silicon is the initial
release target; Linux and Windows support is still being validated.

The first iOS client shares Bloat’s Matrix engine and has a touch interface for
iPhone, iPad and iPhone Duo. [Running Bloat on iOS](docs/ios.md)

## Run locally

On macOS, install the [pinned toolchains](docs/development.md#toolchains-and-running),
including Nix and the required Xcode build, then run:

```sh
fvm install
fvm flutter pub get --enforce-lockfile
fvm dart tool/setup_macos_signing.dart
bash tool/run.sh -d macos
```

Signing setup is a one-time step that keeps the app's identity stable across
rebuilds. On a new Apple Silicon Mac, the first build compiles WebRTC for the
requested architecture before compiling the Matrix library. This can take a
while. Both results are checked against the committed pins and reused locally.
For standalone Cargo builds, [prepare WebRTC first](docs/native-ffi.md#webrtc-for-calls-apple-targets).

To preview the interface without an account or network access:

```sh
bash tool/run.sh -d macos --dart-define=BLOAT_PREVIEW=true
```

Run local headless checks with `bash tool/check.sh --headless`. See the
[development guide](docs/development.md) for detailed setup, app behavior,
integration tests, and the disposable Matrix server.

## Build a desktop beta

On Apple Silicon, select the pinned Xcode and put Flutter, Dart and Nix on
`PATH`. Run `dart tool/package_alpha.dart --dmg` to build a local drag-and-drop
image at `.tools/alpha/Bloat-beta-macos-arm64.dmg`.

On Windows, open Git Bash in this repository and run

```sh
./build_windows_release.sh
```

The script checks for the required tools and lists anything missing. When the
build finishes, it prints where to find the installer
(`bloat-windows-<arch>-setup.exe`) and the ZIP.

On Linux, [build and package the complete Flutter bundle](docs/releases.md#build-and-package-linux)
and distribute the `.tar.gz` file. See [Building releases](docs/releases.md)
for prerequisites, audits and public signing steps.

## Documentation

- [Documentation map](docs/README.md) — all guides and historical records.
- [Building releases](docs/releases.md) — release builds, packaging, signing, and output locations.
- [Architecture](docs/architecture.md) — workspace layout, components, and state ownership.
- [Native builds and ABI](docs/native-ffi.md) — reproducible builds and the Dart/Rust interface.
- [Linux](docs/linux-support.md) and [Windows](docs/windows-support.md) — setup, supported services, and validation limits.
- [Glass and its showcase](packages/glass/README.md) — UI controls, themes, and accessibility.

## License

Bloat's original code is licensed under [MIT](LICENSE). Dependencies and assets
retain their own licenses; see [third-party notices](THIRD_PARTY_NOTICES.txt).
**About Bloat → Licenses** also provides notices and an export of the bundled
MPL-covered source. See [licensing maintenance](docs/development.md#licensing).
