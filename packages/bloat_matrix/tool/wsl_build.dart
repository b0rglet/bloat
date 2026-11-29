// WSL handoff adapted from cypherstack/dnix at
// 2fd2ed73b9037fe11436f2cde832d7e28d672fa9 (MIT; see dnix-LICENSE).
// Bloat passes a tracked-source snapshot so Windows worktree Git paths never
// enter WSL. Remote builders, unlocked flakes and hash bypasses stay disabled.
import 'dart:io';

import 'native_build_error.dart';

typedef WslCommandRunner = Future<int> Function(
  String executable,
  List<String> arguments,
);

/// Targets a WSL2 x86_64 Linux distribution builds, with the library each
/// leaves in its Nix output. dnix builds Android from the pinned NDK in the
/// same sandbox; Apple targets need a Mac.
const wslTargets = {
  'x86_64-pc-windows-msvc': 'bloat_core.dll',
  'aarch64-pc-windows-msvc': 'bloat_core.dll',
  'aarch64-linux-android': 'libbloat_core.so',
  'x86_64-linux-android': 'libbloat_core.so',
};

String? wslDistribution(Object? value) {
  if (value == null) return null;
  if (value is! String || value.trim().isEmpty || value.contains('\u0000')) {
    throw const NativeBuildFailure(
      'wsl_distribution must be a non-empty distribution name.',
    );
  }
  return value.trim();
}

/// Builds [target] in WSL and copies its library to [destination]. With
/// [symbols], it also copies the unstripped library an Android output keeps
/// in symbols/, and fails if the output has none.
Future<File> buildWithWsl({
  required Directory source,
  required String target,
  required File destination,
  required bool rebuild,
  Object? distribution,
  File? symbols,
  WslCommandRunner runCommand = _runCommand,
}) async {
  final library = wslTargets[target];
  if (library == null) {
    throw const NativeBuildFailure(
      'The Windows build host supports Windows and Android x64 and ARM64 '
      'targets only.',
    );
  }
  final selected = wslDistribution(distribution);
  if (await destination.exists() || (await symbols?.exists() ?? false)) {
    throw const NativeBuildFailure('WSL requires a fresh build output path.');
  }
  await destination.parent.create(recursive: true);
  await symbols?.parent.create(recursive: true);
  final arguments = [
    if (selected != null) ...['--distribution', selected],
    '--cd',
    '/',
    '--exec',
    '/bin/sh',
    '-c',
    wslBuildScript,
    'bloat-wsl',
    source.absolute.path,
    destination.absolute.path,
    target,
    rebuild ? 'rebuild' : 'build',
    library,
    if (symbols != null) symbols.absolute.path,
  ];
  final int code;
  try {
    code = await runCommand('wsl.exe', arguments);
  } on ProcessException {
    throw const NativeBuildFailure(
      'Windows source builds need WSL2 and Nix in a Linux distribution. '
      'Could not start wsl.exe.',
    );
  }
  if (code != 0) {
    throw NativeBuildFailure(
      'The WSL source build failed (exit $code). Check WSL2 and Nix in '
      '${selected ?? 'the default distribution'}; diagnostics are above. '
      'Select a distribution with the bloat_matrix wsl_distribution hook setting.',
    );
  }
  for (final file in [destination, ?symbols]) {
    if (!await file.exists() || await file.length() == 0) {
      throw const NativeBuildFailure(
        'WSL did not produce the requested library.',
      );
    }
  }
  // The caller must compare these bytes with dnix.lock before bundling them.
  return destination;
}

Future<int> _runCommand(String executable, List<String> arguments) async {
  final process = await Process.start(
    executable,
    arguments,
    environment: const {'WSL_UTF8': '1'},
  );
  await Future.wait([
    process.stdout.forEach(stderr.add),
    process.stderr.forEach(stderr.add),
  ]);
  return process.exitCode;
}

// Positional arguments carry all paths and settings. Never interpolate a
// Windows path, distribution name or package source into executable shell text.
const wslBuildScript = r'''
set -eu
if ! command -v nix >/dev/null 2>&1; then
  for profile in "$HOME/.nix-profile/bin" /nix/var/nix/profiles/default/bin /run/current-system/sw/bin; do
    if [ -x "$profile/nix" ]; then
      PATH="$profile:$PATH"
      export PATH
      break
    fi
  done
fi
if ! command -v nix >/dev/null 2>&1 || ! command -v wslpath >/dev/null 2>&1; then
  echo 'Bloat: install Nix in the selected WSL2 distribution.' >&2
  exit 127
fi
source=$(wslpath -a -u "$1")
destination=$(wslpath -a -u "$2")
workspace=$(mktemp -d "${TMPDIR:-/tmp}/bloat-native.XXXXXX")
temporary=''
cleanup() {
  if [ -n "$temporary" ]; then rm -f -- "$temporary"; fi
  rm -rf -- "$workspace"
}
trap cleanup 0
# Copy only the checked native snapshot; no .git file or external worktree
# paths reach Nix. Restore Git modes independently of NTFS mount options.
cp -R -- "$source/." "$workspace"
cd "$workspace"
find . -type d -exec chmod 755 {} +
find . -type f -exec chmod 644 {} +
while IFS= read -r file; do
  chmod 755 "./$file"
done < .bloat-executables
rm -- .bloat-executables
build() {
  nix --option builders '' --extra-experimental-features 'nix-command flakes' \
    build "path:.#$3" --no-update-lock-file --no-link --print-out-paths
}
store=$(build "$@")
if [ "$4" = rebuild ]; then
  nix --option builders '' --extra-experimental-features 'nix-command flakes' \
    build "path:.#$3" --no-update-lock-file --no-link --rebuild
fi
copy() {
  temporary=$(mktemp "$2.pending-XXXXXX")
  cat -- "$1" > "$temporary"
  mv -f -- "$temporary" "$2"
  temporary=''
}
# Android outputs keep the unstripped library beside the stripped one.
if [ "$#" -ge 6 ]; then
  copy "$store/symbols/$5" "$(wslpath -a -u "$6")"
fi
copy "$store/lib/$5" "$destination"
''';
