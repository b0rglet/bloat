// Shared source-tree identity for generation and Cargo-free package audits.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

const nativeLicenseCheckoutInputs = {
  'LICENSE',
  'packages/bloat_matrix/rust/Cargo.toml',
  'licenses/native/supplements.json',
  'licenses/native/supplement-provenance.json',
  'licenses/source-assets/manifest.json',
  'tool/sdk_patches.dart',
};

class NativeLicenseSourcesFailure implements Exception {
  const NativeLicenseSourcesFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

Future<String?> nativeLicenseInputHash(Directory root, String path) async {
  if (path.isEmpty ||
      p.posix.isAbsolute(path) ||
      path.contains(':') ||
      path.contains('\\') ||
      p.posix.split(path).contains('..') ||
      p.posix.normalize(path) != path) {
    throw const NativeLicenseSourcesFailure(
      'Unsafe native license input path.',
    );
  }
  final file = File(p.join(root.path, path));
  final type = await FileSystemEntity.type(file.path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return null;
  if (type != FileSystemEntityType.file) {
    throw const NativeLicenseSourcesFailure(
      'Native license input must be a regular file.',
    );
  }
  return sha256.convert(await file.readAsBytes()).toString();
}

Future<Map<String, List<int>>> nativeLicenseSourceFiles(
  Directory directory, {
  Set<String>? allowedFiles,
}) async {
  if (await FileSystemEntity.type(directory.path, followLinks: false) !=
      FileSystemEntityType.directory) {
    throw const NativeLicenseSourcesFailure(
      'Native vendor source must be a regular directory.',
    );
  }
  final result = <String, List<int>>{};
  Future<void> visit(Directory current) async {
    final entries = await current.list(followLinks: false).toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final entity in entries) {
      if ({'target', '.git'}.contains(p.basename(entity.path))) continue;
      if (entity is Link) {
        throw NativeLicenseSourcesFailure(
          'Symlink in native source: ${p.basename(entity.path)}.',
        );
      }
      if (entity is Directory) {
        await visit(entity);
      } else if (entity is File) {
        final relative = p
            .relative(entity.path, from: directory.path)
            .replaceAll(p.separator, '/');
        if (allowedFiles != null && !allowedFiles.contains(relative)) {
          throw NativeLicenseSourcesFailure(
            'Untracked or ignored file in native source: $relative. Stage intended source or remove it before packaging.',
          );
        }
        result[relative] = await entity.readAsBytes();
      }
    }
  }

  await visit(directory);
  return result;
}

String nativeLicenseSourceHash(Map<String, List<int>> files) {
  final names = files.keys.toList()..sort();
  return sha256
      .convert(
        utf8.encode(
          names
              .map((name) => '$name\u0000${sha256.convert(files[name]!)}\n')
              .join(),
        ),
      )
      .toString();
}
