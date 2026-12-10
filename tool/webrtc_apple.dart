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
/// without building, and every other run requires it to match.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'lib/tool_runtime.dart';

const appleTargets = [
  'aarch64-apple-darwin',
  'x86_64-apple-darwin',
  'aarch64-apple-ios',
  'aarch64-apple-ios-sim',
  'x86_64-apple-ios',
];

final package = Directory('${repoRoot.path}/packages/bloat_matrix');
final record = File('${package.path}/rust/webrtc-libraries.toml');
const noticePath = 'licenses/source-assets/livekit-webrtc-LICENSE.md';
const noticeComponent = 'LiveKit WebRTC';
final noticeFile = File('${repoRoot.path}/$noticePath');
final manifestFile = File('${repoRoot.path}/licenses/source-assets/manifest.json');

/// Merges every recorded target's notices: WebRTC's own first, then the rest
/// by name. The generator escapes text for HTML; the app shows plain text.
String notices(Map<String, String> paths) {
  final sections = <String, String>{};
  final heading = RegExp(r'^# (.+)\n```\n', multiLine: true);
  for (final target in appleTargets) {
    final path = paths[target];
    if (path == null) throw ToolFailure('No WebRTC build is recorded for $target.');
    final text = File('$path/LICENSE.md').readAsStringSync();
    final starts = heading.allMatches(text).toList();
    if (starts.isEmpty || starts.first.start != 0) {
      throw ToolFailure('Unexpected notice layout in $path/LICENSE.md.');
    }
    for (final (i, match) in starts.indexed) {
      final end = i + 1 < starts.length ? starts[i + 1].start : text.length;
      final body = text.substring(match.end, end).trimRight();
      if (!body.endsWith('```')) throw ToolFailure('Unterminated notice in $path/LICENSE.md.');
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
    for (final name in ['webrtc', ...names]) '# $name\n\n${unescape(sections[name]!)}\n',
  ].join('\n');
}

/// Rewrites the notice file and its manifest checksum.
void writeNotices(String text) {
  noticeFile.writeAsStringSync(text);
  final manifest = jsonDecode(manifestFile.readAsStringSync()) as Map<String, dynamic>;
  final component = (manifest['components'] as List).cast<Map<String, dynamic>>().where(
    (component) => component['id'] == noticeComponent,
  );
  if (component.length != 1) {
    throw ToolFailure('$noticeComponent is not listed once in ${manifestFile.path}.');
  }
  component.single['license_sha256'] = sha256.convert(utf8.encode(text)).toString();
  manifestFile.writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(manifest)}\n');
}

void checkNotices(Map<String, String> paths) {
  if (!noticeFile.existsSync() || noticeFile.readAsStringSync() != notices(paths)) {
    throw ToolFailure(
      '$noticePath does not match the recorded WebRTC builds; '
      'run `dart tool/webrtc_apple.dart --update`.',
    );
  }
}

Map<String, String> recorded() {
  if (!record.existsSync()) return {};
  final result = <String, String>{};
  final line = RegExp(r'^([a-z0-9_-]+) = "(/nix/store/[^"]+)"$');
  for (final text in record.readAsLinesSync()) {
    final match = line.firstMatch(text.trim());
    if (match != null) result[match.group(1)!] = match.group(2)!;
  }
  return result;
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

Future<Map<String, String>> build(List<String> targets) async {
  final process = await Process.start(
    'nix',
    [
      '--extra-experimental-features',
      'nix-command flakes',
      'develop',
      '.#webrtc-apple',
      '--command',
      'webrtc-apple-build',
      ...targets,
    ],
    workingDirectory: package.path,
    environment: {
      ...Platform.environment,
      'DEVELOPER_DIR': '/Applications/Xcode.app/Contents/Developer',
    },
  );
  final results = <String, String>{};
  final outputs = [
    process.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
      stdout.writeln(line);
      final parts = line.split(' ');
      if (parts.length == 2 && appleTargets.contains(parts[0]) && parts[1].startsWith('/nix/store/')) {
        results[parts[0]] = parts[1];
      }
    }).asFuture<void>(),
    process.stderr.listen(stderr.add).asFuture<void>(),
  ];
  final code = await process.exitCode;
  await Future.wait(outputs);
  if (code != 0) throw ToolFailure('The WebRTC build failed (exit $code).');
  for (final target in targets) {
    if (!results.containsKey(target)) throw ToolFailure('No WebRTC result for $target.');
  }
  return results;
}

Future<void> root(String target, String path) async {
  final roots = Directory('${repoRoot.path}/.tools/webrtc-roots')..createSync(recursive: true);
  final result = await Process.run('nix-store', [
    '--add-root',
    '${roots.path}/$target',
    '--indirect',
    '--realise',
    path,
  ]);
  if (result.exitCode != 0) throw ToolFailure('Could not keep $path: ${result.stderr}');
}

Future<void> main(List<String> arguments) async {
  final update = arguments.contains('--update');
  final verify = arguments.contains('--verify');
  final onlyNotices = arguments.contains('--notices');
  if ([update, verify, onlyNotices].where((flag) => flag).length > 1) {
    throw const ToolFailure('Use one of --update, --verify and --notices.');
  }
  final targets = arguments.where((a) => !a.startsWith('--')).toList();
  for (final target in targets) {
    if (!appleTargets.contains(target)) throw ToolFailure('$target is not an Apple target.');
  }
  final selected = targets.isEmpty ? appleTargets : targets;
  final expected = recorded();
  if (onlyNotices) {
    writeNotices(notices(expected));
    stdout.writeln('Wrote $noticePath.');
    return;
  }
  final pending = [
    for (final target in selected)
      if (update ||
          verify ||
          expected[target] == null ||
          !Directory(expected[target]!).existsSync())
        target,
  ];
  if (pending.isEmpty) {
    checkNotices(expected);
    stdout.writeln('Every recorded WebRTC build is present, with its notices.');
    return;
  }
  final built = await build(pending);
  final next = {...expected};
  for (final MapEntry(key: target, value: path) in built.entries) {
    final want = expected[target];
    if (!update && want != path) {
      throw ToolFailure('$target built $path, but $want is recorded.');
    }
    await root(target, path);
    next[target] = path;
    stdout.writeln('$target: ${verify ? 'reproduced' : 'kept'} $path');
  }
  if (update) {
    write(next);
    // Notices follow the record, so a partial update merges every target.
    if (appleTargets.every(next.containsKey)) {
      writeNotices(notices(next));
    } else {
      stdout.writeln('Notices wait until every Apple target is recorded.');
    }
  } else {
    checkNotices(next);
  }
}
