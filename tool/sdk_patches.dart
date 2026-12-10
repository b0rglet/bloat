import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'lib/build_tools.dart';
import 'lib/tool_runtime.dart';

const sdkPackages = {
  'ruma-common': (
    '0.20.2',
    '5b496f80bc1cca375294fba5170bfb5d00f0de0ed655675dc72fa782643f54ea',
  ),
  'eyeball': (
    '0.8.8',
    'd93bd0ebf93d61d6332d3c09a96e97975968a44e19a64c947bde06e6baff383f',
  ),
  'matrix-sdk-common': (
    '0.19.1',
    '457c2b3c8995cb0f20b882ece41f5a31f07e4e556bafbe37c2c8f3f2d02f638f',
  ),
  'matrix-sdk': (
    '0.19.1',
    '2afc652a144822f6fbe24084e08bc59cb483fd0b504396d492131dec0749396e',
  ),
  'matrix-sdk-ui': (
    '0.19.1',
    'e43a190b56df060b5a901d0e783e04002612981d1fef9562a44bf69330bb5257',
  ),
  'matrix-sdk-sqlite': (
    '0.19.1',
    '8d4271e06d52a17bc6ec39b5a2985b65dcced737969fac3678967783656edb34',
  ),
  'matrix-sdk-search': (
    '0.19.1',
    '2c19e7636e14fd01ce07856e3ed1bd116a00fa05661ea4b9b88f8970bb4b291d',
  ),
  'webrtc-sys-build': (
    '0.3.22',
    '9f7b1ca1aca42ba883ca4f6afadf6ce77f9692b25ac72510e5ead654ef2a0ebb',
  ),
};
Directory? defaultCargoHome({
  required Map<String, String> environment,
  required bool windows,
}) {
  final override = environment['CARGO_HOME'];
  if (override != null && override.isNotEmpty) return Directory(override);
  final home = environment[windows ? 'USERPROFILE' : 'HOME'];
  if (home == null || home.isEmpty) return null;
  return Directory(p.join(home, '.cargo'));
}

String _sha(List<int> bytes) => sha256.convert(bytes).toString();

/// `diff` or `patch`. Git for Windows ships both in its usr\bin, which is not
/// on PATH by default; other hosts use the tools on PATH. Patches generated
/// on Windows reconstruct the same sources but can split hunks differently,
/// so regenerate committed patches on macOS or Linux.
Future<String> posixTool(String name) async {
  if (!Platform.isWindows) return name;
  if ((await Process.run('where.exe', [name])).exitCode == 0) return name;
  final exec = await Process.run('git', ['--exec-path']);
  if (exec.exitCode == 0) {
    // <Git>\<mingw64|ucrt64|...>\libexec\git-core -> <Git>\usr\bin
    final tool = p.normalize(
      p.join(
        (exec.stdout as String).trim(),
        '..',
        '..',
        '..',
        'usr',
        'bin',
        '$name.exe',
      ),
    );
    if (File(tool).existsSync()) return tool;
  }
  throw ToolFailure(
    '$name is required. Install Git for Windows, whose usr\\bin provides it, '
    'or put a $name on PATH.',
  );
}

Future<Map<String, String>> sdkFiles(Directory directory) async {
  final result = <String, String>{};
  Future<void> visit(Directory current) async {
    await for (final entity in current.list(followLinks: false)) {
      final relative = p.relative(entity.path, from: directory.path);
      // Only the crate's own build directory is skipped. The native build
      // compiles every other tracked file, so a nested `target` would ship
      // unaudited.
      if (relative == 'target') continue;
      if (p.split(relative).contains('target')) {
        throw ToolFailure('Unexpected nested SDK target directory: $relative.');
      }
      if (entity is Link) {
        throw const ToolFailure('Unexpected SDK source symlink.');
      }
      if (entity is Directory) {
        await visit(entity);
      } else if (entity is File) {
        result[p.posix.joinAll(p.split(relative))] = _sha(
          await entity.readAsBytes(),
        );
      }
    }
  }

  await visit(directory);
  return result;
}

void extractVerifiedSdkArchive(
  List<int> bytes,
  String name,
  String version,
  String expected,
  Directory destination,
) {
  if (_sha(bytes) != expected) {
    throw ToolFailure('Upstream archive hash mismatch for $name');
  }
  final archive = TarDecoder().decodeBytes(GZipDecoder().decodeBytes(bytes));
  final prefix = '$name-$version/';
  for (final entry in archive) {
    if (!entry.name.startsWith(prefix)) {
      throw const ToolFailure('Invalid archive prefix.');
    }
    final relative = entry.name.substring(prefix.length);
    if (p.posix.isAbsolute(relative) ||
        p.posix.split(relative).contains('..') ||
        entry.isSymbolicLink) {
      throw const ToolFailure('Unsafe SDK archive entry.');
    }
  }
  for (final entry in archive) {
    if (!entry.isFile || entry.isSymbolicLink) continue;
    final relative = entry.name.substring(prefix.length);
    final file = File(
      p.joinAll([destination.path, ...p.posix.split(relative)]),
    );
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(entry.content);
  }
}

Future<void> sdkArchive(
  String name,
  String version,
  String expected,
  Directory destination, {
  bool offline = false,
  Directory? root,
  Directory? cargoHome,
}) async {
  root ??= repoRoot;
  cargoHome ??= defaultCargoHome(
    environment: Platform.environment,
    windows: Platform.isWindows,
  );
  final cache = cargoHome == null
      ? null
      : Directory(p.join(cargoHome.path, 'registry', 'cache'));
  final local = File('${root.path}/.tools/sdk-upstream/$name-$version.crate');
  final candidates = <File>[];
  if (cache != null && await cache.exists()) {
    await for (final directory in cache.list(followLinks: false)) {
      if (directory is Directory) {
        candidates.add(File('${directory.path}/$name-$version.crate'));
      }
    }
  }
  if (await local.exists()) candidates.add(local);
  List<int>? bytes;
  for (final candidate in candidates) {
    if (!await candidate.exists()) continue;
    final value = await candidate.readAsBytes();
    if (_sha(value) == expected) {
      bytes = value;
      break;
    }
  }
  if (bytes == null) {
    if (offline) {
      throw ToolFailure(
        'A verified local crates.io archive is required in offline mode for $name',
      );
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 30);
    try {
      final request = await client.getUrl(
        Uri.parse('https://static.crates.io/crates/$name/$name-$version.crate'),
      );
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      if (response.statusCode != 200) {
        throw ToolFailure('Could not fetch pinned upstream archive for $name.');
      }
      final value = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 30))) {
        if (value.length + chunk.length > 16 * 1024 * 1024) {
          throw ToolFailure('Upstream archive exceeds its limit for $name.');
        }
        value.addAll(chunk);
      }
      if (_sha(value) != expected) {
        throw ToolFailure('Upstream archive hash mismatch for $name');
      }
      bytes = value;
      await local.parent.create(recursive: true);
      await local.writeAsBytes(value, flush: true);
    } finally {
      client.close(force: true);
    }
  }
  extractVerifiedSdkArchive(bytes, name, version, expected, destination);
}

Future<void> _copySdkTree(
  Directory source,
  Directory destination, {
  bool root = true,
}) async {
  await destination.create(recursive: true);
  await for (final entity in source.list(followLinks: false)) {
    final name = p.basename(entity.path);
    if (name == 'target') {
      if (root) continue;
      throw ToolFailure('Unexpected nested SDK target directory: $name.');
    }
    final target = p.join(destination.path, name);
    if (entity is Link) {
      throw const ToolFailure('Unexpected SDK source symlink.');
    }
    if (entity is Directory) {
      await _copySdkTree(entity, Directory(target), root: false);
    } else if (entity is File) {
      await entity.copy(target);
    }
  }
}

Future<void> checkSdkPatches({
  bool generate = false,
  bool offline = false,
  BuildTools? tools,
  Map<String, (String, String)> packages = sdkPackages,
  Directory? cargoHome,
}) async {
  tools ??= BuildTools();
  final rust = Directory('${tools.root.path}/packages/bloat_matrix/rust');
  final patches = Directory('${rust.path}/patches');
  if (generate) await patches.create(recursive: true);
  for (final entry in packages.entries) {
    final temporary = await Directory.systemTemp.createTemp('bloat-sdk-patch-');
    try {
      final before = await Directory('${temporary.path}/a').create();
      await sdkArchive(
        entry.key,
        entry.value.$1,
        entry.value.$2,
        before,
        offline: offline,
        root: tools.root,
        cargoHome: cargoHome,
      );
      final vendor = Directory('${rust.path}/vendor/${entry.key}');
      final patch = File('${patches.path}/${entry.key}.patch');
      if (generate) {
        await _copySdkTree(vendor, Directory('${temporary.path}/b'));
        final result = await Process.run(
          await posixTool('diff'),
          ['-ruN', 'a', 'b'],
          workingDirectory: temporary.path,
          stdoutEncoding: utf8,
        );
        if (result.exitCode != 0 && result.exitCode != 1) {
          throw const ToolFailure('Could not generate SDK delta.');
        }
        final text = const LineSplitter()
            .convert(result.stdout as String)
            .map(
              (line) => line.startsWith('--- ') || line.startsWith('+++ ')
                  ? line.split('\t').first
                  : line,
            )
            .join('\n');
        await patch.writeAsString(text.isEmpty ? '' : '$text\n', flush: true);
      }
      try {
        await tools.run(
          [
            await posixTool('patch'),
            '--batch',
            '--forward',
            '-E',
            '-p1',
            '-i',
            patch.absolute.path,
          ],
          cwd: before,
          quiet: true,
        );
      } on ToolFailure {
        throw ToolFailure('SDK patch does not apply cleanly: ${entry.key}');
      }
      final left = await sdkFiles(before), right = await sdkFiles(vendor);
      final changed = {
        ...left.keys,
        ...right.keys,
      }.where((key) => left[key] != right[key]).toList()..sort();
      if (changed.isNotEmpty) {
        throw ToolFailure(
          'SDK vendor differs from upstream plus patch: ${entry.key}: ${changed.take(12).toList()}',
        );
      }
      stdout.writeln(
        '${entry.key}: verified archive + private patch reconstructs vendor',
      );
    } finally {
      await temporary.delete(recursive: true);
    }
  }
}

Future<void> main(List<String> arguments) async {
  exitCode = await reportTool(() async {
    if (arguments.length == 1 && {'--help', '-h'}.contains(arguments.single)) {
      stdout.writeln(
        'Usage: dart tool/sdk_patches.dart [--offline] [--generate]',
      );
      return;
    }
    if (arguments.any(
      (argument) => argument != '--offline' && argument != '--generate',
    )) {
      throw const ToolFailure(
        'Usage: dart tool/sdk_patches.dart [--offline] [--generate]',
        exitCode: 2,
      );
    }
    await checkSdkPatches(
      generate: arguments.contains('--generate'),
      offline: arguments.contains('--offline'),
    );
  });
}
