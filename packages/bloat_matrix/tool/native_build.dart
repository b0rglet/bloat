// Source-only use of dnix's Nix build library. No prebuilt fetching or dev
// fallback is included. The output must match the local dnix.lock.
import 'dart:convert';
import 'dart:io';
import 'dart:ffi';

import 'package:crypto/crypto.dart';

class NativeBuildFailure implements Exception {
  const NativeBuildFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

String nativeTarget(String os, String arch) => switch ((os, arch)) {
  ('macos', 'arm64') => 'aarch64-apple-darwin',
  ('macos', 'x64') => 'x86_64-apple-darwin',
  ('linux', 'x64') => 'x86_64-unknown-linux-gnu',
  ('windows', 'x64') => 'x86_64-pc-windows-msvc',
  _ => throw NativeBuildFailure('Unsupported native target: $os/$arch.'),
};
String libraryName(String target) => target.contains('apple')
    ? 'libbloat_core.dylib'
    : target.contains('windows')
    ? 'bloat_core.dll'
    : 'libbloat_core.so';
Map<String, dynamic> readNativeJson(File file) {
  if (!file.existsSync()) {
    throw NativeBuildFailure(
      '${file.uri.pathSegments.last} is missing. Run the package native-lock tool locally.',
    );
  }
  return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
}

String releaseId(Map<String, dynamic> files) {
  final names = files.keys.toList()..sort();
  return sha256
      .convert(
        utf8.encode(names.map((name) => '$name  ${files[name]}\n').join()),
      )
      .toString()
      .substring(0, 12);
}

Iterable<Uri> nativeInputs(Directory root) sync* {
  for (final name in ['dnix.json', 'dnix.lock', 'flake.nix', 'flake.lock']) {
    yield File('${root.path}/$name').uri;
  }
  for (final entity in Directory(
    '${root.path}/rust',
  ).listSync(recursive: false)) {
    if (entity is File) yield entity.uri;
  }
  for (final name in ['src', 'include', 'vendor', 'patches']) {
    final directory = Directory('${root.path}/rust/$name');
    if (!directory.existsSync()) continue;
    for (final entity in directory.listSync(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is File) yield entity.uri;
    }
  }
}

void requirePinnedToolchain() {
  if (Platform.environment['DNIX_ANY_XCODE'] == '1') {
    throw const NativeBuildFailure(
      'DNIX_ANY_XCODE is unsupported: native builds and reference locks require the pinned Xcode.',
    );
  }
}

Future<String> nix(List<String> arguments, Directory root) async {
  final config = [
    'extra-experimental-features = nix-command flakes',
    Platform.environment['NIX_CONFIG'] ?? '',
  ].join('\n');
  final process = await Process.start(
    'nix',
    ['--option', 'builders', '', ...arguments],
    workingDirectory: root.path,
    environment: {'NIX_CONFIG': config},
  );
  final output = StringBuffer();
  await Future.wait([
    process.stdout.transform(utf8.decoder).forEach(output.write),
    process.stderr.forEach(stderr.add),
  ]);
  if (await process.exitCode != 0) {
    throw const NativeBuildFailure(
      'The dnix source build failed. Its diagnostics are above.',
    );
  }
  return output.toString().trim();
}

Future<File> buildSource(
  Directory root,
  String target,
  Directory output,
) async {
  requirePinnedToolchain();
  final config = readNativeJson(File('${root.path}/dnix.json'));
  if (!(config['targets'] as List).contains(target)) {
    throw NativeBuildFailure('dnix.json does not list $target.');
  }
  if (!File('${root.path}/flake.lock').existsSync()) {
    throw const NativeBuildFailure(
      'flake.lock is required for every source build.',
    );
  }
  if (Platform.isWindows ||
      (Platform.isMacOS && Abi.current() == Abi.macosX64)) {
    throw const NativeBuildFailure(
      'dnix source builds require Linux or an Apple Silicon Mac.',
    );
  }
  // Flakes omit untracked files. Fail rather than compile an incomplete crate.
  final sources = nativeInputs(root)
      .map((uri) => uri.toFilePath().substring(root.path.length + 1))
      .where((path) => path != 'dnix.lock');
  final tracked = await Process.run('git', [
    'ls-files',
    '--error-unmatch',
    '--',
    ...sources,
  ], workingDirectory: root.path);
  if (tracked.exitCode != 0) {
    throw const NativeBuildFailure(
      'Native build inputs must be tracked locally by Git so Nix includes them. '
      'Stage the Rust sources, dnix.json, flake.nix and flake.lock locally; no commit or push is needed.',
    );
  }
  final File artifact;
  if (target.contains('apple')) {
    final destination = Directory('${output.path}/apple');
    await nix([
      'develop',
      '${root.path}#apple',
      '--command',
      'dnix-apple-build',
      destination.path,
      target,
    ], root);
    artifact = File('${destination.path}/$target/${libraryName(target)}');
  } else {
    final store = await nix([
      'build',
      '${root.path}#$target',
      '--no-link',
      '--print-out-paths',
    ], root);
    artifact = File('$store/lib/${libraryName(target)}');
  }
  if (!artifact.existsSync()) {
    throw const NativeBuildFailure(
      'dnix did not produce the requested native library.',
    );
  }
  return artifact;
}

Future<File> buildVerified(
  Directory root,
  String target,
  Directory output, {
  bool rebuild = false,
}) async {
  requirePinnedToolchain();
  final lock = readNativeJson(File('${root.path}/dnix.lock'));
  final files = Map<String, dynamic>.from(lock['files'] as Map);
  if (lock['release'] != releaseId(files)) {
    throw const NativeBuildFailure(
      'dnix.lock contains an inconsistent release hash.',
    );
  }
  final key = '$target/${libraryName(target)}',
      expected = files['$target/${libraryName(target)}'];
  if (expected is! String) {
    throw NativeBuildFailure(
      'No verified native hash for $target. Run dart tool/update_native_lock.dart $target in packages/bloat_matrix.',
    );
  }
  // Cache only local source builds. Recheck their bytes on every use and key
  // them by the complete pinned inputs; no remote native artifacts are fetched.
  final inputs = nativeInputs(root).toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  final hashes = <String>[];
  for (final uri in inputs) {
    final file = File.fromUri(uri);
    hashes.add(
      '${uri.path.substring(root.uri.path.length)} ${sha256.convert(await file.readAsBytes())}',
    );
  }
  final sourceId = sha256.convert(utf8.encode(hashes.join('\n'))).toString();
  final cache = Directory(
    '${root.path}/.dart_tool/dnix-source/$target/$sourceId',
  );
  await cache.create(recursive: true);
  final guard = await File('${cache.path}/build.lock')
      .open(mode: FileMode.append);
  final cached = File('${cache.path}/${libraryName(target)}');
  late final List<int> bytes;
  try {
    await guard.lock(FileLock.blockingExclusive);
    final previous = cached.existsSync() ? await cached.readAsBytes() : null;
    if (!rebuild &&
        previous != null &&
        sha256.convert(previous).toString() == expected) {
      bytes = previous;
    } else {
      final built = await buildSource(root, target, output);
      bytes = await built.readAsBytes();
      if (sha256.convert(bytes).toString() != expected) {
        throw NativeBuildFailure(
          'Native reproducibility check failed for $key. Rebuild independently and update dnix.lock deliberately.',
        );
      }
      await cached.writeAsBytes(bytes, flush: true);
    }
  } finally {
    await guard.close();
  }
  final destination = File('${output.path}/verified/${libraryName(target)}');
  await destination.parent.create(recursive: true);
  await destination.writeAsBytes(bytes, flush: true);
  return destination;
}
