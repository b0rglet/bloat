// Verify committed native attribution in a built application without Cargo.
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'native_license_sources.dart';

class NativeLicenseArtifactsFailure implements Exception {
  const NativeLicenseArtifactsFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

Never _fail(String message) => throw NativeLicenseArtifactsFailure(message);
String _hash(List<int> bytes) => sha256.convert(bytes).toString();

Future<List<int>> _read(File file, String label) async {
  if (await FileSystemEntity.type(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    _fail('$label is missing or is not a regular file.');
  }
  return file.readAsBytes();
}

Map<String, dynamic> _json(List<int> bytes, String label) {
  try {
    final value = jsonDecode(utf8.decode(bytes));
    if (value is Map<String, dynamic>) return value;
  } on FormatException {
    // Report an artifact failure without printing its contents.
  }
  _fail('$label is not a valid JSON object.');
}

Set<String> _targets(Map<String, dynamic> value, String label) {
  final targets = value['targets'];
  if (value['schema'] != 2 ||
      targets is! List ||
      targets.isEmpty ||
      targets.any((target) => target is! String || target.isEmpty)) {
    _fail('$label needs schema 2 and explicit native target coverage.');
  }
  final result = targets.cast<String>().toSet();
  if (result.length != targets.length) {
    _fail('$label contains duplicate native targets.');
  }
  return result;
}

Future<void> _auditVendoredSources(
  Directory root,
  Map<String, dynamic> inventory,
) async {
  final packages = inventory['packages'];
  if (packages is! List) _fail('Native license inventory has no packages.');
  for (final package in packages) {
    if (package is! Map) _fail('Invalid native license package record.');
    final source = package['source'];
    if (source is! Map || source['kind'] != 'vendored') continue;
    final name = package['name'];
    final path = source['path'];
    final expected = source['source_tree_sha256'];
    if (name is! String ||
        !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(name) ||
        path != 'packages/bloat_matrix/rust/vendor/$name' ||
        expected is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(expected)) {
      _fail('Invalid vendored native license source identity.');
    }
    try {
      final files = await nativeLicenseSourceFiles(
        Directory(p.join(root.path, path as String)),
      );
      if (nativeLicenseSourceHash(files) != expected) {
        _fail(
          'Native license inventory is stale for vendored source $name. Regenerate native licenses.',
        );
      }
    } on NativeLicenseSourcesFailure catch (error) {
      _fail(
        'Could not verify vendored native license source $name: ${error.message}',
      );
    } on FileSystemException {
      _fail('Could not read vendored native license source $name.');
    }
  }
}

Future<void> _auditCheckoutInputs(
  Directory root,
  Map<String, dynamic> inventory,
) async {
  final inputs = inventory['checkout_inputs_sha256'];
  if (inputs is! Map ||
      !inputs.keys.toSet().containsAll(nativeLicenseCheckoutInputs)) {
    _fail(
      'Native license inventory lacks checkout input fingerprints. Regenerate native licenses.',
    );
  }
  for (final entry in inputs.entries) {
    final path = entry.key;
    final expected = entry.value;
    if (path is! String ||
        expected != null &&
            (expected is! String ||
                !RegExp(r'^[0-9a-f]{64}$').hasMatch(expected))) {
      _fail('Invalid native license checkout input fingerprint.');
    }
    try {
      if (await nativeLicenseInputHash(root, path) != expected) {
        _fail(
          'Native license inventory is stale for checkout input $path. Regenerate native licenses.',
        );
      }
    } on NativeLicenseSourcesFailure catch (error) {
      _fail(
        'Could not verify native license checkout input $path: ${error.message}',
      );
    } on FileSystemException {
      _fail('Could not read native license checkout input $path.');
    }
  }
}

/// [bundledAssets] is the built application's flutter_assets/assets/licenses
/// directory. Callers supply their authoritative checkout root and actual CPUs.
/// Bundled bytes must match the generated checkout artifacts before ZIP decoding.
Future<Map<String, Object>> auditNativeLicenseArtifacts({
  required Directory repositoryRoot,
  required Directory bundledAssets,
  required Set<String> targets,
}) async {
  if (targets.isEmpty) _fail('Native license audit requires a build target.');
  final inventoryBytes = await _read(
    File(p.join(repositoryRoot.path, 'licenses/native/inventory.json')),
    'Generated native license inventory',
  );
  final inventory = _json(inventoryBytes, 'Generated native license inventory');
  final covered = _targets(inventory, 'Generated native license inventory');
  final missing = targets.difference(covered).toList()..sort();
  if (missing.isNotEmpty) {
    _fail('Native license inventory does not cover ${missing.join(', ')}.');
  }
  final lockHash = _hash(
    await _read(
      File(
        p.join(repositoryRoot.path, 'packages/bloat_matrix/rust/Cargo.lock'),
      ),
      'Native Cargo.lock',
    ),
  );
  if (inventory['cargo_lock_sha256'] != lockHash) {
    _fail(
      'Native license inventory is stale for Cargo.lock. Regenerate native licenses.',
    );
  }
  // Cargo.lock does not change when an SDK patch changes covered source.
  // Compare the current files with the same identity used by generation before
  // accepting an otherwise matching but outdated bundled source archive.
  await _auditCheckoutInputs(repositoryRoot, inventory);
  await _auditVendoredSources(repositoryRoot, inventory);

  final artifacts = <String, List<int>>{};
  for (final name in ['notices.json', 'mpl-sources.zip']) {
    final expected = await _read(
      File(p.join(repositoryRoot.path, 'apps/bloat/assets/licenses', name)),
      'Generated native license asset $name',
    );
    final bundled = await _read(
      File(p.join(bundledAssets.path, name)),
      'Bundled native license asset $name',
    );
    if (_hash(bundled) != _hash(expected)) {
      _fail(
        'Bundled native license asset $name differs from the generated checkout artifact. Rebuild the application.',
      );
    }
    artifacts[name] = expected;
  }
  final notices = _json(artifacts['notices.json']!, 'Generated native notices');
  final noticeTargets = _targets(notices, 'Generated native notices');
  if (noticeTargets.length != covered.length ||
      !noticeTargets.containsAll(covered) ||
      notices['cargo_lock_sha256'] != lockHash) {
    _fail(
      'Generated native notices do not match the native license inventory. Regenerate native licenses.',
    );
  }
  if (notices['licenses'] is! List || (notices['licenses'] as List).isEmpty) {
    _fail('Generated native notices contain no licenses.');
  }
  try {
    final archive = ZipDecoder().decodeBytes(
      artifacts['mpl-sources.zip']!,
      verify: true,
    );
    final entries = archive.files.where(
      (file) => file.name == 'inventory.json',
    );
    if (entries.length != 1 ||
        !entries.single.isFile ||
        entries.single.isSymbolicLink ||
        _hash(entries.single.readBytes() ?? []) != _hash(inventoryBytes)) {
      _fail(
        'Generated MPL source archive does not match the native license inventory. Regenerate native licenses.',
      );
    }
  } on NativeLicenseArtifactsFailure {
    rethrow;
  } catch (_) {
    _fail(
      'Generated MPL source archive is invalid. Regenerate native licenses.',
    );
  }
  return {
    'targets': covered.toList()..sort(),
    'cargo_lock_sha256': lockHash,
    'inventory_sha256': _hash(inventoryBytes),
  };
}
