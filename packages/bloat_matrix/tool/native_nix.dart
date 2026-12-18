import 'dart:convert';
import 'dart:io';

import 'native_build_error.dart';

const _macNixBin = '/nix/var/nix/profiles/default/bin';

/// macOS builds started by an IDE may not inherit the Nix shell profile.
/// Keep the caller's PATH selection when one is present.
String nixTool(String name) {
  if (!Platform.isMacOS) return name;
  final path = (Platform.environment['PATH'] ?? '').split(':');
  if (path.any((dir) => dir.isNotEmpty && File('$dir/$name').existsSync())) {
    return name;
  }
  return '$_macNixBin/$name';
}

/// Both the WebRTC and Matrix builds use the locked flake and local builders.
Future<String> nix(
  List<String> arguments,
  Directory root, {
  void Function(String)? onLine,
}) async {
  final config = [
    'extra-experimental-features = nix-command flakes',
    Platform.environment['NIX_CONFIG'] ?? '',
  ].join('\n');
  final executable = nixTool('nix');
  final Process process;
  try {
    process = await Process.start(
      executable,
      [
        '--option',
        'builders',
        '',
        arguments.first,
        // --no-write-lock-file alone can still evaluate an unlocked graph.
        '--no-update-lock-file',
        ...arguments.skip(1),
      ],
      workingDirectory: root.path,
      environment: {
        'NIX_CONFIG': config,
        // The WebRTC build itself calls `nix store add`.
        if (executable != 'nix')
          'PATH':
              '${Platform.environment['PATH'] ?? '/usr/bin:/bin'}:$_macNixBin',
      },
    );
  } on ProcessException catch (error) {
    throw NativeBuildFailure(
      'Could not start Nix. Check that nix is on PATH in the shell running '
      'Flutter. ${error.message}',
    );
  }
  final output = StringBuffer();
  final lines = process.stdout.transform(utf8.decoder);
  await Future.wait([
    if (onLine == null)
      lines.forEach(output.write)
    else
      lines.transform(const LineSplitter()).forEach(onLine),
    process.stderr.forEach(stderr.add),
  ]);
  if (await process.exitCode != 0) {
    throw const NativeBuildFailure(
      'The dnix source build failed. Its diagnostics are above.',
    );
  }
  return output.toString().trim();
}
