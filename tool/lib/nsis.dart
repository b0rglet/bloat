// Pinned NSIS for the Windows setup. makensis and its Windows stubs come from
// the nixpkgs revision that dnix locks in packages/bloat_matrix/flake.lock, so
// every host compiles with the same hash-checked NSIS release. Nothing is taken
// from PATH or downloaded outside Nix. Windows hosts run it through WSL2.
import 'dart:convert';
import 'dart:io';

import 'package:yaml/yaml.dart';

class NsisFailure implements Exception {
  const NsisFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The WSL distribution selected for Nix builds by the workspace pubspec's
/// `hooks.user_defines.bloat_matrix.wsl_distribution`, or null for WSL's
/// default distribution.
String? workspaceWslDistribution(Directory root) {
  final pubspec =
      loadYaml(File('${root.path}/pubspec.yaml').readAsStringSync()) as Map;
  final value = (pubspec['hooks'] as Map?)?['user_defines'] as Map?;
  final setting = (value?['bloat_matrix'] as Map?)?['wsl_distribution'];
  if (setting == null) return null;
  if (setting is! String ||
      setting.trim().isEmpty ||
      setting.contains('\u0000')) {
    throw const NsisFailure(
      'Invalid bloat_matrix wsl_distribution hook setting.',
    );
  }
  return setting.trim();
}

/// The nixpkgs flake reference locked through the dnix input of [flakeLock].
String pinnedNixpkgs(Map<String, dynamic> flakeLock) {
  try {
    final nodes = flakeLock['nodes'] as Map;
    final root = flakeLock['root'] as String;
    String input(String node, String name) {
      final value = ((nodes[node] as Map)['inputs'] as Map)[name];
      if (value is String) return value;
      // A `follows` input is a path of input names from the root node.
      var current = root;
      for (final part in value as List) {
        current = input(current, part as String);
      }
      return current;
    }

    final locked =
        (nodes[input(input(root, 'dnix'), 'nixpkgs')] as Map)['locked'] as Map;
    final rev = locked['rev'], narHash = locked['narHash'];
    if (locked['type'] != 'github' ||
        locked['owner'] != 'NixOS' ||
        locked['repo'] != 'nixpkgs' ||
        rev is! String ||
        !RegExp(r'^[0-9a-f]{40}$').hasMatch(rev) ||
        narHash is! String ||
        !RegExp(r'^sha256-[A-Za-z0-9+/]{43}=$').hasMatch(narHash)) {
      throw const NsisFailure('');
    }
    return 'github:NixOS/nixpkgs/$rev?narHash=${Uri.encodeQueryComponent(narHash)}';
  } on Object {
    throw const NsisFailure(
      'packages/bloat_matrix/flake.lock does not pin nixpkgs through dnix.',
    );
  }
}

/// Compiles tool/windows/bloat.nsi after the caller has staged its inputs.
abstract interface class WindowsInstallerCompiler {
  /// Runs makensis on `bloat.nsi` in [stage] with [defines]. Returns the
  /// compiler identity recorded in the package manifest.
  Future<Map<String, Object>> compile(
    Directory stage,
    Map<String, String> defines,
  );
}

typedef NsisProcessRunner = Future<({int exitCode, String stdout})> Function(
  String executable,
  List<String> arguments,
);

class PinnedNsisCompiler implements WindowsInstallerCompiler {
  PinnedNsisCompiler({
    required this.nixpkgs,
    this.wslDistribution,
    bool? windows,
    NsisProcessRunner? run,
  }) : windows = windows ?? Platform.isWindows,
       run = run ?? _run {
    final distribution = wslDistribution;
    if (distribution != null &&
        (distribution.trim().isEmpty || distribution.contains('\u0000'))) {
      throw const NsisFailure('Choose a non-empty WSL distribution name.');
    }
  }

  final String nixpkgs;
  final String? wslDistribution;
  final bool windows;
  final NsisProcessRunner run;

  /// Command line for one compilation. All paths and settings are positional
  /// arguments; none is interpolated into shell text.
  List<String> command(Directory stage, Map<String, String> defines) {
    for (final MapEntry(:key, :value) in defines.entries) {
      if (!RegExp(r'^BLOAT_[A-Z_]+$').hasMatch(key) ||
          !RegExp(r'^[A-Za-z0-9._+-]+$').hasMatch(value)) {
        throw const NsisFailure('Invalid NSIS compile setting.');
      }
    }
    return [
      if (windows) ...[
        'wsl.exe',
        if (wslDistribution != null) ...['--distribution', wslDistribution!],
        '--cd',
        '/',
        '--exec',
      ],
      '/bin/sh',
      '-c',
      nsisScript,
      'bloat-nsis',
      windows ? 'wsl' : 'native',
      nixpkgs,
      stage.absolute.path,
      for (final MapEntry(:key, :value) in defines.entries) '-D$key=$value',
    ];
  }

  @override
  Future<Map<String, Object>> compile(
    Directory stage,
    Map<String, String> defines,
  ) async {
    final command = this.command(stage, defines);
    final ({int exitCode, String stdout}) result;
    try {
      result = await run(command.first, command.sublist(1));
    } on ProcessException {
      throw NsisFailure(
        windows
            ? 'Windows installers need WSL2 with Nix. Could not start wsl.exe.'
            : 'Windows installers need /bin/sh and Nix.',
      );
    }
    if (result.exitCode != 0) {
      throw NsisFailure(
        'The pinned NSIS compiler failed (exit ${result.exitCode}); its diagnostics are above.',
      );
    }
    final identity = RegExp(
      r'^bloat-nsis (v[0-9][0-9A-Za-z.-]*) (/nix/store/[0-9a-z]{32}-nsis-[^\s/]+)$',
      multiLine: true,
    ).allMatches(result.stdout).toList();
    if (identity.length != 1) {
      throw const NsisFailure('The NSIS compiler did not report its identity.');
    }
    return {
      'version': identity.single.group(1)!,
      'store_path': identity.single.group(2)!,
      'nixpkgs': nixpkgs,
    };
  }
}

Future<({int exitCode, String stdout})> _run(
  String executable,
  List<String> arguments,
) async {
  final process = await Process.start(
    executable,
    arguments,
    environment: const {'WSL_UTF8': '1'},
  );
  final output = StringBuffer();
  await Future.wait([
    process.stdout.transform(utf8.decoder).forEach(output.write),
    process.stderr.forEach(stderr.add),
  ]);
  return (exitCode: await process.exitCode, stdout: output.toString());
}

// $1 wsl|native, $2 locked nixpkgs flake, $3 stage directory, then -D settings.
// makensis output goes to stderr; stdout carries only the identity line.
const nsisScript = r'''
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
if ! command -v nix >/dev/null 2>&1; then
  echo 'Bloat: install Nix to build the Windows setup.' >&2
  exit 127
fi
mode=$1
flake=$2
stage=$3
shift 3
if [ "$mode" = wsl ]; then
  if ! command -v wslpath >/dev/null 2>&1; then
    echo 'Bloat: build the Windows setup in a WSL2 distribution.' >&2
    exit 127
  fi
  stage=$(wslpath -a -u "$stage")
fi
if [ "$(uname -s)" = Linux ]; then
  # Unicode installers need a UTF-8 locale; nixpkgs wraps makensis on macOS.
  LC_ALL=C.UTF-8
  export LC_ALL
fi
store=$(nix --option builders '' --extra-experimental-features 'nix-command flakes' \
  build "$flake#nsis" --no-link --print-out-paths)
case $store in
  /nix/store/*-nsis-*) ;;
  *) store='' ;;
esac
if [ -z "$store" ] || [ "$(printf '%s' "$store" | wc -l)" -ne 0 ]; then
  echo 'Bloat: Nix did not produce one NSIS package.' >&2
  exit 1
fi
makensis="$store/bin/makensis"
printf 'bloat-nsis %s %s\n' "$("$makensis" -VERSION)" "$store"
cd "$stage"
# Ignore host configuration and treat every NSIS warning as an error.
"$makensis" -NOCONFIG -INPUTCHARSET UTF8 -WX -V2 "$@" bloat.nsi >&2
''';
