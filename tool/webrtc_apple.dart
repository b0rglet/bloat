/// Builds LiveKit's WebRTC for Bloat's Apple targets from the hash-pinned
/// sources in packages/bloat_matrix/webrtc, with the pinned Xcode.
///
/// Each build is added to the Nix store as a content-addressed path, so the
/// path names the exact bytes. `packages/bloat_matrix/rust/webrtc-libraries.toml`
/// records the expected path per target; the vendored webrtc-sys-build reads
/// it, and a missing path fails the Rust build instead of downloading anything.
///
///   dart tool/webrtc_apple.dart [--update | --verify | --notices] [target...]
///
/// Without a flag, builds the targets whose recorded path is missing and
/// requires the result to match the record. `--update` records new results;
/// `--verify` rebuilds even when the path exists and requires an identical
/// result. Results are kept from garbage collection by roots under
/// .tools/webrtc-roots.
///
/// Each build carries the third-party notices WebRTC's own licence script
/// generated for that target. Their union is kept in
/// licenses/source-assets/livekit-webrtc-LICENSE.md. `--update` rewrites it
/// and its manifest checksum, `--notices` does so from the recorded builds
/// without building. Single-target checks verify the bundled manifest checksum
/// and every notice for the target. Full checks compare the exact union.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../packages/bloat_matrix/tool/apple_webrtc.dart';
import '../packages/bloat_matrix/tool/native_build_error.dart';
import 'lib/tool_runtime.dart';

final package = Directory('${repoRoot.path}/packages/bloat_matrix');
final record = File('${package.path}/rust/webrtc-libraries.toml');
const noticePath = 'licenses/source-assets/livekit-webrtc-LICENSE.md';
const noticeComponent = 'LiveKit WebRTC';
final noticeFile = File('${repoRoot.path}/$noticePath');
final manifestFile = File(
  '${repoRoot.path}/licenses/source-assets/manifest.json',
);

/// Merge the selected targets' notices, WebRTC first and the rest by name.
/// The generator escapes text for HTML. The app shows plain text.
List<String> noticeSections(
  Map<String, String> paths,
  Iterable<String> targets,
) {
  final sections = <String, String>{};
  final heading = RegExp(r'^# (.+)\n```\n', multiLine: true);
  for (final target in targets) {
    final path = paths[target];
    if (path == null) {
      throw ToolFailure('No WebRTC build is recorded for $target.');
    }
    final file = File('$path/LICENSE.md');
    if (!file.existsSync()) {
      throw ToolFailure(
        'Missing WebRTC notices for $target. Run `dart tool/webrtc_apple.dart $target` first.',
      );
    }
    final text = file.readAsStringSync();
    final starts = heading.allMatches(text).toList();
    if (starts.isEmpty ||
        starts.first.start != 0 ||
        starts.first[1] != 'webrtc') {
      throw ToolFailure('Unexpected notice layout in $path/LICENSE.md.');
    }
    for (final (i, match) in starts.indexed) {
      final end = i + 1 < starts.length ? starts[i + 1].start : text.length;
      final body = text.substring(match.end, end).trimRight();
      if (!body.endsWith('```')) {
        throw ToolFailure('Unterminated notice in $path/LICENSE.md.');
      }
      final name = match.group(1)!;
      final notice = body.substring(0, body.length - 3).trimRight();
      if (sections[name] case final seen? when seen != notice) {
        throw ToolFailure('Targets disagree on the $name notice.');
      }
      sections[name] = notice;
    }
  }
  String unescape(String text) => text
      .replaceAll('&quot;', '"')
      .replaceAll('&#x27;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&amp;', '&');
  final names = sections.keys.where((name) => name != 'webrtc').toList()
    ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  return [
    for (final name in ['webrtc', ...names])
      '# $name\n\n${unescape(sections[name]!)}\n',
  ];
}

Map<String, dynamic> webRtcComponent(Map<String, dynamic> manifest) {
  final component = (manifest['components'] as List)
      .cast<Map<String, dynamic>>()
      .where((component) => component['id'] == noticeComponent);
  if (component.length != 1) {
    throw ToolFailure(
      '$noticeComponent is not listed once in ${manifestFile.path}.',
    );
  }
  return component.single;
}

/// Rewrites the notice file and its manifest checksum.
void writeNotices(String text) {
  final manifest =
      jsonDecode(manifestFile.readAsStringSync()) as Map<String, dynamic>;
  webRtcComponent(manifest)['license_sha256'] = sha256
      .convert(utf8.encode(text))
      .toString();
  noticeFile.writeAsStringSync(text);
  manifestFile.writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(manifest)}\n',
  );
}

void checkNotices(
  Map<String, String> paths,
  List<String> targets, {
  required String bundled,
  required String checksum,
}) {
  if (sha256.convert(utf8.encode(bundled)).toString() != checksum) {
    throw const ToolFailure(
      'WebRTC notice checksum does not match the source asset manifest.',
    );
  }
  final sections = noticeSections(paths, targets);
  // Intel and iOS builds can include extra components. Compare complete
  // sections for the selected targets without opening any other store paths.
  final matches = appleTargets.every(targets.contains)
      ? bundled == sections.join('\n')
      : bundled
            .split(RegExp(r'\n(?=# [^\n]+\n\n)'))
            .toSet()
            .containsAll(sections);
  if (!matches) {
    throw const ToolFailure(
      '$noticePath does not match the selected WebRTC builds.',
    );
  }
}

void write(Map<String, String> paths) {
  final lines = [
    '# Source-built LiveKit WebRTC for each Apple target: content-addressed Nix',
    '# store paths, so each names exact bytes. Read by the vendored',
    '# webrtc-sys-build; written by `dart tool/webrtc_apple.dart --update`.',
    '# A missing path fails the build; `dart tool/webrtc_apple.dart` builds it.',
    for (final target in appleTargets)
      if (paths[target] case final path?) '$target = "$path"',
  ];
  record.writeAsStringSync('${lines.join('\n')}\n');
}

const _usage =
    'Usage: dart tool/webrtc_apple.dart [--update | --verify | --notices] [target...]';

Future<void> main(List<String> arguments) => toolMain(() async {
  if (arguments.length == 1 &&
      const ['--help', '-h'].contains(arguments.single)) {
    stdout.writeln(_usage);
    return;
  }
  final flags = arguments.where((a) => a.startsWith('-')).toList();
  final targets = arguments.where((a) => !a.startsWith('-')).toSet().toList();
  if (flags.length > 1 ||
      flags.any(
        (f) => !const ['--update', '--verify', '--notices'].contains(f),
      ) ||
      targets.any((t) => !appleTargets.contains(t)) ||
      (flags.contains('--notices') && targets.isNotEmpty)) {
    throw const ToolFailure(_usage, exitCode: 2);
  }
  final selected = targets.isEmpty ? appleTargets : targets;
  final update = flags.contains('--update');
  final verify = flags.contains('--verify');
  try {
    if (flags.contains('--notices')) {
      writeNotices(
        noticeSections(recordedWebRtc(record), appleTargets).join('\n'),
      );
      stdout.writeln('Wrote $noticePath.');
      return;
    }
    final paths = await prepareAppleWebRtc(
      package,
      selected,
      verify: verify,
      update: update,
    );
    if (update) {
      // Form the full union before modifying the record. A targeted update
      // must never drop notices contributed by other architectures.
      final merged = noticeSections(paths, appleTargets).join('\n');
      writeNotices(merged);
      write(paths);
    } else {
      final manifest =
          jsonDecode(manifestFile.readAsStringSync()) as Map<String, dynamic>;
      checkNotices(
        paths,
        selected,
        bundled: noticeFile.readAsStringSync(),
        checksum: webRtcComponent(manifest)['license_sha256'] as String,
      );
    }
    stdout.writeln('WebRTC and notices checked for ${selected.join(', ')}.');
  } on NativeBuildFailure catch (error) {
    throw ToolFailure(error.message);
  } on FileSystemException catch (error) {
    throw ToolFailure('Could not access ${error.path}: ${error.message}.');
  }
});
