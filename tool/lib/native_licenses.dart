// Native dependency notices and corresponding MPL source for offline recipients.
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../sdk_patches.dart' show defaultCargoHome, sdkPackages;
import 'native_license_sources.dart';
import 'tool_runtime.dart';

const _inventoryPath = 'licenses/native/inventory.json';
const _noticesPath = 'apps/bloat/assets/licenses/notices.json';
const _sourcesPath = 'apps/bloat/assets/licenses/mpl-sources.zip';
const _licenseNames = {
  'MIT',
  'MIT-0',
  'Apache-2.0',
  'Unicode-3.0',
  'Unlicense',
  'Zlib',
  // fastdivide is dual-licensed with MIT; retain both supplied notices.
  'zlib-acknowledgement',
  '0BSD',
  'BSD-2-Clause',
  'BSD-3-Clause',
  'ISC',
  'CC0-1.0',
  'MPL-2.0',
  'MPL-2.0+',
  'BSL-1.0',
  'LLVM-exception',
};
String _hash(List<int> bytes) => sha256.convert(bytes).toString();
String _json(Object value) =>
    '${const JsonEncoder.withIndent('  ').convert(value)}\n';

/// Every locked native artifact needs coverage in the shared Flutter assets.
List<String> nativeLicenseTargets(Map<String, dynamic> lock) {
  final files = lock['files'];
  _require(files is Map && files.isNotEmpty, 'Native lock has no targets.');
  final targets = <String>{};
  for (final key in (files as Map).keys) {
    _require(key is String, 'Invalid native lock artifact path.');
    final parts = (key as String).split('/');
    // Android entries also lock the unstripped library kept for symbols.
    _require(
      RegExp(r'^[a-z0-9_-]+$').hasMatch(parts.first) &&
          ((parts.length == 2 &&
                  {
                    'libbloat_core.dylib',
                    'libbloat_core.so',
                    'bloat_core.dll',
                  }.contains(parts.last)) ||
              (parts.length == 3 &&
                  parts.first.endsWith('-linux-android') &&
                  parts[1] == 'symbols' &&
                  parts.last == 'libbloat_core.so')),
      'Invalid native lock artifact path.',
    );
    targets.add(parts.first);
  }
  return targets.toList()..sort();
}

void _require(bool condition, String message) {
  if (!condition) throw ToolFailure(message);
}

/// Reject new licenses until their notice/source requirements are reviewed.
void validateNativeLicenseExpression(String? expression) {
  _require(
    expression != null && expression.trim().isNotEmpty,
    'A native dependency has no license expression.',
  );
  final tokens = expression!
      .replaceAll(RegExp(r'[()/]'), ' ')
      .split(RegExp(r'\s+'));
  _require(
    tokens.every(
      (token) =>
          token.isEmpty ||
          {'AND', 'OR', 'WITH'}.contains(token) ||
          _licenseNames.contains(token),
    ),
    'Unreviewed native license expression: $expression',
  );
}

/// Select the conservative target-filtered normal/build closure, including proc
/// macros. Cargo metadata may unify features; this intentionally over-includes
/// notices rather than claiming an exact linked-code inventory.
List<Map<String, dynamic>> nativeLicensePackages(
  Map<String, dynamic> metadata, {
  Set<String>? targetPackageKeys,
}) {
  final resolve = metadata['resolve'] as Map;
  final nodes = {
    for (final value in resolve['nodes'] as List)
      value['id'] as String: value as Map,
  };
  final packages = {
    for (final value in metadata['packages'] as List)
      value['id'] as String: Map<String, dynamic>.from(value as Map),
  };
  final pending = [resolve['root'] as String];
  final selected = <String>{};
  while (pending.isNotEmpty) {
    final id = pending.removeLast();
    if (!selected.add(id)) continue;
    _require(
      nodes.containsKey(id) && packages.containsKey(id),
      'Incomplete native dependency graph.',
    );
    for (final dep in nodes[id]!['deps'] as List) {
      if ((dep['dep_kinds'] as List).any((kind) => kind['kind'] != 'dev')) {
        pending.add(dep['pkg'] as String);
      }
    }
  }
  final result = selected
      .map((id) => packages[id]!)
      .where(
        (package) =>
            targetPackageKeys == null ||
            targetPackageKeys.contains(
              '${package['name']}@${package['version']}',
            ),
      )
      .toList();
  if (targetPackageKeys != null) {
    final found = result
        .map((package) => '${package['name']}@${package['version']}')
        .toSet();
    _require(
      found.length == result.length && found.containsAll(targetPackageKeys),
      'Cargo tree and metadata disagree on native package identities.',
    );
    final root = packages[resolve['root']]!;
    _require(
      found.contains('${root['name']}@${root['version']}'),
      'Cargo tree omits the native root package.',
    );
  }
  return result..sort(
    (a, b) => '${a['name']}@${a['version']}'.compareTo(
      '${b['name']}@${b['version']}',
    ),
  );
}

/// Cargo metadata unifies features from development dependencies. Cargo tree's
/// normal/build view resolves the actual selected feature graph for this target.
///
/// Tree resolves build scripts for the host that runs it, so on Windows it also
/// lists Windows-only build dependencies of a non-Windows target (for example
/// `winapi-util` under `jni`'s build script for Android). The target's metadata
/// excludes them. [hostOnly] holds the locked packages that metadata excludes;
/// tree lines for those are skipped, and any other unknown package still fails.
Set<String> nativeTreePackageKeys(
  String tree,
  Map<String, dynamic> metadata, {
  Set<String> hostOnly = const {},
}) {
  final packages = (metadata['packages'] as List).cast<Map>();
  final result = <String>{};
  for (final line in const LineSplitter().convert(tree)) {
    final match = RegExp(
      r'^([A-Za-z0-9_-]+) v([^ ]+)(?: \(proc-macro\))?(?: \(([^)]+)\))?(?: \(\*\))?$',
    ).firstMatch(line);
    _require(match != null, 'Unrecognized Cargo tree package: $line');
    final key = '${match![1]}@${match[2]}';
    final matching = packages
        .where((package) => '${package['name']}@${package['version']}' == key)
        .toList();
    if (matching.isEmpty && hostOnly.contains(key)) continue;
    _require(
      matching.length == 1,
      'Ambiguous Cargo tree package identity: $key',
    );
    final package = matching.single;
    var path = match[3];
    if (path == '*') path = null;
    _require(
      package['source'] == null
          ? path == File(package['manifest_path'] as String).parent.path
          : path == null,
      'Cargo tree source disagrees with metadata: $key',
    );
    result.add(key);
  }
  _require(result.isNotEmpty, 'Cargo target dependency tree is empty.');
  return result;
}

Map<String, String> _lockChecksums(String lock) {
  final result = <String, String>{};
  for (final section in lock.split('[[package]]').skip(1)) {
    String? field(String key) => RegExp(
      '^$key = "([^"\\n]+)"',
      multiLine: true,
    ).firstMatch(section)?.group(1);
    if (field('source')?.startsWith('registry+') != true) continue;
    final key = '${field('name')}@${field('version')}';
    final checksum = field('checksum');
    _require(
      checksum != null && RegExp(r'^[0-9a-f]{64}$').hasMatch(checksum),
      'Missing locked archive checksum for $key.',
    );
    result[key] = checksum!;
  }
  return result;
}

Future<List<int>> _crate(
  String name,
  String version,
  String expected,
  Directory root,
  Directory? cargoHome,
) async {
  final cache = cargoHome == null
      ? null
      : Directory(p.join(cargoHome.path, 'registry', 'cache'));
  final candidates = <File>[
    File('${root.path}/.tools/sdk-upstream/$name-$version.crate'),
  ];
  if (cache != null && await cache.exists()) {
    final directories =
        await cache
              .list(followLinks: false)
              .where((e) => e is Directory)
              .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    candidates.addAll(
      directories.map((d) => File('${d.path}/$name-$version.crate')),
    );
  }
  for (final file in candidates) {
    if (!await file.exists()) continue;
    final bytes = await file.readAsBytes();
    _require(
      _hash(bytes) == expected,
      'Native license archive checksum mismatch: $name@$version.',
    );
    return bytes;
  }
  throw ToolFailure(
    'Missing verified Cargo archive for $name@$version. Run cargo fetch --locked for the native manifest first.',
  );
}

/// Decode only checksum-verified crate source. Reject ambiguous names and links
/// before collecting notices or adding any files to a release source archive.
Map<String, List<int>> nativeCrateFiles(
  List<int> bytes,
  String name,
  String version,
  String expected,
) {
  _require(
    _hash(bytes) == expected,
    'Native source archive checksum mismatch.',
  );
  final archive = TarDecoder().decodeBytes(GZipDecoder().decodeBytes(bytes));
  final result = <String, List<int>>{};
  final prefix = '$name-$version/';
  for (final entry in archive) {
    _require(
      entry.name.startsWith(prefix) && !entry.isSymbolicLink,
      'Unsafe native source archive entry.',
    );
    final relative = entry.name.substring(prefix.length);
    _require(
      !p.posix.isAbsolute(relative) &&
          !p.posix.split(relative).contains('..') &&
          !relative.contains('\\'),
      'Unsafe native source archive path.',
    );
    if (!entry.isFile) continue;
    _require(
      relative.isNotEmpty && !result.containsKey(relative),
      'Duplicate native source archive entry.',
    );
    result[relative] = entry.content;
  }
  return result;
}

Future<Map<String, List<int>>> _sourceFiles(
  Directory directory,
  Directory root,
) async {
  final relativeRoot = p.relative(directory.path, from: root.path);
  final tracked = await capture([
    'git',
    'ls-files',
    '--stage',
    '-z',
    '--',
    relativeRoot,
  ], cwd: root);
  final allowed = <String>{};
  for (final entry
      in tracked.split('\x00').where((entry) => entry.isNotEmpty)) {
    final tab = entry.indexOf('\t');
    final attributes = entry.substring(0, tab).split(' ');
    _require(
      attributes[2] == '0' && {'100644', '100755'}.contains(attributes[0]),
      'Unsupported tracked native source entry.',
    );
    allowed.add(
      p
          .relative(entry.substring(tab + 1), from: relativeRoot)
          .replaceAll(p.separator, '/'),
    );
  }
  _require(
    allowed.isNotEmpty,
    'Native vendor source must be tracked before licensing.',
  );
  final ignored = await Process.start('git', [
    'check-ignore',
    '--no-index',
    '-z',
    '--stdin',
  ], workingDirectory: root.path);
  final ignoredOutput = ignored.stdout.transform(utf8.decoder).join();
  final ignoredErrors = ignored.stderr.drain<void>();
  ignored.stdin.add(
    utf8.encode(
      '${allowed.map((name) => p.join(relativeRoot, name)).join('\x00')}\x00',
    ),
  );
  await ignored.stdin.close();
  final ignoredPaths = await ignoredOutput;
  final ignoredCode = await ignored.exitCode;
  await ignoredErrors;
  _require(
    ignoredCode <= 1 && ignoredPaths.isEmpty,
    'Native vendor source contains ignored tracked files or could not be checked.',
  );
  try {
    return await nativeLicenseSourceFiles(directory, allowedFiles: allowed);
  } on NativeLicenseSourcesFailure catch (error) {
    throw ToolFailure(error.message);
  }
}

bool _isNotice(String name) {
  // Message implementations such as notice.rs are not license notices.
  if ({
    '.rs',
    '.c',
    '.h',
    '.cc',
    '.cpp',
    '.js',
    '.ts',
    '.py',
    '.sh',
    '.dart',
    '.svg',
    '.png',
    '.jpg',
    '.json',
    '.toml',
  }.contains(p.posix.extension(name).toLowerCase())) {
    return false;
  }
  return RegExp(
        r'^(?:licen[sc]e|notice|copying|copyright)(?:[._-].*)?$',
        caseSensitive: false,
      ).hasMatch(p.posix.basename(name)) ||
      p.posix
          .split(name)
          .take(p.posix.split(name).length - 1)
          .any((part) => {'licenses', 'licences'}.contains(part.toLowerCase()));
}

class NativeLicenseSnapshot {
  NativeLicenseSnapshot(this.inventory, this.licenses, this.mplSourceFiles);
  final Map<String, dynamic> inventory;
  // Original texts are keys, so identical notices are displayed only once.
  final Map<String, Set<String>> licenses;
  final Map<String, List<int>> mplSourceFiles;
  String get inventoryText => _json(inventory);

  String get noticesText {
    final entries =
        licenses.entries
            .map(
              (entry) => {
                'packages': entry.value.toList()..sort(),
                'text': entry.key,
              },
            )
            .toList()
          ..sort(
            (a, b) => '${a['packages']}\n${a['text']}'.compareTo(
              '${b['packages']}\n${b['text']}',
            ),
          );
    return _json({
      'schema': inventory['schema'],
      'targets': inventory['targets'],
      'cargo_lock_sha256': inventory['cargo_lock_sha256'],
      'licenses': entries,
    });
  }

  List<int> sourceArchive() {
    final archive = Archive();
    for (final name in mplSourceFiles.keys.toList()..sort()) {
      archive.add(
        ArchiveFile.bytes(name, mplSourceFiles[name]!)
          ..lastModTime = 0
          ..creationTime = 0
          ..mode = 0x1a4
          ..ownerId = 0
          ..groupId = 0,
      );
    }
    return ZipEncoder().encode(archive, modified: DateTime.utc(1980));
  }

  Map<String, List<int>> get assets => {
    _inventoryPath: utf8.encode(inventoryText),
    _noticesPath: utf8.encode(noticesText),
    _sourcesPath: sourceArchive(),
  };
}

class NativeLicenseTargetGraph {
  const NativeLicenseTargetGraph(this.metadata, {this.packageKeys});
  final Map<String, dynamic> metadata;
  final Set<String>? packageKeys;
}

/// Public to support isolated fixtures without invoking Cargo or a build hook.
Future<NativeLicenseSnapshot> buildNativeLicenseSnapshot({
  required Directory root,
  required Map<String, NativeLicenseTargetGraph> targets,
  Directory? cargoHome,
}) async {
  _require(targets.isNotEmpty, 'Native license coverage has no targets.');
  final checkoutInputs = <String>{...nativeLicenseCheckoutInputs};
  final targetNames = targets.keys.toList()..sort();
  final packages = <String, Map<String, dynamic>>{};
  final packageTargets = <String, Set<String>>{};
  String? rootId;
  for (final target in targetNames) {
    final graph = targets[target]!;
    final id = (graph.metadata['resolve'] as Map)['root'] as String;
    rootId ??= id;
    _require(rootId == id, 'Native targets disagree on the root package.');
    for (final package in nativeLicensePackages(
      graph.metadata,
      targetPackageKeys: graph.packageKeys,
    )) {
      final key = '${package['name']}@${package['version']}';
      final previous = packages[key];
      _require(
        previous == null ||
            [
              'id',
              'source',
              'manifest_path',
              'license',
              'repository',
            ].every((field) => previous[field] == package[field]),
        'Native targets disagree on package identity or provenance: $key.',
      );
      packages[key] = package;
      packageTargets.putIfAbsent(key, () => <String>{}).add(target);
    }
  }
  cargoHome ??= defaultCargoHome(
    environment: Platform.environment,
    windows: Platform.isWindows,
  );
  final lock = await File('${root.path}/packages/bloat_matrix/rust/Cargo.lock')
      .readAsBytes();
  final checksums = _lockChecksums(utf8.decode(lock));
  final supplementFile = File('${root.path}/licenses/native/supplements.json');
  final supplements = await supplementFile.exists()
      ? jsonDecode(await supplementFile.readAsString()) as Map
      : <String, dynamic>{};
  final provenanceFile = File(
    '${root.path}/licenses/native/supplement-provenance.json',
  );
  final supplementProvenance = await provenanceFile.exists()
      ? jsonDecode(await provenanceFile.readAsString()) as Map
      : null;
  final records = <Map<String, dynamic>>[];
  final sourceFiles = <String, List<int>>{};
  final notices = <String, Set<String>>{};
  void addNotice(String package, String text) =>
      notices.putIfAbsent(text, () => <String>{}).add(package);
  for (final key in packages.keys.toList()..sort()) {
    final package = packages[key]!;
    final name = package['name'] as String,
        version = package['version'] as String;
    final expression = package['license'] as String?;
    validateNativeLicenseExpression(expression);
    final isRoot = package['id'] == rootId;
    final label = isRoot ? 'Bloat' : '$name $version';
    final local = package['source'] == null;
    late Map<String, List<int>> files;
    late Map<String, dynamic> provenance;
    String? archiveChecksum;
    if (isRoot) {
      files = {'LICENSE': await File('${root.path}/LICENSE').readAsBytes()};
      provenance = {'kind': 'project', 'path': 'packages/bloat_matrix/rust'};
    } else if (local) {
      final directory = File(package['manifest_path'] as String).parent;
      final relative = p
          .relative(directory.path, from: root.path)
          .replaceAll(p.separator, '/');
      _require(
        relative == 'packages/bloat_matrix/rust/vendor/$name',
        'Unreviewed local native package $key.',
      );
      final upstream = sdkPackages[name];
      _require(
        upstream != null && upstream.$1 == version,
        'Unreviewed vendored native version $key.',
      );
      files = await _sourceFiles(directory, root);
      archiveChecksum = upstream!.$2;
      provenance = {
        'kind': 'vendored',
        'path': relative,
        'upstream_archive_sha256': archiveChecksum,
        'upstream_url':
            'https://static.crates.io/crates/$name/$name-$version.crate',
        'source_tree_sha256': nativeLicenseSourceHash(files),
      };
    } else {
      _require(
        (package['source'] as String).startsWith(
          'registry+https://github.com/rust-lang/crates.io-index',
        ),
        'Unreviewed native source for $key.',
      );
      archiveChecksum = checksums[key];
      _require(
        archiveChecksum != null,
        'Native package $key is absent from Cargo.lock.',
      );
      final bytes = await _crate(
        name,
        version,
        archiveChecksum!,
        root,
        cargoHome,
      );
      files = nativeCrateFiles(bytes, name, version, archiveChecksum);
      provenance = {
        'kind': 'crates.io',
        'archive_sha256': archiveChecksum,
        'url': 'https://static.crates.io/crates/$name/$name-$version.crate',
      };
      if (expression!.contains('MPL-2.0')) {
        sourceFiles['upstream/$name-$version.crate'] = bytes;
      }
    }
    final licenses = <Map<String, dynamic>>[];
    final candidates = files.keys.where(_isNotice).toList()..sort();
    for (final path in candidates) {
      final bytes = files[path]!;
      final text = utf8.decode(bytes);
      _require(text.trim().isNotEmpty, 'Empty native notice: $key/$path');
      licenses.add({'path': path, 'sha256': _hash(bytes), 'origin': 'package'});
      addNotice(label, text);
    }
    final extras = supplements[key] as List? ?? const [];
    for (final extra in extras) {
      final path = extra['path'] as String;
      _require(
        path.startsWith('licenses/native/supplements/') &&
            !p.posix.split(path).contains('..') &&
            !path.contains('\\'),
        'Unsafe native notice supplement path.',
      );
      checkoutInputs.add(path);
      final bytes = await File('${root.path}/$path').readAsBytes();
      _require(
        _hash(bytes) == extra['sha256'],
        'Native notice supplement checksum mismatch: $key',
      );
      _require(
        (extra['source_url'] as String).startsWith('https://'),
        'Native notice supplement lacks source provenance: $key',
      );
      final text = utf8.decode(bytes);
      _require(text.trim().isNotEmpty, 'Empty native notice supplement: $key');
      licenses.add({
        'path': path,
        'sha256': _hash(bytes),
        'origin': 'supplement',
        'source_url': extra['source_url'],
        if (extra['provenance'] != null) 'provenance': extra['provenance'],
      });
      addNotice(label, text);
      addNotice(
        label,
        'Supplemental license provenance\n\n'
        'Source: ${extra['source_url']}\n'
        '${extra['provenance'] == null ? '' : '${extra['provenance']}\n'}',
      );
      if (expression!.contains('MPL-2.0')) sourceFiles[path] = bytes;
    }
    _require(
      extras.isNotEmpty ||
          candidates.any(
            (path) => RegExp(
              r'^(?:licen[sc]e|copying)(?:[._-].*)?$',
              caseSensitive: false,
            ).hasMatch(p.posix.basename(path)),
          ),
      'No license text supplied by $key; add a checksum-pinned upstream supplement.',
    );
    final mpl = expression!.contains('MPL-2.0');
    if (mpl && local) {
      for (final entry in files.entries) {
        sourceFiles['modified/$name-$version/${entry.key}'] = entry.value;
      }
    }
    records.add({
      'name': name,
      'version': version,
      'targets': packageTargets[key]!.toList()..sort(),
      'license_expression': expression,
      'repository': package['repository'],
      'source': provenance,
      'notices': licenses,
      if (mpl)
        'included_mpl_source': local
            ? 'modified/$name-$version/'
            : 'upstream/$name-$version.crate',
    });
  }
  await _addTemplateNotices(root, addNotice, checkoutInputs);
  final inputHashes = <String, String?>{};
  try {
    for (final path in checkoutInputs.toList()..sort()) {
      inputHashes[path] = await nativeLicenseInputHash(root, path);
    }
  } on NativeLicenseSourcesFailure catch (error) {
    throw ToolFailure(error.message);
  }
  final inventory = <String, dynamic>{
    'schema': 2,
    'targets': targetNames,
    'scope': 'target-union-normal-build-proc-macro-closure-excluding-dev-edges-including-build-tools',
    'cargo_lock_sha256': _hash(lock),
    'checkout_inputs_sha256': inputHashes,
    'supplement_provenance': ?supplementProvenance,
    'packages': records,
  };
  sourceFiles['inventory.json'] = utf8.encode(_json(inventory));
  sourceFiles['README.txt'] = utf8.encode(_mplSourceNotice(records));
  return NativeLicenseSnapshot(inventory, notices, sourceFiles);
}

Future<void> _addTemplateNotices(
  Directory root,
  void Function(String, String) add,
  Set<String> checkoutInputs,
) async {
  final manifest = jsonDecode(
    await File('${root.path}/licenses/source-assets/manifest.json')
        .readAsString(),
  ) as Map;
  _require(manifest['schema'] == 1, 'Unknown source asset license manifest.');
  Future<List<int>> checkedFile(String path, String expected) async {
    _require(
      !p.posix.isAbsolute(path) &&
          !path.contains('\\') &&
          !p.posix.split(path).contains('..'),
      'Unsafe source asset license path.',
    );
    checkoutInputs.add(path);
    final bytes = await File('${root.path}/$path').readAsBytes();
    _require(
      _hash(bytes) == expected,
      'Source asset or license differs from its recorded attribution: $path',
    );
    return bytes;
  }

  for (final component in manifest['components'] as List) {
    final path = component['license_file'] as String;
    _require(
      path.startsWith('licenses/source-assets/'),
      'Unexpected source asset license path.',
    );
    final bytes = await checkedFile(
      path,
      component['license_sha256'] as String,
    );
    add('${component['id']} ${component['version']}', utf8.decode(bytes));
    for (final asset in component['files'] as List) {
      await checkedFile(asset['path'] as String, asset['sha256'] as String);
    }
  }
}

String _mplSourceNotice(List<Map<String, dynamic>> packages) {
  final selected = packages.where(
    (package) => package.containsKey('included_mpl_source'),
  );
  return 'Corresponding Mozilla Public License source\n\n'
      'The accompanying mpl-sources.zip contains the source of the MPL-licensed '
      'native dependencies in this Bloat build. No repository account or network access '
      'is required. Extract this ZIP with a standard archive utility. Files under '
      'modified/ are the exact locally modified source. Files under upstream/ are '
      'checksum-verified crates.io source archives (.crate is a gzip-compressed tar archive). '
      'Additional license texts omitted by upstream archives are in licenses/.\n\n'
      'These covered sources, including modifications, remain under their recorded MPL '
      'terms. Bloat-owned code has its separate MIT license. The included inventory '
      'identifies the versions, source checksums and license expressions.\n\n'
      '${selected.map((package) => '${package['name']} ${package['version']}: ${package['included_mpl_source']} (${package['license_expression']})').join('\n')}\n';
}

Future<NativeLicenseSnapshot> _currentSnapshot(Directory root) async {
  final lock = Map<String, dynamic>.from(
    jsonDecode(
      await File('${root.path}/packages/bloat_matrix/dnix.lock').readAsString(),
    ) as Map,
  );
  final targets = <String, NativeLicenseTargetGraph>{};
  Set<String> keys(String metadata) => {
    for (final package in (jsonDecode(metadata) as Map)['packages'] as List)
      '${package['name']}@${package['version']}',
  };
  // Every locked package, for every platform.
  final locked = keys(
    await capture([
      'cargo',
      'metadata',
      '--manifest-path',
      '${root.path}/packages/bloat_matrix/rust/Cargo.toml',
      '--locked',
      '--offline',
      '--format-version',
      '1',
    ], cwd: root),
  );
  for (final target in nativeLicenseTargets(lock)) {
    final metadata = await capture([
      'cargo',
      'metadata',
      '--manifest-path',
      '${root.path}/packages/bloat_matrix/rust/Cargo.toml',
      '--locked',
      '--offline',
      '--format-version',
      '1',
      '--filter-platform',
      target,
    ], cwd: root);
    final parsed = Map<String, dynamic>.from(jsonDecode(metadata) as Map);
    final tree = await capture([
      'cargo',
      'tree',
      '--manifest-path',
      '${root.path}/packages/bloat_matrix/rust/Cargo.toml',
      '--locked',
      '--offline',
      '--target',
      target,
      '--edges',
      'normal,build',
      '--prefix',
      'none',
      '--format',
      '{p}',
    ], cwd: root);
    targets[target] = NativeLicenseTargetGraph(
      parsed,
      packageKeys: nativeTreePackageKeys(
        tree,
        parsed,
        hostOnly: locked.difference(keys(metadata)),
      ),
    );
  }
  return buildNativeLicenseSnapshot(root: root, targets: targets);
}

Future<void> _writeChanged(File file, List<int> bytes) async {
  final type = await FileSystemEntity.type(file.path, followLinks: false);
  _require(
    type == FileSystemEntityType.notFound || type == FileSystemEntityType.file,
    'Generated license assets must be regular files.',
  );
  if (await file.exists() && _hash(await file.readAsBytes()) == _hash(bytes)) {
    return;
  }
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes, flush: true);
}

typedef NativeLicenseSnapshotLoader = Future<NativeLicenseSnapshot> Function(
  Directory root,
);

Future<void> generateNativeLicenses({
  Directory? root,
  NativeLicenseSnapshotLoader? snapshotLoader,
}) async {
  root ??= repoRoot;
  final snapshot = await (snapshotLoader ?? _currentSnapshot)(root);
  for (final entry in snapshot.assets.entries) {
    await _writeChanged(File('${root.path}/${entry.key}'), entry.value);
  }
}

Future<void> checkNativeLicenses({
  Directory? root,
  NativeLicenseSnapshotLoader? snapshotLoader,
}) async {
  root ??= repoRoot;
  final snapshot = await (snapshotLoader ?? _currentSnapshot)(root);
  for (final entry in snapshot.assets.entries) {
    final file = File('${root.path}/${entry.key}');
    _require(
      await FileSystemEntity.type(file.path, followLinks: false) ==
              FileSystemEntityType.file &&
          _hash(await file.readAsBytes()) == _hash(entry.value),
      'Native license artifacts are missing or stale: ${entry.key}. Run dart tool/native_licenses.dart --generate after reviewing the change.',
    );
  }
}
