// Source-only use of dnix's Nix build library. No prebuilt fetching or dev
// fallback is included. The output must match the local dnix.lock.
import 'dart:convert';
import 'dart:io';
import 'dart:ffi';

import 'package:crypto/crypto.dart';

import 'native_build_error.dart';
import 'wsl_build.dart';

export 'native_build_error.dart';

typedef NativeSourceBuilder = Future<File> Function(
  Directory root,
  String target,
  Directory output, {
  bool rebuild,
  Object? wslDistributionName,
});

String nativeTarget(String os, String arch, {String? iosSdk}) => switch ((
  os,
  arch,
)) {
  ('ios', 'arm64') when iosSdk == 'iphoneos' => 'aarch64-apple-ios',
  ('ios', 'arm64') when iosSdk == 'iphonesimulator' => 'aarch64-apple-ios-sim',
  ('ios', 'x64') when iosSdk == 'iphonesimulator' => 'x86_64-apple-ios',
  ('macos', 'arm64') => 'aarch64-apple-darwin',
  ('macos', 'x64') => 'x86_64-apple-darwin',
  ('linux', 'x64') => 'x86_64-unknown-linux-gnu',
  ('linux', 'arm64') => 'aarch64-unknown-linux-gnu',
  ('windows', 'x64') => 'x86_64-pc-windows-msvc',
  ('windows', 'arm64') => 'aarch64-pc-windows-msvc',
  // The C ABI is 64-bit only, so 32-bit Android ABIs stay unsupported.
  ('android', 'arm64') => 'aarch64-linux-android',
  ('android', 'x64') => 'x86_64-linux-android',
  _ => throw NativeBuildFailure('Unsupported native target: $os/$arch.'),
};

/// Android libraries link against the NDK at dnix.json's `floors.android` API
/// level. An application with a lower minSdkVersion could load one on a device
/// that lacks a symbol it uses, so such a build is refused.
void requireAndroidApi(Directory root, int api) {
  final floors = readNativeJson(File('${root.path}/dnix.json'))['floors'];
  final floor = floors is Map ? floors['android'] : null;
  if (floor is! int) {
    throw const NativeBuildFailure(
      'dnix.json must set floors.android for Android targets.',
    );
  }
  if (api < floor) {
    throw NativeBuildFailure(
      'Bloat native libraries support Android API $floor and later; this '
      "build targets API $api. Raise the application's minSdkVersion.",
    );
  }
}

String libraryName(String target) => target.contains('apple')
    ? 'libbloat_core.dylib'
    : target.contains('windows')
    ? 'bloat_core.dll'
    : 'libbloat_core.so';

/// The flake strips each Android library before it is hashed, so the locked
/// bytes are the ones an APK ships, and keeps the unstripped library, whose
/// allocated sections are the same, under symbols/ for symbolizing crashes.
/// dnix.lock records both.
bool hasSymbols(String target) => target.endsWith('-linux-android');

String symbolsKey(String target) => '$target/symbols/${libraryName(target)}';

/// Where a build that left its library in lib/ left the unstripped copy.
File symbolsBeside(File library) => File(
  '${library.parent.parent.path}/symbols/${library.uri.pathSegments.last}',
);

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

// Finder, Explorer, Vim, Emacs, Kate, JetBrains, Visual Studio and direnv
// files. Emacs keeps #name# auto-saves and a .#name lock link while a buffer
// has unsaved changes, and Kate keeps .name.kate-swp.
bool _localFile(String name) {
  final lower = name.toLowerCase();
  return const {
        '.ds_store',
        'thumbs.db',
        'desktop.ini',
        '.idea',
        '.vs',
        '.direnv',
      }.contains(lower) ||
      name.startsWith('._') ||
      name.startsWith('.#') ||
      (name.length > 1 && name.startsWith('#') && name.endsWith('#')) ||
      name.endsWith('~') ||
      ['.swp', '.swo', '.swn', '.kate-swp'].any(lower.endsWith);
}

Iterable<Uri> nativeInputs(Directory root) sync* {
  void rejectLink(String path) {
    if (FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const NativeBuildFailure(
        'Native source symlinks need explicit snapshot support; refusing to omit them.',
      );
    }
  }

  for (final name in ['dnix.json', 'dnix.lock', 'flake.nix', 'flake.lock']) {
    rejectLink('${root.path}/$name');
    yield File('${root.path}/$name').uri;
  }
  // Match dnix's Rust workspace filter, including resources and .cargo files.
  // Only the workspace's own target directory and Git metadata are excluded,
  // and local OS and editor files, which .gitignore keeps out of the flake.
  // Any other untracked file still fails [trackedNativeInputs].
  Iterable<Uri> scan(Directory directory, {bool workspace = false}) sync* {
    rejectLink(directory.path);
    for (final entity in directory.listSync(followLinks: false)) {
      final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (name == '.git' || (workspace && name == 'target')) continue;
      if (_localFile(name)) continue;
      if (entity is Link) rejectLink(entity.path);
      if (entity is File) yield entity.uri;
      if (entity is Directory) yield* scan(entity);
    }
  }

  yield* scan(Directory('${root.path}/rust'), workspace: true);
}

String nativeRelativePath(Directory root, Uri file) {
  final base = root.absolute.uri.normalizePath();
  file = file.normalizePath();
  final prefix = base.pathSegments.where((s) => s.isNotEmpty).toList();
  final segments = file.pathSegments.where((s) => s.isNotEmpty).toList();
  if (base.scheme != file.scheme ||
      base.authority != file.authority ||
      segments.length <= prefix.length ||
      !Iterable.generate(
        prefix.length,
        (i) => prefix[i] == segments[i],
      ).every((same) => same)) {
    throw const NativeBuildFailure('Native input is outside the package.');
  }
  return segments.skip(prefix.length).join('/');
}

/// One Git query avoids Windows' command-line length limit. Read the working
/// bytes, including staged and unstaged edits, but require every input tracked.
Future<Map<String, int>> trackedNativeInputs(Directory root) async {
  final tracked = await Process.run(
    'git',
    ['ls-files', '--stage', '-z', '--', '.'],
    workingDirectory: root.path,
    stdoutEncoding: utf8,
  );
  if (tracked.exitCode != 0) {
    throw const NativeBuildFailure('Could not inspect tracked native sources.');
  }
  final modes = <String, int>{};
  for (final entry in (tracked.stdout as String).split('\u0000')) {
    if (entry.isEmpty) continue;
    final separator = entry.indexOf('\t');
    final metadata = entry.substring(0, separator).split(' ');
    if (metadata[2] == '0') {
      modes[entry.substring(separator + 1)] = int.parse(metadata[0], radix: 8);
    }
  }
  final result = <String, int>{};
  for (final input in nativeInputs(root)) {
    final name = nativeRelativePath(root, input);
    // The initial reference lock does not exist until its first build finishes.
    if (name == 'dnix.lock') continue;
    final mode = modes[name];
    if (mode != 0x81a4 && mode != 0x81ed) {
      // git add refuses an ignored file unless it is forced.
      final check = mode == null
          ? await Process.run('git', [
              'check-ignore',
              '-q',
              '--',
              name,
            ], workingDirectory: root.path)
          : null;
      final ignored = check?.exitCode == 0;
      throw NativeBuildFailure(
        ignored
            ? 'Native build input "$name" is ignored by Git, so Nix cannot see it. '
                  'Remove it, or add it with git add -f if the native build needs it.'
            : 'Native build input "$name" must be a tracked regular file without merge conflicts. '
                  'Stage native sources and flake files locally so Nix includes them; no push is needed.',
      );
    }
    if (name.contains('\n') ||
        name.contains('\r') ||
        FileSystemEntity.typeSync(
              File.fromUri(input).path,
              followLinks: false,
            ) !=
            FileSystemEntityType.file) {
      throw const NativeBuildFailure(
        'Unsupported native source path or symlink.',
      );
    }
    result[name] = mode! & 0x1ff;
  }
  return result;
}

/// A Git-independent snapshot for WSL, without app files, .git pointers or
/// build products. File contents come from this checkout, modes from its index.
Future<void> writeNativeSourceSnapshot(Directory root, Directory output) async {
  final files = await trackedNativeInputs(root);
  if (await output.exists() && await output.list().isEmpty == false) {
    throw const NativeBuildFailure('Native source snapshot must be empty.');
  }
  await output.create(recursive: true);
  final executable = <String>[];
  for (final entry in files.entries) {
    final relative = Uri(pathSegments: entry.key.split('/'));
    final destination = File.fromUri(output.uri.resolveUri(relative));
    await destination.parent.create(recursive: true);
    await File.fromUri(root.uri.resolveUri(relative)).copy(destination.path);
    if (entry.value == 0x1ed) executable.add(entry.key);
  }
  executable.sort();
  await File('${output.path}/.bloat-executables').writeAsString(
    executable.isEmpty ? '' : '${executable.join('\n')}\n',
    flush: true,
  );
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
    [
      '--option',
      'builders',
      '',
      arguments.first,
      // Nix can evaluate an unlocked graph in memory when --no-write-lock-file is also set.
      '--no-update-lock-file',
      ...arguments.skip(1),
    ],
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
  Directory output, {
  bool rebuild = false,
  Object? wslDistributionName,
}) async {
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
  if (Platform.isMacOS && Abi.current() == Abi.macosX64) {
    throw const NativeBuildFailure(
      'dnix source builds require Linux, an Apple Silicon Mac, or Windows with WSL2.',
    );
  }
  // Flakes omit untracked files. Fail rather than compile an incomplete crate.
  await trackedNativeInputs(root);
  final File artifact;
  if (Platform.isWindows) {
    artifact = await buildSnapshotWithWsl(
      root,
      target,
      rebuild: rebuild,
      wslDistributionName: wslDistributionName,
    );
  } else if (target.contains('apple')) {
    final destination = Directory('${output.path}/apple');
    await nix([
      'develop',
      '.#apple',
      '--command',
      'dnix-apple-build',
      destination.path,
      target,
    ], root);
    artifact = File('${destination.path}/$target/${libraryName(target)}');
  } else {
    final arguments = ['build', '.#$target', '--no-link', '--print-out-paths'];
    final store = await nix(arguments, root);
    if (rebuild) await nix([...arguments, '--rebuild'], root);
    artifact = File('$store/lib/${libraryName(target)}');
  }
  if (!artifact.existsSync() ||
      (hasSymbols(target) && !symbolsBeside(artifact).existsSync())) {
    await releaseSourceBuild(artifact);
    throw const NativeBuildFailure(
      'dnix did not produce the requested native library.',
    );
  }
  return artifact;
}

typedef WslBuilder = Future<File> Function({
  required Directory source,
  required String target,
  required File destination,
  required bool rebuild,
  Object? distribution,
  File? symbols,
});

// Windows attempt directories that still hold a built library, by library path.
final _wslAttempts = <String, Directory>{};

/// The Windows half of [buildSource]: WSL builds a snapshot of the tracked
/// sources in a private directory under the system temporary directory. A
/// long checkout builds through a subst drive, which WSL cannot see, so that
/// directory is never in the checkout or the hook output. A failed build
/// removes it. A successful one keeps only the library in lib/, and an Android
/// build its unstripped copy in symbols/, until the caller has read them and
/// calls [releaseSourceBuild]; each library is about 90 MB.
Future<File> buildSnapshotWithWsl(
  Directory root,
  String target, {
  bool rebuild = false,
  Object? wslDistributionName,
  WslBuilder build = buildWithWsl,
}) async {
  // Resolved, because TEMP can name a folder by its 8.3 short name.
  final temporary = Directory(Directory.systemTemp.resolveSymbolicLinksSync());
  final attempt = await temporary.createTemp('bloat-wsl-');
  final snapshot = Directory('${attempt.path}/source');
  var kept = false;
  try {
    await writeNativeSourceSnapshot(root, snapshot);
    final library = File('${attempt.path}/lib/${libraryName(target)}');
    final artifact = await build(
      source: snapshot,
      target: target,
      destination: library,
      rebuild: rebuild,
      distribution: wslDistributionName,
      symbols: hasSymbols(target) ? symbolsBeside(library) : null,
    );
    if (await snapshot.exists()) await snapshot.delete(recursive: true);
    _wslAttempts[artifact.absolute.path] = attempt;
    kept = true;
    return artifact;
  } finally {
    if (!kept) await _discardAttempt(attempt);
  }
}

/// Removes the private directory of a Windows source build once its library
/// has been read. Other hosts return a Nix store path or the reusable Apple
/// build directory, which this leaves alone.
Future<void> releaseSourceBuild(File artifact) async {
  final attempt = _wslAttempts.remove(artifact.absolute.path);
  if (attempt != null) await _discardAttempt(attempt);
}

// Cleanup must not replace a build failure or fail a verified build. A scanner
// can hold a new DLL briefly, so retry before leaving the directory behind.
Future<void> _discardAttempt(Directory attempt) async {
  for (var remaining = 5; ; remaining--) {
    try {
      if (await attempt.exists()) await attempt.delete(recursive: true);
      return;
    } on FileSystemException {
      if (remaining == 0) {
        stderr.writeln(
          'Could not remove the native build directory ${attempt.path}.',
        );
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }
}

/// The checked library that [buildVerified] keeps in [entry], a
/// `.dart_tool/dnix-source/<target>/<source id>` directory. The macOS bundle
/// audit reads it from there too.
File cachedSourceLibrary(Directory entry, String target) =>
    File('${entry.path}/lib/${libraryName(target)}');

/// Builds [target] from source, or reuses a checked local build, and copies the
/// library into output/verified/target/ once its hash matches dnix.lock. An
/// Android source build must also reproduce the locked unstripped library;
/// with [symbols] that copy goes to verified/target/symbols/ as well.
Future<File> buildVerified(
  Directory root,
  String target,
  Directory output, {
  bool rebuild = false,
  bool symbols = false,
  Object? wslDistributionName,
  NativeSourceBuilder sourceBuilder = buildSource,
}) async {
  requirePinnedToolchain();
  final lock = readNativeJson(File('${root.path}/dnix.lock'));
  final files = Map<String, dynamic>.from(lock['files'] as Map);
  if (lock['release'] != releaseId(files)) {
    throw const NativeBuildFailure(
      'dnix.lock contains an inconsistent release hash.',
    );
  }
  final key = '$target/${libraryName(target)}', expected = files[key];
  final expectedSymbols = hasSymbols(target) ? files[symbolsKey(target)] : '';
  if (expected is! String || expectedSymbols is! String) {
    throw NativeBuildFailure(
      'No verified native hash for $target. Run dart tool/update_native_lock.dart $target in packages/bloat_matrix.',
    );
  }
  // Cache only local source builds. Recheck their bytes on every use and key
  // them by the complete pinned inputs; no remote native artifacts are fetched.
  final inputs = nativeInputs(root).toList()
    ..sort(
      (a, b) =>
          nativeRelativePath(root, a).compareTo(nativeRelativePath(root, b)),
    );
  final hashes = <String>[];
  for (final uri in inputs) {
    final file = File.fromUri(uri);
    hashes.add(
      '${nativeRelativePath(root, uri)} ${sha256.convert(await file.readAsBytes())}',
    );
  }
  final sourceId = sha256.convert(utf8.encode(hashes.join('\n'))).toString();
  final cache = Directory(
    '${root.path}/.dart_tool/dnix-source/$target/$sourceId',
  );
  await cache.create(recursive: true);
  final guard = await File('${cache.path}/build.lock')
      .open(mode: FileMode.append);
  final cached = cachedSourceLibrary(cache, target);
  final cachedSymbols = symbolsBeside(cached);
  late final List<int> bytes;
  List<int>? symbolBytes;
  try {
    await guard.lock(FileLock.blockingExclusive);
    final previous = cached.existsSync() ? await cached.readAsBytes() : null;
    // The build hook ships only the library. Symbols were checked when the
    // cache was filled; a caller that asks for them rechecks them here.
    final previousSymbols = !symbols || !hasSymbols(target)
        ? null
        : cachedSymbols.existsSync()
        ? await cachedSymbols.readAsBytes()
        : const <int>[];
    if (!rebuild &&
        previous != null &&
        sha256.convert(previous).toString() == expected &&
        (previousSymbols == null ||
            sha256.convert(previousSymbols).toString() == expectedSymbols)) {
      bytes = previous;
      symbolBytes = previousSymbols;
    } else {
      final built = await sourceBuilder(
        root,
        target,
        output,
        rebuild: rebuild,
        wslDistributionName: wslDistributionName,
      );
      try {
        bytes = await built.readAsBytes();
        if (hasSymbols(target)) {
          final unstripped = symbolsBeside(built);
          if (!unstripped.existsSync()) {
            throw NativeBuildFailure(
              'The source build of $target has no unstripped library.',
            );
          }
          symbolBytes = await unstripped.readAsBytes();
        }
      } finally {
        await releaseSourceBuild(built);
      }
      for (final (name, actual, hash) in [
        (key, bytes, expected),
        if (symbolBytes != null)
          (symbolsKey(target), symbolBytes, expectedSymbols),
      ]) {
        if (sha256.convert(actual).toString() != hash) {
          throw NativeBuildFailure(
            'Native reproducibility check failed for $name. Rebuild independently and update dnix.lock deliberately.',
          );
        }
      }
      await cached.parent.create(recursive: true);
      await cached.writeAsBytes(bytes, flush: true);
      if (symbolBytes != null) {
        await cachedSymbols.parent.create(recursive: true);
        await cachedSymbols.writeAsBytes(symbolBytes, flush: true);
      }
      if (!symbols) symbolBytes = null;
    }
  } finally {
    await guard.close();
  }
  final destination = File(
    '${output.path}/verified/$target/${libraryName(target)}',
  );
  await destination.parent.create(recursive: true);
  await destination.writeAsBytes(bytes, flush: true);
  if (symbolBytes != null) {
    final unstripped = File(
      '${destination.parent.path}/symbols/${libraryName(target)}',
    );
    await unstripped.parent.create(recursive: true);
    await unstripped.writeAsBytes(symbolBytes, flush: true);
  }
  return destination;
}
