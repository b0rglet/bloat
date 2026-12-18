import 'dart:io';

import 'native_build_error.dart';
import 'native_nix.dart';

const appleTargets = [
  'aarch64-apple-darwin',
  'x86_64-apple-darwin',
  'aarch64-apple-ios',
  'aarch64-apple-ios-sim',
  'x86_64-apple-ios',
];

/// Each target's Nix store name includes the hash of the entire build.
Map<String, String> recordedWebRtc(File record) {
  if (!record.existsSync()) return {};
  final paths = <String, String>{};
  final entry = RegExp(
    r'^([a-z0-9_-]+)\s*=\s*"(/nix/store/[0-9a-df-np-sv-z]{32}-livekit-webrtc-\1)"$',
  );
  for (final line in record.readAsLinesSync()) {
    final text = line.trim();
    if (text.isEmpty || text.startsWith('#')) continue;
    final match = entry.firstMatch(text);
    if (match == null || paths.containsKey(match[1])) {
      throw NativeBuildFailure(
        'Invalid or duplicate WebRTC pin in ${record.path}.',
      );
    }
    paths[match[1]!] = match[2]!;
  }
  return paths;
}

/// Shared by the native asset hook and the repository's WebRTC maintenance
/// command. Only the latter can explicitly request a pin update.
Future<Map<String, String>> prepareAppleWebRtc(
  Directory package,
  List<String> targets, {
  bool verify = false,
  bool update = false,
}) async {
  final paths = recordedWebRtc(
    File('${package.path}/rust/webrtc-libraries.toml'),
  );
  final roots = Directory('${package.parent.parent.path}/.tools/webrtc-roots');
  for (final target in targets.toSet()) {
    if (!appleTargets.contains(target)) {
      throw NativeBuildFailure('Unsupported Apple WebRTC target: $target.');
    }
    final expected = paths[target];
    if (!update && expected == null) {
      throw NativeBuildFailure(
        'Missing $target in rust/webrtc-libraries.toml.',
      );
    }
    final String path;
    if (expected != null &&
        !update &&
        !verify &&
        Directory(expected).existsSync()) {
      path = expected;
    } else {
      stderr.writeln(
        'Building WebRTC from source for $target. This can take several minutes.',
      );
      String? result;
      await nix(
        [
          'develop',
          '.#webrtc-apple',
          '--command',
          'webrtc-apple-build',
          target,
        ],
        package,
        onLine: (line) {
          if (line.startsWith('$target /nix/store/')) {
            result = line.substring(target.length + 1);
          } else {
            stderr.writeln(line);
          }
        },
      );
      final built = result;
      if (built == null) {
        throw NativeBuildFailure('No WebRTC result for $target.');
      }
      if (!update && built != expected) {
        throw NativeBuildFailure(
          '$target built $built, but $expected is recorded.',
        );
      }
      path = built;
      paths[target] = path;
    }
    if (!File('$path/lib/libwebrtc.a').existsSync()) {
      throw NativeBuildFailure('WebRTC library missing from $path.');
    }
    final link = Link('${roots.path}/$target');
    if (link.existsSync() && link.targetSync() == path) continue;
    await roots.create(recursive: true);
    final ProcessResult keep;
    try {
      keep = await Process.run(nixTool('nix-store'), [
        '--option',
        'substitute',
        'false',
        '--add-root',
        link.path,
        '--indirect',
        '--realise',
        path,
      ]);
    } on ProcessException catch (error) {
      throw NativeBuildFailure(
        'Could not start nix-store to keep the WebRTC build. Check that '
        'Nix is on PATH. ${error.message}',
      );
    }
    if (keep.exitCode != 0) {
      throw NativeBuildFailure('Could not keep $path: ${keep.stderr}');
    }
  }
  return paths;
}
