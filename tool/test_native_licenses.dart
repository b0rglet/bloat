import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import 'lib/native_licenses.dart';
import 'lib/tool_runtime.dart';

String hash(List<int> bytes) => sha256.convert(bytes).toString();
final mitLicense = File('${repoRoot.path}/LICENSE').readAsStringSync();
final mplLicense = File(
  '${repoRoot.path}/licenses/native/supplements/MPL-2.0.txt',
).readAsStringSync();
List<int> crate(String name, Map<String, String> files) {
  final archive = Archive();
  for (final entry in files.entries) {
    archive.add(
      ArchiveFile.bytes('$name-1.0.0/${entry.key}', utf8.encode(entry.value))
        ..lastModTime = 0
        ..creationTime = 0,
    );
  }
  return GZipEncoder().encode(TarEncoder().encode(archive));
}

class Fixture {
  Fixture(this.root);
  final Directory root;
  late Map<String, dynamic> metadata;
  Directory get cargo => Directory('${root.path}/cargo');
  Future<void> file(String path, String value) async {
    final target = File('${root.path}/$path');
    await target.parent.create(recursive: true);
    await target.writeAsString(value);
  }

  Future<void> initialize({bool notice = true}) async {
    await Process.run('git', ['init', '--quiet'], workingDirectory: root.path);
    await file('LICENSE', mitLicense);
    await file('assets/icon.txt', 'fixture image');
    await file('licenses/source-assets/fixture.txt', mitLicense);
    await file(
      'licenses/source-assets/manifest.json',
      jsonEncode({
        'schema': 1,
        'components': [
          {
            'id': 'fixture-template',
            'version': '1',
            'license_file': 'licenses/source-assets/fixture.txt',
            'license_sha256': hash(utf8.encode(mitLicense)),
            'files': [
              {
                'path': 'assets/icon.txt',
                'sha256': hash(utf8.encode('fixture image')),
              },
            ],
          },
        ],
      }),
    );
    final lock = StringBuffer('version = 4\n');
    for (final name in ['covered', 'build-tool']) {
      final bytes = crate(name, {
        if (notice || name == 'build-tool')
          'LICENSE': name == 'covered'
              ? mplLicense
              : 'Copyright Build\n$mitLicense',
        'src/notice.rs': '// A message named notice is not a license.\n',
        'COPYRIGHT': 'Unrelated copyright is not a substitute for LICENSE.\n',
        'src/lib.rs': 'pub fn fixture() {}\n',
        'Cargo.toml': '[package]\nname = "$name"\nversion = "1.0.0"\n',
      });
      final archive = File(
        '${cargo.path}/registry/cache/fixture/$name-1.0.0.crate',
      );
      await archive.parent.create(recursive: true);
      await archive.writeAsBytes(bytes);
      lock.write(
        '[[package]]\nname = "$name"\nversion = "1.0.0"\n'
        'source = "registry+https://github.com/rust-lang/crates.io-index"\nchecksum = "${hash(bytes)}"\n',
      );
    }
    await file('packages/bloat_matrix/rust/Cargo.lock', lock.toString());
    Map<String, dynamic> package(
      String name,
      String license, {
      bool local = false,
    }) => {
      'id': name,
      'name': name,
      'version': '1.0.0',
      'license': license,
      'source': local
          ? null
          : 'registry+https://github.com/rust-lang/crates.io-index',
      'repository': 'https://example.invalid/$name',
      'manifest_path': '${root.path}/packages/bloat_matrix/rust/Cargo.toml',
    };
    Map<String, dynamic> dep(String name, String? kind) => {
      'pkg': name,
      'dep_kinds': [
        {'kind': kind},
      ],
    };
    metadata = {
      'packages': [
        package('bloat_core', 'MIT', local: true),
        package('covered', 'MPL-2.0'),
        package('build-tool', 'MIT'),
        package('dev-only', 'GPL-3.0-only'),
      ],
      'resolve': {
        'root': 'bloat_core',
        'nodes': [
          {
            'id': 'bloat_core',
            'deps': [
              dep('covered', null),
              dep('build-tool', 'build'),
              dep('dev-only', 'dev'),
            ],
          },
          {'id': 'covered', 'deps': []},
          {'id': 'build-tool', 'deps': []},
          {'id': 'dev-only', 'deps': []},
        ],
      },
    };
  }

  Future<NativeLicenseSnapshot> snapshot(Directory _) =>
      buildNativeLicenseSnapshot(
        root: root,
        metadata: metadata,
        cargoHome: cargo,
      );
  Future<void> generate() =>
      generateNativeLicenses(root: root, snapshotLoader: snapshot);
  Future<void> check() =>
      checkNativeLicenses(root: root, snapshotLoader: snapshot);
}

void main() {
  late Fixture fixture;
  setUp(() async {
    fixture = Fixture(
      await Directory.systemTemp.createTemp('bloat-native-license-test-'),
    );
  });
  tearDown(() => fixture.root.delete(recursive: true));

  test('normal and build dependencies are covered while dev-only licenses are excluded', () async {
    await fixture.initialize();
    final snapshot = await fixture.snapshot(fixture.root);
    expect((snapshot.inventory['packages'] as List).map((p) => p['name']), [
      'bloat_core',
      'build-tool',
      'covered',
    ]);
    expect(snapshot.noticesText, contains('Copyright Build'));
    final notices =
        (jsonDecode(snapshot.noticesText) as Map)['licenses'] as List;
    final ownLicense = notices
        .where((entry) => entry['text'] == mitLicense)
        .single;
    expect(ownLicense['packages'], ['Bloat', 'fixture-template 1']);
    expect(snapshot.inventoryText, isNot(contains(fixture.root.path)));
    expect(
      snapshot.mplSourceFiles.keys,
      contains('upstream/covered-1.0.0.crate'),
    );
    expect(
      snapshot.mplSourceFiles.keys,
      isNot(contains('upstream/build-tool-1.0.0.crate')),
    );
    expect(snapshot.sourceArchive(), snapshot.sourceArchive());
  });

  test('missing licenses, source-code lookalikes and unknown license expressions fail closed', () async {
    await fixture.initialize(notice: false);
    await expectLater(
      fixture.snapshot(fixture.root),
      throwsA(
        isA<ToolFailure>().having(
          (e) => e.message,
          'message',
          contains('No license text supplied by covered'),
        ),
      ),
    );
    expect(
      () => validateNativeLicenseExpression(null),
      throwsA(isA<ToolFailure>()),
    );
    expect(
      () => validateNativeLicenseExpression('GPL-3.0-only'),
      throwsA(isA<ToolFailure>()),
    );
  });

  test('archive checksum and unsafe source paths are rejected', () {
    final bytes = crate('covered', {'LICENSE': 'MPL-2.0'});
    expect(
      () => nativeCrateFiles(bytes, 'covered', '1.0.0', 'wrong'),
      throwsA(isA<ToolFailure>()),
    );
    for (final entry in [
      ArchiveFile.bytes('covered-1.0.0/../outside', [1]),
      ArchiveFile.symlink('covered-1.0.0/link', '../outside'),
    ]) {
      final archive = Archive()..add(entry);
      final unsafe = GZipEncoder().encode(TarEncoder().encode(archive));
      expect(
        () => nativeCrateFiles(unsafe, 'covered', '1.0.0', hash(unsafe)),
        throwsA(isA<ToolFailure>()),
      );
    }
    final archive = Archive()
      ..add(ArchiveFile.symlink('covered-1.0.0/link', 'covered-1.0.0/source'));
    final tar = TarEncoder().encode(archive);
    tar[156] = 0x31; // POSIX hard link.
    tar.fillRange(148, 156, 0x20);
    final sum = tar.take(512).fold<int>(0, (total, byte) => total + byte);
    tar.setRange(
      148,
      156,
      ascii.encode('${sum.toRadixString(8).padLeft(6, '0')}\u0000 '),
    );
    final unsafe = GZipEncoder().encode(tar);
    expect(
      () => nativeCrateFiles(unsafe, 'covered', '1.0.0', hash(unsafe)),
      throwsA(isA<ToolFailure>()),
    );
  });

  test(
    'missing, changed notice and changed lock artifacts cannot pass a check',
    () async {
      await fixture.initialize();
      await expectLater(fixture.check(), throwsA(isA<ToolFailure>()));
      await fixture.generate();
      await fixture.check();
      await fixture.file(
        'apps/bloat/assets/licenses/notices.json',
        'omitted notices',
      );
      await expectLater(fixture.check(), throwsA(isA<ToolFailure>()));
      await fixture.generate();
      final lock = File(
        '${fixture.root.path}/packages/bloat_matrix/rust/Cargo.lock',
      );
      await lock.writeAsString(
        '${await lock.readAsString()}\n# changed input\n',
      );
      await expectLater(fixture.check(), throwsA(isA<ToolFailure>()));
    },
  );

  test('supplement provenance and exact bytes are pinned', () async {
    await fixture.initialize(notice: false);
    const path = 'licenses/native/supplements/covered.txt';
    final text = mplLicense;
    await fixture.file(path, text);
    await fixture.file(
      'licenses/native/supplements.json',
      jsonEncode({
        'covered@1.0.0': [
          {
            'path': path,
            'sha256': hash(utf8.encode(text)),
            'source_url': 'https://example.invalid/covered/1.0.0/LICENSE',
            'provenance':
                'Original published license; explicit historical provenance.',
          },
        ],
      }),
    );
    await fixture.generate();
    final snapshot = await fixture.snapshot(fixture.root);
    expect(snapshot.mplSourceFiles[path], utf8.encode(text));
    expect(snapshot.inventoryText, contains('explicit historical provenance'));
    expect(snapshot.noticesText, contains('explicit historical provenance'));
    await fixture.file(path, 'different terms');
    await expectLater(
      fixture.check(),
      throwsA(
        isA<ToolFailure>().having(
          (e) => e.message,
          'message',
          contains('supplement checksum mismatch'),
        ),
      ),
    );
  });

  test('modified MPL source is bundled and any later source change invalidates inventory', () async {
    await fixture.initialize();
    const directory = 'packages/bloat_matrix/rust/vendor/eyeball';
    await fixture.file(
      '$directory/Cargo.toml',
      '[package]\nname = "eyeball"\nversion = "0.8.8"\n',
    );
    await fixture.file('$directory/LICENSE', mplLicense);
    await fixture.file('$directory/src/lib.rs', '// local fix\n');
    (fixture.metadata['packages'] as List).add({
      'id': 'eyeball',
      'name': 'eyeball',
      'version': '0.8.8',
      'license': 'MPL-2.0',
      'source': null,
      'repository': 'https://example.invalid/eyeball',
      'manifest_path': '${fixture.root.path}/$directory/Cargo.toml',
    });
    final nodes = fixture.metadata['resolve']['nodes'] as List;
    (nodes.first['deps'] as List).add({
      'pkg': 'eyeball',
      'dep_kinds': [
        {'kind': null},
      ],
    });
    nodes.add({'id': 'eyeball', 'deps': []});
    await Process.run('git', [
      'add',
      directory,
    ], workingDirectory: fixture.root.path);
    await fixture.generate();
    final snapshot = await fixture.snapshot(fixture.root);
    expect(
      utf8.decode(
        snapshot.mplSourceFiles['modified/eyeball-0.8.8/src/lib.rs']!,
      ),
      '// local fix\n',
    );
    await fixture.file('$directory/src/lib.rs', '// changed fix\n');
    await expectLater(fixture.check(), throwsA(isA<ToolFailure>()));
    await fixture.generate();
    await fixture.file('$directory/.env', 'private token');
    await expectLater(
      fixture.check(),
      throwsA(
        isA<ToolFailure>().having(
          (e) => e.message,
          'message',
          contains('Untracked or ignored file'),
        ),
      ),
    );
    await fixture.file('.gitignore', '.env\n');
    await Process.run('git', [
      'add',
      '--force',
      '$directory/.env',
    ], workingDirectory: fixture.root.path);
    await expectLater(
      fixture.check(),
      throwsA(
        isA<ToolFailure>().having(
          (e) => e.message,
          'message',
          contains('ignored tracked files'),
        ),
      ),
    );
  });

  test('generated assets detect tampering and identical generation preserves files', () async {
    await fixture.initialize();
    await fixture.generate();
    final source = File(
      '${fixture.root.path}/apps/bloat/assets/licenses/mpl-sources.zip',
    );
    final modified = DateTime.utc(2000);
    await source.setLastModified(modified);
    await fixture.generate();
    expect(await source.lastModified(), modified.toLocal());
    await fixture.check();
    for (final path in [
      'licenses/native/inventory.json',
      'apps/bloat/assets/licenses/notices.json',
      'apps/bloat/assets/licenses/mpl-sources.zip',
    ]) {
      final target = File('${fixture.root.path}/$path');
      final original = await target.readAsBytes();
      await target.writeAsBytes([...original, 1]);
      await expectLater(fixture.check(), throwsA(isA<ToolFailure>()));
      await target.writeAsBytes(original);
    }
    final link = Link(source.path);
    await source.delete();
    await link.create('${fixture.root.path}/LICENSE');
    await expectLater(fixture.check(), throwsA(isA<ToolFailure>()));
    await expectLater(fixture.generate(), throwsA(isA<ToolFailure>()));
  });

  test('system unzip reads exact MPL source including long paths', () async {
    await fixture.initialize();
    final snapshot = await fixture.snapshot(fixture.root);
    final longName = List.filled(140, 'x').join();
    snapshot.mplSourceFiles['modified/fixture/src/$longName.rs'] = utf8.encode(
      'long source',
    );
    final bytes = snapshot.sourceArchive();
    expect(bytes, snapshot.sourceArchive());
    final zip = File('${fixture.root.path}/sources.zip');
    await zip.writeAsBytes(bytes);
    final verified = await Process.run('/usr/bin/unzip', ['-t', zip.path]);
    expect(
      verified.exitCode,
      0,
      reason: '${verified.stdout}\n${verified.stderr}',
    );
    expect(verified.stderr, isEmpty);
    final destination = Directory('${fixture.root.path}/extracted');
    final extracted = await Process.run('/usr/bin/unzip', [
      '-q',
      zip.path,
      '-d',
      destination.path,
    ]);
    expect(extracted.exitCode, 0, reason: '${extracted.stderr}');
    expect(extracted.stderr, isEmpty);
    for (final entry in snapshot.mplSourceFiles.entries) {
      expect(
        await File('${destination.path}/${entry.key}').readAsBytes(),
        entry.value,
      );
    }
    expect(
      await destination
          .list(recursive: true)
          .where((entry) => entry is File)
          .length,
      snapshot.mplSourceFiles.length,
    );
  });

  test(
    'template license and artwork changes require attribution updates',
    () async {
      await fixture.initialize();
      await fixture.file('assets/icon.txt', 'changed image');
      await expectLater(fixture.generate(), throwsA(isA<ToolFailure>()));
      await fixture.file('assets/icon.txt', 'fixture image');
      await fixture.file('licenses/source-assets/fixture.txt', 'changed terms');
      await expectLater(fixture.generate(), throwsA(isA<ToolFailure>()));
    },
  );

  test('target tree identities include path roots, proc macros and multiple versions and reject disagreement', () async {
    await fixture.initialize();
    final packages = fixture.metadata['packages'] as List;
    packages.add(<String, dynamic>{
      ...Map<String, dynamic>.from(packages[1] as Map),
      'id': 'covered-new',
      'version': '2.0.0',
    });
    final tree =
        'bloat_core v1.0.0 (${fixture.root.path}/packages/bloat_matrix/rust)\ncovered v1.0.0\ncovered v2.0.0 (*)\nbuild-tool v1.0.0 (proc-macro)\n';
    expect(nativeTreePackageKeys(tree, fixture.metadata), {
      'bloat_core@1.0.0',
      'covered@1.0.0',
      'covered@2.0.0',
      'build-tool@1.0.0',
    });
    expect(
      () => nativeTreePackageKeys('$tree? unknown\n', fixture.metadata),
      throwsA(isA<ToolFailure>()),
    );
    expect(
      () => nativeTreePackageKeys(
        tree.replaceFirst(fixture.root.path, '/elsewhere'),
        fixture.metadata,
      ),
      throwsA(isA<ToolFailure>()),
    );
    expect(
      () => nativeTreePackageKeys('covered v9.0.0\n', fixture.metadata),
      throwsA(isA<ToolFailure>()),
    );
    expect(
      nativeLicensePackages(
        fixture.metadata,
        targetPackageKeys: {'bloat_core@1.0.0', 'covered@1.0.0'},
      ).map((p) => p['name']),
      ['bloat_core', 'covered'],
    );
    expect(
      () => nativeLicensePackages(
        fixture.metadata,
        targetPackageKeys: {'dev-only@1.0.0'},
      ),
      throwsA(isA<ToolFailure>()),
    );
  });
}
